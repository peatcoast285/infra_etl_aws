# RDS PostgreSQL (specification "PostgreSQL and catalog"). EMULATOR
# CAPABILITY LIMITATION: LocalStack does not emulate RDS, so every resource
# here is created only when var.enable_rds_api is true. Local applies keep
# it false; the dev and prod contracts are covered by the native mocked
# tests in tests/data_platform.tftest.hcl (configuration evidence only, no
# AWS-runtime verification).

resource "aws_security_group" "postgres" {
  count = var.enable_rds_api ? 1 : 0

  name        = "${local.name_prefix}-postgres"
  description = "PostgreSQL: data cluster, Glue connection, and bootstrap path only"
  vpc_id      = local.vpc_id
  tags        = merge(local.tags, { Name = "${local.name_prefix}-postgres" })
}

resource "aws_vpc_security_group_ingress_rule" "postgres" {
  for_each = var.enable_rds_api ? local.postgres_clients : {}

  security_group_id            = aws_security_group.postgres[0].id
  referenced_security_group_id = each.value
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "PostgreSQL from ${each.key}"
  tags                         = local.tags
}

resource "aws_db_subnet_group" "postgres" {
  count = var.enable_rds_api ? 1 : 0

  name       = "${local.name_prefix}-postgres"
  subnet_ids = local.private_subnet_ids
  tags       = local.tags
}

# SSL is forced here (rds.force_ssl); clients verify the certificate and
# hostname. pg_stat_statements and pg_cron are preloaded for statement
# statistics and scheduled partition maintenance (pg_partman functions run
# from pg_cron); cron.database_name pins where pg_cron lives.
resource "aws_db_parameter_group" "postgres" {
  count = var.enable_rds_api ? 1 : 0

  name   = "${local.name_prefix}-postgres17"
  family = local.postgres_family
  tags   = local.tags

  parameter {
    name         = "rds.force_ssl"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "shared_preload_libraries"
    value        = "pg_stat_statements,pg_cron"
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "cron.database_name"
    value        = "postgres"
    apply_method = "pending-reboot"
  }
  parameter {
    name         = "log_connections"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "log_disconnections"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "log_lock_waits"
    value        = "1"
    apply_method = "immediate"
  }
  parameter {
    name         = "log_min_duration_statement"
    value        = "1000"
    apply_method = "immediate"
  }
}

resource "aws_iam_role" "rds_monitoring" {
  count = var.enable_rds_api ? 1 : 0

  name = "${local.name_prefix}-rds-monitoring"
  tags = local.tags
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "monitoring.rds.amazonaws.com" }
      Action    = "sts:AssumeRole"
    }]
  })
}

resource "aws_iam_role_policy_attachment" "rds_monitoring" {
  count = var.enable_rds_api ? 1 : 0

  role       = aws_iam_role.rds_monitoring[0].name
  policy_arn = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
}

resource "aws_db_instance" "postgres" {
  count = var.enable_rds_api ? 1 : 0

  identifier     = "${local.name_prefix}-postgres"
  engine         = "postgres"
  engine_version = local.postgres_version
  instance_class = local.rds.instance_class

  storage_type          = "gp3"
  allocated_storage     = local.rds.allocated_storage
  max_allocated_storage = local.rds.max_allocated_storage
  storage_encrypted     = true
  kms_key_id            = local.foundation_key_arn

  multi_az               = local.rds.multi_az
  publicly_accessible    = false
  db_subnet_group_name   = aws_db_subnet_group.postgres[0].name
  vpc_security_group_ids = [aws_security_group.postgres[0].id]
  parameter_group_name   = aws_db_parameter_group.postgres[0].name

  # RDS-managed master secret, limited to bootstrap. No initial database:
  # the bootstrap job creates the logical databases and roles.
  username                      = "qt_master"
  manage_master_user_password   = true
  master_user_secret_kms_key_id = local.foundation_key_arn

  # Minor upgrades are automatic; major upgrades are manual (with a
  # pre-upgrade snapshot).
  auto_minor_version_upgrade  = true
  allow_major_version_upgrade = false

  backup_retention_period   = local.rds.backup_retention_days
  copy_tags_to_snapshot     = true
  deletion_protection       = local.rds.protected
  skip_final_snapshot       = !local.rds.protected
  final_snapshot_identifier = local.rds.protected ? "${local.name_prefix}-postgres-final" : null

  enabled_cloudwatch_logs_exports = ["postgresql"]

  monitoring_interval                   = 60
  monitoring_role_arn                   = aws_iam_role.rds_monitoring[0].arn
  database_insights_mode                = "standard"
  performance_insights_enabled          = true
  performance_insights_retention_period = 7
  performance_insights_kms_key_id       = local.foundation_key_arn

  tags = local.tags

  # Terraform cannot make prevent_destroy conditional, so dev carries the
  # same lifecycle guard as prod (the specification requires it for prod).
  # Dev teardown: remove this line deliberately first.
  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_cloudwatch_metric_alarm" "postgres_connections" {
  count = var.enable_rds_api ? 1 : 0

  alarm_name          = "${local.name_prefix}-postgres-connections-70pct"
  alarm_description   = "PostgreSQL connection usage above 70 percent of max_connections"
  namespace           = "AWS/RDS"
  metric_name         = "DatabaseConnections"
  statistic           = "Maximum"
  period              = 300
  evaluation_periods  = 2
  comparison_operator = "GreaterThanThreshold"
  threshold           = local.connection_alarm_threshold
  treat_missing_data  = "notBreaching"
  alarm_actions       = var.alarm_action_arns
  dimensions = {
    DBInstanceIdentifier = aws_db_instance.postgres[0].identifier
  }
  tags = local.tags
}
