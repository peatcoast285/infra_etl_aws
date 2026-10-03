# Native Terraform contract tests for terraform/data-platform (task #13).
#
# Scope: the ACTUAL resource graph under the mocked AWS provider (never
# source text). Run inside the pinned Terraform 1.16.1 image from
# terraform/data-platform after `terraform init -backend=false`:
#
#   terraform test -no-color
#
# The foundation remote state is overridden with deterministic dummy
# outputs, so no network, credentials, real state, or AWS API is touched.
# RDS is not emulated by LocalStack: these mocked runs are the only
# evidence for the dev and prod RDS contracts, i.e. configuration evidence
# only, never AWS-runtime verification.
#
# Each independent apply run has its own state_key so the dev, prod, and
# gated-off applies never share root test state (prevent_destroy on the RDS
# instance would otherwise reject the gated-off run's destroy).
#
# Task #14 adds the EKS data cluster: dev and prod EKS contract plans, the
# launch-template-off LocalStack shape (asserted inside local_shape), and
# negative plans for the admin CIDR validation and the dev/prod account guard.
# Every apply run also creates the EKS resources under the mock; the prod
# runs therefore set prod_account_id equal to account_id.
#
# Expected: 14 runs — dev and prod mocked RDS applies, one gated-off apply
# (the LocalStack shape: secrets only, no RDS), two EKS contract plans, the
# exporter-role plan, and eight negative plans (variable validation and the
# account guard).

mock_provider "aws" {
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::000000000000:role/mock-rds-monitoring"
    }
  }
  mock_resource "aws_launch_template" {
    defaults = {
      id = "lt-0123456789abcdef0"
    }
  }
  mock_resource "aws_secretsmanager_secret" {
    defaults = {
      arn = "arn:aws:secretsmanager:us-east-1:000000000000:secret:mock-app-secret"
    }
  }
}

override_data {
  target = data.terraform_remote_state.foundation
  values = {
    outputs = {
      foundation_key_arn = "arn:aws:kms:us-east-1:000000000000:key/mock-foundation-key"
      vpc_id             = "vpc-0123456789abcdef0"
      private_subnet_ids = ["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"]
    }
  }
}

variables {
  account_id                        = "000000000000"
  project                           = "qt-data"
  owner                             = "fixture"
  classification                    = "confidential"
  aws_region                        = "us-east-1"
  data_cluster_security_group_id    = "sg-00000000000000001"
  glue_connection_security_group_id = "sg-00000000000000002"
  bootstrap_security_group_id       = "sg-00000000000000003"
  admin_cidrs                       = ["203.0.113.0/24"]
  admin_role_arn                    = "arn:aws:iam::000000000000:role/fixture-admin"
  prod_account_id                   = "111111111111"
  # Explicit so the wrapper's -var-file=local.tfvars (launch template off,
  # one local node) never leaks into the dev/prod contract runs.
  enable_node_launch_template = true
  system_node_scaling         = null
}

run "dev_rds_contract" {
  command   = apply
  state_key = "dev_rds"

  variables {
    environment    = "dev"
    enable_rds_api = true
  }

  # Specification: PostgreSQL 17.11, db.t4g.medium, gp3 50 -> 200 GiB,
  # single-AZ, seven-day backups, automatic minor upgrades, no deletion
  # protection or final snapshot in dev.
  assert {
    condition = (
      aws_db_instance.postgres[0].engine == "postgres" &&
      aws_db_instance.postgres[0].engine_version == "17.11" &&
      aws_db_instance.postgres[0].instance_class == "db.t4g.medium" &&
      aws_db_instance.postgres[0].storage_type == "gp3" &&
      aws_db_instance.postgres[0].allocated_storage == 50 &&
      aws_db_instance.postgres[0].max_allocated_storage == 200 &&
      aws_db_instance.postgres[0].multi_az == false &&
      aws_db_instance.postgres[0].backup_retention_period == 7
    )
    error_message = "dev RDS must be PostgreSQL 17.11 db.t4g.medium gp3 50->200 GiB single-AZ with 7-day backups."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].deletion_protection == false &&
      aws_db_instance.postgres[0].skip_final_snapshot == true &&
      aws_db_instance.postgres[0].final_snapshot_identifier == null
    )
    error_message = "dev RDS must not enable deletion protection or a final snapshot."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].auto_minor_version_upgrade == true &&
      aws_db_instance.postgres[0].allow_major_version_upgrade == false &&
      aws_db_instance.postgres[0].publicly_accessible == false &&
      aws_db_instance.postgres[0].storage_encrypted == true &&
      aws_db_instance.postgres[0].kms_key_id == "arn:aws:kms:us-east-1:000000000000:key/mock-foundation-key"
    )
    error_message = "RDS must allow minor upgrades only, be private, and use the foundation KMS key."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].manage_master_user_password == true &&
      aws_db_instance.postgres[0].master_user_secret_kms_key_id == "arn:aws:kms:us-east-1:000000000000:key/mock-foundation-key" &&
      aws_db_instance.postgres[0].password == null
    )
    error_message = "The master credential must be the RDS-managed secret (no password in configuration)."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].enabled_cloudwatch_logs_exports == toset(["postgresql"]) &&
      aws_db_instance.postgres[0].monitoring_interval == 60 &&
      aws_db_instance.postgres[0].monitoring_role_arn == "arn:aws:iam::000000000000:role/mock-rds-monitoring" &&
      aws_db_instance.postgres[0].database_insights_mode == "standard" &&
      aws_db_instance.postgres[0].performance_insights_enabled == true &&
      aws_db_instance.postgres[0].performance_insights_retention_period == 7
    )
    error_message = "PostgreSQL log export, enhanced monitoring, and Database Insights Standard must be enabled."
  }
  assert {
    condition = (
      aws_db_parameter_group.postgres[0].family == "postgres17" &&
      aws_db_instance.postgres[0].parameter_group_name == aws_db_parameter_group.postgres[0].name
    )
    error_message = "The instance must use the postgres17 parameter group."
  }
  assert {
    condition = {
      for p in aws_db_parameter_group.postgres[0].parameter : p.name => p.value
      } == {
      "rds.force_ssl"              = "1"
      "shared_preload_libraries"   = "pg_stat_statements,pg_cron"
      "cron.database_name"         = "postgres"
      "log_connections"            = "1"
      "log_disconnections"         = "1"
      "log_lock_waits"             = "1"
      "log_min_duration_statement" = "1000"
    }
    error_message = "Parameter group must force SSL, preload statistics and scheduling, and log connections, disconnections, lock waits, and 1 s slow queries."
  }
  assert {
    condition = (
      length(aws_vpc_security_group_ingress_rule.postgres) == 3 &&
      alltrue([for r in aws_vpc_security_group_ingress_rule.postgres : r.from_port == 5432 && r.to_port == 5432 && r.ip_protocol == "tcp" && r.cidr_ipv4 == null]) &&
      toset([for r in aws_vpc_security_group_ingress_rule.postgres : r.referenced_security_group_id]) == toset([
        var.data_cluster_security_group_id, var.glue_connection_security_group_id, var.bootstrap_security_group_id
      ])
    )
    error_message = "PostgreSQL must accept traffic only from the data cluster, Glue connection, and bootstrap security groups."
  }
  assert {
    condition = (
      aws_cloudwatch_metric_alarm.postgres_connections[0].metric_name == "DatabaseConnections" &&
      aws_cloudwatch_metric_alarm.postgres_connections[0].namespace == "AWS/RDS" &&
      aws_cloudwatch_metric_alarm.postgres_connections[0].threshold == 315
    )
    error_message = "dev connection alarm must fire at 70 percent of 450 connections (db.t4g.medium)."
  }
}

run "prod_rds_contract" {
  command   = apply
  state_key = "prod_rds"

  variables {
    environment     = "prod"
    enable_rds_api  = true
    prod_account_id = "000000000000"
  }

  # Specification: db.r7g.large, gp3 100 GiB -> 1 TiB, Multi-AZ, 35-day
  # backups, deletion protection and a final snapshot.
  assert {
    condition = (
      aws_db_instance.postgres[0].engine_version == "17.11" &&
      aws_db_instance.postgres[0].instance_class == "db.r7g.large" &&
      aws_db_instance.postgres[0].storage_type == "gp3" &&
      aws_db_instance.postgres[0].allocated_storage == 100 &&
      aws_db_instance.postgres[0].max_allocated_storage == 1024 &&
      aws_db_instance.postgres[0].multi_az == true &&
      aws_db_instance.postgres[0].backup_retention_period == 35
    )
    error_message = "prod RDS must be PostgreSQL 17.11 db.r7g.large gp3 100->1024 GiB Multi-AZ with 35-day backups."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].deletion_protection == true &&
      aws_db_instance.postgres[0].skip_final_snapshot == false &&
      aws_db_instance.postgres[0].final_snapshot_identifier == "qt-data-prod-postgres-final"
    )
    error_message = "prod RDS must enable deletion protection and a final snapshot."
  }
  assert {
    condition = (
      aws_db_instance.postgres[0].auto_minor_version_upgrade == true &&
      aws_db_instance.postgres[0].allow_major_version_upgrade == false &&
      aws_db_instance.postgres[0].database_insights_mode == "standard" &&
      aws_db_instance.postgres[0].monitoring_interval == 60 &&
      aws_db_instance.postgres[0].enabled_cloudwatch_logs_exports == toset(["postgresql"])
    )
    error_message = "prod RDS must keep minor upgrades, Database Insights Standard, enhanced monitoring, and log export."
  }
  assert {
    condition     = aws_cloudwatch_metric_alarm.postgres_connections[0].threshold == 1261
    error_message = "prod connection alarm must fire at 70 percent of 1802 connections (db.r7g.large)."
  }
  assert {
    condition     = aws_db_parameter_group.postgres[0].family == "postgres17" && length(aws_db_parameter_group.postgres[0].parameter) == 7
    error_message = "prod must use the same postgres17 parameter group contract."
  }
}

# The LocalStack shape: no RDS resources, only the generated, KMS-encrypted
# application credentials (plus the local-only exporter role).
run "local_shape_secrets_only" {
  command   = apply
  state_key = "local_shape"

  variables {
    environment                 = "dev"
    enable_rds_api              = false
    enable_exporter_role        = true
    enable_node_launch_template = false
    system_node_scaling         = { min = 1, desired = 1, max = 1 }
  }

  # LocalStack EKS: no launch template (emulator limitation) and the
  # local one-node substitute for the dev scaling.
  assert {
    condition = (
      length(aws_launch_template.eks_node) == 0 &&
      length(aws_eks_node_group.system.launch_template) == 0 &&
      aws_eks_node_group.system.scaling_config[0].min_size == 1 &&
      aws_eks_node_group.system.scaling_config[0].desired_size == 1 &&
      aws_eks_node_group.system.scaling_config[0].max_size == 1
    )
    error_message = "enable_node_launch_template = false must create no launch template; system_node_scaling overrides the node counts."
  }

  assert {
    condition = (
      length(aws_db_instance.postgres) == 0 &&
      length(aws_db_parameter_group.postgres) == 0 &&
      length(aws_security_group.postgres) == 0 &&
      length(aws_cloudwatch_metric_alarm.postgres_connections) == 0 &&
      length(aws_iam_role.rds_monitoring) == 0
    )
    error_message = "enable_rds_api = false must create no RDS-related resource."
  }
  assert {
    condition = (
      toset(keys(aws_secretsmanager_secret.app)) == toset(["airflow", "datahub", "iceberg", "exporter"]) &&
      toset(keys(random_password.app)) == toset(["airflow", "datahub", "iceberg", "exporter"]) &&
      alltrue([for s in aws_secretsmanager_secret.app : s.kms_key_id == "arn:aws:kms:us-east-1:000000000000:key/mock-foundation-key"])
    )
    error_message = "One KMS-encrypted generated secret per application role is required."
  }
  assert {
    condition = (
      aws_secretsmanager_secret.app["airflow"].name == "qt-data/dev/postgres/airflow" &&
      aws_secretsmanager_secret.app["iceberg"].name == "qt-data/dev/postgres/iceberg" &&
      alltrue([for p in random_password.app : p.length == 32 && p.special == false])
    )
    error_message = "Secret names follow <project>/<env>/postgres/<role>; passwords are 32 alphanumeric characters."
  }
  assert {
    condition = (
      jsondecode(aws_secretsmanager_secret_version.app["iceberg"].secret_string).username == "iceberg" &&
      jsondecode(aws_secretsmanager_secret_version.app["iceberg"].secret_string).dbname == "iceberg_catalog" &&
      jsondecode(aws_secretsmanager_secret_version.app["datahub"].secret_string).dbname == "datahub" &&
      jsondecode(aws_secretsmanager_secret_version.app["airflow"].secret_string).dbname == "airflow" &&
      jsondecode(aws_secretsmanager_secret_version.app["exporter"].secret_string).username == "exporter" &&
      jsondecode(aws_secretsmanager_secret_version.app["airflow"].secret_string).password == random_password.app["airflow"].result
    )
    error_message = "Each secret carries its role username, its own database, and the generated password."
  }
}

run "dev_eks_contract" {
  command = plan

  variables {
    environment = "dev"
  }

  assert {
    condition = (
      aws_eks_cluster.main.name == "qt-data-dev-data" &&
      aws_eks_cluster.main.version == "1.35" &&
      aws_eks_cluster.main.access_config[0].authentication_mode == "API" &&
      aws_eks_cluster.main.access_config[0].bootstrap_cluster_creator_admin_permissions == false &&
      aws_eks_cluster.main.vpc_config[0].endpoint_private_access == true &&
      aws_eks_cluster.main.vpc_config[0].endpoint_public_access == true &&
      aws_eks_cluster.main.vpc_config[0].public_access_cidrs == toset(["203.0.113.0/24"]) &&
      aws_eks_cluster.main.enabled_cluster_log_types == toset(["api", "audit", "authenticator"]) &&
      aws_eks_cluster.main.encryption_config[0].provider[0].key_arn == "arn:aws:kms:us-east-1:000000000000:key/mock-foundation-key" &&
      aws_eks_cluster.main.encryption_config[0].resources == toset(["secrets"])
    )
    error_message = "EKS must be 1.35, API auth mode, private+public endpoint restricted to admin_cidrs, three log types, secrets encrypted with the foundation key."
  }
  assert {
    condition = (
      aws_eks_node_group.system.node_group_name == "system" &&
      aws_eks_node_group.system.instance_types == tolist(["m7i.large"]) &&
      aws_eks_node_group.system.ami_type == "AL2023_x86_64_STANDARD" &&
      aws_eks_node_group.system.scaling_config[0].min_size == 1 &&
      aws_eks_node_group.system.scaling_config[0].desired_size == 2 &&
      aws_eks_node_group.system.scaling_config[0].max_size == 3 &&
      aws_eks_node_group.system.labels == tomap({ workload = "system" }) &&
      length(aws_eks_node_group.system.taint) == 1 &&
      one(aws_eks_node_group.system.taint).key == "workload" &&
      one(aws_eks_node_group.system.taint).value == "system" &&
      one(aws_eks_node_group.system.taint).effect == "NO_SCHEDULE" &&
      aws_eks_node_group.system.subnet_ids == toset(["subnet-0123456789abcdef0", "subnet-0123456789abcdef1"])
    )
    error_message = "dev system node group: m7i.large AL2023 1/2/3 in the private subnets with label and taint workload=system."
  }
  assert {
    condition = (
      length(aws_launch_template.eks_node) == 1 &&
      aws_launch_template.eks_node[0].metadata_options[0].http_tokens == "required" &&
      aws_launch_template.eks_node[0].metadata_options[0].http_put_response_hop_limit == 1 &&
      length(aws_eks_node_group.system.launch_template) == 1
    )
    error_message = "With enable_node_launch_template = true nodes must enforce IMDSv2 with hop limit 1 through the attached launch template."
  }
  assert {
    condition = (
      aws_eks_addon.pod_identity_agent.addon_name == "eks-pod-identity-agent" &&
      aws_eks_access_entry.admin.principal_arn == "arn:aws:iam::000000000000:role/fixture-admin" &&
      aws_eks_access_policy_association.admin.policy_arn == "arn:aws:eks::aws:cluster-access-policy/AmazonEKSClusterAdminPolicy" &&
      aws_eks_access_policy_association.admin.access_scope[0].type == "cluster" &&
      aws_eks_pod_identity_association.karpenter.namespace == "kube-system" &&
      aws_eks_pod_identity_association.karpenter.service_account == "karpenter"
    )
    error_message = "Pod Identity agent add-on, cluster-admin access entry and the Karpenter pod identity association are required."
  }
  assert {
    condition = (
      jsondecode(aws_iam_role.karpenter_controller.assume_role_policy).Statement[0].Principal.Service == "pods.eks.amazonaws.com" &&
      jsondecode(aws_iam_role.karpenter_controller.assume_role_policy).Statement[0].Action == ["sts:AssumeRole", "sts:TagSession"] &&
      toset(keys(aws_iam_role_policy_attachment.eks_node)) == toset(["AmazonEKSWorkerNodePolicy", "AmazonEKS_CNI_Policy", "AmazonEC2ContainerRegistryReadOnly"]) &&
      aws_iam_role_policy_attachment.eks_cluster.policy_arn == "arn:aws:iam::aws:policy/AmazonEKSClusterPolicy"
    )
    error_message = "Karpenter role must trust pods.eks.amazonaws.com (AssumeRole + TagSession); node and cluster roles carry only the minimal managed policies."
  }
}

run "prod_eks_contract" {
  command = plan

  variables {
    environment     = "prod"
    prod_account_id = "000000000000"
  }

  assert {
    condition = (
      aws_eks_cluster.main.name == "qt-data-prod-data" &&
      aws_eks_cluster.main.version == "1.35" &&
      aws_eks_cluster.main.access_config[0].authentication_mode == "API"
    )
    error_message = "prod EKS must be 1.35 with API authentication mode."
  }
  assert {
    condition = (
      aws_eks_node_group.system.instance_types == tolist(["m7i.large"]) &&
      aws_eks_node_group.system.ami_type == "AL2023_x86_64_STANDARD" &&
      aws_eks_node_group.system.scaling_config[0].min_size == 3 &&
      aws_eks_node_group.system.scaling_config[0].desired_size == 3 &&
      aws_eks_node_group.system.scaling_config[0].max_size == 5 &&
      aws_eks_node_group.system.labels == tomap({ workload = "system" }) &&
      one(aws_eks_node_group.system.taint).key == "workload" &&
      one(aws_eks_node_group.system.taint).value == "system" &&
      one(aws_eks_node_group.system.taint).effect == "NO_SCHEDULE"
    )
    error_message = "prod system node group: m7i.large AL2023 3/3/5 with label and taint workload=system."
  }
  assert {
    condition = (
      aws_launch_template.eks_node[0].metadata_options[0].http_tokens == "required" &&
      aws_launch_template.eks_node[0].metadata_options[0].http_put_response_hop_limit == 1 &&
      length(aws_eks_node_group.system.launch_template) == 1
    )
    error_message = "prod nodes must enforce IMDSv2 with hop limit 1 through the attached launch template."
  }
}

run "exporter_role_off_by_default" {
  command = plan

  variables {
    environment          = "dev"
    enable_exporter_role = false
  }

  assert {
    condition     = toset(keys(aws_secretsmanager_secret.app)) == toset(["airflow", "datahub", "iceberg"])
    error_message = "AWS environments create only the airflow, datahub, and iceberg application roles."
  }
}

run "invalid_environment_rejected" {
  command = plan

  variables {
    environment = "staging"
  }

  expect_failures = [var.environment]
}

run "invalid_security_group_rejected" {
  command = plan

  variables {
    environment                    = "dev"
    data_cluster_security_group_id = "not-a-security-group"
  }

  expect_failures = [var.data_cluster_security_group_id]
}

run "empty_owner_rejected" {
  command = plan

  variables {
    environment = "dev"
    owner       = " "
  }

  expect_failures = [var.owner]
}

run "open_admin_cidr_rejected" {
  command = plan

  variables {
    environment = "dev"
    admin_cidrs = ["203.0.113.0/24", "0.0.0.0/0"]
  }

  expect_failures = [var.admin_cidrs]
}

run "empty_admin_cidrs_rejected" {
  command = plan

  variables {
    environment = "dev"
    admin_cidrs = []
  }

  expect_failures = [var.admin_cidrs]
}

run "malformed_admin_cidr_rejected" {
  command = plan

  variables {
    environment = "dev"
    admin_cidrs = ["203.0.113.0"]
  }

  expect_failures = [var.admin_cidrs]
}

# Environment/account guard, both wrong directions.
run "dev_in_prod_account_rejected" {
  command = plan

  variables {
    environment     = "dev"
    prod_account_id = "000000000000"
  }

  expect_failures = [aws_eks_cluster.main]
}

run "prod_outside_prod_account_rejected" {
  command = plan

  variables {
    environment     = "prod"
    prod_account_id = "111111111111"
  }

  expect_failures = [aws_eks_cluster.main]
}
