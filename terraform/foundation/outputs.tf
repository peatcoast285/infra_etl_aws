output "vpc_id" {
  value       = aws_vpc.main.id
  description = "Environment VPC ID."
}

output "public_subnet_ids" {
  value       = aws_subnet.public[*].id
  description = "Public subnet IDs, one per availability zone."
}

output "private_subnet_ids" {
  value       = aws_subnet.private[*].id
  description = "Private subnet IDs, one per availability zone."
}

output "nat_gateway_ids" {
  value       = aws_nat_gateway.main[*].id
  description = "NAT gateway IDs (dev: one shared; prod: one per AZ)."
}

output "s3_gateway_endpoint_id" {
  value       = aws_vpc_endpoint.s3.id
  description = "S3 Gateway VPC endpoint ID."
}

output "foundation_key_arn" {
  value       = aws_kms_key.foundation.arn
  description = "Foundation KMS key ARN (buckets, CloudTrail, ECR)."
}

output "warehouse_bucket_name" {
  value       = aws_s3_bucket.warehouse.bucket
  description = "Environment warehouse bucket name."
}

output "warehouse_bucket_arn" {
  value       = aws_s3_bucket.warehouse.arn
  description = "Environment warehouse bucket ARN."
}

output "platform_bucket_name" {
  value       = aws_s3_bucket.platform.bucket
  description = "Environment platform bucket name."
}

output "platform_bucket_arn" {
  value       = aws_s3_bucket.platform.arn
  description = "Environment platform bucket ARN."
}

output "cloudtrail_name" {
  value       = aws_cloudtrail.main.name
  description = "CloudTrail trail name."
}

output "cloudtrail_arn" {
  value       = aws_cloudtrail.main.arn
  description = "CloudTrail trail ARN."
}

output "ecr_repository_url" {
  value       = aws_ecr_repository.airflow.repository_url
  description = "ECR repository URL for release images."
}
