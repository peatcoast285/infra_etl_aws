.PHONY: validate terraform-validate terraform-local-guard terraform-local-check terraform-local-init terraform-local-validate terraform-local-test terraform-local-plan terraform-local-apply terraform-local-migrate-state terraform-local-plan-check terraform-foundation-local-guard terraform-foundation-local-check terraform-foundation-local-init terraform-foundation-local-validate terraform-foundation-local-test terraform-foundation-local-plan terraform-foundation-local-apply terraform-foundation-local-plan-check terraform-data-platform-local-guard terraform-data-platform-local-check terraform-data-platform-local-init terraform-data-platform-local-validate terraform-data-platform-local-test terraform-data-platform-local-plan terraform-data-platform-local-apply terraform-data-platform-local-plan-check up full-up core-up ui-up ui-down ui-check ui-test health gitops-check down reset airflow-up airflow-ui grafana-ui prometheus-management-ui prometheus-data-ui datahub-ui fluent-bit-data-logs fluent-bit-management-logs cloudwatch-logs

validate:
	./scripts/validate.sh

# LocalStack-only Terraform bootstrap surface (task #11). Safe local-only by
# default; no real AWS credentials, endpoints, or accounts are accepted.
# Ordered local sequence:
#   make terraform-local-guard          # offline wrapper guard tests
#   make terraform-local-check          # LocalStack endpoint + account 000000000000
#   make terraform-local-init           # init with default local state
#   make terraform-local-validate       # fmt -check + plain validate (no var file, no TF_VAR_*)
#   make terraform-local-test           # native mock tests
#   make terraform-local-plan           # plan -var-file=local.tfvars -out=bootstrap-local.tfplan
#   make terraform-local-apply          # apply the saved plan
#   make terraform-local-migrate-state  # verified noninteractive migration to LocalStack S3
#   make terraform-local-plan-check     # must exit 0 (no drift) after migration
terraform-local-guard:
	sh ./scripts/test_terraform_local.sh bootstrap

terraform-local-check:
	./scripts/terraform_local.sh bootstrap check

terraform-local-init:
	./scripts/terraform_local.sh bootstrap init-local

terraform-local-validate:
	./scripts/terraform_local.sh bootstrap validate

terraform-local-test:
	./scripts/terraform_local.sh bootstrap test

terraform-local-plan:
	./scripts/terraform_local.sh bootstrap plan

terraform-local-apply:
	./scripts/terraform_local.sh bootstrap apply

terraform-local-migrate-state:
	./scripts/terraform_local.sh bootstrap migrate-state

terraform-local-plan-check:
	./scripts/terraform_local.sh bootstrap plan-check

# LocalStack-only Terraform foundation surface (task #12). Same confinement
# as the task #11 bootstrap surface, but the foundation root initializes
# directly against the shared LocalStack S3 backend key
# dev/foundation/terraform.tfstate (no local-state phase, no migrate-state).
# Ordered local sequence (requires the accepted bootstrap migration done):
#   make terraform-foundation-local-guard       # offline wrapper guard tests
#   make terraform-foundation-local-check       # endpoint + account + shared bucket
#   make terraform-foundation-local-init        # init with the S3 backend config
#   make terraform-foundation-local-validate    # fmt -check + plain validate
#   make terraform-foundation-local-test        # native mock tests + invalid-input CLI check
#   make terraform-foundation-local-plan        # plan -> saved plan + show -json inspection + SHA256 provenance
#   make terraform-foundation-local-apply       # apply ONLY the digest-verified saved plan
#   make terraform-foundation-local-plan-check  # must exit 0 (no drift) after apply
terraform-foundation-local-guard:
	sh ./scripts/test_terraform_local.sh foundation

terraform-foundation-local-check:
	./scripts/terraform_local.sh foundation check

terraform-foundation-local-init:
	./scripts/terraform_local.sh foundation init

terraform-foundation-local-validate:
	./scripts/terraform_local.sh foundation validate

terraform-foundation-local-test:
	./scripts/terraform_local.sh foundation test

terraform-foundation-local-plan:
	./scripts/terraform_local.sh foundation plan

terraform-foundation-local-apply:
	./scripts/terraform_local.sh foundation apply

terraform-foundation-local-plan-check:
	./scripts/terraform_local.sh foundation plan-check

# LocalStack-only Terraform data-platform surface (task #13): generated
# application passwords in Secrets Manager (applied locally) and the RDS
# PostgreSQL contract (native mocked tests only; LocalStack has no RDS).
# Requires the accepted bootstrap migration and the applied foundation root.
#   make terraform-data-platform-local-guard       # offline wrapper guard tests
#   make terraform-data-platform-local-check       # endpoint + account + shared bucket + foundation state
#   make terraform-data-platform-local-init        # init with the S3 backend config
#   make terraform-data-platform-local-validate    # fmt -check + plain validate
#   make terraform-data-platform-local-test        # native mock tests (dev and prod RDS contract)
#   make terraform-data-platform-local-plan        # plan -> saved plan + inspection + SHA256 provenance
#   make terraform-data-platform-local-apply       # apply ONLY the digest-verified saved plan
#   make terraform-data-platform-local-plan-check  # must exit 0 (no drift) after apply
terraform-data-platform-local-guard:
	sh ./scripts/test_terraform_local.sh data-platform

terraform-data-platform-local-check:
	./scripts/terraform_local.sh data-platform check

terraform-data-platform-local-init:
	./scripts/terraform_local.sh data-platform init

terraform-data-platform-local-validate:
	./scripts/terraform_local.sh data-platform validate

terraform-data-platform-local-test:
	./scripts/terraform_local.sh data-platform test

terraform-data-platform-local-plan:
	./scripts/terraform_local.sh data-platform plan

terraform-data-platform-local-apply:
	./scripts/terraform_local.sh data-platform apply

terraform-data-platform-local-plan-check:
	./scripts/terraform_local.sh data-platform plan-check

terraform-validate:
	set -eu; \
	work_dir=$$(mktemp -d "$${TMPDIR:-/tmp}/qt-data-terraform.XXXXXX"); \
	trap 'rm -rf "$$work_dir"' EXIT; \
	TF_DATA_DIR="$$work_dir" "$${TERRAFORM:-terraform}" -chdir=terraform/bootstrap init -backend=false -lockfile=readonly; \
	TF_DATA_DIR="$$work_dir" "$${TERRAFORM:-terraform}" -chdir=terraform/bootstrap fmt -check -recursive; \
	TF_DATA_DIR="$$work_dir" "$${TERRAFORM:-terraform}" -chdir=terraform/bootstrap validate; \
	TF_DATA_DIR="$$work_dir" "$${TERRAFORM:-terraform}" -chdir=terraform/bootstrap test

up: full-up

core-up:
	sh ./scripts/ui.sh down
	./scripts/up.sh
	sh ./scripts/ui.sh up core

full-up:
	./scripts/full-up.sh

ui-up:
	sh ./scripts/ui.sh up full

ui-down:
	sh ./scripts/ui.sh down

ui-check:
	sh ./scripts/ui.sh check full

ui-test:
	sh ./scripts/test_ui.sh

health:
	./scripts/health.sh

gitops-check:
	./scripts/verify_gitops.sh

down:
	./scripts/down.sh

reset:
	./scripts/reset.sh

airflow-up:
	./scripts/deploy_airflow.sh

airflow-ui:
	kubectl --context k3d-qt-data -n airflow port-forward service/airflow-api-server 8082:8080

grafana-ui:
	kubectl --context k3d-qt-management -n monitoring port-forward service/observability-management-grafana 3000:80

prometheus-management-ui:
	kubectl --context k3d-qt-management -n monitoring port-forward service/observability-management-k-prometheus 9090:9090

prometheus-data-ui:
	kubectl --context k3d-qt-data -n monitoring port-forward service/observability-data-kube-pr-prometheus 9091:9090

datahub-ui:
	kubectl --context k3d-qt-data -n datahub port-forward service/datahub-datahub-frontend 9002:9002

fluent-bit-data-logs:
	kubectl --context k3d-qt-data -n monitoring logs daemonset/fluent-bit-data --tail=100 -f

fluent-bit-management-logs:
	kubectl --context k3d-qt-management -n monitoring logs daemonset/fluent-bit-management --tail=100 -f

cloudwatch-logs:
	docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec localstack awslocal logs tail "$${LOG_GROUP:-/qt-data/qt-data/workloads}" --follow
