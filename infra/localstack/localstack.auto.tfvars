# Copiado para infra/envs/<env>/ pelo `make infra-local`.
# O LocalStack gratuito não tem CodeBuild: o ciclo fica de fora e o Airflow
# local agenda a DAG sozinho.
ciclo_na_aws = false

# Localmente a Lambda fica na raiz, com URL pública e sem CloudFront.
api_base_path               = ""
api_url_auth_type           = "NONE"
cloudfront_distribution_arn = ""

# O bootstrap (dono da política-limite) não roda no LocalStack.
usar_limite_papeis = false
