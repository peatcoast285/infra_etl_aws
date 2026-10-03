variable "aws_region" {
  type        = string
  description = "AWS region for the state bucket."
  default     = "us-east-1"
}

variable "account_id" {
  type        = string
  description = "Twelve-digit AWS account ID used in the shared bucket name and KMS administration policy."

  validation {
    condition     = can(regex("^[0-9]{12}$", var.account_id))
    error_message = "account_id must be a twelve-digit AWS account ID."
  }
}

variable "project" {
  type        = string
  description = "Lowercase project identifier."
  default     = "qt-data"

  validation {
    condition     = can(regex("^[a-z0-9](?:[a-z0-9-]{0,25}[a-z0-9])?$", var.project))
    error_message = "project must be 1-27 lowercase letters, digits, or hyphens and start and end with a letter or digit."
  }
}

variable "owner" {
  type        = string
  description = "Owning team or person tag."

  validation {
    condition     = length(trimspace(var.owner)) > 0
    error_message = "owner must not be empty."
  }
}

variable "classification" {
  type        = string
  description = "Data classification tag."
  default     = "confidential"
}
