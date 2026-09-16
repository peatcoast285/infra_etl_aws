.PHONY: validate up full-up health gitops-check down reset airflow-up

validate:
	./scripts/validate.sh

up:
	./scripts/up.sh

full-up:
	./scripts/full-up.sh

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
