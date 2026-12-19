# ---------------------------------------------------------------------------
# Ambiente temporário do CI (infra/envs/efemero, job efemero do push na dev).
# Papel separado do deploy: só aceita o token da branch dev e só alcança os
# nomes observatorio-efemero-* e a chave efemero/ do state. Não toca na prod
# (observatorio-dev-*), na EC2 compartilhada nem em documentos SSM.
# ---------------------------------------------------------------------------

locals {
  prefixo_efemero = "${var.project}-efemero"
}

# Teto dos papéis observatorio-efemero-* (só a Lambda: bucket + logs)
resource "aws_iam_policy" "limite_papeis_efemero" {
  name        = "${local.prefixo_efemero}-limite-papeis"
  description = "Teto de permissões dos papéis ${local.prefixo_efemero}-* do ambiente temporário"

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "BucketDoAmbiente"
        Effect   = "Allow"
        Action   = ["s3:ListBucket", "s3:GetObject", "s3:PutObject"]
        Resource = ["arn:aws:s3:::${local.prefixo_efemero}-*", "arn:aws:s3:::${local.prefixo_efemero}-*/*"]
      },
      {
        Sid      = "LogsDaLambda"
        Effect   = "Allow"
        Action   = ["logs:CreateLogGroup", "logs:CreateLogStream", "logs:PutLogEvents"]
        Resource = "*"
      },
    ]
  })
}

resource "aws_iam_role" "efemero" {
  name                 = "github-efemero-${var.project}"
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
          "token.actions.githubusercontent.com:sub" = "${var.github_sub_prefixo}:ref:refs/heads/dev"
        }
      }
    }]
  })
}

resource "aws_iam_role_policy" "efemero" {
  name = "efemero-${var.project}"
  role = aws_iam_role.efemero.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "StateDoEfemero"
        Effect = "Allow"
        Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = [
          "${aws_s3_bucket.tfstate.arn}/efemero/*",
        ]
      },
      {
        Sid       = "ListarStateDoEfemero"
        Effect    = "Allow"
        Action    = "s3:ListBucket"
        Resource  = aws_s3_bucket.tfstate.arn
        Condition = { StringLike = { "s3:prefix" = ["efemero/*", "efemero"] } }
      },
      {
        Sid      = "BucketDoAmbiente"
        Effect   = "Allow"
        Action   = "s3:*"
        Resource = ["arn:aws:s3:::${local.prefixo_efemero}-*", "arn:aws:s3:::${local.prefixo_efemero}-*/*"]
      },
      {
        Sid      = "Lambda"
        Effect   = "Allow"
        Action   = "lambda:*"
        Resource = "arn:aws:lambda:${var.region}:${local.conta}:function:${local.prefixo_efemero}-*"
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
          "arn:aws:logs:${var.region}:${local.conta}:log-group:/aws/lambda/${local.prefixo_efemero}-*",
          "arn:aws:logs:${var.region}:${local.conta}:log-group:/aws/lambda/${local.prefixo_efemero}-*:*",
        ]
      },
      {
        Sid      = "LogsLeitura"
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups", "logs:ListTagsForResource"]
        Resource = "*"
      },
      {
        Sid    = "PapeisDoAmbiente"
        Effect = "Allow"
        Action = [
          "iam:DeleteRole", "iam:GetRole", "iam:UpdateRole", "iam:UpdateAssumeRolePolicy",
          "iam:TagRole", "iam:UntagRole", "iam:ListRoleTags", "iam:GetRolePolicy",
          "iam:DeleteRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies",
          "iam:ListInstanceProfilesForRole",
        ]
        Resource = "arn:aws:iam::${local.conta}:role/${local.prefixo_efemero}-*"
      },
      {
        Sid      = "PapeisComLimite"
        Effect   = "Allow"
        Action   = ["iam:CreateRole", "iam:PutRolePolicy", "iam:PutRolePermissionsBoundary"]
        Resource = "arn:aws:iam::${local.conta}:role/${local.prefixo_efemero}-*"
        Condition = {
          ArnEquals = { "iam:PermissionsBoundary" = aws_iam_policy.limite_papeis_efemero.arn }
        }
      },
      {
        Sid      = "PoliticasGerenciadas"
        Effect   = "Allow"
        Action   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
        Resource = "arn:aws:iam::${local.conta}:role/${local.prefixo_efemero}-*"
        Condition = {
          ArnEquals = {
            "iam:PolicyARN"           = ["arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole"]
            "iam:PermissionsBoundary" = aws_iam_policy.limite_papeis_efemero.arn
          }
        }
      },
      {
        Sid       = "PassarPapeis"
        Effect    = "Allow"
        Action    = "iam:PassRole"
        Resource  = "arn:aws:iam::${local.conta}:role/${local.prefixo_efemero}-*"
        Condition = { StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" } }
      },
      {
        Sid    = "ParametrosSSM"
        Effect = "Allow"
        Action = [
          "ssm:PutParameter", "ssm:GetParameter", "ssm:GetParameters", "ssm:DeleteParameter",
          "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource", "ssm:ListTagsForResource",
        ]
        Resource = "arn:aws:ssm:${var.region}:${local.conta}:parameter/${var.project}/efemero/*"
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

output "efemero_role_arn" {
  description = "Vai na variável AWS_DEV_ROLE_ARN do repositório"
  value       = aws_iam_role.efemero.arn
}
