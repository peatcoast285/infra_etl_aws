#!/bin/sh
set -eu

test -f local/.env || { echo 'Create local/.env from local/.env.example first.' >&2; exit 1; }
PIPELINE_DIR=${POC_AIRFLOW_DIR:-../poc_airflow}
test -f "$PIPELINE_DIR/docker/Dockerfile" || { echo "Set POC_AIRFLOW_DIR to poc_airflow." >&2; exit 1; }

set -a
. local/.env
set +a

AIRFLOW_DATABASE_URL=$(python3 -c 'import os, urllib.parse; print("postgresql+psycopg2://{}:{}@postgres:5432/{}".format(urllib.parse.quote(os.environ["POSTGRES_USER"], safe=""), urllib.parse.quote(os.environ["POSTGRES_PASSWORD"], safe=""), urllib.parse.quote(os.environ["POSTGRES_DB"], safe="")))')
LOCALSTACK_ENDPOINT_URL=http://localstack.:4566
GLUE_ENDPOINT_URL=http://host.docker.internal:4566
GLUE_JDBC_URI=jdbc:postgresql://host.docker.internal:5433/$POSTGRES_DB
TRINO_ENDPOINT=${TRINO_ENDPOINT:-http://trino:8080}
AIRFLOW_AWS_CONNECTION=aws://test:test@/?region_name=us-east-1\&endpoint_url=http%3A%2F%2Flocalstack.%3A4566
PIPELINE_RUNTIME=$(LOCALSTACK_ENDPOINT_URL="$LOCALSTACK_ENDPOINT_URL" GLUE_ENDPOINT_URL="$GLUE_ENDPOINT_URL" GLUE_JDBC_URI="$GLUE_JDBC_URI" TRINO_ENDPOINT="$TRINO_ENDPOINT" python3 -c 'import json, os; print(json.dumps({"source_bucket": "airflow-lab", "warehouse_uri": "s3://airflow-lab/iceberg/warehouse", "catalog_name": "qt_data", "source_prefix": "s3://airflow-lab/source_a", "glue_role_arn": "arn:aws:iam::000000000000:role/local-glue-role", "endpoint_url": os.environ["LOCALSTACK_ENDPOINT_URL"], "glue_endpoint_url": os.environ["GLUE_ENDPOINT_URL"], "jdbc_uri": os.environ["GLUE_JDBC_URI"], "jdbc_user": os.environ["POSTGRES_USER"], "jdbc_password": os.environ["POSTGRES_PASSWORD"], "jdbc_driver_s3_uri": "s3://airflow-lab/artifacts/postgresql-42.7.7.jar", "target_file_size_bytes": 268435456, "trino_endpoint": os.environ["TRINO_ENDPOINT"], "trino_catalog": "iceberg", "datahub_endpoint": "http://datahub-datahub-gms.datahub.svc.cluster.local:8080", "minimum_rows": 1, "aws_access_key_id": "test", "aws_secret_access_key": "test"}))')
HELM=${HELM:-/opt/homebrew/opt/helm@3/bin/helm}

docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml up -d localstack postgres
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml run --rm catalog-bootstrap
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml up -d --wait trino
docker build -f "$PIPELINE_DIR/docker/Dockerfile" -t qt-data-airflow:3.3.1 "$PIPELINE_DIR"
k3d image import qt-data-airflow:3.3.1 --cluster qt-data || docker exec k3d-qt-data-server-0 ctr -n k8s.io images ls -q | grep -qx docker.io/library/qt-data-airflow:3.3.1
kubectl create namespace airflow --dry-run=client -o yaml | kubectl apply -f -
if ! kubectl -n airflow get secret airflow-local-keys >/dev/null 2>&1; then
    if kubectl -n airflow get secret airflow-fernet-key >/dev/null 2>&1; then
        FERNET_KEY=$(kubectl -n airflow get secret airflow-fernet-key -o jsonpath='{.data.fernet-key}' | base64 --decode)
    else
        FERNET_KEY=$(openssl rand -base64 32 | tr '+/' '-_')
    fi
    if kubectl -n airflow get secret airflow-api-secret-key >/dev/null 2>&1; then
        API_KEY=$(kubectl -n airflow get secret airflow-api-secret-key -o jsonpath='{.data.api-secret-key}' | base64 --decode)
    else
        API_KEY=$(openssl rand -hex 32)
    fi
    if kubectl -n airflow get secret airflow-jwt-secret >/dev/null 2>&1; then
        JWT_KEY=$(kubectl -n airflow get secret airflow-jwt-secret -o jsonpath='{.data.jwt-secret}' | base64 --decode)
    else
        JWT_KEY=$(openssl rand -hex 32)
    fi
    kubectl -n airflow create secret generic airflow-local-keys \
        --from-literal=fernet-key="$FERNET_KEY" \
        --from-literal=api-secret-key="$API_KEY" \
        --from-literal=jwt-secret="$JWT_KEY"
fi
kubectl -n airflow create configmap airflow-dags-orders-to-iceberg --from-file="$PIPELINE_DIR/dags/lab/orders_to_iceberg" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n airflow create configmap airflow-dags-retail-iceberg-etl --from-file="$PIPELINE_DIR/dags/lab/retail_iceberg_etl" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n airflow create configmap airflow-source-a --from-file="$PIPELINE_DIR/data/source_a" --dry-run=client -o yaml | kubectl apply --server-side -f -
kubectl -n airflow create secret generic airflow-metadata --from-literal=connection="$AIRFLOW_DATABASE_URL" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n airflow create secret generic airflow-runtime --from-literal=AIRFLOW_CONN_AWS_LOGS="$AIRFLOW_AWS_CONNECTION" --from-literal=AIRFLOW_CONN_AWS_LOCALSTACK="$AIRFLOW_AWS_CONNECTION" --from-literal=AIRFLOW_VAR_PIPELINE_RUNTIME="$PIPELINE_RUNTIME" --dry-run=client -o yaml | kubectl apply -f -
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal s3api head-bucket --bucket airflow-lab >/dev/null 2>&1 || docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal s3 mb s3://airflow-lab
"$HELM" repo add apache-airflow https://airflow.apache.org --force-update
"$HELM" repo update apache-airflow
"$HELM" upgrade --install airflow apache-airflow/airflow --version 1.22.0 --namespace airflow --values airflow/values.yaml
kubectl -n airflow rollout restart deployment/airflow-api-server deployment/airflow-dag-processor deployment/airflow-scheduler
kubectl -n airflow rollout status deployment/airflow-scheduler --timeout=180s
kubectl -n airflow rollout status deployment/airflow-dag-processor --timeout=180s
kubectl -n airflow rollout status deployment/airflow-api-server --timeout=180s
kubectl -n airflow get pods
