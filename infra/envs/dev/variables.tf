variable "project" {
  type    = string
  default = "observatorio"
}

variable "stage" {
  type    = string
  default = "dev"
}

variable "region" {
  type    = string
  default = "us-east-1"
}

# O pipeline roda na EC2 compartilhada dos sites (huber, t3.small), gerida
# pelo repositório teacher; este projeto não tem EC2 própria.
variable "host_nome" {
  description = "Tag Name da EC2 compartilhada onde o ciclo roda via SSM"
  type        = string
  default     = "huber"
}

variable "host_instance_id" {
  description = "Vazio busca a EC2 pela tag Name (host_nome); o LocalStack informa um ID fixo"
  type        = string
  default     = ""
}

variable "host_role_nome" {
  description = "Role da EC2 compartilhada (instance profile huber-teacher-ec2)"
  type        = string
  default     = "huber-teacher-ec2"
}

variable "api_base_path" {
  description = "Prefixo do site na CloudFront"
  type        = string
  default     = "/gasolina"
}

variable "api_url_auth_type" {
  description = "AWS_IAM na AWS (só a CloudFront chama); NONE no LocalStack"
  type        = string
  default     = "AWS_IAM"
}

# Sem default: na AWS vem de TF_VAR_cloudfront_distribution_arn (variável do
# GitHub ou .env local); vazio removeria a permissão da CloudFront na Lambda.
variable "cloudfront_distribution_arn" {
  description = "CloudFront do site (www.leandrohuber.freeddns.org), dona da rota /gasolina"
  type        = string
}

# A conta tem cota de 10 execuções concorrentes e a AWS exige 10 sem reserva,
# então não dá para reservar. O cache da CloudFront segura o volume.
variable "api_reserved_concurrency" {
  type    = number
  default = -1
}

variable "api_url_id_local" {
  description = "ID fixo da Function URL no LocalStack (vazio na AWS)"
  type        = string
  default     = ""
}

variable "email_alertas" {
  description = "E-mail do alerta de orçamento (vazio não cria o alerta)"
  type        = string
  default     = ""
}

variable "usar_limite_papeis" {
  description = "Aplica a política-limite do bootstrap aos papéis (false no LocalStack)"
  type        = bool
  default     = true
}
