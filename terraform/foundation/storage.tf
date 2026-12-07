# Environment storage: exactly two buckets per environment (warehouse and
# platform) plus one rotating foundation KMS key. The shared Terraform state
# bucket remains owned exclusively by terraform/bootstrap and is NOT created
# or modified here. The existing local airflow-lab bucket is lab data owned
# outside Terraform and stays untouched.
#
# Policy source contract: every policy document below is a plain jsonencode
# expression, NOT a data.aws_iam_policy_document. The native mocked provider
# replaces computed data-source output (the .json attribute) with random
# values, which would make policy contract tests meaningless; a jsonencode
# expression is first-class configuration, so mocked tests inspect the
# ACTUAL policy JSON passed to KMS/S3. This follows the same simple approach
# already used by terraform/bootstrap. No provider aliases, test factories,
# or fake mocked policy data are introduced.
#
# LocalStack note: SSE-KMS, TLS-only, and ownership controls are accepted by
# the emulator API but only nominally enforced over plain HTTP; a clean local
# apply is configuration evidence, never AWS security parity.

resource "aws_kms_key" "foundation" {
  description             = "${var.project} ${var.environment} foundation encryption (buckets, CloudTrail, CloudWatch Logs, ECR)"
  deletion_window_in_days = 30
  enable_key_rotation     = true

  # Key policy: account IAM administration for recovery (kms:* to the
  # account root), plus CloudTrail log encryption scoped to this
  # environment's trail identity. CloudTrail needs GenerateDataKey* to
  # encrypt log files (scoped by SourceAccount, SourceArn, and the
  # CloudTrail encryption context) and DescribeKey to validate the key,
  # including when the platform bucket uses S3 Bucket Keys on top of
  # SSE-KMS. DescribeKey is a SEPARATE statement WITHOUT the kms
  # encryption-context condition — a DescribeKey request carries no
  # encryption context — but stays scoped to SourceAccount and this
  # environment's trail SourceArn. No other principals are expanded.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableAccountIamAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:aws:iam::${var.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowCloudTrailLogEncryption"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "kms:GenerateDataKey*"
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceAccount" = var.account_id }
          ArnEquals    = { "aws:SourceArn" = local.trail_arn }
          StringLike = {
            "kms:EncryptionContext:aws:cloudtrail:arn" = "arn:aws:cloudtrail:${var.aws_region}:${var.account_id}:trail/*"
          }
        }
      },
      {
        Sid       = "AllowCloudTrailDescribeKey"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "kms:DescribeKey"
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceAccount" = var.account_id }
          ArnEquals    = { "aws:SourceArn" = local.trail_arn }
        }
      },
      # CloudWatch Logs encryption for the foundation log group. The
      # regional logs service principal encrypts log data with this key;
      # encryption operations are scoped by the exact aws:logs encryption
      # context (the group ARN constructed in logging.tf from validated
      # inputs, so this policy never references the group resource and the
      # Key -> Group -> Key graph stays acyclic). No other principals.
      {
        Sid       = "AllowCloudWatchLogsFoundationGroupEncryption"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.aws_region}.amazonaws.com" }
        Action = [
          "kms:Encrypt",
          "kms:Decrypt",
          "kms:ReEncrypt*",
          "kms:GenerateDataKey*",
        ]
        Resource = "*"
        # Condition form per the AWS CloudWatch Logs KMS guide (ArnEquals on
        # the aws:logs encryption context); no aws:SourceAccount, which that
        # guide does not document for this principal.
        Condition = {
          ArnEquals = {
            "kms:EncryptionContext:aws:logs:arn" = local.foundation_log_group_arn
          }
        }
      },
      # DescribeKey is separate WITHOUT the encryption-context condition:
      # a DescribeKey request carries no encryption context. Key metadata
      # only, bounded to the regional logs service principal.
      {
        Sid       = "AllowCloudWatchLogsDescribeKey"
        Effect    = "Allow"
        Principal = { Service = "logs.${var.aws_region}.amazonaws.com" }
        Action    = "kms:DescribeKey"
        Resource  = "*"
      },
    ]
  })

  tags = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_kms_alias" "foundation" {
  name          = "alias/${local.name_prefix}-foundation"
  target_key_id = aws_kms_key.foundation.key_id
}

# --- Warehouse bucket -------------------------------------------------------

resource "aws_s3_bucket" "warehouse" {
  bucket = local.warehouse_bucket_name
  tags   = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "warehouse" {
  bucket = aws_s3_bucket.warehouse.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "warehouse" {
  bucket                  = aws_s3_bucket.warehouse.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "warehouse" {
  bucket = aws_s3_bucket.warehouse.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "warehouse" {
  bucket = aws_s3_bucket.warehouse.id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.foundation.arn
      sse_algorithm     = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

# Warehouse lifecycle: current Iceberg objects have NO age-based deletion
# (Iceberg maintenance owns snapshot/orphan cleanup). Only noncurrent
# versions expire (dev 30 / prod 365 days) and multipart uploads abort
# after 7 days.
resource "aws_s3_bucket_lifecycle_configuration" "warehouse" {
  bucket = aws_s3_bucket.warehouse.id

  rule {
    id     = "warehouse-version-hygiene"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = local.multipart_abort_days
    }

    noncurrent_version_expiration {
      noncurrent_days = local.warehouse_noncurrent_days
    }
  }
}

resource "aws_s3_bucket_policy" "warehouse" {
  bucket = aws_s3_bucket.warehouse.id

  # TLS-only, SSE-KMS-required, and foundation-key-only denies. jsonencode
  # per the policy source contract above; statements and resource ARN
  # references are unchanged from the previous policy-document source.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.warehouse.arn,
          "${aws_s3_bucket.warehouse.arn}/*",
        ]
        Condition = {
          Bool = { "aws:SecureTransport" = "false" }
        }
      },
      {
        Sid       = "DenyNonKmsEncryption"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.warehouse.arn}/*"
        Condition = {
          StringNotEquals = { "s3:x-amz-server-side-encryption" = "aws:kms" }
        }
      },
      {
        Sid       = "DenyWrongKmsKey"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.warehouse.arn}/*"
        Condition = {
          StringNotEquals = { "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.foundation.arn }
        }
      },
    ]
  })
}

# --- Platform bucket ----------------------------------------------------------

resource "aws_s3_bucket" "platform" {
  bucket = local.platform_bucket_name
  tags   = local.tags

  lifecycle {
    prevent_destroy = true
  }
}

resource "aws_s3_bucket_versioning" "platform" {
  bucket = aws_s3_bucket.platform.id

  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_public_access_block" "platform" {
  bucket                  = aws_s3_bucket.platform.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "platform" {
  bucket = aws_s3_bucket.platform.id

  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "platform" {
  bucket = aws_s3_bucket.platform.id

  rule {
    apply_server_side_encryption_by_default {
      kms_master_key_id = aws_kms_key.foundation.arn
      sse_algorithm     = "aws:kms"
    }
    bucket_key_enabled = true
  }
}

# Platform lifecycle. Current-version expiry exists ONLY on the operational
# prefixes below; the audit prefix and any other current objects are kept
# indefinitely. Noncurrent versions expire dev 30 / prod 90 days; multipart
# uploads abort after 7 days.
resource "aws_s3_bucket_lifecycle_configuration" "platform" {
  bucket = aws_s3_bucket.platform.id

  rule {
    id     = "platform-version-hygiene"
    status = "Enabled"

    filter {}

    abort_incomplete_multipart_upload {
      days_after_initiation = local.multipart_abort_days
    }

    noncurrent_version_expiration {
      noncurrent_days = local.platform_noncurrent_days
    }
  }

  rule {
    id     = "expire-glue-tmp"
    status = "Enabled"

    filter {
      prefix = local.prefix_glue_tmp
    }

    expiration {
      days = local.glue_tmp_retention_days
    }
  }

  rule {
    id     = "expire-spark-ui"
    status = "Enabled"

    filter {
      prefix = local.prefix_spark_ui
    }

    expiration {
      days = local.spark_ui_retention_days
    }
  }

  rule {
    id     = "expire-airflow-logs"
    status = "Enabled"

    filter {
      prefix = local.prefix_airflow_logs
    }

    expiration {
      days = local.airflow_log_retention_days
    }
  }

  rule {
    id     = "expire-glue-jobs"
    status = "Enabled"

    filter {
      prefix = local.prefix_glue_jobs
    }

    expiration {
      days = var.glue_artifact_retention_days
    }
  }

  rule {
    id     = "expire-releases"
    status = "Enabled"

    filter {
      prefix = local.prefix_releases
    }

    expiration {
      days = var.glue_artifact_retention_days
    }
  }
}

resource "aws_s3_bucket_policy" "platform" {
  bucket = aws_s3_bucket.platform.id

  # Platform bucket policy: TLS/SSE-KMS enforcement identical to the
  # warehouse bucket, plus scoped CloudTrail delivery statements limited
  # to this account and this environment's trail ARN writing under audit/.
  # jsonencode per the policy source contract above.
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DenyInsecureTransport"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:*"
        Resource = [
          aws_s3_bucket.platform.arn,
          "${aws_s3_bucket.platform.arn}/*",
        ]
        Condition = {
          Bool = { "aws:SecureTransport" = "false" }
        }
      },
      {
        Sid       = "DenyNonKmsEncryption"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.platform.arn}/*"
        Condition = {
          StringNotEquals = { "s3:x-amz-server-side-encryption" = "aws:kms" }
        }
      },
      {
        Sid       = "DenyWrongKmsKey"
        Effect    = "Deny"
        Principal = "*"
        Action    = "s3:PutObject"
        Resource  = "${aws_s3_bucket.platform.arn}/*"
        Condition = {
          StringNotEquals = { "s3:x-amz-server-side-encryption-aws-kms-key-id" = aws_kms_key.foundation.arn }
        }
      },
      {
        Sid       = "AllowCloudTrailBucketAclCheck"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:GetBucketAcl"
        Resource  = aws_s3_bucket.platform.arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = var.account_id }
          ArnEquals    = { "aws:SourceArn" = local.trail_arn }
        }
      },
      {
        Sid       = "AllowCloudTrailLogDelivery"
        Effect    = "Allow"
        Principal = { Service = "cloudtrail.amazonaws.com" }
        Action    = "s3:PutObject"
        # Scoped to the exact CloudTrail delivery path under the audit
        # prefix: audit/AWSLogs/<account-id>/*. Matches the trail's
        # s3_key_prefix (trim of local.prefix_audit_logs) so delivery
        # cannot write elsewhere in the bucket.
        Resource = "${aws_s3_bucket.platform.arn}/${local.prefix_audit_logs}AWSLogs/${var.account_id}/*"
        Condition = {
          StringEquals = {
            "aws:SourceAccount" = var.account_id
            "s3:x-amz-acl"      = "bucket-owner-full-control"
          }
          ArnEquals = { "aws:SourceArn" = local.trail_arn }
        }
      },
    ]
  })
}
