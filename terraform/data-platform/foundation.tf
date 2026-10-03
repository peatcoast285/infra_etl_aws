# Read-only view of this environment's foundation layer (VPC, private
# subnets, foundation KMS key). Layers never write each other's state.
#
# The committed config is the real-AWS shape (shared state bucket, per-env
# key). In the LocalStack phase the git-ignored provider_override.tf
# replaces `config` with the local endpoints and dummy credentials (see
# provider_override.tf.example).
data "terraform_remote_state" "foundation" {
  backend = "s3"

  config = {
    bucket = "${var.project}-shared-${var.account_id}-terraform-state"
    key    = "${var.environment}/foundation/terraform.tfstate"
    region = var.aws_region
  }
}
