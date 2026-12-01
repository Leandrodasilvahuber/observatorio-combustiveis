output "instance_id" {
  description = "EC2 compartilhada onde o ciclo roda"
  value       = var.host_instance_id
}

output "documento_ciclo" {
  value = aws_ssm_document.ciclo.name
}

output "schedule_name" {
  value = aws_scheduler_schedule.ciclo.name
}

output "host_role_arn" {
  value = aws_iam_role.host.arn
}
