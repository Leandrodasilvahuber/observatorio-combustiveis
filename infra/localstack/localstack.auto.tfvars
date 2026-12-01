# Copiado para infra/envs/<env>/ pelo `make infra-local`.
# No LocalStack a "huber" é só um ID: o SSM simulado não executa o documento.
host_instance_id = "i-00000000000000000"
host_role_nome   = "huber-local"

# Localmente a Lambda fica na raiz, com URL pública e sem CloudFront.
api_base_path               = ""
api_url_auth_type           = "NONE"
cloudfront_distribution_arn = ""

# O bootstrap (dono da política-limite) não roda no LocalStack.
usar_limite_papeis = false
