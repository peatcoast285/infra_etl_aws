variable "aws_region" {
  type        = string
  description = "AWS region for all data-platform resources."
  default     = "us-east-1"
}

variable "environment" {
  type        = string
  description = "Deployment environment. Exactly two environments exist: dev and prod."

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be \"dev\" or \"prod\"."
  }
}

variable "account_id" {
  type        = string
  description = "Twelve-digit AWS account ID. Local phase: fixed LocalStack account 000000000000."

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a twelve-digit AWS account ID."
  }
}

variable "project" {
  type        = string
  description = "Lowercase project identifier used in every resource name and tag."
  default     = "qt-data"

  validation {
    condition     = can(regex("^[a-z0-9](?:[a-z0-9-]{0,25}[a-z0-9])?$", var.project))
    error_message = "project must be 1-27 lowercase letters, digits, or hyphens and start and end with a letter or digit."
  }
}

variable "owner" {
  type        = string
  description = "Owning team or person tag (mandatory tag on every resource)."

  validation {
    condition     = length(trimspace(var.owner)) > 0
    error_message = "owner must not be empty."
  }
}

variable "classification" {
  type        = string
  description = "Data classification tag (mandatory tag on every resource)."
  default     = "confidential"

  validation {
    condition     = length(trimspace(var.classification)) > 0
    error_message = "classification must not be empty."
  }
}

variable "enable_rds_api" {
  type        = bool
  description = "Explicit emulator-capability flag. LocalStack does not emulate RDS (the local database is the external Compose PostgreSQL), so this must stay false for any local apply; every RDS-related resource is created only when the flag is true. Native mocked contract tests set it true to exercise the full dev and prod RDS configuration. Setting it true against LocalStack is an operator error, never a fallback to real AWS."
  default     = false
}

variable "enable_exporter_role" {
  type        = bool
  description = "Also generate a monitoring-exporter application role (pg_monitor only) and secret. Local Compose uses it for postgres-exporter; AWS monitoring uses CloudWatch and Database Insights, so this stays false there."
  default     = false
}

variable "data_cluster_security_group_id" {
  type        = string
  description = "Security group of the data cluster (EKS). Allowed to reach PostgreSQL on 5432. Local phase: dummy placeholder, since no RDS is applied."

  validation {
    condition     = can(regex("^sg-[0-9a-f]{8,17}$", var.data_cluster_security_group_id))
    error_message = "data_cluster_security_group_id must be a security group ID (sg-...)."
  }
}

variable "glue_connection_security_group_id" {
  type        = string
  description = "Security group of the Glue network connection. Allowed to reach PostgreSQL on 5432. Local phase: dummy placeholder."

  validation {
    condition     = can(regex("^sg-[0-9a-f]{8,17}$", var.glue_connection_security_group_id))
    error_message = "glue_connection_security_group_id must be a security group ID (sg-...)."
  }
}

variable "bootstrap_security_group_id" {
  type        = string
  description = "Security group of the explicit database-bootstrap path. Allowed to reach PostgreSQL on 5432. Local phase: dummy placeholder."

  validation {
    condition     = can(regex("^sg-[0-9a-f]{8,17}$", var.bootstrap_security_group_id))
    error_message = "bootstrap_security_group_id must be a security group ID (sg-...)."
  }
}

variable "alarm_action_arns" {
  type        = list(string)
  description = "Optional notification targets for the connection-usage alarm. Alert-channel customization is deferred, so the default is none."
  default     = []
}

variable "admin_cidrs" {
  type        = list(string)
  description = "IPv4 CIDR blocks allowed to reach the public EKS API endpoint. Required and non-empty; 0.0.0.0/0 (any /0) is never allowed."

  validation {
    condition = (
      length(var.admin_cidrs) > 0 &&
      alltrue([for c in var.admin_cidrs : can(cidrnetmask(c)) && !endswith(c, "/0")])
    )
    error_message = "admin_cidrs must be a non-empty list of IPv4 CIDRs and must never contain 0.0.0.0/0."
  }
}

variable "admin_role_arn" {
  type        = string
  description = "IAM role ARN that receives the EKS cluster-admin access entry (cluster scope). Required."

  validation {
    condition     = can(regex("^arn:aws:iam::[0-9]{12}:role/.+", var.admin_role_arn))
    error_message = "admin_role_arn must be an IAM role ARN."
  }
}

variable "prod_account_id" {
  type        = string
  description = "Twelve-digit AWS account ID of prod. Used only by the environment/account guard on the EKS cluster (dev requires account_id != prod_account_id, prod requires equality); never sent to any API. Local phase: a different dummy value than the LocalStack account."

  validation {
    condition     = can(regex("^[0-9]{12}$", var.prod_account_id))
    error_message = "prod_account_id must be a twelve-digit AWS account ID."
  }
}

variable "enable_node_launch_template" {
  type        = bool
  description = "Explicit emulator-capability flag, same pattern as enable_rds_api: the IMDSv2 (hop limit 1) node-group launch template is created and attached only when true. LocalStack does not support node-group launch templates, so only local.tfvars.example sets it false; mocked tests prove the dev and prod values with it true."
  default     = true
}

variable "system_node_scaling" {
  type = object({
    min     = number
    desired = number
    max     = number
  })
  description = "Local substitute for the specification's per-environment system node-group scaling in locals.tf (RAM-limited local Docker). Leave null everywhere else."
  default     = null
}
