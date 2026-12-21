#!/usr/bin/env bash
# Um ciclo do observatório, dentro do build do CodeBuild (ciclo/codebuild.sh
# prepara o ambiente e chama este script): sobe Postgres e Airflow, restaura o
# banco do ciclo anterior, dispara a DAG, espera terminar, guarda o banco e
# envia os logs ao S3. Não há máquina para parar: o build termina e tudo some.
#
# Modo manutenção (o ciclo não roda): objeto s3://$OBS_BUCKET/config/MANUTENCAO
#
# O banco do projeto (raw, staging, marts) vive entre um ciclo e outro como um
# dump em s3://$OBS_BUCKET/estado/dw.dump: o fct_precos é incremental e a raw só
# guarda 45 dias, então começar vazio perderia o histórico. Se a restauração
# falhar, o ciclo para antes de rodar a DAG (e o dump anterior fica intacto).
set -euo pipefail

ESTADO_DIR="${ESTADO_DIR:?defina ESTADO_DIR}"
APP_DIR="${APP_DIR:?defina APP_DIR}"
export COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.aws.yml}"
TIMEOUT_DAG_S="${TIMEOUT_DAG_S:-5400}"
DAG_ID=observatorio_combustiveis
DUMP_KEY=estado/dw.dump
INICIO="$(date -u +%Y-%m-%dT%H-%M-%SZ)"
RUN_ID=""

mkdir -p "$ESTADO_DIR/logs"
LOG="$ESTADO_DIR/logs/ciclo-$INICIO.log"
# No log do build e no arquivo que vai para o S3
exec > >(tee -a "$LOG") 2>&1

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

set -a
# shellcheck source=/dev/null
if ! source "$ESTADO_DIR/.env"; then
    set +a
    log "não foi possível carregar $ESTADO_DIR/.env"
    exit 1
fi
set +a
compose() { docker compose --env-file "$ESTADO_DIR/.env" "$@"; }

em_manutencao() {
    aws s3api head-object --bucket "$OBS_BUCKET" --key config/MANUTENCAO >/dev/null 2>&1
}

# shellcheck disable=SC2329  # chamada por finalizar (trap EXIT)
enviar_logs() {
    if [[ -n "$RUN_ID" ]]; then
        compose exec -T airflow tar -C /opt/airflow/logs -cz "dag_id=$DAG_ID/run_id=$RUN_ID" \
            | aws s3 cp - "s3://$OBS_BUCKET/logs/airflow-$INICIO.tar.gz" --only-show-errors \
            || log "não foi possível enviar os logs do Airflow"
    fi
    aws s3 cp "$LOG" "s3://$OBS_BUCKET/logs/$(basename "$LOG")" --only-show-errors \
        || echo "não foi possível enviar $LOG"
}

# shellcheck disable=SC2329  # chamada pelo trap EXIT
finalizar() {
    local status=$?
    log "ciclo terminou com status $status"
    if [[ $status -ne 0 ]]; then
        compose logs --tail 100 airflow 2>/dev/null || true
    fi
    enviar_logs
}

restaurar_banco() {
    if ! aws s3api head-object --bucket "$OBS_BUCKET" --key "$DUMP_KEY" >/dev/null 2>&1; then
        log "sem $DUMP_KEY: o banco começa vazio (primeiro ciclo)"
        return
    fi
    aws s3 cp "s3://$OBS_BUCKET/$DUMP_KEY" "$ESTADO_DIR/dw.dump" --only-show-errors
    compose exec -T postgres pg_restore -U observatorio -d observatorio \
        --no-owner --clean --if-exists < "$ESTADO_DIR/dw.dump"
    log "banco restaurado ($(compose exec -T postgres psql -U observatorio -d observatorio -Atc \
        'select count(*) from marts.fct_precos') linhas em marts.fct_precos)"
}

# Primeiro num arquivo: um pg_dump que falhe no meio não pode virar o dump do S3
# (o bucket é versionado, então o anterior também fica guardado por 30 dias).
guardar_banco() {
    compose exec -T postgres pg_dump -U observatorio -d observatorio -Fc > "$ESTADO_DIR/dw-novo.dump"
    aws s3 cp "$ESTADO_DIR/dw-novo.dump" "s3://$OBS_BUCKET/$DUMP_KEY" --only-show-errors
    log "banco guardado em s3://$OBS_BUCKET/$DUMP_KEY ($(du -h "$ESTADO_DIR/dw-novo.dump" | cut -f1))"
}

if em_manutencao; then
    log "modo manutenção ativo: ciclo não executado"
    exit 0
fi

trap finalizar EXIT
# Garante o EXIT trap quando o build é interrompido (timeout ou parada manual).
trap 'exit 143' TERM

cd "$APP_DIR"
log "subindo contêineres"
if ! compose up -d --wait; then
    log "falha ao subir; nova tentativa em 60s"
    sleep 60
    compose up -d --wait
fi

restaurar_banco

log "aguardando a DAG ser registrada"
registrada=""
for _ in $(seq 60); do
    if compose exec -T airflow airflow dags list -o plain 2>/dev/null | grep -qw "$DAG_ID"; then
        registrada=1
        break
    fi
    sleep 5
done
if [[ -z "$registrada" ]]; then
    log "a DAG $DAG_ID não apareceu em 5 min (erro de import? veja airflow dags list-import-errors)"
    exit 1
fi

RUN_ID="ciclo__$INICIO"
log "disparando $DAG_ID ($RUN_ID)"
compose exec -T airflow airflow dags unpause "$DAG_ID" >/dev/null
compose exec -T airflow airflow dags trigger "$DAG_ID" --run-id "$RUN_ID" >/dev/null

limite=$((SECONDS + TIMEOUT_DAG_S))
estado=""
while (( SECONDS < limite )); do
    estado="$(compose exec -T airflow airflow dags list-runs "$DAG_ID" -o json 2>/dev/null \
        | python3 -c 'import json, sys
runs = [r for r in json.load(sys.stdin) if r["run_id"] == sys.argv[1]]
print(runs[0]["state"] if runs else "")' "$RUN_ID" || true)"
    case "$estado" in
        success) log "DAG concluída com sucesso"; guardar_banco; exit 0 ;;
        failed)  log "DAG falhou"; exit 1 ;;
    esac
    sleep 30
done

log "DAG não terminou em ${TIMEOUT_DAG_S}s (último estado: ${estado:-desconhecido})"
exit 1
