locals {
  name_prefix = "${var.project}-${var.environment}"

  tags = {
    project        = var.project
    environment    = var.environment
    owner          = var.owner
    classification = var.classification
  }

  # Foundation layer (read-only).
  foundation_key_arn = data.terraform_remote_state.foundation.outputs.foundation_key_arn
  vpc_id             = data.terraform_remote_state.foundation.outputs.vpc_id
  private_subnet_ids = data.terraform_remote_state.foundation.outputs.private_subnet_ids

  # RDS contract (specification "PostgreSQL and catalog"). Memory is the
  # instance-class RAM in bytes, used only for the connection alarm below.
  postgres_version = "17.11"
  postgres_family  = "postgres17"

  rds = {
    dev = {
      instance_class        = "db.t4g.medium"
      memory_bytes          = 4 * 1024 * 1024 * 1024
      allocated_storage     = 50
      max_allocated_storage = 200
      multi_az              = false
      backup_retention_days = 7
      protected             = false
    }
    prod = {
      instance_class        = "db.r7g.large"
      memory_bytes          = 16 * 1024 * 1024 * 1024
      allocated_storage     = 100
      max_allocated_storage = 1024
      multi_az              = true
      backup_retention_days = 35
      protected             = true
    }
  }[var.environment]

  # RDS PostgreSQL default max_connections is LEAST(DBInstanceClassMemory /
  # 9531392, 5000). The alarm fires at 70 percent of it. ponytail: uses the
  # nominal instance memory (RDS reserves some for the OS, so real max is a
  # little lower); pin max_connections in the parameter group if that
  # matters, which the specification defers until evidence.
  max_connections            = min(floor(local.rds.memory_bytes / 9531392), 5000)
  connection_alarm_threshold = floor(local.max_connections * 0.7)

  # Application roles, one logical database and one generated secret each.
  # The iceberg role is the JDBC catalog identity (catalog name qt_data,
  # schema V1); the exporter is local-only (see enable_exporter_role).
  app_roles = merge(
    {
      airflow = { username = "airflow", database = "airflow" }
      datahub = { username = "datahub", database = "datahub" }
      iceberg = { username = "iceberg", database = "iceberg_catalog" }
    },
    var.enable_exporter_role ? { exporter = { username = "exporter", database = "postgres" } } : {}
  )

  # RDS accepts database traffic only from these three sources.
  postgres_clients = {
    data-cluster    = var.data_cluster_security_group_id
    glue-connection = var.glue_connection_security_group_id
    bootstrap       = var.bootstrap_security_group_id
  }

  # EKS data cluster (specification "Kubernetes capacity and storage"):
  # system node-group scaling per environment. var.system_node_scaling is a
  # local-only substitute (see local.tfvars.example).
  eks_version = "1.35"

  eks_system_nodes = coalesce(var.system_node_scaling, {
    dev  = { min = 1, desired = 2, max = 3 }
    prod = { min = 3, desired = 3, max = 5 }
  }[var.environment])
}
