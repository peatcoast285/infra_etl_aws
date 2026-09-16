#!/bin/sh
set -eu

MANAGEMENT_CONTEXT=k3d-qt-management
DATA_CONTEXT=k3d-qt-data

for application in airflow trino; do
    kubectl --context "$MANAGEMENT_CONTEXT" -n argocd wait application/"$application" \
        --for=jsonpath='{.status.sync.status}'=Synced --timeout=10m
    kubectl --context "$MANAGEMENT_CONTEXT" -n argocd wait application/"$application" \
        --for=jsonpath='{.status.health.status}'=Healthy --timeout=10m
done

test "$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get secret -l argocd.argoproj.io/secret-type=cluster -o name | wc -l | tr -d ' ')" = 1
! kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get application argocd >/dev/null 2>&1
kubectl --context "$DATA_CONTEXT" -n trino exec deployment/trino -- trino --execute 'SELECT 1' >/dev/null

kubectl --context "$DATA_CONTEXT" -n trino annotate service trino gitops-drift-test=remove-me --overwrite
for attempt in $(seq 1 90); do
    annotation=$(kubectl --context "$DATA_CONTEXT" -n trino get service trino -o jsonpath='{.metadata.annotations.gitops-drift-test}')
    test -z "$annotation" && { echo 'Argo self-healed the Trino service drift.'; exit 0; }
    sleep 2
done

echo 'Argo did not self-heal the Trino service drift.' >&2
exit 1
