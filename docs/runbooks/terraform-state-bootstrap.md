# Terraform state bootstrap and recovery

This runbook has two parts. The **current operating path** is the accepted
LocalStack-only procedure for the `terraform/bootstrap` root (task #11,
accepted 2026-10-03 under
[ADR 0009](../ADR/0009-local-terraform-acceptance.md)). The AWS procedures
below it are **FUTURE, unapplied, and separately authorized** work retained
from the original [ADR 0008](../ADR/0008-bootstrap-terraform-state.md) plan;
they are not the current operating path and do not gate local completion.

Under the governing specification, the current local foundation roots may use
minimal direct resources; the bootstrap-only direct resources are the recorded
exception from ADR 0008. The general upstream-module composition policy
applies to the FUTURE AWS environment roots.

## Current local procedure (LocalStack-only, accepted)

Prerequisites: Docker is running and the `localstack` Compose service is
healthy on the `qt-data` Docker network. For a fresh checkout, configure
`local/.env`, then run `docker compose -p qt-data-platform --env-file local/.env
-f local/compose.yaml up -d --wait localstack` before initializing Terraform.
Run `make core-up` or `make up` after bootstrap, foundation, and data-platform
are initialized and applied. No host Terraform/TFLint/Trivy binaries are
required; the wrapper uses the pinned `hashicorp/terraform:1.16.1` image. No
host AWS credentials are used, mounted, or probed.

The wrapper enforces the local confinement: pinned image, fixed container/host
endpoints (`http://localstack:4566` / `http://localhost:4566`), fixed account
`000000000000`, dummy `test/test` credentials, provider and backend local
endpoints only, no arbitrary passthrough arguments, and no `destroy` or
`state push` actions. Only `terraform/bootstrap` is mounted into the
container. Generated files (state, plans, snapshots, backups) are created with
`umask 077` and are git-ignored: owner-only plaintext, **not encrypted**.

Run all commands from the repository root, in order:

```sh
make terraform-local-guard          # offline wrapper guard tests (no Docker needed)
make terraform-local-check          # LocalStack endpoint + account 000000000000
make terraform-local-init           # init with the default local state
make terraform-local-validate       # fmt -check + validate (no var file, no TF_VAR_*)
make terraform-local-test           # native mock tests
make terraform-local-plan           # plan -var-file=local.tfvars -out=bootstrap-local.tfplan
```

Review the saved plan in `terraform/bootstrap/bootstrap-local.tfplan` — the
accepted local baseline is 10 creates in the bootstrap root only, with no
changes to `airflow-lab` or any other existing resource — then:

```sh
make terraform-local-apply          # apply the reviewed saved plan
make terraform-local-migrate-state  # verified noninteractive migration to LocalStack S3
make terraform-local-plan-check     # zero-change plan; must exit 0
```

`migrate-state` backs up the local state first, requires the destination key
`bootstrap/terraform.tfstate` in bucket
`qt-data-shared-000000000000-terraform-state` to be provably empty, and
verifies both snapshots (state v4, non-empty lineage, nonnegative integer
serial, canonical content match excluding only lineage/serial). The accepted
2026-10-03 migration legitimately changed lineage and serial (source serial
13 -> destination serial 1); the wrapper warns explicitly, records both, and
the **post-migration snapshot is the recovery baseline**. Do not expect or
claim pre/post metadata equality.

### If remote local state already exists

`init-local` does not implement a guided fresh-checkout reattach. If the
LocalStack bucket already holds `bootstrap/terraform.tfstate`, do **not**
rerun a fresh bootstrap (plan/apply/migrate-state) — `migrate-state` refuses a
non-empty destination by design. Instead:

1. Stop and preserve: keep the existing `backend_override.tf`,
   `backend.local.tfbackend` (with the real local KMS key ARN), and any
   state snapshots. Do not delete them to force a fresh run.
2. Reuse the verified current checkout with an ordinary
   `make terraform-local-init` — the wrapper accepts a cached S3 backend that
   exactly matches the pinned LocalStack target — then confirm with
   `make terraform-local-plan-check` (must exit 0).
3. A fresh clone was not tested for reattach; do not rely on it.

### Local recovery of a known-good state version (controller-owned)

The wrapper has no lock or recovery action; recovery is a deliberate,
controller-owned procedure, verified on 2026-10-03. All S3 calls go through
`awslocal` inside the existing LocalStack container; do not fall back to a
host `aws` CLI or host AWS credential/client configuration. Fixed targets:
bucket `qt-data-shared-000000000000-terraform-state`, key
`bootstrap/terraform.tfstate`, and the actual local `state_key_arn` (the
`kms_key_id` recorded in the ignored `backend.local.tfbackend`) — never an
alias. Selection and backup files stay on owner-only host paths (host `umask
077` plus an explicit `chmod 600` after copy-out) and are never committed.
A bare `awslocal` download does **not** guarantee owner-only files: the
download runs inside the LocalStack container, where the host umask does not
apply, and `docker compose cp` preserves the source file mode. A container
`umask 077` with a fixed `/tmp` filename is also not sufficient: if that
path already exists from an earlier run with a broad mode, the download
overwrites the contents but leaves the pre-existing permissions in place.
Every download below therefore lands inside a freshly created private
container directory from `mktemp -d /tmp/terraform-state-recovery.XXXXXXXX`
(mode `0700`, owner-only, and guaranteed not to pre-exist), every
`get-object` runs under an explicit container `umask 077`, and every host
copy is explicitly `chmod 600` after `cp`. The unique private directory is
what prevents stale-file permission exposure: no pre-existing file can be
reused, and the `0700` directory mode keeps any other container user from
reading the downloads.

The commands below use plain shell functions passing a quoted `"$@"` rather
than compose command strings stored in variables: a command string such as
`LS="$DCP exec -T localstack awslocal"` depends on word splitting that does
not happen under zsh's default rules, whereas the functions behave the same
in bash and zsh.

1. Stop every writer (any Terraform plan/apply against this key). Check for an
   owned `.tflock` object; verify the lock ID is your own before removing it.
   Investigate any other owner's lock; never force-remove blindly.
2. Inspect the current object and list its versions (from the repository
   root), create the private container recovery directory, and capture the
   head-object `VersionId` into an explicitly selected `CURRENT_VERSION`
   (the actual head/list value — never an invented ID):

   ```sh
   dcp() { docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml "$@"; }
   local_s3() { dcp exec -T localstack awslocal "$@"; }
   BUCKET=qt-data-shared-000000000000-terraform-state
   KEY=bootstrap/terraform.tfstate

   RECOVERY_DIR="$(dcp exec -T localstack mktemp -d /tmp/terraform-state-recovery.XXXXXXXX)"
   local_s3 s3api head-object --bucket "$BUCKET" --key "$KEY"
   local_s3 s3api list-object-versions --bucket "$BUCKET" --prefix "$KEY"
   CURRENT_VERSION='<actual VersionId from the head-object output>'
   ```

   `RECOVERY_DIR` captures the actual printed path of the newly created
   private directory (mode `0700`); every later use is quoted.

3. Back up the exact current version first, to an owner-only host path. The
   `get-object` runs inside the container under an explicit container
   `umask 077` (the host umask does not reach the container filesystem),
   downloads into the private `"$RECOVERY_DIR"` directory created in step 2,
   via a fixed, transparent command body with positional arguments; the host
   copy is explicitly `chmod 600` after `cp` because `docker compose cp`
   preserves the source file mode:

   ```sh
   umask 077
   dcp exec -T localstack sh -c 'umask 077; exec awslocal s3api get-object "$@"' sh \
     --bucket "$BUCKET" --key "$KEY" --version-id "$CURRENT_VERSION" \
     "$RECOVERY_DIR/state-current.tfstate"
   dcp cp "localstack:$RECOVERY_DIR/state-current.tfstate" ./state-current.tfstate
   chmod 600 ./state-current.tfstate
   ```

4. Select the known-good version from the `list-object-versions` output.
   `GOOD_VERSION` must be an actual listed version ID, verified before use —
   for example, download that candidate version with the same explicit
   container `umask 077` command body into the same private directory
   (`dcp exec -T localstack sh -c 'umask 077; exec awslocal s3api
   get-object "$@"' sh --bucket "$BUCKET" --key "$KEY" --version-id
   "$GOOD_VERSION" "$RECOVERY_DIR/candidate.tfstate"`), copy it out with
   `dcp cp "localstack:$RECOVERY_DIR/candidate.tfstate"` and
   run `chmod 600` on the host copy — then check its lineage/serial against
   the last successful plan/apply record. Never invent a version ID. Restore
   the selected version to the same key with a copy that pins the version in
   the copy-source and re-applies SSE-KMS with the actual local
   `state_key_arn`:

   ```sh
   local_s3 s3api copy-object --bucket "$BUCKET" --key "$KEY" \
     --copy-source "$BUCKET/$KEY?versionId=<URL-encoded GOOD_VERSION>" \
     --server-side-encryption aws:kms --ssekms-key-id "<actual local state_key_arn>"
   ```

   The version ID must be **URL-encoded** inside the
   `bucket/key?versionId=...` copy-source string (S3 version IDs can contain
   `+`, `/`, or `=`, which would break the query if passed raw; encode to be
   certain). The equivalent SDK request is
   `client.copy_object(CopySource={"Bucket": bucket, "Key": key,
   "VersionId": good_version}, ServerSideEncryption="aws:kms",
   SSEKMSKeyId=actual_local_arn)` — the version rides inside the
   `CopySource` dictionary; `CopySourceVersionId` is NOT a `copy_object`
   request argument. Lineage/serial are preserved relative to the
   known-good remote version.
5. Pull the state metadata and run `make terraform-local-plan-check`; it must
   exit 0 before writers resume.

Never delete the current state version, never use `terraform state push
-force` as routine recovery, and never skip locking. No invented resource
resets: recovery restores an exact existing version, nothing else.

### Local acceptance evidence (2026-10-03)

Recorded in [ADR 0009](../ADR/0009-local-terraform-acceptance.md): 10-resource
local apply from a reviewed saved plan; guard suite 57/57; fmt/validate/mock
test via the pinned image; TFLint 0.64 pass; Trivy 0.74 full-severity embedded
scan exits 1 with exactly one LOW `AWS-0089` finding and zero
MEDIUM/HIGH/CRITICAL (not clean; no AWS audit coverage claim); native S3 lock
contention rejected a concurrent plan; migration and exact-version recovery
each followed by a zero-change plan-check; 151 existing `airflow-lab` objects
unchanged. A first-apply DNS failure on the S3 Control account prefix
(`000000000000.localstack`) was fixed by the compose network alias. This is
LocalStack evidence only — **not** real-AWS runtime verification.

### After a LocalStack container recreate

Recreating the `localstack` container (for example after changing `SERVICES`)
keeps S3, Secrets Manager, Glue and IAM state (persistence is on), but was
observed to drop the foundation CloudWatch log group `/qt-data/dev/foundation`.
The next `terraform-foundation-local-plan-check` then shows drift (the log
group and `aws_flow_log` replacement), and the wrapper rejects the delete
action, so apply cannot repair it. Recreate the group with the same settings
(this talks only to the LocalStack endpoint; the key ARN is looked up through
the foundation key alias):

```sh
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test AWS_DEFAULT_REGION=us-east-1 AWS_ENDPOINT_URL=http://localhost:4566
K=$(aws kms describe-key --key-id alias/qt-data-dev-foundation --query KeyMetadata.Arn --output text)
aws logs create-log-group --log-group-name /qt-data/dev/foundation --kms-key-id "$K" \
  --tags Name=/qt-data/dev/foundation,classification=confidential,environment=dev,owner=platform-owner,project=qt-data
aws logs put-retention-policy --log-group-name /qt-data/dev/foundation --retention-in-days 30
```

Confirm with `make terraform-local-plan-check`,
`make terraform-foundation-local-plan-check` and
`make terraform-data-platform-local-plan-check`; each must report no changes.
The four Fluent Bit log groups may also lose their seven-day retention; see
the README recovery section. The data-platform wrapper recreates its dummy EKS
admin role in LocalStack IAM automatically.

If the emulated EKS cluster hangs in `CREATING` and then fails after a
recreate (a stale `qt-data-dev-data-*` k3d server survived), stop LocalStack,
delete that k3d cluster, and start LocalStack again; it restores the cluster
in about a minute:

```sh
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml stop localstack
k3d cluster list --no-headers | awk '$1 ~ /^qt-data-dev-data-/ {print $1}' | xargs -n1 k3d cluster delete
docker compose -p qt-data-platform --env-file local/.env -f local/compose.yaml up -d --wait --no-deps localstack
```

## FUTURE — AWS bootstrap and migration (unapplied, separately authorized)

The procedure below was written for a real AWS account. It has never been
applied to AWS; no AWS plan, apply, migration, or recovery has occurred. It
remains here for a future separately authorized real-AWS phase and does not
gate task #11 or task #12. Before any AWS apply, the account foundation must
provide CloudTrail management-event retention and the required S3
write/delete data-event audit trail; that prerequisite is external to this
repository, currently unverified, and owned by the foundation follow-up
(task #12 owns lasting platform auditing; its resource implementation is in
progress in a separately tracked job and local acceptance is still pending).
Auditing of the pre-existing REAL AWS account is future-only work; a current
LocalStack audit configuration, if delivered, would be task #12 scope. The
bootstrap root intentionally creates no CloudTrail or logging bucket.

1. Copy `terraform/bootstrap/terraform.tfvars.example` to a local ignored
   `terraform.tfvars`, replacing the example account ID and owner. In a fresh
   checkout, first inspect the exact remote bucket/key. If it already holds
   state, stop: copy the ignored `backend_override.tf.example` to
   `backend_override.tf`, configure the backend file below, and reattach with
   `terraform init -reconfigure -backend-config=backend.s3.tfbackend` before
   any plan. Do not create a competing local state.
2. For a new account, in `terraform/bootstrap`, first set `umask 077` so
   newly generated state, plan and snapshot files are owner-only. Run
   `terraform init`, `terraform fmt -check`, `terraform validate`,
   `terraform test`, then `terraform plan -out=bootstrap.tfplan`. Review the
   saved plan before the separately authorized AWS apply, then run
   `terraform apply bootstrap.tfplan`. The initial state is Terraform's
   default local `terraform.tfstate`. The umask restricts file permissions
   for these plaintext artifacts; it is not encryption and does not replace
   the offline encrypted backup requirement below.
3. After the approved apply, retain a checksum and offline encrypted copy of
   the local `terraform.tfstate`. With `umask 077` still set, run
   `terraform state pull > before-migration.tfstate` and record its `lineage`
   and `serial` from the JSON; do not commit either state file.
4. Verify the destination `bootstrap/terraform.tfstate` key has no object or
   versions. If it does, stop and investigate its lineage before writing.
   Copy `backend_override.tf.example` to ignored `backend_override.tf` and copy
   `backend.s3.tfbackend.example` to the ignored `backend.s3.tfbackend`,
   replacing its bucket, region, `allowed_account_ids`, and `kms_key_id` with
   the `state_key_arn` output. Run:

   ```sh
   terraform init -migrate-state -backend-config=backend.s3.tfbackend
   terraform state pull > after-migration.tfstate
   terraform plan -detailed-exitcode
   ```

   Confirm the source and destination state have the same lineage and serial.
   The final command must exit `0`; exit `2` is a change to investigate, not
   an idempotent migration. Compare the S3 object version ID and retain both
   local snapshots until a later successful state write has created a second
   S3 version. (Note: the accepted LocalStack migration DID change
   lineage/serial; verify the actual AWS behavior rather than assuming
   preservation.)
5. Attach the emitted `terraform_state_access_policy_arn` only to the
   bootstrap Terraform execution role. Future layer policies must be separately
   scoped to their own `foundation/`, `data-platform/`, or `management-platform/`
   keys and use their matching `.tflock` objects.

The backend syntax and lock-file behavior follow HashiCorp's [S3 backend
documentation](https://developer.hashicorp.com/terraform/language/backend/s3)
and its [initialization migration guidance](https://developer.hashicorp.com/terraform/cli/commands/init).
The KMS policy intentionally retains account-root IAM delegation, as described
by AWS's [default key policy guidance](https://docs.aws.amazon.com/kms/latest/developerguide/key-policy-default.html), so an account administrator can restore
access if an execution-role policy is lost.

### FUTURE — Recover a known-good state version on AWS (unapplied)

1. Stop every Terraform plan/apply and any automated workflow that could write
   this key. Verify no lock file remains; investigate its owner before removal.
   Do not use `terraform force-unlock` as normal recovery.
2. Use a separate incident recovery role with `s3:ListBucketVersions`,
   `s3:GetObjectVersion`, `s3:PutObject`, `kms:Decrypt`, and
   `kms:GenerateDataKey`; the normal state role deliberately lacks version
   recovery permissions. Set a restrictive umask before creating a backup on
   an encrypted local volume or in offline encrypted storage, then list
   versions for `bootstrap/terraform.tfstate`:

   ```sh
   umask 077
   aws s3api get-object --bucket "$STATE_BUCKET" --key bootstrap/terraform.tfstate --version-id "$CURRENT_VERSION" ./state-current.tfstate
   aws s3api list-object-versions --bucket "$STATE_BUCKET" --prefix bootstrap/terraform.tfstate
   ```

   Select a known-good version using the last successful plan/apply record and
   its recorded lineage and serial. Restore that exact version to the same key
   only under the approved incident procedure:

   ```sh
   aws s3api copy-object --bucket "$STATE_BUCKET" --key bootstrap/terraform.tfstate \
     --copy-source "$STATE_BUCKET/bootstrap/terraform.tfstate?versionId=$GOOD_VERSION_URLENCODED" \
     --server-side-encryption aws:kms --ssekms-key-id "$STATE_KMS_KEY_ARN"
   ```

   Set `GOOD_VERSION_URLENCODED` to the URL-encoded selected version ID.

3. Run `terraform init -reconfigure -backend-config=backend.s3.tfbackend`,
   then `terraform state pull` and verify the expected lineage and serial.
4. Run `terraform plan -detailed-exitcode`; it must exit `0` before normal
   changes resume. If it exits `2`, reconcile with a reviewed forward change.
   Never use `terraform state push -force` for routine recovery: Terraform
   rejects an older serial or different lineage to prevent overwriting newer
   state, per [the state push command documentation](https://developer.hashicorp.com/terraform/cli/commands/state/push).
5. Record the restored and preserved S3 version IDs, the state lineage/serial,
   the incident owner, and the successful zero-change plan. Resume writers one
   at a time after that record is complete. Do not use `terraform state rm`,
   `state mv`, `state push -force`, `destroy`, or `-lock=false` during routine
   recovery.

## Static validation (historical, 2026-09-30)

On 2026-09-30, using checksum-verified Terraform
1.16.1, TFLint 0.64.0 and Trivy 0.74.0 (SHA256 verified against the
official checksum files published by each upstream project) with the
committed HashiCorp AWS provider lock (6.66.0), validation was run from
the repository root with these commands:

```sh
# Format, validate, and the native mock apply test (1/1 passed, 0 failed):
make TERRAFORM=/path/to/terraform-1.16.1 terraform-validate

# Lint, recursive over the bootstrap root and its tests:
/path/to/tflint-0.64.0 --chdir=terraform/bootstrap --recursive

# Misconfiguration scan (all severities) with example inputs.
# Expected recorded outcome: exit 1 for the LOW finding described below.
/path/to/trivy-0.74.0 config \
  --skip-check-update --disable-telemetry --skip-version-check \
  --cache-dir /path/to/trivy-cache \
  --tf-vars terraform/bootstrap/terraform.tfvars.example \
  --exit-code 1 --format json --output /path/to/trivy-report.json \
  terraform/bootstrap
```

The `terraform-validate` target creates a temporary `TF_DATA_DIR`, runs
`init -backend=false -lockfile=readonly`, then formatting, validation, and
the single native mock apply test before removing that directory. The test
covers versioning, SSE-KMS, noncurrent retention, incomplete-upload
cleanup, public-access blocking, KMS write enforcement, and IAM permission
to delete the lock file while withholding state deletion permission.
Terraform validation and TFLint passed; `make validate` and `git diff
--check` also passed from the
repository root.

The Trivy run used the binary's embedded checks after remote check-bundle
download failed during registry credential lookup. The verification rerun
used `--skip-check-update`, limiting the scan to the embedded rule set. It
reported exactly one LOW finding, `AWS-0089` (S3 Bucket Logging), with
zero MEDIUM/HIGH/CRITICAL findings and exited `1`. This is the accepted bootstrap scope
limitation recorded in [ADR 0008](../ADR/0008-bootstrap-terraform-state.md):
retained account CloudTrail auditing is the prerequisite and the
foundation owns the auditing resources; bootstrap intentionally adds no
logging bucket. No ignores, suppression configuration, or new AWS
resources have been added to address this LOW finding. The scan result
does not prove the external audit prerequisite exists.

No AWS plan, apply, S3 migration, native lock contention exercise,
zero-change post-migration plan, exact-version recovery, or account
CloudTrail verification was performed; those require AWS credentials and
separate authorization. Static readiness is not AWS deployment readiness.
(Superseded for task #11 scope: local runtime evidence was subsequently
produced and accepted under
[ADR 0009](../ADR/0009-local-terraform-acceptance.md); the AWS-runtime
statements above remain accurate for real AWS.)

## 2026-10-03 review note (historical)

The 2026-09-30 results above remain historical claims and were not rerun.
An independent Codex review accepted the existing bootstrap policy
implementation under the pinned Terraform 1.16.1. During that review,
`make validate` and `git diff --check` passed on the original infra
checkout; Terraform, TFLint, and Trivy were not found in the inspected
executable locations, so the historical tool outcomes were not re-executed.
Source inspection against Terraform 1.16.1 confirms that lock acquisition
sends `IfNoneMatch: *` and sets `SSEKMSKeyId`/`ServerSideEncryption: aws:kms`
when the backend is configured with `encrypt = true` and `kms_key_id`
([client.go lines 327–353](https://raw.githubusercontent.com/hashicorp/terraform/v1.16.1/internal/backend/remote-state/s3/client.go)),
and that a default-workspace `AccessDenied` on the `env:/` listing falls
back to the default workspace with no error
([backend_state.go lines 24–70](https://raw.githubusercontent.com/hashicorp/terraform/v1.16.1/internal/backend/remote-state/s3/backend_state.go)).
This is source-inspection evidence only, not a runtime AWS guarantee. The
existing LOW `AWS-0089` finding remains a historical non-clean scan.
Task #11 was subsequently accepted on LocalStack-only evidence under
[ADR 0009](../ADR/0009-local-terraform-acceptance.md); task #12 is the next
authorized local phase and has not been accepted.
