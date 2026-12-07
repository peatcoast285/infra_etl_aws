output "state_bucket_name" {
  value = aws_s3_bucket.state.bucket
}

output "state_key_arn" {
  value = aws_kms_key.state.arn
}

output "terraform_state_access_policy_arn" {
  value = aws_iam_policy.terraform_state_access.arn
}
