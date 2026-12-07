# Derived environment contracts. Dev and prod differ only through these
# locals and the validated variables; no resource block hardcodes an
# environment branch except where the specification demands one
# (NAT topology and prod-only CloudTrail data events).

locals {
  name_prefix = "${var.project}-${var.environment}"

  tags = {
    project        = var.project
    environment    = var.environment
    owner          = var.owner
    classification = var.classification
  }

  # NAT topology contract: dev = one shared NAT gateway; prod = one NAT
  # gateway per availability zone.
  nat_gateway_count = var.environment == "dev" ? 1 : length(var.availability_zones)

  # Subnet layout: /20 slices of the environment /16. Public subnets use
  # indices 0..N-1; private subnets use indices 8..N+7 so public and
  # private ranges never overlap for up to three zones.
  public_subnet_cidrs  = [for i, az in var.availability_zones : cidrsubnet(var.vpc_cidr, 4, i)]
  private_subnet_cidrs = [for i, az in var.availability_zones : cidrsubnet(var.vpc_cidr, 4, i + 8)]

  # Bucket naming contract: project-environment-account-purpose. The shared
  # Terraform state bucket is owned by terraform/bootstrap and is NOT
  # re-created here.
  warehouse_bucket_name = "${var.project}-${var.environment}-${var.account_id}-warehouse"
  platform_bucket_name  = "${var.project}-${var.environment}-${var.account_id}-platform"

  # Platform bucket operational prefixes. Only these current-version
  # expirations exist; everything else keeps current objects indefinitely.
  prefix_glue_tmp     = "glue/tmp/"
  prefix_spark_ui     = "spark-ui/"
  prefix_airflow_logs = "airflow/logs/"
  prefix_glue_jobs    = "glue/jobs/"
  prefix_releases     = "releases/"
  prefix_audit_logs   = "audit/"

  # Retention contract (days). Null overrides fall back to the per-env spec.
  airflow_log_retention_days = var.environment == "dev" ? 30 : 90

  warehouse_noncurrent_days = var.environment == "dev" ? 30 : 365
  platform_noncurrent_days  = var.environment == "dev" ? 30 : 90

  glue_tmp_retention_days = 14
  spark_ui_retention_days = 14

  multipart_abort_days = 7

  # CloudTrail identity. The ARN is constructed from validated inputs so the
  # KMS key policy and bucket policy can scope delivery without creating a
  # graph cycle against the trail resource itself.
  trail_name = "${local.name_prefix}-trail"
  trail_arn  = "arn:aws:cloudtrail:${var.aws_region}:${var.account_id}:trail/${local.trail_name}"

  # Budget alert contract: 50% actual, 80% forecast, 100% actual,
  # 120% actual. Fixed by specification; not tunable per environment.
  budget_notifications = {
    actual-50 = {
      notification_type   = "ACTUAL"
      comparison_operator = "GREATER_THAN"
      threshold           = 50
    }
    forecast-80 = {
      notification_type   = "FORECASTED"
      comparison_operator = "GREATER_THAN"
      threshold           = 80
    }
    actual-100 = {
      notification_type   = "ACTUAL"
      comparison_operator = "GREATER_THAN"
      threshold           = 100
    }
    actual-120 = {
      notification_type   = "ACTUAL"
      comparison_operator = "GREATER_THAN"
      threshold           = 120
    }
  }
}
