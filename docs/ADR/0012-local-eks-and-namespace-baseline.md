---
status: accepted
date: 2026-10-04
deciders: [platform-owner]
related: [https://github.com/peatcoast285/poc_qt_spark/issues/14]
---

# 0012 — Accept the local EKS definition and namespace baseline

## Context and problem

Task #14 defines the data-cluster EKS capacity, identity and storage contract
plus a Kubernetes namespace baseline. No real AWS account is authorized, so
acceptance follows the LOCAL-ONLY scope of
[ADR 0009](0009-local-terraform-acceptance.md)–[0011](0011-local-postgres-recovery-controls.md).

## Decision

- **EKS cluster in `terraform/data-platform`** (`eks.tf`): Kubernetes 1.35,
  `API` authentication mode, private plus restricted public endpoint
  (`admin_cidrs` must be non-empty and never `0.0.0.0/0`), secrets encrypted
  with the foundation KMS key, a managed system node group (`m7i.large`,
  AL2023, label and taint `workload=system`, dev 1/2/3, prod 3/3/5), the
  Pod Identity agent add-on, a cluster-admin Access Entry, and a Karpenter
  controller role with a Pod Identity association. Karpenter is not installed.
  An environment/account guard (`prod_account_id`) rejects dev in the prod
  account and prod elsewhere.
- **Applied to LocalStack EKS.** The wrapper allows `ec2`, `eks`, `iam` in
  addition to the earlier endpoints and creates the dummy admin role in
  LocalStack IAM automatically. `eks` is in LocalStack `SERVICES`.
- **Local substitutes, spec values unchanged in `dev.tfvars.example`:** the
  system node group is 1/1/1 (`system_node_scaling`, RAM-limited Docker), and
  `enable_node_launch_template = false`.
- **Static, unwired manifests:** `gitops/{dev,prod}/karpenter/nodepool.yaml`
  and `gitops/{dev,prod}/storage/gp3.yaml`. They are not Argo applications;
  locally the native `local-path` StorageClass is the substitute.
- **Namespace baseline** (Argo app `platform-baseline`, wave -1, own
  AppProject) for `airflow`, `trino`, `datahub`, `monitoring`: Pod Security
  `enforce: baseline` with `warn`/`audit: restricted`, except `monitoring`
  which enforces `privileged` (Fluent Bit hostPath, node-exporter host
  network/hostPath); default-deny NetworkPolicies with explicit allows;
  LimitRange with default requests only (no default limits, so JVM heaps are
  not capped); PDBs with `maxUnavailable: 1`; namespaces marked
  `Delete=false,Prune=false`.

## Consequences and emulator limits

- LocalStack creates a third k3d cluster `qt-data-dev-data-*` (about 0.85 GB
  RAM). Its node is arm64 k3s: `m7i.large`/AL2023 is API metadata only. The
  `workload=system` label and taint ARE applied to that node.
- Node-group launch templates are unsupported, so IMDSv2 with hop limit 1 is
  proven by native mocked dev and prod tests only.
- Pod Identity and Access Entries exist at the API level only; nothing
  enforces or consumes them. LocalStack validates the access-entry principal.
- LocalStack EKS attaches the LocalStack container to a second (k3d) network, which made spawned Glue job containers join it and fail; `MAIN_DOCKER_NETWORK: qt-data` in `local/compose.yaml` pins spawned containers to `qt-data`.
- The EKS endpoint port 4510 is not published by Compose; see the README for
  kubeconfig access.
- A LocalStack container recreate can drop the foundation CloudWatch log
  group; the repair is in the
  [runbook](../runbooks/terraform-state-bootstrap.md#after-a-localstack-container-recreate).
- Baseline verified on the live data cluster: `retail_iceberg_etl` succeeded
  4/4 with the policies enforced, Prometheus targets were all up, Fluent Bit
  showed no errors. The Argo-driven sync of `platform-baseline` is NOT yet
  verified (it happens after commit).
- None of this is AWS-runtime verification. Real AWS, Karpenter installation
  and the EBS CSI/gp3 class remain separately authorized future work.
