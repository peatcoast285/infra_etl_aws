mock_provider "aws" {
  mock_resource "aws_kms_key" {
    defaults = {
      arn    = "arn:aws:kms:us-east-1:123456789012:key/test"
      key_id = "test"
    }
  }

  mock_resource "aws_s3_bucket" {
    defaults = {
      arn = "arn:aws:s3:::qt-data-shared-123456789012-terraform-state"
      id  = "qt-data-shared-123456789012-terraform-state"
    }
  }
}

run "state_is_versioned_encrypted_and_protected" {
  command = apply

  variables {
    account_id = "123456789012"
    owner      = "platform-owner"
  }

  assert {
    condition     = aws_s3_bucket_versioning.state.versioning_configuration[0].status == "Enabled"
    error_message = "Terraform state must retain S3 versions."
  }

  assert {
    condition     = one(one(aws_s3_bucket_server_side_encryption_configuration.state.rule).apply_server_side_encryption_by_default).sse_algorithm == "aws:kms"
    error_message = "Terraform state must use SSE-KMS."
  }

  assert {
    condition     = one(one(aws_s3_bucket_lifecycle_configuration.state.rule).noncurrent_version_expiration).noncurrent_days == 365
    error_message = "Only noncurrent state versions may expire after 365 days."
  }

  assert {
    condition     = one(aws_s3_bucket_lifecycle_configuration.state.rule).abort_incomplete_multipart_upload[0].days_after_initiation == 7
    error_message = "Incomplete state uploads must be aborted after seven days."
  }

  assert {
    condition     = aws_s3_bucket_public_access_block.state.block_public_policy && aws_s3_bucket_public_access_block.state.restrict_public_buckets
    error_message = "The state bucket must block public access."
  }

  assert {
    condition     = jsonencode(one([for statement in jsondecode(aws_s3_bucket_policy.state.policy).Statement : statement if statement.Sid == "DenyNonKmsEncryption"]).Condition) == jsonencode({ StringNotEquals = { "s3:x-amz-server-side-encryption" = "aws:kms" } }) && jsonencode(one([for statement in jsondecode(aws_s3_bucket_policy.state.policy).Statement : statement if statement.Sid == "DenyWrongKmsKey"]).Condition) == jsonencode({ StringNotEquals = { "s3:x-amz-server-side-encryption-aws-kms-key-id" = "arn:aws:kms:us-east-1:123456789012:key/test" } })
    error_message = "The state bucket must require the configured KMS key for every write."
  }

  assert {
    condition     = contains(one([for statement in jsondecode(aws_iam_policy.terraform_state_access.policy).Statement : statement if statement.Sid == "LockState"]).Action, "s3:DeleteObject")
    error_message = "The state-access policy must permit native S3 lock release."
  }

  assert {
    condition     = !contains(one([for statement in jsondecode(aws_iam_policy.terraform_state_access.policy).Statement : statement if statement.Sid == "ReadWriteState"]).Action, "s3:DeleteObject")
    error_message = "The state-access policy must not permit state deletion."
  }
}
