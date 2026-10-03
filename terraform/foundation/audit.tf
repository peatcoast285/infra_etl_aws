# CloudTrail audit for the environment.
#
# Contract:
#   - Management events: enabled in both environments (dedicated selector,
#     read_write_type "All", no data resources so write/read coverage of
#     management events is never constrained).
#   - Data events: prod ONLY — a second selector with S3 object-level
#     write/delete events (read_write_type "WriteOnly",
#     include_management_events false) on the warehouse and platform
#     buckets. Read data events are never enabled. Dev renders only the
#     management selector.
#   - Logs are encrypted with the foundation KMS key and delivered under the
#     platform bucket audit/ prefix (local.prefix_audit_logs). The trail's
#     s3_key_prefix, the bucket policy PutObject resource in storage.tf, and
#     the KMS key policy conditions must all describe that same prefix.
#   - A CloudWatch Logs copy is delivered to the shared foundation log group
#     through a dedicated cloudtrail-scoped IAM role (logging.tf); the trail
#     depends on that role's inline write policy.
#   - DataResource values are ARN prefixes, not IAM-style wildcards: the
#     AWS CloudTrail API_DataResource reference uses the bucket ARN ending
#     in "/" (optionally followed by object-name prefixes), so a literal
#     "/*" suffix would match a path starting with an asterisk character.
#   - enable_log_file_validation is on for structural digest integrity.
#   - The trail depends on the platform bucket delivery policy and SSE
#     configuration so the trail can never be created before CloudTrail's
#     delivery permissions exist.
#
# LocalStack note: the emulator accepts the CloudTrail API surface; actual
# log delivery, encryption parity, and selector enforcement are NOT
# exercised locally. Terraform graph/API/config checks are distinct from
# real AWS delivery behavior. No AWS delivery is claimed as verified here.
#
# References:
#   https://docs.aws.amazon.com/awscloudtrail/latest/APIReference/API_EventSelector.html
#   https://docs.aws.amazon.com/awscloudtrail/latest/APIReference/API_DataResource.html
#   https://docs.aws.amazon.com/awscloudtrail/latest/userguide/create-s3-bucket-policy-for-cloudtrail.html

locals {
  # Prod-only S3 data-event resource list. DataResource values are ARN
  # prefixes ending in "/" per the AWS API_DataResource reference; the
  # trailing slash makes the whole bucket a prefix match. Empty in dev.
  s3_data_event_values = var.environment == "prod" ? [
    "${aws_s3_bucket.warehouse.arn}/",
    "${aws_s3_bucket.platform.arn}/",
  ] : []
}

resource "aws_cloudtrail" "main" {
  name                          = local.trail_name
  s3_bucket_name                = aws_s3_bucket.platform.id
  s3_key_prefix                 = trimsuffix(local.prefix_audit_logs, "/")
  include_global_service_events = true
  is_multi_region_trail         = true
  enable_logging                = true
  enable_log_file_validation    = true
  kms_key_id                    = aws_kms_key.foundation.arn

  # CloudWatch Logs copy (Trivy AWS0162). The group ARN carries the ":*"
  # stream suffix per the CloudTrail API contract; on provider AWS 6.66 the
  # logGroup .arn already resolves without a duplicated suffix (pinned
  # official docs). Delivery uses the dedicated cloudtrail-logs role.
  cloud_watch_logs_group_arn = "${aws_cloudwatch_log_group.foundation.arn}:*"
  cloud_watch_logs_role_arn  = aws_iam_role.cloudtrail_logs.arn

  # Selector 1: management events in both environments. No data_resource
  # blocks, so read_write_type applies only to management coverage ("All").
  event_selector {
    read_write_type           = "All"
    include_management_events = true
  }

  # Selector 2 (prod only): S3 data events, write/delete only. Management
  # events are excluded here because selector 1 already covers them.
  dynamic "event_selector" {
    for_each = var.environment == "prod" ? [1] : []

    content {
      read_write_type           = "WriteOnly"
      include_management_events = false

      data_resource {
        type   = "AWS::S3::Object"
        values = local.s3_data_event_values
      }
    }
  }

  # Never create the trail before its delivery policy and bucket encryption
  # configuration exist (create-trail-before-delivery-policy race), and
  # never before CloudTrail's CloudWatch Logs write permissions exist.
  depends_on = [
    aws_s3_bucket_policy.platform,
    aws_s3_bucket_server_side_encryption_configuration.platform,
    aws_iam_role_policy.cloudtrail_logs,
  ]

  tags = merge(local.tags, { Name = local.trail_name })
}
