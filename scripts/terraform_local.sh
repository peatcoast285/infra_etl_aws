#!/bin/sh
# scripts/terraform_local.sh — LOCALSTACK-ONLY wrapper for terraform/bootstrap.
#
# Task #11 local acceptance surface. Runs the pinned Terraform 1.16.1 image
# on the existing qt-data Docker network against http://localstack:4566 with
# dummy test/test credentials and the fixed account 000000000000. Only
# terraform/bootstrap is mounted into the container (never the repo root,
# which holds local/.env secrets); nothing from the host AWS configuration
# is mounted, passed, or probed. All generated state/plan files are created
# with umask 077 inside the container and on the host.
#
# Actions are an explicit allowlist; destroy/state-mutation subcommands and
# extra passthrough arguments are rejected.
#
# Actions (run from anywhere in the repository):
#   init-local     init with the default local state (no backend)
#   validate       fmt -check + plain validate (validate takes no var file
#                  and no TF_VAR_* env; required variables may stay unset)
#   test           native mock tests (tests/bootstrap.tftest.hcl)
#   check          LocalStack endpoint + account guard only, no Terraform
#   plan           terraform plan -var-file=local.tfvars -out=bootstrap-local.tfplan
#   apply          terraform apply of the saved local plan
#   migrate-state  verified noninteractive migration of the local state to
#                  bootstrap/terraform.tfstate in the LocalStack S3 bucket:
#                  only runs when the exact destination key has no object or
#                  version and bucket/account match the pinned target; the
#                  local state is backed up first and lineage/serial are
#                  recorded before and after. Verification after the state
#                  pull: both snapshots must be valid Terraform state v4
#                  JSON with a non-empty lineage string and a nonnegative
#                  integer serial, and their canonical contents must match
#                  with ONLY lineage and serial excluded. The native state
#                  migration preserves metadata where possible but may
#                  legitimately change lineage/serial; that is reported as
#                  an explicit warning (never silently accepted) and makes
#                  the post-migration snapshot the recovery baseline for
#                  exact-version S3 recovery. No force-push, manual state
#                  write, or recovery action happens here; the operator must
#                  run plan-check next.
#   plan-check     terraform plan -detailed-exitcode; must exit 0 after
#                  migration (exit 2 = drift to investigate, fails here)
#
# Ordered local sequence (via Makefile targets terraform-local-*):
#   check -> init-local -> validate -> test -> plan -> apply
#   -> migrate-state -> plan-check
#
# The native S3 lock file contention exercise (concurrent plan fails with a
# lock conflict) and exact-version state copy/recovery were verified locally
# on 2026-10-03 as controller-owned procedures; this wrapper deliberately has
# no lock or recovery action. See the local confinement contract, the
# migration verification contract, and the acceptance evidence in
# docs/ADR/0009-local-terraform-acceptance.md.
#
# Environment:
#   TERRAFORM_IMAGE  default hashicorp/terraform:1.16.1 (exact version pin)
#   LOCALSTACK_ENDPOINT_CONTAINER  default http://localstack:4566
#   LOCALSTACK_ENDPOINT_HOST       default http://localhost:4566
#   DOCKER_NETWORK                 default qt-data
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
BOOTSTRAP_DIR="$REPO_ROOT/terraform/bootstrap"
TERRAFORM_IMAGE="${TERRAFORM_IMAGE:-hashicorp/terraform:1.16.1}"
DOCKER_NETWORK="${DOCKER_NETWORK:-qt-data}"
ENDPOINT_CONTAINER="${LOCALSTACK_ENDPOINT_CONTAINER:-http://localstack:4566}"
ENDPOINT_HOST="${LOCALSTACK_ENDPOINT_HOST:-http://localhost:4566}"
LOCAL_ACCOUNT_ID="000000000000"
LOCAL_PROJECT="qt-data"
LOCAL_REGION="us-east-1"
STATE_KEY="bootstrap/terraform.tfstate"
KMS_ARN_PLACEHOLDER="GENERATE-FROM-OUTPUT-state_key_arn"
EXPECTED_BUCKET="$LOCAL_PROJECT-shared-$LOCAL_ACCOUNT_ID-terraform-state"

fail() {
  printf 'terraform_local: %s\n' "$1" >&2
  exit 1
}

# --- Command-boundary guards -------------------------------------------------

guard_credentials() {
  # Clear cloud credential/profile/session state at this boundary so it can
  # never reach the containerized Terraform or its AWS SDK clients. The
  # container itself gets only the explicit dummy test/test credentials.
  # Nothing under $HOME/.aws is read, mounted, or passed; no host probing.
  unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN \
    AWS_SECURITY_TOKEN AWS_PROFILE AWS_DEFAULT_PROFILE AWS_SHARED_CREDENTIALS_FILE \
    AWS_CONFIG_FILE AWS_REGION AWS_DEFAULT_REGION AWS_CONTAINER_CREDENTIALS_RELATIVE_URI \
    AWS_CONTAINER_CREDENTIALS_FULL_URI AWS_ROLE_ARN AWS_WEB_IDENTITY_TOKEN_FILE \
    AWS_EC2_METADATA_DISABLED || true
}

guard_endpoint() {
  case "$ENDPOINT_CONTAINER" in
    http://localstack:4566) ;;
    *) fail "container endpoint must be http://localstack:4566, got '$ENDPOINT_CONTAINER'" ;;
  esac
  case "$ENDPOINT_HOST" in
    http://localhost:4566) ;;
    *) fail "host endpoint must be http://localhost:4566, got '$ENDPOINT_HOST'" ;;
  esac
  case "$TERRAFORM_IMAGE" in
    hashicorp/terraform:1.16.1) ;;
    *) fail "TERRAFORM_IMAGE must stay pinned to hashicorp/terraform:1.16.1, got '$TERRAFORM_IMAGE'" ;;
  esac
}

sts_account() {
  curl -fsS --max-time 10 -X POST "$ENDPOINT_HOST/" \
    -H 'Content-Type: application/x-www-form-urlencoded' \
    -d 'Action=GetCallerIdentity&Version=2011-06-15' 2>/dev/null \
    | sed -n 's/.*<Account>\([0-9]*\)<\/Account>.*/\1/p' | head -1
}

check_localstack() {
  health=$(curl -fsS --max-time 10 "$ENDPOINT_HOST/_localstack/health" 2>/dev/null) \
    || fail "LocalStack health endpoint $ENDPOINT_HOST/_localstack/health unreachable; start the existing localstack compose service first"
  printf '%s\n' "$health" | grep -q '"s3"[[:space:]]*:[[:space:]]*"\(running\|available\|initialized\|enabled\)"' \
    || fail "LocalStack s3 service not reported running: $health"

  # The STS <Account> element must equal the fixed local account exactly.
  account=$(sts_account) || account=""
  [ "$account" = "$LOCAL_ACCOUNT_ID" ] \
    || fail "STS GetCallerIdentity Account '$account' does not equal the fixed local account $LOCAL_ACCOUNT_ID"
  printf 'terraform_local: LocalStack endpoint and account %s verified\n' "$LOCAL_ACCOUNT_ID" >&2
}

# --- Local-only Terraform configuration --------------------------------------

# Materialize a local config file only when absent; an existing file is never
# overwritten. Content verification is separate (see setup_local_config):
# local.tfvars holds only variable inputs and legitimately contains no
# endpoint, so endpoint checks must not be applied to it.
materialize() {
  target=$1
  example=$2
  if [ ! -f "$target" ]; then
    cp "$example" "$target"
    chmod 600 "$target"
  fi
}

var_value() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\([^\"]*\)\"[[:space:]]*\$/\1/p" \
    "$BOOTSTRAP_DIR/local.tfvars" | head -1
}

state_field() {
  sed -n "s/.*\"$1\":[[:space:]]*\"\{0,1\}\([A-Za-z0-9-]*\)\"\{0,1\}.*/\1/p" "$2" | head -1
}

setup_local_config() {
  # Host-side artifacts (backups, snapshots) stay owner-only; the container
  # sets umask 077 itself in tf().
  umask 077

  for f in local.tfvars.example provider_override.tf.example \
    backend.local.tfbackend.example; do
    [ -f "$BOOTSTRAP_DIR/$f" ] || fail "missing $f"
  done

  materialize "$BOOTSTRAP_DIR/local.tfvars" "$BOOTSTRAP_DIR/local.tfvars.example"
  materialize "$BOOTSTRAP_DIR/provider_override.tf" "$BOOTSTRAP_DIR/provider_override.tf.example"
  materialize "$BOOTSTRAP_DIR/backend.local.tfbackend" "$BOOTSTRAP_DIR/backend.local.tfbackend.example"

  # Variable materialization: validate the fixed local identity from
  # local.tfvars (account/project/owner/region only, no endpoint); never
  # delete or regenerate state or migration metadata to force a fresh run.
  ACCOUNT_ID=$(var_value account_id)
  PROJECT=$(var_value project)
  OWNER=$(var_value owner)
  REGION=$(var_value aws_region)
  [ "$ACCOUNT_ID" = "$LOCAL_ACCOUNT_ID" ] || fail "local.tfvars must pin account_id to $LOCAL_ACCOUNT_ID, got '$ACCOUNT_ID'"
  [ "$PROJECT" = "$LOCAL_PROJECT" ] || fail "local.tfvars must pin project to $LOCAL_PROJECT, got '$PROJECT'"
  [ "$REGION" = "$LOCAL_REGION" ] || fail "local.tfvars must pin aws_region to $LOCAL_REGION, got '$REGION'"
  [ -n "$OWNER" ] || fail "local.tfvars must set a non-empty owner"

  # Endpoint-config verification: the provider override must match the
  # trusted example byte-for-byte (no weak URL grep).
  cmp -s "$BOOTSTRAP_DIR/provider_override.tf" "$BOOTSTRAP_DIR/provider_override.tf.example" \
    || fail "provider_override.tf differs from provider_override.tf.example; refusing to run with an untrusted provider configuration"

  # The backend override, when present, must be byte-identical to the
  # trusted example. This verification runs in EVERY action before any
  # Terraform command (including init-local), so an untrusted real-AWS S3
  # backend override can never reach the containerized init.
  [ -f "$BOOTSTRAP_DIR/backend_override.tf.example" ] || fail "missing backend_override.tf.example"
  if [ -f "$BOOTSTRAP_DIR/backend_override.tf" ]; then
    cmp -s "$BOOTSTRAP_DIR/backend_override.tf" "$BOOTSTRAP_DIR/backend_override.tf.example" \
      || fail "existing backend_override.tf differs from backend_override.tf.example; refusing to run with unknown backend metadata"
  fi

  # The backend config must match the trusted template with kms_key_id
  # normalized (placeholder OR the exact local account/region key ARN);
  # any other endpoint/credential/key/bucket edit is rejected.
  kms_current=$(sed -n 's/^[[:space:]]*kms_key_id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$BOOTSTRAP_DIR/backend.local.tfbackend" | head -1)
  case "$kms_current" in
    "$KMS_ARN_PLACEHOLDER") ;;
    arn:aws:kms:"$LOCAL_REGION":"$LOCAL_ACCOUNT_ID":key/*) ;;
    *) fail "backend.local.tfbackend kms_key_id '$kms_current' must be the placeholder or an arn:aws:kms:$LOCAL_REGION:$LOCAL_ACCOUNT_ID:key ARN" ;;
  esac
  normalized_backend=$(mktemp "${TMPDIR:-/tmp}/qt-backend-normalized.XXXXXX")
  sed "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$KMS_ARN_PLACEHOLDER\"|" \
    "$BOOTSTRAP_DIR/backend.local.tfbackend" > "$normalized_backend"
  cmp -s "$normalized_backend" "$BOOTSTRAP_DIR/backend.local.tfbackend.example" \
    || { rm -f "$normalized_backend"; fail "backend.local.tfbackend differs from backend.local.tfbackend.example beyond kms_key_id; refusing to run with edited endpoint/credential/key/bucket settings"; }
  rm -f "$normalized_backend"

  # Cached .terraform/terraform.tfstate backend metadata, if present, must
  # describe a local backend (or be absent, which supported version 3
  # implies) or the exact pinned LocalStack S3 target with dummy creds;
  # never a real AWS backend. Terraform 1.16.1
  # (internal/command/workdir/backend_state.go) stores a ROOT backend object
  # {"version":3,"backend":{"type":...,"config":{...}}}; there is no
  # .terraform.backend/.backend_config shape. jq checks exact fields; cached
  # metadata is never printed.
  cached_backend="$BOOTSTRAP_DIR/.terraform/terraform.tfstate"
  if [ -f "$cached_backend" ]; then
    # Structure guard: valid JSON object, supported workdir-cache version,
    # and no legacy remote/state_store/terraform.backend metadata.
    jq -e '
      (type == "object")
      and (.version == 3)
      and (has("terraform") | not)
      and (has("remote") | not)
      and (has("state_store") | not)
    ' "$cached_backend" >/dev/null 2>&1 \
      || fail "cached .terraform/terraform.tfstate is malformed, unsupported, or holds legacy remote/state_store metadata; refusing to run"
    if jq -e '(.backend? != null)' "$cached_backend" >/dev/null 2>&1; then
      backend_type=$(jq -r '
        if (.backend | type) != "object" then "<malformed>"
        elif ((.backend.type? | type) == "string") then .backend.type
        else "<malformed>" end
      ' "$cached_backend")
      case "$backend_type" in
        local) ;;
        s3)
          # Exact pinned settings only: bucket/key/region, dummy creds,
          # container endpoints, essential flags, encryption, and a KMS key
          # ARN in the fixed local account/region.
          jq -e \
            --arg bucket "$EXPECTED_BUCKET" --arg key "$STATE_KEY" \
            --arg region "$LOCAL_REGION" --arg account "$LOCAL_ACCOUNT_ID" \
            --arg ep "$ENDPOINT_CONTAINER" '
            (.backend.config | type) == "object"
            and .backend.config.bucket == $bucket
            and .backend.config.key == $key
            and .backend.config.region == $region
            and .backend.config.encrypt == true
            and (.backend.config.kms_key_id | type) == "string"
            and (.backend.config.kms_key_id
                 | test("^arn:aws:kms:" + $region + ":" + $account + ":key/.+"))
            and .backend.config.use_lockfile == true
            and .backend.config.use_path_style == true
            and .backend.config.skip_metadata_api_check == true
            and .backend.config.access_key == "test"
            and .backend.config.secret_key == "test"
            and .backend.config.allowed_account_ids == [$account]
            and (.backend.config.endpoints | type) == "object"
            and .backend.config.endpoints.s3 == $ep
            and .backend.config.endpoints.sts == $ep
            and (.backend.config.endpoints | del(.s3, .sts) | all(. == null))
          ' "$cached_backend" >/dev/null 2>&1 \
            || fail "cached .terraform/terraform.tfstate s3 backend does not match the pinned LocalStack S3 backend target (bucket/key/region/endpoints/flags/encryption/local KMS ARN); refusing to run"
          ;;
        *)
          fail "cached .terraform/terraform.tfstate backend '$backend_type' is neither local nor the expected s3 LocalStack target; refusing to run"
          ;;
      esac
    fi
    # Absent/null backend object with supported version 3 implies local.
  fi

  for f in terraform/bootstrap/local.tfvars terraform/bootstrap/provider_override.tf \
    terraform/bootstrap/backend.local.tfbackend terraform/bootstrap/backend_override.tf; do
    grep -q "^$f\$" "$REPO_ROOT/.gitignore" || fail ".gitignore must ignore $f"
  done
}

tf() {
  # Mount ONLY terraform/bootstrap; run with umask 077 inside the container
  # so every generated state/plan/snapshot file is owner-only.
  docker run --rm \
    --network "$DOCKER_NETWORK" \
    --env AWS_ACCESS_KEY_ID=test \
    --env AWS_SECRET_ACCESS_KEY=test \
    --env AWS_SESSION_TOKEN= \
    --env AWS_PROFILE= \
    --env AWS_DEFAULT_PROFILE= \
    --env AWS_CONFIG_FILE= \
    --env AWS_SHARED_CREDENTIALS_FILE= \
    --env AWS_REGION= \
    --env AWS_DEFAULT_REGION= \
    --env AWS_CONTAINER_CREDENTIALS_RELATIVE_URI= \
    --env AWS_CONTAINER_CREDENTIALS_FULL_URI= \
    --env AWS_ROLE_ARN= \
    --env AWS_WEB_IDENTITY_TOKEN_FILE= \
    --env AWS_EC2_METADATA_DISABLED=true \
    --env TF_IN_AUTOMATION=1 \
    -v "$BOOTSTRAP_DIR:/work" \
    -w /work \
    --entrypoint sh \
    "$TERRAFORM_IMAGE" -c 'umask 077; exec terraform "$@"' terraform "$@"
}

action=${1:-}
[ $# -le 1 ] || fail "action '$action' takes no additional arguments (no raw passthrough)"
shift || true

case "$action" in
  check)
    guard_credentials; guard_endpoint; check_localstack
    ;;
  init-local)
    guard_credentials; guard_endpoint; check_localstack; setup_local_config
    tf init -input=false -lockfile=readonly
    ;;
  validate)
    guard_credentials; guard_endpoint; setup_local_config
    tf fmt -check -recursive
    # terraform validate needs no var file and no TF_VAR_* flags; required
    # variables may stay unset (independently proven with the pinned image).
    tf validate
    ;;
  test)
    guard_credentials; guard_endpoint; setup_local_config
    # Native mock tests reuse tests/bootstrap.tftest.hcl unchanged; test
    # does accept a var file, though the run block sets its own variables.
    tf test -var-file=local.tfvars
    ;;
  plan)
    guard_credentials; guard_endpoint; check_localstack; setup_local_config
    tf plan -var-file=local.tfvars -input=false -out=bootstrap-local.tfplan
    ;;
  apply)
    guard_credentials; guard_endpoint; check_localstack; setup_local_config
    [ -f "$BOOTSTRAP_DIR/bootstrap-local.tfplan" ] || fail "no saved plan; run the plan action first"
    # Variables are baked into the saved plan; apply takes no -var-file.
    tf apply -input=false bootstrap-local.tfplan
    ;;
  migrate-state)
    guard_credentials; guard_endpoint; check_localstack; setup_local_config
    [ -f "$BOOTSTRAP_DIR/terraform.tfstate" ] || fail "no local terraform.tfstate to migrate; run plan/apply first"

    # Any existing backend_override.tf was already verified byte-identical
    # to the trusted example by setup_local_config (shared guard, runs
    # before any Terraform action). The absent override is activated only
    # AFTER the key ARN has been read from the existing local state,
    # otherwise `terraform output` demands backend initialization first.

    # kms_key_id must be the ACTUAL key ARN matching the bucket
    # DenyWrongKmsKey policy, taken from the applied local state BEFORE the
    # new backend is activated; never an alias.
    key_arn=$(tf output -raw state_key_arn) \
      || fail "could not read state_key_arn from the applied local state"
    case "$key_arn" in
      arn:aws:kms:"$LOCAL_REGION":"$LOCAL_ACCOUNT_ID":key/*) ;;
      *) fail "state_key_arn '$key_arn' is not a $LOCAL_ACCOUNT_ID KMS key ARN in $LOCAL_REGION" ;;
    esac
    current=$(sed -n 's/^[[:space:]]*kms_key_id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
      "$BOOTSTRAP_DIR/backend.local.tfbackend" | head -1)
    case "$current" in
      "$KMS_ARN_PLACEHOLDER")
        # Preserve the template's exact left side (alignment/spacing)
        # through the equals sign; the later normalized comparison in
        # setup_local_config re-derives the placeholder from the same
        # left side, so any spacing loss here would reject the generated
        # config on every subsequent action.
        sed -i.pre-kms-arn "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$key_arn\"|" \
          "$BOOTSTRAP_DIR/backend.local.tfbackend"
        rm -f "$BOOTSTRAP_DIR/backend.local.tfbackend.pre-kms-arn"
        chmod 600 "$BOOTSTRAP_DIR/backend.local.tfbackend"
        ;;
      "$key_arn") ;;  # already migrated config: keep the real ARN as-is
      *)
        fail "backend.local.tfbackend kms_key_id '$current' does not match the actual state_key_arn; refusing to migrate (never an alias, never an unknown key)"
        ;;
    esac

    # Destination must be provably EMPTY: no object and no version at the
    # exact bootstrap key. Any unknown/failed remote status aborts safely.
    curl -fsS -o /dev/null --max-time 10 -I "$ENDPOINT_HOST/$EXPECTED_BUCKET/" \
      || fail "state bucket $EXPECTED_BUCKET not reachable at $ENDPOINT_HOST (was apply run?); refusing to migrate"
    versions=$(curl -fsS --max-time 10 \
      "$ENDPOINT_HOST/$EXPECTED_BUCKET/?versions&prefix=$STATE_KEY") \
      || fail "could not list versions for $STATE_KEY; unknown remote status, refusing to migrate"
    if printf '%s' "$versions" | grep -q '<Version>\|<DeleteMarker>'; then
      fail "destination $EXPECTED_BUCKET/$STATE_KEY already holds state versions; refusing to overwrite remote state"
    fi

    # All preconditions passed: activate the (empty) S3 backend block now.
    if [ ! -f "$BOOTSTRAP_DIR/backend_override.tf" ]; then
      cp "$BOOTSTRAP_DIR/backend_override.tf.example" "$BOOTSTRAP_DIR/backend_override.tf"
      chmod 600 "$BOOTSTRAP_DIR/backend_override.tf"
    fi

    # Preserve an owner-only backup and record lineage/serial evidence.
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    cp "$BOOTSTRAP_DIR/terraform.tfstate" "$BOOTSTRAP_DIR/state-premigration-$ts.tfstate"
    chmod 600 "$BOOTSTRAP_DIR/state-premigration-$ts.tfstate"
    lineage=$(state_field lineage "$BOOTSTRAP_DIR/terraform.tfstate")
    serial=$(state_field serial "$BOOTSTRAP_DIR/terraform.tfstate")
    printf 'terraform_local: pre-migration lineage=%s serial=%s backup=state-premigration-%s.tfstate\n' \
      "$lineage" "$serial" "$ts" >&2

    # Bounded EMPTY-destination migration: -force-copy only skips the
    # interactive confirmation that -input=false cannot answer, after the
    # emptiness/identity checks above.
    tf init -migrate-state -force-copy -input=false -lockfile=readonly \
      -backend-config=backend.local.tfbackend

    tf state pull > "$BOOTSTRAP_DIR/state-postmigration-$ts.tfstate"
    chmod 600 "$BOOTSTRAP_DIR/state-postmigration-$ts.tfstate"

    # Post-migration verification operates only on the two JSON snapshots
    # (the pre-migration backup and the pulled post-migration state); state
    # contents are never printed. Both must be valid Terraform state v4
    # objects with a non-empty lineage string and a nonnegative integer
    # serial.
    pre_snapshot="$BOOTSTRAP_DIR/state-premigration-$ts.tfstate"
    post_snapshot="$BOOTSTRAP_DIR/state-postmigration-$ts.tfstate"
    for snap in "$pre_snapshot" "$post_snapshot"; do
      jq -e '
        (type == "object")
        and (.version == 4)
        and ((.lineage | type) == "string") and ((.lineage | length) > 0)
        and ((.serial | type) == "number")
        and (.serial == (.serial | floor)) and (.serial >= 0)
      ' "$snap" >/dev/null 2>&1 \
        || fail "snapshot $(basename "$snap") is not a valid Terraform state v4 JSON object with a non-empty lineage string and a nonnegative integer serial; investigate before continuing"
    done

    # Canonical content comparison with ONLY lineage and serial excluded:
    # every other field (resources, outputs, check_results,
    # terraform_version, version, ...) must match exactly. The normalized
    # copies are private temporary files (process umask is already 077 from
    # setup_local_config; mktemp creates them 0600) and are never printed.
    norm_pre=$(mktemp "${TMPDIR:-/tmp}/qt-state-norm-pre.XXXXXX")
    norm_post=$(mktemp "${TMPDIR:-/tmp}/qt-state-norm-post.XXXXXX")
    jq -S 'del(.lineage, .serial)' "$pre_snapshot" > "$norm_pre"
    jq -S 'del(.lineage, .serial)' "$post_snapshot" > "$norm_post"
    if ! cmp -s "$norm_pre" "$norm_post"; then
      rm -f "$norm_pre" "$norm_post"
      fail "post-migration state differs from the pre-migration state beyond lineage/serial; refusing to accept the migration"
    fi
    rm -f "$norm_pre" "$norm_post"

    # Record both before/after lineage and serial (metadata only, never
    # state contents).
    r_lineage=$(jq -r '.lineage' "$post_snapshot")
    r_serial=$(jq -r '.serial' "$post_snapshot")
    printf 'terraform_local: post-migration lineage=%s serial=%s snapshot=state-postmigration-%s.tfstate\n' \
      "$r_lineage" "$r_serial" "$ts" >&2
    if [ "$r_lineage" != "$lineage" ] || [ "$r_serial" != "$serial" ]; then
      printf '%s\n' \
        "terraform_local: WARNING: the native state migration changed lineage and/or serial" \
        "terraform_local: (pre-migration lineage=$lineage serial=$serial -> post-migration lineage=$r_lineage serial=$r_serial)." \
        "terraform_local: State content is verified identical (canonical comparison excluding only lineage/serial)." \
        "terraform_local: The post-migration snapshot state-postmigration-$ts.tfstate is the recovery baseline:" \
        "terraform_local: exact-version S3 recovery must restore a version matching ITS lineage/serial." \
        "terraform_local: No force-push, manual state write, or recovery action is taken here." >&2
    fi
    printf 'terraform_local: migration evidence recorded; run plan-check next (operator-required zero-change plan)\n' >&2
    ;;
  plan-check)
    guard_credentials; guard_endpoint; check_localstack; setup_local_config
    # Must exit 0 for an idempotent post-migration state; exit 2 (changes)
    # fails this wrapper under set -e.
    tf plan -var-file=local.tfvars -input=false -detailed-exitcode
    ;;
  *)
    fail "usage: $0 {check|init-local|validate|test|plan|apply|migrate-state|plan-check}"
    ;;
esac
