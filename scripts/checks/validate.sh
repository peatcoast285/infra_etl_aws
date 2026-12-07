#!/bin/sh
set -eu

sh -n scripts/ui.sh
sh -n tests/scripts/test_ui.sh
test -f docs/platform-contract.md
test -f local/.env.example
grep -qi 'sha256' docs/platform-contract.md
docker compose -p qt-data-platform -f local/compose.yaml config --no-interpolate >/dev/null
grep -q 'PERSISTENCE: "1"' local/compose.yaml
grep -q 'create configmap airflow-source-a' scripts/deploy_airflow.sh
grep -q 'mountPath: /opt/airflow/data/source_a' airflow/values.yaml
grep -q 'GLUE_ENDPOINT_URL=http://localstack.:4566' scripts/deploy_airflow.sh
grep -q 'GLUE_JDBC_URI="jdbc:postgresql://postgres:5432/' scripts/deploy_airflow.sh
grep -q 'LOCALSTACK_ENDPOINT_URL=http://localstack.:4566' scripts/deploy_airflow.sh
grep -q 'apiSecretKeySecretName: airflow-local-keys' airflow/values.yaml
grep -q 'jwtSecretName: airflow-local-keys' airflow/values.yaml
grep -q 'fernetKeySecretName: airflow-local-keys' airflow/values.yaml
! grep -q -- '--ignore-not-found' scripts/deploy_airflow.sh
test -f local/postgres/bootstrap.sql
sh -n local/postgres/bootstrap.sh
sh -n local/postgres/start.sh
sh -n scripts/postgres_up.sh
sh -n scripts/postgres_tls.sh
sh -n scripts/pg_secret.sh
sh -n scripts/terraform_local.sh
sh ./tests/scripts/test_terraform_local.sh >/dev/null
grep -q 'FROM postgres:17' local/postgres/Dockerfile
grep -q '^hostnossl all all   0.0.0.0/0      reject' local/postgres/pg_hba.conf
grep -q 'ssl=on' local/compose.yaml
grep -q 'PGSSLMODE: verify-full' local/compose.yaml
grep -q 'sslmode=verify-full' local/trino/etc/catalog/iceberg.properties
grep -q 'sslmode=verify-full' gitops/dev/trino/resources.yaml
grep -q 'sslmode=verify-full' gitops/dev/datahub/datahub-values.yaml
grep -q 'sslmode=verify-full' scripts/deploy_airflow.sh
grep -q 'sslmode=verify-full' scripts/full-up.sh
! grep -q 'sslmode=disable' scripts/full-up.sh
! grep -R -q 'POSTGRES_PASSWORD\|POSTGRES_USER' scripts/deploy_airflow.sh scripts/full-up.sh local/trino gitops/dev/trino gitops/dev/datahub
! grep -q -i 'superuser' local/postgres/bootstrap.sh local/postgres/bootstrap.sql
! grep -q 'password=datahub' scripts/full-up.sh
grep -q 'terraform/data-platform' docs/ADR/0011-local-postgres-recovery-controls.md
grep -q 'prevent_destroy = true' terraform/data-platform/postgres.tf
grep -q '"rds.force_ssl"' terraform/data-platform/tests/data_platform.tftest.hcl
test -f local/trino/etc/catalog/iceberg.properties
grep -q 'iceberg.jdbc-catalog.schema-version=V1' local/trino/etc/catalog/iceberg.properties
grep -q 'iceberg.security=READ_ONLY' local/trino/etc/catalog/iceberg.properties
kubectl kustomize gitops/dev/trino >/dev/null
kubectl kustomize gitops/dev/observability >/dev/null
kubectl kustomize gitops/dev/observability-data >/dev/null
grep -q 'targetRevision: 1.22.0' gitops/dev/bootstrap/applications.yaml
grep -q 'selfHeal: true' gitops/dev/bootstrap/applications.yaml
grep -q 'git://git-server/infra_etl_aws' gitops/dev/bootstrap/projects.yaml
! grep -R -q 'name: argocd$' gitops/dev/bootstrap/applications.yaml
grep -q '10.9.1' scripts/full-up.sh
grep -q 'kube-prometheus-stack' gitops/dev/bootstrap/applications.yaml
grep -q 'fluent-bit' gitops/dev/bootstrap/applications.yaml
grep -q 'chart: loki' gitops/dev/bootstrap/applications.yaml
grep -q 'targetRevision: 7.3.0' gitops/dev/bootstrap/applications.yaml
grep -q 'auth_enabled: false' gitops/dev/monitoring/loki-values.yaml
grep -q 'retention_period: 168h' gitops/dev/monitoring/loki-values.yaml
grep -q 'size: 5Gi' gitops/dev/monitoring/loki-values.yaml
grep -q 'endpoint localstack\.' gitops/dev/monitoring/data-fluent-bit-values.yaml
grep -q 'Refresh_Interval 1' gitops/dev/monitoring/data-fluent-bit-values.yaml
grep -q 'port 4566' gitops/dev/monitoring/data-fluent-bit-values.yaml
grep -q 'Name loki' gitops/dev/monitoring/data-fluent-bit-values.yaml
grep -q "namespace_name'] ^kube-system\$ host.\$TAG false" gitops/dev/monitoring/data-fluent-bit-values.yaml
grep -q 'endpoint localstack\.' gitops/dev/monitoring/management-fluent-bit-values.yaml
grep -q 'port 4566' gitops/dev/monitoring/management-fluent-bit-values.yaml
grep -q 'Name loki' gitops/dev/monitoring/management-fluent-bit-values.yaml
grep -q "namespace_name'] ^kube-system\$ host.\$TAG false" gitops/dev/monitoring/management-fluent-bit-values.yaml
grep -q 'retention: 7d' gitops/dev/monitoring/data-prometheus-values.yaml
grep -q 'memory: 512Mi' gitops/dev/monitoring/data-prometheus-values.yaml
grep -q 'memory: 512Mi' gitops/dev/monitoring/management-prometheus-values.yaml
grep -q 'storage: 30Gi' gitops/dev/monitoring/data-prometheus-values.yaml
grep -q 'size: 10Gi' gitops/dev/monitoring/management-prometheus-values.yaml
grep -q 'data-prometheus' gitops/dev/monitoring/management-prometheus-values.yaml
grep -q 'http://observability-management-k-prometheus:9090' gitops/dev/monitoring/management-prometheus-values.yaml
grep -q 'uid: loki' gitops/dev/monitoring/management-prometheus-values.yaml
grep -q 'type: sts' gitops/dev/monitoring/management-prometheus-values.yaml
grep -q 'existingSecret: observability-grafana-admin' gitops/dev/monitoring/management-prometheus-values.yaml
grep -q 'create secret generic observability-grafana-admin' scripts/full-up.sh
grep -q 'DATAHUB_SYSTEM_CLIENT_SECRET' local/.env.example
grep -q 'create secret generic datahub-auth-secrets' scripts/full-up.sh
grep -q 'provisionSecrets:' gitops/dev/datahub/datahub-values.yaml
grep -q 'token_service_signing_key=' scripts/full-up.sh
grep -q 'retention-in-days 7' scripts/full-up.sh
grep -q 'kind: CustomResourceDefinition' gitops/dev/bootstrap/projects.yaml
grep -q 'namespace: kube-system' gitops/dev/bootstrap/projects.yaml
grep -q 'docker exec -i "$node" ctr' scripts/deploy_airflow.sh
grep -q 'TRINO_ENDPOINT=.*deploy_airflow.sh' scripts/up.sh
grep -q -- '--output-format TSV' scripts/checks/verify_gitops.sh
grep -q 'prometheus-operator-crds' gitops/dev/bootstrap/applications.yaml
grep -q 'CrashLoopBackOff' gitops/dev/observability/resources.yaml
grep -q 'name: loki-nodeport' gitops/dev/observability/resources.yaml
grep -q 'SERVICES: .*,eks$' local/compose.yaml
grep -q 'ENDPOINTS=.\["ec2","eks","iam","kms","s3","secretsmanager","sts"\]' scripts/terraform_local.sh
grep -q 'cpu: "16"' gitops/dev/karpenter/nodepool.yaml
grep -q 'memory: 32Gi' gitops/dev/karpenter/nodepool.yaml
grep -q 'consolidationPolicy: WhenEmptyOrUnderutilized' gitops/dev/karpenter/nodepool.yaml
grep -q 'consolidateAfter: 5m' gitops/dev/karpenter/nodepool.yaml
grep -q 'alias: al2023@latest' gitops/dev/karpenter/nodepool.yaml
grep -q 'cpu: "32"' gitops/prod/karpenter/nodepool.yaml
grep -q 'memory: 64Gi' gitops/prod/karpenter/nodepool.yaml
grep -q 'consolidationPolicy: WhenEmpty$' gitops/prod/karpenter/nodepool.yaml
grep -q 'consolidateAfter: 10m' gitops/prod/karpenter/nodepool.yaml
grep -q 'alias: al2023@v[0-9]\{8\}$' gitops/prod/karpenter/nodepool.yaml
for env in dev prod; do
  grep -q 'expireAfter: 720h' "gitops/$env/karpenter/nodepool.yaml"
  grep -q 'values: \["on-demand"\]' "gitops/$env/karpenter/nodepool.yaml"
  grep -q 'values: \["amd64"\]' "gitops/$env/karpenter/nodepool.yaml"
  grep -q 'httpTokens: required' "gitops/$env/karpenter/nodepool.yaml"
  grep -q 'httpPutResponseHopLimit: 1' "gitops/$env/karpenter/nodepool.yaml"
  grep -q 'encrypted: true' "gitops/$env/karpenter/nodepool.yaml"
  grep -q 'provisioner: ebs.csi.aws.com' "gitops/$env/storage/gp3.yaml"
  grep -q 'volumeBindingMode: WaitForFirstConsumer' "gitops/$env/storage/gp3.yaml"
done
grep -q 'reclaimPolicy: Delete' gitops/dev/storage/gp3.yaml
grep -q 'reclaimPolicy: Retain' gitops/prod/storage/gp3.yaml
grep -q 'MAIN_DOCKER_NETWORK: qt-data$' local/compose.yaml
