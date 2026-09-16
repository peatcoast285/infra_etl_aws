.PHONY: validate up health down reset airflow-up

validate:
	./scripts/validate.sh

up:
	./scripts/up.sh

health:
	./scripts/health.sh

down:
	./scripts/down.sh

reset:
	./scripts/reset.sh

airflow-up:
	./scripts/deploy_airflow.sh
