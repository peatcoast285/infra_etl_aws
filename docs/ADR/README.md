# Architecture decision records

One file records one durable decision: its context, chosen direction, and why.
Use the next sequential number: `NNNN-short-decision-name.md`.

Start from [`template.md`](template.md). Update an ADR's status when the
decision is superseded; do not rewrite its original rationale.

## Decisions

- [0001 — Separate pipeline and infrastructure ownership](0001-separate-pipeline-and-infrastructure-ownership.md)
- [0002 — Separate local data and management clusters](0002-separate-local-data-and-management-clusters.md)
- [0003 — Run local DataHub with PostgreSQL-backed queueing](0003-local-datahub-pgqueue-catalog.md)
- [0004 — Run local observability in both clusters](0004-local-observability-topology.md)
- [0005 — Add local log search with Loki](0005-local-loki-log-search.md)
- [0006 — Persist LocalStack state alongside the local catalog](0006-persist-localstack-state.md)
- [0007 — Manage local UI endpoints with platform startup](0007-manage-local-ui-lifecycle.md)
- [0008 — Bootstrap Terraform state in an isolated root](0008-bootstrap-terraform-state.md)
- [0009 — Accept the Terraform bootstrap on LocalStack only](0009-local-terraform-acceptance.md)
- [0010 — Accept the Terraform foundation root on LocalStack only](0010-local-foundation-acceptance.md)
- [0011 — Accept the PostgreSQL controls on LocalStack and Compose only](0011-local-postgres-recovery-controls.md)
- [0012 — Accept the local EKS definition and namespace baseline](0012-local-eks-and-namespace-baseline.md)
