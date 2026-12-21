output "projeto_ciclo" {
  description = "Projeto do CodeBuild que roda o ciclo"
  value       = aws_codebuild_project.ciclo.name
}

output "schedule_name" {
  value = aws_scheduler_schedule.ciclo.name
}

output "ciclo_role_arn" {
  value = aws_iam_role.ciclo.arn
}
