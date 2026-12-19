variable "project" {
  type    = string
  default = "observatorio"
}

# Nome fixo: a role do CI (infra/bootstrap, github-efemero-observatorio) só alcança observatorio-efemero-*
variable "stage" {
  type    = string
  default = "efemero"
}

variable "region" {
  type    = string
  default = "us-east-1"
}
