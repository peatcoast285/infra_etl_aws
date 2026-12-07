# Application credentials: Terraform generates one password per application
# role and stores it in a KMS-encrypted Secrets Manager secret. No secret
# value exists in committed configuration. The RDS-managed master secret
# (postgres.tf) is separate and limited to bootstrap. Passwords are rotated
# manually on a 180-day operational schedule
# (`terraform apply -replace=random_password.app["<role>"]`, then re-run the
# bootstrap job so the database role follows the secret).
#
# Alphanumeric only: the values are embedded in JDBC/SQLAlchemy URLs.
resource "random_password" "app" {
  for_each = local.app_roles

  length  = 32
  special = false
}

resource "aws_secretsmanager_secret" "app" {
  for_each = local.app_roles

  name                    = "${var.project}/${var.environment}/postgres/${each.key}"
  description             = "PostgreSQL application credential for ${each.key} (${local.name_prefix})"
  kms_key_id              = local.foundation_key_arn
  recovery_window_in_days = var.environment == "prod" ? 30 : 0
  tags                    = local.tags
}

resource "aws_secretsmanager_secret_version" "app" {
  for_each = local.app_roles

  secret_id = aws_secretsmanager_secret.app[each.key].id
  secret_string = jsonencode({
    engine   = "postgres"
    username = each.value.username
    password = random_password.app[each.key].result
    dbname   = each.value.database
  })
}
