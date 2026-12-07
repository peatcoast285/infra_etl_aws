# terraform/data-platform — environment data-platform root (task #13).
#
# Scope: one minimal direct-resource Terraform root per environment
# (dev/prod contracts, no Terragrunt, no module framework). It owns the
# PostgreSQL and EKS layers; the foundation root (VPC, subnets, KMS) is read only
# through terraform_remote_state. Files:
#   foundation.tf  read-only remote state of the foundation layer
#   locals.tf      derived per-environment contracts (RDS sizing, roles)
#   secrets.tf     Terraform-generated application passwords stored in
#                  KMS-encrypted Secrets Manager secrets (APPLIED LOCALLY)
#   postgres.tf    RDS PostgreSQL 17.11, parameter group, security group,
#                  enhanced monitoring, connection alarm (NOT applyable
#                  locally: gated by the explicit enable_rds_api flag)
#   eks.tf         EKS data cluster, system node group, Pod Identity roles
#                  (task #14; APPLIED LOCALLY to LocalStack EKS)
#
# Current phase is LocalStack-only for dev; prod is validated statically and
# through native mocked tests. LocalStack does not emulate RDS: locally the
# database is the external Compose PostgreSQL (local/compose.yaml) whose
# bootstrap job (local/postgres/bootstrap.sh) reads the secrets created
# here. Everything applied locally is AWS-runtime-unverified.
