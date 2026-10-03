#!/bin/sh
set -eu

ARGO_CHART_VERSION=10.9.1
DATA_CONTEXT=k3d-qt-data
MANAGEMENT_CONTEXT=k3d-qt-management
DATA_SERVER=https://k3d-qt-data-server-0:6443

test -f local/.env || { echo 'Create local/.env from local/.env.example first.' >&2; exit 1; }
set -a
. local/.env
set +a
: "${DATAHUB_SYSTEM_CLIENT_SECRET:?Set DATAHUB_SYSTEM_CLIENT_SECRET in local/.env}"

ensure_datahub_auth_secret() {
    if ! kubectl --context "$DATA_CONTEXT" -n datahub get secret datahub-auth-secrets >/dev/null 2>&1; then
        SIGNING_KEY=$(openssl rand -hex 32)
        TOKEN_SALT=$(openssl rand -hex 32)
        kubectl --context "$DATA_CONTEXT" -n datahub create secret generic datahub-auth-secrets \
            --from-literal=system_client_secret="$DATAHUB_SYSTEM_CLIENT_SECRET" \
            --from-literal=token_service_signing_key="$SIGNING_KEY" \
            --from-literal=token_service_salt="$TOKEN_SALT"
    fi
    for key in token_service_signing_key token_service_salt; do
        if test "$(kubectl --context "$DATA_CONTEXT" -n datahub get secret datahub-auth-secrets -o go-template="{{if index .data \"$key\"}}present{{end}}")" != present; then
            KEY_VALUE=$(openssl rand -hex 32)
            kubectl --context "$DATA_CONTEXT" -n datahub patch secret datahub-auth-secrets --type=merge \
                -p "{\"stringData\":{\"$key\":\"$KEY_VALUE\"}}" >/dev/null
        fi
    done
}

sh ./scripts/ui.sh down
TRINO_ENDPOINT=http://trino.trino.svc.cluster.local:8080 ./scripts/up.sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml --profile full up -d --wait git-server
for log_group in /qt-data/qt-data/workloads /qt-data/qt-data/platform /qt-data/qt-management/workloads /qt-data/qt-management/platform; do
    docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal logs create-log-group --log-group-name "$log_group" >/dev/null 2>&1 || true
    docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal logs put-retention-policy --log-group-name "$log_group" --retention-in-days 7
done

kubectl --context "$DATA_CONTEXT" create namespace trino --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -
kubectl --context "$DATA_CONTEXT" -n trino create secret generic trino-runtime \
    --from-literal=POSTGRES_USER="$POSTGRES_USER" \
    --from-literal=POSTGRES_PASSWORD="$POSTGRES_PASSWORD" \
    --from-literal=POSTGRES_DB="$POSTGRES_DB" \
    --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -
kubectl --context "$DATA_CONTEXT" create namespace datahub --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -
kubectl --context "$DATA_CONTEXT" -n datahub create secret generic datahub-postgres \
    --from-literal=username=datahub \
    --from-literal=password=datahub \
    --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -
ensure_datahub_auth_secret
kubectl --context "$DATA_CONTEXT" create namespace monitoring --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -
kubectl --context "$DATA_CONTEXT" -n monitoring create secret generic postgres-exporter \
    --from-literal=data_source_name="postgresql://$POSTGRES_USER:$POSTGRES_PASSWORD@postgres:5432/$POSTGRES_DB?sslmode=disable" \
    --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -

if k3d cluster list --no-headers | awk '{print $1}' | grep -qx qt-management; then
    k3d cluster start qt-management
else
    k3d cluster create qt-management --servers 1 --network qt-data --wait
fi
k3d kubeconfig merge qt-management --kubeconfig-merge-default
kubectl --context "$MANAGEMENT_CONTEXT" -n kube-system rollout restart deployment/coredns
kubectl --context "$MANAGEMENT_CONTEXT" -n kube-system rollout status deployment/coredns --timeout=2m
kubectl --context "$MANAGEMENT_CONTEXT" create namespace monitoring --dry-run=client -o yaml | kubectl --context "$MANAGEMENT_CONTEXT" apply -f -
if ! kubectl --context "$MANAGEMENT_CONTEXT" -n monitoring get secret observability-grafana-admin >/dev/null 2>&1; then
    GRAFANA_PASSWORD=$(openssl rand -base64 32)
    kubectl --context "$MANAGEMENT_CONTEXT" -n monitoring create secret generic observability-grafana-admin \
        --from-literal=admin-user=admin \
        --from-literal=admin-password="$GRAFANA_PASSWORD"
fi

helm upgrade --install argocd argo-cd \
    --repo https://argoproj.github.io/argo-helm \
    --version "$ARGO_CHART_VERSION" \
    --kube-context "$MANAGEMENT_CONTEXT" \
    --namespace argocd \
    --create-namespace \
    --values gitops/local/argocd-values.yaml \
    --wait --timeout 10m

kubectl --context "$DATA_CONTEXT" -n kube-system create serviceaccount argocd-manager --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -
kubectl --context "$DATA_CONTEXT" create clusterrolebinding argocd-manager \
    --clusterrole=cluster-admin \
    --serviceaccount=kube-system:argocd-manager \
    --dry-run=client -o yaml | kubectl --context "$DATA_CONTEXT" apply -f -
TOKEN=$(kubectl --context "$DATA_CONTEXT" -n kube-system create token argocd-manager --duration=8760h)
CLUSTER_CONFIG=$(TOKEN="$TOKEN" python3 -c 'import json, os; print(json.dumps({"bearerToken": os.environ["TOKEN"], "tlsClientConfig": {"insecure": True}}))')
kubectl --context "$MANAGEMENT_CONTEXT" -n argocd create secret generic qt-data-cluster \
    --from-literal=name=qt-data \
    --from-literal=server="$DATA_SERVER" \
    --from-literal=config="$CLUSTER_CONFIG" \
    --dry-run=client -o yaml | kubectl --context "$MANAGEMENT_CONTEXT" apply -f -
kubectl --context "$MANAGEMENT_CONTEXT" -n argocd label secret qt-data-cluster argocd.argoproj.io/secret-type=cluster --overwrite

kubectl --context "$MANAGEMENT_CONTEXT" apply -f gitops/dev/bootstrap/projects.yaml
kubectl --context "$MANAGEMENT_CONTEXT" apply -f gitops/dev/bootstrap/applications.yaml
kubectl --context "$MANAGEMENT_CONTEXT" -n argocd annotate application datahub argocd.argoproj.io/refresh=hard --overwrite
REVISION=$(git rev-parse dev)
for attempt in $(seq 1 120); do
    SYNC_REVISION=$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get application datahub -o jsonpath='{.status.sync.revisions[1]}')
    SYNC_STATUS=$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get application datahub -o jsonpath='{.status.sync.status}')
    test "$SYNC_REVISION" = "$REVISION" && test "$SYNC_STATUS" = Synced && break
    sleep 5
done
test "$SYNC_REVISION" = "$REVISION" && test "$SYNC_STATUS" = Synced || { echo 'DataHub did not sync the current GitOps revision.' >&2; exit 1; }
ensure_datahub_auth_secret
./scripts/verify_gitops.sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml stop trino
sh ./scripts/ui.sh up full
