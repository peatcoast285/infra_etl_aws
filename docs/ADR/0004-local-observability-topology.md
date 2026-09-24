---
status: accepted
date: 2026-09-21
deciders: [platform owner]
related: [https://github.com/peatcoast285/poc_qt_spark/issues/9]
---

# 0004 — Run local observability in both clusters

## Context and problem

The local full profile needs cluster metrics and logs without representing a
LocalStack result as AWS-runtime verification. Grafana must see both clusters,
while the management cluster remains the control-plane home.

## Decision

Run one Prometheus and Fluent Bit release in each k3d cluster. Run Grafana and
its Git-managed dashboard only in `qt-management`; expose the data-cluster
Prometheus through a local k3d NodePort. Keep Alertmanager installed with its
default no-op receiver.

## Solution

Argo manages the pinned Prometheus and Fluent Bit charts. The observability
AppProject explicitly permits only the cluster-scoped CRD, webhook, and RBAC
objects required by the Prometheus chart, plus its `monitoring` and
`kube-system` scrape targets. The Prometheus applications use server-side
apply and the matching `prometheus-operator-crds` chart because their CRD
schemas exceed Kubernetes's client-side annotation limit.

## Implementation details

`gitops/dev/monitoring/` holds the chart values, `gitops/dev/observability*/`
holds the dashboard and PostgreSQL exporter, and `scripts/full-up.sh` creates
the local log groups, exporter secret, and a preserved random Grafana admin
secret. Prometheus retains seven days in 30 Gi volumes; Grafana has one
replica and a 10 Gi volume. CloudWatch Logs groups use seven-day retention.
Fluent Bit sends to the Docker-network `localstack.:4566` service, routes
`kube-system` records to platform groups, and omits the optional machine-id
host mount, which k3d does not provide as a file. The dashboard includes a
DataHub CrashLoopBackOff signal rather than treating all running pods as
healthy. Production, Terraform, remote notification channels, and AWS-runtime
claims remain unchanged.

## Alternatives considered

One shared Prometheus would avoid a cross-cluster datasource but would not
exercise cluster-local collection. A localhost Grafana datasource would work
only from a developer machine and is not valid from the Grafana pod.

## Consequences

The local profile installs cluster-scoped Prometheus chart resources. Their
allowlist is intentionally narrow and must be reviewed when the pinned chart
changes.

## Validation

`make validate` renders the local manifests. Runtime validation requires at
least 16 GiB allocated to Docker Desktop: the three k3d nodes share that host
allocation, and lower capacity causes SystemOOM before Argo can reconcile.
After that preflight, `make full-up` verifies the local observability profile.
`make gitops-check` requires recent workload events in both clusters' CloudWatch
groups, not just the pre-created groups and retention policies. It also checks
the wider platform and can be blocked by unrelated workload bootstrap failures;
it remains local verification only.

## Suggestions and enhancements

Add a real Alertmanager receiver only after the notification destination and
credentials are approved.
