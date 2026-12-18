#!/bin/bash
set -euo pipefail

# ============================================================
# AWSO Zero-Data-Loss Migration Script: v2.x → v3 (the version in V3_TEMPLATE_URL)
# ============================================================
# Design: docs/design/AWSO-v3-StackMigrationZeroLossScriptDesign.md
# Deploys v3 alongside v2, switches every pipeline, protects v2
# resources, and only then deletes v2.
#
#   Phase 0:  Validate Prerequisites (nothing changed yet)
#   Phase 1:  Capture Sumo Source Details, Snapshot AWS State (read-only)
#   Phase 2:  Map Parameters and Confirm
#   Phase 3:  Ensure RemoveOnDeleteStack=false on v2
#   Phase 4:  Protect v2 Resources (DeletionPolicy: Retain on data-losing resources)
#   Phase 5:  FER Cleanup, Metric Rules Cleanup
#   Phase 6:  Check v2 CloudTrail Trail (it stays until v3 has its own, names differ in 3.1.0)
#   Phase 7:  Deploy v3 Stack (v2 still running)
#   Phase 8:  Verify Deployment, Patch Source Role ARNs
#   Phase 9:  Re-point Leftover Log Group Subscriptions (optional, --repoint-subscriptions)
#   Phase 10: Drain v2 (Firehose and DLQ)
#   Phase 11: Confirm v3 Is Delivering Before Deleting v2
#   Phase 12: Delete v2 Stack (retained resources kept)
#   Phase 13: Confirm Nothing Was Lost, Repair If Needed
#   Phase 14: Migration Summary
#
# Dependencies: bash, aws cli, jq, curl, python3 (+PyYAML)

SCRIPT_VERSION="2.0.0"
# TARGET TEMPLATE: 3.1.0. Phase 6 and the Phase 11 gate rely on the trail being named
# Aws-Observability-<alias>-<first part of the stack GUID> (templates/resources.template.yaml), so v3's trail never has the name of
# v2's Aws-Observability-<alias>. With the old name v3 cannot create its trail while the v2 stack owns it and Phase 7 fails.
# assert_trail_name_does_not_collide reads the nested template from S3 and stops the run, before v2 is changed, if it still has the
# old name, so this never rests on the flag alone. Set TARGET_HAS_UNIQUE_TRAIL_NAME=false to skip that check (not recommended).
TARGET_HAS_UNIQUE_TRAIL_NAME=true
V3_TEMPLATE_URL="https://sumologic-appdev-aws-sam-apps.s3.us-east-1.amazonaws.com/aws-observability-versions/v3.1.0/templates/sumologic_observability.master.template.yaml"
# The version being deployed, read from the template url (.../aws-observability-versions/<version>/templates/...), so the messages
# below follow the url and never say a version the script does not deploy.
TARGET_VERSION=$( echo "$V3_TEMPLATE_URL" | sed -nE 's#.*/aws-observability-versions/(v[0-9]+(\.[0-9]+)*)/.*#\1#p' )
[[ -n "$TARGET_VERSION" ]] || { echo "Cannot read the version from V3_TEMPLATE_URL=${V3_TEMPLATE_URL}"; exit 1; }
UPDATE_TIMEOUT=1800
DELETE_TIMEOUT=1800
CREATE_TIMEOUT=2700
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

_log_to_file() { sed 's/\x1b\[[0-9;]*m//g' >> "$LOG_FILE"; }
_ts() { date '+%Y-%m-%d %H:%M:%S'; }
log_info()  { echo -e "${GREEN}[INFO]${NC}  [$( _ts )] $*" | tee >( _log_to_file ); }
log_warn()  { echo -e "${YELLOW}[WARN]${NC}  [$( _ts )] $*" | tee >( _log_to_file ); }
log_error() { echo -e "${RED}[ERROR]${NC} [$( _ts )] $*" | tee >( _log_to_file ); }
# LOG_PHASE_RENAME: set by the StackSet script, so the phases it runs for each instance are logged as "Instance phase N"
# and cannot be mixed up with the phases of the StackSet run itself.
LOG_PHASE_RENAME=""
log_phase() {
    local title="$*"
    [[ -n "$LOG_PHASE_RENAME" && "$title" == Phase\ * ]] && title="Instance phase ${title#Phase }"
    echo -e "\n${BLUE}════════════════════════════════════════${NC}" | tee >( _log_to_file )
    echo -e "${BLUE}  [$( _ts )] ${title}${NC}" | tee >( _log_to_file )
    echo -e "${BLUE}════════════════════════════════════════${NC}" | tee >( _log_to_file )
}

# ---- Input globals ----
DEPLOYMENT=""
ACCESS_ID=""
ACCESS_KEY=""
ORG_ID=""
STACK_NAME=""
REGION=""
AWSO_VERSION=""
SUPPORTED_AWSO_VERSIONS=("2.12" "2.13" "2.14" "2.15")
NEW_STACK_NAME=""
AWS_PROFILE="default"
REPOINT_SUBSCRIPTIONS=""   # Phase 9 (scan every log group, re-point the filters on the v2 destination). Empty = ask in Phase 9, --repoint-subscriptions YES|NO answers it up front
INSTALL_APPS=""   # empty = take Section3aInstallObservabilityApps from the v2 stack
DRY_RUN=false
RESUME=false
STATE_FILE=""

# ---- Runtime globals ----
LOG_FILE="/dev/null"
TEMP_PARAM_FILE=""
SUMO_API_URL=""
STACK_JSON=""
CAPTURED_BUCKET_ALB=""
CAPTURED_BUCKET_CLOUDTRAIL=""
CAPTURED_BUCKET_ELB=""
CAPTURED_SOURCES_JSON=""
FER_RENAMED_COUNT=0
ACCOUNT_ID=""
COLLECTOR_ID=""
COLLECTOR_NAME=""
SOURCES_PATCHED=0
PATCH_FAILURES=0
PERSIST_PARAM_FILE=""
RESUME_PARAMS_FILE=""

cleanup() {
    [[ -n "$TEMP_PARAM_FILE" && -f "$TEMP_PARAM_FILE" ]] && rm -f "$TEMP_PARAM_FILE"
    return 0
}
trap cleanup EXIT

help_text() {
    cat <<EOF

Usage: $0 -d DEPLOYMENT -i ACCESS_ID -k ACCESS_KEY -o ORG_ID -s STACK_NAME -r REGION [OPTIONS]

Zero-data-loss migration from AWSO v2.x to ${TARGET_VERSION}: the v3 stack is deployed while v2.x keeps running, and v2 is deleted last.
Migrates one stack in one region. v2 stays untouched until the v3 stack is up and every pipeline is switched.

Required:
  -d DEPLOYMENT        Sumo Logic deployment (us1, us2, kr, eu, de, au, jp, ca, ch, fed, esc)
  -i ACCESS_ID         Sumo Logic access ID
  -k ACCESS_KEY        Sumo Logic access key (omit to be prompted)
  -o ORG_ID            Sumo Logic org ID
  -s STACK_NAME        Existing AWSO v2.x stack name
  -r REGION            AWS region

Optional:
  -n NEW_STACK_NAME    v3 stack name (default: <STACK_NAME>-v3; must differ from -s)
  -v AWSO_VERSION      2.15, 2.14, 2.13, 2.12 (auto-detected if omitted)
  -p AWS_PROFILE       AWS CLI profile (default: default)
  --repoint-subscriptions YES|NO
                       Phase 9: re-point log group subscription filters from v2 to v3 (default: ask in Phase 9, the answer is kept in the state file). NO skips the scan of the log
                       groups. Logs of groups still on the v2 destination are then lost when v2 is deleted, unless v3's own log
                       group connector (Section7c Existing or Both) subscribes them, so use NO only when that covers every group.
  --install-apps YES|NO  Override Section3aInstallObservabilityApps (default: the value of the v2 stack)
  --dry-run            Show mapped parameters and snapshot summary, change nothing (run this first)
  --resume             Resume an interrupted run (requires --state-file)
  --state-file PATH    State file written by a previous run
  -h, --help

Resume:
  $0 --resume --state-file ./awso_zeroloss_stack_migration_<ts>.json -d kr -i ID -k KEY -o ORG -s OLD -n NEW -r us-west-2

EOF
}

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
    # On macOS, aws is often only in the login shell PATH (installed via brew/pip).
    # On Linux, aws is typically in PATH already so we call it directly.
    if [[ "$(uname)" == "Darwin" ]]; then
        /bin/zsh -l -c 'aws --profile "$1" "${@:2}"' _ "${AWS_PROFILE}" "$@"
    else
        aws --profile "${AWS_PROFILE}" "$@"
    fi
}

sumo_get() {
    # Usage: sumo_get /api/v1/path
    local path="$1"
    curl -s --max-redirs 0 \
        -u "${ACCESS_ID}:${ACCESS_KEY}" \
        -H "Accept: application/json" \
        "${SUMO_API_URL}${path}"
}

sumo_put() {
    # Usage: sumo_put /api/v1/path '{"json":"body"}'
    # Returns the HTTP status code on the last line, response body on preceding lines.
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
    # Usage: sumo_get_with_etag /api/v1/path /tmp/headers_file
    # Writes response headers to header_file; returns body on stdout.
    local path="$1" header_file="$2"
    curl -s --max-redirs 0 \
        -D "$header_file" \
        -u "${ACCESS_ID}:${ACCESS_KEY}" \
        -H "Accept: application/json" \
        "${SUMO_API_URL}${path}"
}

sumo_put_if_match() {
    # Usage: sumo_put_if_match /api/v1/path '{"json":"body"}' '"etag-value"'
    # Returns the HTTP status code on the last line, response body on preceding lines.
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

# Sets COLLECTOR_ID and COLLECTOR_NAME globals to the aws-observability collector for this stack.
# If Section2aAccountAlias is available in STACK_JSON, matches exactly: aws-observability-{alias}-{AccountId}
# Otherwise falls back to: startswith("aws-observability") and endswith("-{AccountId}")
# Returns 0 if found, 1 if not found after paginating all pages.
find_awso_collector() {
    COLLECTOR_ID="" COLLECTOR_NAME=""

    local alias
    alias=$( echo "$STACK_JSON" | jq -r '
        [.Stacks[0].Parameters[] | select(.ParameterKey == "Section2aAccountAlias")]
        | .[0].ParameterValue // ""' 2>/dev/null || echo "" )

    local offset=0
    while true; do
        local page
        page=$( sumo_get "/api/v1/collectors?limit=1000&offset=${offset}" )

        if [[ -n "$alias" && "$alias" != "null" ]]; then
            local expected_name="aws-observability-${alias}-${ACCOUNT_ID}"
            COLLECTOR_ID=$( echo "$page" | jq -r --arg name "$expected_name" '
                [.collectors[] | select(.name == $name)] | .[0].id // ""' )
            if [[ -n "$COLLECTOR_ID" && "$COLLECTOR_ID" != "null" ]]; then
                COLLECTOR_NAME="$expected_name"
                return 0
            fi
        else
            COLLECTOR_ID=$( echo "$page" | jq -r --arg acct "$ACCOUNT_ID" '
                [.collectors[] | select(
                    (.name | startswith("aws-observability")) and
                    (.name | endswith("-" + $acct))
                )] | .[0].id // ""' )
            if [[ -n "$COLLECTOR_ID" && "$COLLECTOR_ID" != "null" ]]; then
                COLLECTOR_NAME=$( echo "$page" | jq -r --arg acct "$ACCOUNT_ID" '
                    [.collectors[] | select(
                        (.name | startswith("aws-observability")) and
                        (.name | endswith("-" + $acct))
                    )] | .[0].name // ""' )
                return 0
            fi
        fi

        local count
        count=$( echo "$page" | jq '.collectors | length' )
        [[ "$count" -lt 1000 ]] && break
        offset=$(( offset + 1000 ))
    done
    return 1
}

# Poll a CF stack until terminal state or timeout.
# Echoes the final status string to stdout; all progress messages go to stderr.
# Returns 0 on success terminal states, 1 on failure/timeout.
wait_for_stack() {
    local stack="$1" timeout="$2"
    local elapsed=0
    while [[ $elapsed -lt $timeout ]]; do
        local out
        out=$( aws_cmd cloudformation describe-stacks --stack-name "${stack}" --region "${REGION}" --output json 2>&1 ) || true

        if grep -q "does not exist" <<< "$out"; then
            echo "DELETE_COMPLETE"; return 0
        fi

        local status
        status=$( echo "$out" | jq -r '.Stacks[0].StackStatus' 2>/dev/null || echo "UNKNOWN" )

        case "$status" in
            CREATE_COMPLETE|UPDATE_COMPLETE|DELETE_COMPLETE)
                echo "$status"; return 0 ;;
            CREATE_FAILED|ROLLBACK_COMPLETE|ROLLBACK_FAILED|\
            UPDATE_ROLLBACK_COMPLETE|UPDATE_ROLLBACK_FAILED|DELETE_FAILED)
                echo "$status"; return 1 ;;
        esac

        # Send progress to stderr so command-substitution callers only capture the final status
        log_info "  Stack status: ${status} (${elapsed}s / ${timeout}s elapsed)" >&2
        sleep $POLL_INTERVAL
        elapsed=$(( elapsed + POLL_INTERVAL ))
    done
    echo "TIMEOUT"; return 1
}

# ============================================================
# State file helpers
# ============================================================
state_init() {
    STATE_FILE="./awso_zeroloss_stack_migration_${RUN_TS:-$( date +%Y%m%d_%H%M%S )}.json"
    echo '{"completed":[],"params":[],"snapshot":{},"temp_trail":"","fer_renamed":0,"old_stack":"","aws_version":""}' > "$STATE_FILE"
    chmod 600 "$STATE_FILE"
    log_info "State file: ${STATE_FILE}"
}

# STATE_PATH is a jq path to the part of STATE_FILE this run works on. Empty = the whole file (this script on its own). The StackSet
# script sets it to one instance's sub-tree, so all instances live in one file. Every read and write of the state goes through
# state_set, state_get and state_jq, never through jq on the file directly.
STATE_PATH=""

# state_set '<jq filter using $v>' '<json value>': the filter is applied to the state (the sub-tree at STATE_PATH)
state_set() {
    local tmp; tmp=$( mktemp /tmp/awso_state_XXXXXX )
    if [[ -z "$STATE_PATH" ]]; then
        jq --argjson v "$2" "$1" "$STATE_FILE" > "$tmp"
    else
        jq --argjson v "$2" "${STATE_PATH} |= ( $1 )" "$STATE_FILE" > "$tmp"
    fi && mv "$tmp" "$STATE_FILE"
    chmod 600 "$STATE_FILE"
}
# state_jq [jq options] '<filter>': the filter is applied to the state (the sub-tree at STATE_PATH), output as jq prints it
state_jq() {
    local filter="${*: -1}" opts=( "${@:1:$#-1}" )
    if [[ -z "$STATE_PATH" ]]; then
        jq "${opts[@]}" "$filter" "$STATE_FILE"
    else
        jq "${opts[@]}" "${STATE_PATH} | ( ${filter} )" "$STATE_FILE"
    fi
}
state_get() { state_jq -r "$1"; }
phase_is_done() { state_jq -e --argjson n "$1" '.completed | index($n) != null' >/dev/null 2>&1; }
phase_mark_done() { state_set '.completed += [$v]' "$1"; }

# run_phase <n> <function>: skips phases completed in a previous run
run_phase() {
    local n="$1" fn="$2"
    if phase_is_done "$n"; then
        log_info "Phase ${n} already completed — skipping."
        return 0
    fi
    "$fn"
    phase_mark_done "$n"
}

# Look up the physical id of a logical resource inside a stack ("" if absent)
cf_physical_id() {
    aws_cmd cloudformation describe-stack-resource --stack-name "$1" \
        --logical-resource-id "$2" --region "${REGION}" --output json 2>/dev/null \
        | jq -r '.StackResourceDetail.PhysicalResourceId // ""' 2>/dev/null || true
}

# Recursively list "<nestedStackName>\t<logicalId>\t<type>\t<physicalId>" for a stack tree
cf_walk_resources() {
    local stack="$1" line
    local res
    res=$( aws_cmd cloudformation list-stack-resources --stack-name "$stack" \
        --region "${REGION}" --output json 2>/dev/null ) || return 0
    echo "$res" | jq -r --arg s "$stack" \
        '.StackResourceSummaries[] | [$s, .LogicalResourceId, .ResourceType, (.PhysicalResourceId // "")] | @tsv'
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        cf_walk_resources "$( echo "$line" | awk -F/ '{print $2}' )"
    done < <( echo "$res" | jq -r '.StackResourceSummaries[]
        | select(.ResourceType == "AWS::CloudFormation::Stack") | .PhysicalResourceId // empty' )
}

# ============================================================
# Phase 0 — Validate
# ============================================================
phase_validate() {
    log_phase "Phase 0: Validate Prerequisites"

    for cmd in jq curl python3; do
        command -v "$cmd" >/dev/null 2>&1 || { log_error "'$cmd' is required but not installed."; exit 1; }
    done
    python3 -c 'import yaml' 2>/dev/null || { log_error "python3 PyYAML is required (pip install pyyaml)."; exit 1; }
    aws_cmd --version >/dev/null 2>&1 || { log_error "aws CLI not found in PATH."; exit 1; }
    log_info "Dependencies: OK"

    case "$DEPLOYMENT" in
        us1|us2|eu|de|au|jp|ca|kr|fed|ch|esc) ;;
        *) log_error "Unknown/unsupported deployment: ${DEPLOYMENT}"; exit 1 ;;
    esac
    SUMO_API_URL=$( get_sumo_api_url "$DEPLOYMENT" )

    if [[ "$NEW_STACK_NAME" == "$STACK_NAME" ]]; then
        log_error "New stack name must differ from the v2 stack name (v2 keeps running during migration). Use -n."
        exit 1
    fi

    local identity_json
    identity_json=$( aws_cmd sts get-caller-identity --region "${REGION}" --output json 2>&1 ) \
        || { log_error "AWS credentials invalid or profile '${AWS_PROFILE}' not found."; exit 1; }
    ACCOUNT_ID=$( echo "$identity_json" | jq -r '.Account' )
    log_info "AWS credentials: OK (account: ${ACCOUNT_ID})"

    local http_code
    http_code=$( curl -s -o /dev/null -w "%{http_code}" -u "${ACCESS_ID}:${ACCESS_KEY}" "${SUMO_API_URL}/api/v1/collectors?limit=1" )
    case "$http_code" in
        200) log_info "Sumo Logic credentials: OK" ;;
        401) log_error "Sumo Logic credentials invalid (HTTP 401)."; exit 1 ;;
        *)   log_error "Sumo Logic API returned HTTP ${http_code}. Check -d."; exit 1 ;;
    esac

    local out
    out=$( aws_cmd cloudformation describe-stacks --stack-name "${STACK_NAME}" --region "${REGION}" --output json 2>&1 ) || {
        if [[ "$RESUME" == true ]]; then
            log_warn "v2 stack '${STACK_NAME}' not found — assuming it was already deleted (resume)."
            [[ -z "$AWSO_VERSION" ]] && AWSO_VERSION="unknown"
            [[ -z "$INSTALL_APPS" ]] && INSTALL_APPS="Yes"   # v2 is gone, pass --install-apps to override
            return 0
        fi
        log_error "Stack '${STACK_NAME}' not found in region '${REGION}'."; exit 1
    }
    STACK_JSON="$out"
    if [[ -z "$INSTALL_APPS" ]]; then
        INSTALL_APPS=$( echo "$STACK_JSON" | jq -r '[.Stacks[0].Parameters[] | select(.ParameterKey == "Section3aInstallObservabilityApps") | .ParameterValue][0] // "Yes"' )
        log_info "Section3aInstallObservabilityApps taken from the v2 stack: ${INSTALL_APPS}"
    fi
    local st; st=$( echo "$STACK_JSON" | jq -r '.Stacks[0].StackStatus' )
    case "$st" in
        CREATE_COMPLETE|UPDATE_COMPLETE|UPDATE_ROLLBACK_COMPLETE) log_info "Stack status: ${st}" ;;
        *) log_error "Stack '${STACK_NAME}' is '${st}'; expected CREATE_COMPLETE/UPDATE_COMPLETE."; exit 1 ;;
    esac

    if aws_cmd cloudformation describe-stacks --stack-name "${NEW_STACK_NAME}" --region "${REGION}" >/dev/null 2>&1 \
       && [[ "$RESUME" != true ]]; then
        log_error "A stack named '${NEW_STACK_NAME}' already exists. Pick another -n or use --resume."
        exit 1
    fi

    if [[ -z "$AWSO_VERSION" ]]; then
        local description detected
        description=$( echo "$STACK_JSON" | jq -r '.Stacks[0].Description // ""' )
        detected=$( echo "$description" | grep -oE 'v2\.[0-9]+\.[0-9]+' | head -1 | sed 's/^v//' | cut -d. -f1-2 ) || true
        if [[ -n "$detected" ]]; then
            AWSO_VERSION="$detected"; _assert_supported_awso_version "$AWSO_VERSION"
        elif echo "$STACK_JSON" | jq -e '[.Stacks[0].Parameters[].ParameterKey]
                | (index("Section10aAppInstallLocation") and index("Section7aLambdaCreateCloudWatchLogsSourceOptions") and index("Section9aAutoEnableS3LogsELBResourcesOptions"))' >/dev/null; then
            AWSO_VERSION="2.15"
            log_warn "Could not detect exact version — assuming v2.15 (use -v to override)."
        else
            log_error "Could not auto-detect source version. Specify with -v."; exit 1
        fi
    fi
    log_info "AWSO version: v${AWSO_VERSION}"

    # FER quota pre-check — fail before anything is changed
    if [[ "$INSTALL_APPS" == "Yes" && "$RESUME" != true ]]; then
        local remaining
        remaining=$( sumo_get "/api/v1/extractionRules/quota" | jq -r '.remaining // 0' )
        if [[ "$remaining" -lt "$AWSO_FER_COUNT" ]]; then
            log_error "FER quota: ${remaining} slots remaining, ${TARGET_VERSION} needs ${AWSO_FER_COUNT} while v2 FERs are kept as backups."
            log_error "Free quota (delete unused FERs) and re-run. Nothing has been changed."
            exit 1
        fi
        log_info "FER quota: ${remaining} remaining (need ${AWSO_FER_COUNT}) ✓"
    fi
    log_info "Validation complete — nothing has been changed yet."
}


# ============================================================
# Phase 2 — Capture Sumo Source Details
# ============================================================
phase_capture() {
    log_phase "Phase 1a: Capture Sumo Source Details"

    # Find the AWSO collector
    if ! find_awso_collector; then
        log_error "Could not find aws-observability collector in Sumo Logic."
        exit 1
    fi
    log_info "Collector: ${COLLECTOR_NAME} (ID: ${COLLECTOR_ID})"

    # Cross-check the collector ID against the CF stack's custom resource.
    # The SumoLogicHostedCollector custom resource in the CreateCommonResources
    # nested stack stores the actual Sumo collector ID as its PhysicalResourceId.
    local cf_nested_stack_id
    cf_nested_stack_id=$( aws_cmd cloudformation list-stack-resources \
        --stack-name "${STACK_NAME}" --region "${REGION}" --output json 2>/dev/null \
        | jq -r '
            .StackResourceSummaries[]
            | select(.LogicalResourceId == "CreateCommonResources")
            | .PhysicalResourceId // ""' )

    if [[ -n "$cf_nested_stack_id" && "$cf_nested_stack_id" != "null" ]]; then
        local cf_collector_id
        # PhysicalResourceId is "SumoLogicHostedCollector/<id>" — strip the prefix
        cf_collector_id=$( aws_cmd cloudformation list-stack-resources \
            --stack-name "${cf_nested_stack_id}" --region "${REGION}" --output json 2>/dev/null \
            | jq -r '
                .StackResourceSummaries[]
                | select(.LogicalResourceId == "SumoLogicHostedCollector")
                | .PhysicalResourceId // ""
                | split("/")[-1]' )

        if [[ -n "$cf_collector_id" && "$cf_collector_id" != "null" ]]; then
            if [[ "$COLLECTOR_ID" == "$cf_collector_id" ]]; then
                log_info "Collector ID cross-check: Sumo API and CF stack agree (${COLLECTOR_ID}) ✓"
            else
                log_warn "Collector ID mismatch!"
                log_warn "  Found via Sumo API: ${COLLECTOR_ID} (${COLLECTOR_NAME})"
                log_warn "  Recorded in CF stack: ${cf_collector_id}"
                log_warn "  The collector found in Sumo Logic does not match the one created by this CF stack."
                log_warn "  This may mean the wrong Sumo credentials were provided, or the collector"
                log_warn "  was recreated outside of CloudFormation."
                while true; do
                    read -r -p "Options: (1) Use Sumo API collector (${COLLECTOR_ID}), (2) Enter correct collector ID, (3) Abort: " _coll_choice
                    case "$_coll_choice" in
                        1)
                            log_info "Using Sumo API collector: ${COLLECTOR_ID}"; break ;;
                        2)
                            read -r -p "Enter correct collector ID: " _manual_id
                            if [[ "$_manual_id" =~ ^[0-9]+$ ]]; then
                                COLLECTOR_ID="$_manual_id"
                                log_info "Using manually provided collector ID: ${COLLECTOR_ID}"; break
                            else
                                log_warn "Invalid collector ID — must be numeric. Try again."
                            fi ;;
                        3)
                            log_error "Migration aborted by user."; exit 1 ;;
                        *)
                            log_warn "Invalid choice. Enter 1, 2, or 3." ;;
                    esac
                done
            fi
        else
            log_warn "Could not read SumoLogicHostedCollector from nested stack — skipping collector cross-check."
        fi
    else
        log_warn "Could not find CreateCommonResources nested stack — skipping collector cross-check."
    fi

    # Fetch all sources on the collector
    CAPTURED_SOURCES_JSON=$( sumo_get "/api/v1/collectors/${COLLECTOR_ID}/sources" )

    # Log the sources of THIS region only. The collector holds the sources of every region of the account, named <type>-<region>,
    # and the run reads, patches and checks only the ones ending in -<region> (the same test as Phase 8b).
    local source_count region_count
    source_count=$( echo "$CAPTURED_SOURCES_JSON" | jq '.sources | length' )
    region_count=$( echo "$CAPTURED_SOURCES_JSON" | jq --arg r "${REGION}" '[.sources[] | select(.name | endswith("-" + $r))] | length' )
    log_info "Sources of ${REGION}: ${region_count} (the collector has ${source_count} in all regions, the others are not touched)"

    local src_id src_name src_type
    while IFS= read -r src_line; do
        src_id=$(   echo "$src_line" | jq -r '.id' )
        src_name=$( echo "$src_line" | jq -r '.name' )
        src_type=$( echo "$src_line" | jq -r '.sourceType' )
        log_info "  [${src_id}] ${src_name} (${src_type})"
    done < <( echo "$CAPTURED_SOURCES_JSON" | jq -c --arg r "${REGION}" '.sources[] | select(.name | endswith("-" + $r))' )

    # Extract bucket names from the S3 sources OF THIS REGION. One collector holds the sources of every region of the account
    # (alb-logs-us-east-1, alb-logs-us-west-1, ...), taking the first match would give the bucket of another region.
    CAPTURED_BUCKET_ALB=$( echo "$CAPTURED_SOURCES_JSON" | jq -r --arg r "${REGION}" '
        [.sources[] | select(.name == "alb-logs-" + $r)
        | .thirdPartyRef.resources[0].path.bucketName // ""][0] // ""' )
    CAPTURED_BUCKET_CLOUDTRAIL=$( echo "$CAPTURED_SOURCES_JSON" | jq -r --arg r "${REGION}" '
        [.sources[] | select(.name == "cloudtrail-logs-" + $r)
        | .thirdPartyRef.resources[0].path.bucketName // ""][0] // ""' )
    CAPTURED_BUCKET_ELB=$( echo "$CAPTURED_SOURCES_JSON" | jq -r --arg r "${REGION}" '
        [.sources[] | select(.name == "classic-lb-logs-" + $r)
        | .thirdPartyRef.resources[0].path.bucketName // ""][0] // ""' )

    # Verify each bucket exists and is accessible
    for bucket in "$CAPTURED_BUCKET_ALB" "$CAPTURED_BUCKET_CLOUDTRAIL" "$CAPTURED_BUCKET_ELB"; do
        if [[ -n "$bucket" ]]; then
            aws_cmd s3api head-bucket --bucket "${bucket}" --region "${REGION}" >/dev/null 2>&1 \
                || log_warn "Bucket '${bucket}' not accessible — proceeding anyway."
        fi
    done

    log_info "ALB bucket:        ${CAPTURED_BUCKET_ALB:-<empty>}"
    log_info "CloudTrail bucket: ${CAPTURED_BUCKET_CLOUDTRAIL:-<empty>}"
    log_info "ELB bucket:        ${CAPTURED_BUCKET_ELB:-<empty>}"

    # Cross-check Sumo bucket names against the CF stack parameters.
    # Sumo is the source of truth — mismatches are warnings only, not errors.
    local cf_bucket_alb cf_bucket_cloudtrail cf_bucket_elb
    cf_bucket_alb=$(        echo "$STACK_JSON" | jq -r '
        [.Stacks[0].Parameters[] | select(.ParameterKey == "Section5dALBS3LogsBucketName")]
        | .[0].ParameterValue // ""' )
    cf_bucket_cloudtrail=$( echo "$STACK_JSON" | jq -r '
        [.Stacks[0].Parameters[] | select(.ParameterKey == "Section6cCloudTrailLogsBucketName")]
        | .[0].ParameterValue // ""' )
    cf_bucket_elb=$(        echo "$STACK_JSON" | jq -r '
        [.Stacks[0].Parameters[] | select(.ParameterKey == "Section9dELBS3LogsBucketName")]
        | .[0].ParameterValue // ""' )

    local mismatch=false
    _check_bucket_mismatch() {
        local label="$1" sumo_val="$2" cf_val="$3"
        if [[ -n "$sumo_val" && -n "$cf_val" && "$sumo_val" != "$cf_val" ]]; then
            log_warn "  ${label}: Sumo='${sumo_val}'  CF='${cf_val}'"
            mismatch=true
        elif [[ -z "$sumo_val" && -n "$cf_val" ]]; then
            log_warn "  ${label}: Sumo source has no bucket configured, but CF stack has '${cf_val}'"
            mismatch=true
        fi
    }
    _check_bucket_mismatch "ALB bucket      " "$CAPTURED_BUCKET_ALB"        "$cf_bucket_alb"
    _check_bucket_mismatch "CloudTrail bkt  " "$CAPTURED_BUCKET_CLOUDTRAIL" "$cf_bucket_cloudtrail"
    _check_bucket_mismatch "ELB bucket      " "$CAPTURED_BUCKET_ELB"        "$cf_bucket_elb"

    if [[ "$mismatch" == true ]]; then
        log_warn "Bucket name mismatch detected between Sumo sources and CF stack parameters."
        log_warn "The Sumo source values above will be used for migration (source of truth)."
        log_warn "Verify the Sumo source configs are correct before proceeding."
    else
        log_info "Bucket cross-check: Sumo sources and CF stack parameters agree."
    fi
}

_is_supported_awso_version() {
    local ver="$1" v
    for v in "${SUPPORTED_AWSO_VERSIONS[@]}"; do
        [[ "$ver" == "$v" ]] && return 0
    done
    return 1
}

_assert_supported_awso_version() {
    local ver="$1"
    if ! _is_supported_awso_version "$ver"; then
        log_error "AWSO version v${ver} is not supported for migration."
        log_error "Supported versions: ${SUPPORTED_AWSO_VERSIONS[*]} → ${TARGET_VERSION#v}"
        log_error "Use -v to specify a supported version, or contact Sumo Logic support."
        exit 1
    fi
}

map_params_v215() {
    local v2_params="$1"
    echo "$v2_params" | jq \
        --arg bucket_alb        "$CAPTURED_BUCKET_ALB" \
        --arg bucket_cloudtrail "$CAPTURED_BUCKET_CLOUDTRAIL" \
        --arg bucket_elb        "$CAPTURED_BUCKET_ELB" \
        --arg install_apps      "$INSTALL_APPS" \
        --arg access_id         "$ACCESS_ID" \
        --arg access_key        "$ACCESS_KEY" \
        '
        # Step 1: Remove Section10 params (not in v3)
        [ .[] | select(
            .ParameterKey != "Section10aAppInstallLocation" and
            .ParameterKey != "Section10bShare"
        )] |

        # Step 2: Rename parameters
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

        # Step 3: Override values
        # For bucket params: only populate if the corresponding create flag is "Yes" —
        # if the source was not installed in v2.x, keep the bucket empty so v3 also skips it.
        (map(select(.ParameterKey == "Section5bALBCreateLogSource")          | .ParameterValue) | first // "No") as $alb_enabled |
        (map(select(.ParameterKey == "Section6aCreateCloudTrailLogSource")   | .ParameterValue) | first // "No") as $ct_enabled  |
        (map(select(.ParameterKey == "Section8bELBCreateLogSource")          | .ParameterValue) | first // "No") as $elb_enabled |

        [ .[] | .ParameterValue = (
            if   .ParameterKey == "Section5dALBS3LogsBucketName"                    then (if $alb_enabled == "Yes" then $bucket_alb        else "" end)
            elif .ParameterKey == "Section6cCloudTrailLogsBucketName"               then (if $ct_enabled  == "Yes" then $bucket_cloudtrail  else "" end)
            elif .ParameterKey == "Section8dELBS3LogsBucketName"                    then (if $elb_enabled == "Yes" then $bucket_elb         else "" end)
            elif .ParameterKey == "Section1eSumoLogicResourceRemoveOnDeleteStack"   then "false"
            elif .ParameterKey == "Section1bSumoLogicAccessID"                      then $access_id
            elif .ParameterKey == "Section1cSumoLogicAccessKey"                     then $access_key
            elif .ParameterKey == "Section3aInstallObservabilityApps"               then $install_apps
            # Clear source URL params — using "create new" mode, not "existing"
            elif .ParameterKey == "Section4cCloudWatchExistingSourceAPIUrl"         then ""
            elif .ParameterKey == "Section5cALBLogsSourceUrl"                       then ""
            elif .ParameterKey == "Section6bCloudTrailLogsSourceUrl"                then ""
            elif .ParameterKey == "Section7bCloudWatchLogsSourceUrl"                then ""
            elif .ParameterKey == "Section8cELBLogsSourceUrl"                       then ""
            else .ParameterValue
            end
        )]
        '
}

map_params_v214() { map_params_v215 "$1"; }
map_params_v213() { map_params_v215 "$1"; }
map_params_v212() { map_params_v215 "$1"; }

# ============================================================
# Phase 1 — Snapshot AWS state (read-only)
# ============================================================
# v2 resource locations discovered once and kept in globals / state
V2_COMMON_STACK=""        # nested stack holding CommonS3Bucket/CommonCloudTrail/...
V2_DLQ_STACK=""           # nested stack holding SumoCWDeadLetterQueue
V2_DLQ_URL=""
V2_TRAIL_NAME=""
V2_DEST_ARN=""
V2_DEST_ROLE=""
V2_DEST_TYPE=""           # firehose | lambda | none
V2_CONNECTOR_RULE=""

snapshot_load_balancers() {
    local albs clbs out="[]" arn name attrs
    albs=$( aws_cmd elbv2 describe-load-balancers --region "${REGION}" --output json 2>/dev/null \
        | jq -r '.LoadBalancers[]?.LoadBalancerArn' ) || albs=""
    while IFS= read -r arn; do
        [[ -z "$arn" ]] && continue
        attrs=$( aws_cmd elbv2 describe-load-balancer-attributes --load-balancer-arn "$arn" \
            --region "${REGION}" --output json | jq -c '[.Attributes[] | select(.Key | startswith("access_logs.s3"))]' )
        out=$( echo "$out" | jq -c --arg id "$arn" --argjson a "$attrs" '. + [{"kind":"alb","id":$id,"attrs":$a}]' )
    done <<< "$albs"
    clbs=$( aws_cmd elb describe-load-balancers --region "${REGION}" --output json 2>/dev/null \
        | jq -r '.LoadBalancerDescriptions[]?.LoadBalancerName' ) || clbs=""
    while IFS= read -r name; do
        [[ -z "$name" ]] && continue
        attrs=$( aws_cmd elb describe-load-balancer-attributes --load-balancer-name "$name" \
            --region "${REGION}" --output json | jq -c '.LoadBalancerAttributes.AccessLog')
        out=$( echo "$out" | jq -c --arg id "$name" --argjson a "$attrs" '. + [{"kind":"clb","id":$id,"attrs":$a}]' )
    done <<< "$clbs"
    echo "$out"
}

snapshot_buckets() {
    local out="{}" b policy notif
    for b in "$CAPTURED_BUCKET_ALB" "$CAPTURED_BUCKET_CLOUDTRAIL" "$CAPTURED_BUCKET_ELB"; do
        [[ -z "$b" ]] && continue
        echo "$out" | jq -e --arg b "$b" 'has($b)' >/dev/null && continue
        policy=$( aws_cmd s3api get-bucket-policy --bucket "$b" --region "${REGION}" --query Policy --output text 2>/dev/null || echo "" )
        [[ -z "$policy" || "$policy" == "None" ]] && policy="null"
        notif=$( aws_cmd s3api get-bucket-notification-configuration --bucket "$b" --region "${REGION}" --output json 2>/dev/null || echo '{}' )
        [[ -z "$notif" ]] && notif='{}'
        out=$( echo "$out" | jq -c --arg b "$b" --argjson p "$policy" --argjson n "$notif" '. + {($b):{"policy":$p,"notification":$n}}' )
    done
    echo "$out"
}

# Discover v2 nested resources, destination and subscription filters
snapshot_v2_resources() {
    local tsv
    tsv=$( cf_walk_resources "${STACK_NAME}" )
    V2_COMMON_STACK=$( echo "$tsv" | awk -F'\t' '$2=="CommonCloudTrail"||$2=="CommonS3Bucket"{print $1; exit}' )
    V2_DLQ_STACK=$(    echo "$tsv" | awk -F'\t' '$2=="SumoCWDeadLetterQueue"{print $1; exit}' )
    V2_DLQ_URL=$(      echo "$tsv" | awk -F'\t' '$2=="SumoCWDeadLetterQueue"{print $4; exit}' )
    V2_TRAIL_NAME=$(   echo "$tsv" | awk -F'\t' '$2=="CommonCloudTrail"{print $4; exit}' )
    V2_CONNECTOR_RULE=$( echo "$tsv" | awk -F'\t' '$2=="SumoLogGroupLambdaEventRule" || $2=="SumoLogGroupLambdaConnectorLambdaTrigger"{print $4; exit}' )

    local fh_stream fh_role lam_arn
    fh_stream=$( echo "$tsv" | awk -F'\t' '$2=="KinesisLogsDeliveryStream"{print $4; exit}' )
    fh_role=$(   echo "$tsv" | awk -F'\t' '$2=="KinesisLogsRole"{print $4; exit}' )
    lam_arn=$(   echo "$tsv" | awk -F'\t' '$2=="SumoCWLogsLambda"{print $4; exit}' )
    if [[ -n "$fh_stream" ]]; then
        V2_DEST_TYPE="firehose"
        V2_DEST_ARN="arn:aws:firehose:${REGION}:${ACCOUNT_ID}:deliverystream/${fh_stream}"
        [[ -n "$fh_role" ]] && V2_DEST_ROLE="arn:aws:iam::${ACCOUNT_ID}:role/${fh_role}"
    elif [[ -n "$lam_arn" ]]; then
        V2_DEST_TYPE="lambda"
        V2_DEST_ARN=$( aws_cmd lambda get-function --function-name "$lam_arn" --region "${REGION}" \
            --query Configuration.FunctionArn --output text 2>/dev/null || echo "" )
    else
        V2_DEST_TYPE="none"
    fi
    log_info "v2 common stack:   ${V2_COMMON_STACK:-<none>}"
    log_info "v2 trail:          ${V2_TRAIL_NAME:-<none>}"
    log_info "v2 DLQ:            ${V2_DLQ_URL:-<none>}"
    log_info "v2 CW destination: ${V2_DEST_TYPE} ${V2_DEST_ARN}"
    log_info "v2 connector rule: ${V2_CONNECTOR_RULE:-<none>}"
}

snapshot_trail() {
    [[ -z "$V2_TRAIL_NAME" ]] && { echo 'null'; return; }
    local t sel ins
    t=$( aws_cmd cloudtrail get-trail --name "$V2_TRAIL_NAME" --region "${REGION}" --output json 2>/dev/null | jq -c '.Trail' ) || { echo 'null'; return; }
    sel=$( aws_cmd cloudtrail get-event-selectors --trail-name "$V2_TRAIL_NAME" --region "${REGION}" --output json 2>/dev/null || echo '{}' )
    echo "$t" | jq -c --argjson s "$sel" '. + {"_selectors":$s}'
}

snapshot_filters() {
    [[ "$V2_DEST_TYPE" == "none" || -z "$V2_DEST_ARN" ]] && { echo '[]'; return; }
    local out="[]" lg page
    while IFS= read -r lg; do
        [[ -z "$lg" ]] && continue
        page=$( aws_cmd logs describe-subscription-filters --log-group-name "$lg" --region "${REGION}" --output json 2>/dev/null \
            | jq -c --arg lg "$lg" --arg d "$V2_DEST_ARN" \
              '[.subscriptionFilters[]? | select(.destinationArn == $d) | {logGroup:$lg, filterName, filterPattern, destinationArn, roleArn}]' ) || continue
        out=$( echo "$out $page" | jq -cs 'add' )
    done < <( aws_cmd logs describe-log-groups --region "${REGION}" --query 'logGroups[].logGroupName' --output text | tr '\t' '\n' )
    echo "$out"
}

phase_snapshot() {
    log_phase "Phase 1: Snapshot AWS State (read-only)"
    phase_capture
    snapshot_v2_resources

    local lbs buckets trail filters now
    log_info "Snapshotting load balancer access-log attributes..."
    lbs=$( snapshot_load_balancers )
    log_info "  $( echo "$lbs" | jq 'length' ) load balancer(s)"
    log_info "Snapshotting bucket policies and notifications..."
    buckets=$( snapshot_buckets )
    log_info "Snapshotting v2 trail..."
    trail=$( snapshot_trail )
    # The per log group scan (one describe call per log group) is left to Phase 9, whose sweep finds every filter that
    # still targets the v2 destination at the moment it re-points it. A region with thousands of log groups would
    # otherwise be read twice. The state file keeps an empty list so a state file from an earlier run still has the key.
    filters='[]'
    log_info "Subscription filters: not scanned here, Phase 9 finds and re-points every filter on the v2 destination."
    now=$( date -u +%s )

    local snap
    snap=$( jq -nc --argjson lbs "$lbs" --argjson b "$buckets" --argjson t "$trail" --argjson f "$filters" \
        --arg dt "$V2_DEST_TYPE" --arg da "$V2_DEST_ARN" --arg dr "$V2_DEST_ROLE" \
        --arg dlq "$V2_DLQ_URL" --arg rule "$V2_CONNECTOR_RULE" --arg common "$V2_COMMON_STACK" \
        --arg dlqstack "$V2_DLQ_STACK" --argjson ts "$now" \
        '{lbs:$lbs,buckets:$b,trail:$t,filters:$f,v2_dest:{type:$dt,arn:$da,role:$dr},
          dlq_url:$dlq,connector_rule:$rule,common_stack:$common,dlq_stack:$dlqstack,ts:$ts}' )
    state_set '.snapshot = $v' "$snap"

    # Warn about foreign S3 notifications v3 will remove (loss point 11)
    local b
    for b in "$CAPTURED_BUCKET_ALB" "$CAPTURED_BUCKET_CLOUDTRAIL" "$CAPTURED_BUCKET_ELB"; do
        [[ -z "$b" ]] && continue
        echo "$buckets" | jq -r --arg b "$b" '.[$b].notification.TopicConfigurations[]?
            | select(.Events[]? | test("^s3:ObjectCreated:(Put|\\*)$")) | .TopicArn' \
          | sort -u | while IFS= read -r t; do
            [[ -n "$t" ]] && log_warn "  Bucket ${b}: existing ObjectCreated notification → ${t} (v3 may remove it if not AWSO's)"
        done
    done
    log_info "Snapshot saved to state file."
}

# ============================================================
# Phase 2 — Map parameters + confirm
# ============================================================
# Print the mapped parameters in template order (Section1a ... Section9b), secrets masked.
print_mapped_params() {
    echo "$1" | jq -r 'sort_by(.ParameterKey)[]
        | "  \(.ParameterKey): \(if (.ParameterKey | test("AccessKey|AccessID")) then "***" else .ParameterValue end)"'
}

phase_map_and_confirm() {
    log_phase "Phase 2: Map Parameters and Confirm"

    local v2_params v300_params
    v2_params=$( echo "$STACK_JSON" | jq '.Stacks[0].Parameters' )
    v300_params=$( map_params_v215 "$v2_params" )
    if [[ "$( echo "$v300_params" | jq 'length' )" -eq 0 ]]; then
        log_error "Parameter mapping produced an empty array."; exit 1
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_info "──── DRY RUN: Mapped Parameters ────"
        print_mapped_params "$v300_params"
        log_info "──── DRY RUN: Snapshot summary ────"
        state_jq -r '.snapshot | "  LBs: \(.lbs|length)  filters: scanned in Phase 9  trail: \(.trail.Name // "none")  dest: \(.v2_dest.type)  dlq: \(.dlq_url)"'
        log_info "──── DRY RUN complete. No changes made. ────"
        rm -f "$STATE_FILE"
        exit 0
    fi
    state_set '.params = $v' "$v300_params"
    state_set '.old_stack = $v' "\"${STACK_NAME}\""

    echo ""
    log_info "Parameters for ${NEW_STACK_NAME} (${TARGET_VERSION}):"
    print_mapped_params "$v300_params"
    echo ""
    log_info "  Old stack (v${AWSO_VERSION}, stays running until phase 12): ${STACK_NAME}"
    log_info "  New stack (${TARGET_VERSION}): ${NEW_STACK_NAME}   Region: ${REGION}   Account: ${ACCOUNT_ID}"
    log_info "  Collector: ${COLLECTOR_NAME} (${COLLECTOR_ID})"
    log_info "  Buckets: ALB=${CAPTURED_BUCKET_ALB:-<none>} CT=${CAPTURED_BUCKET_CLOUDTRAIL:-<none>} ELB=${CAPTURED_BUCKET_ELB:-<none>}"
    echo ""
    log_warn "Changes that will be made (v2 keeps delivering until the end):"
    log_warn "  3. Set RemoveOnDeleteStack=false on '${STACK_NAME}'"
    log_warn "  4. Add DeletionPolicy: Retain to v2 bucket, bucket policy, DLQ and auto-enable resources"
    [[ "$INSTALL_APPS" == "Yes" ]] && log_warn "  5. Rename+disable ${#AWSO_FER_NAMES[@]} FERs, delete ${#AWSO_METRIC_RULES[@]} metric rules"
    log_warn "  6. Check the v2 CloudTrail trail is logging (v3 creates its own trail, named from the stack id)"
    log_warn "  7-8. Deploy '${NEW_STACK_NAME}', patch Sumo source role ARNs"
    if [[ -z "$REPOINT_SUBSCRIPTIONS" ]]; then
        log_warn "  9-10. Ask in Phase 9 whether to re-point subscription filters to v3 (--repoint-subscriptions answers it), drain v2 Firehose/DLQ"
    elif [[ "$REPOINT_SUBSCRIPTIONS" == "Yes" ]]; then
        log_warn "  9-10. Re-point subscription filters to v3, drain v2 Firehose/DLQ"
    else
        log_warn "  9-10. SKIPPED re-pointing of subscription filters (--repoint-subscriptions No), only the v2 DLQ is drained."
        log_warn "        Log groups still on the v2 destination lose their logs when v2 is deleted unless v3's connector subscribes them."
    fi
    log_warn "  12. Delete '${STACK_NAME}' (bucket and policy retained)"
    echo ""
    read -r -p "Proceed with migration? Type 'yes' to continue: " confirm
    [[ "$confirm" == "yes" ]] || { log_info "Aborted by user."; exit 0; }
}

# ============================================================
# Phase 3 — RemoveOnDeleteStack=false
# ============================================================
phase_ensure_remove_on_delete() {
    log_phase "Phase 3: Ensure RemoveOnDeleteStack=false"

    local remove_on_delete
    remove_on_delete=$( echo "$STACK_JSON" | jq -r '
        .Stacks[0].Parameters[]
        | select(.ParameterKey == "Section1eSumoLogicResourceRemoveOnDeleteStack")
        | .ParameterValue' )

    if [[ "$remove_on_delete" == "false" ]]; then
        log_info "RemoveOnDeleteStack: false — Sumo resources will be preserved on delete"
        return 0
    fi

    log_info "RemoveOnDeleteStack is '${remove_on_delete}' — updating to 'false'..."
    local update_params_file
    update_params_file=$( mktemp /tmp/awso_update_params_XXXXXX )
    echo "$STACK_JSON" | jq \
        --arg access_id  "$ACCESS_ID" \
        --arg access_key "$ACCESS_KEY" \
        '[.Stacks[0].Parameters[]
        | if   .ParameterKey == "Section1eSumoLogicResourceRemoveOnDeleteStack"
          then {"ParameterKey": .ParameterKey, "ParameterValue": "false"}
          elif .ParameterKey == "Section1bSumoLogicAccessID"
          then {"ParameterKey": .ParameterKey, "ParameterValue": $access_id}
          elif .ParameterKey == "Section1cSumoLogicAccessKey"
          then {"ParameterKey": .ParameterKey, "ParameterValue": $access_key}
          else {"ParameterKey": .ParameterKey, "UsePreviousValue": true}
          end]' > "$update_params_file"

    aws_cmd cloudformation update-stack \
        --stack-name "${STACK_NAME}" \
        --region "${REGION}" \
        --use-previous-template \
        --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
        --parameters "file://${update_params_file}" \
        >/dev/null || { rm -f "$update_params_file"; log_error "Stack update failed. Check your IAM permissions and stack state."; exit 1; }
    rm -f "$update_params_file"

    log_info "Waiting for stack update to complete (timeout: ${UPDATE_TIMEOUT}s)..."
    local update_status
    update_status=$( wait_for_stack "$STACK_NAME" "$UPDATE_TIMEOUT" ) || true
    if [[ "$update_status" != "UPDATE_COMPLETE" ]]; then
        log_error "Stack update ended with status: ${update_status}"; exit 1
    fi
    log_info "Stack updated. RemoveOnDeleteStack is now false."

    # Re-fetch updated stack JSON
    STACK_JSON=$( aws_cmd cloudformation describe-stacks --stack-name "${STACK_NAME}" --region "${REGION}" --output json )
}

# ============================================================
# Phase 4 — Protect v2 (DeletionPolicy: Retain)
# ============================================================
PROTECT_LOGICAL_IDS=("CommonS3Bucket" "CommonBucketPolicy" "SumoCWDeadLetterQueue" "ExistingAWSResources")

# Convert a template body (YAML/JSON) on stdin to JSON on stdout, preserving CFN short-form tags
cfn_to_json() {
    python3 -c '
import sys, json, yaml
class L(yaml.SafeLoader): pass
def multi(loader, suffix, node):
    if isinstance(node, yaml.ScalarNode): val = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode): val = loader.construct_sequence(node, deep=True)
    else: val = loader.construct_mapping(node, deep=True)
    name = "Ref" if suffix == "Ref" else ("Fn::" + suffix)
    if suffix == "GetAtt" and isinstance(val, str): val = val.split(".", 1)
    if suffix == "Condition": name = "Condition"
    return {name: val}
L.add_multi_constructor("!", multi)
d = sys.stdin.read()
try: print(json.dumps(json.loads(d)))
except ValueError: print(json.dumps(yaml.load(d, Loader=L)))
'
}

phase_protect_v2() {
    log_phase "Phase 4: Protect v2 Resources (DeletionPolicy: Retain)"

    local tsv upload_bucket
    tsv=$( cf_walk_resources "${STACK_NAME}" )
    upload_bucket="${CAPTURED_BUCKET_ALB:-${CAPTURED_BUCKET_CLOUDTRAIL:-$CAPTURED_BUCKET_ELB}}"
    if [[ -z "$upload_bucket" ]]; then
        upload_bucket=$( echo "$tsv" | awk -F'\t' '$2=="CommonS3Bucket"{print $4; exit}' )
    fi
    if [[ -z "$upload_bucket" ]]; then
        log_error "No S3 bucket available to stage patched templates (need an AWSO bucket)."; exit 1
    fi

    # Group target logical IDs by owning stack
    local stacks
    stacks=$( echo "$tsv" | awk -F'\t' -v ids="$(IFS='|'; echo "${PROTECT_LOGICAL_IDS[*]}")" \
        'BEGIN{n=split(ids,a,"|"); for(i=1;i<=n;i++) w[a[i]]=1} ($2 in w){print $1}' | sort -u )
    if [[ -z "$stacks" ]]; then
        log_info "No v2 resources require protection."; return 0
    fi

    local stk ids tmpl patched key url caps params
    while IFS= read -r stk; do
        [[ -z "$stk" ]] && continue
        ids=$( echo "$tsv" | awk -F'\t' -v s="$stk" '$1==s{print $2}' \
            | grep -xE "$(IFS='|'; echo "${PROTECT_LOGICAL_IDS[*]}")" | paste -sd, - )
        log_info "Stack ${stk}: retaining [${ids}]"

        tmpl=$( aws_cmd cloudformation get-template --stack-name "$stk" --template-stage Original \
            --region "${REGION}" --query TemplateBody --output json ) \
            || { log_error "get-template failed for ${stk}. v2 is untouched."; exit 1; }
        # TemplateBody is a JSON object, or a JSON string containing YAML
        if [[ "$( echo "$tmpl" | jq -r type )" == "string" ]]; then
            patched=$( echo "$tmpl" | jq -r . | cfn_to_json )
        else
            patched="$tmpl"
        fi
        patched=$( echo "$patched" | jq -c --arg ids "$ids" \
            '($ids | split(",")) as $l
             | reduce $l[] as $i (.; if .Resources[$i] then .Resources[$i].DeletionPolicy = "Retain" else . end)' )

        key="awso-migration/${STACK_NAME}/${stk}.json"
        echo "$patched" > "/tmp/awso_protect_${stk}.json"
        aws_cmd s3 cp "/tmp/awso_protect_${stk}.json" "s3://${upload_bucket}/${key}" --region "${REGION}" >/dev/null \
            || { log_error "Upload failed for ${stk}. v2 is untouched."; exit 1; }
        rm -f "/tmp/awso_protect_${stk}.json"
        state_set '.protect_keys += [$v]' "\"s3://${upload_bucket}/${key}\"" 2>/dev/null \
            || state_set '. + {protect_keys:[$v]}' "\"s3://${upload_bucket}/${key}\""

        url="https://${upload_bucket}.s3.${REGION}.amazonaws.com/${key}"
        params=$( aws_cmd cloudformation describe-stacks --stack-name "$stk" --region "${REGION}" --output json \
            | jq -c '[.Stacks[0].Parameters[]? | {ParameterKey, UsePreviousValue:true}]' )
        caps=$( aws_cmd cloudformation describe-stacks --stack-name "$stk" --region "${REGION}" --output json \
            | jq -r '.Stacks[0].Capabilities // [] | join(" ")' )
        [[ -z "$caps" ]] && caps="CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND"

        local pf; pf=$( mktemp /tmp/awso_protect_params_XXXXXX )
        echo "$params" > "$pf"
        # shellcheck disable=SC2086
        aws_cmd cloudformation update-stack --stack-name "$stk" --template-url "$url" \
            --parameters "file://${pf}" --capabilities $caps --region "${REGION}" >/dev/null 2> /tmp/awso_protect_err || {
            if grep -q "No updates are to be performed" /tmp/awso_protect_err; then
                log_info "  No update needed for ${stk}."
            else
                cat /tmp/awso_protect_err | tee -a "$LOG_FILE"
                rm -f "$pf"
                log_error "Protect update failed for ${stk}. v2 is still running; nothing lost."; exit 1
            fi
        }
        rm -f "$pf" /tmp/awso_protect_err

        local st; st=$( wait_for_stack "$stk" "$UPDATE_TIMEOUT" ) || true
        if [[ "$st" != "UPDATE_COMPLETE" && "$st" != "CREATE_COMPLETE" ]]; then
            log_error "Protect update on ${stk} ended with ${st}. v2 may be rolling back; check CloudFormation."; exit 1
        fi

        # Verify the policy is now in the deployed template
        local verify
        verify=$( aws_cmd cloudformation get-template --stack-name "$stk" --template-stage Original \
            --region "${REGION}" --query TemplateBody --output json )
        [[ "$( echo "$verify" | jq -r type )" == "string" ]] && verify=$( echo "$verify" | jq -r . | cfn_to_json )
        local missing
        # The template is the input and each logical id is bound to $i, a bare "." inside select() would be the id
        # string and jq would fail. A jq failure is reported as such and is not turned into a resource name.
        if ! missing=$( echo "$verify" | jq -r --arg ids "$ids" \
            '($ids|split(",")) as $l | [$l[] as $i | select(.Resources[$i].DeletionPolicy != "Retain") | $i] | join(",")' 2>&1 ); then
            log_error "Could not check DeletionPolicy in ${stk}: ${missing}. Aborting; v2 untouched."; exit 1
        fi
        if [[ -n "$missing" ]]; then
            log_error "DeletionPolicy not applied to: ${missing} in ${stk}. Aborting; v2 untouched."; exit 1
        fi
        log_info "  ${stk}: DeletionPolicy=Retain verified ✓"
    done <<< "$stacks"
}

# ============================================================
# Phase 5 — FER + metric rule cleanup
# ============================================================
# Fetch all FERs with pagination, return JSON array
fetch_all_fers() {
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
    log_phase "Phase 5a: FER Cleanup"

    if [[ "$INSTALL_APPS" != "Yes" ]]; then
        log_info "Apps not enabled (--install-apps ${INSTALL_APPS}) — ${TARGET_VERSION} will not create FERs; skipping FER cleanup."
        return 0
    fi

    # In resume mode, check if FERs were already renamed in a previous run
    if [[ "$RESUME" == true ]]; then
        log_info "Resume mode — checking if FER cleanup was already done..."
        local all_fers_check
        all_fers_check=$( fetch_all_fers )
        local fer_names_check
        fer_names_check=$( printf '%s\n' "${AWSO_FER_NAMES[@]}" | jq -R . | jq -s . )
        local active_count
        active_count=$( echo "$all_fers_check" | jq --argjson names "$fer_names_check" \
            '[ .[] | select(.name as $n | $names | index($n) != null) ] | length' )
        if [[ "$active_count" -eq 0 ]]; then
            log_info "No active AWSO FERs found — cleanup already done in previous run. Skipping."
            return 0
        fi
        log_info "Found ${active_count} active AWSO FER(s) — proceeding with cleanup."
    fi

    # Check FER quota
    local quota_response
    quota_response=$( sumo_get "/api/v1/extractionRules/quota" )
    local quota remaining
    quota=$( echo "$quota_response" | jq -r '.quota' )
    remaining=$( echo "$quota_response" | jq -r '.remaining' )
    log_info "FER quota: ${quota} total, ${remaining} remaining"

    # Fetch all FERs and find exact AWSO matches
    log_info "Fetching existing FERs..."
    local all_fers
    all_fers=$( fetch_all_fers )

    # Build jq-compatible array of known AWSO FER names for exact matching
    local fer_names_json
    fer_names_json=$( printf '%s\n' "${AWSO_FER_NAMES[@]}" | jq -R . | jq -s . )

    local matched_fers
    matched_fers=$( echo "$all_fers" | jq --argjson names "$fer_names_json" \
        '[ .[] | select(.name as $n | $names | index($n) != null) ]' )

    local matched_count
    matched_count=$( echo "$matched_fers" | jq 'length' )
    log_info "Found ${matched_count} AWSO FER(s) to handle."

    if [[ "$matched_count" -eq 0 ]]; then
        log_info "No AWSO FERs found — nothing to clean up."; return 0
    fi

    # Decision: can we rename+keep without exceeding quota?
    # After rename, v3 needs to create AWSO_FER_COUNT new FERs.
    # Current state: old FERs still count toward quota (remaining reflects available slots).
    # After rename: old FERs still exist (same count), v3 needs AWSO_FER_COUNT more slots.
    # So we need: remaining >= AWSO_FER_COUNT (slots for v3's new FERs)
    if [[ "$remaining" -ge "$AWSO_FER_COUNT" ]]; then
        log_info "Quota allows rename — auto-renaming ${matched_count} AWSO FER(s) to v215_backup_* and disabling..."

        # Build set of all existing FER names to detect already-renamed ones (partial resume)
        local all_fer_names
        all_fer_names=$( echo "$all_fers" | jq -r '.[].name' )

        local fer_id fer_name fer_scope fer_parse
        while IFS= read -r fer_json; do
            fer_id=$(    echo "$fer_json" | jq -r '.id' )
            fer_name=$(  echo "$fer_json" | jq -r '.name' )
            fer_scope=$( echo "$fer_json" | jq -r '.scope' )
            fer_parse=$( echo "$fer_json" | jq -r '.parseExpression' )

            local new_name="v215_backup_${fer_name}"

            # Skip if backup name already exists — this FER was renamed in a previous partial run
            if grep -qx "$new_name" <<< "$all_fer_names"; then
                log_info "  Already renamed: ${fer_name} → ${new_name} (skipping)"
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
                log_error "  Response: $( echo "$put_response" | sed '$d' )"
                exit 1
            fi
            log_info "  Renamed: ${fer_name} → ${new_name} (disabled)"
            FER_RENAMED_COUNT=$(( FER_RENAMED_COUNT + 1 ))
        done < <( echo "$matched_fers" | jq -c '.[]' )

        log_info "FER cleanup complete. ${FER_RENAMED_COUNT} FER(s) renamed and disabled."
    else
        # Not enough quota — prompt for manual cleanup
        log_warn "FER quota too low to rename and keep old FERs."
        log_warn "Remaining slots: ${remaining}. ${TARGET_VERSION} needs: ${AWSO_FER_COUNT}."
        log_warn ""
        log_warn "The following AWSO FERs must be manually deleted or renamed before deploying ${TARGET_VERSION}:"
        echo ""
        echo "$matched_fers" | jq -r '.[] | "  \(.id)  \(.name)"' | tee -a "$LOG_FILE"
        echo ""
        log_warn "v2 is still running. State file: ${STATE_FILE}"
        log_warn ""
        log_warn "After cleaning up the FERs, resume the migration with:"
        echo ""
        echo -e "${GREEN}  $0 --resume --state-file ${STATE_FILE} \\
      -d ${DEPLOYMENT} -i ${ACCESS_ID} -k '***' -o ${ORG_ID} \\
      -s ${STACK_NAME} -n ${NEW_STACK_NAME} -r ${REGION} -p ${AWS_PROFILE}${NC}"
        echo ""
        exit 2
    fi
}

# ============================================================
# Phase 8 — Metric Rules Cleanup
# ============================================================
phase_metric_rules_cleanup() {
    log_phase "Phase 5b: Metric Rules Cleanup"

    if [[ "$INSTALL_APPS" != "Yes" ]]; then
        log_info "Apps not enabled (--install-apps ${INSTALL_APPS}) — ${TARGET_VERSION} will not create Metric Rules; skipping Metric Rules cleanup."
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
            *)   log_warn "  Unexpected response (HTTP ${http_code}): ${rule_name}"; skipped=$(( skipped + 1 )) ;;
        esac
    done

    log_info "Metric rules cleanup complete. ${deleted} deleted, ${skipped} skipped."
}

phase_cleanup_fer_metric() {
    phase_fer_cleanup
    phase_metric_rules_cleanup
    state_set '.fer_renamed = $v' "${FER_RENAMED_COUNT}"
}

# ============================================================
# Phase 6 — CloudTrail hand-off
# ============================================================
# Stops the run when v2 owns a trail and the target template would try to create one with the same name. Called before the first
# change to v2 (Phase 3), and again by Phase 6 as a backstop for a resumed run. It reads the nested resources template of the target
# version and looks for the stack id in TrailName, the flag only turns the check off.
assert_trail_name_does_not_collide() {
    [[ "$( state_get '.snapshot.trail' )" == "null" ]] && return 0
    [[ "$TARGET_HAS_UNIQUE_TRAIL_NAME" == "true" ]] || return 0
    local nested_url resources
    nested_url="${V3_TEMPLATE_URL%/*}/resources.template.yaml"
    resources=$( curl -s -f -m 60 "$nested_url" ) || {
        log_error "Could not read ${nested_url} to check the CloudTrail trail name. v2 has not been changed."; exit 1; }
    # the TrailName block of CommonCloudTrail: the unique name splits the stack id (AWS::StackId)
    local trail_block
    trail_block=$( awk '/^  CommonCloudTrail:/{p=1} p&&/TrailName:/{t=1} t{print} t&&/^$/{exit}' <<< "$resources" )
    if ! grep -q 'AWS::StackId' <<< "$trail_block"; then
        log_error "The target template (${nested_url}) still names its trail Aws-Observability-<alias> like v2, so v3 cannot create it"
        log_error "while the v2 stack owns that name. Upload the 3.1.0 templates with the stack id trail name first. v2 has not been changed."
        exit 1
    fi
    log_info "Target template names its trail from the stack id, no clash with v2's trail ✓"
}

phase_trail_handoff() {
    log_phase "Phase 6: Check v2 CloudTrail Trail"

    local trail; trail=$( state_get '.snapshot.trail' )
    if [[ "$trail" == "null" ]]; then
        log_info "v2 does not own a CloudTrail trail — nothing to check."; return 0
    fi
    assert_trail_name_does_not_collide
    local v2_name; v2_name=$( state_get '.snapshot.trail.Name' )

    # Nothing is created or deleted here. The trail template names the trail from the stack id
    # (Aws-Observability-<alias>-<first part of the stack GUID>, resources.template.yaml in 3.1.0), so v3's trail does not collide
    # with v2's Aws-Observability-<alias>. Both trails write to the same bucket while v3 deploys (duplicate events, no gap),
    # and v2's trail goes away with the v2 stack in Phase 12, after the Phase 11 gate has seen a trail of v3 logging.
    if ! aws_cmd cloudtrail get-trail --name "$v2_name" --region "${REGION}" >/dev/null 2>&1; then
        log_error "v2 trail '${v2_name}' does not exist. It must exist and be logging until v3 has its own trail."
        log_error "Recreate it with the settings saved in the state file (.snapshot.trail), then re-run with --resume."; exit 1
    fi
    local logging
    logging=$( aws_cmd cloudtrail get-trail-status --name "$v2_name" --region "${REGION}" --query IsLogging --output text 2>/dev/null )
    if [[ "$logging" != "True" ]]; then
        log_error "v2 trail '${v2_name}' is not logging. Start it (aws cloudtrail start-logging) and re-run with --resume."; exit 1
    fi
    log_info "v2 trail '${v2_name}' is logging ✓ (stays until v3's trail is logging, removed with the v2 stack in Phase 12)"
}

# ============================================================
# Restore helpers (used on failure and in post-delete repair)
# ============================================================
restore_lb_attributes() {
    local item kind id n i
    n=$( state_get '.snapshot.lbs | length' )
    for (( i=0; i<n; i++ )); do
        item=$( state_get ".snapshot.lbs[$i] | tojson" )
        kind=$( echo "$item" | jq -r '.kind' ); id=$( echo "$item" | jq -r '.id' )
        if [[ "$kind" == "alb" ]]; then
            local want cur
            want=$( echo "$item" | jq -c '.attrs' )
            cur=$( aws_cmd elbv2 describe-load-balancer-attributes --load-balancer-arn "$id" --region "${REGION}" --output json \
                | jq -c '[.Attributes[] | select(.Key | startswith("access_logs.s3"))]' )
            if [[ "$( echo "$want" | jq -S 'sort_by(.Key)' )" != "$( echo "$cur" | jq -S 'sort_by(.Key)' )" ]]; then
                log_warn "  Restoring ALB access-log attributes: ${id}"
                aws_cmd elbv2 modify-load-balancer-attributes --load-balancer-arn "$id" --region "${REGION}" \
                    --attributes "$want" >/dev/null || log_warn "    restore failed for ${id}"
            fi
        else
            local want_c cur_c
            want_c=$( echo "$item" | jq -cS '.attrs' )
            cur_c=$( aws_cmd elb describe-load-balancer-attributes --load-balancer-name "$id" --region "${REGION}" --output json \
                | jq -cS '.LoadBalancerAttributes.AccessLog' )
            if [[ "$want_c" != "$cur_c" ]]; then
                log_warn "  Restoring CLB access-log attributes: ${id}"
                aws_cmd elb modify-load-balancer-attributes --load-balancer-name "$id" --region "${REGION}" \
                    --load-balancer-attributes "{\"AccessLog\":${want_c}}" >/dev/null || log_warn "    restore failed for ${id}"
            fi
        fi
    done
}

# Prints the number of LBs whose attributes differ from the snapshot
count_lb_drift() {
    local n i item kind id drift=0
    n=$( state_get '.snapshot.lbs | length' )
    for (( i=0; i<n; i++ )); do
        item=$( state_get ".snapshot.lbs[$i] | tojson" )
        kind=$( echo "$item" | jq -r '.kind' ); id=$( echo "$item" | jq -r '.id' )
        if [[ "$kind" == "alb" ]]; then
            [[ "$( echo "$item" | jq -cS '.attrs | sort_by(.Key)' )" == \
               "$( aws_cmd elbv2 describe-load-balancer-attributes --load-balancer-arn "$id" --region "${REGION}" --output json \
                    | jq -cS '[.Attributes[] | select(.Key | startswith("access_logs.s3"))] | sort_by(.Key)' )" ]] || drift=$(( drift + 1 ))
        else
            [[ "$( echo "$item" | jq -cS '.attrs' )" == \
               "$( aws_cmd elb describe-load-balancer-attributes --load-balancer-name "$id" --region "${REGION}" --output json \
                    | jq -cS '.LoadBalancerAttributes.AccessLog' )" ]] || drift=$(( drift + 1 ))
        fi
    done
    echo "$drift"
}

restore_bucket_notifications() {
    local b notif
    while IFS= read -r b; do
        [[ -z "$b" ]] && continue
        notif=$( state_jq -c --arg b "$b" '.snapshot.buckets[$b].notification // {}' )
        log_warn "  Restoring notification configuration on ${b}"
        aws_cmd s3api put-bucket-notification-configuration --bucket "$b" --region "${REGION}" \
            --notification-configuration "$notif" >/dev/null || log_warn "    restore failed for ${b}"
    done < <( state_jq -r '.snapshot.buckets | keys[]' )
}

restore_fers() {
    [[ "$INSTALL_APPS" != "Yes" ]] && return 0
    local all fer id scope parse n restored=0
    all=$( fetch_all_fers )
    for fer in "${AWSO_FER_NAMES[@]}"; do
        n=$( echo "$all" | jq -c --arg n "v215_backup_${fer}" '.[] | select(.name == $n)' | head -1 )
        [[ -z "$n" ]] && continue
        # skip if a new FER with the original name exists (v3 partially created) — delete it first
        local cur; cur=$( echo "$all" | jq -r --arg n "$fer" '.[] | select(.name == $n) | .id' | head -1 )
        [[ -n "$cur" ]] && curl -s -o /dev/null --max-redirs 0 -u "${ACCESS_ID}:${ACCESS_KEY}" -X DELETE "${SUMO_API_URL}/api/v1/extractionRules/${cur}"
        id=$( echo "$n" | jq -r .id ); scope=$( echo "$n" | jq -r .scope ); parse=$( echo "$n" | jq -r .parseExpression )
        sumo_put "/api/v1/extractionRules/${id}" \
            "$( jq -nc --arg name "$fer" --arg scope "$scope" --arg parse "$parse" '{name:$name,scope:$scope,parseExpression:$parse,enabled:true}' )" >/dev/null \
            && { log_info "  Restored FER: ${fer}"; restored=$(( restored + 1 )); } || log_warn "  Could not restore FER ${fer}"
    done
    # The FERs are back under their original names, so Phase 5 (rename and disable them for v3) has to run again on the next
    # --resume. It stays in "completed" otherwise and the resumed Phase 7 would deploy with the original names still in use.
    if [[ $restored -gt 0 && -n "${STATE_FILE:-}" && -f "$STATE_FILE" ]]; then
        state_set '.completed -= [5]' '0' && log_info "  ${restored} FER(s) restored: Phase 5 will run again on --resume."
    fi
}

restore_after_failed_deploy() {
    log_warn "Restoring v2-era state from snapshot (v2 stays running)..."
    restore_lb_attributes
    restore_bucket_notifications
    restore_fers
    log_warn "v2 stack '${STACK_NAME}' and its trail remain in place — no data is being lost."
}

# ============================================================
# Phase 7 — Deploy v3 (v2 still running)
# ============================================================
phase_deploy_v3() {
    log_phase "Phase 7: Deploy ${TARGET_VERSION} Stack (v2 still running)"

    TEMP_PARAM_FILE=$( mktemp /tmp/awso_migration_params_XXXXXX )
    state_jq -c '.params' > "$TEMP_PARAM_FILE"

    if aws_cmd cloudformation describe-stacks --stack-name "${NEW_STACK_NAME}" --region "${REGION}" >/dev/null 2>&1; then
        local ex; ex=$( aws_cmd cloudformation describe-stacks --stack-name "${NEW_STACK_NAME}" --region "${REGION}" --query 'Stacks[0].StackStatus' --output text )
        if [[ "$ex" == "CREATE_COMPLETE" ]]; then
            log_info "Stack '${NEW_STACK_NAME}' already CREATE_COMPLETE — continuing."; return 0
        fi
        log_error "Stack '${NEW_STACK_NAME}' exists in status ${ex}. Delete it, then --resume."; exit 1
    fi

    state_jq -r '.params | sort_by(.ParameterKey)[] | "    \(.ParameterKey) = \(if .ParameterKey | test("AccessKey|AccessID") then "***" elif .ParameterValue == "" then "<empty>" else .ParameterValue end)"' | tee -a "$LOG_FILE"
    read -r -p "Deploy ${TARGET_VERSION} stack '${NEW_STACK_NAME}' alongside running v2? Type 'yes': " confirm
    [[ "$confirm" == "yes" ]] || { log_info "Deployment aborted by user. v2 still running."; exit 0; }

    aws_cmd cloudformation create-stack --stack-name "${NEW_STACK_NAME}" \
        --template-url "${V3_TEMPLATE_URL}" --parameters "file://${TEMP_PARAM_FILE}" \
        --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND \
        --region "${REGION}" >/dev/null || { log_error "create-stack call failed. v2 still running."; exit 1; }

    log_info "Waiting for v3 creation (timeout: ${CREATE_TIMEOUT}s)..."
    local final_status
    final_status=$( wait_for_stack "$NEW_STACK_NAME" "$CREATE_TIMEOUT" ) || true
    if [[ "$final_status" == "CREATE_COMPLETE" ]]; then
        log_info "Stack '${NEW_STACK_NAME}' created."; return 0
    fi

    log_error "v3 creation ended with status: ${final_status}"
    aws_cmd cloudformation describe-stack-events --stack-name "${NEW_STACK_NAME}" --region "${REGION}" --output json \
        | jq -r '.StackEvents[] | select(.ResourceStatus == "CREATE_FAILED") | "  \(.LogicalResourceId): \(.ResourceStatusReason // "")"' | tee -a "$LOG_FILE"
    # Let any v3 rollback finish first: its delete handlers may disable LB logging / strip notifications
    [[ "$final_status" == "ROLLBACK_COMPLETE" || "$final_status" == "TIMEOUT" ]] || true
    if [[ "$final_status" != "TIMEOUT" ]]; then
        wait_for_stack "$NEW_STACK_NAME" "$DELETE_TIMEOUT" >/dev/null 2>&1 || true
    fi
    restore_after_failed_deploy
    log_error "Delete the failed '${NEW_STACK_NAME}' stack, fix the cause, then re-run with --resume --state-file ${STATE_FILE}"
    exit 1
}

# ============================================================
# Phase 8 — Verify v3 + patch role ARNs (hard errors)
# ============================================================
phase_patch_role_arns() {
    log_phase "Phase 8b: Patch Source Role ARNs"

    # Find CreateCommonResources nested stack
    local nested_stack_id
    nested_stack_id=$( aws_cmd cloudformation list-stack-resources \
        --stack-name "${NEW_STACK_NAME}" --region "${REGION}" --output json \
        | jq -r '
            .StackResourceSummaries[]
            | select(.LogicalResourceId == "CreateCommonResources")
            | .PhysicalResourceId' )

    if [[ -z "$nested_stack_id" || "$nested_stack_id" == "null" ]]; then
        log_error "CreateCommonResources nested stack not found in v3 stack."; exit 1
    fi

    # Get the new SumoLogicSourceRole name from the nested stack
    local role_name
    role_name=$( aws_cmd cloudformation describe-stack-resource \
        --stack-name "${nested_stack_id}" \
        --logical-resource-id SumoLogicSourceRole \
        --region "${REGION}" \
        --output json \
        | jq -r '.StackResourceDetail.PhysicalResourceId' )

    if [[ -z "$role_name" || "$role_name" == "null" ]]; then
        log_error "SumoLogicSourceRole not found in v3 nested stack."; exit 1
    fi

    local new_role_arn="arn:aws:iam::${ACCOUNT_ID}:role/${role_name}"
    log_info "New role ARN: ${new_role_arn}"

    # Get collector ID directly from the new stack's SumoLogicHostedCollector resource
    local cf_collector_id
    cf_collector_id=$( aws_cmd cloudformation describe-stack-resource \
        --stack-name "${nested_stack_id}" \
        --logical-resource-id SumoLogicHostedCollector \
        --region "${REGION}" \
        --output json 2>/dev/null \
        | jq -r '.StackResourceDetail.PhysicalResourceId // "" | split("/")[-1]' )

    if [[ -n "$cf_collector_id" && "$cf_collector_id" != "null" ]]; then
        COLLECTOR_ID="$cf_collector_id"
        log_info "Collector ID from new stack: ${COLLECTOR_ID}"
    else
        log_warn "Could not read SumoLogicHostedCollector from new stack — falling back to name search."
        STACK_JSON=$( aws_cmd cloudformation describe-stacks \
            --stack-name "${NEW_STACK_NAME}" --region "${REGION}" --output json 2>/dev/null ) || true
        if ! find_awso_collector; then
            log_error "aws-observability collector not found."; exit 1
        fi
        log_info "Collector: ${COLLECTOR_NAME} (ID: ${COLLECTOR_ID})"
    fi

    # Read stack parameters to determine which source types are enabled.
    # Skip patching sources for disabled types — they are orphaned from v2.x and
    # their underlying AWS resources may no longer exist, causing HTTP 400 on PUT.
    local stack_params
    stack_params=$( aws_cmd cloudformation describe-stacks \
        --stack-name "${NEW_STACK_NAME}" --region "${REGION}" --output json 2>/dev/null \
        | jq '.Stacks[0].Parameters // []' )

    local alb_e ct_e elb_e
    alb_e=$( echo "$stack_params" | jq -r '(map(select(.ParameterKey == "Section5bALBCreateLogSource"))          | .[0].ParameterValue // "Yes")' )
    ct_e=$(  echo "$stack_params" | jq -r '(map(select(.ParameterKey == "Section6aCreateCloudTrailLogSource"))   | .[0].ParameterValue // "Yes")' )
    elb_e=$( echo "$stack_params" | jq -r '(map(select(.ParameterKey == "Section8bELBCreateLogSource"))          | .[0].ParameterValue // "Yes")' )
    log_info "Source types enabled — ALB: ${alb_e}, CloudTrail: ${ct_e}, CLB: ${elb_e}"

    # List all sources
    local sources_json
    sources_json=$( sumo_get "/api/v1/collectors/${COLLECTOR_ID}/sources" )

    # Identify sources that have a stale roleARN, skipping disabled source types.
    # The collector is shared by every region of the account+alias, so only this region's sources (named <type>-<region>)
    # are touched. Their role belongs to the other regions' stacks, and replacing it would stop their collection.
    local stale_ids
    stale_ids=$( echo "$sources_json" | jq -r \
        --arg region  "$REGION" \
        --arg new_arn "$new_role_arn" \
        --arg alb_e   "$alb_e" \
        --arg ct_e    "$ct_e" \
        --arg elb_e   "$elb_e" \
        '
        .sources[]
        | select(.name | endswith("-" + $region))
        | select(
            .thirdPartyRef.resources != null and
            (.thirdPartyRef.resources[].authentication.roleARN? // "" | . != "" and . != $new_arn)
          )
        | select( ((.name | startswith("alb-logs"))        | not) or ($alb_e == "Yes") )
        | select( ((.name | startswith("cloudtrail-logs")) | not) or ($ct_e  == "Yes") )
        | select( ((.name | startswith("classic-lb-logs")) | not) or ($elb_e == "Yes") )
        | .id' )

    if [[ -z "$stale_ids" ]]; then
        log_info "All sources already have the correct role ARN — nothing to patch."
        return 0
    fi

    local header_file
    header_file=$( mktemp /tmp/awso_source_headers_XXXXXX )

    local source_id
    while IFS= read -r source_id; do
        local source_name
        source_name=$( echo "$sources_json" | jq -r --argjson id "$source_id" \
            '.sources[] | select(.id == $id) | .name' )

        # GET source with ETag
        local body
        body=$( sumo_get_with_etag "/api/v1/collectors/${COLLECTOR_ID}/sources/${source_id}" "$header_file" )
        local etag
        etag=$( grep -i '^etag:' "$header_file" | tr -d '\r' | awk '{print $2}' )

        if [[ -z "$etag" ]]; then
            log_error "  Could not get ETag for '${source_name}' (${source_id})."; PATCH_FAILURES=$(( PATCH_FAILURES + 1 )); continue
        fi

        # Patch all roleARN fields in the source body
        local patched_body
        patched_body=$( echo "$body" | jq --arg new_arn "$new_role_arn" '
            .source.thirdPartyRef.resources[].authentication.roleARN = $new_arn' )

        # PUT with If-Match
        local put_response http_status
        put_response=$( sumo_put_if_match \
            "/api/v1/collectors/${COLLECTOR_ID}/sources/${source_id}" \
            "$patched_body" \
            "$etag" )
        http_status=$( echo "$put_response" | tail -1 )

        if [[ "$http_status" == "200" ]]; then
            log_info "  Patched: ${source_name} (${source_id})"
            SOURCES_PATCHED=$(( SOURCES_PATCHED + 1 ))
        else
            PATCH_FAILURES=$(( PATCH_FAILURES + 1 )); log_error "  Failed to patch '${source_name}' (${source_id}) — HTTP ${http_status}"
            log_error "  Response: $( echo "$put_response" | sed '$d' )"
        fi
    done <<< "$stale_ids"

    rm -f "$header_file"
    log_info "Role ARN patch complete. ${SOURCES_PATCHED} source(s) updated."
    if [[ $PATCH_FAILURES -gt 0 ]]; then
        log_error "${PATCH_FAILURES} source(s) could not be patched. v2 is still running; fix and --resume."; exit 1
    fi
}


# Strict verification of v3 (v2 still running, so failures are safe to stop on)
phase_verify_v3() {
    log_phase "Phase 8a: Verify Deployment"
    local bad
    bad=$( aws_cmd cloudformation list-stack-resources --stack-name "${NEW_STACK_NAME}" --region "${REGION}" --output json \
        | jq -r '.StackResourceSummaries[] | select(.ResourceStatus != "CREATE_COMPLETE" and .ResourceStatus != "UPDATE_COMPLETE") | "  \(.LogicalResourceId): \(.ResourceStatus)"' )
    [[ -z "$bad" ]] || { echo "$bad" | tee -a "$LOG_FILE"; log_error "v3 has non-complete resources."; exit 1; }
    log_info "All v3 resources complete ✓"

    local errors=0 b label
    for pair in "CloudTrail:${CAPTURED_BUCKET_CLOUDTRAIL}" "ALB:${CAPTURED_BUCKET_ALB}" "ELB:${CAPTURED_BUCKET_ELB}"; do
        label="${pair%%:*}"; b="${pair#*:}"
        [[ -z "$b" ]] && continue
        local pol
        pol=$( aws_cmd s3api get-bucket-policy --bucket "$b" --region "${REGION}" --query Policy --output text 2>/dev/null || echo "" )
        if [[ -z "$pol" || "$pol" == "None" ]]; then
            log_error "  ${label} bucket ${b}: no bucket policy"; errors=$(( errors + 1 )); continue
        fi
        echo "$pol" | jq -e '[.Statement[]?.Principal.Service? | arrays, strings] | flatten | (index("cloudtrail.amazonaws.com") != null or index("delivery.logs.amazonaws.com") != null or index("logdelivery.elasticloadbalancing.amazonaws.com") != null)' >/dev/null \
            || { log_error "  ${label} bucket ${b}: policy has no AWS delivery principals"; errors=$(( errors + 1 )); }

        local topics
        topics=$( aws_cmd s3api get-bucket-notification-configuration --bucket "$b" --region "${REGION}" --output json 2>/dev/null \
            | jq -r '.TopicConfigurations[]? | select(.Events[]? | startswith("s3:ObjectCreated")) | .TopicArn' | sort -u )
        if [[ -z "$topics" ]]; then
            log_error "  ${label} bucket ${b}: no ObjectCreated SNS notification"; errors=$(( errors + 1 ))
        fi
    done

    if ! find_awso_collector; then log_error "Collector not found in Sumo."; exit 1; fi
    local src; src=$( sumo_get "/api/v1/collectors/${COLLECTOR_ID}/sources" )
    log_info "Sources alive in ${REGION}: $( echo "$src" | jq --arg r "$REGION" '[.sources[]|select(.name|endswith("-"+$r))|select(.alive==true)]|length' )/$( echo "$src" | jq --arg r "$REGION" '[.sources[]|select(.name|endswith("-"+$r))]|length' )"
    [[ $errors -eq 0 ]] || { log_error "${errors} verification error(s). v2 still running; fix and --resume."; exit 1; }
    log_info "v3 verification passed ✓"
}

phase_verify_and_patch() {
    phase_verify_v3
    phase_patch_role_arns
}

# ============================================================
# v3 lookups
# ============================================================
V3_COMMON_STACK=""
V3_DEST_ARN=""
V3_DEST_ROLE=""
V3_DLQ_URL=""
V3_TOPIC_ARN=""

load_v3_lookups() {
    V3_COMMON_STACK=$( aws_cmd cloudformation list-stack-resources --stack-name "${NEW_STACK_NAME}" --region "${REGION}" --output json \
        | jq -r '.StackResourceSummaries[] | select(.LogicalResourceId=="CreateCommonResources") | .PhysicalResourceId' | awk -F/ '{print $2}' )
    [[ -n "$V3_COMMON_STACK" ]] || { log_error "v3 CreateCommonResources stack not found."; exit 1; }
    local outs; outs=$( aws_cmd cloudformation describe-stacks --stack-name "$V3_COMMON_STACK" --region "${REGION}" --output json )
    local dtype; dtype=$( state_get '.snapshot.v2_dest.type' )
    if [[ "$dtype" == "firehose" ]]; then
        V3_DEST_ARN=$( echo "$outs" | jq -r '.Stacks[0].Outputs[]? | select(.OutputKey=="KinesisLogsDeliveryStreamARN") | .OutputValue' )
        V3_DEST_ROLE=$( echo "$outs" | jq -r '.Stacks[0].Outputs[]? | select(.OutputKey=="KinesisLogsRoleARN") | .OutputValue' )
    elif [[ "$dtype" == "lambda" ]]; then
        V3_DEST_ARN=$( echo "$outs" | jq -r '.Stacks[0].Outputs[]? | select(.OutputKey=="CloudWatchLambdaARN") | .OutputValue' )
    fi
    V3_TOPIC_ARN=$( cf_physical_id "$V3_COMMON_STACK" CommonBucketSNSTopic )
    local dlq_stack
    dlq_stack=$( cf_walk_resources "${NEW_STACK_NAME}" | awk -F'\t' '$2=="SumoCWDeadLetterQueue"{print $4; exit}' )
    V3_DLQ_URL="$dlq_stack"
    if [[ "$dtype" != "none" && ( -z "$V3_DEST_ARN" || "$V3_DEST_ARN" == "None" ) ]]; then
        log_error "Could not resolve the v3 CloudWatch Logs destination."; exit 1
    fi
}

# ============================================================
# Phase 9 — Cut over log group subscription filters
# ============================================================
# Whether Phase 9 re-points the subscription filters. Order: --repoint-subscriptions, the answer kept in the state file by an earlier
# run, then a question to the user. The answer is saved so --resume and Phase 10 use the same one.
resolve_repoint_choice() {
    if [[ -z "$REPOINT_SUBSCRIPTIONS" ]]; then
        REPOINT_SUBSCRIPTIONS=$( state_get '.repoint_subscriptions // ""' )
    fi
    if [[ -z "$REPOINT_SUBSCRIPTIONS" ]]; then
        if [[ ! -t 0 ]]; then
            log_error "Phase 9 needs an answer and there is no terminal to ask on. Re-run with --resume --repoint-subscriptions YES|NO. v2 is still running."
            exit 1
        fi
        echo ""
        log_info "Re-point the CloudWatch Logs subscription filters from the v2 destination to v3?"
        log_info "  YES  Check every log group in ${REGION} and re-point every filter that targets v2. Takes about 20 minutes per 1000 log groups"
        log_info "       (measured: 1.25s per log group, 52 minutes for 2500), longer if AWS throttles."
        log_info "  NO   Skip the scan. Log groups still on v2 stop delivering once v2 is deleted, unless v3's connector subscribes them."
        local answer
        while true; do
            read -r -p "Re-point subscription filters? [yes/no]: " answer \
                || { log_error "No answer read (input closed). Re-run with --resume --repoint-subscriptions YES|NO. v2 is still running."; exit 1; }
            case "$( echo "$answer" | tr '[:upper:]' '[:lower:]' )" in
                yes|y) REPOINT_SUBSCRIPTIONS="Yes"; break ;;
                no|n)  REPOINT_SUBSCRIPTIONS="No";  break ;;
                *) echo "Please answer yes or no." ;;
            esac
        done
    fi
    state_set '.repoint_subscriptions = $v' "\"${REPOINT_SUBSCRIPTIONS}\""
    log_info "Re-point subscription filters: ${REPOINT_SUBSCRIPTIONS}"
}

phase_cutover_logs() {
    log_phase "Phase 9: Re-point Leftover Log Group Subscriptions"
    local dtype; dtype=$( state_get '.snapshot.v2_dest.type' )
    if [[ "$dtype" == "none" ]]; then log_info "No v2 CloudWatch Logs destination — skipping."; return 0; fi
    resolve_repoint_choice
    if [[ "$REPOINT_SUBSCRIPTIONS" != "Yes" ]]; then
        # Only the v2 connector rule is switched off (one call, no log group is read), so v2 stops subscribing new log groups.
        local skip_rule; skip_rule=$( state_get '.snapshot.connector_rule' )
        if [[ -n "$skip_rule" ]]; then
            aws_cmd events disable-rule --name "$skip_rule" --region "${REGION}" >/dev/null 2>&1 \
                && log_info "Disabled v2 connector rule: ${skip_rule}" || log_warn "Could not disable v2 connector rule '${skip_rule}'."
        fi
        log_warn "Skipped (--repoint-subscriptions ${REPOINT_SUBSCRIPTIONS}): no log group was scanned and no filter was re-pointed."
        log_warn "Filters still on the v2 destination deliver nothing once v2 is deleted. Only v3's log group connector can subscribe them"
        log_warn "(Section7c Existing or Both, groups matching Section7d or Section7e). Phase 10 will not wait for the v2 Firehose to drain."
        return 0
    fi
    load_v3_lookups

    local v2_arn; v2_arn=$( state_get '.snapshot.v2_dest.arn' )
    local n i fail=0 moved_recorded=0
    n=$( state_get '(.snapshot.filters // []) | length' )
    log_info "Re-pointing ${v2_arn} → ${V3_DEST_ARN} (${n} filter(s) recorded by an earlier run, the sweep below finds the rest)"
    for (( i=0; i<n; i++ )); do
        local lg fname pat fail_before=$fail
        lg=$(    state_get ".snapshot.filters[$i].logGroup" )
        fname=$( state_get ".snapshot.filters[$i].filterName" )
        pat=$(   state_get ".snapshot.filters[$i].filterPattern" )
        local args=(logs put-subscription-filter --log-group-name "$lg" --filter-name "$fname"
                    --filter-pattern "$pat" --destination-arn "$V3_DEST_ARN" --region "${REGION}")
        [[ "$dtype" == "firehose" ]] && args+=(--role-arn "$V3_DEST_ROLE")
        local tries=0
        until aws_cmd "${args[@]}" >/dev/null 2>/tmp/awso_psf_err; do
            tries=$(( tries + 1 ))
            if grep -q "Throttl\|LimitExceeded" /tmp/awso_psf_err && [[ $tries -lt 6 ]]; then sleep $(( tries * 2 )); continue; fi
            log_error "  put-subscription-filter failed for ${lg}: $( cat /tmp/awso_psf_err )"; fail=$(( fail + 1 )); break
        done
        [[ $fail -eq $fail_before ]] && moved_recorded=$(( moved_recorded + 1 ))
    done
    rm -f /tmp/awso_psf_err

    local rule; rule=$( state_get '.snapshot.connector_rule' )
    if [[ -n "$rule" ]]; then
        aws_cmd events disable-rule --name "$rule" --region "${REGION}" >/dev/null 2>&1 \
            && log_info "Disabled v2 connector rule: ${rule}" || log_warn "Could not disable v2 connector rule '${rule}'."
    fi

    # Sweep: the one pass over the log groups of the region. Every filter on the v2 destination is put again on the v3 one.
    # Throttled calls are retried. A lookup that still fails is counted and stops the run, a group that cannot be read must not
    # be taken for a group without a v2 filter.
    local scanned=0 repointed=0 remaining=0 lookup_failed=0 lg2 err_file
    local sweep_start=$SECONDS lap_start=$SECONDS
    err_file=$( mktemp /tmp/awso_sweep_err_XXXXXX )
    while IFS= read -r lg2; do
        [[ -z "$lg2" ]] && continue
        scanned=$(( scanned + 1 ))
        if (( scanned % 500 == 0 )); then
            # average seconds per log group (one lookup each) for the last 500 and for the whole pass so far
            log_info "  ...${scanned} log groups checked, ${repointed} re-pointed, avg $( awk -v t=$(( SECONDS - lap_start )) 'BEGIN{printf "%.2f", t/500}' )s per log group (last 500), $( awk -v t=$(( SECONDS - sweep_start )) -v n="$scanned" 'BEGIN{printf "%.2f", t/n}' )s overall"
            lap_start=$SECONDS
        fi
        local f="" tries=0 ok=false
        while [[ $tries -lt 6 ]]; do
            if f=$( aws_cmd logs describe-subscription-filters --log-group-name "$lg2" --region "${REGION}" --output json 2>"$err_file" \
                    | jq -c --arg d "$v2_arn" '[.subscriptionFilters[]? | select(.destinationArn==$d)] | .[0] // empty' ) \
               && [[ ! -s "$err_file" ]]; then ok=true; break; fi
            if grep -q "ResourceNotFoundException" "$err_file"; then ok=true; f=""; break; fi   # deleted during the pass
            tries=$(( tries + 1 ))
            grep -q "Throttl\|Rate exceeded" "$err_file" && sleep $(( tries * 2 )) || break
        done
        if [[ "$ok" != true ]]; then
            lookup_failed=$(( lookup_failed + 1 )); log_error "  could not read the filters of ${lg2}: $( head -c 300 "$err_file" )"; continue
        fi
        [[ -z "$f" ]] && continue
        local args2=(logs put-subscription-filter --log-group-name "$lg2" --filter-name "$( echo "$f" | jq -r .filterName )"
                     --filter-pattern "$( echo "$f" | jq -r .filterPattern )" --destination-arn "$V3_DEST_ARN" --region "${REGION}")
        [[ "$dtype" == "firehose" ]] && args2+=(--role-arn "$V3_DEST_ROLE")
        tries=0; ok=false
        until aws_cmd "${args2[@]}" >/dev/null 2>"$err_file"; do
            tries=$(( tries + 1 ))
            if grep -q "Throttl\|LimitExceeded" "$err_file" && [[ $tries -lt 6 ]]; then sleep $(( tries * 2 )); continue; fi
            break
        done
        if [[ $tries -lt 6 ]] && ! grep -q . "$err_file"; then
            repointed=$(( repointed + 1 ))
        else
            remaining=$(( remaining + 1 )); log_error "  still on v2: ${lg2}: $( head -c 300 "$err_file" )"
        fi
    done < <( aws_cmd logs describe-log-groups --region "${REGION}" --query 'logGroups[].logGroupName' --output text | tr '\t' '\n' )
    rm -f "$err_file"
    local sweep_secs=$(( SECONDS - sweep_start ))
    log_info "Sweep done: ${scanned} log group(s) checked, ${repointed} filter(s) re-pointed, ${remaining} failed to re-point, ${lookup_failed} could not be read."
    log_info "Sweep time: $(( sweep_secs / 60 ))m$(( sweep_secs % 60 ))s, avg $( awk -v t="$sweep_secs" -v n="$scanned" 'BEGIN{printf "%.2f", (n>0 ? t/n : 0)}' )s per log group."
    state_set '.cutover = $v' "{\"checked\":${scanned},\"repointed\":$(( repointed + moved_recorded )),\"failed\":$(( remaining + lookup_failed ))}"

    if [[ $fail -gt 0 || $remaining -gt 0 || $lookup_failed -gt 0 ]]; then
        log_error "Cut-over incomplete (${fail} failed, ${remaining} still on v2, ${lookup_failed} unreadable). v2 destination still exists; fix and --resume."
        exit 1
    fi
    log_info "No subscription filter targets the v2 destination ✓ (${repointed} re-pointed by this run)"
}

# ============================================================
# Phase 10 — Drain v2
# ============================================================
phase_drain_v2() {
    log_phase "Phase 10: Drain v2 (Firehose and DLQ)"
    load_v3_lookups

    # Firehose: wait ≥ 2× buffer interval, then require IncomingRecords == 0
    [[ -n "$REPOINT_SUBSCRIPTIONS" ]] || REPOINT_SUBSCRIPTIONS=$( state_get '.repoint_subscriptions // "Yes"' )
    if [[ "$( state_get '.snapshot.v2_dest.type' )" == "firehose" && "$REPOINT_SUBSCRIPTIONS" != "Yes" ]]; then
        log_warn "Firehose drain skipped: Phase 9 did not re-point the log groups, so the v2 stream may still receive records."
    elif [[ "$( state_get '.snapshot.v2_dest.type' )" == "firehose" ]]; then
        local arn stream interval
        arn=$( state_get '.snapshot.v2_dest.arn' ); stream="${arn##*/}"
        interval=$( aws_cmd firehose describe-delivery-stream --delivery-stream-name "$stream" --region "${REGION}" --output json 2>/dev/null \
            | jq -r '.DeliveryStreamDescription.Destinations[0] | (.HttpEndpointDestinationDescription // .ExtendedS3DestinationDescription // {}) | .BufferingHints.IntervalInSeconds // 300' )
        log_info "Firehose ${stream}: buffer interval ${interval}s — waiting $(( interval * 2 ))s for in-flight records..."
        sleep $(( interval * 2 ))
        local zero=0 tries=0
        while [[ $zero -lt 2 && $tries -lt 20 ]]; do
            local sum
            sum=$( aws_cmd cloudwatch get-metric-statistics --namespace AWS/Firehose --metric-name IncomingRecords \
                --dimensions Name=DeliveryStreamName,Value="$stream" \
                --start-time "$( date -u -v-3M +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d '-3 min' +%Y-%m-%dT%H:%M:%SZ )" \
                --end-time "$( date -u +%Y-%m-%dT%H:%M:%SZ )" --period 60 --statistics Sum --region "${REGION}" --output json \
                | jq '[.Datapoints[].Sum] | add // 0' )
            if [[ "${sum%.*}" == "0" ]]; then zero=$(( zero + 1 )); else zero=0; log_info "  IncomingRecords=${sum} — waiting"; fi
            tries=$(( tries + 1 )); sleep 60
        done
        [[ $zero -ge 2 ]] || { log_error "v2 Firehose still receiving records. Re-run --resume later."; exit 1; }
        log_info "Firehose drained ✓"
    fi

    # DLQ: move every message to the v3 DLQ
    local v2dlq; v2dlq=$( state_get '.snapshot.dlq_url' )
    if [[ -n "$v2dlq" && "$v2dlq" != "null" ]]; then
        [[ -n "$V3_DLQ_URL" ]] || { log_error "v3 DLQ not found; cannot drain v2 DLQ."; exit 1; }
        local moved=0 empty_rounds=0
        while [[ $empty_rounds -lt 3 ]]; do
            local msgs cnt
            msgs=$( aws_cmd sqs receive-message --queue-url "$v2dlq" --max-number-of-messages 10 \
                --wait-time-seconds 5 --visibility-timeout 300 --region "${REGION}" --output json 2>/dev/null || echo '{}' )
            cnt=$( echo "$msgs" | jq '.Messages | length // 0' )
            if [[ "$cnt" -eq 0 ]]; then
                local attrs vis nv
                attrs=$( aws_cmd sqs get-queue-attributes --queue-url "$v2dlq" --attribute-names All --region "${REGION}" --output json )
                vis=$( echo "$attrs" | jq -r '.Attributes.ApproximateNumberOfMessages // 0' )
                nv=$(  echo "$attrs" | jq -r '.Attributes.ApproximateNumberOfMessagesNotVisible // 0' )
                if [[ "$vis" == "0" && "$nv" == "0" ]]; then empty_rounds=$(( empty_rounds + 1 )); else empty_rounds=0; sleep 20; fi
                continue
            fi
            empty_rounds=0
            local k
            for (( k=0; k<cnt; k++ )); do
                local body rh
                body=$( echo "$msgs" | jq -r ".Messages[$k].Body" ); rh=$( echo "$msgs" | jq -r ".Messages[$k].ReceiptHandle" )
                aws_cmd sqs send-message --queue-url "$V3_DLQ_URL" --message-body "$body" --region "${REGION}" >/dev/null \
                    || { log_error "Failed to forward DLQ message; aborting before delete."; exit 1; }
                aws_cmd sqs delete-message --queue-url "$v2dlq" --receipt-handle "$rh" --region "${REGION}" >/dev/null
                moved=$(( moved + 1 ))
            done
        done
        log_info "DLQ drained: ${moved} message(s) moved to v3 DLQ ✓"
    fi
}

# ============================================================
# Phase 11 — Pre-delete gate
# ============================================================
phase_predelete_gate() {
    log_phase "Phase 11: Confirm v3 Is Delivering Before Deleting v2"
    load_v3_lookups
    local errors=0 b checked_buckets=0

    # Every check logs its result, a pass as well as a failure, or a skip with the reason, so the log shows what the gate covered.
    log_info "Check 1/5: S3 bucket notifications target the v3 topic"
    for b in "$CAPTURED_BUCKET_ALB" "$CAPTURED_BUCKET_CLOUDTRAIL" "$CAPTURED_BUCKET_ELB"; do
        [[ -z "$b" ]] && continue
        checked_buckets=$(( checked_buckets + 1 ))
        local topics
        topics=$( aws_cmd s3api get-bucket-notification-configuration --bucket "$b" --region "${REGION}" --output json \
            | jq -r '.TopicConfigurations[]? | select(.Events[]? | startswith("s3:ObjectCreated")) | .TopicArn' | sort -u )
        if [[ -z "$topics" ]]; then log_error "  ${b}: no notification"; errors=$(( errors + 1 ))
        elif [[ -n "$V3_TOPIC_ARN" ]] && ! grep -qx "$V3_TOPIC_ARN" <<< "$topics"; then
            log_error "  ${b}: notification does not target the v3 topic (${V3_TOPIC_ARN})"; errors=$(( errors + 1 ))
        else
            log_info "  ${b}: ObjectCreated notification targets ${V3_TOPIC_ARN:-<v3 topic not resolved, any topic accepted>} ✓"
        fi
    done
    [[ $checked_buckets -gt 0 ]] || log_info "  skipped: no ALB, CloudTrail or ELB bucket in this migration"

    log_info "Check 2/5: v3 SNS topic has a confirmed subscription"
    if [[ -n "$V3_TOPIC_ARN" ]]; then
        local subs
        subs=$( aws_cmd sns list-subscriptions-by-topic --topic-arn "$V3_TOPIC_ARN" --region "${REGION}" --output json \
            | jq '[.Subscriptions[] | select(.SubscriptionArn | startswith("arn:"))] | length' )
        if [[ "$subs" -gt 0 ]]; then log_info "  v3 topic has ${subs} confirmed subscription(s) ✓"
        else log_error "  v3 topic has no confirmed subscriptions"; errors=$(( errors + 1 )); fi
    else
        log_info "  skipped: the v3 stack has no bucket SNS topic (CommonBucketSNSTopic)"
    fi

    log_info "Check 3/5: a CloudTrail trail other than v2's is logging"
    if [[ "$( state_get '.snapshot.trail' )" != "null" ]]; then
        # The v2 trail is removed with the v2 stack in Phase 12, so a trail that is NOT v2's has to be logging to the bucket now
        # (v3's own trail, or a temporary trail from an earlier run). v2's trail being active is not enough.
        local v2t trail_bucket other
        v2t=$( state_get '.snapshot.trail.Name' )
        trail_bucket=$( state_get '.snapshot.trail.S3BucketName' )
        other=$( aws_cmd cloudtrail describe-trails --region "${REGION}" --output json \
            | jq -r --arg b "$trail_bucket" --arg v2 "$v2t" '[.trailList[] | select(.S3BucketName==$b and .Name != $v2) | .Name][]' )
        local logging=false t
        while IFS= read -r t; do
            [[ -z "$t" ]] && continue
            [[ "$( aws_cmd cloudtrail get-trail-status --name "$t" --region "${REGION}" --query IsLogging --output text 2>/dev/null )" == "True" ]] && { logging=true; log_info "  trail '${t}' is logging to ${trail_bucket} ✓"; break; }
        done <<< "$other"
        [[ "$logging" == true ]] || { log_error "  no trail other than the v2 trail '${v2t}' is logging to ${trail_bucket}; deleting v2 would stop CloudTrail delivery"; errors=$(( errors + 1 )); }
    else
        log_info "  skipped: v2 does not own a CloudTrail trail"
    fi

    log_info "Check 4/5: v3 CloudWatch metric stream is running"
    local ms
    ms=$( aws_cmd cloudwatch list-metric-streams --region "${REGION}" --output json 2>/dev/null \
        | jq -r --arg n "${NEW_STACK_NAME}" '[.Entries[]? | select(.Name | contains($n)) | .State] | .[0] // ""' )
    if [[ -z "$ms" ]]; then log_info "  skipped: no metric stream with '${NEW_STACK_NAME}' in its name (CloudWatch metrics polling, or none)"
    elif [[ "$ms" == "running" ]]; then log_info "  metric stream is running ✓"
    else log_error "  v3 metric stream state: ${ms}"; errors=$(( errors + 1 )); fi

    log_info "Check 5/5: load balancer access-log settings equal the Phase 1 snapshot"
    local drift; drift=$( count_lb_drift )
    if [[ "$drift" -eq 0 ]]; then log_info "  $( state_get '.snapshot.lbs | length' ) load balancer(s) match the snapshot ✓"
    else log_error "  ${drift} load balancer(s) differ from snapshot"; errors=$(( errors + 1 )); fi

    [[ $errors -eq 0 ]] || { log_error "Not safe to delete v2 (${errors} check(s) failed). v2 is intact; fix and --resume."; exit 1; }
    log_info "v3 is delivering, safe to delete v2 ✓ (5 checks, skipped ones are listed above)"
}

# ============================================================
# Phase 12 — Delete v2 (helpers reused from the original script)
# ============================================================
# Delete orphaned nested stacks (DELETE_FAILED) whose names start with "<parent_stack>-".
# These are left behind when the parent was deleted with --retain-resources.
cleanup_orphaned_nested_stacks() {
    local parent="$1"
    local orphans=()
    while IFS= read -r name; do
        [[ -n "$name" ]] && orphans+=( "$name" )
    done <<EOF
$( aws_cmd cloudformation list-stacks \
    --region "${REGION}" \
    --stack-status-filter DELETE_FAILED \
    --output json 2>/dev/null \
  | jq -r --arg prefix "${parent}-" \
    '[.StackSummaries[] | select(.StackName | startswith($prefix)) | .StackName] | .[]' )
EOF

    if [[ ${#orphans[@]} -eq 0 ]]; then
        log_info "No orphaned nested stacks found for '${parent}'."
        return 0
    fi

    local orphan
    for orphan in "${orphans[@]}"; do
        log_warn "Found orphaned nested stack: ${orphan} — cleaning up..."

        local orphan_events
        orphan_events=$( aws_cmd cloudformation describe-stack-events \
            --stack-name "$orphan" --region "${REGION}" --output json 2>/dev/null ) || {
            log_warn "  Could not describe events for ${orphan} — skipping."
            continue
        }

        local orphan_retain_ids=()
        while IFS= read -r rid; do
            [[ -n "$rid" ]] && orphan_retain_ids+=( "$rid" )
        done <<EOF
$( echo "$orphan_events" | jq -r --arg stack "$orphan" '
    [.StackEvents[] | select(.ResourceStatus == "DELETE_FAILED") | select(.LogicalResourceId != $stack) | .LogicalResourceId]
    | unique | .[]' )
EOF

        if [[ ${#orphan_retain_ids[@]} -gt 0 ]]; then
            log_info "  Retaining in ${orphan}: ${orphan_retain_ids[*]}"
            aws_cmd cloudformation delete-stack \
                --stack-name "$orphan" \
                --retain-resources "${orphan_retain_ids[@]}" \
                --region "${REGION}" >/dev/null || true
        else
            aws_cmd cloudformation delete-stack \
                --stack-name "$orphan" \
                --region "${REGION}" >/dev/null || true
        fi

        local orphan_status
        orphan_status=$( wait_for_stack "$orphan" "$DELETE_TIMEOUT" ) || true
        if [[ "$orphan_status" == "DELETE_COMPLETE" ]]; then
            log_info "  ${orphan}: deleted."
        else
            log_warn "  ${orphan}: ended with status ${orphan_status} — manual cleanup required."
        fi
    done
}

# Shared helper: delete a DELETE_FAILED stack using --retain-resources for blocked logical IDs.
# Caller must ensure the stack is in DELETE_FAILED state before calling.
phase_delete_retain_only() {
    local events_json
    events_json=$( aws_cmd cloudformation describe-stack-events \
        --stack-name "${STACK_NAME}" --region "${REGION}" --output json )

    local failed_display
    failed_display=$( echo "$events_json" | jq -r '
        [.StackEvents[] | select(.ResourceStatus == "DELETE_FAILED")]
        | sort_by(.Timestamp)
        | .[]
        | "  \(.LogicalResourceId): \(.ResourceStatusReason // "")"' )

    log_warn "Stack DELETE_FAILED. Retaining blocked resources and deleting the rest:"
    echo "$failed_display" | tee -a "$LOG_FILE"

    local retain_ids=()
    while IFS= read -r rid; do
        [[ -n "$rid" ]] && retain_ids+=( "$rid" )
    done <<EOF
$( echo "$events_json" | jq -r --arg stack "$STACK_NAME" '[.StackEvents[] | select(.ResourceStatus == "DELETE_FAILED") | select(.LogicalResourceId != $stack) | .LogicalResourceId] | unique | .[]' )
EOF

    log_info "Initiating delete with retain resources: ${retain_ids[*]}"
    aws_cmd cloudformation delete-stack \
        --stack-name "${STACK_NAME}" \
        --retain-resources "${retain_ids[@]}" \
        --region "${REGION}" >/dev/null

    log_info "Waiting for delete with retain resources (timeout: ${DELETE_TIMEOUT}s)..."
    local retain_status
    retain_status=$( wait_for_stack "$STACK_NAME" "$DELETE_TIMEOUT" ) || true

    if [[ "$retain_status" != "DELETE_COMPLETE" ]]; then
        log_error "Delete with retain resources ended with status: ${retain_status}"
        log_error "Resolve the issue manually and use --resume to continue."
        exit 1
    fi

    log_info "Main stack deleted. Cleaning up retained nested stacks..."

    # For each retained resource that is a nested stack, delete it too
    local nested_arns=()
    while IFS= read -r arn; do
        [[ -n "$arn" ]] && nested_arns+=( "$arn" )
    done <<EOF
$( echo "$events_json" | jq -r --arg stack "$STACK_NAME" '
    [.StackEvents[]
    | select(.ResourceStatus == "DELETE_FAILED")
    | select(.ResourceType == "AWS::CloudFormation::Stack")
    | select(.LogicalResourceId != $stack)
    | .PhysicalResourceId] | unique | .[]' )
EOF

    local nested_arn
    for nested_arn in "${nested_arns[@]}"; do
        local nested_name
        nested_name=$( echo "$nested_arn" | cut -d'/' -f2 )
        log_info "Deleting retained nested stack: ${nested_name}"

        local nested_events_json
        nested_events_json=$( aws_cmd cloudformation describe-stack-events \
            --stack-name "$nested_name" --region "${REGION}" --output json 2>/dev/null ) || {
            log_warn "Could not describe events for ${nested_name} — skipping."
            continue
        }

        local nested_retain_ids=()
        while IFS= read -r rid; do
            [[ -n "$rid" ]] && nested_retain_ids+=( "$rid" )
        done <<EOF
$( echo "$nested_events_json" | jq -r --arg stack "$nested_name" '
    [.StackEvents[] | select(.ResourceStatus == "DELETE_FAILED") | select(.LogicalResourceId != $stack) | .LogicalResourceId]
    | unique | .[]' )
EOF

        if [[ ${#nested_retain_ids[@]} -gt 0 ]]; then
            log_info "  Retaining in nested stack: ${nested_retain_ids[*]}"
            aws_cmd cloudformation delete-stack \
                --stack-name "$nested_name" \
                --retain-resources "${nested_retain_ids[@]}" \
                --region "${REGION}" >/dev/null || true
        else
            aws_cmd cloudformation delete-stack \
                --stack-name "$nested_name" \
                --region "${REGION}" >/dev/null || true
        fi

        local nested_status
        nested_status=$( wait_for_stack "$nested_name" "$DELETE_TIMEOUT" ) || true
        if [[ "$nested_status" == "DELETE_COMPLETE" ]]; then
            log_info "  ${nested_name}: deleted."
        else
            log_warn "  ${nested_name}: ended with status ${nested_status} — manual cleanup required."
        fi
    done
}
phase_delete() {
    log_phase "Phase 12: Delete v${AWSO_VERSION} Stack (retained resources kept)"

    log_info "Initiating stack deletion..."
    aws_cmd cloudformation delete-stack \
        --stack-name "${STACK_NAME}" \
        --region "${REGION}" >/dev/null

    log_info "Waiting for deletion (timeout: ${DELETE_TIMEOUT}s)..."
    local final_status
    final_status=$( wait_for_stack "$STACK_NAME" "$DELETE_TIMEOUT" ) || true

    if [[ "$final_status" == "DELETE_COMPLETE" ]]; then
        log_info "Stack deleted successfully."; return 0
    fi

    if [[ "$final_status" == "DELETE_FAILED" ]]; then
        phase_delete_retain_only; return $?
    fi

    if [[ "$final_status" == "TIMEOUT" ]]; then
        log_warn "Stack deletion timed out — it is still in progress in AWS."
        log_warn "Once deletion completes, re-run with --resume --state-file and the script will"
        log_warn "detect the completed deletion and continue from Phase 13."
    else
        log_error "Stack deletion ended with unexpected status: ${final_status}"
    fi
    exit 1
}

phase_delete_v2() {
    local st
    st=$( aws_cmd cloudformation describe-stacks --stack-name "${STACK_NAME}" --region "${REGION}" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo "DELETE_COMPLETE" )
    case "$st" in
        DELETE_COMPLETE) log_info "v2 stack already deleted." ;;
        DELETE_FAILED)   phase_delete_retain_only ;;
        DELETE_IN_PROGRESS)
            [[ "$( wait_for_stack "$STACK_NAME" "$DELETE_TIMEOUT" )" == "DELETE_COMPLETE" ]] || { log_error "v2 deletion did not complete."; exit 1; } ;;
        *) phase_delete ;;
    esac
    cleanup_orphaned_nested_stacks "$STACK_NAME"

    # Remove the staged patched templates
    local u
    while IFS= read -r u; do
        [[ -n "$u" ]] && aws_cmd s3 rm "$u" --region "${REGION}" >/dev/null 2>&1 || true
    done < <( state_jq -r '.protect_keys[]?' )
}

# ============================================================
# Phase 13 — Post-delete verify + repair
# ============================================================
phase_postdelete_repair() {
    log_phase "Phase 13: Confirm Nothing Was Lost, Repair If Needed"
    load_v3_lookups
    local warn=0 b

    local drift; drift=$( count_lb_drift )
    if [[ "$drift" -gt 0 ]]; then
        log_warn "${drift} load balancer(s) differ from snapshot — re-applying"
        restore_lb_attributes
        [[ "$( count_lb_drift )" -eq 0 ]] || { warn=$(( warn + 1 )); log_warn "LB attributes still differ — see snapshot in ${STATE_FILE}"; }
    else
        log_info "LB access-log attributes match snapshot ✓"
    fi

    for b in "$CAPTURED_BUCKET_ALB" "$CAPTURED_BUCKET_CLOUDTRAIL" "$CAPTURED_BUCKET_ELB"; do
        [[ -z "$b" ]] && continue
        local cur snap
        cur=$( aws_cmd s3api get-bucket-policy --bucket "$b" --region "${REGION}" --query Policy --output text 2>/dev/null || echo "" )
        snap=$( state_jq -c --arg b "$b" '.snapshot.buckets[$b].policy' )
        if [[ -z "$cur" || "$cur" == "None" ]]; then
            if [[ "$snap" != "null" ]]; then
                log_warn "  ${b}: bucket policy missing — re-applying snapshot"
                echo "$snap" > /tmp/awso_pol.json
                aws_cmd s3api put-bucket-policy --bucket "$b" --policy file:///tmp/awso_pol.json --region "${REGION}" >/dev/null \
                    || { warn=$(( warn + 1 )); log_warn "    failed: aws s3api put-bucket-policy --bucket ${b} --policy file://<snapshot>"; }
                rm -f /tmp/awso_pol.json
            else
                warn=$(( warn + 1 )); log_warn "  ${b}: no bucket policy and no snapshot — re-run the v3 AddBucketPolicy resource manually."
            fi
        else
            # Merge any snapshot statements (by Sid) missing from the current policy
            local merged
            merged=$( jq -nc --argjson c "$cur" --argjson s "$snap" \
                '($c.Statement | map(.Sid // "") ) as $have
                 | $c | .Statement += [ ($s.Statement? // [])[] | select((.Sid // "") as $x | ($have | index($x)) == null) ]' 2>/dev/null || echo "$cur" )
            if [[ "$( echo "$merged" | jq -c '.Statement|length' )" != "$( echo "$cur" | jq -c '.Statement|length' )" ]]; then
                log_warn "  ${b}: re-adding statements lost from the policy"
                echo "$merged" > /tmp/awso_pol.json
                aws_cmd s3api put-bucket-policy --bucket "$b" --policy file:///tmp/awso_pol.json --region "${REGION}" >/dev/null || warn=$(( warn + 1 ))
                rm -f /tmp/awso_pol.json
            else
                log_info "  ${b}: bucket policy intact ✓"
            fi
        fi
    done

    # Subscription filters are not re-read here, or anywhere after Phase 9. Phase 9 re-points them and stops the run if any put fails,
    # that result is the only check on them. Nothing in Phase 11 or Phase 13 calls log groups.

    # Temp trail: delete only once a v3 trail is logging to the same bucket
    local tmp; tmp=$( state_get '.temp_trail' )
    if [[ -n "$tmp" && "$tmp" != "null" ]]; then
        local other
        other=$( aws_cmd cloudtrail describe-trails --region "${REGION}" --output json \
            | jq -r --arg b "$CAPTURED_BUCKET_CLOUDTRAIL" --arg t "$tmp" '[.trailList[] | select(.S3BucketName==$b and .Name != $t) | .Name] | .[0] // ""' )
        if [[ -n "$other" && "$( aws_cmd cloudtrail get-trail-status --name "$other" --region "${REGION}" --query IsLogging --output text 2>/dev/null )" == "True" ]]; then
            aws_cmd cloudtrail delete-trail --name "$tmp" --region "${REGION}" >/dev/null && log_info "Deleted temporary trail '${tmp}' (trail '${other}' is logging) ✓"
        else
            log_warn "Temporary trail '${tmp}' kept — it is the only trail writing to ${CAPTURED_BUCKET_CLOUDTRAIL}."
            log_warn "  v3 only creates a trail when it creates the bucket; keep '${tmp}' or create your own."
        fi
    fi

    [[ $warn -eq 0 ]] && log_info "Post-delete verification clean ✓" || log_warn "${warn} item(s) need manual attention (see above)."
}

# ============================================================
# Phase 14 — Report
# ============================================================
phase_report() {
    log_phase "Phase 14: Migration Summary"
    echo -e "${GREEN}  v2 stack         : ${STACK_NAME} (v${AWSO_VERSION:-unknown}) — deleted${NC}"
    echo -e "${GREEN}  v3 stack         : ${NEW_STACK_NAME}${NC}"
    echo -e "${GREEN}  Region           : ${REGION}   Deployment: ${DEPLOYMENT}${NC}"
    echo -e "${GREEN}  Buckets          : ALB=${CAPTURED_BUCKET_ALB:-<none>} CT=${CAPTURED_BUCKET_CLOUDTRAIL:-<none>} ELB=${CAPTURED_BUCKET_ELB:-<none>}${NC}"
    echo -e "${GREEN}  FERs renamed     : $( state_get '.fer_renamed' )   Sources patched: ${SOURCES_PATCHED}${NC}"
    echo -e "${GREEN}  State file       : ${STATE_FILE}${NC}"
    echo -e "${GREEN}  Log file         : ${LOG_FILE}${NC}"
    echo ""
    log_info "Manual follow-ups:"
    log_info "  • v2 resources retained by DeletionPolicy (bucket, bucket policy, DLQ, auto-enable custom resources) may remain as orphans — review and clean up."
    local tmp; tmp=$( state_get '.temp_trail' )
    [[ -n "$tmp" && "$tmp" != "null" ]] && aws_cmd cloudtrail get-trail --name "$tmp" --region "${REGION}" >/dev/null 2>&1 && log_info "  • Temporary CloudTrail trail '${tmp}' still exists."
    log_info "  • Re-ingest Firehose failed-delivery backups: aws s3 ls s3://<bucket>/ | grep SumoLogic-Kinesis-Failed"
    log_info "  • Verify continuity in Sumo (migration window), e.g.: _sourceCategory=<cat> | timeslice 1m | count by _timeslice | sort by _timeslice"
}

# ============================================================
# Argument parsing + main
# ============================================================
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d) DEPLOYMENT="$2"; shift 2 ;;
            -i) ACCESS_ID="$2"; shift 2 ;;
            -k) ACCESS_KEY="$2"; shift 2 ;;
            -o) ORG_ID="$2"; shift 2 ;;
            -s) STACK_NAME="$2"; shift 2 ;;
            -r) REGION="$2"; shift 2 ;;
            -v) AWSO_VERSION="$2"; _assert_supported_awso_version "$2"; shift 2 ;;
            -n) NEW_STACK_NAME="$2"; shift 2 ;;
            -p) AWS_PROFILE="$2"; shift 2 ;;
            --install-apps) INSTALL_APPS="$2"; shift 2 ;;
            --repoint-subscriptions) REPOINT_SUBSCRIPTIONS="$2"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --resume) RESUME=true; shift ;;
            --state-file) STATE_FILE="$2"; shift 2 ;;
            -h|--help) help_text; exit 0 ;;
            *) echo "Unknown option: $1"; help_text; exit 1 ;;
        esac
    done

    local missing=""
    [[ -z "$DEPLOYMENT" ]] && missing="$missing -d"
    [[ -z "$ACCESS_ID" ]]  && missing="$missing -i"
    [[ -z "$ORG_ID" ]]     && missing="$missing -o"
    [[ -z "$REGION" ]]     && missing="$missing -r"
    [[ -z "$STACK_NAME" ]] && missing="$missing -s"
    [[ "$RESUME" == true && -z "$STATE_FILE" ]] && missing="$missing --state-file"
    if [[ -n "$missing" ]]; then echo -e "${RED}Missing required arguments:${NC}${missing}"; help_text; exit 1; fi

    if [[ -z "$ACCESS_KEY" ]]; then
        read -r -s -p "Enter Sumo Logic Access Key: " ACCESS_KEY < /dev/tty; echo ""
        [[ -n "$ACCESS_KEY" ]] || { echo -e "${RED}Access key is required.${NC}"; exit 1; }
    fi
    [[ -z "$NEW_STACK_NAME" ]] && NEW_STACK_NAME="${STACK_NAME}-v3"

    case "$( echo "$REPOINT_SUBSCRIPTIONS" | tr '[:upper:]' '[:lower:]' )" in
        "") ;;  # asked in Phase 9
        yes) REPOINT_SUBSCRIPTIONS="Yes" ;; no) REPOINT_SUBSCRIPTIONS="No" ;;
        *) echo -e "${RED}--repoint-subscriptions must be Yes or No${NC}"; exit 1 ;;
    esac

    case "$( echo "$INSTALL_APPS" | tr '[:upper:]' '[:lower:]' )" in
        "") ;;  # resolved from the v2 stack once it is read
        yes) INSTALL_APPS="Yes" ;; no) INSTALL_APPS="No" ;;
        *) echo -e "${RED}--install-apps must be Yes or No${NC}"; exit 1 ;;
    esac
}

main() {
    parse_args "$@"
    # One timestamp for both files, so the log and the state file of a run pair up:
    #   ./awso_zeroloss_stack_migration_<timestamp>.log   plain-text log of the run (colour codes stripped), keep it for support
    #   ./awso_zeroloss_stack_migration_<timestamp>.json  state file: phases done, v2 snapshot, mapped parameters (holds the Sumo key)
    RUN_TS=$( date +%Y%m%d_%H%M%S )
    LOG_FILE="./awso_zeroloss_stack_migration_${RUN_TS}.log"
    echo "AWSO Zero-Loss Migration v${SCRIPT_VERSION} — $( date )" > "$LOG_FILE"
    echo "Log: ${LOG_FILE}"

    phase_validate

    if [[ "$RESUME" == true ]]; then
        [[ -f "$STATE_FILE" ]] || { log_error "State file not found: ${STATE_FILE}"; exit 1; }
        log_info "Resuming; completed phases: $( state_get '.completed | join(",")' )"
        # Rebuild captured globals from state; v2 may already be gone
        CAPTURED_BUCKET_ALB=$(        state_get '[.params[]|select(.ParameterKey=="Section5dALBS3LogsBucketName")|.ParameterValue][0] // ""' )
        CAPTURED_BUCKET_CLOUDTRAIL=$( state_get '[.params[]|select(.ParameterKey=="Section6cCloudTrailLogsBucketName")|.ParameterValue][0] // ""' )
        CAPTURED_BUCKET_ELB=$(        state_get '[.params[]|select(.ParameterKey=="Section8dELBS3LogsBucketName")|.ParameterValue][0] // ""' )
    else
        state_init
        run_phase 1 phase_snapshot
        run_phase 2 phase_map_and_confirm
        assert_trail_name_does_not_collide   # before Phase 3, the first change to v2
    fi

    run_phase 3  phase_ensure_remove_on_delete
    run_phase 4  phase_protect_v2
    run_phase 5  phase_cleanup_fer_metric
    run_phase 6  phase_trail_handoff
    run_phase 7  phase_deploy_v3
    run_phase 8  phase_verify_and_patch
    run_phase 9  phase_cutover_logs
    run_phase 10 phase_drain_v2
    run_phase 11 phase_predelete_gate
    run_phase 12 phase_delete_v2
    run_phase 13 phase_postdelete_repair
    phase_report
}


# Run only when executed. MigrateAWSOStackSetToV3ZeroLoss.sh sources this file to reuse the per-stack phases.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
