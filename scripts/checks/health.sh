#!/bin/sh
set -eu

docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal s3api list-buckets >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal glue get-databases >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal secretsmanager list-secrets >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal kms list-keys >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal sts get-caller-identity >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal logs describe-log-groups >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d iceberg_catalog -Atc "SELECT count(DISTINCT namespace) FROM iceberg_namespace_properties WHERE catalog_name = '\''qt_data'\'' AND namespace IN ('\''gold'\'', '\''silver'\'')"' | grep -qx 2
if docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml ps --status running --services | grep -qx trino; then
    docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T trino trino --execute 'SELECT 1' >/dev/null
else
    kubectl --context k3d-qt-data -n trino exec deployment/trino -- trino --execute 'SELECT 1' >/dev/null
fi
kubectl --context k3d-qt-data get nodes >/dev/null
kubectl --context k3d-qt-data -n kube-system wait --for=condition=Ready pod -l k8s-app=kube-dns --timeout=120s >/dev/null
kubectl --context k3d-qt-data delete pod postgres-network-check --ignore-not-found >/dev/null
kubectl --context k3d-qt-data run postgres-network-check --restart=Never --image=busybox:1.37.0 --command -- sh -c 'nc -z postgres 5432' >/dev/null
kubectl --context k3d-qt-data wait --for=jsonpath='{.status.phase}'=Succeeded pod/postgres-network-check --timeout=30s >/dev/null
kubectl --context k3d-qt-data delete pod postgres-network-check --ignore-not-found >/dev/null
