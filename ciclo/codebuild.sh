#!/usr/bin/env bash
# Prepara o build do CodeBuild (projeto observatorio-dev-ciclo) e roda o ciclo.
# Quem chama é o buildspec do infra/modules/runner, depois de baixar e abrir o
# pacote do projeto em $APP_DIR. O build é descartável: senhas, credenciais e
# contêineres existem só durante ele.
# Variáveis do projeto do CodeBuild: OBS_BUCKET, AWS_REGION, COMPOSE_VERSION.
set -euo pipefail

: "${OBS_BUCKET:?defina OBS_BUCKET}"
: "${AWS_REGION:?defina AWS_REGION}"
export ESTADO_DIR="${ESTADO_DIR:-/tmp/observatorio}"
export APP_DIR="${APP_DIR:-$ESTADO_DIR/app}"
IMAGEM=observatorio-airflow:aws

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

mkdir -p "$ESTADO_DIR"

# Compose fixo, só se a imagem do CodeBuild não trouxer um.
if ! docker compose version >/dev/null 2>&1; then
    : "${COMPOSE_VERSION:?defina COMPOSE_VERSION}"
    plugins=/usr/local/lib/docker/cli-plugins
    mkdir -p "$plugins"
    curl -fsSL -o "$plugins/docker-compose" \
        "https://github.com/docker/compose/releases/download/$COMPOSE_VERSION/docker-compose-linux-x86_64"
    chmod +x "$plugins/docker-compose"
fi
log "$(docker compose version)"

# Senhas novas a cada build: o Postgres nasce e morre com ele.
umask 077
cat > "$ESTADO_DIR/.env" <<EOF
AWS_REGION=$AWS_REGION
AWS_DEFAULT_REGION=$AWS_REGION
OBS_BUCKET=$OBS_BUCKET
POSTGRES_PASSWORD=$(openssl rand -hex 24)
AIRFLOW_DB_PASSWORD=$(openssl rand -hex 24)
EOF

# Os contêineres não alcançam as credenciais do CodeBuild: recebem uma cópia
# temporária do papel do projeto (observatorio-dev-ciclo) num arquivo só de
# leitura, que some com o build.
(
    eval "$(aws configure export-credentials --format env)"
    printf '[default]\nregion = %s\naws_access_key_id = %s\naws_secret_access_key = %s\naws_session_token = %s\n' \
        "$AWS_REGION" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" "$AWS_SESSION_TOKEN"
) > "$ESTADO_DIR/aws-config"
chmod 644 "$ESTADO_DIR/aws-config" # o usuário airflow do contêiner precisa ler
umask 022
export OBS_AWS_CONFIG="$ESTADO_DIR/aws-config"
log "credenciais do papel válidas até $(aws configure export-credentials --format process \
    | python3 -c 'import json, sys; print(json.load(sys.stdin).get("Expiration", "?"))')"

# Imagem do Airflow pronta, guardada pelo CI de deploy. Sem ela (deploy que
# ainda não terminou, por exemplo), monta aqui mesmo, baixando do Docker Hub.
hash="$("$APP_DIR/ciclo/hash-imagem.sh" "$APP_DIR")"
if aws s3 cp "s3://$OBS_BUCKET/deploy/airflow-$hash.tar.gz" - --only-show-errors | gunzip | docker load; then
    log "imagem do Airflow carregada (airflow-$hash)"
else
    log "airflow-$hash.tar.gz indisponível: montando a imagem"
    docker build -t "$IMAGEM" "$APP_DIR/airflow"
fi

exec "$APP_DIR/ciclo/ciclo.sh"
