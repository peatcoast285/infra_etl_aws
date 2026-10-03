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
