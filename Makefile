.PHONY: validate up full-up health gitops-check down reset airflow-up airflow-ui grafana-ui prometheus-management-ui prometheus-data-ui datahub-ui fluent-bit-data-logs fluent-bit-management-logs cloudwatch-logs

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
