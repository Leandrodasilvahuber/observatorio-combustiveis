# Ambiente temporário do CI (job efemero, push na dev): os mesmos módulos storage e api da AWS, com
# nomes observatorio-efemero-*, sem o runner (o ciclo roda no CodeBuild) nem o orçamento. O job cria,
# testa a Function URL e destrói. O state fica no bucket do projeto (chave efemero/), para que o
# próximo job consiga destruir uma sobra se este morrer no meio.
#   terraform init -backend-config="bucket=observatorio-tfstate-<conta>"
terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.7"
    }
  }

  backend "s3" {
    key          = "efemero/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project     = var.project
      Environment = var.stage
      ManagedBy   = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}

module "storage" {
  source = "../../modules/storage"

  project       = var.project
  stage         = var.stage
  force_destroy = true
}

# Sem CloudFront: o teste chama a Function URL com assinatura (AWS_IAM, como na prod)
module "api" {
  source = "../../modules/api"

  project     = var.project
  stage       = var.stage
  source_dir  = "${path.root}/../../../api"
  bucket_name = module.storage.bucket_name
  bucket_arn  = module.storage.bucket_arn

  base_path                   = "/gasolina"
  url_auth_type               = "AWS_IAM"
  cloudfront_distribution_arn = ""
  reserved_concurrency        = -1
  log_retention_days          = 1
  permissions_boundary        = "arn:aws:iam::${data.aws_caller_identity.current.account_id}:policy/${var.project}-${var.stage}-limite-papeis"
}
