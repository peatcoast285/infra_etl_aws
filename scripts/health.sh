#!/bin/sh
set -eu

docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal s3api list-buckets >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal glue get-databases >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal secretsmanager list-secrets >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal kms list-keys >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal sts get-caller-identity >/dev/null
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal logs describe-log-groups >/dev/null
kubectl --context k3d-qt-data get nodes >/dev/null
kubectl --context k3d-qt-data delete pod postgres-network-check --ignore-not-found >/dev/null
kubectl --context k3d-qt-data run postgres-network-check --rm -i --restart=Never --image=busybox:1.37.0 --command -- sh -c 'nc -z postgres 5432'
