#!/bin/bash
set -euo pipefail

# ============================================================
# AWSO StackSet Migration Script: v2.x → v3
# ============================================================
# Migrates AWS Observability deployed via StackSet (e.g. Control Tower)
# across multiple accounts and regions.
#
# Phases:
#   0  Validate            — credentials, StackSet exists, no running operation
#   1  Enumerate           — list all stack instances (account/region/alias)
#   2  Map Parameters      — v2.x StackSet base params → v3 format
#   3  Confirm             — user approval gate (accounts, regions, params)
#   4  Update ROD=false    — update-stack-instances with RemoveOnDeleteStack=false
#   5  Delete Instances    — delete-stack-instances + wait
#   6  FER Cleanup         — rename+disable 17 AWSO FERs (org-level, once)
#   7  Metric Rules        — delete 4 AWSO metric rules (org-level, once)
#   8  Create StackSet     — create-stack-set with v3 template + base params, or update the existing one
#   9  Create Instances    — one create-stack-instances per account (alias override)
#   R  Rolling Migrate     — select mode: delete then create one instance at a time (replaces 5 and 9)
#  10  Verify              — all instances CURRENT/SUCCEEDED
#  11  Patch Role ARNs     — assume execution role per account, fix Sumo source roleARNs (11b verifies the sources)
#  12  Report              — summary
#
# Dependencies: bash, aws cli v2, jq, curl

SCRIPT_VERSION="1.0.0"
# The target template. Everything below that names the version reads it from this url, so a later release changes one line.
V3_TEMPLATE_URL="https://sumologic-appdev-aws-sam-apps.s3.us-east-1.amazonaws.com/aws-observability-versions/v3.1.0/templates/sumologic_observability.master.template.yaml"
TARGET_VERSION=$( echo "$V3_TEMPLATE_URL" | sed -nE 's#.*/aws-observability-versions/(v[0-9]+(\.[0-9]+)*)/.*#\1#p' )
[[ -n "$TARGET_VERSION" ]] || { echo "Cannot read the version from V3_TEMPLATE_URL=${V3_TEMPLATE_URL}"; exit 1; }

DELETE_INSTANCES_TIMEOUT=3600   # 60 min
CREATE_INSTANCES_TIMEOUT=5400   # 90 min
DELETE_STACKSET_TIMEOUT=300     # 5 min
POLL_INTERVAL=30
AWSO_FER_COUNT=17

AWSO_FER_NAMES=(
    "AwsObservabilityAlbAccessLogsFER"
    "AwsObservabilityApiGatewayAccessLogsFER"
    "AwsObservabilityApiGatewayCloudTrailLogsFER"
    "AwsObservabilityDynamoDBCloudTrailLogsFER"
    "AwsObservabilityEC2CloudTrailLogsFER"
    "AwsObservabilityECSCloudTrailLogsFER"
    "AwsObservabilityElastiCacheCloudTrailLogsFER"
    "AwsObservabilityElbAccessLogsFER"
    "AwsObservabilityFieldExtractionRule"
    "AwsObservabilityGenericCloudWatchLogsFER"
    "AwsObservabilityLambdaCloudWatchLogsFER"
    "AwsObservabilityRdsCloudTrailLogsFER"
    "AwsObservabilitySNSCloudTrailLogsFER"
    "AwsObservabilitySQSCloudTrailLogsFER"
    "AwsObservabilityALBCloudTrailLogsFER"
    "AwsObservabilityCLBCloudTrailLogsFER"
    "AwsObservabilityNLBCloudTrailLogsFER"
)

AWSO_METRIC_RULES=(
    "AwsObservabilityRDSClusterMetricsEntityRule"
    "AwsObservabilityRDSInstanceMetricsEntityRule"
    "AwsObservabilityNLBMetricsEntityRule"
    "AwsObservabilityApiGatewayApiNameMetricsEntityRule"
)

# ---- Colours ----
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
CYAN='\033[1;36m'; MAGENTA='\033[1;35m'

# ---- Logging ----
LOG_FILE="/dev/null"
_log_to_file() { sed 's/\x1b\[[0-9;]*m//g' >> "$LOG_FILE"; }
_ts() { date '+%Y-%m-%d %H:%M:%S'; }
log_info()  { echo -e "${GREEN}[INFO]${NC}  [$( _ts )] $*" | tee >( _log_to_file ); }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  [$( _ts )] $*" | tee >( _log_to_file ); }
log_error() { echo -e "${RED}[ERROR]${NC} [$( _ts )] $*" | tee >( _log_to_file ); }
# Prominent single-line banner for sub-steps (Phase R: R1..R5) and per-instance headers.
# Usage: log_step "R1" "message"   (colour: cyan; use log_instance for the per-instance header)
log_step() {
    local tag="$1"; shift
    echo -e "${CYAN}>>> [${tag}] [$( _ts )] $*${NC}" | tee >( _log_to_file )
}
# Highlighted skip notice: log_skip "<phase token>" "<reason>"
log_skip() {
    local phase="$1"; shift
    echo -e "${YELLOW}>>> [SKIP] [$( _ts )] phase '${phase}': $*${NC}" | tee >( _log_to_file )
}
log_instance() {
    echo -e "\n${MAGENTA}████ $* ████${NC}" | tee >( _log_to_file )
}
log_phase() {
    echo -e "\n${BLUE}════════════════════════════════════════${NC}" | tee >( _log_to_file )
    echo -e "${BLUE}  [$( _ts )] $*${NC}" | tee >( _log_to_file )
    echo -e "${BLUE}════════════════════════════════════════${NC}" | tee >( _log_to_file )
}

# ---- Input globals ----
DEPLOYMENT=""
ACCESS_ID=""
ACCESS_KEY=""
ORG_ID=""
STACKSET_NAME="SUMO-LOGIC-AWS-OBSERVABILITY"
NEW_STACKSET_NAME=""           # set via -n; defaults to sumologic-awso-<version without dots> (sumologic-awso-v310) in select mode
MIGRATION_MODE="all"           # "all" or "select" — resolved by _select_instances()
AWSO_VERSION=""              # auto-detected from StackSet description in Phase 0
SUPPORTED_AWSO_VERSIONS=("2.12" "2.13" "2.14" "2.15")
ADMIN_ROLE_ARN=""              # auto-detected from StackSet
EXECUTION_ROLE_NAME=""         # auto-detected from StackSet
HOME_REGION=""                 # AWS region where the StackSet is registered (Control Tower home region)
AWS_PROFILE="default"
INSTALL_APPS="No"
INSTALL_APPS_EXPLICIT=false       # set to true when --install-apps is passed explicitly
CONCURRENCY=1
FAILURE_TOLERANCE=0
DRY_RUN=false
RESUME=false
STATE_FILE=""
PATCH_ROLES_ONLY=false
FROM_PHASE=""                  # when set, clears this phase + all subsequent from PHASES_COMPLETED

# ---- Runtime globals ----
SUMO_API_URL=""
MGMT_ACCOUNT_ID=""
INSTANCES_JSON="[]"            # array of {account, region, alias}
ACCOUNT_ALIAS_MAP="{}"         # {account: alias}
ACCOUNT_BUCKET_MAP="{}"        # {"account/region": {alb, cloudtrail, elb}} — per region
V300_BASE_PARAMS="[]"
FER_RENAMED_COUNT=0
SOURCES_PATCHED=0
VERIFY_ROLE_OK=0
VERIFY_WARNINGS=0
VERIFY_ROLE_STALE=()
PHASES_COMPLETED=()
FAILED_INSTANCES=()
INSTANCE_PROGRESS="{}"         # {"account/region": "deleted|created|done"} — select-mode rolling migration
INSTANCE_TIMING="{}"           # {"account/region": {start, end, seconds}} — per-instance downtime
TEMP_FILES=()

# ---- Cleanup ----
_cleanup() {
    for f in "${TEMP_FILES[@]:-}"; do
        [[ -n "$f" && -f "$f" ]] && rm -f "$f"
    done
}
trap _cleanup EXIT

# ============================================================
# Core Helpers
# ============================================================

get_sumo_api_url() {
    case "$1" in
        us1) echo "https://api.sumologic.com" ;;
        us2) echo "https://api.us2.sumologic.com" ;;
        eu)  echo "https://api.eu.sumologic.com" ;;
        de)  echo "https://api.de.sumologic.com" ;;
        au)  echo "https://api.au.sumologic.com" ;;
        jp)  echo "https://api.jp.sumologic.com" ;;
        ca)  echo "https://api.ca.sumologic.com" ;;
        kr)  echo "https://api.kr.sumologic.com" ;;
        fed) echo "https://api.fed.sumologic.com" ;;
        ch)  echo "https://api.ch.sumologic.com" ;;
        esc) echo "https://api.esc.sumologic.com" ;;
        *)   log_error "Unknown deployment: $1"; exit 1 ;;
    esac
}

aws_cmd() {
    if [[ "$(uname)" == "Darwin" ]]; then
        /bin/zsh -l -c 'aws --profile "$1" "${@:2}"' _ "${AWS_PROFILE}" "$@"
    else
        aws --profile "${AWS_PROFILE}" "$@"
    fi
}

# Assume a cross-account role and run aws_cmd with those credentials.
# Usage: aws_cmd_as_role ROLE_ARN EXTERNAL_ID aws_subcommand...
# (EXTERNAL_ID may be empty string)
aws_cmd_as_role() {
    local role_arn="$1" external_id="$2"; shift 2
    local creds
    if [[ -n "$external_id" ]]; then
        creds=$( aws_cmd sts assume-role \
            --role-arn "$role_arn" \
            --role-session-name "awso-stackset-migration" \
            --external-id "$external_id" \
            --output json )
    else
        creds=$( aws_cmd sts assume-role \
            --role-arn "$role_arn" \
            --role-session-name "awso-stackset-migration" \
            --output json )
    fi
    AWS_ACCESS_KEY_ID=$(    echo "$creds" | jq -r '.Credentials.AccessKeyId' ) \
    AWS_SECRET_ACCESS_KEY=$( echo "$creds" | jq -r '.Credentials.SecretAccessKey' ) \
    AWS_SESSION_TOKEN=$(    echo "$creds" | jq -r '.Credentials.SessionToken' ) \
    aws "$@"
}

sumo_get() {
    local path="$1"
    curl -s --max-redirs 0 \
        -u "${ACCESS_ID}:${ACCESS_KEY}" \
        -H "Accept: application/json" \
        "${SUMO_API_URL}${path}"
}

sumo_put() {
    local path="$1" body="$2"
    curl -s --max-redirs 0 \
        -u "${ACCESS_ID}:${ACCESS_KEY}" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        -w "\n%{http_code}" \
        -X PUT -d "$body" \
        "${SUMO_API_URL}${path}"
}

sumo_get_with_etag() {
    local path="$1" header_file="$2"
    curl -s --max-redirs 0 \
        -D "$header_file" \
        -u "${ACCESS_ID}:${ACCESS_KEY}" \
        -H "Accept: application/json" \
        "${SUMO_API_URL}${path}"
}

sumo_put_if_match() {
    local path="$1" body="$2" etag="$3"
    curl -s --max-redirs 0 \
        -u "${ACCESS_ID}:${ACCESS_KEY}" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json" \
        -H "If-Match: ${etag}" \
        -w "\n%{http_code}" \
        -X PUT -d "$body" \
        "${SUMO_API_URL}${path}"
}

# Capture ALB/CloudTrail/ELB bucket names for one account from Sumo sources.
# Captures collector ID (once per account) and S3 bucket names (per region).
# ACCOUNT_BUCKET_MAP key is "account/region" so each region can have distinct buckets.
#
# Collector lookup (mirrors MigrateAWSOStackToV3.sh phase_capture):
#   1. CF cross-check  — SumoLogicHostedCollector PhysicalResourceId from CreateCommonResources
#   2. Sumo API search — exact name, then paginated startswith+endswith
#   3. Mismatch prompt — interactive if CF and API disagree
#
# Bucket lookup per region (from CF — authoritative):
#   - Stack params Section5d/6c/8d if explicitly set
#   - Otherwise CommonS3Bucket PhysicalResourceId from CreateCommonResources

# ============================================================
# Instance selection — called at the end of phase_enumerate
# before bucket capture. Skipped when --resume is active.
# ============================================================
_select_instances() {
    # When resuming, INSTANCES_JSON is loaded from the state file — skip selection.
    if _phase_done "enumerate"; then
        return 0
    fi

    echo ""
    local choice
    read -r -p "  Migrate all instances or select specific ones? (all/select) [all]: " choice < /dev/tty
    choice="${choice:-all}"
    if [[ "$choice" == "select" || "$choice" == "s" ]]; then
        MIGRATION_MODE="select"
    else
        MIGRATION_MODE="all"
    fi

    # In select mode, default NEW_STACKSET_NAME if not provided via -n
    if [[ "$MIGRATION_MODE" == "select" && -z "$NEW_STACKSET_NAME" ]]; then
        NEW_STACKSET_NAME="sumologic-awso-${TARGET_VERSION//./}"   # a StackSet name cannot hold dots
        log_info "New StackSet name defaulted to: ${NEW_STACKSET_NAME}"
    fi

    echo ""
    if [[ "$MIGRATION_MODE" == "select" ]]; then
        printf "  %-4s  %-16s  %-14s  %-12s  %s\n" "#" "Account" "Region" "Version" "Include?"
        printf "  %-4s  %-16s  %-14s  %-12s  %s\n" "----" "----------------" "--------------" "------------" "--------"
    else
        printf "  %-4s  %-16s  %-14s  %s\n" "#" "Account" "Region" "Version"
        printf "  %-4s  %-16s  %-14s  %s\n" "----" "----------------" "--------------" "---------"
    fi

    local selected="[]" idx=0 skipped_v3=0 skipped_unsupported=0 skipped_status=0
    while IFS= read -r inst; do
        idx=$(( idx + 1 ))
        local acct region inst_ver inst_ver_minor
        acct=$(     echo "$inst" | jq -r '.account' )
        region=$(   echo "$inst" | jq -r '.region' )
        inst_ver=$( echo "$inst" | jq -r '.version // "unknown"' )

        # Auto-skip already-migrated v3.x instances
        if echo "$inst_ver" | grep -qE '^v3\.'; then
            if [[ "$MIGRATION_MODE" == "select" ]]; then
                printf "  %-4s  %-16s  %-14s  %-12s  %s\n" "$idx" "$acct" "$region" "$inst_ver" "Migrated"
            else
                printf "  %-4s  %-16s  %-14s  %s\n" "$idx" "$acct" "$region" "${inst_ver} (Migrated)"
            fi
            skipped_v3=$(( skipped_v3 + 1 ))
            continue
        fi

        # Only SUCCEEDED stack instances are eligible (both modes) — others show as Unsupported
        local inst_status
        inst_status=$( echo "$inst" | jq -r '.status // "UNKNOWN"' )
        if [[ "$inst_status" != "SUCCEEDED" ]]; then
            if [[ "$MIGRATION_MODE" == "select" ]]; then
                printf "  %-4s  %-16s  %-14s  %-12s  %s\n" "$idx" "$acct" "$region" "$inst_ver" "Unsupported"
            else
                printf "  %-4s  %-16s  %-14s  %s\n" "$idx" "$acct" "$region" "${inst_ver} (Unsupported)"
            fi
            log_warn "  ${acct}/${region}: stack instance status is ${inst_status} (must be SUCCEEDED)."
            skipped_status=$(( skipped_status + 1 ))
            continue
        fi

        # Auto-skip unsupported versions (anything not in v2.12–v2.15, including unknown)
        inst_ver_minor=$( echo "$inst_ver" | sed 's/^v//' | cut -d. -f1-2 )
        if ! _is_supported_awso_version "$inst_ver_minor"; then
            if [[ "$MIGRATION_MODE" == "select" ]]; then
                printf "  %-4s  %-16s  %-14s  %-12s  %s\n" "$idx" "$acct" "$region" "$inst_ver" "Unsupported"
            else
                printf "  %-4s  %-16s  %-14s  %s\n" "$idx" "$acct" "$region" "${inst_ver} (Unsupported)"
            fi
            log_warn "  ${acct}/${region}: version ${inst_ver} is not supported (supported: ${SUPPORTED_AWSO_VERSIONS[*]})."
            skipped_unsupported=$(( skipped_unsupported + 1 ))
            continue
        fi

        if [[ "$MIGRATION_MODE" == "select" ]]; then
            local yn
            read -r -p "  $(printf '%-4s  %-16s  %-14s  %-12s' "$idx" "$acct" "$region" "$inst_ver")  [y/n]: " yn < /dev/tty
            if [[ "$yn" == "y" || "$yn" == "Y" ]]; then
                selected=$( echo "$selected" | jq --argjson i "$inst" '. + [$i]' )
            fi
        else
            printf "  %-4s  %-16s  %-14s  %s\n" "$idx" "$acct" "$region" "$inst_ver"
            selected=$( echo "$selected" | jq --argjson i "$inst" '. + [$i]' )
        fi
    done < <( echo "$INSTANCES_JSON" | jq -c '.[]' )

    [[ "$skipped_v3" -gt 0 ]]           && log_info "Skipped ${skipped_v3} instance(s) already at v3.x."
    [[ "$skipped_unsupported" -gt 0 ]]  && log_warn "Skipped ${skipped_unsupported} instance(s) with unsupported version."
    [[ "$skipped_status" -gt 0 ]]        && log_warn "Skipped ${skipped_status} instance(s) not in SUCCEEDED status."

    local sel_count
    sel_count=$( echo "$selected" | jq 'length' )
    if [[ "$sel_count" -eq 0 ]]; then
        log_info "No instances to migrate. Exiting."
        exit 0
    fi

    INSTANCES_JSON="$selected"
    log_info "${sel_count} instance(s) queued for migration."

    # Prune ACCOUNT_ALIAS_MAP to only accounts that still have selected instances
    local selected_accounts
    selected_accounts=$( echo "$INSTANCES_JSON" | jq '[.[].account] | unique' )
    ACCOUNT_ALIAS_MAP=$( echo "$ACCOUNT_ALIAS_MAP" | jq --argjson keep "$selected_accounts" \
        'to_entries | map(select(.key as $k | $keep | index($k) != null)) | from_entries' )
}

_capture_buckets_for_account() {
    local account="$1"
    local alias
    alias=$( echo "$ACCOUNT_ALIAS_MAP" | jq -r --arg a "$account" '.[$a]' )

    # Assume execution role once for this account — reused across all its regions
    local AKI="" SAK="" ST=""
    if [[ -n "$EXECUTION_ROLE_NAME" ]]; then
        local exec_role_arn="arn:aws:iam::${account}:role/${EXECUTION_ROLE_NAME}"
        local creds
        creds=$( aws_cmd sts assume-role \
            --role-arn "$exec_role_arn" \
            --role-session-name "awso-capture-buckets" \
            --output json 2>/dev/null ) || creds=""
        if [[ -n "$creds" ]]; then
            AKI=$( echo "$creds" | jq -r '.Credentials.AccessKeyId' )
            SAK=$( echo "$creds" | jq -r '.Credentials.SecretAccessKey' )
            ST=$(  echo "$creds" | jq -r '.Credentials.SessionToken' )
        fi
    fi

    # ── Collector ID (once per account) ──────────────────────────────────────
    local cf_collector_id="" api_collector_id="" collector_id=""
    local first_region
    first_region=$( echo "$INSTANCES_JSON" | jq -r \
        --arg a "$account" '.[] | select(.account == $a) | .region' | head -1 )

    if [[ -n "$AKI" && -n "$first_region" ]]; then
        local stack_id
        stack_id=$( aws_cmd cloudformation describe-stack-instance \
            --stack-set-name "$STACKSET_NAME" \
            --stack-instance-account "$account" \
            --stack-instance-region  "$first_region" \
            --region "$HOME_REGION" \
            --output json 2>/dev/null \
            | jq -r '.StackInstance.StackId // ""' )

        if [[ -n "$stack_id" && "$stack_id" != "null" ]]; then
            # Correct alias from deployed stack (base param not visible in ParameterOverrides)
            local stack_alias
            stack_alias=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                aws cloudformation describe-stacks \
                --stack-name "$stack_id" --region "$first_region" --output json 2>/dev/null \
                | jq -r '[.Stacks[0].Parameters[] | select(.ParameterKey == "Section2aAccountAlias")] | .[0].ParameterValue // ""' )
            if [[ -n "$stack_alias" && "$stack_alias" != "null" ]]; then
                log_info "  Account ${account}: alias = '${stack_alias}' (from deployed stack)"
                alias="$stack_alias"
                ACCOUNT_ALIAS_MAP=$( echo "$ACCOUNT_ALIAS_MAP" | jq \
                    --arg a "$account" --arg al "$stack_alias" '.[$a] = $al' )
            else
                log_warn "  Account ${account}: Section2aAccountAlias not found in deployed stack — using account ID as alias"
            fi

            # CF cross-check: SumoLogicHostedCollector PhysicalResourceId
            local nested_stack_id
            nested_stack_id=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                aws cloudformation list-stack-resources \
                --stack-name "$stack_id" --region "$first_region" --output json 2>/dev/null \
                | jq -r '.StackResourceSummaries[] | select(.LogicalResourceId == "CreateCommonResources") | .PhysicalResourceId // ""' )

            if [[ -n "$nested_stack_id" && "$nested_stack_id" != "null" ]]; then
                cf_collector_id=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                    aws cloudformation list-stack-resources \
                    --stack-name "$nested_stack_id" --region "$first_region" --output json 2>/dev/null \
                    | jq -r '.StackResourceSummaries[] | select(.LogicalResourceId == "SumoLogicHostedCollector") | .PhysicalResourceId // "" | split("/")[-1]' )
                [[ "$cf_collector_id" == "null" ]] && cf_collector_id=""
            fi
        fi
    fi

    # Sumo API name search
    local expected_name="aws-observability-${alias}-${account}"
    api_collector_id=$( sumo_get "/api/v1/collectors?name=${expected_name}" \
        | jq -r --arg n "$expected_name" '.collectors[] | select(.name == $n) | .id' 2>/dev/null | head -1 )
    if [[ -z "$api_collector_id" ]]; then
        local _off=0
        while true; do
            local _pg
            _pg=$( sumo_get "/api/v1/collectors?limit=1000&offset=${_off}" )
            api_collector_id=$( echo "$_pg" | jq -r --arg acct "$account" \
                '[.collectors[] | select((.name | startswith("aws-observability")) and (.name | endswith("-" + $acct)))] | .[0].id // ""' )
            [[ -n "$api_collector_id" ]] && break
            local _ret; _ret=$( echo "$_pg" | jq '.collectors | length' )
            [[ "$_ret" -lt 1000 ]] && break
            _off=$(( _off + 1000 ))
        done
    fi

    # Reconcile — prompt on mismatch
    if [[ -n "$cf_collector_id" && -n "$api_collector_id" ]]; then
        if [[ "$cf_collector_id" == "$api_collector_id" ]]; then
            log_info "  Account ${account}: collector ${cf_collector_id} (CF and Sumo API agree ✓)"
            collector_id="$cf_collector_id"
        else
            log_warn "  Collector ID mismatch for account ${account}!"
            log_warn "    CF stack recorded: ${cf_collector_id}"
            log_warn "    Sumo API found:    ${api_collector_id} (${expected_name})"
            log_warn "    The collector found via Sumo API does not match the one created by this CF stack."
            while true; do
                read -r -p "  Options: (1) Use CF collector (${cf_collector_id}), (2) Use Sumo API collector (${api_collector_id}), (3) Enter ID manually, (4) Abort: " _choice < /dev/tty
                case "$_choice" in
                    1) collector_id="$cf_collector_id";  log_info "  Using CF collector: ${collector_id}";       break ;;
                    2) collector_id="$api_collector_id"; log_info "  Using Sumo API collector: ${collector_id}"; break ;;
                    3) while true; do
                           read -r -p "  Enter collector ID: " _manual_id < /dev/tty
                           if [[ "$_manual_id" =~ ^[0-9]+$ ]]; then
                               collector_id="$_manual_id"
                               log_info "  Using manually provided collector ID: ${collector_id}"; break
                           else
                               log_warn "  Invalid — must be numeric. Try again."
                           fi
                       done; break ;;
                    4) log_error "Migration aborted by user."; exit 1 ;;
                    *) log_warn "  Enter 1, 2, 3, or 4." ;;
                esac
            done
        fi
    elif [[ -n "$cf_collector_id" ]]; then
        collector_id="$cf_collector_id"
        log_info "  Account ${account}: collector ${collector_id} (CF cross-check; no Sumo API match)"
    elif [[ -n "$api_collector_id" ]]; then
        collector_id="$api_collector_id"
        log_info "  Account ${account}: collector ${collector_id} (Sumo API; CF cross-check skipped)"
    fi

    if [[ -z "$collector_id" ]]; then
        log_warn "  Could not find Sumo collector for account ${account} — buckets will be empty for all regions."
    fi

    # Fetch sources once (used for region-level bucket matching below)
    local sources_json=""
    [[ -n "$collector_id" ]] && sources_json=$( sumo_get "/api/v1/collectors/${collector_id}/sources" )

    # ── Bucket names per region (each region has its own CreateCommonResources) ──
    local regions_for_account
    regions_for_account=$( echo "$INSTANCES_JSON" | jq -r \
        --arg a "$account" '.[] | select(.account == $a) | .region' )

    while IFS= read -r region; do
        log_info "  Account ${account} / ${region}: capturing buckets..."
        local bucket_alb="" bucket_ct="" bucket_elb=""
        local alb_on="Yes" ct_on="Yes" elb_on="Yes"   # default: assume enabled until CF says otherwise

        if [[ -n "$AKI" ]]; then
            local r_stack_id
            r_stack_id=$( aws_cmd cloudformation describe-stack-instance \
                --stack-set-name "$STACKSET_NAME" \
                --stack-instance-account "$account" \
                --stack-instance-region  "$region" \
                --region "$HOME_REGION" \
                --output json 2>/dev/null \
                | jq -r '.StackInstance.StackId // ""' )

            if [[ -n "$r_stack_id" && "$r_stack_id" != "null" ]]; then
                # Try explicit stack parameters first
                local r_params
                r_params=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                    aws cloudformation describe-stacks \
                    --stack-name "$r_stack_id" --region "$region" --output json 2>/dev/null \
                    | jq -c '.Stacks[0].Parameters // []' )

                bucket_alb=$( echo "$r_params" | jq -r '[.[] | select(.ParameterKey == "Section5dALBS3LogsBucketName")] | .[0].ParameterValue // ""' )
                bucket_ct=$(  echo "$r_params" | jq -r '[.[] | select(.ParameterKey == "Section6cCloudTrailLogsBucketName")] | .[0].ParameterValue // ""' )
                bucket_elb=$( echo "$r_params" | jq -r '[.[] | select(.ParameterKey == "Section9dELBS3LogsBucketName")] | .[0].ParameterValue // ""' )

                # Read v2.x source creation flags (v2.x uses Section9b for ELB).
                # Overwrite the outer defaults with actual CF values.
                alb_on=$( echo "$r_params" | jq -r '([.[] | select(.ParameterKey == "Section5bALBCreateLogSource")]          | .[0].ParameterValue // "Yes")' )
                ct_on=$(  echo "$r_params" | jq -r '([.[] | select(.ParameterKey == "Section6aCreateCloudTrailLogSource")]   | .[0].ParameterValue // "Yes")' )
                elb_on=$( echo "$r_params" | jq -r '([.[] | select(.ParameterKey == "Section9bELBCreateLogSource")]          | .[0].ParameterValue // "Yes")' )

                # If bucket params are empty, read CommonS3Bucket from CreateCommonResources —
                # but only for enabled source types; disabled types never need a bucket.
                if [[ ( "$alb_on" == "Yes" && -z "$bucket_alb" ) || ( "$ct_on" == "Yes" && -z "$bucket_ct" ) || ( "$elb_on" == "Yes" && -z "$bucket_elb" ) ]]; then
                    local r_nested
                    r_nested=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                        aws cloudformation list-stack-resources \
                        --stack-name "$r_stack_id" --region "$region" --output json 2>/dev/null \
                        | jq -r '.StackResourceSummaries[] | select(.LogicalResourceId == "CreateCommonResources") | .PhysicalResourceId // ""' )

                    if [[ -n "$r_nested" && "$r_nested" != "null" ]]; then
                        local common_bucket
                        common_bucket=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                            aws cloudformation list-stack-resources \
                            --stack-name "$r_nested" --region "$region" --output json 2>/dev/null \
                            | jq -r '.StackResourceSummaries[] | select(.LogicalResourceId == "CommonS3Bucket") | .PhysicalResourceId // ""' )
                        [[ "$common_bucket" == "null" ]] && common_bucket=""
                        [[ "$alb_on" == "Yes" && -z "$bucket_alb" ]] && bucket_alb="$common_bucket"
                        [[ "$ct_on"  == "Yes" && -z "$bucket_ct"  ]] && bucket_ct="$common_bucket"
                        [[ "$elb_on" == "Yes" && -z "$bucket_elb" ]] && bucket_elb="$common_bucket"
                    fi
                fi

                # Blank out buckets for disabled source types (in case the CF param was set
                # but the source was never enabled, or the explicit param was non-empty).
                [[ "$alb_on" != "Yes" ]] && bucket_alb=""
                [[ "$ct_on"  != "Yes" ]] && bucket_ct=""
                [[ "$elb_on" != "Yes" ]] && bucket_elb=""
            fi
        fi

        # Fall back to Sumo source matching by region suffix if CF lookup gave nothing.
        # Each bucket is looked up independently, guarded by its source creation flag.
        if [[ -n "$sources_json" ]]; then
            [[ -z "$bucket_alb" && "$alb_on" == "Yes" ]] && \
                bucket_alb=$( echo "$sources_json" | jq -r --arg r "$region" \
                    '[.sources[] | select(.name | (startswith("alb-logs") and (contains($r) or (endswith("alb-logs")))))
                    | .thirdPartyRef.resources[0].path.bucketName // ""][0] // ""' )
            [[ -z "$bucket_ct" && "$ct_on" == "Yes" ]] && \
                bucket_ct=$( echo "$sources_json" | jq -r --arg r "$region" \
                    '[.sources[] | select(.name | (startswith("cloudtrail-logs") and (contains($r) or (endswith("cloudtrail-logs")))))
                    | .thirdPartyRef.resources[0].path.bucketName // ""][0] // ""' )
            [[ -z "$bucket_elb" && "$elb_on" == "Yes" ]] && \
                bucket_elb=$( echo "$sources_json" | jq -r --arg r "$region" \
                    '[.sources[] | select(.name | (startswith("classic-lb-logs") and (contains($r) or (endswith("classic-lb-logs")))))
                    | .thirdPartyRef.resources[0].path.bucketName // ""][0] // ""' )
        fi

        log_info "    ALB bucket:        ${bucket_alb:-<empty>}"
        log_info "    CloudTrail bucket: ${bucket_ct:-<empty>}"
        log_info "    ELB bucket:        ${bucket_elb:-<empty>}"

        local key="${account}/${region}"
        ACCOUNT_BUCKET_MAP=$( echo "$ACCOUNT_BUCKET_MAP" | jq \
            --arg k   "$key" \
            --arg alb "$bucket_alb" \
            --arg ct  "$bucket_ct" \
            --arg elb "$bucket_elb" \
            '.[$k] = {"alb": $alb, "cloudtrail": $ct, "elb": $elb}' )
    done <<< "$regions_for_account"
}

# Poll a StackSet operation until SUCCEEDED/FAILED/STOPPED/TIMEOUT.
# Prints final status to stdout. Returns 0 on SUCCEEDED, 1 otherwise.
wait_for_stackset_operation() {
    local stackset_name="$1" operation_id="$2" timeout_secs="$3"
    local elapsed=0
    log_info "Waiting for StackSet operation ${operation_id} (timeout ${timeout_secs}s)..." >&2
    while [[ $elapsed -lt $timeout_secs ]]; do
        local status
        status=$( aws_cmd cloudformation describe-stack-set-operation \
            --stack-set-name "$stackset_name" \
            --operation-id "$operation_id" \
            --region "$HOME_REGION" \
            --output json \
            | jq -r '.StackSetOperation.Status' )
        case "$status" in
            SUCCEEDED) log_info "  Operation ${operation_id}: SUCCEEDED" >&2; echo "$status"; return 0 ;;
            FAILED|STOPPED)
                log_error "  Operation ${operation_id}: ${status}" >&2
                # Print per-instance results for diagnostics
                aws_cmd cloudformation list-stack-set-operation-results \
                    --stack-set-name "$stackset_name" \
                    --operation-id "$operation_id" \
                    --region "$HOME_REGION" \
                    --output json 2>/dev/null \
                | jq -r '.Summaries[] | select(.Status != "SUCCEEDED") | "  \(.Account)/\(.Region): \(.Status) \(.StatusReason // "")"' \
                | while IFS= read -r line; do log_warn "$line" >&2; done || true
                echo "$status"; return 1 ;;
        esac
        sleep $POLL_INTERVAL
        elapsed=$(( elapsed + POLL_INTERVAL ))
        log_info "  ... ${elapsed}s elapsed, status: ${status}" >&2
    done
    log_error "  Operation ${operation_id} timed out after ${timeout_secs}s" >&2
    echo "TIMEOUT"; return 1
}

# ============================================================
# State File (JSON) — for --resume support
# ============================================================

_phase_done() {
    local phase="$1"
    for p in "${PHASES_COMPLETED[@]:-}"; do
        [[ "$p" == "$phase" ]] && return 0
    done
    return 1
}

# Ordered list of all phases — used by --from-phase to know what to clear
PHASE_ORDER=(
    validate
    enumerate
    map_params
    confirm
    update_rod
    delete_instances
    fer_cleanup
    metric_rules
    create_stackset
    rolling_migrate
    create_instances
    verify
    patch_role_arns
    verify_sources
)

_mark_phase_done() {
    local phase="$1"
    _phase_done "$phase" && return 0
    PHASES_COMPLETED+=("$phase")
    _save_state
}

# Remove FROM_PHASE and all subsequent phases from PHASES_COMPLETED.
# This lets the user force a re-run from any point without editing the state file.
_reset_from_phase() {
    local target="$1"
    local found=false
    local new_completed=()
    for phase in "${PHASE_ORDER[@]}"; do
        [[ "$phase" == "$target" ]] && found=true
        if [[ "$found" == false ]]; then
            _phase_done "$phase" && new_completed+=("$phase")
        fi
    done
    if [[ "$found" == false ]]; then
        log_error "Unknown phase name '${target}'. Valid phases: ${PHASE_ORDER[*]}"
        exit 1
    fi
    PHASES_COMPLETED=("${new_completed[@]}")
    log_info "Reset: will re-run from '${target}' onwards. Completed so far: ${PHASES_COMPLETED[*]:-<none>}"
    _save_state
}

_save_state() {
    [[ -z "$STATE_FILE" ]] && return 0
    local phases_json instances_json
    phases_json=$( printf '%s\n' "${PHASES_COMPLETED[@]:-}" | jq -R . | jq -s . )
    local failed_json
    failed_json=$( printf '%s\n' "${FAILED_INSTANCES[@]:-}" | jq -R . | jq -s . )
    local stale_json="[]"
    if [[ ${#VERIFY_ROLE_STALE[@]} -gt 0 ]]; then
        stale_json=$( printf '%s\n' "${VERIFY_ROLE_STALE[@]}" | jq -R . | jq -s . )
    fi
    jq -n \
        --arg     stackset_name     "$STACKSET_NAME" \
        --arg     new_stackset_name "$NEW_STACKSET_NAME" \
        --arg     migration_mode    "$MIGRATION_MODE" \
        --arg     awso_version      "$AWSO_VERSION" \
        --arg     home_region       "$HOME_REGION" \
        --argjson instances         "$INSTANCES_JSON" \
        --argjson v300_base_params  "$V300_BASE_PARAMS" \
        --argjson account_alias     "$ACCOUNT_ALIAS_MAP" \
        --argjson account_buckets   "$ACCOUNT_BUCKET_MAP" \
        --argjson phases_done       "$phases_json" \
        --argjson failed            "$failed_json" \
        --arg     admin_role_arn    "$ADMIN_ROLE_ARN" \
        --arg     exec_role         "$EXECUTION_ROLE_NAME" \
        --argjson progress          "$INSTANCE_PROGRESS" \
        --argjson timing            "$INSTANCE_TIMING" \
        --argjson verify_stale      "$stale_json" \
        --argjson verify_ok         "$VERIFY_ROLE_OK" \
        --argjson verify_warn       "$VERIFY_WARNINGS" \
        '{
            stackset_name: $stackset_name,
            new_stackset_name: $new_stackset_name,
            migration_mode: $migration_mode,
            awso_version: $awso_version,
            home_region: $home_region,
            instances: $instances,
            v300_base_params: $v300_base_params,
            account_alias_map: $account_alias,
            account_bucket_map: $account_buckets,
            phases_completed: $phases_done,
            failed_instances: $failed,
            admin_role_arn: $admin_role_arn,
            execution_role_name: $exec_role,
            instance_progress: $progress,
            instance_timing: $timing,
            verify_results: {role_ok: $verify_ok, warnings: $verify_warn, stale: $verify_stale}
        }' > "$STATE_FILE"
    log_info "State saved to ${STATE_FILE}"
}

_load_state() {
    [[ -z "$STATE_FILE" || ! -f "$STATE_FILE" ]] && return 0
    log_info "Loading state from ${STATE_FILE}"

    local s
    s=$( cat "$STATE_FILE" ) || { log_error "Cannot read state file: ${STATE_FILE}"; exit 1; }

    # Validate JSON before parsing
    if ! echo "$s" | jq . > /dev/null 2>&1; then
        log_error "State file is not valid JSON: ${STATE_FILE}"
        log_error "It may have been corrupted. Check it with: jq . ${STATE_FILE}"
        exit 1
    fi

    local _field
    _field="stackset_name";     STACKSET_NAME=$(      echo "$s" | jq -r ".$_field // empty" ) \
        || { log_error "Failed to parse .$_field from state file"; exit 1; }
    _field="instances";         INSTANCES_JSON=$(     echo "$s" | jq -c ".$_field // []" ) \
        || { log_error "Failed to parse .$_field from state file"; exit 1; }
    _field="v300_base_params";  V300_BASE_PARAMS=$(   echo "$s" | jq -c ".$_field // []" ) \
        || { log_error "Failed to parse .$_field from state file"; exit 1; }
    _field="account_alias_map"; ACCOUNT_ALIAS_MAP=$(  echo "$s" | jq -c ".$_field // {}" ) \
        || { log_error "Failed to parse .$_field from state file"; exit 1; }
    _field="account_bucket_map"; ACCOUNT_BUCKET_MAP=$( echo "$s" | jq -c ".$_field // {}" ) \
        || { log_error "Failed to parse .$_field from state file"; exit 1; }
    _field="instance_progress"; INSTANCE_PROGRESS=$( echo "$s" | jq -c ".$_field // {}" ) \
        || { log_error "Failed to parse .$_field from state file"; exit 1; }
    _field="instance_timing";   INSTANCE_TIMING=$(   echo "$s" | jq -c ".$_field // {}" ) \
        || { log_error "Failed to parse .$_field from state file"; exit 1; }
    VERIFY_ROLE_OK=$(   echo "$s" | jq -r '.verify_results.role_ok  // 0' )
    VERIFY_WARNINGS=$(  echo "$s" | jq -r '.verify_results.warnings // 0' )
    VERIFY_ROLE_STALE=()
    local _stale
    while IFS= read -r _stale; do
        [[ -n "$_stale" ]] && VERIFY_ROLE_STALE+=("$_stale")
    done < <( echo "$s" | jq -r '.verify_results.stale[]? // empty' )

    # Command-line flags (-r, -n, --admin-role-arn, --execution-role) take precedence;
    # only load from state when the flag was not explicitly provided.
    [[ -z "$HOME_REGION"         ]] && HOME_REGION=$(         echo "$s" | jq -r '.home_region // ""' )
    [[ -z "$AWSO_VERSION"      ]] && AWSO_VERSION=$(      echo "$s" | jq -r '.awso_version // .source_version // ""' )
    [[ -z "$NEW_STACKSET_NAME"   ]] && NEW_STACKSET_NAME=$(   echo "$s" | jq -r '.new_stackset_name // ""' )
    MIGRATION_MODE=$(  echo "$s" | jq -r '.migration_mode // "all"' )
    [[ -z "$ADMIN_ROLE_ARN"      ]] && ADMIN_ROLE_ARN=$(      echo "$s" | jq -r '.admin_role_arn // ""' )
    [[ -z "$EXECUTION_ROLE_NAME" ]] && EXECUTION_ROLE_NAME=$( echo "$s" | jq -r '.execution_role_name // ""' )

    local _p _f
    _p=$( echo "$s" | jq -r 'if .phases_completed then .phases_completed | join(" ") else "" end' ) \
        || { log_error "Failed to parse .phases_completed from state file"; exit 1; }
    _f=$( echo "$s" | jq -r 'if .failed_instances  then .failed_instances  | join(" ") else "" end' ) \
        || { log_error "Failed to parse .failed_instances from state file"; exit 1; }
    PHASES_COMPLETED=(); [[ -n "$_p" ]] && read -ra PHASES_COMPLETED <<< "$_p"
    FAILED_INSTANCES=(); [[ -n "$_f" ]] && read -ra FAILED_INSTANCES <<< "$_f"

    log_info "Resumed at phases: ${PHASES_COMPLETED[*]:-<none>}"
}

# ============================================================
# Parameter Mapping (v2.x StackSet base params → v3)
# ============================================================
map_params_v215() {
    local v2_params="$1"
    echo "$v2_params" | jq \
        --arg install_apps          "$INSTALL_APPS" \
        --arg install_apps_explicit "$INSTALL_APPS_EXPLICIT" \
        --arg access_id             "$ACCESS_ID" \
        --arg access_key            "$ACCESS_KEY" \
        '
        # Remove Section10 (not in v3)
        [ .[] | select(
            .ParameterKey != "Section10aAppInstallLocation" and
            .ParameterKey != "Section10bShare"
        )] |

        # Rename keys
        [ .[] | .ParameterKey = (
            if   .ParameterKey == "Section7aLambdaCreateCloudWatchLogsSourceOptions" then "Section7aCreateCloudWatchLogsSourceOptions"
            elif .ParameterKey == "Section7bLambdaCloudWatchLogsSourceUrl"           then "Section7bCloudWatchLogsSourceUrl"
            elif .ParameterKey == "Section9aAutoEnableS3LogsELBResourcesOptions"     then "Section8aAutoEnableS3LogsELBResourcesOptions"
            elif .ParameterKey == "Section9bELBCreateLogSource"                      then "Section8bELBCreateLogSource"
            elif .ParameterKey == "Section9cELBLogsSourceUrl"                        then "Section8cELBLogsSourceUrl"
            elif .ParameterKey == "Section9dELBS3LogsBucketName"                     then "Section8dELBS3LogsBucketName"
            elif .ParameterKey == "Section9eELBS3BucketPathExpression"               then "Section8eELBS3BucketPathExpression"
            else .ParameterKey
            end
        )] |

        # Override values
        [ .[] | .ParameterValue = (
            if   .ParameterKey == "Section1eSumoLogicResourceRemoveOnDeleteStack" then "false"
            elif .ParameterKey == "Section1bSumoLogicAccessID"                    then $access_id
            elif .ParameterKey == "Section1cSumoLogicAccessKey"                   then $access_key
            elif .ParameterKey == "Section3aInstallObservabilityApps"             then (if $install_apps_explicit == "true" then $install_apps else .ParameterValue end)
            elif .ParameterKey == "Section4cCloudWatchExistingSourceAPIUrl"       then ""
            elif .ParameterKey == "Section5cALBLogsSourceUrl"                     then ""
            elif .ParameterKey == "Section5dALBS3LogsBucketName"                  then ""
            elif .ParameterKey == "Section6bCloudTrailLogsSourceUrl"              then ""
            elif .ParameterKey == "Section6cCloudTrailLogsBucketName"             then ""
            elif .ParameterKey == "Section7bCloudWatchLogsSourceUrl"              then ""
            elif .ParameterKey == "Section8cELBLogsSourceUrl"                     then ""
            elif .ParameterKey == "Section8dELBS3LogsBucketName"                  then ""
            else .ParameterValue
            end
        )]
        '
}

# v2.12–v2.14 have identical parameter names to v2.15 — delegate to the same mapper.
# Add version-specific logic here if a future version requires different handling.
map_params_v214() { map_params_v215 "$1"; }
map_params_v213() { map_params_v215 "$1"; }
map_params_v212() { map_params_v215 "$1"; }

_is_supported_awso_version() {
    local ver="$1"
    local v
    for v in "${SUPPORTED_AWSO_VERSIONS[@]}"; do
        [[ "$ver" == "$v" ]] && return 0
    done
    return 1
}

_assert_supported_awso_version() {
    local ver="$1"
    if ! _is_supported_awso_version "$ver"; then
        log_error "AWSO version v${ver} is not supported for migration."
        log_error "Supported versions: ${SUPPORTED_AWSO_VERSIONS[*]} → ${TARGET_VERSION}"
        log_error "Use -v to specify a supported version, or contact Sumo Logic support."
        exit 1
    fi
}

# ============================================================
# Phase 0 — Validate
# ============================================================
phase_validate() {
    log_phase "Phase 0: Validate"

    # Sumo Logic credentials — /api/v1/account/status returns account info (no .id field);
    # treat any response with .accountActivated present as a successful auth check.
    local identity
    identity=$( sumo_get "/api/v1/account/status" )
    if echo "$identity" | jq -e '.accountActivated' > /dev/null 2>&1; then
        log_info "Sumo Logic credentials valid. Plan: $( echo "$identity" | jq -r '.planType // "unknown"' ), Activated: $( echo "$identity" | jq -r '.accountActivated' )"
    else
        log_error "Sumo Logic credential check failed: $identity"
        exit 1
    fi

    # AWS caller identity
    local aws_id
    aws_id=$( aws_cmd sts get-caller-identity --output json )
    MGMT_ACCOUNT_ID=$( echo "$aws_id" | jq -r '.Account' )
    log_info "AWS management account: ${MGMT_ACCOUNT_ID} ($( echo "$aws_id" | jq -r '.Arn' ))"

    # StackSet must exist for all phases — we update it rather than delete+recreate.
    if true; then
        local ss_detail
        ss_detail=$( aws_cmd cloudformation describe-stack-set \
            --stack-set-name "$STACKSET_NAME" \
            --region "$HOME_REGION" \
            --output json 2>&1 ) || {
            log_error "StackSet '${STACKSET_NAME}' not found or not accessible."
            exit 1
        }
        log_info "StackSet '${STACKSET_NAME}' found."

        # Auto-detect admin/execution roles if not provided
        if [[ -z "$ADMIN_ROLE_ARN" ]]; then
            ADMIN_ROLE_ARN=$( echo "$ss_detail" | jq -r '.StackSet.AdministrationRoleARN // ""' )
            log_info "Admin role ARN (auto-detected): ${ADMIN_ROLE_ARN:-<none>}"
        fi
        if [[ -z "$EXECUTION_ROLE_NAME" ]]; then
            EXECUTION_ROLE_NAME=$( echo "$ss_detail" | jq -r '.StackSet.ExecutionRoleName // "AWSControlTowerExecution"' )
            log_info "Execution role name (auto-detected): ${EXECUTION_ROLE_NAME}"
        fi

        # If user specified -v, validate it now; per-instance version detection runs in Phase 1.
        if [[ -n "$AWSO_VERSION" ]]; then
            log_info "AWSO version: v${AWSO_VERSION} (user-specified)"
            _assert_supported_awso_version "$AWSO_VERSION"
        fi

        # No running operations
        local running
        running=$( aws_cmd cloudformation list-stack-set-operations \
            --stack-set-name "$STACKSET_NAME" \
            --region "$HOME_REGION" \
            --output json \
            | jq -r '.Summaries[] | select(.Status == "RUNNING") | .OperationId' )
        if [[ -n "$running" ]]; then
            log_error "StackSet has a running operation: ${running}"
            log_error "Wait for it to complete before migrating."
            exit 1
        fi
        log_info "No running StackSet operations."
    else
        log_info "Old StackSet already deleted — skipping StackSet existence checks."
        # Ensure execution role still has a value (needed by phase 11)
        [[ -z "$EXECUTION_ROLE_NAME" ]] && EXECUTION_ROLE_NAME="AWSControlTowerExecution"
    fi

    _mark_phase_done "validate"
}

# ============================================================
# Phase 1 — Enumerate Instances
# ============================================================
phase_enumerate() {
    log_phase "Phase 1: Enumerate Stack Instances"

    if _phase_done "enumerate"; then
        log_skip "enumerate" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    local raw_instances="[]"
    local next_token=""
    while true; do
        local args=( cloudformation list-stack-instances
            --stack-set-name "$STACKSET_NAME"
            --region "$HOME_REGION"
            --output json )
        [[ -n "$next_token" ]] && args+=( --next-token "$next_token" )
        local page
        page=$( aws_cmd "${args[@]}" )
        raw_instances=$( echo "$raw_instances $( echo "$page" | jq '.Summaries' )" | jq -s 'add' )
        next_token=$( echo "$page" | jq -r '.NextToken // ""' )
        [[ -z "$next_token" ]] && break
    done

    local count
    count=$( echo "$raw_instances" | jq 'length' )
    log_info "Found ${count} stack instance(s)."
    if [[ "$count" -eq 0 ]]; then
        log_error "No instances found in StackSet '${STACKSET_NAME}'. Nothing to migrate."
        exit 1
    fi

    # Build INSTANCES_JSON and ACCOUNT_ALIAS_MAP
    # For each instance, try to get Section2aAccountAlias from its override params
    INSTANCES_JSON="[]"
    ACCOUNT_ALIAS_MAP="{}"

    log_info "Detecting version for each instance..."
    while IFS= read -r inst; do
        local account region alias stack_id inst_version
        account=$( echo "$inst" | jq -r '.Account' )
        region=$(  echo "$inst" | jq -r '.Region' )
        stack_id=$( echo "$inst" | jq -r '.StackId // ""' )
        local inst_status
        inst_status=$( echo "$inst" | jq -r '.StackInstanceStatus.DetailedStatus // "UNKNOWN"' )

        # Alias placeholder — will be resolved authoritatively from describe-stacks
        # in _capture_buckets_for_account (ParameterOverrides is unreliable when
        # Section2aAccountAlias is a StackSet base parameter, not an instance override).
        alias="$account"

        # Detect instance template version via get-template.
        # Try with management-account credentials first; if that returns nothing (cross-account
        # stack the management account cannot read directly), retry by assuming the execution role
        # in the member account.
        inst_version="unknown"
        if [[ -n "$stack_id" ]]; then
            local tpl_json tpl_body tpl_desc
            tpl_json=$( aws_cmd cloudformation get-template \
                --stack-name "$stack_id" \
                --region "$region" \
                --output json 2>/dev/null ) || true
            tpl_body=$( echo "$tpl_json" | jq -r '.TemplateBody // ""' )

            if [[ -z "$tpl_body" && -n "$EXECUTION_ROLE_NAME" ]]; then
                local exec_role_arn="arn:aws:iam::${account}:role/${EXECUTION_ROLE_NAME}"
                tpl_json=$( aws_cmd_as_role "$exec_role_arn" "" cloudformation get-template \
                    --stack-name "$stack_id" \
                    --region "$region" \
                    --output json 2>/dev/null ) || true
                tpl_body=$( echo "$tpl_json" | jq -r '.TemplateBody // ""' )
            fi

            if [[ -n "$tpl_body" ]]; then
                tpl_desc=$( echo "$tpl_body" | grep -m1 -E '^[[:space:]]*"?Description"?:' \
                    | sed 's/^[[:space:]]*"*Description"*:[[:space:]]*//' | tr -d '",' )
                inst_version=$( echo "$tpl_desc" | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1 ) || true
                inst_version="${inst_version:-unknown}"
            fi
        fi
        log_info "  ${account}/${region}: ${inst_version}"

        # Set AWSO_VERSION from first supported v2.x instance (unless already set via -v)
        if [[ -z "$AWSO_VERSION" ]] && echo "$inst_version" | grep -qE '^v2\.'; then
            local candidate
            candidate=$( echo "$inst_version" | sed 's/^v//' | cut -d. -f1-2 )
            if _is_supported_awso_version "$candidate"; then
                AWSO_VERSION="$candidate"
                log_info "AWSO version set from instance ${account}/${region}: v${AWSO_VERSION}"
            fi
        fi

        INSTANCES_JSON=$( echo "$INSTANCES_JSON" | jq \
            --arg a "$account" --arg r "$region" --arg al "$alias" --arg v "$inst_version" --arg st "$inst_status" \
            '. + [{"account": $a, "region": $r, "alias": $al, "version": $v, "status": $st}]' )

        # Last alias per account wins (consistent across regions)
        ACCOUNT_ALIAS_MAP=$( echo "$ACCOUNT_ALIAS_MAP" | jq \
            --arg a "$account" --arg al "$alias" \
            '.[$a] = $al' )
    done < <( echo "$raw_instances" | jq -c '.[]' )

    local unique_accounts unique_regions
    unique_accounts=$( echo "$INSTANCES_JSON" | jq -r '[.[].account] | unique | length' )
    unique_regions=$(  echo "$INSTANCES_JSON" | jq -r '[.[].region]  | unique | length' )
    log_info "Accounts: ${unique_accounts}, Regions: ${unique_regions}"

    # Prompt user to migrate all instances or select a subset
    # (exits here if all instances are Migrated/Unsupported)
    _select_instances

    # AWSO_VERSION fallback — only reached when there are v2.x instances to migrate
    if [[ -z "$AWSO_VERSION" ]]; then
        AWSO_VERSION="unknown"
        log_warn "Could not detect AWSO version from any selected instance — v2.15 parameter mapping will be used. Specify -v 2.15 (or 2.12/2.13/2.14) to suppress this warning."
    fi

    # Recalculate counts after potential selection filter
    unique_accounts=$( echo "$INSTANCES_JSON" | jq -r '[.[].account] | unique | length' )
    unique_regions=$(  echo "$INSTANCES_JSON" | jq -r '[.[].region]  | unique | length' )

    # Capture bucket names per account from Sumo sources
    log_info "Capturing S3 bucket names from Sumo sources (one collector per account)..."
    local unique_acct_list
    unique_acct_list=$( echo "$INSTANCES_JSON" | jq -r '[.[].account] | unique | .[]' )
    while IFS= read -r acct; do
        _capture_buckets_for_account "$acct"
    done <<< "$unique_acct_list"

    _mark_phase_done "enumerate"
}

# ============================================================
# Phase 2 — Map Parameters
# ============================================================
phase_map_params() {
    log_phase "Phase 2: Map Parameters v${AWSO_VERSION:-unknown} → ${TARGET_VERSION}"

    if _phase_done "map_params"; then
        log_skip "map_params" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    # Get StackSet base parameters
    local raw_params
    raw_params=$( aws_cmd cloudformation describe-stack-set \
        --stack-set-name "$STACKSET_NAME" \
        --region "$HOME_REGION" \
        --output json \
        | jq '.StackSet.Parameters' )

    case "$AWSO_VERSION" in
        2.15)    V300_BASE_PARAMS=$( map_params_v215 "$raw_params" ) ;;
        2.14)    V300_BASE_PARAMS=$( map_params_v214 "$raw_params" ) ;;
        2.13)    V300_BASE_PARAMS=$( map_params_v213 "$raw_params" ) ;;
        2.12)    V300_BASE_PARAMS=$( map_params_v212 "$raw_params" ) ;;
        unknown) V300_BASE_PARAMS=$( map_params_v215 "$raw_params" )
                 log_warn "AWSO version unknown — using v2.15 parameter mapping." ;;
        *)       log_error "Unsupported AWSO version: ${AWSO_VERSION}"; exit 1 ;;
    esac

    # Sync INSTALL_APPS from the mapped value so Phases 6/7 gates reflect
    # the effective setting (v2.x original unless --install-apps was explicit).
    INSTALL_APPS=$( echo "$V300_BASE_PARAMS" | jq -r \
        '(map(select(.ParameterKey == "Section3aInstallObservabilityApps")) | .[0].ParameterValue // "No")' )

    log_info "Mapped parameters:"
    echo "$V300_BASE_PARAMS" | jq -r '.[] | "  \(.ParameterKey) = \(if .ParameterKey | test("AccessKey|AccessID") then "***" else .ParameterValue end)"' \
        | while IFS= read -r line; do log_info "$line"; done

    _mark_phase_done "map_params"
}

# Print a per-account table: account | alias | ALB bucket | CloudTrail bucket | ELB bucket
_print_per_account_overrides() {
    printf "    %-14s  %-12s  %-20s  %-40s  %-40s  %-30s\n" \
        "Account" "Region" "Alias" "Section5d (ALB bucket)" "Section6c (CloudTrail bucket)" "Section8d (ELB bucket)"
    printf "    %-14s  %-12s  %-20s  %-40s  %-40s  %-30s\n" \
        "--------------" "------------" "--------------------" \
        "----------------------------------------" \
        "----------------------------------------" \
        "------------------------------"
    while IFS= read -r inst; do
        local account region alias bucket_alb bucket_ct bucket_elb key
        account=$( echo "$inst" | jq -r '.account' )
        region=$(  echo "$inst" | jq -r '.region' )
        key="${account}/${region}"
        alias=$(      echo "$ACCOUNT_ALIAS_MAP"  | jq -r --arg a "$account" '.[$a] // "<none>"' )
        bucket_alb=$( echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].alb        // "<empty>"' )
        bucket_ct=$(  echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].cloudtrail // "<empty>"' )
        bucket_elb=$( echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].elb        // "<empty>"' )
        printf "    %-14s  %-12s  %-20s  %-40s  %-40s  %-30s\n" \
            "$account" "$region" "$alias" "$bucket_alb" "$bucket_ct" "$bucket_elb"
    done < <( echo "$INSTANCES_JSON" | jq -c '.[]' )
}

# ============================================================
# Phase 3 — Confirm
# ============================================================
phase_confirm() {
    log_phase "Phase 3: Confirm"

    if _phase_done "confirm"; then
        log_skip "confirm" "already confirmed in a previous run — not asking again"
        return 0
    fi

    # Shared base params — exclude per-account fields (bucket names + alias) which are shown per-account below
    local _per_account_keys='["Section2aAccountAlias","Section5dALBS3LogsBucketName","Section6cCloudTrailLogsBucketName","Section8dELBS3LogsBucketName"]'
    local _shared_params
    _shared_params=$( echo "$V300_BASE_PARAMS" | jq --argjson skip "$_per_account_keys" \
        '[.[] | select(.ParameterKey as $k | $skip | index($k) == null)]' )

    if [[ "$DRY_RUN" == true ]]; then
        log_warn "DRY RUN — the following would be migrated:"
        echo ""
        echo "$INSTANCES_JSON" | jq -r '.[] | "  \(.account) / \(.region)  (alias: \(.alias))"'
        echo ""
        log_warn "Shared base parameters (all accounts):"
        echo "$_shared_params" | jq -r '.[] | "  \(.ParameterKey) = \(if .ParameterKey | test("AccessKey|AccessID") then "***" else .ParameterValue end)"'
        echo ""
        log_warn "Per-account parameter overrides:"
        _print_per_account_overrides
        echo ""
        log_warn "Dry run complete. No changes made."
        exit 0
    fi

    echo ""
    echo -e "${YELLOW}════ MIGRATION SUMMARY ════${NC}"
    echo ""
    if [[ -n "$NEW_STACKSET_NAME" ]]; then
        echo "  Mode           : ${MIGRATION_MODE} (create new StackSet)"
        echo "  Old StackSet   : ${STACKSET_NAME}"
        echo "  New StackSet   : ${NEW_STACKSET_NAME}"
    else
        echo "  Mode           : all (update existing StackSet in-place)"
        echo "  StackSet       : ${STACKSET_NAME}"
    fi
    echo "  AWSO version   : v${AWSO_VERSION:-unknown}"
    echo "  Target version : ${TARGET_VERSION}"
    echo ""
    echo "  Instances to migrate:"
    echo "$INSTANCES_JSON" | jq -r '.[] | "    \(.account) / \(.region)  (alias: \(.alias))"'
    echo ""
    echo "  Shared base parameters (same for all accounts):"
    echo "$_shared_params" | jq -r '.[] | "    \(.ParameterKey) = \(if .ParameterKey | test("AccessKey|AccessID") then "***" else .ParameterValue end)"'
    echo ""
    echo "  Per-account parameter overrides (alias + S3 buckets captured from Sumo sources):"
    _print_per_account_overrides
    echo ""
    if [[ -n "$NEW_STACKSET_NAME" ]]; then
        echo -e "${RED}WARNING: Instances will be DELETED from '${STACKSET_NAME}' and recreated in new StackSet '${NEW_STACKSET_NAME}'.${NC}"
    else
        echo -e "${RED}WARNING: This will DELETE all stack instances, update the StackSet to ${TARGET_VERSION}, then recreate.${NC}"
    fi
    echo ""
    read -r -p "Type 'yes' to proceed: " confirm
    if [[ "$confirm" != "yes" ]]; then
        log_warn "Aborted by user."
        exit 0
    fi

    _mark_phase_done "confirm"
}

# ============================================================
# Phase 4 — Update RemoveOnDeleteStack=false
# ============================================================
phase_update_rod() {
    log_phase "Phase 4: Set RemoveOnDeleteStack=false on instances"

    if _phase_done "update_rod"; then
        log_skip "update_rod" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    # One update-stack-instances call per account with only its actual regions.
    # A single call with all accounts × all regions creates a cross-product that
    # includes non-existent (account, region) pairs — StackSet skips those silently
    # and may SUCCEED before all real instances have been updated.
    local unique_accounts failed_any=0
    unique_accounts=$( echo "$INSTANCES_JSON" | jq -r '[.[].account] | unique | .[]' )

    while IFS= read -r account; do
        local regs_arr=()
        read -ra regs_arr <<< "$( echo "$INSTANCES_JSON" | jq -r \
            --arg a "$account" '[.[] | select(.account == $a) | .region] | .[]' \
            | tr '\n' ' ' )"

        log_info "  Updating RemoveOnDeleteStack=false: account ${account}, regions ${regs_arr[*]}"
        local op_id
        op_id=$( aws_cmd cloudformation update-stack-instances \
            --stack-set-name "$STACKSET_NAME" \
            --accounts "$account" \
            --regions  "${regs_arr[@]}" \
            --parameter-overrides \
                "ParameterKey=Section1eSumoLogicResourceRemoveOnDeleteStack,ParameterValue=false" \
                "ParameterKey=Section1bSumoLogicAccessID,ParameterValue=${ACCESS_ID}" \
                "ParameterKey=Section1cSumoLogicAccessKey,ParameterValue=${ACCESS_KEY}" \
            --operation-preferences \
                "MaxConcurrentCount=${CONCURRENCY},FailureToleranceCount=${FAILURE_TOLERANCE}" \
            --region "$HOME_REGION" \
            --output json \
            | jq -r '.OperationId' )

        log_info "  update-stack-instances operation: ${op_id}"
        local result
        result=$( wait_for_stackset_operation "$STACKSET_NAME" "$op_id" 1800 ) || true
        if [[ "$result" != "SUCCEEDED" ]]; then
            log_error "  update-stack-instances failed for account ${account}: ${result}"
            failed_any=1
        fi
    done <<< "$unique_accounts"

    if [[ "$failed_any" -eq 1 ]]; then
        log_error "RemoveOnDeleteStack update failed for one or more accounts. Fix and re-run."
        exit 1
    fi

    _mark_phase_done "update_rod"
}

# ============================================================
# Phase 5 helpers — cross-account delete-with-retain for stuck instances
# ============================================================

# Poll a stack in a member account until it reaches a terminal state.
# Uses caller-provided cross-account credentials (AKI/SAK/ST env vars).
_wait_for_stack_in_account() {
    local stack_name="$1" region="$2" timeout_secs="$3"
    local AKI="$4" SAK="$5" ST="$6"
    local elapsed=0
    while [[ $elapsed -lt $timeout_secs ]]; do
        local status
        status=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
            aws cloudformation describe-stacks \
            --stack-name "$stack_name" \
            --region "$region" \
            --output json 2>/dev/null \
            | jq -r '.Stacks[0].StackStatus // "DELETE_COMPLETE"' )
        case "$status" in
            DELETE_COMPLETE|"") return 0 ;;
            DELETE_FAILED)      return 1 ;;
        esac
        sleep "$POLL_INTERVAL"
        elapsed=$(( elapsed + POLL_INTERVAL ))
    done
    log_warn "    Timed out waiting for ${stack_name} in ${region}" >&2
    return 1
}

# Delete a CloudFormation stack (and any DELETE_FAILED nested stacks) in a
# member account, retaining only the resources that block deletion (e.g.
# non-empty S3 buckets). Mirrors MigrateAWSOStackToV3.sh phase_delete_retain_only().
_delete_stack_with_retain() {
    local stack_name="$1" region="$2" AKI="$3" SAK="$4" ST="$5"

    local events_json
    events_json=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
        aws cloudformation describe-stack-events \
        --stack-name "$stack_name" \
        --region "$region" \
        --output json 2>/dev/null ) || {
        log_warn "    Could not get events for ${stack_name} — skipping." >&2
        return 0
    }

    # Find DELETE_FAILED logical IDs in the parent stack
    local retain_ids=()
    while IFS= read -r rid; do
        [[ -n "$rid" ]] && retain_ids+=("$rid")
    done <<EOF
$( echo "$events_json" | jq -r --arg s "$stack_name" \
    '[.StackEvents[] | select(.ResourceStatus == "DELETE_FAILED") | select(.LogicalResourceId != $s) | .LogicalResourceId] | unique | .[]' )
EOF

    # Handle DELETE_FAILED nested stacks first (recurse one level)
    local nested_arns=()
    while IFS= read -r arn; do
        [[ -n "$arn" ]] && nested_arns+=("$arn")
    done <<EOF
$( echo "$events_json" | jq -r --arg s "$stack_name" \
    '[.StackEvents[] | select(.ResourceStatus == "DELETE_FAILED") | select(.ResourceType == "AWS::CloudFormation::Stack") | select(.LogicalResourceId != $s) | .PhysicalResourceId] | unique | .[]' )
EOF

    for nested_arn in "${nested_arns[@]}"; do
        local nested_name
        nested_name=$( echo "$nested_arn" | cut -d'/' -f2 )
        log_info "    Cleaning up nested stack: ${nested_name}"

        local nested_events
        nested_events=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
            aws cloudformation describe-stack-events \
            --stack-name "$nested_name" --region "$region" --output json 2>/dev/null ) || {
            log_warn "    Could not get events for ${nested_name} — skipping." >&2
            continue
        }

        local nested_retain=()
        while IFS= read -r rid; do
            [[ -n "$rid" ]] && nested_retain+=("$rid")
        done <<EOF
$( echo "$nested_events" | jq -r --arg s "$nested_name" \
    '[.StackEvents[] | select(.ResourceStatus == "DELETE_FAILED") | select(.LogicalResourceId != $s) | .LogicalResourceId] | unique | .[]' )
EOF

        if [[ ${#nested_retain[@]} -gt 0 ]]; then
            log_info "    Retaining in ${nested_name}: ${nested_retain[*]}"
            AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                aws cloudformation delete-stack \
                --stack-name "$nested_name" \
                --retain-resources "${nested_retain[@]}" \
                --region "$region" >/dev/null || true
        else
            AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
                aws cloudformation delete-stack \
                --stack-name "$nested_name" --region "$region" >/dev/null || true
        fi
        _wait_for_stack_in_account "$nested_name" "$region" 600 "$AKI" "$SAK" "$ST" || \
            log_warn "    ${nested_name} did not reach DELETE_COMPLETE — manual cleanup may be needed."
    done

    # Delete the parent stack, retaining the blocked logical IDs
    if [[ ${#retain_ids[@]} -gt 0 ]]; then
        log_info "    Deleting ${stack_name} with --retain-resources: ${retain_ids[*]}"
        AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
            aws cloudformation delete-stack \
            --stack-name "$stack_name" \
            --retain-resources "${retain_ids[@]}" \
            --region "$region" >/dev/null || true
    else
        log_info "    Deleting ${stack_name}"
        AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
            aws cloudformation delete-stack \
            --stack-name "$stack_name" --region "$region" >/dev/null || true
    fi
    _wait_for_stack_in_account "$stack_name" "$region" 600 "$AKI" "$SAK" "$ST" || \
        log_warn "    ${stack_name} did not reach DELETE_COMPLETE — manual cleanup may be needed."
}

# Called when delete-stack-instances FAILED or had partial failures.
# FAILED instances: stack is in DELETE_FAILED state — needs cross-account
#   retain-resource cleanup, then removed from StackSet with --retain-stacks.
# CANCELLED instances: stack is untouched — retried directly with --no-retain-stacks.
_cleanup_failed_delete_instances() {
    local op_id="$1"

    local op_results_json
    op_results_json=$( aws_cmd cloudformation list-stack-set-operation-results \
        --stack-set-name "$STACKSET_NAME" \
        --operation-id "$op_id" \
        --region "$HOME_REGION" \
        --output json )

    local failed_raw cancelled_raw
    failed_raw=$(    echo "$op_results_json" | jq -r '.Summaries[] | select(.Status == "FAILED")    | "\(.Account)/\(.Region)"' )
    cancelled_raw=$( echo "$op_results_json" | jq -r '.Summaries[] | select(.Status == "CANCELLED") | "\(.Account)/\(.Region)"' )

    if [[ -z "$failed_raw" && -z "$cancelled_raw" ]]; then
        log_info "No failed or cancelled instances — nothing to clean up."
        return 0
    fi

    # ── Step 1: Clean up FAILED instances (DELETE_FAILED stacks) ──────────────
    if [[ -n "$failed_raw" ]]; then
        log_warn "Attempting cross-account retain-resource cleanup for FAILED instances..."

        local failed_accts=() failed_regs=()
        while IFS='/' read -r acct reg; do
            [[ -n "$acct" ]] && { failed_accts+=("$acct"); failed_regs+=("$reg"); }
        done <<< "$failed_raw"

        for i in "${!failed_accts[@]}"; do
            local acct="${failed_accts[$i]}" reg="${failed_regs[$i]}"
            log_info "  Cleaning up ${acct}/${reg}..."

            local exec_role_arn="arn:aws:iam::${acct}:role/${EXECUTION_ROLE_NAME}"
            local creds
            creds=$( aws_cmd sts assume-role \
                --role-arn "$exec_role_arn" \
                --role-session-name "awso-cleanup-delete" \
                --output json 2>/dev/null ) || {
                log_warn "  Cannot assume ${exec_role_arn} — skipping ${acct}/${reg}."
                continue
            }

            local AKI SAK ST
            AKI=$( echo "$creds" | jq -r '.Credentials.AccessKeyId' )
            SAK=$( echo "$creds" | jq -r '.Credentials.SecretAccessKey' )
            ST=$(  echo "$creds" | jq -r '.Credentials.SessionToken' )

            # Get the actual stack name from the StackSet instance record
            local stack_id
            stack_id=$( aws_cmd cloudformation describe-stack-instance \
                --stack-set-name "$STACKSET_NAME" \
                --stack-instance-account "$acct" \
                --stack-instance-region  "$reg" \
                --region "$HOME_REGION" \
                --output json 2>/dev/null \
                | jq -r '.StackInstance.StackId // ""' )

            if [[ -z "$stack_id" || "$stack_id" == "null" ]]; then
                log_warn "  Could not get stack ID for ${acct}/${reg} — skipping."
                continue
            fi

            local stack_name
            stack_name=$( echo "$stack_id" | cut -d'/' -f2 )
            log_info "  Stack: ${stack_name}"
            _delete_stack_with_retain "$stack_name" "$reg" "$AKI" "$SAK" "$ST"
        done

        # Remove the now-deleted stacks from the StackSet with --retain-stacks
        log_info "Removing cleaned-up FAILED instances from StackSet (--retain-stacks)..."
        local retain_op_id
        retain_op_id=$( aws_cmd cloudformation delete-stack-instances \
            --stack-set-name "$STACKSET_NAME" \
            --accounts "${failed_accts[@]}" \
            --regions  "${failed_regs[@]}" \
            --retain-stacks \
            --operation-preferences \
                "MaxConcurrentCount=${CONCURRENCY},FailureToleranceCount=${FAILURE_TOLERANCE}" \
            --region "$HOME_REGION" \
            --output json \
            | jq -r '.OperationId' )

        log_info "Retain-stacks operation: ${retain_op_id}"
        local retain_result
        retain_result=$( wait_for_stackset_operation "$STACKSET_NAME" "$retain_op_id" "$DELETE_INSTANCES_TIMEOUT" ) || true
        if [[ "$retain_result" != "SUCCEEDED" ]]; then
            log_error "Remove FAILED instances with --retain-stacks failed: ${retain_result}"
            log_error "Resolve manually and re-run with --resume."
            exit 1
        fi
        log_info "FAILED instances removed from StackSet."
    fi

    # ── Step 2: Retry CANCELLED instances (stack is untouched) ────────────────
    # One call per account with only that account's regions to avoid duplicate
    # region entries and cross-product issues (same fix as Phase 4).
    if [[ -n "$cancelled_raw" ]]; then
        log_info "Retrying CANCELLED instances with --no-retain-stacks..."

        local cancelled_accounts
        cancelled_accounts=$( echo "$cancelled_raw" | cut -d'/' -f1 | sort -u )

        while IFS= read -r acct; do
            [[ -z "$acct" ]] && continue
            local regs_arr=()
            read -ra regs_arr <<< "$( echo "$cancelled_raw" | grep "^${acct}/" | cut -d'/' -f2 | tr '\n' ' ' )"

            log_info "  Retrying: account ${acct}, regions ${regs_arr[*]}"
            local retry_op_id
            retry_op_id=$( aws_cmd cloudformation delete-stack-instances \
                --stack-set-name "$STACKSET_NAME" \
                --accounts "$acct" \
                --regions  "${regs_arr[@]}" \
                --no-retain-stacks \
                --operation-preferences \
                    "MaxConcurrentCount=${CONCURRENCY},FailureToleranceCount=${FAILURE_TOLERANCE}" \
                --region "$HOME_REGION" \
                --output json \
                | jq -r '.OperationId' )

            log_info "  Retry operation: ${retry_op_id}"
            local retry_result
            retry_result=$( wait_for_stackset_operation "$STACKSET_NAME" "$retry_op_id" "$DELETE_INSTANCES_TIMEOUT" ) || true
            if [[ "$retry_result" != "SUCCEEDED" ]]; then
                log_warn "  Retry for account ${acct} ended with status: ${retry_result}"
                _cleanup_failed_delete_instances "$retry_op_id"
            else
                log_info "  Account ${acct} CANCELLED instances deleted successfully."
            fi
        done <<< "$cancelled_accounts"
    fi
}

# ============================================================
# Phase 5 — Delete Stack Instances
# ============================================================
phase_delete_instances() {
    log_phase "Phase 5: Delete Stack Instances"

    if _phase_done "delete_instances"; then
        log_skip "delete_instances" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    local accounts regions
    accounts=$( echo "$INSTANCES_JSON" | jq -r '[.[].account] | unique | .[]' )
    regions=$(  echo "$INSTANCES_JSON" | jq -r '[.[].region]  | unique | .[]' )
    local accts_arr=() regs_arr=()
    read -ra accts_arr <<< "$( echo "$accounts" | tr '\n' ' ' )"
    read -ra regs_arr  <<< "$( echo "$regions"  | tr '\n' ' ' )"

    local op_id
    op_id=$( aws_cmd cloudformation delete-stack-instances \
        --stack-set-name "$STACKSET_NAME" \
        --accounts "${accts_arr[@]}" \
        --regions  "${regs_arr[@]}" \
        --no-retain-stacks \
        --operation-preferences \
            "MaxConcurrentCount=${CONCURRENCY},FailureToleranceCount=${FAILURE_TOLERANCE}" \
        --region "$HOME_REGION" \
        --output json \
        | jq -r '.OperationId' )

    log_info "delete-stack-instances operation: ${op_id}"
    local result
    result=$( wait_for_stackset_operation "$STACKSET_NAME" "$op_id" "$DELETE_INSTANCES_TIMEOUT" ) || true
    if [[ "$result" != "SUCCEEDED" ]]; then
        log_warn "delete-stack-instances ended with status: ${result}"
        log_info "Attempting automatic cleanup of stuck stacks (e.g. non-empty S3 buckets)..."
        _cleanup_failed_delete_instances "$op_id"
    fi

    _mark_phase_done "delete_instances"
}

# ============================================================
# (removed) Delete StackSet — see the note on phase_create_stackset

# ============================================================
# Phase 6 — FER Cleanup (org-level, once)
# ============================================================
_fetch_all_fers() {
    local all_fers="[]"
    local token=""
    while true; do
        local url="/api/v1/extractionRules?limit=1000"
        [[ -n "$token" ]] && url="${url}&token=${token}"
        local response
        response=$( sumo_get "$url" )
        local page_data
        page_data=$( echo "$response" | jq '.data' )
        all_fers=$( echo "$all_fers $page_data" | jq -s 'add' )
        token=$( echo "$response" | jq -r '.next.token // ""' )
        [[ -z "$token" ]] && break
    done
    echo "$all_fers"
}

phase_fer_cleanup() {
    log_phase "Phase 6: FER Cleanup"

    if _phase_done "fer_cleanup"; then
        log_skip "fer_cleanup" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    if [[ "$INSTALL_APPS" != "Yes" ]]; then
        log_skip "fer_cleanup" "--install-apps ${INSTALL_APPS}: ${TARGET_VERSION} will not create FERs, so no cleanup needed"
        _mark_phase_done "fer_cleanup"
        return 0
    fi

    local quota_response quota remaining
    quota_response=$( sumo_get "/api/v1/extractionRules/quota" )
    quota=$(     echo "$quota_response" | jq -r '.quota' )
    remaining=$( echo "$quota_response" | jq -r '.remaining' )
    log_info "FER quota: ${quota} total, ${remaining} remaining"

    local all_fers
    all_fers=$( _fetch_all_fers )
    local fer_names_json
    fer_names_json=$( printf '%s\n' "${AWSO_FER_NAMES[@]}" | jq -R . | jq -s . )
    local matched_fers
    matched_fers=$( echo "$all_fers" | jq --argjson names "$fer_names_json" \
        '[ .[] | select(.name as $n | $names | index($n) != null) ]' )
    local matched_count
    matched_count=$( echo "$matched_fers" | jq 'length' )
    log_info "Found ${matched_count} AWSO FER(s) to handle."

    if [[ "$matched_count" -eq 0 ]]; then
        log_info "No AWSO FERs found — nothing to clean up."
        _mark_phase_done "fer_cleanup"
        return 0
    fi

    if [[ "$remaining" -ge "$AWSO_FER_COUNT" ]]; then
        local all_fer_names
        all_fer_names=$( echo "$all_fers" | jq -r '.[].name' )

        while IFS= read -r fer_json; do
            local fer_id fer_name fer_scope fer_parse
            fer_id=$(    echo "$fer_json" | jq -r '.id' )
            fer_name=$(  echo "$fer_json" | jq -r '.name' )
            fer_scope=$( echo "$fer_json" | jq -r '.scope' )
            fer_parse=$( echo "$fer_json" | jq -r '.parseExpression' )
            local new_name="v215_backup_${fer_name}"

            if echo "$all_fer_names" | grep -qx "$new_name"; then
                log_info "  Already renamed: ${fer_name} (skipping)"
                FER_RENAMED_COUNT=$(( FER_RENAMED_COUNT + 1 ))
                continue
            fi

            local body
            body=$( jq -n \
                --arg name  "$new_name" \
                --arg scope "$fer_scope" \
                --arg parse "$fer_parse" \
                '{"name": $name, "scope": $scope, "parseExpression": $parse, "enabled": false}' )

            local put_response http_status
            put_response=$( sumo_put "/api/v1/extractionRules/${fer_id}" "$body" )
            http_status=$( echo "$put_response" | tail -1 )
            if [[ "$http_status" != "200" ]]; then
                log_error "  Failed to rename FER '${fer_name}' (HTTP ${http_status})."
                exit 1
            fi
            log_info "  Renamed: ${fer_name} → ${new_name} (disabled)"
            FER_RENAMED_COUNT=$(( FER_RENAMED_COUNT + 1 ))
        done < <( echo "$matched_fers" | jq -c '.[]' )

        log_info "FER cleanup complete. ${FER_RENAMED_COUNT} FER(s) renamed."
    else
        log_warn "FER quota too low. Remaining: ${remaining}, need: ${AWSO_FER_COUNT}."
        log_warn "Manually delete or rename these FERs, then resume with --resume --state-file ${STATE_FILE:-<state-file>}"
        echo "$matched_fers" | jq -r '.[] | "  \(.id)  \(.name)"'
        exit 2
    fi

    _mark_phase_done "fer_cleanup"
}

# ============================================================
# Phase 7 — Metric Rules Cleanup (org-level, once)
# ============================================================
phase_metric_rules_cleanup() {
    log_phase "Phase 7: Metric Rules Cleanup"

    if _phase_done "metric_rules"; then
        log_skip "metric_rules" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    if [[ "$INSTALL_APPS" != "Yes" ]]; then
        log_skip "metric_rules" "--install-apps ${INSTALL_APPS}: ${TARGET_VERSION} will not create Metric Rules, so no cleanup needed"
        _mark_phase_done "metric_rules"
        return 0
    fi

    local deleted=0 skipped=0
    for rule_name in "${AWSO_METRIC_RULES[@]}"; do
        local http_code
        http_code=$( curl -s -o /dev/null -w "%{http_code}" --max-redirs 0 \
            -u "${ACCESS_ID}:${ACCESS_KEY}" \
            -X DELETE \
            "${SUMO_API_URL}/api/v1/metricsRules/${rule_name}" )
        case "$http_code" in
            204) log_info "  Deleted: ${rule_name}"; deleted=$(( deleted + 1 )) ;;
            404) log_info "  Not found (already removed): ${rule_name}"; skipped=$(( skipped + 1 )) ;;
            403) log_warn "  Cannot delete (403): ${rule_name}"; skipped=$(( skipped + 1 )) ;;
            *)   log_warn "  Unexpected (HTTP ${http_code}): ${rule_name}"; skipped=$(( skipped + 1 )) ;;
        esac
    done
    log_info "Metric rules: ${deleted} deleted, ${skipped} skipped."

    _mark_phase_done "metric_rules"
}

# ============================================================
# Phase 8 — Create or Update StackSet with v3 template
# -n provided (NEW_STACKSET_NAME set): create-stack-set with new name
# -n not provided (all mode):          update-stack-set on existing STACKSET_NAME in-place
# ============================================================
phase_create_stackset() {
    if [[ -n "$NEW_STACKSET_NAME" ]]; then
        log_phase "Phase 8: Create New StackSet '${NEW_STACKSET_NAME}' with ${TARGET_VERSION} Template"
    else
        log_phase "Phase 8: Update StackSet '${STACKSET_NAME}' to ${TARGET_VERSION} Template"
    fi

    if _phase_done "create_stackset"; then
        log_skip "create_stackset" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    local params_json
    params_json=$( echo "$V300_BASE_PARAMS" | jq -c '.' )

    if [[ -n "$NEW_STACKSET_NAME" ]]; then
        # Check if the StackSet already exists (e.g. from a previous run in select mode).
        if aws_cmd cloudformation describe-stack-set \
                --stack-set-name "$NEW_STACKSET_NAME" \
                --region "$HOME_REGION" \
                --output json > /dev/null 2>&1; then
            log_info "StackSet '${NEW_STACKSET_NAME}' already exists — skipping creation, will add instances directly."
        else
            # Create a brand-new StackSet with the v3 template.
            local create_args=(
                cloudformation create-stack-set
                --stack-set-name "$NEW_STACKSET_NAME"
                --template-url   "$V3_TEMPLATE_URL"
                --parameters     "$params_json"
                --capabilities   CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND
                --permission-model SELF_MANAGED
                --region "$HOME_REGION"
                --output json
            )
            if [[ -n "$ADMIN_ROLE_ARN" ]]; then
                create_args+=( --administration-role-arn "$ADMIN_ROLE_ARN" )
            fi
            if [[ -n "$EXECUTION_ROLE_NAME" ]]; then
                create_args+=( --execution-role-name "$EXECUTION_ROLE_NAME" )
            fi
            aws_cmd "${create_args[@]}" > /dev/null
            log_info "StackSet '${NEW_STACKSET_NAME}' created with ${TARGET_VERSION} template."
        fi
    else
        # all mode + no -n: all instances were deleted in Phase 5; update is definition-only.
        local update_args=(
            cloudformation update-stack-set
            --stack-set-name "$STACKSET_NAME"
            --template-url   "$V3_TEMPLATE_URL"
            --parameters     "$params_json"
            --capabilities   CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND
            --region "$HOME_REGION"
            --output json
        )
        if [[ -n "$ADMIN_ROLE_ARN" ]]; then
            update_args+=( --administration-role-arn "$ADMIN_ROLE_ARN" )
        fi
        if [[ -n "$EXECUTION_ROLE_NAME" ]]; then
            update_args+=( --execution-role-name "$EXECUTION_ROLE_NAME" )
        fi

        local op_id
        op_id=$( aws_cmd "${update_args[@]}" | jq -r '.OperationId' )
        log_info "update-stack-set operation: ${op_id}"

        local result
        result=$( wait_for_stackset_operation "$STACKSET_NAME" "$op_id" 600 ) || true
        if [[ "$result" != "SUCCEEDED" ]]; then
            log_error "update-stack-set failed with status: ${result}"
            exit 1
        fi
        log_info "StackSet '${STACKSET_NAME}' updated to ${TARGET_VERSION} template."
    fi

    _mark_phase_done "create_stackset"
}

# ============================================================
# Phase 9 — Create Stack Instances (one per account)
# ============================================================
# Create a single (account, region) instance in the target StackSet with its
# alias and per-region bucket overrides. Returns 1 if the operation fails.
_create_instance() {
    local account="$1" region="$2"
    local target_stackset="$STACKSET_NAME"
    [[ -n "$NEW_STACKSET_NAME" ]] && target_stackset="$NEW_STACKSET_NAME"

    local key="${account}/${region}" alias
    alias=$( echo "$ACCOUNT_ALIAS_MAP" | jq -r --arg a "$account" '.[$a]' )

    local bucket_alb bucket_ct bucket_elb
    bucket_alb=$( echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].alb        // ""' )
    bucket_ct=$(  echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].cloudtrail // ""' )
    bucket_elb=$( echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].elb        // ""' )

    # Only set bucket overrides when the source type is enabled — skip for disabled types.
    local alb_enabled ct_enabled elb_enabled
    alb_enabled=$( echo "$V300_BASE_PARAMS" | jq -r '(map(select(.ParameterKey == "Section5bALBCreateLogSource"))          | .[0].ParameterValue // "Yes")' )
    ct_enabled=$(  echo "$V300_BASE_PARAMS" | jq -r '(map(select(.ParameterKey == "Section6aCreateCloudTrailLogSource"))   | .[0].ParameterValue // "Yes")' )
    elb_enabled=$( echo "$V300_BASE_PARAMS" | jq -r '(map(select(.ParameterKey == "Section8bELBCreateLogSource"))          | .[0].ParameterValue // "Yes")' )

    local param_overrides=(
        "ParameterKey=Section2aAccountAlias,ParameterValue=${alias}"
    )
    [[ -n "$bucket_alb" && "$alb_enabled" == "Yes" ]] && \
        param_overrides+=( "ParameterKey=Section5dALBS3LogsBucketName,ParameterValue=${bucket_alb}" )
    [[ -n "$bucket_ct"  && "$ct_enabled"  == "Yes" ]] && \
        param_overrides+=( "ParameterKey=Section6cCloudTrailLogsBucketName,ParameterValue=${bucket_ct}" )
    [[ -n "$bucket_elb" && "$elb_enabled" == "Yes" ]] && \
        param_overrides+=( "ParameterKey=Section8dELBS3LogsBucketName,ParameterValue=${bucket_elb}" )

    log_info "Creating instance in '${target_stackset}': account ${account}, region ${region} (alias: ${alias})"
    log_info "  Bucket overrides — ALB: ${bucket_alb:-<empty>}, CloudTrail: ${bucket_ct:-<empty>}, ELB: ${bucket_elb:-<empty>}"

    local op_id
    op_id=$( aws_cmd cloudformation create-stack-instances \
        --stack-set-name "$target_stackset" \
        --accounts "$account" \
        --regions  "$region" \
        --parameter-overrides "${param_overrides[@]}" \
        --operation-preferences \
            "MaxConcurrentCount=1,FailureToleranceCount=${FAILURE_TOLERANCE}" \
        --region "$HOME_REGION" \
        --output json \
        | jq -r '.OperationId' )

    log_info "  create-stack-instances operation: ${op_id}"
    local result
    result=$( wait_for_stackset_operation "$target_stackset" "$op_id" "$CREATE_INSTANCES_TIMEOUT" ) || true
    if [[ "$result" != "SUCCEEDED" ]]; then
        log_error "create-stack-instances failed for ${account}/${region}: ${result}"
        return 1
    fi
    return 0
}

phase_create_instances() {
    log_phase "Phase 9: Create Stack Instances"

    if _phase_done "create_instances"; then
        log_skip "create_instances" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    # One create-stack-instances call per (account, region) — each region may have
    # different bucket names so parameter overrides cannot be shared across regions.
    local account region
    while IFS=$'\t' read -r account region; do
        [[ -z "$account" ]] && continue
        if ! _create_instance "$account" "$region"; then
            FAILED_INSTANCES+=("${account}/${region}")
            _save_state
        fi
    done < <( echo "$INSTANCES_JSON" | jq -r '.[] | [.account, .region] | @tsv' )

    if [[ ${#FAILED_INSTANCES[@]} -gt 0 ]]; then
        log_error "The following accounts failed to create instances: ${FAILED_INSTANCES[*]}"
        log_error "Fix the issues and resume with --resume --state-file ${STATE_FILE}"
        exit 1
    fi

    _mark_phase_done "create_instances"
}

# ============================================================
# Phase R — Rolling Migrate (select mode)
# Migrates one (account, region) at a time: delete v2 instance -> create v3
# instance -> patch role ARNs. Downtime per instance is one migration, not the
# whole run. Select mode writes v3 into a separate StackSet, so the old
# StackSet's template is never changed and unmigrated instances keep running.
# ============================================================

_set_progress() {
    local key="$1" val="$2"
    INSTANCE_PROGRESS=$( echo "$INSTANCE_PROGRESS" | jq -c --arg k "$key" --arg v "$val" '.[$k] = $v' )
    _save_state
}

# Wait for any RUNNING operation on a StackSet (e.g. one left over from a killed run).
_wait_for_running_ops() {
    local stackset="$1"
    local running_ids
    running_ids=$( aws_cmd cloudformation list-stack-set-operations \
        --stack-set-name "$stackset" \
        --region "$HOME_REGION" \
        --output json 2>/dev/null \
        | jq -r '.Summaries[]? | select(.Status == "RUNNING") | .OperationId' ) || true
    local op
    for op in $running_ids; do
        log_warn "  StackSet '${stackset}' has a RUNNING operation ${op} — waiting for it."
        wait_for_stackset_operation "$stackset" "$op" "$CREATE_INSTANCES_TIMEOUT" > /dev/null || true
    done
}

# Delete exactly one (account, region) instance from the old StackSet.
# Returns 1 if the delete (and automatic cleanup) did not complete.
_delete_instance() {
    local account="$1" region="$2"

    _wait_for_running_ops "$STACKSET_NAME"

    if ! aws_cmd cloudformation describe-stack-instance \
            --stack-set-name "$STACKSET_NAME" \
            --stack-instance-account "$account" \
            --stack-instance-region  "$region" \
            --region "$HOME_REGION" \
            --output json > /dev/null 2>&1; then
        log_info "  ${account}/${region} is no longer in '${STACKSET_NAME}' — already deleted."
        return 0
    fi

    local op_id
    op_id=$( aws_cmd cloudformation delete-stack-instances \
        --stack-set-name "$STACKSET_NAME" \
        --accounts "$account" \
        --regions  "$region" \
        --no-retain-stacks \
        --operation-preferences \
            "MaxConcurrentCount=1,FailureToleranceCount=${FAILURE_TOLERANCE}" \
        --region "$HOME_REGION" \
        --output json \
        | jq -r '.OperationId' )

    log_info "  delete-stack-instances operation: ${op_id}"
    local result
    result=$( wait_for_stackset_operation "$STACKSET_NAME" "$op_id" "$DELETE_INSTANCES_TIMEOUT" ) || true
    if [[ "$result" != "SUCCEEDED" ]]; then
        log_warn "  delete ended with status: ${result} — attempting automatic cleanup."
        _cleanup_failed_delete_instances "$op_id"
    fi

    # Confirm the instance is really gone before recreating it.
    if aws_cmd cloudformation describe-stack-instance \
            --stack-set-name "$STACKSET_NAME" \
            --stack-instance-account "$account" \
            --stack-instance-region  "$region" \
            --region "$HOME_REGION" \
            --output json > /dev/null 2>&1; then
        log_error "  ${account}/${region} is still in '${STACKSET_NAME}' after delete."
        return 1
    fi
    return 0
}

phase_rolling_migrate() {
    log_phase "Phase R: Rolling Migrate (one instance at a time)"

    if _phase_done "rolling_migrate"; then
        log_skip "rolling_migrate" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    local target_stackset="${NEW_STACKSET_NAME:-$STACKSET_NAME}"
    local total idx=0
    total=$( echo "$INSTANCES_JSON" | jq 'length' )

    local account region
    while IFS=$'\t' read -r account region; do
        [[ -z "$account" ]] && continue
        idx=$(( idx + 1 ))
        local key="${account}/${region}" progress
        progress=$( echo "$INSTANCE_PROGRESS" | jq -r --arg k "$key" '.[$k] // ""' )

        if [[ "$progress" == "done" ]]; then
            log_skip "rolling_migrate" "[${idx}/${total}] ${key} already migrated (instance_progress=done)"
            continue
        fi

        log_instance "INSTANCE ${idx}/${total}: ${key} — START"

        # Keep the original start time if resuming a half-migrated instance.
        local start_ts
        start_ts=$( echo "$INSTANCE_TIMING" | jq -r --arg k "$key" '.[$k].start // ""' )
        [[ -z "$start_ts" ]] && start_ts=$( date +%s )
        INSTANCE_TIMING=$( echo "$INSTANCE_TIMING" | jq -c --arg k "$key" --argjson s "$start_ts" '.[$k].start = $s' )

        # R1 — delete the v2 instance
        if [[ "$progress" != "deleted" && "$progress" != "created" ]]; then
            log_step "R1" "${key}: DELETE v2 instance from '${STACKSET_NAME}' (downtime starts)"
            if ! _delete_instance "$account" "$region"; then
                FAILED_INSTANCES+=("$key"); _save_state
                log_error "Delete failed for ${key}. Instances not yet reached are untouched."
                log_error "Fix the issue and resume with --resume --state-file ${STATE_FILE}"
                exit 1
            fi
            _set_progress "$key" "deleted"
            log_step "R1" "${key}: DONE — v2 instance deleted"
        fi

        # R2 — create the v3 instance
        if [[ "$progress" != "created" ]]; then
            log_step "R2" "${key}: CREATE v3 instance in '${target_stackset}'"
            _wait_for_running_ops "$target_stackset"
            local existing_status
            existing_status=$( aws_cmd cloudformation describe-stack-instance \
                --stack-set-name "$target_stackset" \
                --stack-instance-account "$account" \
                --stack-instance-region  "$region" \
                --region "$HOME_REGION" \
                --output json 2>/dev/null \
                | jq -r '.StackInstance.Status // ""' ) || true
            if [[ "$existing_status" == "CURRENT" ]]; then
                log_info "  v3 instance already CURRENT — skipping create."
            elif [[ -n "$existing_status" ]]; then
                FAILED_INSTANCES+=("$key"); _save_state
                log_error "v3 instance for ${key} exists with status ${existing_status}. Fix it manually, then resume."
                exit 1
            elif ! _create_instance "$account" "$region"; then
                FAILED_INSTANCES+=("$key"); _save_state
                log_error "Create failed for ${key}. Fix the issue and resume with --resume --state-file ${STATE_FILE}"
                exit 1
            fi
            _set_progress "$key" "created"
            log_step "R2" "${key}: DONE — v3 instance created"
        fi

        # R3 — patch source role ARNs
        log_step "R3" "${key}: PATCH Sumo source role ARNs"
        _patch_roles_instance "$account" "$region"
        log_step "R3" "${key}: DONE — source role ARNs patched (downtime ends)"

        # Stop the downtime clock here: R4 verification runs after collection has resumed.
        local end_ts
        end_ts=$( date +%s )

        log_step "R4" "${key}: VERIFY role ARNs, source health, S3 wiring and CloudTrail"
        _verify_instance "$account" "$region"

        INSTANCE_TIMING=$( echo "$INSTANCE_TIMING" | jq -c --arg k "$key" --argjson e "$end_ts" \
            '.[$k].end = $e | .[$k].seconds = ($e - .[$k].start)' )
        _set_progress "$key" "done"
        log_step "R5" "${key}: SAVED progress=done, downtime $(( (end_ts - start_ts) / 60 ))m $(( (end_ts - start_ts) % 60 ))s"
        log_instance "INSTANCE ${idx}/${total}: ${key} — COMPLETE"
    done < <( echo "$INSTANCES_JSON" | jq -r '.[] | [.account, .region] | @tsv' )

    _mark_phase_done "rolling_migrate"
}

# ============================================================
# Phase 10 — Verify
# ============================================================
phase_verify() {
    log_phase "Phase 10: Verify All Instances"

    if _phase_done "verify"; then
        log_skip "verify" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    local target_stackset="$STACKSET_NAME"
    [[ -n "$NEW_STACKSET_NAME" ]] && target_stackset="$NEW_STACKSET_NAME"

    local raw_instances="[]"
    local next_token=""
    while true; do
        local args=( cloudformation list-stack-instances
            --stack-set-name "$target_stackset"
            --region "$HOME_REGION"
            --output json )
        [[ -n "$next_token" ]] && args+=( --next-token "$next_token" )
        local page
        page=$( aws_cmd "${args[@]}" )
        raw_instances=$( echo "$raw_instances $( echo "$page" | jq '.Summaries' )" | jq -s 'add' )
        next_token=$( echo "$page" | jq -r '.NextToken // ""' )
        [[ -z "$next_token" ]] && break
    done

    local total failed
    total=$( echo "$raw_instances" | jq 'length' )
    failed=$( echo "$raw_instances" | jq '[.[] | select(.Status != "CURRENT" and .Status != "SUCCEEDED")] | length' )

    log_info "Instances: ${total} total, $((total - failed)) healthy, ${failed} not CURRENT."

    if [[ "$failed" -gt 0 ]]; then
        log_warn "Some instances are not CURRENT:"
        echo "$raw_instances" | jq -r '.[] | select(.Status != "CURRENT" and .Status != "SUCCEEDED") | "  \(.Account)/\(.Region): \(.Status) \(.StatusReason // "")"'
    else
        log_info "All instances are CURRENT."
    fi

    _mark_phase_done "verify"
}

# ============================================================
# ============================================================
# Phase 11 — Patch Source Role ARNs
# ============================================================

# Patch Sumo source roleARNs for a single (account, region) instance.
# Assumes the execution role itself so credentials are always fresh, even
# when called late in a long rolling migration (sessions last 1 hour).
# Resolve everything needed to inspect one (account, region) instance: member-account
# credentials, stack IDs, new v3 role ARN, Sumo collector ID and enabled source types.
# Sets CTX_* globals. Returns 1 (after logging a warning) if anything is missing.
_resolve_instance_ctx() {
    local account="$1" region="$2"

    local exec_role_arn="arn:aws:iam::${account}:role/${EXECUTION_ROLE_NAME}"
    local creds
    creds=$( aws_cmd sts assume-role \
        --role-arn "$exec_role_arn" \
        --role-session-name "awso-patch-roles" \
        --output json 2>/dev/null ) || {
        log_warn "  Cannot assume ${exec_role_arn} — skipping ${account}/${region}."
        return 1
    }

    local AKI SAK ST
    AKI=$( echo "$creds" | jq -r '.Credentials.AccessKeyId' )
    SAK=$( echo "$creds" | jq -r '.Credentials.SecretAccessKey' )
    ST=$(  echo "$creds" | jq -r '.Credentials.SessionToken' )

    local target_stackset="$STACKSET_NAME"
    [[ -n "$NEW_STACKSET_NAME" ]] && target_stackset="$NEW_STACKSET_NAME"
    
    # Resolve the CloudFormation stack ARN for this instance.
    # describe-stack-instance targets a single instance directly and always
    # returns the StackId when the stack exists (more reliable than list-stack-instances
    # filters, which can return an empty StackId mid-update).
    local stack_name
    stack_name=$( aws_cmd cloudformation describe-stack-instance \
        --stack-set-name          "$target_stackset" \
        --stack-instance-account  "$account" \
        --stack-instance-region   "$region" \
        --region "$HOME_REGION" \
        --output json 2>/dev/null \
        | jq -r '.StackInstance.StackId // ""' )

    [[ -z "$stack_name" ]] && { log_warn "    No stack found for ${account}/${region} — skipping."; return 1; }

    # Find CreateCommonResources nested stack
    local nested_stack_id
    nested_stack_id=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
        aws cloudformation list-stack-resources \
        --stack-name "$stack_name" \
        --region "$region" \
        --output json 2>/dev/null \
        | jq -r '
            .StackResourceSummaries[]
            | select(.LogicalResourceId == "CreateCommonResources")
            | .PhysicalResourceId' )

    [[ -z "$nested_stack_id" || "$nested_stack_id" == "null" ]] && {
        log_warn "    CreateCommonResources not found in ${account}/${region} — skipping."
        return 1
    }

    # Get new IAM role ARN from nested stack
    local role_name
    role_name=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
        aws cloudformation describe-stack-resource \
        --stack-name "$nested_stack_id" \
        --logical-resource-id SumoLogicSourceRole \
        --region "$region" \
        --output json 2>/dev/null \
        | jq -r '.StackResourceDetail.PhysicalResourceId // ""' )

    [[ -z "$role_name" || "$role_name" == "null" ]] && {
        log_warn "    SumoLogicSourceRole not found in ${account}/${region} — skipping."
        return 1
    }

    local new_role_arn="arn:aws:iam::${account}:role/${role_name}"
    log_info "    New role ARN: ${new_role_arn}"

    # Find the Sumo collector for this account
    local alias
    alias=$( echo "$ACCOUNT_ALIAS_MAP" | jq -r --arg a "$account" '.[$a]' )
    local expected_collector="aws-observability-${alias}-${account}"
    local collector_id
    collector_id=$( sumo_get "/api/v1/collectors?name=${expected_collector}" \
        | jq -r '.collectors[] | select(.name == "'"$expected_collector"'") | .id' 2>/dev/null | head -1 )

    if [[ -z "$collector_id" ]]; then
        # Fallback: must match BOTH startswith("aws-observability") AND endswith("-{account}")
        local _offset=0
        while true; do
            local _page
            _page=$( sumo_get "/api/v1/collectors?limit=1000&offset=${_offset}" )
            collector_id=$( echo "$_page" | jq -r --arg acct "$account" \
                '[.collectors[] | select(
                    (.name | startswith("aws-observability")) and
                    (.name | endswith("-" + $acct))
                )] | .[0].id // ""' )
            [[ -n "$collector_id" ]] && break
            local _returned
            _returned=$( echo "$_page" | jq '.collectors | length' )
            [[ "$_returned" -lt 1000 ]] && break
            _offset=$(( _offset + 1000 ))
        done
    fi

    if [[ -z "$collector_id" ]]; then
        log_warn "    aws-observability collector not found for account ${account} — skipping."
        return 1
    fi
    log_info "    Collector ID: ${collector_id}"

    # Read stack parameters to determine which source types are enabled.
    # Skip patching sources for disabled types — they are orphaned from v2.x and
    # their underlying AWS resources may no longer exist, causing HTTP 400 on PUT.
    local stack_params
    stack_params=$( AWS_ACCESS_KEY_ID="$AKI" AWS_SECRET_ACCESS_KEY="$SAK" AWS_SESSION_TOKEN="$ST" \
        aws cloudformation describe-stacks \
        --stack-name "$stack_name" \
        --region "$region" \
        --output json 2>/dev/null \
        | jq '.Stacks[0].Parameters // []' )

    local alb_e ct_e elb_e
    alb_e=$( echo "$stack_params" | jq -r '(map(select(.ParameterKey == "Section5bALBCreateLogSource"))          | .[0].ParameterValue // "Yes")' )
    ct_e=$(  echo "$stack_params" | jq -r '(map(select(.ParameterKey == "Section6aCreateCloudTrailLogSource"))   | .[0].ParameterValue // "Yes")' )
    elb_e=$( echo "$stack_params" | jq -r '(map(select(.ParameterKey == "Section8bELBCreateLogSource"))          | .[0].ParameterValue // "Yes")' )
    log_info "    Source types enabled — ALB: ${alb_e}, CloudTrail: ${ct_e}, CLB: ${elb_e}"

    CTX_AKI="$AKI"; CTX_SAK="$SAK"; CTX_ST="$ST"
    CTX_STACK="$stack_name"; CTX_NESTED="$nested_stack_id"
    CTX_ROLE_ARN="$new_role_arn"; CTX_COLLECTOR_ID="$collector_id"
    CTX_ALB_E="$alb_e"; CTX_CT_E="$ct_e"; CTX_ELB_E="$elb_e"
    return 0
}

# ============================================================
# Post-migration verification (per account/region)
# All helpers run with the member-account credentials in CTX_AKI/SAK/ST and
# only warn — a failed check never aborts the migration.
# ============================================================

# Run an aws CLI call in the member account using the CTX_* credentials.
_aws_member() {
    AWS_ACCESS_KEY_ID="$CTX_AKI" AWS_SECRET_ACCESS_KEY="$CTX_SAK" AWS_SESSION_TOKEN="$CTX_ST" aws "$@"
}

_verify_warn() { VERIFY_WARNINGS=$(( VERIFY_WARNINGS + 1 )); log_warn "[VERIFY] $*"; }

# Bucket policy must allow cloudtrail.amazonaws.com and delivery.logs.amazonaws.com.
_verify_bucket_policy() {
    local label="$1" bucket="$2" region="$3"
    [[ -z "$bucket" ]] && return 0
    local policy
    policy=$( _aws_member s3api get-bucket-policy --bucket "$bucket" --region "$region" \
        --output text --query Policy 2>&1 ) || {
        _verify_warn "    ${label} (${bucket}): no bucket policy found — log delivery may be blocked."
        return 0
    }
    local missing="" svc
    for svc in cloudtrail.amazonaws.com delivery.logs.amazonaws.com; do
        echo "$policy" | jq -e --arg s "$svc" \
            '[.Statement[]? | .Principal.Service? | arrays, strings] | flatten | any(. == $s)' \
            >/dev/null 2>&1 || missing="${missing} ${svc}"
    done
    if [[ -z "$missing" ]]; then
        log_info "[VERIFY]     ${label} (${bucket}): policy OK ✓"
    else
        _verify_warn "    ${label} (${bucket}): policy missing principals:${missing}"
    fi
}

# Bucket must have an s3:ObjectCreated SNS notification whose topic still exists.
_verify_bucket_notification() {
    local label="$1" bucket="$2" region="$3"
    [[ -z "$bucket" ]] && return 0
    local notif_json
    notif_json=$( _aws_member s3api get-bucket-notification-configuration \
        --bucket "$bucket" --region "$region" --output json 2>&1 ) || {
        _verify_warn "    ${label} (${bucket}): could not retrieve notification config."
        return 0
    }
    local topic_arns
    topic_arns=$( echo "$notif_json" | jq -r '
        .TopicConfigurations[]? | select(.Events[]? | startswith("s3:ObjectCreated")) | .TopicArn' 2>/dev/null ) || true
    if [[ -z "$topic_arns" ]]; then
        _verify_warn "    ${label} (${bucket}): no s3:ObjectCreated SNS notification — new log files will not trigger ingestion."
        return 0
    fi
    local topic_arn sns_check
    while IFS= read -r topic_arn; do
        sns_check=$( _aws_member sns get-topic-attributes --topic-arn "$topic_arn" \
            --region "$region" --output json 2>&1 ) || true
        if echo "$sns_check" | grep -q "NotFound\|does not exist\|InvalidParameter\|AuthorizationError"; then
            _verify_warn "    ${label} (${bucket}): SNS topic '${topic_arn}' does not exist (likely the deleted v2.x topic)."
        else
            log_info "[VERIFY]     ${label} (${bucket}): SNS notification OK → ${topic_arn} ✓"
        fi
    done <<< "$topic_arns"
}

# At least one trail must be writing to the CloudTrail bucket and be logging.
_verify_cloudtrail() {
    local bucket="$1" region="$2"
    [[ -z "$bucket" ]] && return 0
    local trails_json
    trails_json=$( _aws_member cloudtrail describe-trails --region "$region" --output json 2>/dev/null ) \
        || trails_json='{"trailList":[]}'
    local matching
    matching=$( echo "$trails_json" | jq -c --arg b "$bucket" '[.trailList[] | select(.S3BucketName == $b)]' )
    if [[ "$(echo "$matching" | jq 'length')" -eq 0 ]]; then
        _verify_warn "    No CloudTrail trail writes to '${bucket}' — the CloudTrail source will receive no data."
        return 0
    fi
    local trail trail_name trail_home logging
    while IFS= read -r trail; do
        trail_name=$( echo "$trail" | jq -r '.Name' )
        trail_home=$( echo "$trail" | jq -r '.HomeRegion' )
        logging=$( _aws_member cloudtrail get-trail-status --name "$trail_name" \
            --region "$trail_home" --output json 2>/dev/null | jq -r '.IsLogging // false' ) || logging=false
        if [[ "$logging" == "true" ]]; then
            log_info "[VERIFY]     Trail '${trail_name}' (home: ${trail_home}): IsLogging=true ✓"
        else
            _verify_warn "    Trail '${trail_name}' (home: ${trail_home}): IsLogging=false"
        fi
    done < <( echo "$matching" | jq -c '.[]' )
}

# Verify one migrated (account, region): stack health, role ARNs, source health,
# bucket policy/notification and CloudTrail. Updates the VERIFY_* counters.
_verify_instance() {
    local account="$1" region="$2" key="${1}/${2}"
    log_step "VERIFY" "${key}: checking stack, Sumo sources and S3/CloudTrail wiring"

    if ! _resolve_instance_ctx "$account" "$region"; then
        _verify_warn "  ${key}: could not resolve stack/role/collector — skipped."
        VERIFY_ROLE_STALE+=("${key}:<unresolved>")
        return 0
    fi

    # V1 — all stack resources complete
    local not_complete
    not_complete=$( _aws_member cloudformation list-stack-resources \
        --stack-name "$CTX_STACK" --region "$region" --output json 2>/dev/null \
        | jq -r '.StackResourceSummaries[]?
            | select(.ResourceStatus != "CREATE_COMPLETE" and .ResourceStatus != "UPDATE_COMPLETE")
            | "      \(.LogicalResourceId): \(.ResourceStatus)"' ) || true
    if [[ -n "$not_complete" ]]; then
        _verify_warn "  ${key}: resources not complete:"
        echo "$not_complete" | tee >( _log_to_file )
    else
        log_info "[VERIFY]   ${key}: all stack resources complete ✓"
    fi

    # V2/V3 — role ARN and liveness, from a fresh read of the in-region sources
    local sources_json
    sources_json=$( sumo_get "/api/v1/collectors/${CTX_COLLECTOR_ID}/sources" )

    local checked stale
    checked=$( echo "$sources_json" | jq -r \
        --arg region "$region" --arg alb_e "$CTX_ALB_E" --arg ct_e "$CTX_CT_E" --arg elb_e "$CTX_ELB_E" '
        [.sources[]
         | select((.name | contains($region)) and .thirdPartyRef.resources != null)
         | select( ((.name | startswith("alb-logs"))        | not) or ($alb_e == "Yes") )
         | select( ((.name | startswith("cloudtrail-logs")) | not) or ($ct_e  == "Yes") )
         | select( ((.name | startswith("classic-lb-logs")) | not) or ($elb_e == "Yes") )] | length' )
    stale=$( echo "$sources_json" | jq -r \
        --arg region "$region" --arg new_arn "$CTX_ROLE_ARN" \
        --arg alb_e "$CTX_ALB_E" --arg ct_e "$CTX_CT_E" --arg elb_e "$CTX_ELB_E" '
        .sources[]
        | select((.name | contains($region)) and .thirdPartyRef.resources != null)
        | select( ((.name | startswith("alb-logs"))        | not) or ($alb_e == "Yes") )
        | select( ((.name | startswith("cloudtrail-logs")) | not) or ($ct_e  == "Yes") )
        | select( ((.name | startswith("classic-lb-logs")) | not) or ($elb_e == "Yes") )
        | select([.thirdPartyRef.resources[].authentication.roleARN? // ""] | any(. != $new_arn))
        | "\(.name) (\([.thirdPartyRef.resources[].authentication.roleARN? // ""] | unique | join(",")))"' )

    if [[ -z "$stale" ]]; then
        VERIFY_ROLE_OK=$(( VERIFY_ROLE_OK + 1 ))
        log_info "[VERIFY]   ${key}: Role ARN — ${checked}/${checked} source(s) use ${CTX_ROLE_ARN} ✓"
    else
        local line
        while IFS= read -r line; do
            VERIFY_ROLE_STALE+=("${key}  ${line}")
            _verify_warn "  ${key}: Role ARN stale — ${line} (expected ${CTX_ROLE_ARN})"
        done <<< "$stale"
    fi

    local total alive
    total=$( echo "$sources_json" | jq --arg r "$region" '[.sources[] | select(.name | contains($r))] | length' )
    alive=$( echo "$sources_json" | jq --arg r "$region" '[.sources[] | select((.name | contains($r)) and .alive == true)] | length' )
    if [[ "$total" -gt 0 && "$alive" -eq "$total" ]]; then
        log_info "[VERIFY]   ${key}: Sources alive ${alive}/${total} ✓"
    else
        _verify_warn "  ${key}: Sources alive ${alive}/${total} — some may still be initialising."
    fi

    # V4–V6 — S3 wiring, using the per-region buckets captured in Phase 1
    local bucket_alb bucket_ct bucket_elb
    bucket_alb=$( echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].alb        // ""' )
    bucket_ct=$(  echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].cloudtrail // ""' )
    bucket_elb=$( echo "$ACCOUNT_BUCKET_MAP" | jq -r --arg k "$key" '.[$k].elb        // ""' )
    _verify_bucket_policy       "CloudTrail bucket" "$bucket_ct"  "$region"
    _verify_bucket_policy       "ALB bucket"        "$bucket_alb" "$region"
    _verify_bucket_policy       "ELB bucket"        "$bucket_elb" "$region"
    _verify_bucket_notification "CloudTrail bucket" "$bucket_ct"  "$region"
    _verify_bucket_notification "ALB bucket"        "$bucket_alb" "$region"
    _verify_bucket_notification "ELB bucket"        "$bucket_elb" "$region"
    _verify_cloudtrail "$bucket_ct" "$region"
    return 0
}

# --patch-roles-only re-patches sources, so a previous verify result is stale: re-run it.
_reset_verify_for_rerun() {
    local kept=() p
    for p in "${PHASES_COMPLETED[@]:-}"; do
        [[ -n "$p" && "$p" != "verify_sources" ]] && kept+=("$p")
    done
    PHASES_COMPLETED=("${kept[@]:-}")
    VERIFY_ROLE_OK=0; VERIFY_WARNINGS=0; VERIFY_ROLE_STALE=()
}

phase_verify_sources() {
    log_phase "Phase 11b: Verify Sources (role ARN, S3 wiring, CloudTrail)"

    if _phase_done "verify_sources"; then
        log_skip "verify_sources" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    local account region
    while IFS=$'\t' read -r account region; do
        [[ -z "$account" ]] && continue
        _verify_instance "$account" "$region"
    done < <( echo "$INSTANCES_JSON" | jq -r '.[] | [.account, .region] | @tsv' )

    log_info "[VERIFY] Done: ${VERIFY_ROLE_OK} instance(s) with correct role ARNs, ${#VERIFY_ROLE_STALE[@]} stale, ${VERIFY_WARNINGS} warning(s)."
    _mark_phase_done "verify_sources"
}

_patch_roles_instance() {
    local account="$1" region="$2"
    _resolve_instance_ctx "$account" "$region" || return 0

    local AKI="$CTX_AKI" SAK="$CTX_SAK" ST="$CTX_ST"
    local stack_name="$CTX_STACK" new_role_arn="$CTX_ROLE_ARN" collector_id="$CTX_COLLECTOR_ID"
    local alb_e="$CTX_ALB_E" ct_e="$CTX_CT_E" elb_e="$CTX_ELB_E"

    # List sources and patch stale roleARNs
    local sources_json
    sources_json=$( sumo_get "/api/v1/collectors/${collector_id}/sources" )

    local stale_ids
    stale_ids=$( echo "$sources_json" | jq -r \
        --arg new_arn  "$new_role_arn" \
        --arg region   "$region" \
        --arg alb_e    "$alb_e" \
        --arg ct_e     "$ct_e" \
        --arg elb_e    "$elb_e" \
        '
        .sources[]
        | select(
            (.name | contains($region)) and
            .thirdPartyRef.resources != null and
            (.thirdPartyRef.resources[].authentication.roleARN? // "" | . != "" and . != $new_arn)
          )
        | select( ((.name | startswith("alb-logs"))         | not) or ($alb_e == "Yes") )
        | select( ((.name | startswith("cloudtrail-logs"))  | not) or ($ct_e  == "Yes") )
        | select( ((.name | startswith("classic-lb-logs"))  | not) or ($elb_e == "Yes") )
        | .id' )

    if [[ -z "$stale_ids" ]]; then
        log_info "    All sources already have the correct role ARN."
        return 0
    fi

    local header_file
    header_file=$( mktemp /tmp/awso_ss_headers_XXXXXX )
    TEMP_FILES+=("$header_file")

    while IFS= read -r source_id; do
        local source_name
        source_name=$( echo "$sources_json" | jq -r --argjson id "$source_id" \
            '.sources[] | select(.id == $id) | .name' )

        local body etag
        body=$( sumo_get_with_etag "/api/v1/collectors/${collector_id}/sources/${source_id}" "$header_file" )
        etag=$( grep -i '^etag:' "$header_file" | tr -d '\r' | awk '{print $2}' )

        if [[ -z "$etag" ]]; then
            log_warn "    No ETag for source '${source_name}' — skipping."
            continue
        fi

        local patched_body
        patched_body=$( echo "$body" | jq --arg new_arn "$new_role_arn" \
            '.source.thirdPartyRef.resources[].authentication.roleARN = $new_arn' )

        local put_response http_status
        put_response=$( sumo_put_if_match \
            "/api/v1/collectors/${collector_id}/sources/${source_id}" \
            "$patched_body" "$etag" )
        http_status=$( echo "$put_response" | tail -1 )

        if [[ "$http_status" == "200" ]]; then
            log_info "    Patched: ${source_name} (${source_id})"
            SOURCES_PATCHED=$(( SOURCES_PATCHED + 1 ))
        else
            log_warn "    Failed to patch '${source_name}' — HTTP ${http_status}"
        fi
    done <<< "$stale_ids"
}

phase_patch_role_arns() {
    log_phase "Phase 11: Patch Sumo Source Role ARNs"

    if _phase_done "patch_role_arns"; then
        log_skip "patch_role_arns" "already completed in a previous run (state file) — not re-running"
        return 0
    fi

    local account region
    while IFS=$'\t' read -r account region; do
        [[ -z "$account" ]] && continue
        log_info "Patching sources in ${account}/${region}..."
        _patch_roles_instance "$account" "$region"
    done < <( echo "$INSTANCES_JSON" | jq -r '.[] | [.account, .region] | @tsv' )

    log_info "Role ARN patch complete. ${SOURCES_PATCHED} source(s) updated."
    _mark_phase_done "patch_role_arns"
}

# ============================================================
# Phase 12 — Report
# ============================================================
phase_report() {
    log_phase "Phase 12: Migration Summary"
    local total_instances
    total_instances=$( echo "$INSTANCES_JSON" | jq 'length' )
    local unique_accounts unique_regions
    unique_accounts=$( echo "$INSTANCES_JSON" | jq -r '[.[].account] | unique | length' )
    unique_regions=$(  echo "$INSTANCES_JSON" | jq -r '[.[].region]  | unique | length' )
    echo ""
    if [[ -n "$NEW_STACKSET_NAME" ]]; then
        echo -e "${GREEN}  Mode            : ${MIGRATION_MODE} (new StackSet)${NC}"
        echo -e "${GREEN}  Old StackSet    : ${STACKSET_NAME}${NC}"
        echo -e "${GREEN}  New StackSet    : ${NEW_STACKSET_NAME}${NC}"
    else
        echo -e "${GREEN}  Mode            : all (update in-place)${NC}"
        echo -e "${GREEN}  StackSet        : ${STACKSET_NAME}${NC}"
    fi
    echo -e "${GREEN}  AWSO version    : v${AWSO_VERSION:-unknown}${NC}"
    echo -e "${GREEN}  Target version  : ${TARGET_VERSION}${NC}"
    echo -e "${GREEN}  Home region     : ${HOME_REGION}${NC}"
    echo -e "${GREEN}  Accounts        : ${unique_accounts}${NC}"
    echo -e "${GREEN}  Regions         : ${unique_regions}${NC}"
    echo -e "${GREEN}  Instances       : ${total_instances}${NC}"
    echo -e "${GREEN}  FERs renamed    : ${FER_RENAMED_COUNT}${NC}"
    echo -e "${GREEN}  Sources patched : ${SOURCES_PATCHED}${NC}"
    if _phase_done "verify_sources" || [[ "$MIGRATION_MODE" == "select" ]]; then
        echo -e "${GREEN}  Role ARN check  : ${VERIFY_ROLE_OK}/${total_instances} instance(s) OK${NC}"
        if [[ ${#VERIFY_ROLE_STALE[@]} -gt 0 ]]; then
            echo -e "${YELLOW}  Stale role ARNs : ${#VERIFY_ROLE_STALE[@]} (re-run with --patch-roles-only)${NC}"
            local _st
            for _st in "${VERIFY_ROLE_STALE[@]}"; do echo -e "${YELLOW}    ${_st}${NC}"; done
        fi
        echo -e "${GREEN}  Verify warnings : ${VERIFY_WARNINGS} (see log: grep '\\[VERIFY\\]')${NC}"
    fi
    echo -e "${GREEN}  Log file        : ${LOG_FILE}${NC}"
    echo ""
    if [[ "$(echo "$INSTANCE_TIMING" | jq 'length')" -gt 0 ]]; then
        echo -e "${GREEN}  Per-instance migration time (delete -> patched):${NC}"
        echo "$INSTANCE_TIMING" | jq -r 'to_entries[] | select(.value.seconds != null)
            | "    \(.key)  \(.value.start | strftime("%H:%M:%S")) -> \(.value.end | strftime("%H:%M:%S"))  (\(.value.seconds / 60 | floor)m \(.value.seconds % 60)s)"'
        echo ""
    fi
}

# ============================================================
# Help
# ============================================================
help_text() {
    cat <<EOF

Usage: $0 -d DEPLOYMENT -i ACCESS_ID -k ACCESS_KEY -o ORG_ID -r REGION [OPTIONS]

Required:
  -d DEPLOYMENT          Sumo Logic deployment (us1, us2, kr, eu, de, au, jp, ca, ch, fed, esc)
  -i ACCESS_ID           Sumo Logic access ID
  -k ACCESS_KEY          Sumo Logic access key
  -o ORG_ID              Sumo Logic org ID
  -r REGION              AWS home region where the StackSet is registered (e.g. us-east-1)

Optional:
  -v AWSO_VERSION              AWSO version override: 2.12, 2.13, 2.14, 2.15 (auto-detected if omitted)
  -s, --stackset-name NAME       Existing StackSet name (default: SUMO-LOGIC-AWS-OBSERVABILITY)
  -n, --new-stackset-name NAME   New StackSet name for select mode (default: sumologic-awso-${TARGET_VERSION//./})
  --admin-role-arn ARN       StackSet admin role ARN (auto-detected from existing StackSet)
  --execution-role NAME      StackSet execution role name (auto-detected, default: AWSControlTowerExecution)
  -p AWS_PROFILE             AWS CLI profile (default: default)
  --install-apps YES|NO      Install Sumo Logic apps in ${TARGET_VERSION} (default: No)
  --concurrency N            MaxConcurrentCount for StackSet operations (default: 1)
  --failure-tolerance N      FailureToleranceCount for StackSet operations (default: 0)
  --dry-run                  Enumerate instances and map params without making changes
  --resume                   Resume from a previous partial run
  --state-file PATH          Path to state JSON file (auto-generated if not specified)
  --from-phase PHASE         With --resume: restart from this phase (clears it and all subsequent phases)
                             Phases: validate enumerate map_params confirm update_rod delete_instances
                                     fer_cleanup metric_rules create_stackset
                                     create_instances verify patch_role_arns
  --patch-roles-only         Skip to phase 11 (patch Sumo source role ARNs only)
  -h, --help                 Show this help

Examples:
  # Full migration
  $0 -d us2 -i suXXX -k XXXXX -o 0000000000000004 -r us-east-1

  # Dry run
  $0 -d us2 -i suXXX -k XXXXX -o 0000000000000004 -r us-east-1 --dry-run

  # Resume from where it stopped
  $0 -d us2 -i suXXX -k XXXXX -o 0000000000000004 -r us-east-1 --resume \\
     --state-file ./awso_stackset_migration_20260825_120000.json

  # Force restart from a specific phase (e.g. re-run FER cleanup and everything after)
  $0 -d us2 -i suXXX -k XXXXX -o 0000000000000004 -r us-east-1 --resume \\
     --state-file ./awso_stackset_migration_20260825_120000.json --from-phase fer_cleanup

EOF
}

# ============================================================
# Argument Parsing
# ============================================================
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d)                  DEPLOYMENT="$2";         shift 2 ;;
            -i)                  ACCESS_ID="$2";           shift 2 ;;
            -k)                  ACCESS_KEY="$2";          shift 2 ;;
            -o)                  ORG_ID="$2";              shift 2 ;;
            -r)                  HOME_REGION="$2";         shift 2 ;;
            -v)                       AWSO_VERSION="$2"; _assert_supported_awso_version "$2"; shift 2 ;;
            -s|--stackset-name)       STACKSET_NAME="$2";     shift 2 ;;
            -n|--new-stackset-name)   NEW_STACKSET_NAME="$2"; shift 2 ;;
            --admin-role-arn)    ADMIN_ROLE_ARN="$2";      shift 2 ;;
            --execution-role)    EXECUTION_ROLE_NAME="$2"; shift 2 ;;
            -p)                  AWS_PROFILE="$2";         shift 2 ;;
            --install-apps)      INSTALL_APPS="$2"; INSTALL_APPS_EXPLICIT=true; shift 2 ;;
            --concurrency)       CONCURRENCY="$2";         shift 2 ;;
            --failure-tolerance) FAILURE_TOLERANCE="$2";   shift 2 ;;
            --dry-run)           DRY_RUN=true;             shift ;;
            --resume)            RESUME=true;              shift ;;
            --state-file)        STATE_FILE="$2";          shift 2 ;;
            --from-phase)        FROM_PHASE="$2"; RESUME=true; shift 2 ;;
            --patch-roles-only)  PATCH_ROLES_ONLY=true; RESUME=true; shift ;;
            -h|--help)           help_text; exit 0 ;;
            *) echo "Unknown option: $1"; help_text; exit 1 ;;
        esac
    done

    local missing=""
    [[ -z "$DEPLOYMENT" ]]  && missing="$missing -d DEPLOYMENT"
    [[ -z "$ACCESS_ID" ]]   && missing="$missing -i ACCESS_ID"
    [[ -z "$ORG_ID" ]]      && missing="$missing -o ORG_ID"
    [[ -z "$HOME_REGION" ]] && missing="$missing -r REGION"
    if [[ -n "$missing" ]]; then
        echo -e "${RED}Missing required arguments:${missing}${NC}"
        help_text
        exit 1
    fi

    # Prompt for access key interactively if not supplied via -k
    if [[ -z "$ACCESS_KEY" ]]; then
        read -r -s -p "Enter Sumo Logic Access Key: " ACCESS_KEY < /dev/tty
        echo ""
        if [[ -z "$ACCESS_KEY" ]]; then
            echo -e "${RED}Access key is required.${NC}"
            exit 1
        fi
    fi
}

# ============================================================
# Main
# ============================================================
main() {
    parse_args "$@"

    SUMO_API_URL=$( get_sumo_api_url "$DEPLOYMENT" )

    # Default state file
    if [[ -z "$STATE_FILE" ]]; then
        STATE_FILE="./awso_stackset_migration_$( date +%Y%m%d_%H%M%S ).json"
    fi

    # If the specified state file already exists and --resume was not explicitly
    # passed, auto-enable resume so we don't overwrite it with empty values.
    if [[ -f "$STATE_FILE" && "$RESUME" == false ]]; then
        log_warn "State file '${STATE_FILE}' already exists — automatically enabling --resume."
        RESUME=true
    fi

    # Log file: the state file's name with .log, so the two always pair up. A resumed run appends to the log of the run it
    # continues (_log_to_file appends).
    LOG_FILE="${STATE_FILE%.json}.log"
    [[ "$LOG_FILE" != "$STATE_FILE" ]] || LOG_FILE="${STATE_FILE}.log"   # a state file name without .json

    echo -e "${BLUE}AWSO StackSet Migration v${SCRIPT_VERSION}${NC}"
    echo -e "${BLUE}Log file: ${LOG_FILE}${NC}"
    echo ""

    # Load state if resuming
    if [[ "$RESUME" == true ]]; then
        _load_state
        # --from-phase resets progress to force re-run from a specific phase
        [[ -n "$FROM_PHASE" ]] && _reset_from_phase "$FROM_PHASE"
    fi

    if [[ "$PATCH_ROLES_ONLY" == true ]]; then
        phase_patch_role_arns
        _reset_verify_for_rerun
        phase_verify_sources
        phase_report
        return 0
    fi

    phase_validate
    phase_enumerate
    phase_map_params
    phase_confirm
    phase_update_rod

    if [[ "$MIGRATION_MODE" == "select" ]]; then
        # Select mode: v3 goes into a separate StackSet, so each instance is
        # migrated end-to-end (delete -> create -> patch) before the next one.
        phase_fer_cleanup
        phase_metric_rules_cleanup
        phase_create_stackset
        phase_rolling_migrate
        log_skip "delete_instances"  "select mode: instances are deleted one at a time inside rolling_migrate (R1)"
        log_skip "create_instances"  "select mode: instances are created one at a time inside rolling_migrate (R2)"
        log_skip "patch_role_arns"   "select mode: role ARNs are patched one at a time inside rolling_migrate (R3)"
        log_skip "verify_sources"    "select mode: each instance is verified inside rolling_migrate (R4)"
        phase_verify
    else
        log_skip "rolling_migrate"   "all mode: uses the batch delete -> create -> patch flow"
        phase_delete_instances
        phase_fer_cleanup
        phase_metric_rules_cleanup
        phase_create_stackset
        phase_create_instances
        phase_verify
        phase_patch_role_arns
        phase_verify_sources
    fi
    phase_report

    log_info "Migration complete."
}

main "$@"
exit $?
