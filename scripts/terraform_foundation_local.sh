#!/bin/sh
# scripts/terraform_foundation_local.sh — LOCALSTACK-ONLY wrapper for
# terraform/foundation (task #12).
#
# Runs the pinned Terraform 1.16.1 image on the existing qt-data Docker
# network against http://localstack:4566 with dummy test/test credentials
# and the fixed account 000000000000. Only terraform/foundation is mounted
# into the container (never the repo root, which holds local/.env secrets,
# never terraform/bootstrap, never $HOME); nothing from the host AWS
# configuration is mounted, passed, or probed. All generated state/plan/
# provenance files are created with umask 077 inside the container and on
# the host.
#
# Differences from the task #11 bootstrap wrapper (which stays unchanged):
#   - The foundation root initializes DIRECTLY against the shared LocalStack
#     S3 backend (bootstrap already created the shared bucket); there is no
#     local-state phase, no migrate-state action, and no -reconfigure or
#     -migrate-state flag anywhere. A competing local terraform.tfstate is
#     rejected instead of auto-migrated.
#   - State key dev/foundation/terraform.tfstate is distinct from the
#     bootstrap key; the shared bucket itself is owned by terraform/bootstrap
#     and is never re-created here.
#   - The backend kms_key_id comes ONLY from the already-accepted bootstrap
#     backend config (terraform/bootstrap/backend.local.tfbackend) after a
#     strict normalized match against its trusted example; bootstrap state
#     is never read, mounted, and no unguarded bootstrap terraform provider
#     is invoked.
#   - The cached backend metadata must be the exact pinned S3 target; a
#     cached local backend is rejected (no silent migration path exists).
#   - plan writes private SHA256 provenance (foundation-local.tfplan.sha256)
#     only after the guarded plan AND a full `terraform show -json` plan
#     inspection succeed; apply re-verifies the digest and re-inspects the
#     saved plan before any mutating call, rejecting imported/tampered/
#     unsigned plans and any delete action.
#
# Actions are an explicit allowlist; destroy/state-mutation subcommands
# (destroy, state push, import, force-unlock) and extra passthrough
# arguments are rejected.
#
# Actions (run from anywhere in the repository):
#   check       LocalStack endpoint + account guard only, no Terraform
#   init        terraform init -input=false -lockfile=readonly
#               -backend-config=backend.local.tfbackend (S3 backend active
#               from the start; rejects a wrong cached backend prior)
#   validate    fmt -check + plain validate (no var file, no TF_VAR_*)
#   test        native mock tests + tests/invalid_inputs.sh when present
#               (test files owned by the pipeline test worker)
#   plan        terraform plan -var-file=local.tfvars -out=foundation-local.tfplan
#               then show -json inspection + SHA256 provenance
#   apply       terraform apply of the saved, digest-verified plan only
#   plan-check  terraform plan -detailed-exitcode; must exit 0 (no drift)
#
# Ordered local sequence (via Makefile targets terraform-foundation-local-*):
#   check -> init -> validate -> test -> plan -> apply -> plan-check
#
# Environment:
#   TERRAFORM_IMAGE  default hashicorp/terraform:1.16.1 (exact version pin)
#   LOCALSTACK_ENDPOINT_CONTAINER  default http://localstack:4566
#   LOCALSTACK_ENDPOINT_HOST       default http://localhost:4566
#   DOCKER_NETWORK                 default qt-data
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
FOUNDATION_DIR="$REPO_ROOT/terraform/foundation"
BOOTSTRAP_DIR="$REPO_ROOT/terraform/bootstrap"
TERRAFORM_IMAGE="${TERRAFORM_IMAGE:-hashicorp/terraform:1.16.1}"
DOCKER_NETWORK="${DOCKER_NETWORK:-qt-data}"
ENDPOINT_CONTAINER="${LOCALSTACK_ENDPOINT_CONTAINER:-http://localstack:4566}"
ENDPOINT_HOST="${LOCALSTACK_ENDPOINT_HOST:-http://localhost:4566}"
LOCAL_ACCOUNT_ID="000000000000"
LOCAL_PROJECT="qt-data"
LOCAL_REGION="us-east-1"
LOCAL_ENVIRONMENT="dev"
STATE_KEY="dev/foundation/terraform.tfstate"
KMS_ARN_PLACEHOLDER="GENERATE-FROM-BOOTSTRAP-LOCAL-BACKEND-CONFIG-state_key_arn"
BOOTSTRAP_KMS_ARN_PLACEHOLDER="GENERATE-FROM-OUTPUT-state_key_arn"
EXPECTED_BUCKET="$LOCAL_PROJECT-shared-$LOCAL_ACCOUNT_ID-terraform-state"
PLAN_FILE="$FOUNDATION_DIR/foundation-local.tfplan"
PLAN_HASH_FILE="$FOUNDATION_DIR/foundation-local.tfplan.sha256"
PLAN_JSON_FILE="$FOUNDATION_DIR/foundation-local.tfplan.json"

fail() {
  printf 'terraform_foundation_local: %s\n' "$1" >&2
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

  # The shared state bucket must already exist from the accepted bootstrap
  # apply (bounded unsigned path-style HEAD); foundation init starts with
  # the S3 backend directly and never creates the shared bucket itself.
  curl -fsS -o /dev/null --max-time 10 -I "$ENDPOINT_HOST/$EXPECTED_BUCKET/" \
    || fail "shared state bucket $EXPECTED_BUCKET not reachable at $ENDPOINT_HOST; run the accepted bootstrap wrapper (scripts/terraform_local.sh) through migrate-state first"
  printf 'terraform_foundation_local: LocalStack endpoint, account %s, and shared state bucket verified\n' "$LOCAL_ACCOUNT_ID" >&2
}

# --- Local-only Terraform configuration --------------------------------------

# Materialize a local config file only when absent; an existing file is never
# overwritten (an edited/untrusted file must fail verification instead).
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
    "$FOUNDATION_DIR/local.tfvars" | head -1
}

var_bool() {
  # Portable POSIX BRE: no GNU "\(a\|b\)" alternation (BSD/macOS sed lacks
  # it); match true/false with two substitutions instead.
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*true[[:space:]]*\$/true/p
s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*false[[:space:]]*\$/false/p" \
    "$FOUNDATION_DIR/local.tfvars" | head -1
}

# Strict verification of the ALREADY-ACCEPTED bootstrap backend config, then
# extraction of its concrete local KMS key ARN. Read-only on the host:
# bootstrap state is never read or mounted and no bootstrap terraform
# provider is invoked. The bootstrap file must match its trusted example
# byte-for-byte after normalizing kms_key_id back to the bootstrap
# placeholder, and kms_key_id must be a concrete key ARN in the fixed local
# account/region (never an alias, never the placeholder => bootstrap
# migrate-state must have completed).
bootstrap_state_key_arn() {
  [ -f "$BOOTSTRAP_DIR/backend.local.tfbackend" ] \
    || fail "terraform/bootstrap/backend.local.tfbackend is missing; the accepted bootstrap migration must have generated it before the foundation backend can be configured"
  [ -f "$BOOTSTRAP_DIR/backend.local.tfbackend.example" ] \
    || fail "missing terraform/bootstrap/backend.local.tfbackend.example"
  norm_boot=$(mktemp "${TMPDIR:-/tmp}/qt-boot-backend-normalized.XXXXXX")
  sed "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$BOOTSTRAP_KMS_ARN_PLACEHOLDER\"|" \
    "$BOOTSTRAP_DIR/backend.local.tfbackend" > "$norm_boot"
  if ! cmp -s "$norm_boot" "$BOOTSTRAP_DIR/backend.local.tfbackend.example"; then
    rm -f "$norm_boot"
    fail "terraform/bootstrap/backend.local.tfbackend differs from its trusted example beyond kms_key_id; refusing to derive the foundation backend KMS ARN from an unaccepted bootstrap config"
  fi
  rm -f "$norm_boot"
  boot_arn=$(sed -n 's/^[[:space:]]*kms_key_id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$BOOTSTRAP_DIR/backend.local.tfbackend" | head -1)
  case "$boot_arn" in
    "$BOOTSTRAP_KMS_ARN_PLACEHOLDER")
      fail "bootstrap backend.local.tfbackend still holds the kms_key_id placeholder; run the accepted bootstrap migrate-state first"
      ;;
    arn:aws:kms:"$LOCAL_REGION":"$LOCAL_ACCOUNT_ID":key/*) ;;
    *)
      fail "bootstrap backend kms_key_id '$boot_arn' is not a concrete arn:aws:kms:$LOCAL_REGION:$LOCAL_ACCOUNT_ID:key ARN"
      ;;
  esac
  printf '%s' "$boot_arn"
}

# Materialize foundation backend.local.tfbackend (only when absent) from the
# trusted example with kms_key_id replaced by the verified bootstrap ARN,
# preserving the template's exact left side through the equals sign. An
# existing file is never overwritten; it must already carry exactly that ARN.
setup_backend_config() {
  boot_arn=$(bootstrap_state_key_arn) || exit 1
  if [ ! -f "$FOUNDATION_DIR/backend.local.tfbackend" ]; then
    gen=$(mktemp "${TMPDIR:-/tmp}/qt-foundation-backend.XXXXXX")
    sed "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$boot_arn\"|" \
      "$FOUNDATION_DIR/backend.local.tfbackend.example" > "$gen"
    mv "$gen" "$FOUNDATION_DIR/backend.local.tfbackend"
    chmod 600 "$FOUNDATION_DIR/backend.local.tfbackend"
  fi
  kms_current=$(sed -n 's/^[[:space:]]*kms_key_id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$FOUNDATION_DIR/backend.local.tfbackend" | head -1)
  case "$kms_current" in
    "$KMS_ARN_PLACEHOLDER")
      fail "backend.local.tfbackend still holds the placeholder kms_key_id; delete nothing, re-run init so the wrapper can generate it from the accepted bootstrap config"
      ;;
  esac
  [ "$kms_current" = "$boot_arn" ] \
    || fail "backend.local.tfbackend kms_key_id does not equal the accepted bootstrap state key ARN; refusing to run with an unknown key"
  # Normalize the FULL template (kms value -> placeholder) and cmp first:
  # any other endpoint/credential/key/bucket edit is rejected byte-exactly.
  normalized_backend=$(mktemp "${TMPDIR:-/tmp}/qt-backend-normalized.XXXXXX")
  sed "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$KMS_ARN_PLACEHOLDER\"|" \
    "$FOUNDATION_DIR/backend.local.tfbackend" > "$normalized_backend"
  cmp -s "$normalized_backend" "$FOUNDATION_DIR/backend.local.tfbackend.example" \
    || { rm -f "$normalized_backend"; fail "backend.local.tfbackend differs from backend.local.tfbackend.example beyond kms_key_id; refusing to run with edited endpoint/credential/key/bucket settings"; }
  rm -f "$normalized_backend"
}

# Shared guard set that runs before EVERY Terraform call (init, validate,
# test, plan, apply, plan-check, and the read-only show), not just init.
setup_local_config() {
  # Host-side artifacts stay owner-only; the container sets umask 077 in tf().
  umask 077

  for f in local.tfvars.example provider_override.tf.example \
    backend.local.tfbackend.example backend_override.tf.example; do
    [ -f "$FOUNDATION_DIR/$f" ] || fail "missing $f"
  done

  materialize "$FOUNDATION_DIR/local.tfvars" "$FOUNDATION_DIR/local.tfvars.example"
  materialize "$FOUNDATION_DIR/provider_override.tf" "$FOUNDATION_DIR/provider_override.tf.example"

  # Variable materialization: fixed local identity only (account/project/
  # region/environment/owner/budgets flag); never delete or regenerate state
  # or provenance metadata to force a fresh run.
  ACCOUNT_ID=$(var_value account_id)
  PROJECT=$(var_value project)
  OWNER=$(var_value owner)
  REGION=$(var_value aws_region)
  ENVIRONMENT=$(var_value environment)
  BUDGETS_API=$(var_bool enable_budgets_api)
  [ "$ACCOUNT_ID" = "$LOCAL_ACCOUNT_ID" ] || fail "local.tfvars must pin account_id to $LOCAL_ACCOUNT_ID, got '$ACCOUNT_ID'"
  [ "$PROJECT" = "$LOCAL_PROJECT" ] || fail "local.tfvars must pin project to $LOCAL_PROJECT, got '$PROJECT'"
  [ "$REGION" = "$LOCAL_REGION" ] || fail "local.tfvars must pin aws_region to $LOCAL_REGION, got '$REGION'"
  [ "$ENVIRONMENT" = "$LOCAL_ENVIRONMENT" ] || fail "local.tfvars must pin environment to $LOCAL_ENVIRONMENT, got '$ENVIRONMENT'"
  [ -n "$OWNER" ] || fail "local.tfvars must set a non-empty owner"
  [ "$BUDGETS_API" = "false" ] || fail "local.tfvars enable_budgets_api must stay false for local applies (LocalStack has no Budgets API; native mocked tests cover the budget contract), got '$BUDGETS_API'"

  # Endpoint-config verification: the provider override must match the
  # trusted example byte-for-byte (no weak URL grep).
  cmp -s "$FOUNDATION_DIR/provider_override.tf" "$FOUNDATION_DIR/provider_override.tf.example" \
    || fail "provider_override.tf differs from provider_override.tf.example; refusing to run with an untrusted provider configuration"

  # Backend activation is an override file. When present (activated by the
  # init/plan/apply/plan-check actions below), it must be byte-identical to
  # the trusted example in EVERY action before any Terraform command, so an
  # untrusted inline real-AWS S3 backend override can never reach the
  # containerized init. validate/test tolerate its absence so static
  # -backend=false checks keep working.
  if [ -f "$FOUNDATION_DIR/backend_override.tf" ]; then
    cmp -s "$FOUNDATION_DIR/backend_override.tf" "$FOUNDATION_DIR/backend_override.tf.example" \
      || fail "backend_override.tf differs from backend_override.tf.example; refusing to run with unknown backend metadata"
  fi

  # Backend config: strict bootstrap-derived KMS ARN + full normalized
  # template comparison (see setup_backend_config).
  setup_backend_config

  # Reject a competing existing LOCAL state instead of auto-migrating it:
  # this root initializes directly against the shared S3 backend, and no
  # -migrate-state/-reconfigure path exists here by design.
  for f in terraform.tfstate terraform.tfstate.backup; do
    [ ! -f "$FOUNDATION_DIR/$f" ] \
      || fail "found a competing local $f in terraform/foundation; this root uses the shared S3 backend key $STATE_KEY only and never auto-migrates local state — investigate and remove it deliberately"
  done

  # Cached .terraform/terraform.tfstate backend metadata, if present, must
  # be version 3 with the EXACT pinned LocalStack S3 target (shared bucket,
  # foundation key, local S3/STS endpoints, dummy creds, encryption and
  # native lock file). A cached local backend or anything else is rejected;
  # malformed JSON, unsupported versions, and legacy remote/state_store/
  # terraform.backend schemas are rejected. Cached metadata is never printed.
  cached_backend="$FOUNDATION_DIR/.terraform/terraform.tfstate"
  if [ -f "$cached_backend" ]; then
    jq -e '
      (type == "object")
      and (.version == 3)
      and (has("terraform") | not)
      and (has("remote") | not)
      and (has("state_store") | not)
    ' "$cached_backend" >/dev/null 2>&1 \
      || fail "cached .terraform/terraform.tfstate is malformed, unsupported, or holds legacy remote/state_store metadata; refusing to run"
    backend_type=$(jq -r '
      if (.backend | type) != "object" then "<malformed>"
      elif ((.backend.type? | type) == "string") then .backend.type
      else "<malformed>" end
    ' "$cached_backend" 2>/dev/null | head -1)
    [ -n "$backend_type" ] || backend_type="<malformed>"
    case "$backend_type" in
      s3)
        # Exact pinned settings only: shared bucket / foundation key /
        # region, dummy creds, container endpoints, essential flags,
        # encryption, and a KMS key ARN in the fixed local account/region.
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
          || fail "cached .terraform/terraform.tfstate s3 backend does not match the pinned LocalStack S3 backend target (shared bucket / key $STATE_KEY / region / endpoints / flags / encryption / local KMS ARN); refusing to run"
        ;;
      *)
        fail "cached .terraform/terraform.tfstate backend '$backend_type' is not the expected pinned s3 LocalStack target (a cached local backend is rejected: this root never auto-migrates state); refusing to run"
        ;;
    esac
  fi

  for f in terraform/foundation/local.tfvars terraform/foundation/provider_override.tf \
    terraform/foundation/backend.local.tfbackend terraform/foundation/backend_override.tf \
    terraform/foundation/foundation-local.tfplan.sha256 terraform/foundation/foundation-local.tfplan.json; do
    grep -q "^$f\$" "$REPO_ROOT/.gitignore" || fail ".gitignore must ignore $f"
  done
  grep -q '^\*\.tfplan$' "$REPO_ROOT/.gitignore" \
    || fail ".gitignore must ignore *.tfplan"
}

tf() {
  # Mount ONLY terraform/foundation; run with umask 077 inside the container
  # so every generated state/plan/provenance file is owner-only.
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
    -v "$FOUNDATION_DIR:/work" \
    -w /work \
    --entrypoint sh \
    "$TERRAFORM_IMAGE" -c 'umask 077; exec terraform "$@"' terraform "$@"
}

# Saved-plan inspection: guarded read-only `terraform show -json` into the
# private git-ignored foundation-local.tfplan.json, then strict jq
# verification of variables, the sole provider configuration, and the
# absence of any delete action. Plan contents and credentials are never
# printed; only pass/fail messages leave this function.
verify_saved_plan() {
  [ -f "$PLAN_FILE" ] || fail "no saved plan foundation-local.tfplan; run the plan action first"
  tf show -json foundation-local.tfplan > "$PLAN_JSON_FILE"
  chmod 600 "$PLAN_JSON_FILE"
  jq -e \
    --arg account "$LOCAL_ACCOUNT_ID" --arg env "$LOCAL_ENVIRONMENT" \
    --arg region "$LOCAL_REGION" --arg project "$LOCAL_PROJECT" \
    --arg ep "$ENDPOINT_CONTAINER" '
    (.variables.account_id.value == $account)
    and (.variables.environment.value == $env)
    and (.variables.aws_region.value == $region)
    and (.variables.project.value == $project)
    and (.variables.enable_budgets_api.value == false)
    and (.configuration.provider_config | keys == ["aws"])
    and ((.configuration.provider_config.aws.full_name | type) == "string")
    and (.configuration.provider_config.aws.full_name
         | test("(^|/)hashicorp/aws$"))
    and (.configuration.provider_config.aws | has("alias") | not)
    and (.configuration.provider_config.aws | has("module") | not)
    and (.configuration.provider_config.aws.expressions.access_key.constant_value == "test")
    and (.configuration.provider_config.aws.expressions.secret_key.constant_value == "test")
    and (.configuration.provider_config.aws.expressions.profile.constant_value == null)
    and (.configuration.provider_config.aws.expressions.shared_credentials_files.constant_value == [])
    and (.configuration.provider_config.aws.expressions.skip_metadata_api_check.constant_value == true)
    and (.configuration.provider_config.aws.expressions.s3_use_path_style.constant_value == true)
    and (.configuration.provider_config.aws.expressions.region.references == ["var.aws_region"])
    and (.configuration.provider_config.aws.expressions.allowed_account_ids.references == ["var.account_id"])
    and (.configuration.provider_config.aws.expressions.endpoints | type == "array")
    and (.configuration.provider_config.aws.expressions.endpoints | length == 1)
    and (.configuration.provider_config.aws.expressions.endpoints[0] | keys
         == ["cloudtrail", "cloudwatchlogs", "ec2", "ecr", "iam", "kms",
             "s3", "s3control", "sts"])
    and (.configuration.provider_config.aws.expressions.endpoints[0]
         | all(.[]; .constant_value == $ep))
    and ([.resource_changes[]?.change.actions[]?] | index("delete") == null)
  ' "$PLAN_JSON_FILE" >/dev/null 2>&1 \
    || { rm -f "$PLAN_JSON_FILE"; fail "saved plan failed inspection (fixed dev identity, budgets disabled, sole hashicorp/aws provider with dummy creds and all nine constant LocalStack endpoints required, no delete action allowed); plan JSON removed, refusing to continue"; }
}

# Plan provenance: private SHA256 digest written ONLY after the guarded plan
# and the full plan inspection succeeded. Never written on failure.
write_plan_digest() {
  ( cd "$FOUNDATION_DIR" && shasum -a 256 foundation-local.tfplan \
      > foundation-local.tfplan.sha256 )
  chmod 600 "$PLAN_HASH_FILE"
}

# Apply gate: an existing, matching digest is required before any mutating
# call, rejecting imported/tampered/unsigned plans.
verify_plan_digest() {
  [ -f "$PLAN_FILE" ] || fail "no saved plan foundation-local.tfplan; run the plan action first"
  [ -f "$PLAN_HASH_FILE" ] \
    || fail "foundation-local.tfplan.sha256 is missing; the saved plan is unsigned (imported or provenance deleted) — regenerate it with the plan action"
  recorded=$(awk 'NR==1 {print $1}' "$PLAN_HASH_FILE")
  case "$recorded" in
    *[!0-9a-f]*|'')
      fail "foundation-local.tfplan.sha256 is malformed; refusing to apply an untrusted plan"
      ;;
  esac
  actual=$(cd "$FOUNDATION_DIR" && shasum -a 256 foundation-local.tfplan | awk '{print $1}')
  [ "$recorded" = "$actual" ] \
    || fail "saved plan digest mismatch (recorded $recorded != actual $actual); the plan was tampered with or replaced — refusing to apply"
}

action=${1:-}
[ $# -le 1 ] || fail "action '$action' takes no additional arguments (no raw passthrough)"
shift || true

case "$action" in
  check)
    guard_credentials; guard_endpoint; check_localstack
    ;;
  init)
    guard_credentials; guard_endpoint; check_localstack
    # Activate the empty S3 backend override (byte-copy of the trusted
    # example, only when absent) so init binds the shared LocalStack S3
    # backend directly; setup_local_config then verifies it byte-exactly
    # before the Terraform call. No -reconfigure/-migrate-state anywhere.
    materialize "$FOUNDATION_DIR/backend_override.tf" "$FOUNDATION_DIR/backend_override.tf.example"
    setup_local_config
    tf init -input=false -lockfile=readonly -backend-config=backend.local.tfbackend
    ;;
  validate)
    guard_credentials; guard_endpoint; setup_local_config
    tf fmt -check -recursive
    # terraform validate needs no var file and no TF_VAR_* flags; required
    # variables may stay unset.
    tf validate
    ;;
  test)
    guard_credentials; guard_endpoint; setup_local_config
    # Native mock tests (tests/foundation.tftest.hcl, owned by the pipeline
    # test worker) reuse the local config; the run blocks set their own
    # variables and enable budgets through the mocked provider only.
    tf test -var-file=local.tfvars
    # CLI-level missing-variable check, when the planned stable test file
    # exists; it runs inside the same pinned container and mount.
    if [ -f "$FOUNDATION_DIR/tests/invalid_inputs.sh" ]; then
      docker run --rm \
        --network "$DOCKER_NETWORK" \
        --env AWS_ACCESS_KEY_ID=test \
        --env AWS_SECRET_ACCESS_KEY=test \
        --env AWS_EC2_METADATA_DISABLED=true \
        --env TF_IN_AUTOMATION=1 \
        -v "$FOUNDATION_DIR:/work" \
        -w /work \
        --entrypoint sh \
        "$TERRAFORM_IMAGE" -c 'umask 077; exec sh tests/invalid_inputs.sh'
    else
      printf 'terraform_foundation_local: tests/invalid_inputs.sh not present yet; skipped\n' >&2
    fi
    ;;
  plan)
    guard_credentials; guard_endpoint; check_localstack
    materialize "$FOUNDATION_DIR/backend_override.tf" "$FOUNDATION_DIR/backend_override.tf.example"
    setup_local_config
    tf plan -var-file=local.tfvars -input=false -out=foundation-local.tfplan
    verify_saved_plan
    write_plan_digest
    printf 'terraform_foundation_local: plan saved and verified; private digest written to foundation-local.tfplan.sha256\n' >&2
    ;;
  apply)
    guard_credentials; guard_endpoint; check_localstack
    materialize "$FOUNDATION_DIR/backend_override.tf" "$FOUNDATION_DIR/backend_override.tf.example"
    setup_local_config
    verify_plan_digest
    # Re-inspect the saved plan read-only AFTER the shared guards and BEFORE
    # any mutating call (foreign provider/account/endpoint or a delete action
    # aborts here).
    verify_saved_plan
    # Variables are baked into the saved plan; apply takes no -var-file.
    tf apply -input=false foundation-local.tfplan
    ;;
  plan-check)
    guard_credentials; guard_endpoint; check_localstack
    materialize "$FOUNDATION_DIR/backend_override.tf" "$FOUNDATION_DIR/backend_override.tf.example"
    setup_local_config
    # Must exit 0 for an idempotent applied state; exit 2 (changes) fails
    # this wrapper under set -e.
    tf plan -var-file=local.tfvars -input=false -detailed-exitcode
    ;;
  *)
    fail "usage: $0 {check|init|validate|test|plan|apply|plan-check}"
    ;;
esac
