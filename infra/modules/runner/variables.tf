variable "project" {
  type = string
}

variable "stage" {
  type = string
}

variable "bucket_name" {
  type = string
}

variable "bucket_arn" {
  type = string
}

variable "pacote_path" {
  description = "Pacote .tar.gz do projeto (gerado por `make pacote`)"
  type        = string
}

variable "schedule_expression" {
  type    = string
  default = "rate(30 days)"
}

variable "compose_version" {
  type    = string
  default = "v5.5.1"
}

variable "imagem_codebuild" {
  description = "Imagem do CodeBuild (Amazon Linux, com Docker e a AWS CLI v2)"
  type        = string
  default     = "aws/codebuild/amazonlinux-x86_64-standard:5.0"
}

variable "build_timeout_min" {
  description = "Limite do build; o ciclo leva ~15 min e o da DAG (ciclo.sh) é de 90"
  type        = number
  default     = 120
}

variable "permissions_boundary" {
  description = "ARN da política-limite dos papéis (null no LocalStack)"
  type        = string
  default     = null
}
