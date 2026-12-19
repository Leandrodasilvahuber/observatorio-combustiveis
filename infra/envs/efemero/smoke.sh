#!/bin/bash
# Smoke test do ambiente temporário (depois do terraform apply em infra/envs/efemero):
#   - com assinatura (AWS_IAM, como a CloudFront faz na prod): o mapa (200) ou, com o bucket vazio,
#     o 404 de "nenhum período publicado"
#   - sem assinatura: 403 (a Function URL não fica pública)
set -euo pipefail
cd "$(dirname "$0")"
URL=$(terraform output -raw api_url)
REGIAO=${AWS_REGION:-us-east-1}
# No CI as credenciais vêm por variável de ambiente; local, do perfil do AWS CLI
CHAVE=${AWS_ACCESS_KEY_ID:-$(aws configure get aws_access_key_id)}
SEGREDO=${AWS_SECRET_ACCESS_KEY:-$(aws configure get aws_secret_access_key)}
TOKEN=${AWS_SESSION_TOKEN:-}
ASSINADO=(--aws-sigv4 "aws:amz:$REGIAO:lambda" --user "$CHAVE:$SEGREDO")
[ -n "$TOKEN" ] && ASSINADO+=(-H "x-amz-security-token: $TOKEN")

echo "🧪 ${URL}gasolina"
for tentativa in 1 2 3 4 5 6; do
    codigo=$(curl -s -o /tmp/resposta.html -w '%{http_code}' "${ASSINADO[@]}" "${URL}gasolina")
    if { [ "$codigo" = 200 ] && grep -q '<script id="dados"' /tmp/resposta.html; } \
        || { [ "$codigo" = 404 ] && grep -q 'Nenhum período publicado' /tmp/resposta.html; }; then
        echo "✅ assinado: HTTP $codigo"; break
    fi
    echo "tentativa $tentativa: HTTP $codigo"; head -c 300 /tmp/resposta.html; echo
    [ "$tentativa" = 6 ] && { echo "❌ a Lambda não respondeu como esperado"; exit 1; }
    sleep 10
done

codigo=$(curl -s -o /dev/null -w '%{http_code}' "${URL}gasolina")
[ "$codigo" = 403 ] || { echo "❌ sem assinatura deveria dar 403, deu $codigo"; exit 1; }
echo "✅ sem assinatura: 403"
