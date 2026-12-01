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
  name        = "${var.project}-${var.stage}"
  pacote_key  = "deploy/observatorio.tar.gz"
  regiao      = data.aws_region.current.region
  conta       = data.aws_caller_identity.current.account_id
  host_arn    = "arn:aws:ec2:${local.regiao}:${local.conta}:instance/${var.host_instance_id}"
  documento   = "${local.name}-ciclo"
  timeout_seg = 4 * 3600
}

# ---------------------------------------------------------------------------
# Papel do pipeline: a EC2 compartilhada (huber) o assume para ler e gravar
# no bucket. A role da huber só precisa de sts:AssumeRole neste papel
# (concedido fora deste projeto, ver README > Deploy na AWS).
# ---------------------------------------------------------------------------

resource "aws_iam_role" "host" {
  name                 = "${local.name}-host"
  permissions_boundary = var.permissions_boundary

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { AWS = var.host_role_arn }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy" "bucket" {
  name = "bucket-projeto"
  role = aws_iam_role.host.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "Listar"
        Effect   = "Allow"
        Action   = "s3:ListBucket"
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
# Documento SSM: prepara a huber (uma vez) e roda o ciclo
# ---------------------------------------------------------------------------

resource "aws_ssm_document" "ciclo" {
  name            = local.documento
  document_type   = "Command"
  document_format = "JSON"

  content = jsonencode({
    schemaVersion = "2.2"
    description   = "Observatorio: roda a DAG na EC2 compartilhada e para os conteineres"
    mainSteps = [{
      action = "aws:runShellScript"
      name   = "ciclo"
      inputs = {
        timeoutSeconds = tostring(local.timeout_seg)
        runCommand = split("\n", templatefile("${path.module}/ciclo_host.sh.tftpl", {
          region          = local.regiao
          bucket          = var.bucket_name
          pacote_key      = local.pacote_key
          host_role_arn   = aws_iam_role.host.arn
          compose_version = var.compose_version
          buildx_version  = var.buildx_version
        }))
      }
    }]
  })

  depends_on = [aws_s3_object.pacote, aws_iam_role_policy.bucket]
}

# ---------------------------------------------------------------------------
# EventBridge Scheduler: dispara o documento a cada 30 dias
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
      Action   = "ssm:SendCommand"
      Resource = [aws_ssm_document.ciclo.arn, local.host_arn]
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
    arn      = "arn:aws:scheduler:::aws-sdk:ssm:sendCommand"
    role_arn = aws_iam_role.scheduler.arn
    input = jsonencode({
      DocumentName   = aws_ssm_document.ciclo.name
      InstanceIds    = [var.host_instance_id]
      TimeoutSeconds = 600
      Comment        = "ciclo agendado do observatorio"
    })

    retry_policy {
      maximum_retry_attempts = 3
    }
  }
}
