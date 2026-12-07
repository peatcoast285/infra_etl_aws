# Logging hardening contract tests (task #12). Independent: run with
#   terraform test -filter tests/logging.tftest.hcl
# Mocked provider only; enable_budgets_api=false (Budgets API unsupported).
# Policies are plain jsonencode configuration, so these assertions inspect
# the ACTUAL policy JSON. Both runs use command = apply against the mock
# provider with distinct literal state_keys: under command = plan the
# computed ARN/id attributes (log group ARN, role ARNs, VPC id, KMS ARN)
# are unknown, so every cross-resource equality condition fails with
# "Unknown condition value". No per-run overrides needed: every asserted
# literal is either constructed from validated variables or compared
# against the same mocked attribute reference.
#
# Mocked computed ARNs: without defaults the mock provider returns random
# strings for computed ARNs and provider-side ARN validation rejects them
# at apply (aws_cloudtrail cloud_watch_logs_group_arn /
# cloud_watch_logs_role_arn, aws_flow_log log_destination / iam_role_arn,
# aws_cloudwatch_log_group kms_key_id). The defaults below are literal
# dummy ARNs in the fixed dummy account 000000000000 / us-east-1.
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

variables {
  account_id                = "000000000000"
  project                   = "qt-data"
  owner                     = "qt-platform-fixture"
  budget_amount             = 100
  budget_notification_email = "budget-alerts@example.invalid"
  enable_budgets_api        = false
}

run "dev_logging" {
  command   = apply
  state_key = "logging-dev"

  variables {
    environment        = "dev"
    vpc_cidr           = "10.10.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b"]
  }

  assert {
    condition     = aws_cloudwatch_log_group.foundation.name == "/qt-data/dev/foundation"
    error_message = "Dev foundation log group name is wrong."
  }

  assert {
    condition     = aws_cloudwatch_log_group.foundation.retention_in_days == 30
    error_message = "Dev retention must be 30 days."
  }

  assert {
    condition     = aws_cloudwatch_log_group.foundation.kms_key_id == aws_kms_key.foundation.arn
    error_message = "Foundation log group must use the foundation KMS key."
  }

  assert {
    condition = aws_cloudwatch_log_group.foundation.tags == tomap({
      project        = "qt-data"
      environment    = "dev"
      owner          = "qt-platform-fixture"
      classification = "confidential"
      Name           = "/qt-data/dev/foundation"
    })
    error_message = "Log group must carry the mandatory tag set."
  }

  assert {
    condition = (
      aws_flow_log.main.vpc_id == aws_vpc.main.id &&
      aws_flow_log.main.traffic_type == "REJECT" &&
      aws_flow_log.main.log_destination_type == "cloud-watch-logs" &&
      aws_flow_log.main.log_destination == aws_cloudwatch_log_group.foundation.arn &&
      aws_flow_log.main.iam_role_arn == aws_iam_role.vpc_flow_logs.arn &&
      aws_flow_log.main.max_aggregation_interval == 600
    )
    error_message = "Flow log must be REJECT-type, CloudWatch Logs destination, own group/role, aggregation 600."
  }

  assert {
    condition = aws_flow_log.main.tags == tomap({
      project        = "qt-data"
      environment    = "dev"
      owner          = "qt-platform-fixture"
      classification = "confidential"
      Name           = "qt-data-dev-flow-log"
    })
    error_message = "Flow log must carry the mandatory tag set."
  }

  assert {
    condition = (
      aws_cloudtrail.main.cloud_watch_logs_group_arn == "${aws_cloudwatch_log_group.foundation.arn}:*" &&
      aws_cloudtrail.main.cloud_watch_logs_role_arn == aws_iam_role.cloudtrail_logs.arn
    )
    error_message = "CloudTrail must deliver to the foundation group (:* suffix) via the cloudtrail-logs role."
  }

  # --- CloudTrail role trust: service principal + SourceAccount + exact trail ARN.
  assert {
    condition = (
      jsondecode(aws_iam_role.cloudtrail_logs.assume_role_policy).Statement[0].Principal.Service == "cloudtrail.amazonaws.com" &&
      jsondecode(aws_iam_role.cloudtrail_logs.assume_role_policy).Statement[0].Condition.StringEquals["aws:SourceAccount"] == "000000000000" &&
      jsondecode(aws_iam_role.cloudtrail_logs.assume_role_policy).Statement[0].Condition.ArnEquals["aws:SourceArn"] == "arn:aws:cloudtrail:us-east-1:000000000000:trail/qt-data-dev-trail"
    )
    error_message = "CloudTrail trust must be scoped to cloudtrail.amazonaws.com, SourceAccount, and the exact trail ARN."
  }

  # --- Flow role trust: service principal + SourceAccount + ArnLike vpc-flow-log/*.
  assert {
    condition = (
      jsondecode(aws_iam_role.vpc_flow_logs.assume_role_policy).Statement[0].Principal.Service == "vpc-flow-logs.amazonaws.com" &&
      jsondecode(aws_iam_role.vpc_flow_logs.assume_role_policy).Statement[0].Condition.StringEquals["aws:SourceAccount"] == "000000000000" &&
      jsondecode(aws_iam_role.vpc_flow_logs.assume_role_policy).Statement[0].Condition.ArnLike["aws:SourceArn"] == "arn:aws:ec2:us-east-1:000000000000:vpc-flow-log/*"
    )
    error_message = "Flow trust must be scoped to vpc-flow-logs.amazonaws.com, SourceAccount, and ArnLike vpc-flow-log/*."
  }

  # --- CloudTrail write policy: own group + account_CloudTrail_* streams only.
  assert {
    condition = (
      jsondecode(aws_iam_role_policy.cloudtrail_logs.policy).Statement[0].Resource == [
        aws_cloudwatch_log_group.foundation.arn,
        "${aws_cloudwatch_log_group.foundation.arn}:log-stream:000000000000_CloudTrail_*",
      ] &&
      length(regexall("Delete", aws_iam_role_policy.cloudtrail_logs.policy)) == 0
    )
    error_message = "CloudTrail write policy must cover only the foundation group and its CloudTrail stream prefix, no Delete permissions."
  }

  # --- Flow write policy: scoped writes, region-conditioned read-only DescribeLogGroups, no deletes.
  assert {
    condition = (
      length(jsondecode(aws_iam_role_policy.vpc_flow_logs.policy).Statement) == 2 &&
      jsondecode(aws_iam_role_policy.vpc_flow_logs.policy).Statement[0].Action == [
        "logs:CreateLogGroup",
        "logs:CreateLogStream",
        "logs:PutLogEvents",
        "logs:DescribeLogStreams",
      ] &&
      jsondecode(aws_iam_role_policy.vpc_flow_logs.policy).Statement[0].Resource == [
        aws_cloudwatch_log_group.foundation.arn,
        "${aws_cloudwatch_log_group.foundation.arn}:log-stream:*",
      ] &&
      jsondecode(aws_iam_role_policy.vpc_flow_logs.policy).Statement[1].Action == "logs:DescribeLogGroups" &&
      jsondecode(aws_iam_role_policy.vpc_flow_logs.policy).Statement[1].Resource == "*" &&
      jsondecode(aws_iam_role_policy.vpc_flow_logs.policy).Statement[1].Condition.StringEquals["aws:RequestedRegion"] == "us-east-1" &&
      length(regexall("Delete", aws_iam_role_policy.vpc_flow_logs.policy)) == 0
    )
    error_message = "Flow policy writes must be scoped to the foundation group; the only Resource-* statement is region-conditioned read-only DescribeLogGroups; no deletes."
  }

  # --- KMS key policy: original 3 statements unchanged plus 2 logs statements.
  assert {
    condition = (
      length(jsondecode(aws_kms_key.foundation.policy).Statement) == 5 &&
      [for s in jsondecode(aws_kms_key.foundation.policy).Statement : s.Sid] == [
        "EnableAccountIamAdministration",
        "AllowCloudTrailLogEncryption",
        "AllowCloudTrailDescribeKey",
        "AllowCloudWatchLogsFoundationGroupEncryption",
        "AllowCloudWatchLogsDescribeKey",
      ]
    )
    error_message = "KMS key policy must keep the 3 existing statements and add exactly 2 CloudWatch Logs statements."
  }

  assert {
    condition = (
      [for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudWatchLogsFoundationGroupEncryption"][0].Principal.Service == "logs.us-east-1.amazonaws.com" &&
      [for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudWatchLogsFoundationGroupEncryption"][0].Action == [
        "kms:Encrypt", "kms:Decrypt", "kms:ReEncrypt*", "kms:GenerateDataKey*",
      ] &&
      [for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudWatchLogsFoundationGroupEncryption"][0].Condition.ArnEquals["kms:EncryptionContext:aws:logs:arn"] == "arn:aws:logs:us-east-1:000000000000:log-group:/qt-data/dev/foundation" &&
      [for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudWatchLogsDescribeKey"][0].Action == "kms:DescribeKey" &&
      !can([for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudWatchLogsDescribeKey"][0].Condition)
    )
    error_message = "Logs KMS statements must use the regional service principal, encryption actions scoped by the exact aws:logs context, and DescribeKey without a context condition."
  }
}

run "prod_logging" {
  command   = apply
  state_key = "logging-prod"

  variables {
    environment        = "prod"
    vpc_cidr           = "10.20.0.0/16"
    availability_zones = ["us-east-1a", "us-east-1b", "us-east-1c"]
  }

  assert {
    condition     = aws_cloudwatch_log_group.foundation.name == "/qt-data/prod/foundation"
    error_message = "Prod foundation log group name is wrong."
  }

  assert {
    condition     = aws_cloudwatch_log_group.foundation.retention_in_days == 90
    error_message = "Prod retention must be 90 days."
  }

  assert {
    condition = (
      aws_flow_log.main.traffic_type == "REJECT" &&
      aws_flow_log.main.log_destination == aws_cloudwatch_log_group.foundation.arn &&
      aws_cloudtrail.main.cloud_watch_logs_group_arn == "${aws_cloudwatch_log_group.foundation.arn}:*"
    )
    error_message = "Prod flow log and CloudTrail logs copy must target the prod foundation group."
  }

  assert {
    condition = (
      jsondecode(aws_iam_role.cloudtrail_logs.assume_role_policy).Statement[0].Condition.ArnEquals["aws:SourceArn"] == "arn:aws:cloudtrail:us-east-1:000000000000:trail/qt-data-prod-trail" &&
      jsondecode(aws_iam_role_policy.cloudtrail_logs.policy).Statement[0].Resource[1] == "${aws_cloudwatch_log_group.foundation.arn}:log-stream:000000000000_CloudTrail_*"
    )
    error_message = "Prod CloudTrail trust must pin the prod trail ARN and the write policy the prod stream prefix."
  }

  assert {
    condition     = [for s in jsondecode(aws_kms_key.foundation.policy).Statement : s if s.Sid == "AllowCloudWatchLogsFoundationGroupEncryption"][0].Condition.ArnEquals["kms:EncryptionContext:aws:logs:arn"] == "arn:aws:logs:us-east-1:000000000000:log-group:/qt-data/prod/foundation"
    error_message = "Prod KMS logs context must pin the prod foundation group ARN."
  }
}
