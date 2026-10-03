output "app_secret_arns" {
  value       = { for role, secret in aws_secretsmanager_secret.app : role => secret.arn }
  description = "Secrets Manager ARNs of the generated application credentials, by role."
}

output "app_secret_names" {
  value       = { for role, secret in aws_secretsmanager_secret.app : role => secret.name }
  description = "Secrets Manager names of the generated application credentials, by role."
}

output "postgres_endpoint" {
  value       = one(aws_db_instance.postgres[*].address)
  description = "RDS endpoint address (null when RDS is not applied, e.g. LocalStack)."
}

output "postgres_master_secret_arn" {
  value       = try(aws_db_instance.postgres[0].master_user_secret[0].secret_arn, null)
  description = "RDS-managed master secret ARN (bootstrap only; null when RDS is not applied)."
}

output "eks_cluster_name" {
  value       = aws_eks_cluster.main.name
  description = "EKS data cluster name."
}

output "eks_cluster_endpoint" {
  value       = aws_eks_cluster.main.endpoint
  description = "EKS data cluster API endpoint."
}

output "eks_cluster_security_group_id" {
  value       = aws_eks_cluster.main.vpc_config[0].cluster_security_group_id
  description = "Security group EKS creates for the data cluster."
}

output "eks_node_role_arn" {
  value       = aws_iam_role.eks_node.arn
  description = "IAM role ARN of the managed system nodes."
}

output "karpenter_controller_role_arn" {
  value       = aws_iam_role.karpenter_controller.arn
  description = "IAM role ARN the Karpenter controller assumes through EKS Pod Identity (kube-system/karpenter)."
}
