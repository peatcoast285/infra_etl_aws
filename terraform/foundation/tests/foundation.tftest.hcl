# Native Terraform contract tests for terraform/foundation (task #12).
#
# Scope: the ACTUAL resource graph under the mocked AWS provider — never
# source text, never implementation locals alone. Policy documents in this
# root are jsonencode expressions, so mocked runs see the real policy JSON
# in each resource's .policy attribute; no policy JSON is mocked or faked.
#
# Run (inside the pinned Terraform 1.16.1 / provider AWS 6.66.0 image, from
# terraform/foundation after `terraform init -backend=false`):
#
#   terraform test -no-color
#
# Terraform 1.16.1 tftest schema notes (pinned internal/configs/test_file.go
# accepts run/provider/mock_provider/variable/variables/overrides only):
#   - There is NO top-level locals block in test files. Shared root input
#     values live in the file-level variables block; environment-specific
#     values (environment/CIDR/AZs/capability flag) are per-run variables.
#   - override_resource computed values are literal constants per
#     environment; assertions reference ROOT var.* or the actual (possibly
#     overridden) resource attributes, never fixture aliases.
#   - Each independent mocked apply run gets its own state_key so dev/prod
#     applies never share root test state and never attempt to replace
#     prevent_destroy buckets/key across runs. No lifecycle weakening and
#     no skip_cleanup.
#   - AWS provider 6.66 schema: aws_s3_bucket_server_side_encryption_
#     configuration .rule is a SET (accessed with one()); CloudTrail
#     event_selector/data_resource, ownership_controls .rule, versioning_
#     configuration, lifecycle .rule, and ECR scanning/encryption blocks
#     are LISTs (indexes legal); budget notification is a SET (iterated /
#     set-compared, never index-addressed).
#   - Policy statements are selected by Sid with one([for ...]) filters; no
#     assertion depends on JSON serialization order or a rigid statement
#     count, so a future legitimate additional service statement does not
#     require rewriting these tests as long as the required scoped
#     permissions stay exact. All semantic deny/allow conditions are kept.
#
# The backend override example is never activated here; all runs use the
# file-level mock_provider, so no network, credentials, real state, or AWS
# API is touched. Computed attributes that cross resource seams (KMS
# ARN/key id, bucket id/ARN, trail ARN) are overridden to deterministic
# dummy values; explicit arguments, tag fields, notification configuration,
# and all policy JSON stay real.
#
# Expected: 12 runs — 4 positive (dev/prod full-contract mocked apply,
# dev/prod capability-flag-false mocked apply) and 8 negative variable
# validation plan runs with expect_failures. LocalStack does not support
# the Budgets API, so the mocked budget contract here is configuration
# evidence only: no AWS parity and no alert delivery is claimed.

# Mocked computed ARNs: the mock provider otherwise returns random strings
# for computed attributes, and provider-side ARN validation rejects them for
# every argument that must be a valid ARN (aws_cloudtrail kms_key_id /
# cloud_watch_logs_group_arn / cloud_watch_logs_role_arn, aws_flow_log
# log_destination / iam_role_arn, aws_cloudwatch_log_group kms_key_id, and
# the ECR/SSE key references). These defaults are literal dummy ARNs in the
# fixed dummy account 000000000000 and region us-east-1. Per-run
# override_resource blocks below still pin the environment-specific
# literals where an assertion checks an exact value; overrides win.
mock_provider "aws" {
  mock_resource "aws_kms_key" {
    defaults = {
      arn = "arn:aws:kms:us-east-1:000000000000:key/mock-foundation-key"
    }
  }
  mock_resource "aws_cloudwatch_log_group" {
    defaults = {
      arn = "arn:aws:logs:us-east-1:000000000000:log-group:/qt-data/mock/foundation"
    }
  }
  mock_resource "aws_iam_role" {
    defaults = {
      arn = "arn:aws:iam::000000000000:role/mock-foundation-role"
    }
  }
}

# Common ROOT input values (dummy). Environment, vpc_cidr,
# availability_zones, and enable_budgets_api are set per run. account
# 000000000000 is the fixed local dummy; the email is never a real
# recipient.
variables {
  account_id                = "000000000000"
  project                   = "qt-data"
  owner                     = "fixture"
  classification            = "confidential"
  aws_region                = "us-east-1"
  budget_amount             = 100
  budget_notification_email = "budgets@example.invalid"
}

# ---------------------------------------------------------------------------
# Positive: dev full contract (native mocked apply, isolated state_key).
# ---------------------------------------------------------------------------
run "dev_full_contract" {
  command   = apply
  state_key = "dev_full_contract"

  variables {
    environment        = "dev"
    vpc_cidr           = "10.10.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b"]
    enable_budgets_api = true
  }

  # Deterministic computed attributes at the resource seams only (literal
  # constants per environment). Policy JSON, tags, and all explicit
  # arguments stay actual configuration.
  override_resource {
    target = aws_kms_key.foundation
    values = {
      id     = "foundation-dev-test-key"
      key_id = "foundation-dev-test-key"
      arn    = "arn:aws:kms:us-east-1:000000000000:key/foundation-dev-test-key"
    }
  }
  override_resource {
    target = aws_s3_bucket.warehouse
    values = {
      id  = "qt-data-dev-000000000000-warehouse"
      arn = "arn:aws:s3:::qt-data-dev-000000000000-warehouse"
    }
  }
  override_resource {
    target = aws_s3_bucket.platform
    values = {
      id  = "qt-data-dev-000000000000-platform"
      arn = "arn:aws:s3:::qt-data-dev-000000000000-platform"
    }
  }
  override_resource {
    target = aws_cloudtrail.main
    values = {
      arn = "arn:aws:cloudtrail:us-east-1:000000000000:trail/qt-data-dev-trail"
    }
  }

  # Network: VPC CIDR, AZs, /20 subnet slices (non-overlapping, no auto
  # public IP), IGW default route on the public table, per-AZ private
  # table associations, S3 Gateway endpoint on exactly the private tables.
  assert {
    condition = (
      aws_vpc.main.cidr_block == "10.10.0.0/16" &&
      length(aws_subnet.public) == 2 &&
      length(aws_subnet.private) == 2 &&
      [for s in aws_subnet.public : s.availability_zone] == ["us-east-1a", "us-east-1b"] &&
      [for s in aws_subnet.private : s.availability_zone] == ["us-east-1a", "us-east-1b"] &&
      aws_subnet.public[0].cidr_block == "10.10.0.0/20" &&
      aws_subnet.public[1].cidr_block == "10.10.16.0/20" &&
      aws_subnet.private[0].cidr_block == "10.10.128.0/20" &&
      aws_subnet.private[1].cidr_block == "10.10.144.0/20" &&
      length(setintersection(
        [for s in aws_subnet.public : s.cidr_block],
        [for s in aws_subnet.private : s.cidr_block],
      )) == 0 &&
      alltrue(concat(
        [for s in aws_subnet.public : s.map_public_ip_on_launch == false],
        [for s in aws_subnet.private : s.map_public_ip_on_launch == false],
      )) &&
      aws_internet_gateway.main.vpc_id == aws_vpc.main.id &&
      aws_route.public_internet.destination_cidr_block == "0.0.0.0/0" &&
      aws_route.public_internet.gateway_id == aws_internet_gateway.main.id &&
      aws_route_table_association.public[0].subnet_id == aws_subnet.public[0].id &&
      aws_route_table_association.public[1].subnet_id == aws_subnet.public[1].id &&
      alltrue([for a in aws_route_table_association.public : a.route_table_id == aws_route_table.public.id]) &&
      aws_route_table_association.private[0].subnet_id == aws_subnet.private[0].id &&
      aws_route_table_association.private[1].subnet_id == aws_subnet.private[1].id &&
      aws_route_table_association.private[0].route_table_id == aws_route_table.private[0].id &&
      aws_route_table_association.private[1].route_table_id == aws_route_table.private[1].id &&
      aws_vpc_endpoint.s3.vpc_endpoint_type == "Gateway" &&
      aws_vpc_endpoint.s3.service_name == "com.amazonaws.${var.aws_region}.s3" &&
      aws_vpc_endpoint.s3.vpc_id == aws_vpc.main.id &&
      toset(aws_vpc_endpoint.s3.route_table_ids) == toset(aws_route_table.private[*].id)
    )
    error_message = "dev network: VPC 10.10.0.0/16, 2 AZs, /20 public (0-1) and private (8-9) slices non-overlapping with auto public IP off, IGW default public route, per-AZ private route table associations, and the S3 Gateway endpoint attached to exactly the private route tables."
  }

  # NAT: dev has exactly one shared NAT in the first public subnet, and
  # every private default route points at that same shared NAT.
  assert {
    condition = (
      length(aws_nat_gateway.main) == 1 &&
      aws_nat_gateway.main[0].subnet_id == aws_subnet.public[0].id &&
      alltrue([for i in range(2) : (
        aws_route.private_nat[i].destination_cidr_block == "0.0.0.0/0" &&
        aws_route.private_nat[i].route_table_id == aws_route_table.private[i].id &&
        aws_route.private_nat[i].nat_gateway_id == aws_nat_gateway.main[0].id
      )])
    )
    error_message = "dev NAT: exactly one shared NAT gateway in public subnet 0, and both private 0.0.0.0/0 routes must point at that shared NAT."
  }

  # Storage: exactly the two contract bucket names (never the shared
  # Terraform state bucket), rotating key, versioning, four-way PAB,
  # BucketOwnerEnforced, SSE-KMS with the ACTUAL foundation key ARN.
  # Provider 6.66: SSE configuration .rule is a SET — use one();
  # versioning_configuration and ownership_controls .rule are LISTs.
  assert {
    condition = (
      aws_s3_bucket.warehouse.bucket == "${var.project}-${var.environment}-${var.account_id}-warehouse" &&
      aws_s3_bucket.platform.bucket == "${var.project}-${var.environment}-${var.account_id}-platform" &&
      aws_s3_bucket.warehouse.bucket != aws_s3_bucket.platform.bucket &&
      !strcontains(aws_s3_bucket.warehouse.bucket, "state") &&
      !strcontains(aws_s3_bucket.platform.bucket, "state") &&
      aws_kms_key.foundation.enable_key_rotation == true &&
      aws_kms_key.foundation.deletion_window_in_days == 30 &&
      aws_kms_alias.foundation.name == "alias/${var.project}-${var.environment}-foundation" &&
      aws_s3_bucket_versioning.warehouse.versioning_configuration[0].status == "Enabled" &&
      aws_s3_bucket_versioning.platform.versioning_configuration[0].status == "Enabled" &&
      alltrue([for b in [
        aws_s3_bucket_public_access_block.warehouse,
        aws_s3_bucket_public_access_block.platform,
        ] : (
        b.block_public_acls == true &&
        b.block_public_policy == true &&
        b.ignore_public_acls == true &&
        b.restrict_public_buckets == true
      )]) &&
      aws_s3_bucket_ownership_controls.warehouse.rule[0].object_ownership == "BucketOwnerEnforced" &&
      aws_s3_bucket_ownership_controls.platform.rule[0].object_ownership == "BucketOwnerEnforced" &&
      alltrue([for c in [
        aws_s3_bucket_server_side_encryption_configuration.warehouse,
        aws_s3_bucket_server_side_encryption_configuration.platform,
        ] : (
        one(c.rule).apply_server_side_encryption_by_default[0].sse_algorithm == "aws:kms" &&
        one(c.rule).apply_server_side_encryption_by_default[0].kms_master_key_id == aws_kms_key.foundation.arn &&
        one(c.rule).bucket_key_enabled == true
      )])
    )
    error_message = "dev storage: warehouse/platform bucket names must follow project-env-account-purpose (no shared state bucket), the KMS key must rotate with a 30-day deletion window, and both buckets need versioning, four-way public access block, BucketOwnerEnforced, and SSE-KMS with the actual foundation key ARN."
  }

  # Lifecycle: warehouse keeps current objects (no expiry; dev noncurrent
  # 30, MPU 7); platform current expiry ONLY on the five known prefixes
  # (glue/tmp/ 14, spark-ui/ 14, airflow/logs/ 30, glue/jobs/ 365,
  # releases/ 365); platform noncurrent 30, MPU 7. Lifecycle .rule is a
  # LIST in provider 6.66, so indexes are legal.
  assert {
    condition = (
      length(aws_s3_bucket_lifecycle_configuration.warehouse.rule) == 1 &&
      aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].id == "warehouse-version-hygiene" &&
      aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].status == "Enabled" &&
      try(length(aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].expiration), 0) == 0 &&
      aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].noncurrent_version_expiration[0].noncurrent_days == 30 &&
      aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].abort_incomplete_multipart_upload[0].days_after_initiation == 7 &&
      length(aws_s3_bucket_lifecycle_configuration.platform.rule) == 6 &&
      alltrue([for r in aws_s3_bucket_lifecycle_configuration.platform.rule : (
        r.status == "Enabled" &&
        (r.id == "platform-version-hygiene" || try(length(r.expiration), 0) > 0)
      )]) &&
      one([for r in aws_s3_bucket_lifecycle_configuration.platform.rule : r if r.id == "platform-version-hygiene"]).noncurrent_version_expiration[0].noncurrent_days == 30 &&
      one([for r in aws_s3_bucket_lifecycle_configuration.platform.rule : r if r.id == "platform-version-hygiene"]).abort_incomplete_multipart_upload[0].days_after_initiation == 7 &&
      tomap({
        for r in aws_s3_bucket_lifecycle_configuration.platform.rule :
        try(r.filter[0].prefix, null) => r.expiration[0].days
        if try(length(r.expiration), 0) > 0
        }) == tomap({
        "glue/tmp/"     = 14
        "spark-ui/"     = 14
        "airflow/logs/" = 30
        "glue/jobs/"    = 365
        "releases/"     = 365
      })
    )
    error_message = "dev lifecycle: warehouse keeps current objects (noncurrent 30, MPU 7); platform current expiry exists only for glue/tmp/ 14, spark-ui/ 14, airflow/logs/ 30, glue/jobs/ 365, releases/ 365; platform noncurrent 30, MPU 7."
  }

  # Actual warehouse bucket policy JSON (jsonencode source, inspected from
  # the real resource attribute), selected by Sid — no position or
  # serialization-order coupling: TLS-only deny, wrong-algorithm deny,
  # wrong-key deny against the ACTUAL foundation key ARN.
  assert {
    condition = (
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Effect, null) == "Deny" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Principal, null) == "*" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Action, null) == "s3:*" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Resource, null) == [aws_s3_bucket.warehouse.arn, "${aws_s3_bucket.warehouse.arn}/*"] &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Condition.Bool["aws:SecureTransport"], null) == "false" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Effect, null) == "Deny" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Action, null) == "s3:PutObject" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Resource, null) == "${aws_s3_bucket.warehouse.arn}/*" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption"], null) == "aws:kms" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyWrongKmsKey"]).Effect, null) == "Deny" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyWrongKmsKey"]).Action, null) == "s3:PutObject" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyWrongKmsKey"]).Resource, null) == "${aws_s3_bucket.warehouse.arn}/*" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyWrongKmsKey"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption-aws-kms-key-id"], null) == aws_kms_key.foundation.arn
    )
    error_message = "dev warehouse policy (actual JSON, by Sid): DenyInsecureTransport s3:* on bucket+objects when aws:SecureTransport=false, DenyNonKmsEncryption PutObject unless s3:x-amz-server-side-encryption=aws:kms, DenyWrongKmsKey PutObject unless the key-id equals the actual foundation key ARN."
  }

  # Actual platform bucket policy JSON, selected by Sid: the same three
  # denies plus CloudTrail GetBucketAcl and PutObject scoped to this
  # account, this trail ARN (actual resource attribute), and exactly
  # audit/AWSLogs/<account>/*.
  assert {
    condition = (
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Effect, null) == "Deny" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Resource, null) == [aws_s3_bucket.platform.arn, "${aws_s3_bucket.platform.arn}/*"] &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Condition.Bool["aws:SecureTransport"], null) == "false" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption"], null) == "aws:kms" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyWrongKmsKey"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption-aws-kms-key-id"], null) == aws_kms_key.foundation.arn &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Effect, null) == "Allow" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Principal.Service, null) == "cloudtrail.amazonaws.com" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Action, null) == "s3:GetBucketAcl" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Resource, null) == aws_s3_bucket.platform.arn &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Effect, null) == "Allow" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Principal.Service, null) == "cloudtrail.amazonaws.com" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Action, null) == "s3:PutObject" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Resource, null) == "${aws_s3_bucket.platform.arn}/audit/AWSLogs/${var.account_id}/*" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Condition.StringEquals["s3:x-amz-acl"], null) == "bucket-owner-full-control" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn
    )
    error_message = "dev platform policy (actual JSON, by Sid): TLS/KMS denies as on warehouse, plus CloudTrail GetBucketAcl and PutObject scoped to the dummy account, this environment's actual trail ARN, and exactly audit/AWSLogs/<account>/* with bucket-owner-full-control."
  }

  # Actual KMS key policy JSON, selected by Sid: account-root admin;
  # CloudTrail GenerateDataKey* scoped by SourceAccount, trail SourceArn,
  # and the CloudTrail encryption context; a separate DescribeKey statement
  # scoped by SourceAccount/SourceArn only, WITHOUT the encryption-context
  # condition.
  assert {
    condition = (
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "EnableAccountIamAdministration"]).Effect, null) == "Allow" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "EnableAccountIamAdministration"]).Principal.AWS, null) == "arn:aws:iam::${var.account_id}:root" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "EnableAccountIamAdministration"]).Action, null) == "kms:*" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Effect, null) == "Allow" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Principal.Service, null) == "cloudtrail.amazonaws.com" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Action, null) == "kms:GenerateDataKey*" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Condition.StringLike["kms:EncryptionContext:aws:cloudtrail:arn"], null) == "arn:aws:cloudtrail:${var.aws_region}:${var.account_id}:trail/*" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Effect, null) == "Allow" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Principal.Service, null) == "cloudtrail.amazonaws.com" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Action, null) == "kms:DescribeKey" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn &&
      !contains(keys(try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Condition, {})), "StringLike")
    )
    error_message = "dev KMS key policy (actual JSON, by Sid): account-root kms:*, CloudTrail GenerateDataKey* scoped by SourceAccount/SourceArn/kms:EncryptionContext:aws:cloudtrail:arn, and a separate DescribeKey statement scoped by SourceAccount/SourceArn with NO encryption-context condition."
  }

  # CloudTrail: audit prefix, digest validation, actual KMS key, single
  # management-event selector (All) with no data resources in dev.
  # event_selector and data_resource are LISTs in provider 6.66, so
  # indexes are legal.
  assert {
    condition = (
      aws_cloudtrail.main.name == "${var.project}-${var.environment}-trail" &&
      aws_cloudtrail.main.arn == "arn:aws:cloudtrail:${var.aws_region}:${var.account_id}:trail/${var.project}-${var.environment}-trail" &&
      aws_cloudtrail.main.s3_bucket_name == aws_s3_bucket.platform.id &&
      aws_cloudtrail.main.s3_key_prefix == "audit" &&
      aws_cloudtrail.main.enable_log_file_validation == true &&
      aws_cloudtrail.main.kms_key_id == aws_kms_key.foundation.arn &&
      length(aws_cloudtrail.main.event_selector) == 1 &&
      aws_cloudtrail.main.event_selector[0].read_write_type == "All" &&
      aws_cloudtrail.main.event_selector[0].include_management_events == true &&
      length(aws_cloudtrail.main.event_selector[0].data_resource) == 0
    )
    error_message = "dev CloudTrail: trail delivers to the platform bucket under audit/, log file validation on, foundation KMS key configured, and exactly one management selector (All) with no data events."
  }

  # ECR: immutable tags, scan on push, actual KMS key ARN, single untagged
  # 7-day expiry rule (tagged release images match no rule => retained).
  # scanning/encryption blocks are LISTs in provider 6.66.
  assert {
    condition = (
      aws_ecr_repository.airflow.name == "${var.project}-${var.environment}-airflow" &&
      aws_ecr_repository.airflow.image_tag_mutability == "IMMUTABLE" &&
      aws_ecr_repository.airflow.image_scanning_configuration[0].scan_on_push == true &&
      aws_ecr_repository.airflow.encryption_configuration[0].encryption_type == "KMS" &&
      aws_ecr_repository.airflow.encryption_configuration[0].kms_key == aws_kms_key.foundation.arn &&
      length(jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules) == 1 &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].rulePriority == 1 &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].selection.tagStatus == "untagged" &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].selection.countType == "sinceImagePushed" &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].selection.countUnit == "days" &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].selection.countNumber == 7 &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].action.type == "expire"
    )
    error_message = "dev ECR: IMMUTABLE tags, scan-on-push, KMS encryption with the actual foundation key ARN, and exactly one lifecycle rule expiring untagged images after 7 days (no rule selects tagged images, so releases are retained)."
  }

  # Budgets (capability flag true against the mock provider only):
  # 100 USD monthly with the four contract notifications and dummy
  # subscriber, plus the mandatory tag set. notification is a SET in
  # provider 6.66: iterate and set-compare, never index-address.
  assert {
    condition = (
      length(aws_budgets_budget.main) == 1 &&
      aws_budgets_budget.main[0].name == "${var.project}-${var.environment}-monthly-cost" &&
      aws_budgets_budget.main[0].budget_type == "COST" &&
      aws_budgets_budget.main[0].time_unit == "MONTHLY" &&
      aws_budgets_budget.main[0].limit_amount == tostring(var.budget_amount) &&
      aws_budgets_budget.main[0].limit_unit == "USD" &&
      length(aws_budgets_budget.main[0].notification) == 4 &&
      tomap({ for n in aws_budgets_budget.main[0].notification : tostring(n.threshold) => n.notification_type }) == tomap({
        "50"  = "ACTUAL"
        "80"  = "FORECASTED"
        "100" = "ACTUAL"
        "120" = "ACTUAL"
      }) &&
      alltrue([for n in aws_budgets_budget.main[0].notification : (
        n.comparison_operator == "GREATER_THAN" &&
        n.threshold_type == "PERCENTAGE" &&
        toset(n.subscriber_email_addresses) == toset([var.budget_notification_email])
      )]) &&
      aws_budgets_budget.main[0].tags == tomap({
        project        = var.project
        environment    = var.environment
        owner          = var.owner
        classification = var.classification
      })
    )
    error_message = "dev budget: qt-data-dev-monthly-cost, COST/MONTHLY/100 USD, exactly four notifications (50 ACTUAL, 80 FORECASTED, 100 ACTUAL, 120 ACTUAL; GREATER_THAN; PERCENTAGE) with the dummy subscriber budgets@example.invalid, and the mandatory tags."
  }

  # Mandatory tags on every taggable resource, including the budget.
  assert {
    condition = alltrue([for t in concat(
      [
        aws_vpc.main.tags,
        aws_internet_gateway.main.tags,
        aws_kms_key.foundation.tags,
        aws_s3_bucket.warehouse.tags,
        aws_s3_bucket.platform.tags,
        aws_cloudtrail.main.tags,
        aws_ecr_repository.airflow.tags,
        aws_budgets_budget.main[0].tags,
        aws_route_table.public.tags,
        aws_vpc_endpoint.s3.tags,
      ],
      [for s in aws_subnet.public : s.tags],
      [for s in aws_subnet.private : s.tags],
      [for e in aws_eip.nat : e.tags],
      [for n in aws_nat_gateway.main : n.tags],
      [for r in aws_route_table.private : r.tags],
      ) : alltrue([for k, v in {
        project        = var.project
        environment    = var.environment
        owner          = var.owner
        classification = var.classification
    } : t[k] == v])])
    error_message = "Every taggable dev resource (VPC, IGW, subnets, EIPs, NATs, route tables, S3 endpoint, KMS key, buckets, trail, ECR, budget) must carry project/environment/owner/classification with the configured values."
  }
}

# ---------------------------------------------------------------------------
# Positive: prod full contract (native mocked apply, isolated state_key).
# ---------------------------------------------------------------------------
run "prod_full_contract" {
  command   = apply
  state_key = "prod_full_contract"

  variables {
    environment        = "prod"
    vpc_cidr           = "10.20.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b", "us-east-1c"]
    enable_budgets_api = true
  }

  override_resource {
    target = aws_kms_key.foundation
    values = {
      id     = "foundation-prod-test-key"
      key_id = "foundation-prod-test-key"
      arn    = "arn:aws:kms:us-east-1:000000000000:key/foundation-prod-test-key"
    }
  }
  override_resource {
    target = aws_s3_bucket.warehouse
    values = {
      id  = "qt-data-prod-000000000000-warehouse"
      arn = "arn:aws:s3:::qt-data-prod-000000000000-warehouse"
    }
  }
  override_resource {
    target = aws_s3_bucket.platform
    values = {
      id  = "qt-data-prod-000000000000-platform"
      arn = "arn:aws:s3:::qt-data-prod-000000000000-platform"
    }
  }
  override_resource {
    target = aws_cloudtrail.main
    values = {
      arn = "arn:aws:cloudtrail:us-east-1:000000000000:trail/qt-data-prod-trail"
    }
  }

  # Network: prod CIDR, three AZs, non-overlapping /20 subnets, no auto
  # public IP, IGW route, per-AZ associations, S3 endpoint on private
  # tables only.
  assert {
    condition = (
      aws_vpc.main.cidr_block == "10.20.0.0/16" &&
      length(aws_subnet.public) == 3 &&
      length(aws_subnet.private) == 3 &&
      [for s in aws_subnet.public : s.availability_zone] == ["us-east-1a", "us-east-1b", "us-east-1c"] &&
      [for s in aws_subnet.private : s.availability_zone] == ["us-east-1a", "us-east-1b", "us-east-1c"] &&
      aws_subnet.public[0].cidr_block == "10.20.0.0/20" &&
      aws_subnet.public[1].cidr_block == "10.20.16.0/20" &&
      aws_subnet.public[2].cidr_block == "10.20.32.0/20" &&
      aws_subnet.private[0].cidr_block == "10.20.128.0/20" &&
      aws_subnet.private[1].cidr_block == "10.20.144.0/20" &&
      aws_subnet.private[2].cidr_block == "10.20.160.0/20" &&
      length(setintersection(
        [for s in aws_subnet.public : s.cidr_block],
        [for s in aws_subnet.private : s.cidr_block],
      )) == 0 &&
      alltrue(concat(
        [for s in aws_subnet.public : s.map_public_ip_on_launch == false],
        [for s in aws_subnet.private : s.map_public_ip_on_launch == false],
      )) &&
      aws_route.public_internet.destination_cidr_block == "0.0.0.0/0" &&
      aws_route.public_internet.gateway_id == aws_internet_gateway.main.id &&
      alltrue([for i in range(3) : (
        aws_route_table_association.public[i].subnet_id == aws_subnet.public[i].id &&
        aws_route_table_association.public[i].route_table_id == aws_route_table.public.id &&
        aws_route_table_association.private[i].subnet_id == aws_subnet.private[i].id &&
        aws_route_table_association.private[i].route_table_id == aws_route_table.private[i].id
      )]) &&
      aws_vpc_endpoint.s3.vpc_endpoint_type == "Gateway" &&
      aws_vpc_endpoint.s3.service_name == "com.amazonaws.${var.aws_region}.s3" &&
      toset(aws_vpc_endpoint.s3.route_table_ids) == toset(aws_route_table.private[*].id)
    )
    error_message = "prod network: VPC 10.20.0.0/16, 3 AZs, /20 public (0-2) and private (8-10) slices non-overlapping with auto public IP off, IGW default public route, per-AZ private associations, and the S3 Gateway endpoint on exactly the private route tables."
  }

  # NAT: prod has one NAT per AZ, each in its own public subnet, and each
  # private default route points at the same-AZ NAT.
  assert {
    condition = (
      length(aws_nat_gateway.main) == 3 &&
      alltrue([for i in range(3) : (
        aws_nat_gateway.main[i].subnet_id == aws_subnet.public[i].id &&
        aws_route.private_nat[i].destination_cidr_block == "0.0.0.0/0" &&
        aws_route.private_nat[i].route_table_id == aws_route_table.private[i].id &&
        aws_route.private_nat[i].nat_gateway_id == aws_nat_gateway.main[i].id
      )])
    )
    error_message = "prod NAT: three NAT gateways, each in its own public subnet, and each private 0.0.0.0/0 route points at the same-AZ NAT gateway."
  }

  # Storage contract with prod names. SSE .rule is a SET — use one().
  assert {
    condition = (
      aws_s3_bucket.warehouse.bucket == "${var.project}-${var.environment}-${var.account_id}-warehouse" &&
      aws_s3_bucket.platform.bucket == "${var.project}-${var.environment}-${var.account_id}-platform" &&
      aws_s3_bucket.warehouse.bucket != aws_s3_bucket.platform.bucket &&
      !strcontains(aws_s3_bucket.warehouse.bucket, "state") &&
      !strcontains(aws_s3_bucket.platform.bucket, "state") &&
      aws_kms_key.foundation.enable_key_rotation == true &&
      aws_kms_key.foundation.deletion_window_in_days == 30 &&
      aws_kms_alias.foundation.name == "alias/${var.project}-${var.environment}-foundation" &&
      aws_s3_bucket_versioning.warehouse.versioning_configuration[0].status == "Enabled" &&
      aws_s3_bucket_versioning.platform.versioning_configuration[0].status == "Enabled" &&
      alltrue([for b in [
        aws_s3_bucket_public_access_block.warehouse,
        aws_s3_bucket_public_access_block.platform,
        ] : (
        b.block_public_acls == true &&
        b.block_public_policy == true &&
        b.ignore_public_acls == true &&
        b.restrict_public_buckets == true
      )]) &&
      aws_s3_bucket_ownership_controls.warehouse.rule[0].object_ownership == "BucketOwnerEnforced" &&
      aws_s3_bucket_ownership_controls.platform.rule[0].object_ownership == "BucketOwnerEnforced" &&
      alltrue([for c in [
        aws_s3_bucket_server_side_encryption_configuration.warehouse,
        aws_s3_bucket_server_side_encryption_configuration.platform,
        ] : (
        one(c.rule).apply_server_side_encryption_by_default[0].sse_algorithm == "aws:kms" &&
        one(c.rule).apply_server_side_encryption_by_default[0].kms_master_key_id == aws_kms_key.foundation.arn &&
        one(c.rule).bucket_key_enabled == true
      )])
    )
    error_message = "prod storage: warehouse/platform bucket names per contract (no shared state bucket), rotating KMS key, versioning, four-way PAB, BucketOwnerEnforced, and SSE-KMS with the actual foundation key ARN."
  }

  # Prod lifecycle: warehouse noncurrent 365 with NO current expiry,
  # platform noncurrent 90, airflow logs 90, glue jobs/releases 365
  # (>= 365 contract), MPU 7 on both. Lifecycle .rule is a LIST.
  assert {
    condition = (
      length(aws_s3_bucket_lifecycle_configuration.warehouse.rule) == 1 &&
      try(length(aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].expiration), 0) == 0 &&
      aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].noncurrent_version_expiration[0].noncurrent_days == 365 &&
      aws_s3_bucket_lifecycle_configuration.warehouse.rule[0].abort_incomplete_multipart_upload[0].days_after_initiation == 7 &&
      length(aws_s3_bucket_lifecycle_configuration.platform.rule) == 6 &&
      one([for r in aws_s3_bucket_lifecycle_configuration.platform.rule : r if r.id == "platform-version-hygiene"]).noncurrent_version_expiration[0].noncurrent_days == 90 &&
      one([for r in aws_s3_bucket_lifecycle_configuration.platform.rule : r if r.id == "platform-version-hygiene"]).abort_incomplete_multipart_upload[0].days_after_initiation == 7 &&
      tomap({
        for r in aws_s3_bucket_lifecycle_configuration.platform.rule :
        try(r.filter[0].prefix, null) => r.expiration[0].days
        if try(length(r.expiration), 0) > 0
        }) == tomap({
        "glue/tmp/"     = 14
        "spark-ui/"     = 14
        "airflow/logs/" = 90
        "glue/jobs/"    = 365
        "releases/"     = 365
      })
    )
    error_message = "prod lifecycle: warehouse noncurrent 365 with no current expiry, platform noncurrent 90, MPU 7, current expiry only for glue/tmp/ 14, spark-ui/ 14, airflow/logs/ 90, glue/jobs/ 365, releases/ 365."
  }

  # Actual prod bucket policy JSON (same deny set by Sid, prod-scoped
  # CloudTrail statements against actual resource attributes).
  assert {
    condition = (
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Condition.Bool["aws:SecureTransport"], null) == "false" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Resource, null) == [aws_s3_bucket.warehouse.arn, "${aws_s3_bucket.warehouse.arn}/*"] &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Action, null) == "s3:PutObject" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption"], null) == "aws:kms" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.warehouse.policy).Statement : s if s.Sid == "DenyWrongKmsKey"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption-aws-kms-key-id"], null) == aws_kms_key.foundation.arn &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyInsecureTransport"]).Condition.Bool["aws:SecureTransport"], null) == "false" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyNonKmsEncryption"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption"], null) == "aws:kms" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "DenyWrongKmsKey"]).Condition.StringNotEquals["s3:x-amz-server-side-encryption-aws-kms-key-id"], null) == aws_kms_key.foundation.arn &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Principal.Service, null) == "cloudtrail.amazonaws.com" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Action, null) == "s3:GetBucketAcl" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Resource, null) == aws_s3_bucket.platform.arn &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailBucketAclCheck"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Action, null) == "s3:PutObject" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Resource, null) == "${aws_s3_bucket.platform.arn}/audit/AWSLogs/${var.account_id}/*" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Condition.StringEquals["s3:x-amz-acl"], null) == "bucket-owner-full-control" &&
      try(one([for s in jsondecode(aws_s3_bucket_policy.platform.policy).Statement : s if s.Sid == "AllowCloudTrailLogDelivery"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn
    )
    error_message = "prod bucket policies (actual JSON, by Sid): TLS-only and KMS-only denies against the actual prod foundation key ARN, and CloudTrail GetBucketAcl/PutObject scoped to the account, the actual prod trail ARN, and exactly audit/AWSLogs/<account>/*."
  }

  # Actual prod KMS key policy JSON, selected by Sid.
  assert {
    condition = (
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "EnableAccountIamAdministration"]).Principal.AWS, null) == "arn:aws:iam::${var.account_id}:root" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "EnableAccountIamAdministration"]).Action, null) == "kms:*" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Principal.Service, null) == "cloudtrail.amazonaws.com" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Action, null) == "kms:GenerateDataKey*" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailLogEncryption"]).Condition.StringLike["kms:EncryptionContext:aws:cloudtrail:arn"], null) == "arn:aws:cloudtrail:${var.aws_region}:${var.account_id}:trail/*" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Action, null) == "kms:DescribeKey" &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Condition.StringEquals["aws:SourceAccount"], null) == var.account_id &&
      try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Condition.ArnEquals["aws:SourceArn"], null) == aws_cloudtrail.main.arn &&
      !contains(keys(try(one([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudTrailDescribeKey"]).Condition, {})), "StringLike")
    )
    error_message = "prod KMS key policy (actual JSON, by Sid): account-root admin, CloudTrail GenerateDataKey* scoped by SourceAccount/SourceArn/encryption context, DescribeKey without the encryption-context condition but still account+trail scoped."
  }

  # Prod CloudTrail: management selector (All, no data) plus a separate
  # WriteOnly S3 data-event selector on the two bucket ARN prefixes ending
  # "/" (never "/*"), management excluded there, no read data events.
  # event_selector and data_resource are LISTs in provider 6.66.
  assert {
    condition = (
      aws_cloudtrail.main.name == "${var.project}-${var.environment}-trail" &&
      aws_cloudtrail.main.arn == "arn:aws:cloudtrail:${var.aws_region}:${var.account_id}:trail/${var.project}-${var.environment}-trail" &&
      aws_cloudtrail.main.s3_bucket_name == aws_s3_bucket.platform.id &&
      aws_cloudtrail.main.s3_key_prefix == "audit" &&
      aws_cloudtrail.main.enable_log_file_validation == true &&
      aws_cloudtrail.main.kms_key_id == aws_kms_key.foundation.arn &&
      length(aws_cloudtrail.main.event_selector) == 2 &&
      aws_cloudtrail.main.event_selector[0].read_write_type == "All" &&
      aws_cloudtrail.main.event_selector[0].include_management_events == true &&
      length(aws_cloudtrail.main.event_selector[0].data_resource) == 0 &&
      aws_cloudtrail.main.event_selector[1].read_write_type == "WriteOnly" &&
      aws_cloudtrail.main.event_selector[1].include_management_events == false &&
      length(aws_cloudtrail.main.event_selector[1].data_resource) == 1 &&
      aws_cloudtrail.main.event_selector[1].data_resource[0].type == "AWS::S3::Object" &&
      toset(aws_cloudtrail.main.event_selector[1].data_resource[0].values) == toset([
        "${aws_s3_bucket.warehouse.arn}/",
        "${aws_s3_bucket.platform.arn}/",
      ]) &&
      alltrue([for s in aws_cloudtrail.main.event_selector : s.read_write_type != "ReadOnly"]) &&
      alltrue([
        for s in aws_cloudtrail.main.event_selector :
        alltrue([for d in s.data_resource : alltrue([for v in d.values : endswith(v, "/")])])
      ])
    )
    error_message = "prod CloudTrail: audit/ prefix, digest validation, foundation KMS key, management selector (All, no data resources) plus a separate WriteOnly S3 data-event selector on the two bucket ARN prefixes ending '/' (not '/*'), with no read data events anywhere."
  }

  # ECR + budget for prod (notification SET iterated/set-compared).
  assert {
    condition = (
      aws_ecr_repository.airflow.name == "${var.project}-${var.environment}-airflow" &&
      aws_ecr_repository.airflow.image_tag_mutability == "IMMUTABLE" &&
      aws_ecr_repository.airflow.image_scanning_configuration[0].scan_on_push == true &&
      aws_ecr_repository.airflow.encryption_configuration[0].encryption_type == "KMS" &&
      aws_ecr_repository.airflow.encryption_configuration[0].kms_key == aws_kms_key.foundation.arn &&
      length(jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules) == 1 &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].selection.tagStatus == "untagged" &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].selection.countType == "sinceImagePushed" &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].selection.countNumber == 7 &&
      jsondecode(aws_ecr_lifecycle_policy.airflow.policy).rules[0].action.type == "expire" &&
      length(aws_budgets_budget.main) == 1 &&
      aws_budgets_budget.main[0].name == "${var.project}-${var.environment}-monthly-cost" &&
      aws_budgets_budget.main[0].budget_type == "COST" &&
      aws_budgets_budget.main[0].time_unit == "MONTHLY" &&
      aws_budgets_budget.main[0].limit_amount == tostring(var.budget_amount) &&
      aws_budgets_budget.main[0].limit_unit == "USD" &&
      length(aws_budgets_budget.main[0].notification) == 4 &&
      tomap({ for n in aws_budgets_budget.main[0].notification : tostring(n.threshold) => n.notification_type }) == tomap({
        "50"  = "ACTUAL"
        "80"  = "FORECASTED"
        "100" = "ACTUAL"
        "120" = "ACTUAL"
      }) &&
      alltrue([for n in aws_budgets_budget.main[0].notification : (
        n.comparison_operator == "GREATER_THAN" &&
        n.threshold_type == "PERCENTAGE" &&
        toset(n.subscriber_email_addresses) == toset([var.budget_notification_email])
      )]) &&
      aws_budgets_budget.main[0].tags == tomap({
        project        = var.project
        environment    = var.environment
        owner          = var.owner
        classification = var.classification
      })
    )
    error_message = "prod ECR (immutable, scan-on-push, actual KMS ARN, single untagged 7-day expiry) and budget (qt-data-prod-monthly-cost, COST/MONTHLY/100 USD, 50 ACTUAL / 80 FORECASTED / 100 ACTUAL / 120 ACTUAL notifications, dummy subscriber, mandatory tags)."
  }

  # Mandatory tags on every taggable prod resource.
  assert {
    condition = alltrue([for t in concat(
      [
        aws_vpc.main.tags,
        aws_internet_gateway.main.tags,
        aws_kms_key.foundation.tags,
        aws_s3_bucket.warehouse.tags,
        aws_s3_bucket.platform.tags,
        aws_cloudtrail.main.tags,
        aws_ecr_repository.airflow.tags,
        aws_budgets_budget.main[0].tags,
        aws_route_table.public.tags,
        aws_vpc_endpoint.s3.tags,
      ],
      [for s in aws_subnet.public : s.tags],
      [for s in aws_subnet.private : s.tags],
      [for e in aws_eip.nat : e.tags],
      [for n in aws_nat_gateway.main : n.tags],
      [for r in aws_route_table.private : r.tags],
      ) : alltrue([for k, v in {
        project        = var.project
        environment    = var.environment
        owner          = var.owner
        classification = var.classification
    } : t[k] == v])])
    error_message = "Every taggable prod resource must carry project/environment/owner/classification with the configured values."
  }
}

# ---------------------------------------------------------------------------
# Positive: capability flag false (local-apply mode) for both environments.
# All mandatory inputs are still supplied and valid; the budget resource
# count must be 0 and the rest of the contract must still apply. Each run
# is an independent mocked apply with its own state_key.
# ---------------------------------------------------------------------------
run "dev_local_capability_false" {
  command   = apply
  state_key = "dev_local_capability_false"

  variables {
    environment        = "dev"
    vpc_cidr           = "10.10.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b"]
    enable_budgets_api = false
  }

  assert {
    condition     = length(aws_budgets_budget.main) == 0
    error_message = "With enable_budgets_api = false (LocalStack capability), no aws_budgets_budget resource may be created even though valid amount/email inputs are supplied."
  }

  assert {
    condition = (
      aws_vpc.main.cidr_block == "10.10.0.0/16" &&
      length(aws_nat_gateway.main) == 1 &&
      aws_s3_bucket.warehouse.bucket == "${var.project}-${var.environment}-${var.account_id}-warehouse" &&
      aws_s3_bucket.platform.bucket == "${var.project}-${var.environment}-${var.account_id}-platform" &&
      length(aws_cloudtrail.main.event_selector) == 1
    )
    error_message = "With the budget capability flag false, the rest of the dev contract (VPC CIDR, shared NAT, both bucket names, management-only trail) must still apply unchanged."
  }
}

run "prod_local_capability_false" {
  command   = apply
  state_key = "prod_local_capability_false"

  variables {
    environment        = "prod"
    vpc_cidr           = "10.20.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b", "us-east-1c"]
    enable_budgets_api = false
  }

  assert {
    condition     = length(aws_budgets_budget.main) == 0
    error_message = "With enable_budgets_api = false (LocalStack capability), no aws_budgets_budget resource may be created even though valid amount/email inputs are supplied."
  }

  assert {
    condition = (
      aws_vpc.main.cidr_block == "10.20.0.0/16" &&
      length(aws_nat_gateway.main) == 3 &&
      aws_s3_bucket.warehouse.bucket == "${var.project}-${var.environment}-${var.account_id}-warehouse" &&
      aws_s3_bucket.platform.bucket == "${var.project}-${var.environment}-${var.account_id}-platform" &&
      length(aws_cloudtrail.main.event_selector) == 2 &&
      aws_cloudtrail.main.event_selector[1].read_write_type == "WriteOnly"
    )
    error_message = "With the budget capability flag false, the rest of the prod contract (VPC CIDR, per-AZ NATs, both bucket names, management + WriteOnly data selectors) must still apply unchanged."
  }
}

# ---------------------------------------------------------------------------
# Negative: variable validation. These runs fail during variable validation,
# before any run-level assertion, and remain valid even with the budget
# capability flag false because amount/email are mandatory inputs globally.
# Plan-only runs; no state is written, so no state_key is needed. Shared
# inputs come from the file-level variables block; each run overrides only
# the one invalid value under test.
# ---------------------------------------------------------------------------
run "dev_budget_amount_zero_rejected" {
  command = plan

  variables {
    environment        = "dev"
    vpc_cidr           = "10.10.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b"]
    budget_amount      = 0
    enable_budgets_api = false
  }

  expect_failures = [var.budget_amount]
}

run "dev_budget_amount_negative_rejected" {
  command = plan

  variables {
    environment        = "dev"
    vpc_cidr           = "10.10.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b"]
    budget_amount      = -100
    enable_budgets_api = false
  }

  expect_failures = [var.budget_amount]
}

run "dev_budget_email_empty_rejected" {
  command = plan

  variables {
    environment               = "dev"
    vpc_cidr                  = "10.10.0.0/16"
    availability_zones        = ["us-east-1a", "us-east-1b"]
    budget_notification_email = ""
    enable_budgets_api        = false
  }

  expect_failures = [var.budget_notification_email]
}

run "dev_budget_email_malformed_rejected" {
  command = plan

  variables {
    environment               = "dev"
    vpc_cidr                  = "10.10.0.0/16"
    availability_zones        = ["us-east-1a", "us-east-1b"]
    budget_notification_email = "not-an-email"
    enable_budgets_api        = false
  }

  expect_failures = [var.budget_notification_email]
}

run "prod_budget_amount_zero_rejected" {
  command = plan

  variables {
    environment        = "prod"
    vpc_cidr           = "10.20.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b", "us-east-1c"]
    budget_amount      = 0
    enable_budgets_api = false
  }

  expect_failures = [var.budget_amount]
}

run "prod_budget_amount_negative_rejected" {
  command = plan

  variables {
    environment        = "prod"
    vpc_cidr           = "10.20.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b", "us-east-1c"]
    budget_amount      = -100
    enable_budgets_api = false
  }

  expect_failures = [var.budget_amount]
}

run "prod_budget_email_empty_rejected" {
  command = plan

  variables {
    environment               = "prod"
    vpc_cidr                  = "10.20.0.0/16"
    availability_zones        = ["us-east-1a", "us-east-1b", "us-east-1c"]
    budget_notification_email = ""
    enable_budgets_api        = false
  }

  expect_failures = [var.budget_notification_email]
}

run "prod_budget_email_malformed_rejected" {
  command = plan

  variables {
    environment               = "prod"
    vpc_cidr                  = "10.20.0.0/16"
    availability_zones        = ["us-east-1a", "us-east-1b", "us-east-1c"]
    budget_notification_email = "budgets-at-example-dot-invalid"
    enable_budgets_api        = false
  }

  expect_failures = [var.budget_notification_email]
}
