terraform {
  required_providers {
    aws = {
      source = "hashicorp/aws"
    }
  }
}

data "aws_region" "current" {}
data "aws_caller_identity" "current" {}

locals {
  name       = "${var.project}-${var.stage}"
  pacote_key = "deploy/observatorio.tar.gz"
  regiao     = data.aws_region.current.region
  conta      = data.aws_caller_identity.current.account_id
  projeto    = "${local.name}-ciclo"
}

# ---------------------------------------------------------------------------
# Papel do ciclo: o build do CodeBuild lê e grava no bucket do projeto (e passa
# uma cópia temporária dele aos contêineres). Sem EC2: nada fica ligado entre
# um ciclo e outro.
# ---------------------------------------------------------------------------

resource "aws_iam_role" "ciclo" {
  name                 = "${local.name}-ciclo"
  permissions_boundary = var.permissions_boundary

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "codebuild.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.conta } }
    }]
  })
}

resource "aws_iam_role_policy" "bucket" {
  name = "bucket-projeto"
  role = aws_iam_role.ciclo.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        # GetBucketAcl/GetBucketLocation: o CodeBuild confere o bucket dos logs do build
        Sid      = "Bucket"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetBucketAcl", "s3:GetBucketLocation"]
        Resource = var.bucket_arn
      },
      {
        Sid    = "PipelineLeEGrava"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:PutObject"]
        Resource = [
          "${var.bucket_arn}/bronze/*",
          "${var.bucket_arn}/resultados/*",
          "${var.bucket_arn}/logs/*",
          "${var.bucket_arn}/estado/*",
        ]
      },
      {
        Sid    = "SoLeitura"
        Effect = "Allow"
        Action = "s3:GetObject"
        Resource = [
          "${var.bucket_arn}/deploy/*",
          "${var.bucket_arn}/config/*",
        ]
      },
    ]
  })
}

# ---------------------------------------------------------------------------
# Código do projeto: cada ciclo baixa este pacote
# ---------------------------------------------------------------------------

resource "aws_s3_object" "pacote" {
  bucket = var.bucket_name
  key    = local.pacote_key
  source = var.pacote_path
  etag   = filemd5(var.pacote_path)
}

# ---------------------------------------------------------------------------
# CodeBuild: cada build é um ciclo (ciclo/codebuild.sh). Sem VPC, privilegiado
# para o Docker rodar o compose; um build por vez.
# ---------------------------------------------------------------------------

resource "aws_codebuild_project" "ciclo" {
  name                   = local.projeto
  description            = "Observatorio: um ciclo (Postgres + Airflow + dbt) e publica no S3"
  service_role           = aws_iam_role.ciclo.arn
  build_timeout          = var.build_timeout_min
  queued_timeout         = 60
  concurrent_build_limit = 1

  artifacts {
    type = "NO_ARTIFACTS"
  }

  environment {
    type            = "LINUX_CONTAINER"
    compute_type    = "BUILD_GENERAL1_SMALL"
    image           = var.imagem_codebuild
    privileged_mode = true

    environment_variable {
      name  = "OBS_BUCKET"
      value = var.bucket_name
    }
    environment_variable {
      name  = "PACOTE_KEY"
      value = local.pacote_key
    }
    environment_variable {
      name  = "COMPOSE_VERSION"
      value = var.compose_version
    }
  }

  source {
    type = "NO_SOURCE"
    buildspec = yamlencode({
      version = "0.2"
      env     = { shell = "bash" }
      phases = {
        build = {
          commands = [
            "set -euo pipefail",
            "mkdir -p /tmp/observatorio/app",
            "aws s3 cp \"s3://$OBS_BUCKET/$PACOTE_KEY\" - --only-show-errors | tar -xz -C /tmp/observatorio/app",
            "/tmp/observatorio/app/ciclo/codebuild.sh",
          ]
        }
      }
    })
  }

  # O log do build vai para o bucket (logs/ expira pelo ciclo de vida); sem CloudWatch
  logs_config {
    cloudwatch_logs {
      status = "DISABLED"
    }
    s3_logs {
      status   = "ENABLED"
      location = "${var.bucket_name}/logs/codebuild"
    }
  }

  depends_on = [aws_iam_role_policy.bucket]
}

# ---------------------------------------------------------------------------
# EventBridge Scheduler: começa um build a cada 30 dias
# ---------------------------------------------------------------------------
resource "aws_iam_role" "scheduler" {
  name                 = "${local.name}-scheduler"
  permissions_boundary = var.permissions_boundary

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
      Condition = { StringEquals = { "aws:SourceAccount" = local.conta } }
    }]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  name = "rodar-ciclo"
  role = aws_iam_role.scheduler.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect   = "Allow"
      Action   = "codebuild:StartBuild"
      Resource = aws_codebuild_project.ciclo.arn
    }]
  })
}

resource "aws_scheduler_schedule" "ciclo" {
  name                = "${local.name}-ciclo"
  schedule_expression = var.schedule_expression

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = "arn:aws:scheduler:::aws-sdk:codebuild:startBuild"
    role_arn = aws_iam_role.scheduler.arn
    input = jsonencode({
      ProjectName = aws_codebuild_project.ciclo.name
    })

    retry_policy {
      maximum_retry_attempts = 3
    }
  }
}
