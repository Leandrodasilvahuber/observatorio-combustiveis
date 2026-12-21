output "bucket_name" {
  value = module.storage.bucket_name
}

output "api_url" {
  value = module.api.function_url
}

output "projeto_ciclo" {
  value = try(module.runner[0].projeto_ciclo, "")
}

output "api_origem_ssm_parameter" {
  value = module.api.origem_ssm_parameter
}
