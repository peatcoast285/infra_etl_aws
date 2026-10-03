#!/bin/sh
# scripts/terraform_local.sh <root> <action> — LOCALSTACK-ONLY Terraform
# wrapper for terraform/{bootstrap,foundation,data-platform} (tasks #11-#13).
#
# Runs the pinned Terraform 1.16.1 image on the existing qt-data Docker
# network against http://localstack:4566 with dummy test/test credentials
# and the fixed account 000000000000. Only terraform/<root> is mounted into
# the container (never the repo root, which holds local/.env secrets, never
# another root, never $HOME); nothing from the host AWS configuration is
# mounted, passed, or probed. All generated state/plan/provenance files are
# created with umask 077 inside the container and on the host.
#
# Actions are an explicit allowlist; destroy/state-mutation subcommands
# (destroy, state push, import, force-unlock) and extra passthrough
# arguments are rejected.
#
# Actions (run from anywhere in the repository):
#   check       LocalStack endpoint + account guard only, no Terraform
#               (foundation/data-platform also require the shared state
#               bucket; data-platform also the dev foundation state)
#   init        foundation/data-platform: terraform init -input=false
#               -lockfile=readonly -backend-config=backend.local.tfbackend
#               (S3 backend active from the start; rejects a wrong cached
#               backend)
#   init-local  bootstrap only: init with the default local state (no backend)
#   validate    fmt -check + plain validate (no var file, no TF_VAR_*)
#   test        native mock tests (+ tests/invalid_inputs.sh when present)
#   plan        terraform plan -var-file=local.tfvars -out=<root>-local.tfplan;
#               foundation/data-platform then run a `terraform show -json`
#               inspection of the saved plan
#   apply       terraform apply of the saved plan; foundation/data-platform
#               re-inspect the saved plan first, rejecting imported plans
#               and any delete action (data-platform tolerates only
#               replacing an aws_secretsmanager_secret_version); Terraform
#               itself rejects a saved plan whose state has changed
#   migrate-state  bootstrap only: verified noninteractive migration of the
#               local state to bootstrap/terraform.tfstate in the LocalStack
#               S3 bucket: only runs when the exact destination key has no
#               object or version and bucket/account match the pinned target;
#               the local state is backed up first and lineage/serial are
#               recorded before and after. Verification after the state pull:
#               both snapshots must be valid Terraform state v4 JSON with a
#               non-empty lineage string and a nonnegative integer serial,
#               and their canonical contents must match with ONLY lineage and
#               serial excluded. The native state migration may legitimately
#               change lineage/serial; that is reported as an explicit
#               warning (never silently accepted) and makes the
#               post-migration snapshot the recovery baseline for
#               exact-version S3 recovery. No force-push, manual state write,
#               or recovery action happens here; the operator must run
#               plan-check next.
#   plan-check  terraform plan -detailed-exitcode; must exit 0 (no drift)
#
# Root differences:
#   - bootstrap owns the shared state bucket: local-state phase, then
#     migrate-state. foundation and data-platform initialize DIRECTLY against
#     the shared S3 backend (no -reconfigure/-migrate-state anywhere); a
#     competing local terraform.tfstate or cached local backend is rejected
#     instead of auto-migrated. State keys: bootstrap/terraform.tfstate and
#     dev/<root>/terraform.tfstate.
#   - foundation/data-platform take the backend kms_key_id ONLY from the
#     already-accepted terraform/bootstrap/backend.local.tfbackend after a
#     strict normalized match against its trusted example; bootstrap state
#     is never read or mounted.
#   - foundation: enable_budgets_api must stay false; nine endpoints.
#   - data-platform: enable_rds_api must stay false (LocalStack has no RDS;
#     the apply creates only generated, KMS-encrypted application secrets);
#     reads the dev foundation state read-only through terraform_remote_state;
#     allows the random and builtin terraform providers; seven endpoints
#     (ec2, eks, iam, kms, s3, secretsmanager, sts). It also creates the
#     LocalStack EKS data cluster (task #14); local.tfvars keeps
#     enable_node_launch_template false because LocalStack cannot attach
#     node-group launch templates.
#
# The native S3 lock file contention exercise and exact-version state
# copy/recovery were verified locally as controller-owned procedures; this
# wrapper deliberately has no lock or recovery action. See
# docs/ADR/0009-local-terraform-acceptance.md.
#
# Environment:
#   TERRAFORM_IMAGE  default hashicorp/terraform:1.16.1 (exact version pin)
#   LOCALSTACK_ENDPOINT_CONTAINER  default http://localstack:4566
#   LOCALSTACK_ENDPOINT_HOST       default http://localhost:4566
#   DOCKER_NETWORK                 default qt-data
set -eu

REPO_ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TERRAFORM_IMAGE="${TERRAFORM_IMAGE:-hashicorp/terraform:1.16.1}"
DOCKER_NETWORK="${DOCKER_NETWORK:-qt-data}"
ENDPOINT_CONTAINER="${LOCALSTACK_ENDPOINT_CONTAINER:-http://localstack:4566}"
ENDPOINT_HOST="${LOCALSTACK_ENDPOINT_HOST:-http://localhost:4566}"
LOCAL_ACCOUNT_ID="000000000000"
LOCAL_PROJECT="qt-data"
LOCAL_REGION="us-east-1"
LOCAL_ENVIRONMENT="dev"
BOOTSTRAP_DIR="$REPO_ROOT/terraform/bootstrap"
BOOTSTRAP_KMS_ARN_PLACEHOLDER="GENERATE-FROM-OUTPUT-state_key_arn"
EXPECTED_BUCKET="$LOCAL_PROJECT-shared-$LOCAL_ACCOUNT_ID-terraform-state"

fail() {
  printf 'terraform_local: %s\n' "$1" >&2
  exit 1
}

# --- Root selection ------------------------------------------------------------

ROOT=${1:-}
action=${2:-}
[ $# -le 2 ] || fail "action '$action' takes no additional arguments (no raw passthrough)"
USAGE="usage: $0 {bootstrap|foundation|data-platform} {check|init|init-local|validate|test|plan|apply|migrate-state|plan-check}"

# Per-root settings: FLAG is the tfvars boolean that must stay false locally;
# PROVIDERS/ENDPOINTS are the exact provider set and endpoint keys the saved
# plan must carry; DELETE_OK is the one resource type whose replacement is
# tolerated.
STATE_KEY="dev/$ROOT/terraform.tfstate"
KMS_ARN_PLACEHOLDER="GENERATE-FROM-BOOTSTRAP-LOCAL-BACKEND-CONFIG-state_key_arn"
FLAG=""
PROVIDERS='["aws"]'
DELETE_OK=""
case "$ROOT" in
  bootstrap)
    STATE_KEY="bootstrap/terraform.tfstate"
    KMS_ARN_PLACEHOLDER="$BOOTSTRAP_KMS_ARN_PLACEHOLDER"
    ;;
  foundation)
    FLAG="enable_budgets_api"
    ENDPOINTS='["cloudtrail","cloudwatchlogs","ec2","ecr","iam","kms","s3","s3control","sts"]'
    ;;
  data-platform)
    FLAG="enable_rds_api"
    PROVIDERS='["aws","random","terraform"]'
    ENDPOINTS='["ec2","eks","iam","kms","s3","secretsmanager","sts"]'
    DELETE_OK="aws_secretsmanager_secret_version"
    ;;
  *) fail "$USAGE" ;;
esac
DIR="$REPO_ROOT/terraform/$ROOT"
PLAN_NAME="$ROOT-local.tfplan"
PLAN_FILE="$DIR/$PLAN_NAME"
PLAN_JSON_FILE="$DIR/$PLAN_NAME.json"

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

  # foundation/data-platform: the shared state bucket must already exist
  # from the accepted bootstrap apply (bounded unsigned path-style HEAD);
  # their init starts with the S3 backend directly and never creates it.
  if [ "$ROOT" != bootstrap ]; then
    curl -fsS -o /dev/null --max-time 10 -I "$ENDPOINT_HOST/$EXPECTED_BUCKET/" \
      || fail "shared state bucket $EXPECTED_BUCKET not reachable at $ENDPOINT_HOST; run the accepted bootstrap wrapper (scripts/terraform_local.sh bootstrap) through migrate-state first"
  fi
  if [ "$ROOT" = data-platform ]; then
    curl -fsS -o /dev/null --max-time 10 -I "$ENDPOINT_HOST/$EXPECTED_BUCKET/dev/foundation/terraform.tfstate" \
      || fail "dev foundation state dev/foundation/terraform.tfstate not found in $EXPECTED_BUCKET; apply terraform/foundation first (make terraform-foundation-local-apply)"
  fi
  printf 'terraform_local: LocalStack endpoint and account %s verified\n' "$LOCAL_ACCOUNT_ID" >&2
}

# --- Local-only Terraform configuration --------------------------------------

# Materialize a local config file only when absent; an existing file is never
# overwritten (an edited/untrusted file must fail verification instead).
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
    "$DIR/local.tfvars" | head -1
}

var_bool() {
  # Portable POSIX BRE: no GNU "\(a\|b\)" alternation (BSD/macOS sed lacks
  # it); match true/false with two substitutions instead.
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*true[[:space:]]*\$/true/p
s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*false[[:space:]]*\$/false/p" \
    "$DIR/local.tfvars" | head -1
}

state_field() {
  sed -n "s/.*\"$1\":[[:space:]]*\"\{0,1\}\([A-Za-z0-9-]*\)\"\{0,1\}.*/\1/p" "$2" | head -1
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
    || fail "terraform/bootstrap/backend.local.tfbackend is missing; the accepted bootstrap migration must have generated it before the $ROOT backend can be configured"
  [ -f "$BOOTSTRAP_DIR/backend.local.tfbackend.example" ] \
    || fail "missing terraform/bootstrap/backend.local.tfbackend.example"
  norm_boot=$(mktemp "${TMPDIR:-/tmp}/qt-boot-backend-normalized.XXXXXX")
  sed "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$BOOTSTRAP_KMS_ARN_PLACEHOLDER\"|" \
    "$BOOTSTRAP_DIR/backend.local.tfbackend" > "$norm_boot"
  if ! cmp -s "$norm_boot" "$BOOTSTRAP_DIR/backend.local.tfbackend.example"; then
    rm -f "$norm_boot"
    fail "terraform/bootstrap/backend.local.tfbackend differs from its trusted example beyond kms_key_id; refusing to derive the $ROOT backend KMS ARN from an unaccepted bootstrap config"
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

# Backend config. bootstrap: materialized from its trusted example; kms_key_id
# may be the placeholder (pre-migration) or the exact local key ARN.
# foundation/data-platform: generated only when absent from the trusted
# example with kms_key_id replaced by the verified bootstrap ARN (preserving
# the template's exact left side through the equals sign); an existing file
# must already carry exactly that ARN. Either way the FULL template
# (kms value -> placeholder) is compared byte-exactly, so any other
# endpoint/credential/key/bucket edit is rejected.
setup_backend_config() {
  backend="$DIR/backend.local.tfbackend"
  if [ "$ROOT" = bootstrap ]; then
    materialize "$backend" "$backend.example"
  else
    boot_arn=$(bootstrap_state_key_arn) || exit 1
    if [ ! -f "$backend" ]; then
      gen=$(mktemp "${TMPDIR:-/tmp}/qt-$ROOT-backend.XXXXXX")
      sed "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$boot_arn\"|" \
        "$backend.example" > "$gen"
      mv "$gen" "$backend"
      chmod 600 "$backend"
    fi
  fi
  kms_current=$(sed -n 's/^[[:space:]]*kms_key_id[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$backend" | head -1)
  if [ "$ROOT" = bootstrap ]; then
    case "$kms_current" in
      "$KMS_ARN_PLACEHOLDER") ;;
      arn:aws:kms:"$LOCAL_REGION":"$LOCAL_ACCOUNT_ID":key/*) ;;
      *) fail "backend.local.tfbackend kms_key_id '$kms_current' must be the placeholder or an arn:aws:kms:$LOCAL_REGION:$LOCAL_ACCOUNT_ID:key ARN" ;;
    esac
  else
    [ "$kms_current" != "$KMS_ARN_PLACEHOLDER" ] \
      || fail "backend.local.tfbackend still holds the placeholder kms_key_id; delete nothing, re-run init so the wrapper can generate it from the accepted bootstrap config"
    [ "$kms_current" = "$boot_arn" ] \
      || fail "backend.local.tfbackend kms_key_id does not equal the accepted bootstrap state key ARN; refusing to run with an unknown key"
  fi
  normalized_backend=$(mktemp "${TMPDIR:-/tmp}/qt-backend-normalized.XXXXXX")
  sed "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$KMS_ARN_PLACEHOLDER\"|" \
    "$backend" > "$normalized_backend"
  cmp -s "$normalized_backend" "$backend.example" \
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
    [ -f "$DIR/$f" ] || fail "missing $f"
  done

  materialize "$DIR/local.tfvars" "$DIR/local.tfvars.example"
  materialize "$DIR/provider_override.tf" "$DIR/provider_override.tf.example"

  # Variable materialization: fixed local identity only (account/project/
  # region/owner, plus environment and the FLAG for foundation/data-platform);
  # never delete or regenerate state or provenance metadata to force a fresh
  # run.
  ACCOUNT_ID=$(var_value account_id)
  PROJECT=$(var_value project)
  OWNER=$(var_value owner)
  REGION=$(var_value aws_region)
  [ "$ACCOUNT_ID" = "$LOCAL_ACCOUNT_ID" ] || fail "local.tfvars must pin account_id to $LOCAL_ACCOUNT_ID, got '$ACCOUNT_ID'"
  [ "$PROJECT" = "$LOCAL_PROJECT" ] || fail "local.tfvars must pin project to $LOCAL_PROJECT, got '$PROJECT'"
  [ "$REGION" = "$LOCAL_REGION" ] || fail "local.tfvars must pin aws_region to $LOCAL_REGION, got '$REGION'"
  [ -n "$OWNER" ] || fail "local.tfvars must set a non-empty owner"
  if [ "$ROOT" != bootstrap ]; then
    ENVIRONMENT=$(var_value environment)
    FLAG_VALUE=$(var_bool "$FLAG")
    [ "$ENVIRONMENT" = "$LOCAL_ENVIRONMENT" ] || fail "local.tfvars must pin environment to $LOCAL_ENVIRONMENT, got '$ENVIRONMENT'"
    [ "$FLAG_VALUE" = "false" ] || fail "local.tfvars $FLAG must stay false for local applies (LocalStack does not emulate it; native mocked tests cover the contract), got '$FLAG_VALUE'"
  fi

  # Endpoint-config verification: the provider override must match the
  # trusted example byte-for-byte (no weak URL grep).
  cmp -s "$DIR/provider_override.tf" "$DIR/provider_override.tf.example" \
    || fail "provider_override.tf differs from provider_override.tf.example; refusing to run with an untrusted provider configuration"

  # The backend override, when present, must be byte-identical to the
  # trusted example. This verification runs in EVERY action before any
  # Terraform command (including init-local), so an untrusted real-AWS S3
  # backend override can never reach the containerized init. validate/test
  # tolerate its absence so static checks keep working.
  if [ -f "$DIR/backend_override.tf" ]; then
    cmp -s "$DIR/backend_override.tf" "$DIR/backend_override.tf.example" \
      || fail "existing backend_override.tf differs from backend_override.tf.example; refusing to run with unknown backend metadata"
  fi

  setup_backend_config

  # foundation/data-platform: reject a competing existing LOCAL state instead
  # of auto-migrating it; no -migrate-state/-reconfigure path exists there.
  if [ "$ROOT" != bootstrap ]; then
    for f in terraform.tfstate terraform.tfstate.backup; do
      [ ! -f "$DIR/$f" ] \
        || fail "found a competing local $f in terraform/$ROOT; this root uses the shared S3 backend key $STATE_KEY only and never auto-migrates local state — investigate and remove it deliberately"
    done
  fi

  # Cached .terraform/terraform.tfstate backend metadata, if present, must be
  # a version 3 workdir cache (Terraform 1.16.1 stores a ROOT backend object
  # {"version":3,"backend":{"type":...,"config":{...}}}) with no legacy
  # remote/state_store/terraform.backend schema, and describe the exact
  # pinned LocalStack S3 target (this root's bucket/key/region, local
  # endpoints, dummy creds, encryption, native lock file). bootstrap alone
  # may also cache a local backend (or none, which version 3 implies); for
  # the other roots a cached local backend is rejected. Cached metadata is
  # never printed.
  cached_backend="$DIR/.terraform/terraform.tfstate"
  if [ -f "$cached_backend" ]; then
    jq -e '
      (type == "object")
      and (.version == 3)
      and (has("terraform") | not)
      and (has("remote") | not)
      and (has("state_store") | not)
    ' "$cached_backend" >/dev/null 2>&1 \
      || fail "cached .terraform/terraform.tfstate is malformed, unsupported, or holds legacy remote/state_store metadata; refusing to run"
    if [ "$ROOT" != bootstrap ] || jq -e '(.backend? != null)' "$cached_backend" >/dev/null 2>&1; then
      backend_type=$(jq -r '
        if (.backend | type) != "object" then "<malformed>"
        elif ((.backend.type? | type) == "string") then .backend.type
        else "<malformed>" end
      ' "$cached_backend" 2>/dev/null | head -1)
      [ -n "$backend_type" ] || backend_type="<malformed>"
      case "$backend_type" in
        local)
          [ "$ROOT" = bootstrap ] \
            || fail "cached .terraform/terraform.tfstate holds a local backend; a cached local backend is rejected: this root never auto-migrates state; refusing to run"
          ;;
        s3)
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
            || fail "cached .terraform/terraform.tfstate s3 backend does not match the pinned LocalStack S3 backend target (bucket / key $STATE_KEY / region / endpoints / flags / encryption / local KMS ARN); refusing to run"
          ;;
        *)
          fail "cached .terraform/terraform.tfstate backend '$backend_type' is not an expected pinned s3 LocalStack target (bootstrap alone may also cache local); refusing to run"
          ;;
      esac
    fi
  fi

  for f in local.tfvars provider_override.tf backend.local.tfbackend backend_override.tf; do
    grep -q "^terraform/$ROOT/$f\$" "$REPO_ROOT/.gitignore" || fail ".gitignore must ignore terraform/$ROOT/$f"
  done
  if [ "$ROOT" != bootstrap ]; then
    grep -q "^terraform/$ROOT/$PLAN_NAME.json\$" "$REPO_ROOT/.gitignore" \
      || fail ".gitignore must ignore terraform/$ROOT/$PLAN_NAME.json"
    grep -q '^\*\.tfplan$' "$REPO_ROOT/.gitignore" \
      || fail ".gitignore must ignore *.tfplan"
  fi
}

tf() {
  # Mount ONLY terraform/<root>; run with umask 077 inside the container so
  # every generated state/plan/provenance file is owner-only.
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
    -v "$DIR:/work" \
    -w /work \
    --entrypoint sh \
    "$TERRAFORM_IMAGE" -c 'umask 077; exec terraform "$@"' terraform "$@"
}

# Saved-plan inspection (foundation/data-platform): guarded read-only
# `terraform show -json` into the private git-ignored <root>-local.tfplan.json,
# then strict jq verification of variables, the exact provider set, the sole
# aws provider configuration, and the delete rule (no delete action, except
# replacing DELETE_OK resources). Plan contents and credentials are never
# printed; only pass/fail messages leave this function.
verify_saved_plan() {
  tf show -json "$PLAN_NAME" > "$PLAN_JSON_FILE"
  chmod 600 "$PLAN_JSON_FILE"
  jq -e \
    --arg account "$LOCAL_ACCOUNT_ID" --arg env "$LOCAL_ENVIRONMENT" \
    --arg region "$LOCAL_REGION" --arg project "$LOCAL_PROJECT" \
    --arg ep "$ENDPOINT_CONTAINER" --arg flag "$FLAG" \
    --argjson providers "$PROVIDERS" --argjson endpoints "$ENDPOINTS" \
    --arg delete_ok "$DELETE_OK" '
    (.variables.account_id.value == $account)
    and (.variables.environment.value == $env)
    and (.variables.aws_region.value == $region)
    and (.variables.project.value == $project)
    and (.variables[$flag].value == false)
    and (.configuration.provider_config | keys == $providers)
    and (.configuration.provider_config | to_entries
         | all(.[]; .key != "random"
                    or (.value.full_name | test("(^|/)hashicorp/random$"))))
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
    and (.configuration.provider_config.aws.expressions.endpoints[0] | keys == $endpoints)
    and (.configuration.provider_config.aws.expressions.endpoints[0]
         | all(.[]; .constant_value == $ep))
    and ([.resource_changes[]?
          | select(.change.actions | index("delete"))
          | select(.type != $delete_ok)] | length == 0)
  ' "$PLAN_JSON_FILE" >/dev/null 2>&1 \
    || { rm -f "$PLAN_JSON_FILE"; fail "saved plan failed inspection (fixed dev identity, $FLAG disabled, exact provider set with dummy creds and all constant LocalStack endpoints required, no unexpected delete action); plan JSON removed, refusing to continue"; }
}

# data-platform: LocalStack validates the EKS access-entry principal, so the
# dummy admin role named by local.tfvars admin_role_arn must exist in the
# emulator's IAM first. Idempotent (no-op when GetRole succeeds); uses the same
# unsigned curl-to-host-endpoint mechanism as the STS probe, so it can only
# reach the pinned LocalStack endpoint (guard_endpoint) in the fixed account.
ensure_local_admin_role() {
  admin_arn=$(var_value admin_role_arn)
  role_name=${admin_arn#arn:aws:iam::$LOCAL_ACCOUNT_ID:role/}
  case "$role_name" in
    ""|*/*|"$admin_arn") fail "local.tfvars admin_role_arn must be arn:aws:iam::$LOCAL_ACCOUNT_ID:role/<name>, got '$admin_arn'" ;;
  esac
  curl -fsS -o /dev/null --max-time 10 -X POST "$ENDPOINT_HOST/" \
    -d "Action=GetRole&Version=2010-05-08&RoleName=$role_name" 2>/dev/null && return 0
  curl -fsS -o /dev/null --max-time 10 -X POST "$ENDPOINT_HOST/" \
    -d "Action=CreateRole&Version=2010-05-08&RoleName=$role_name" \
    --data-urlencode "AssumeRolePolicyDocument={\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::$LOCAL_ACCOUNT_ID:root\"},\"Action\":\"sts:AssumeRole\"}]}" \
    || fail "could not create the dummy LocalStack admin role $role_name"
  printf 'terraform_local: created dummy LocalStack IAM role %s\n' "$role_name" >&2
}

# Common prologue for actions that talk to LocalStack. foundation and
# data-platform first activate the empty S3 backend override (byte-copy of
# the trusted example, only when absent) so init binds the shared backend
# directly; setup_local_config then verifies it byte-exactly before any
# Terraform call. bootstrap activates it only inside migrate-state.
live() {
  guard_credentials; guard_endpoint; check_localstack
  if [ "$ROOT" != bootstrap ]; then
    materialize "$DIR/backend_override.tf" "$DIR/backend_override.tf.example"
  fi
  setup_local_config
  if [ "$ROOT" = data-platform ]; then ensure_local_admin_role; fi
}

case "$ROOT:$action" in
  *:check)
    guard_credentials; guard_endpoint; check_localstack
    ;;
  bootstrap:init-local)
    live
    tf init -input=false -lockfile=readonly
    ;;
  foundation:init|data-platform:init)
    live
    tf init -input=false -lockfile=readonly -backend-config=backend.local.tfbackend
    ;;
  *:validate)
    guard_credentials; guard_endpoint; setup_local_config
    tf fmt -check -recursive
    # terraform validate needs no var file and no TF_VAR_* flags; required
    # variables may stay unset.
    tf validate
    ;;
  *:test)
    guard_credentials; guard_endpoint; setup_local_config
    # Native mock tests reuse the local config; the run blocks set their own
    # variables (and enable the FLAG feature through the mocked provider
    # only).
    tf test -var-file=local.tfvars
    # CLI-level missing-variable check, when the root ships one; it runs
    # inside the same pinned container and mount.
    if [ -f "$DIR/tests/invalid_inputs.sh" ]; then
      docker run --rm \
        --network "$DOCKER_NETWORK" \
        --env AWS_ACCESS_KEY_ID=test \
        --env AWS_SECRET_ACCESS_KEY=test \
        --env AWS_EC2_METADATA_DISABLED=true \
        --env TF_IN_AUTOMATION=1 \
        -v "$DIR:/work" \
        -w /work \
        --entrypoint sh \
        "$TERRAFORM_IMAGE" -c 'umask 077; exec sh tests/invalid_inputs.sh'
    fi
    ;;
  *:plan)
    live
    tf plan -var-file=local.tfvars -input=false -out="$PLAN_NAME"
    if [ "$ROOT" != bootstrap ]; then
      verify_saved_plan
      printf 'terraform_local: plan saved and verified\n' >&2
    fi
    ;;
  *:apply)
    live
    [ -f "$PLAN_FILE" ] || fail "no saved plan $PLAN_NAME; run the plan action first"
    if [ "$ROOT" != bootstrap ]; then
      # Re-inspect the saved plan read-only AFTER the shared guards and
      # BEFORE any mutating call (foreign provider/account/endpoint or a
      # delete action aborts here). Terraform itself rejects a saved plan
      # whose state has changed ("Saved plan is stale").
      verify_saved_plan
    fi
    # Variables are baked into the saved plan; apply takes no -var-file.
    tf apply -input=false "$PLAN_NAME"
    ;;
  bootstrap:migrate-state)
    live
    [ -f "$DIR/terraform.tfstate" ] || fail "no local terraform.tfstate to migrate; run plan/apply first"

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
      "$DIR/backend.local.tfbackend" | head -1)
    case "$current" in
      "$KMS_ARN_PLACEHOLDER")
        # Preserve the template's exact left side (alignment/spacing)
        # through the equals sign; the later normalized comparison in
        # setup_local_config re-derives the placeholder from the same
        # left side, so any spacing loss here would reject the generated
        # config on every subsequent action.
        sed -i.pre-kms-arn "s|^\([[:space:]]*kms_key_id[[:space:]]*=\).*|\1 \"$key_arn\"|" \
          "$DIR/backend.local.tfbackend"
        rm -f "$DIR/backend.local.tfbackend.pre-kms-arn"
        chmod 600 "$DIR/backend.local.tfbackend"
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
    materialize "$DIR/backend_override.tf" "$DIR/backend_override.tf.example"

    # Preserve an owner-only backup and record lineage/serial evidence.
    ts=$(date -u +%Y%m%dT%H%M%SZ)
    cp "$DIR/terraform.tfstate" "$DIR/state-premigration-$ts.tfstate"
    chmod 600 "$DIR/state-premigration-$ts.tfstate"
    lineage=$(state_field lineage "$DIR/terraform.tfstate")
    serial=$(state_field serial "$DIR/terraform.tfstate")
    printf 'terraform_local: pre-migration lineage=%s serial=%s backup=state-premigration-%s.tfstate\n' \
      "$lineage" "$serial" "$ts" >&2

    # Bounded EMPTY-destination migration: -force-copy only skips the
    # interactive confirmation that -input=false cannot answer, after the
    # emptiness/identity checks above.
    tf init -migrate-state -force-copy -input=false -lockfile=readonly \
      -backend-config=backend.local.tfbackend

    tf state pull > "$DIR/state-postmigration-$ts.tfstate"
    chmod 600 "$DIR/state-postmigration-$ts.tfstate"

    # Post-migration verification operates only on the two JSON snapshots
    # (the pre-migration backup and the pulled post-migration state); state
    # contents are never printed. Both must be valid Terraform state v4
    # objects with a non-empty lineage string and a nonnegative integer
    # serial.
    pre_snapshot="$DIR/state-premigration-$ts.tfstate"
    post_snapshot="$DIR/state-postmigration-$ts.tfstate"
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
  *:plan-check)
    live
    # Must exit 0 for an idempotent applied state; exit 2 (changes) fails
    # this wrapper under set -e.
    tf plan -var-file=local.tfvars -input=false -detailed-exitcode
    ;;
  *)
    fail "$USAGE"
    ;;
esac
