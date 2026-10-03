#!/bin/sh
set -eu

MANAGEMENT_CONTEXT=k3d-qt-management
DATA_CONTEXT=k3d-qt-data

for application in airflow trino datahub-prerequisites datahub datahub-ingestion loki observability-data observability-management fluent-bit-data fluent-bit-management observability-dashboards observability-exporters; do
    kubectl --context "$MANAGEMENT_CONTEXT" -n argocd wait application/"$application" \
        --for=jsonpath='{.status.sync.status}'=Synced --timeout=10m
    kubectl --context "$MANAGEMENT_CONTEXT" -n argocd wait application/"$application" \
        --for=jsonpath='{.status.health.status}'=Healthy --timeout=10m
done

test "$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get secret -l argocd.argoproj.io/secret-type=cluster -o name | wc -l | tr -d ' ')" = 1
test "$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get appproject default -o jsonpath='{.spec.sourceRepos}')" = '[]'
test "$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get appproject default -o jsonpath='{.spec.destinations}')" = '[]'
! kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get application argocd >/dev/null 2>&1
kubectl --context "$DATA_CONTEXT" -n trino exec deployment/trino -- trino --execute 'SELECT 1' >/dev/null
kubectl --context "$DATA_CONTEXT" -n monitoring get prometheus observability-data-kube-pr-prometheus >/dev/null
kubectl --context "$DATA_CONTEXT" -n monitoring get alertmanager observability-data-kube-pr-alertmanager >/dev/null
kubectl --context "$MANAGEMENT_CONTEXT" -n monitoring rollout status statefulset/observability-management-grafana --timeout=5m >/dev/null
kubectl --context "$MANAGEMENT_CONTEXT" -n monitoring get configmap platform-health-dashboard >/dev/null
kubectl --context "$MANAGEMENT_CONTEXT" get --raw '/api/v1/namespaces/monitoring/services/http:observability-management-k-prometheus:9090/proxy/api/v1/query?query=up' | grep -Eq '"result":\[[^]]'
kubectl --context "$MANAGEMENT_CONTEXT" -n monitoring rollout status statefulset/loki --timeout=5m >/dev/null
kubectl --context "$DATA_CONTEXT" -n monitoring get daemonset fluent-bit-data >/dev/null
kubectl --context "$MANAGEMENT_CONTEXT" -n monitoring get daemonset fluent-bit-management >/dev/null
kubectl --context "$DATA_CONTEXT" -n monitoring get deployment postgres-exporter >/dev/null
for log_group in /qt-data/qt-data/workloads /qt-data/qt-data/platform /qt-data/qt-management/workloads /qt-data/qt-management/platform; do
    docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack awslocal logs describe-log-groups --log-group-name-prefix "$log_group" --query "logGroups[?logGroupName=='$log_group'].retentionInDays | [0]" --output text | grep -qx 7
done

DAG_ID=retail_iceberg_etl
RUN_ID=local-full-$(date +%s)
kubectl --context "$DATA_CONTEXT" -n airflow exec deployment/airflow-scheduler --container scheduler -- airflow dags unpause "$DAG_ID" >/dev/null
kubectl --context "$DATA_CONTEXT" -n airflow exec deployment/airflow-scheduler --container scheduler -- airflow dags trigger --run-id "$RUN_ID" "$DAG_ID" >/dev/null
for attempt in $(seq 1 120); do
    kubectl --context "$DATA_CONTEXT" -n airflow exec deployment/airflow-scheduler --container scheduler -- airflow dags list-runs --state success --output json "$DAG_ID" | grep -q "$RUN_ID" && break
    if kubectl --context "$DATA_CONTEXT" -n airflow exec deployment/airflow-scheduler --container scheduler -- airflow dags list-runs --state failed --output json "$DAG_ID" | grep -q "$RUN_ID"; then
        echo "Airflow run $RUN_ID failed." >&2
        exit 1
    fi
    sleep 10
done
kubectl --context "$DATA_CONTEXT" -n airflow exec deployment/airflow-scheduler --container scheduler -- airflow dags list-runs --state success --output json "$DAG_ID" | grep -q "$RUN_ID" || {
    echo "Airflow run $RUN_ID did not finish within 20 minutes." >&2
    exit 1
}
kubectl --context "$DATA_CONTEXT" -n trino exec deployment/trino -- trino --output-format TSV --execute 'SELECT count(*) >= 1 FROM iceberg.gold.daily_sales' | grep -qx true

LOKI_QUERY='/api/v1/namespaces/monitoring/services/http:loki:3100/proxy/loki/api/v1/query_range?query=%7Bcluster%3D%22qt-data%22%2Cnamespace%3D%22airflow%22%7D&limit=1'
for attempt in $(seq 1 60); do
    kubectl --context "$MANAGEMENT_CONTEXT" get --raw "$LOKI_QUERY" | grep -Eq '"result":\[[^]]' && break
    sleep 2
done
kubectl --context "$MANAGEMENT_CONTEXT" get --raw "$LOKI_QUERY" | grep -Eq '"result":\[[^]]' || {
    echo 'Loki did not return an Airflow log within two minutes.' >&2
    exit 1
}

for log_group in /qt-data/qt-data/workloads /qt-data/qt-management/workloads; do
    docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml exec -T localstack \
        awslocal logs filter-log-events --log-group-name "$log_group" \
        --start-time "$(($(date +%s) - 300))000" --limit 1 \
        --query 'length(events)' --output text | grep -qx 1 || {
        echo "CloudWatch has no recent events in $log_group." >&2
        exit 1
    }
done

# Failed-task lookup: drift the Trino Service so validate_with_trino fails in a
# worker pod, then find that failure in Loki by Kubernetes labels. Argo
# auto-sync is paused on the trino application only while the drift is held
# (otherwise self-heal can revert it before the task reaches Trino) and is always
# restored on exit.
TRINO_AUTOSYNC='{"spec":{"syncPolicy":{"automated":{"prune":true,"selfHeal":true}}}}'
trap 'kubectl --context "$MANAGEMENT_CONTEXT" -n argocd patch application trino --type=merge -p "$TRINO_AUTOSYNC" >/dev/null 2>&1 || true' EXIT
FAILED_RUN_ID=local-failed-$(date +%s)
kubectl --context "$MANAGEMENT_CONTEXT" -n argocd patch application trino --type=merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
kubectl --context "$DATA_CONTEXT" -n trino patch service trino --type=merge -p '{"spec":{"selector":{"app":"gitops-drift-test"}}}'
kubectl --context "$DATA_CONTEXT" -n airflow exec deployment/airflow-scheduler --container scheduler -- airflow dags trigger --run-id "$FAILED_RUN_ID" "$DAG_ID" >/dev/null
for attempt in $(seq 1 60); do
    kubectl --context "$DATA_CONTEXT" -n airflow exec deployment/airflow-scheduler --container scheduler -- airflow dags list-runs --state failed --output json "$DAG_ID" | grep -q "$FAILED_RUN_ID" && break
    sleep 3
done
FAILED_QUERY=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote("{cluster=\"qt-data\",namespace=\"airflow\"} |= \"Task failed with exception\" |= \"" + sys.argv[1] + "\""))' "$FAILED_RUN_ID")
FAILED_LOKI_QUERY="/api/v1/namespaces/monitoring/services/http:loki:3100/proxy/loki/api/v1/query_range?limit=1&query=$FAILED_QUERY"
for attempt in $(seq 1 60); do
    kubectl --context "$MANAGEMENT_CONTEXT" get --raw "$FAILED_LOKI_QUERY" | grep -Eq '"result":\[[^]]' && break
    sleep 2
done
kubectl --context "$MANAGEMENT_CONTEXT" get --raw "$FAILED_LOKI_QUERY" | grep -Eq '"result":\[[^]]' || {
    kubectl --context "$DATA_CONTEXT" -n trino patch service trino --type=merge -p '{"spec":{"selector":{"app":"trino"}}}' >/dev/null
    echo "Loki did not return the failed Airflow task for run $FAILED_RUN_ID." >&2
    exit 1
}
echo "Loki found the failed Airflow task for run $FAILED_RUN_ID."
kubectl --context "$MANAGEMENT_CONTEXT" -n argocd patch application trino --type=merge -p "$TRINO_AUTOSYNC" >/dev/null

kubectl --context "$DATA_CONTEXT" -n trino patch service trino --type=merge -p '{"spec":{"selector":{"app":"gitops-drift-test"}}}'
for attempt in $(seq 1 90); do
    selector=$(kubectl --context "$DATA_CONTEXT" -n trino get service trino -o jsonpath='{.spec.selector.app}')
    test "$selector" = trino && { echo 'Argo self-healed the Trino service drift.'; exit 0; }
    sleep 2
done

kubectl --context "$DATA_CONTEXT" -n trino patch service trino --type=merge -p '{"spec":{"selector":{"app":"trino"}}}' >/dev/null
echo 'Argo did not self-heal the Trino service drift.' >&2
exit 1
