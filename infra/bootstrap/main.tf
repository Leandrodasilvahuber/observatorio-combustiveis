# Bootstrap: o que precisa existir antes do primeiro deploy pelo GitHub Actions.
#   - bucket do state remoto do Terraform (infra/envs/*)
#   - papel que o GitHub Actions assume via OIDC para fazer o deploy
# Roda uma vez, da máquina local, com uma credencial administrativa:
#   terraform -chdir=infra/bootstrap init && terraform -chdir=infra/bootstrap apply
# O state dele também fica no bucket (chave bootstrap/), migrado após a criação.

terraform {
  required_version = ">= 1.6"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # O bucket (observatorio-tfstate-<conta>) vem no init:
  #   terraform init -backend-config="bucket=observatorio-tfstate-<conta>"
  backend "s3" {
    key          = "bootstrap/terraform.tfstate"
    region       = "us-east-1"
    use_lockfile = true
    encrypt      = true
  }
}

provider "aws" {
  region = var.region

  default_tags {
    tags = {
      Project   = var.project
      ManagedBy = "terraform"
    }
  }
}

data "aws_caller_identity" "current" {}

locals {
  conta   = data.aws_caller_identity.current.account_id
  prefixo = "${var.project}-${var.stage}"
}

# ---------------------------------------------------------------------------
# State remoto
# ---------------------------------------------------------------------------

resource "aws_s3_bucket" "tfstate" {
  bucket = "${var.project}-tfstate-${local.conta}"
}

resource "aws_s3_bucket_public_access_block" "tfstate" {
  bucket                  = aws_s3_bucket.tfstate.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

# Recusa qualquer acesso sem HTTPS.
resource "aws_s3_bucket_policy" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.tfstate.arn, "${aws_s3_bucket.tfstate.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })

  depends_on = [aws_s3_bucket_public_access_block.tfstate]
}

resource "aws_s3_bucket_versioning" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# Versões antigas do state somem depois de 90 dias.
resource "aws_s3_bucket_lifecycle_configuration" "tfstate" {
  bucket = aws_s3_bucket.tfstate.id
  rule {
    id     = "versoes-antigas"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 90
    }
  }
}

# ---------------------------------------------------------------------------
# Papel do GitHub Actions (OIDC). O provedor token.actions.githubusercontent.com
# já existe na conta (criado por outro projeto), então só é lido.
# ---------------------------------------------------------------------------

data "aws_iam_openid_connect_provider" "github" {
  url = "https://token.actions.githubusercontent.com"
}

# Limite (permissions boundary) de todo papel observatorio-dev-*: o deploy só
# cria ou altera papéis que o carregam, então nenhuma política inline que ele
# escreva dá mais do que isto. Cobre o que os três papéis do projeto usam:
# ciclo (bucket, no CodeBuild), Lambda (resultados + logs) e Scheduler (começar
# o build do ciclo).
resource "aws_iam_policy" "limite_papeis" {
  name        = "${local.prefixo}-limite-papeis"
  description = "Teto de permissões dos papéis ${local.prefixo}-* criados pelo deploy"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "BucketDoProjeto"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketAcl", "s3:GetBucketLocation", "s3:GetObject", "s3:PutObject"]
        Resource = ["arn:aws:s3:::${local.prefixo}-*", "arn:aws:s3:::${local.prefixo}-*/*"]
      },
      {
        Sid      = "LogsDaLambda"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "*"
      },
      {
        # Scheduler: começar só o build do ciclo do projeto
        Sid      = "CicloNoCodeBuild"
        Effect   = "Allow"
        Action   = "codebuild:StartBuild"
        Resource = "arn:aws:codebuild:${var.region}:${local.conta}:project/${local.prefixo}-*"
      },
    ]
  })
}

# Nome fora do prefixo observatorio-dev-*: o deploy não consegue alterar o
# próprio papel.
resource "aws_iam_role" "deploy" {
  name                 = "github-deploy-${var.project}"
  max_session_duration = 3600

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = data.aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          # Só a branch prod deste repositório (o deploy é o Run workflow nela)
          "token.actions.githubusercontent.com:sub" = "${var.github_sub_prefixo}:ref:refs/heads/prod"
        }
      }
    }]
  })
}

# Permissões só sobre os recursos do projeto (nomes observatorio-dev*).
resource "aws_iam_role_policy" "deploy" {
  name = "deploy-${local.prefixo}"
  role = aws_iam_role.deploy.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "StateRemoto"
        Effect = "Allow"
        Action = ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = [
          aws_s3_bucket.tfstate.arn,
          "${aws_s3_bucket.tfstate.arn}/dev/*",
        ]
      },
      {
        Sid      = "BucketDoProjeto"
        Effect   = "Allow"
        Action   = "s3:*"
        Resource = ["arn:aws:s3:::${local.prefixo}-*", "arn:aws:s3:::${local.prefixo}-*/*"]
      },
      {
        Sid      = "Lambda"
        Effect   = "Allow"
        Action   = "lambda:*"
        Resource = "arn:aws:lambda:${var.region}:${local.conta}:function:${local.prefixo}-*"
      },
      {
        Sid      = "LambdaLeitura"
        Effect   = "Allow"
        Action   = ["lambda:GetAccountSettings", "lambda:ListFunctions"]
        Resource = "*"
      },
      {
        Sid    = "Logs"
        Effect = "Allow"
        Action = "logs:*"
        Resource = [
          "arn:aws:logs:${var.region}:${local.conta}:log-group:/aws/lambda/${local.prefixo}-*",
          "arn:aws:logs:${var.region}:${local.conta}:log-group:/aws/lambda/${local.prefixo}-*:*",
        ]
      },
      {
        Sid      = "LogsLeitura"
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups", "logs:ListTagsForResource"]
        Resource = "*"
      },
      {
        # Ações que não dão permissão a ninguém: livres dentro do prefixo.
        Sid    = "PapeisDoProjeto"
        Effect = "Allow"
        Action = [
          "iam:DeleteRole", "iam:GetRole", "iam:UpdateRole",
          "iam:UpdateAssumeRolePolicy", "iam:TagRole", "iam:UntagRole", "iam:ListRoleTags",
          "iam:GetRolePolicy", "iam:DeleteRolePolicy", "iam:ListRolePolicies",
          "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole",
          "iam:CreateInstanceProfile", "iam:DeleteInstanceProfile", "iam:GetInstanceProfile",
          "iam:AddRoleToInstanceProfile", "iam:RemoveRoleFromInstanceProfile",
          "iam:TagInstanceProfile", "iam:UntagInstanceProfile", "iam:ListInstanceProfileTags",
        ]
        Resource = [
          "arn:aws:iam::${local.conta}:role/${local.prefixo}-*",
          "arn:aws:iam::${local.conta}:instance-profile/${local.prefixo}-*",
        ]
      },
      {
        # Criar papel ou escrever política inline só com o limite no papel.
        # Sem iam:DeleteRolePermissionsBoundary, o limite não sai depois.
        Sid      = "PapeisComLimite"
        Effect   = "Allow"
        Action   = ["iam:CreateRole", "iam:PutRolePolicy", "iam:PutRolePermissionsBoundary"]
        Resource = "arn:aws:iam::${local.conta}:role/${local.prefixo}-*"
        Condition = {
          ArnEquals = { "iam:PermissionsBoundary" = aws_iam_policy.limite_papeis.arn }
        }
      },
      {
        # Políticas gerenciadas: só a que o projeto usa, e só em papel
        # que já carrega o limite.
        Sid      = "PoliticasGerenciadas"
        Effect   = "Allow"
        Action   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
        Resource = "arn:aws:iam::${local.conta}:role/${local.prefixo}-*"
        Condition = {
          ArnEquals = {
            "iam:PolicyARN" = [
              "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole",
            ]
            "iam:PermissionsBoundary" = aws_iam_policy.limite_papeis.arn
          }
        }
      },
      {
        # Papéis do projeto só vão para os serviços que os usam.
        Sid      = "PassarPapeis"
        Effect   = "Allow"
        Action   = "iam:PassRole"
        Resource = "arn:aws:iam::${local.conta}:role/${local.prefixo}-*"
        Condition = {
          StringEquals = {
            "iam:PassedToService" = ["lambda.amazonaws.com", "scheduler.amazonaws.com", "codebuild.amazonaws.com"]
          }
        }
      },
      {
        # O projeto não tem EC2: o ciclo é um build do CodeBuild
        Sid    = "CodeBuild"
        Effect = "Allow"
        Action = [
          "codebuild:CreateProject", "codebuild:UpdateProject", "codebuild:DeleteProject",
          "codebuild:BatchGetProjects",
        ]
        Resource = "arn:aws:codebuild:${var.region}:${local.conta}:project/${local.prefixo}-*"
      },
      {
        Sid      = "Agendamento"
        Effect   = "Allow"
        Action   = "scheduler:*"
        Resource = "arn:aws:scheduler:${var.region}:${local.conta}:schedule/default/${local.prefixo}-*"
      },
      {
        Sid    = "ParametrosSSM"
        Effect = "Allow"
        Action = [
          "ssm:PutParameter", "ssm:GetParameter", "ssm:GetParameters", "ssm:DeleteParameter",
          "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource", "ssm:ListTagsForResource",
        ]
        Resource = "arn:aws:ssm:${var.region}:${local.conta}:parameter/${var.project}/${var.stage}/*"
      },
      {
        Sid      = "SSMLeitura"
        Effect   = "Allow"
        Action   = "ssm:DescribeParameters"
        Resource = "*"
      },
    ]
  })
}
