variable "aws_region" {
  type        = string
  description = "AWS region for all foundation resources."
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
  description = "Twelve-digit AWS account ID used in bucket names and policy conditions. Local phase: fixed LocalStack account 000000000000."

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

variable "vpc_cidr" {
  type        = string
  description = "Environment VPC CIDR. Contract: dev = 10.10.0.0/16, prod = 10.20.0.0/16."

  validation {
    condition = (
      (var.environment == "dev" && var.vpc_cidr == "10.10.0.0/16") ||
      (var.environment == "prod" && var.vpc_cidr == "10.20.0.0/16")
    )
    error_message = "vpc_cidr must be 10.10.0.0/16 for dev and 10.20.0.0/16 for prod."
  }
}

variable "availability_zones" {
  type        = list(string)
  description = "Availability zones for the environment. Contract: dev uses two zones (us-east-1a, us-east-1b); prod uses three (us-east-1a, us-east-1b, us-east-1c)."

  validation {
    condition = (
      (var.environment == "dev" && length(var.availability_zones) == 2) ||
      (var.environment == "prod" && length(var.availability_zones) == 3)
    )
    error_message = "dev requires exactly two availability zones and prod requires exactly three."
  }

  validation {
    condition     = length(distinct(var.availability_zones)) == length(var.availability_zones)
    error_message = "availability_zones must not contain duplicates."
  }
}

variable "budget_amount" {
  type        = number
  description = "Monthly budget limit in USD. Mandatory positive deployment input with no default; the local phase supplies a dummy value with no operational meaning."

  validation {
    condition     = var.budget_amount > 0
    error_message = "budget_amount must be a positive number."
  }
}

variable "budget_notification_email" {
  type        = string
  description = "Budget alert recipient email. Mandatory non-empty valid address with no default; never a real recipient in committed examples."

  validation {
    condition     = can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", var.budget_notification_email))
    error_message = "budget_notification_email must be a non-empty valid email address."
  }
}

variable "enable_budgets_api" {
  type        = bool
  description = "Explicit emulator-capability flag. The pinned LocalStack (2026.3.0 and 2026.9.0) does not support the AWS Budgets API (DescribeBudgets), so this must stay false for any local apply; the budget resource is created only when the flag is true. Native mocked contract tests set it true to exercise the full budget configuration for dev and prod. Setting it true against LocalStack is an operator error, never a fallback to real AWS."
  default     = false
}

variable "glue_artifact_retention_days" {
  type        = number
  description = "Minimum current-version retention (days) for versioned Glue job and release artifacts in the platform bucket. Contract: at least 365."

  default = 365

  validation {
    condition     = var.glue_artifact_retention_days >= 365
    error_message = "glue_artifact_retention_days must be at least 365 days."
  }
}
