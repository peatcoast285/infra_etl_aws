.PHONY: validate terraform-validate up full-up core-up ui-up ui-down ui-check ui-test health gitops-check down reset airflow-up airflow-ui grafana-ui prometheus-management-ui prometheus-data-ui datahub-ui fluent-bit-data-logs fluent-bit-management-logs cloudwatch-logs

validate:
	./scripts/checks/validate.sh

# LocalStack-only Terraform surfaces (tasks #11-#13): bootstrap
# (terraform-local-*), foundation (terraform-foundation-local-*), and
# data-platform (terraform-data-platform-local-*), all driven by
# ./scripts/terraform_local.sh <root> <action>. Safe local-only by default;
# no real AWS credentials, endpoints, or accounts are accepted. Ordered
# local sequence:
#   guard, check, init, validate, test, plan, apply, plan-check
# bootstrap-only actions: init maps to the wrapper action init-local (the
# local-state phase) and migrate-state runs between apply and plan-check.
# foundation/data-platform init directly against the shared S3 backend key
# dev/<root>/terraform.tfstate; data-platform requires the applied foundation
# root. Plan saves <root>-local.tfplan and inspects it via `terraform show
# -json`; apply consumes only that saved plan (Terraform itself rejects a
# stale saved plan).
terraform-local-guard:
	sh ./tests/scripts/test_terraform_local.sh bootstrap

terraform-foundation-local-guard:
	sh ./tests/scripts/test_terraform_local.sh foundation

terraform-data-platform-local-guard:
	sh ./tests/scripts/test_terraform_local.sh data-platform

# Explicit rule: bootstrap init uses the wrapper action init-local, not init.
terraform-local-init:
	./scripts/terraform_local.sh bootstrap init-local

terraform-foundation-local-%:
	./scripts/terraform_local.sh foundation $*

terraform-data-platform-local-%:
	./scripts/terraform_local.sh data-platform $*

terraform-local-%:
	./scripts/terraform_local.sh bootstrap $*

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
	sh ./tests/scripts/test_ui.sh

health:
	./scripts/checks/health.sh

gitops-check:
	./scripts/checks/verify_gitops.sh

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
