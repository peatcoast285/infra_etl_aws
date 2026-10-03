output "app_secret_arns" {
  value       = { for role, secret in aws_secretsmanager_secret.app : role => secret.arn }
  description = "Secrets Manager ARNs of the generated application credentials, by role."
}

output "app_secret_names" {
  value       = { for role, secret in aws_secretsmanager_secret.app : role => secret.name }
  description = "Secrets Manager names of the generated application credentials, by role."
}

output "postgres_endpoint" {
  value       = one(aws_db_instance.postgres[*].address)
  description = "RDS endpoint address (null when RDS is not applied, e.g. LocalStack)."
}

output "postgres_master_secret_arn" {
  value       = try(aws_db_instance.postgres[0].master_user_secret[0].secret_arn, null)
  description = "RDS-managed master secret ARN (bootstrap only; null when RDS is not applied)."
}
