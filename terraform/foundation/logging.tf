# Foundation logging hardening (task #12): one shared CloudWatch Logs group,
# the VPC flow log (Trivy AWS0178), and the service-scoped IAM roles feeding
# it plus CloudTrail's CloudWatch Logs copy (Trivy AWS0162).
#
# Design contract:
#   - ONE foundation log group /qt-data/${environment}/foundation, encrypted
#     with the foundation KMS key, retention dev 30 / prod 90 days.
#   - Flow logs deliver to CloudWatch Logs only. An S3 destination is
#     deliberately rejected: the CreateFlowLogs API OVERWRITES any existing
#     bucket policy, which is unsafe against this platform's strict
#     audit/TLS/KMS bucket controls.
#   - Two dedicated roles (CloudTrail, VPC flow logs) with inline write
#     policies scoped to the foundation group and its streams. No shared
#     trust, no role factory, no Delete* permissions anywhere.
#   - The group ARN used in the KMS key policy is CONSTRUCTED here from
#     validated inputs (local.foundation_log_group_arn) so the key policy
#     never references the log group resource (Key -> Group -> Key cycle).
#
# Policy source contract: plain jsonencode, never data.aws_iam_policy_document,
# so native mocked tests inspect the actual policy JSON.
#
# LocalStack note: the emulator accepts the logs/iam/ec2 API surface; actual
# log delivery, retention enforcement, and KMS encryption are NOT exercised
# locally. No AWS delivery parity is claimed here.
#
# References:
#   https://docs.aws.amazon.com/vpc/latest/userguide/flow-logs-iam-role.html
#   https://docs.aws.amazon.com/vpc/latest/userguide/flow-logs-s3-permissions.html
#   https://docs.aws.amazon.com/AmazonCloudWatch/latest/logs/encrypt-log-data-kms.html

locals {
  foundation_log_group_name = "/${var.project}/${var.environment}/foundation"

  # Constructed (not resource-referenced) group ARN for the KMS key policy
  # encryption-context condition; avoids a Key -> Group -> Key cycle.
  foundation_log_group_arn = "arn:aws:logs:${var.aws_region}:${var.account_id}:log-group:${local.foundation_log_group_name}"

  # Retention contract: dev 30 / prod 90 days.
  foundation_log_retention_days = var.environment == "dev" ? 30 : 90

  # CloudTrail writes streams named <account-id>_CloudTrail_<stream-suffix>.
  cloudtrail_stream_prefix = "${var.account_id}_CloudTrail_"
}

resource "aws_cloudwatch_log_group" "foundation" {
  name              = local.foundation_log_group_name
  retention_in_days = local.foundation_log_retention_days
  kms_key_id        = aws_kms_key.foundation.arn

  tags = merge(local.tags, { Name = local.foundation_log_group_name })
}

# --- CloudTrail -> CloudWatch Logs role -------------------------------------

resource "aws_iam_role" "cloudtrail_logs" {
  name = "${local.name_prefix}-cloudtrail-cwl"

  # Trust scoped to SourceAccount and this environment's exact trail ARN.
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "CloudTrailAssumeRole"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "aws:SourceAccount" = var.account_id }
          ArnEquals    = { "aws:SourceArn" = local.trail_arn }
        }
      },
    ]
  })

  tags = local.tags
}

resource "aws_iam_role_policy" "cloudtrail_logs" {
  name = "${local.name_prefix}-cloudtrail-cwl"
  role = aws_iam_role.cloudtrail_logs.id

  # Write-only to the foundation group and CloudTrail's own stream prefix.
  # No Delete*, no other groups, no Resource "*".
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "CloudTrailWriteFoundationLogStreams"
        Effect = "Allow"
        Action = [
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:DescribeLogStreams",
        ]
        Resource = [
          aws_cloudwatch_log_group.foundation.arn,
          "${aws_cloudwatch_log_group.foundation.arn}:log-stream:${local.cloudtrail_stream_prefix}*",
        ]
      },
    ]
  })
}

# --- VPC flow logs role -------------------------------------------------------

resource "aws_iam_role" "vpc_flow_logs" {
  name = "${local.name_prefix}-vpc-flow-logs"

  # Official AWS-recommended trust for flow logs: SourceAccount plus ArnLike
  # on the vpc-flow-log/* ARN prefix (the flow log ID is unknown at plan time).
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "VpcFlowLogsAssumeRole"
        Effect    = "Allow"
        Principal = { Service = "vpc-flow-logs.amazonaws.com" }
        Action    = "sts:AssumeRole"
        Condition = {
          StringEquals = { "aws:SourceAccount" = var.account_id }
          ArnLike      = { "aws:SourceArn" = "arn:aws:ec2:${var.aws_region}:${var.account_id}:vpc-flow-log/*" }
        }
      },
    ]
  })

  tags = local.tags
}

resource "aws_iam_role_policy" "vpc_flow_logs" {
  name = "${local.name_prefix}-vpc-flow-logs"
  role = aws_iam_role.vpc_flow_logs.id

  # Writes limited to the known pre-created foundation group and its
  # streams. The only Resource "*" statement is read-only DescribeLogGroups
  # (required by the flow logs API) conditioned on aws:RequestedRegion.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid    = "FlowLogsWriteFoundationGroup"
        Effect = "Allow"
        Action = [
          "logs:CreateLogGroup",
          "logs:CreateLogStream",
          "logs:PutLogEvents",
          "logs:DescribeLogStreams",
        ]
        Resource = [
          aws_cloudwatch_log_group.foundation.arn,
          "${aws_cloudwatch_log_group.foundation.arn}:log-stream:*",
        ]
      },
      {
        Sid      = "FlowLogsDescribeLogGroupsRegionalReadOnly"
        Effect   = "Allow"
        Action   = "logs:DescribeLogGroups"
        Resource = "*"
        Condition = {
          StringEquals = { "aws:RequestedRegion" = var.aws_region }
        }
      },
    ]
  })
}

resource "aws_flow_log" "main" {
  vpc_id                   = aws_vpc.main.id
  traffic_type             = "REJECT"
  log_destination_type     = "cloud-watch-logs"
  log_destination          = aws_cloudwatch_log_group.foundation.arn
  iam_role_arn             = aws_iam_role.vpc_flow_logs.arn
  max_aggregation_interval = 600

  # The flow log API request must not run before its write permissions exist.
  depends_on = [aws_iam_role_policy.vpc_flow_logs]

  tags = merge(local.tags, { Name = "${local.name_prefix}-flow-log" })
}
