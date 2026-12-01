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

variable "host_instance_id" {
  description = "EC2 compartilhada (huber) onde o ciclo roda via SSM"
  type        = string
}

variable "host_role_arn" {
  description = "Role da EC2 compartilhada; é ela quem assume o papel do pipeline"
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

variable "buildx_version" {
  type    = string
  default = "v0.37.2"
}

variable "permissions_boundary" {
  description = "ARN da política-limite dos papéis (null no LocalStack)"
  type        = string
  default     = null
}
