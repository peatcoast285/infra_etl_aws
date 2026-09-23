---
status: accepted
date: 2026-09-23
deciders: [platform owner]
related: [https://github.com/peatcoast285/poc_qt_spark/issues/10]
---

# 0005 — Add local log search with Loki

## Context and problem

LocalStack CloudWatch Logs proves log export but does not provide interactive
search in the existing Grafana interface.

## Decision

Run single-binary Loki only in the local management cluster. Keep the existing
CloudWatch output and send the same Kubernetes logs to Loki through Fluent Bit.

## Solution

Argo deploys the pinned Loki chart with seven-day retention and a 5 Gi volume.
A fixed local NodePort accepts logs from both k3d clusters, and Grafana receives
a provisioned Loki datasource.

## Implementation details

`gitops/dev/monitoring/loki-values.yaml` holds the bounded local deployment.
Both Fluent Bit releases add Loki as a second output and label records by
cluster, namespace, pod, and container. `make gitops-check` retrieves an
Airflow log from Loki after the retail DAG run. CloudWatch, production,
Terraform, and AWS-runtime scope are unchanged.

## Alternatives considered

CloudWatch alone retains the emulator check but does not support Grafana
Explore. A production-style distributed Loki deployment adds no value locally.

## Consequences

Log writes are duplicated locally. Loki is single-replica, disposable local
storage rather than a production HA service.

## Validation

`make validate` renders local resources. `make gitops-check` is the runtime
gate and remains pending until a fresh full-profile run succeeds; no AWS
runtime claim is made.
