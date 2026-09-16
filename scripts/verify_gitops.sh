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
test "$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get appproject default -o jsonpath='{.spec.sourceRepos}')" = '[]'
test "$(kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get appproject default -o jsonpath='{.spec.destinations}')" = '[]'
! kubectl --context "$MANAGEMENT_CONTEXT" -n argocd get application argocd >/dev/null 2>&1
kubectl --context "$DATA_CONTEXT" -n trino exec deployment/trino -- trino --execute 'SELECT 1' >/dev/null

kubectl --context "$DATA_CONTEXT" -n trino patch service trino --type=merge -p '{"spec":{"selector":{"app":"gitops-drift-test"}}}'
for attempt in $(seq 1 90); do
    selector=$(kubectl --context "$DATA_CONTEXT" -n trino get service trino -o jsonpath='{.spec.selector.app}')
    test "$selector" = trino && { echo 'Argo self-healed the Trino service drift.'; exit 0; }
    sleep 2
done

kubectl --context "$DATA_CONTEXT" -n trino patch service trino --type=merge -p '{"spec":{"selector":{"app":"trino"}}}' >/dev/null
echo 'Argo did not self-heal the Trino service drift.' >&2
exit 1
