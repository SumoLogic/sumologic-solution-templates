#!/bin/bash
set -euo pipefail

# ============================================================
# AWSO Zero-Data-Loss StackSet Migration: v2.x StackSet → v3 StackSet (the version in V3_TEMPLATE_URL)
# ============================================================
# Design: docs/design/AWSO-v3-StackSetMigrationZeroLossScriptDesign.md
#
# Moves each v2 stack instance of a StackSet to a new v3 StackSet without a collection gap. One account/region instance is
# finished completely before the next one starts: the v3 instance is created while the v2 instance keeps running, every
# pipeline is switched to v3, and only then is the v2 instance deleted. Instances that are not reached stay on v2.
#
# The per-instance work is the single-stack zero-loss migration (MigrateAWSOStackToV3ZeroLoss.sh), sourced from the same
# folder and run inside the member account. Only the StackSet steps are defined here.
#
#   Phases of the run:
#     0  Validate Prerequisites             credentials, StackSets, roles, FER quota, trail name of the target template
#     1  Enumerate Stack Instances          list the v2 instances, version and status, pick all or some
#     2  Map Base Parameters and Confirm    v2 StackSet parameters → v3, Instance phase 9 answer, one confirmation
#     3  FER Cleanup, Metric Rules Cleanup  organisation level, before the first v3 instance
#     4  Create v3 StackSet                 3.1.0 template, base parameters, no instances
#     5  Migrate Instances                  one instance at a time, with the instance phases below
#     6  Migration Summary
#   Instance phases (in order for each instance, the run stops on the first failure). They are the phases of the single-stack
#   script and keep its numbers, so they are logged as "Instance phase N" to tell them from the phases of the run above:
#     1   Capture Sumo Source Details, Snapshot AWS State
#     3   Ensure RemoveOnDeleteStack=false  (update-stack-instances, this instance only)
#     4   Protect v2 Resources (DeletionPolicy: Retain)
#     6   Check v2 CloudTrail Trail
#     7   Deploy v3 Instance                (create-stack-instances on the v3 StackSet)
#     8   Verify Deployment, Patch Source Role ARNs
#     9   Re-point Leftover Log Group Subscriptions (optional, --repoint-subscriptions)
#     10  Drain v2 (Firehose and DLQ)
#     11  Confirm v3 Is Delivering Before Deleting v2
#     12  Delete v2 Instance                (delete-stack-instances on the v2 StackSet, this instance only)
#     13  Confirm Nothing Was Lost, Repair If Needed
#
# Dependencies: bash, aws cli v2, jq, curl, python3 (+PyYAML)

SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
SINGLE_STACK_SCRIPT="${SCRIPT_DIR}/MigrateAWSOStackToV3ZeroLoss.sh"
[[ -f "$SINGLE_STACK_SCRIPT" ]] || { echo "Missing ${SINGLE_STACK_SCRIPT}, it must be next to this script."; exit 1; }
# shellcheck source=MigrateAWSOStackToV3ZeroLoss.sh
source "$SINGLE_STACK_SCRIPT"

SS_SCRIPT_VERSION="1.0.0"
DELETE_INSTANCES_TIMEOUT=3600   # 60 min
CREATE_INSTANCES_TIMEOUT=5400   # 90 min

# ---- Run settings (flags) ----
STACKSET_NAME="SUMO-LOGIC-AWS-OBSERVABILITY"
NEW_STACKSET_NAME=""            # default sumologic-awso-<target version without dots>, e.g. sumologic-awso-v310
HOME_REGION=""
ADMIN_ROLE_ARN=""
EXECUTION_ROLE_NAME=""
FAILURE_TOLERANCE=0
SELECT_MODE=""                  # all | select, asked when empty

# ---- Run state ----
MGMT_ACCOUNT_ID=""
INSTANCES_JSON="[]"             # [{account, region, stack_id, version, status}]
V3_BASE_PARAMS="[]"
GLOBAL_STATE_FILE=""
RUN_PREFIX=""                   # ./awso_zeroloss_stackset_migration_<ts>, shared by the log and every state file

# ============================================================
# Credentials: management account vs member account
# ============================================================
# StackSet calls run in the management account. The instance stacks live in member accounts, so while an instance is being
# migrated (MEMBER_ACCOUNT set) every aws_cmd call of the single-stack phases runs with the member account's execution role.
# The credentials are kept in a file, because most calls run in $( ... ) subshells, and are assumed again when less than
# MEMBER_CREDS_MIN_LEFT seconds remain: a chained role session lasts at most one hour, and one instance can take longer.
MEMBER_ACCOUNT=""
MEMBER_CREDS_FILE=""
MEMBER_CREDS_MIN_LEFT=600

mgmt_cmd() {
    if [[ "$(uname)" == "Darwin" ]]; then
        /bin/zsh -l -c 'aws --profile "$1" "${@:2}"' _ "${AWS_PROFILE}" "$@"
    else
        aws --profile "${AWS_PROFILE}" "$@"
    fi
}

# Seconds since the epoch of an ISO 8601 time (macOS and GNU date).
_epoch_of() {
    local t="${1%%.*}"; t="${t%Z}"; t="${t%+00:00}"
    date -u -j -f "%Y-%m-%dT%H:%M:%S" "$t" +%s 2>/dev/null || date -u -d "${1}" +%s 2>/dev/null || echo 0
}

# Assume the execution role of MEMBER_ACCOUNT, unless the cached credentials are still valid long enough.
_member_refresh_creds() {
    local now exp=0
    now=$( date -u +%s )
    [[ -s "$MEMBER_CREDS_FILE" ]] && exp=$( jq -r '.expires // 0' "$MEMBER_CREDS_FILE" 2>/dev/null || echo 0 )
    if (( exp - now > MEMBER_CREDS_MIN_LEFT )); then
        return 0
    fi
    local role_arn="arn:aws:iam::${MEMBER_ACCOUNT}:role/${EXECUTION_ROLE_NAME}" creds
    creds=$( mgmt_cmd sts assume-role --role-arn "$role_arn" --role-session-name "awso-zeroloss-migration" \
        --duration-seconds 3600 --output json ) || {
        echo "[ERROR] Cannot assume ${role_arn}." >&2; return 1; }
    local tmp; tmp=$( mktemp "${MEMBER_CREDS_FILE}.XXXXXX" )
    echo "$creds" | jq -c --argjson e "$( _epoch_of "$( echo "$creds" | jq -r '.Credentials.Expiration' )" )" \
        '{aki: .Credentials.AccessKeyId, sak: .Credentials.SecretAccessKey, st: .Credentials.SessionToken, expires: $e}' > "$tmp"
    chmod 600 "$tmp"; mv "$tmp" "$MEMBER_CREDS_FILE"
}

# Replaces the single-stack aws_cmd. Outside an instance it is the management profile.
aws_cmd() {
    if [[ -z "$MEMBER_ACCOUNT" ]]; then
        mgmt_cmd "$@"; return
    fi
    _member_refresh_creds || return 1
    local aki sak st
    aki=$( jq -r '.aki' "$MEMBER_CREDS_FILE" ); sak=$( jq -r '.sak' "$MEMBER_CREDS_FILE" ); st=$( jq -r '.st' "$MEMBER_CREDS_FILE" )
    # AWS_PROFILE and AWS_DEFAULT_PROFILE are unset in the call itself: either one set in the environment or the shell profile
    # makes the CLI use that profile, and the call would run in the management account without any error.
    if [[ "$(uname)" == "Darwin" ]]; then
        /bin/zsh -l -c 'unset AWS_PROFILE AWS_DEFAULT_PROFILE
            export AWS_ACCESS_KEY_ID="$1" AWS_SECRET_ACCESS_KEY="$2" AWS_SESSION_TOKEN="$3"
            aws "${@:4}"' _ "$aki" "$sak" "$st" "$@"
    else
        ( unset AWS_PROFILE AWS_DEFAULT_PROFILE
          export AWS_ACCESS_KEY_ID="$aki" AWS_SECRET_ACCESS_KEY="$sak" AWS_SESSION_TOKEN="$st"
          aws "$@" )
    fi
}

# Switch aws_cmd to a member account (or back to the management account with "").
use_member_account() {
    MEMBER_ACCOUNT="$1"
    if [[ -n "$MEMBER_ACCOUNT" ]]; then
        MEMBER_CREDS_FILE="${RUN_PREFIX}_${MEMBER_ACCOUNT}.creds"
        _member_refresh_creds
    fi
}

_ss_cleanup() {
    cleanup
    rm -f "${RUN_PREFIX}"_*.creds "${RUN_PREFIX}"_*.creds.* 2>/dev/null || true
}
trap _ss_cleanup EXIT

# Run a function in a subshell with set -e in force, and put its exit code in RUN_RC. The single-stack phases stop with exit,
# which must end only that subshell, not the run. Calling it as "( f ) || handler" would be wrong: bash ignores set -e inside
# anything on the left of ||, so a failed call would not stop the phase and the next step (for example a delete) would run.
RUN_RC=0
run_isolated() {
    set +e
    ( set -euo pipefail; "$@" )
    RUN_RC=$?
    set -e
}

# ============================================================
# Global state (one file per run, next to the log)
# ============================================================
#   <RUN_PREFIX>.json                     run: StackSet names, roles, base parameters, Phase 9 answer, instances and their progress
#   .instances_state["<account>/<region>"]  in the same file: one instance's single-stack state (phases done, v2 snapshot, parameters)
#   .org_state                            in the same file: state of the once-only FER and metric rule cleanup
gstate_init() {
    echo '{"run_phases":[],"instances":[],"progress":{},"timing":{}}' > "$GLOBAL_STATE_FILE"
    chmod 600 "$GLOBAL_STATE_FILE"
}
gstate_set() {   # gstate_set '<jq filter using $v>' '<json value>'
    local tmp; tmp=$( mktemp "${GLOBAL_STATE_FILE}.XXXXXX" )
    jq --argjson v "$2" "$1" "$GLOBAL_STATE_FILE" > "$tmp" && mv "$tmp" "$GLOBAL_STATE_FILE"
    chmod 600 "$GLOBAL_STATE_FILE"
}
gstate_get() { jq -r "$1" "$GLOBAL_STATE_FILE"; }
run_phase_done() { jq -e --arg p "$1" '.run_phases | index($p) != null' "$GLOBAL_STATE_FILE" >/dev/null 2>&1; }
run_phase_mark() { gstate_set '.run_phases += [$v]' "\"$1\""; }
set_progress() { gstate_set ".progress[\"$1\"] = \$v" "\"$2\""; }
get_progress() { gstate_get ".progress[\"$1\"] // \"pending\""; }

# Settings saved on the first run, read back on --resume (flags given again win).
gstate_save_settings() {
    gstate_set '.settings = $v' "$( jq -nc \
        --arg ss "$STACKSET_NAME" --arg nss "$NEW_STACKSET_NAME" --arg hr "$HOME_REGION" --arg ar "$ADMIN_ROLE_ARN" \
        --arg er "$EXECUTION_ROLE_NAME" --arg v "$AWSO_VERSION" --arg apps "$INSTALL_APPS" --arg rp "$REPOINT_SUBSCRIPTIONS" \
        --arg d "$DEPLOYMENT" --arg o "$ORG_ID" --arg p "$AWS_PROFILE" \
        '{stackset:$ss, new_stackset:$nss, home_region:$hr, admin_role:$ar, exec_role:$er, awso_version:$v, install_apps:$apps,
          repoint:$rp, deployment:$d, org_id:$o, profile:$p}' )"
}
gstate_load_settings() {
    local s; s=$( jq -c '.settings // {}' "$GLOBAL_STATE_FILE" )
    _from() { echo "$s" | jq -r ".$1 // \"\""; }
    [[ "$STACKSET_NAME" != "SUMO-LOGIC-AWS-OBSERVABILITY" ]] || STACKSET_NAME=$( _from stackset )
    [[ -n "$NEW_STACKSET_NAME" ]]     || NEW_STACKSET_NAME=$( _from new_stackset )
    [[ -n "$HOME_REGION" ]]           || HOME_REGION=$( _from home_region )
    [[ -n "$ADMIN_ROLE_ARN" ]]        || ADMIN_ROLE_ARN=$( _from admin_role )
    [[ -n "$EXECUTION_ROLE_NAME" ]]   || EXECUTION_ROLE_NAME=$( _from exec_role )
    [[ -n "$AWSO_VERSION" ]]          || AWSO_VERSION=$( _from awso_version )
    [[ -n "$INSTALL_APPS" ]]          || INSTALL_APPS=$( _from install_apps )
    [[ -n "$REPOINT_SUBSCRIPTIONS" ]] || REPOINT_SUBSCRIPTIONS=$( _from repoint )
    INSTANCES_JSON=$( jq -c '.instances' "$GLOBAL_STATE_FILE" )
    V3_BASE_PARAMS=$( jq -c '.base_params // []' "$GLOBAL_STATE_FILE" )
}

# ============================================================
# StackSet operations (management account, home region)
# ============================================================
wait_for_stackset_operation() {
    local stackset_name="$1" operation_id="$2" timeout_secs="$3" elapsed=0 status
    log_info "Waiting for StackSet operation ${operation_id} (timeout ${timeout_secs}s)..." >&2
    while [[ $elapsed -lt $timeout_secs ]]; do
        status=$( mgmt_cmd cloudformation describe-stack-set-operation --stack-set-name "$stackset_name" \
            --operation-id "$operation_id" --region "$HOME_REGION" --output json | jq -r '.StackSetOperation.Status' )
        case "$status" in
            SUCCEEDED) log_info "  Operation ${operation_id}: SUCCEEDED" >&2; echo "$status"; return 0 ;;
            FAILED|STOPPED)
                log_error "  Operation ${operation_id}: ${status}" >&2
                mgmt_cmd cloudformation list-stack-set-operation-results --stack-set-name "$stackset_name" \
                    --operation-id "$operation_id" --region "$HOME_REGION" --output json 2>/dev/null \
                | jq -r '.Summaries[] | select(.Status != "SUCCEEDED") | "  \(.Account)/\(.Region): \(.Status) \(.StatusReason // "")"' \
                | while IFS= read -r line; do log_warn "$line" >&2; done || true
                echo "$status"; return 1 ;;
        esac
        sleep "$POLL_INTERVAL"; elapsed=$(( elapsed + POLL_INTERVAL ))
        log_info "  ... ${elapsed}s elapsed, status: ${status}" >&2
    done
    log_error "  Operation ${operation_id} timed out after ${timeout_secs}s" >&2
    echo "TIMEOUT"; return 1
}

# Wait for a RUNNING operation on a StackSet, for example one left over from a killed run.
wait_for_running_ops() {
    local stackset="$1" op
    for op in $( mgmt_cmd cloudformation list-stack-set-operations --stack-set-name "$stackset" --region "$HOME_REGION" \
            --output json 2>/dev/null | jq -r '.Summaries[]? | select(.Status == "RUNNING") | .OperationId' ); do
        log_warn "  StackSet '${stackset}' has a RUNNING operation ${op}, waiting for it."
        wait_for_stackset_operation "$stackset" "$op" "$CREATE_INSTANCES_TIMEOUT" >/dev/null || true
    done
}

# StackId of an instance ("" when the StackSet has no instance there).
instance_stack_id() {
    mgmt_cmd cloudformation describe-stack-instance --stack-set-name "$1" --stack-instance-account "$2" \
        --stack-instance-region "$3" --region "$HOME_REGION" --output json 2>/dev/null \
        | jq -r '.StackInstance.StackId // ""' 2>/dev/null || true
}

# Status of an instance: "<Status>/<DetailedStatus>" (for example CURRENT/SUCCEEDED, OUTDATED/FAILED), "" when there is none.
instance_status() {
    mgmt_cmd cloudformation describe-stack-instance --stack-set-name "$1" --stack-instance-account "$2" \
        --stack-instance-region "$3" --region "$HOME_REGION" --output json 2>/dev/null \
        | jq -r '.StackInstance | if . == null then "" else "\(.Status // "")/\(.StackInstanceStatus.DetailedStatus // "")" end' 2>/dev/null || true
}

# ============================================================
# Phase 0 — Validate Prerequisites
# ============================================================
ss_phase_validate() {
    log_phase "Phase 0: Validate Prerequisites"
    for cmd in jq curl python3; do
        command -v "$cmd" >/dev/null 2>&1 || { log_error "'$cmd' is required but not installed."; exit 1; }
    done
    python3 -c 'import yaml' 2>/dev/null || { log_error "python3 PyYAML is required (pip install pyyaml)."; exit 1; }

    local http_code
    http_code=$( curl -s -o /dev/null -w "%{http_code}" -u "${ACCESS_ID}:${ACCESS_KEY}" "${SUMO_API_URL}/api/v1/collectors?limit=1" )
    case "$http_code" in
        200) log_info "Sumo Logic credentials: OK" ;;
        401) log_error "Sumo Logic credentials invalid (HTTP 401)."; exit 1 ;;
        *)   log_error "Sumo Logic API returned HTTP ${http_code}. Check -d."; exit 1 ;;
    esac

    local aws_id
    aws_id=$( mgmt_cmd sts get-caller-identity --output json ) || { log_error "AWS credentials invalid (profile '${AWS_PROFILE}')."; exit 1; }
    MGMT_ACCOUNT_ID=$( echo "$aws_id" | jq -r '.Account' )
    log_info "Management account: ${MGMT_ACCOUNT_ID} ($( echo "$aws_id" | jq -r '.Arn' ))"

    local ss_detail
    ss_detail=$( mgmt_cmd cloudformation describe-stack-set --stack-set-name "$STACKSET_NAME" --region "$HOME_REGION" --output json 2>&1 ) \
        || { log_error "StackSet '${STACKSET_NAME}' not found in ${HOME_REGION}."; exit 1; }
    log_info "v2 StackSet '${STACKSET_NAME}' found."
    [[ "$( echo "$ss_detail" | jq -r '.StackSet.PermissionModel // "SELF_MANAGED"' )" == "SELF_MANAGED" ]] \
        || { log_error "StackSet '${STACKSET_NAME}' is SERVICE_MANAGED; this script supports SELF_MANAGED StackSets only."; exit 1; }
    [[ -n "$ADMIN_ROLE_ARN" ]] || ADMIN_ROLE_ARN=$( echo "$ss_detail" | jq -r '.StackSet.AdministrationRoleARN // ""' )
    [[ -n "$EXECUTION_ROLE_NAME" ]] || EXECUTION_ROLE_NAME=$( echo "$ss_detail" | jq -r '.StackSet.ExecutionRoleName // "AWSControlTowerExecution"' )
    log_info "Admin role: ${ADMIN_ROLE_ARN:-<none>}   Execution role: ${EXECUTION_ROLE_NAME}"

    [[ -n "$NEW_STACKSET_NAME" ]] || NEW_STACKSET_NAME="sumologic-awso-${TARGET_VERSION//./}"   # a StackSet name cannot hold dots
    [[ "$NEW_STACKSET_NAME" != "$STACKSET_NAME" ]] || { log_error "The v3 StackSet name must differ from the v2 one (-n)."; exit 1; }

    if [[ -n "$( mgmt_cmd cloudformation list-stack-set-operations --stack-set-name "$STACKSET_NAME" --region "$HOME_REGION" \
            --output json | jq -r '.Summaries[] | select(.Status == "RUNNING") | .OperationId' )" ]]; then
        log_error "StackSet '${STACKSET_NAME}' has a running operation. Wait for it to finish."; exit 1
    fi
    [[ -z "$AWSO_VERSION" ]] || _assert_supported_awso_version "$AWSO_VERSION"

    # The target template must name its trail from the stack id, or every v3 instance fails next to its v2 trail.
    # The single-stack guard skips itself without a snapshot, so a trail is assumed here.
    STATE_FILE=$( mktemp "${RUN_PREFIX}_guard.XXXXXX" ); echo '{"snapshot":{"trail":{}}}' > "$STATE_FILE"
    assert_trail_name_does_not_collide
    rm -f "$STATE_FILE"; STATE_FILE=""
    log_info "Validation complete, nothing has been changed yet."
}

# ============================================================
# Phase 1 — Enumerate Stack Instances
# ============================================================
ss_phase_enumerate() {
    log_phase "Phase 1: Enumerate Stack Instances"
    local raw="[]" token="" page
    while true; do
        local args=( cloudformation list-stack-instances --stack-set-name "$STACKSET_NAME" --region "$HOME_REGION" --output json )
        [[ -n "$token" ]] && args+=( --next-token "$token" )
        page=$( mgmt_cmd "${args[@]}" )
        raw=$( jq -sc 'add' <<< "$raw $( echo "$page" | jq -c '.Summaries' )" )
        token=$( echo "$page" | jq -r '.NextToken // ""' )
        [[ -z "$token" ]] && break
    done
    [[ "$( echo "$raw" | jq 'length' )" -gt 0 ]] || { log_error "No instances in '${STACKSET_NAME}'."; exit 1; }
    log_info "Found $( echo "$raw" | jq 'length' ) instance(s). Reading the version of each..."

    local all="[]" inst account region stack_id status version
    while IFS= read -r inst; do
        account=$( echo "$inst" | jq -r '.Account' ); region=$( echo "$inst" | jq -r '.Region' )
        stack_id=$( echo "$inst" | jq -r '.StackId // ""' )
        status=$( echo "$inst" | jq -r '.StackInstanceStatus.DetailedStatus // .Status // "UNKNOWN"' )
        version="unknown"
        if [[ -n "$stack_id" ]]; then
            use_member_account "$account"
            version=$( aws_cmd cloudformation describe-stacks --stack-name "$stack_id" --region "$region" --output json 2>/dev/null \
                | jq -r '.Stacks[0].Description // ""' | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1 ) || true
            use_member_account ""
            version="${version:-unknown}"
        fi
        all=$( echo "$all" | jq -c --arg a "$account" --arg r "$region" --arg s "$stack_id" --arg v "$version" --arg st "$status" \
            '. + [{account:$a, region:$r, stack_id:$s, version:$v, status:$st}]' )
    done < <( echo "$raw" | jq -c '.[]' )
    ss_select_instances "$all"
}

# Which instances to migrate: v3.x, unsupported versions and instances that are not SUCCEEDED are skipped.
ss_select_instances() {
    local all="$1" mode="${SELECT_MODE}"
    if [[ -z "$mode" ]]; then
        read -r -p "  Migrate all instances or select specific ones? (all/select) [all]: " mode < /dev/tty || mode=""
        [[ "$mode" == "select" || "$mode" == "s" ]] && mode="select" || mode="all"
    fi
    printf "  %-4s  %-14s  %-16s  %-10s  %-12s  %s\n" "#" "Account" "Region" "Version" "Status" "Action"
    local picked="[]" idx=0 inst account region version status minor action yn
    while IFS= read -r inst; do
        idx=$(( idx + 1 ))
        account=$( echo "$inst" | jq -r '.account' ); region=$( echo "$inst" | jq -r '.region' )
        version=$( echo "$inst" | jq -r '.version' ); status=$( echo "$inst" | jq -r '.status' )
        minor=$( echo "$version" | sed 's/^v//' | cut -d. -f1-2 )
        if [[ "$version" == v3.* ]]; then action="skip (already v3)"
        elif ! _is_supported_awso_version "$minor"; then action="skip (version not supported)"
        elif [[ "$status" != "SUCCEEDED" ]]; then action="skip (instance status ${status})"
        elif [[ "$mode" == "select" ]]; then
            read -r -p "  $( printf '%-4s  %-14s  %-16s  %-10s  %-12s' "$idx" "$account" "$region" "$version" "$status" )  migrate? [y/n]: " yn < /dev/tty || yn=n
            [[ "$yn" == [yY]* ]] && action="migrate" || action="skip (not selected)"
        else action="migrate"
        fi
        [[ "$mode" == "select" && "$action" == "migrate" ]] || \
            printf "  %-4s  %-14s  %-16s  %-10s  %-12s  %s\n" "$idx" "$account" "$region" "$version" "$status" "$action"
        if [[ "$action" == "migrate" ]]; then
            picked=$( echo "$picked" | jq -c --argjson i "$inst" '. + [$i]' )
            if [[ -z "$AWSO_VERSION" ]]; then AWSO_VERSION="$minor"; log_info "AWSO version: v${AWSO_VERSION} (from ${account}/${region})"; fi
        fi
    done < <( echo "$all" | jq -c '.[]' )
    [[ "$( echo "$picked" | jq 'length' )" -gt 0 ]] || { log_info "No instance to migrate."; exit 0; }
    INSTANCES_JSON="$picked"
    log_info "$( echo "$picked" | jq 'length' ) instance(s) will be migrated, one at a time, in this order."
}

# ============================================================
# Phase 2 — Map Base Parameters and Confirm
# ============================================================
ss_phase_map_and_confirm() {
    log_phase "Phase 2: Map Base Parameters and Confirm"
    local raw
    raw=$( mgmt_cmd cloudformation describe-stack-set --stack-set-name "$STACKSET_NAME" --region "$HOME_REGION" --output json \
        | jq -c '.StackSet.Parameters' )
    # Section3a follows the v2 StackSet unless --install-apps was given
    [[ -n "$INSTALL_APPS" ]] || INSTALL_APPS=$( echo "$raw" | jq -r '[.[] | select(.ParameterKey == "Section3aInstallObservabilityApps") | .ParameterValue][0] // "Yes"' )
    # Bucket names are instance overrides (each region has its own bucket), so the base parameters carry none.
    CAPTURED_BUCKET_ALB="" CAPTURED_BUCKET_CLOUDTRAIL="" CAPTURED_BUCKET_ELB=""
    V3_BASE_PARAMS=$( map_params_v215 "$raw" )
    [[ "$( echo "$V3_BASE_PARAMS" | jq 'length' )" -gt 0 ]] || { log_error "Parameter mapping produced an empty list."; exit 1; }

    log_info "Base parameters of the v3 StackSet '${NEW_STACKSET_NAME}' (${TARGET_VERSION}):"
    print_mapped_params "$V3_BASE_PARAMS"
    echo ""
    log_info "Instances, in the order they are migrated (each one completely before the next):"
    echo "$INSTANCES_JSON" | jq -r 'to_entries[] | "  \(.key + 1). \(.value.account)/\(.value.region)  \(.value.version)"' | tee >( _log_to_file )

    if [[ "$DRY_RUN" == true ]]; then
        log_info "──── DRY RUN complete. Nothing was changed. ────"; exit 0
    fi

    # Phase 9 is asked once for every instance (the single-stack script would ask in each instance's Phase 9).
    if [[ -z "$REPOINT_SUBSCRIPTIONS" ]]; then
        log_info "Phase 9 of each instance: re-point the CloudWatch Logs subscription filters still on the v2 destination to v3?"
        log_info "  YES  Check every log group of each instance's region (about 20 minutes per 1000 log groups, longer if AWS throttles)."
        log_info "  NO   Skip the scan. Log groups still on v2 stop delivering once v2 is deleted, unless v3's connector subscribes them."
        local answer
        while true; do
            read -r -p "Re-point subscription filters in every instance? [yes/no]: " answer < /dev/tty \
                || { log_error "No answer read. Re-run with --repoint-subscriptions YES|NO."; exit 1; }
            case "$( echo "$answer" | tr '[:upper:]' '[:lower:]' )" in
                yes|y) REPOINT_SUBSCRIPTIONS="Yes"; break ;;
                no|n)  REPOINT_SUBSCRIPTIONS="No";  break ;;
                *) echo "Please answer yes or no." ;;
            esac
        done
    fi

    echo ""
    log_warn "Changes that will be made:"
    log_warn "  - v3 StackSet '${NEW_STACKSET_NAME}' is created (no instances yet)."
    [[ "$INSTALL_APPS" == "Yes" ]] && log_warn "  - AWSO FERs are renamed and disabled, AWSO metric rules deleted (once, organisation wide)."
    log_warn "  - For each instance above, one at a time: RemoveOnDeleteStack=false and DeletionPolicy: Retain on v2, v3 instance"
    log_warn "    created, sources moved to v3's role, subscription filters re-pointed (${REPOINT_SUBSCRIPTIONS}), v2 drained,"
    log_warn "    checks, then the v2 instance deleted from '${STACKSET_NAME}' (bucket, bucket policy, DLQ retained)."
    log_warn "  - Instances not reached keep running on v2. '${STACKSET_NAME}' itself is not deleted."
    echo ""
    local confirm
    read -r -p "Proceed? Type 'yes' to continue: " confirm < /dev/tty || confirm=""
    [[ "$confirm" == "yes" ]] || { log_info "Aborted by user. Nothing was changed."; exit 0; }
}

# ============================================================
# Phase 3 — FER Cleanup, Metric Rules Cleanup (once)
# ============================================================
ss_phase_fer_metric() {
    log_phase "Phase 3: FER Cleanup, Metric Rules Cleanup"
    STATE_FILE="$GLOBAL_STATE_FILE"; STATE_PATH='.org_state'   # the run file, sub-tree .org_state
    [[ "$( gstate_get '.org_state // "null"' )" != "null" ]] || gstate_set '.org_state = $v' '{"completed":[]}'
    local rc
    run_isolated phase_cleanup_fer_metric; rc=$RUN_RC
    STATE_FILE=""; STATE_PATH=""
    if [[ $rc -eq 2 ]]; then
        log_error "Not enough FER quota. Free it as listed above, then resume:"
        log_error "  $0 --resume --state-file ${GLOBAL_STATE_FILE} -d ${DEPLOYMENT} -i ${ACCESS_ID} -k '***' -o ${ORG_ID} -r ${HOME_REGION}"
        exit 2
    fi
    [[ $rc -eq 0 ]] || { log_error "FER / metric rule cleanup failed (exit ${rc}). Nothing else was changed."; exit 1; }
}

# ============================================================
# Phase 4 — Create v3 StackSet
# ============================================================
# An existing v3 StackSet keeps the parameters it was created with, and a new instance takes every parameter that is not an
# override from the StackSet. So a changed base parameter (for example --install-apps NO, or an edited state file) would be
# ignored without a word. Compare them, and update the StackSet when it differs and nothing is running on it.
ss_sync_stackset_params() {
    local existing="$1" diff
    # the keys that are per-instance overrides or secrets are not compared
    diff=$( jq -nr --argjson cur "$( echo "$existing" | jq -c '.StackSet.Parameters // []' )" --argjson want "$V3_BASE_PARAMS" '
        ($cur | map({(.ParameterKey): .ParameterValue}) | add // {}) as $c
        | ($want | map({(.ParameterKey): .ParameterValue}) | add // {}) as $w
        | [ $w | to_entries[]
            | select(.key | test("AccessKey|AccessID|Section2aAccountAlias|Section5dALBS3LogsBucketName|Section6cCloudTrailLogsBucketName|Section8dELBS3LogsBucketName") | not)
            | select(($c[.key] // "") != .value)
            | "  \(.key): StackSet has \"\($c[.key] // "")\", this run wants \"\(.value)\"" ] | .[]' )
    if [[ -z "$diff" ]]; then
        log_info "The parameters of '${NEW_STACKSET_NAME}' match this run ✓"; return 0
    fi
    log_warn "The parameters of '${NEW_STACKSET_NAME}' differ from this run. New instances use the StackSet's values:"
    echo "$diff" | tee >( _log_to_file )
    if [[ -n "$( mgmt_cmd cloudformation list-stack-set-operations --stack-set-name "$NEW_STACKSET_NAME" --region "$HOME_REGION" \
            --output json | jq -r '.Summaries[]? | select(.Status == "RUNNING") | .OperationId' )" ]]; then
        log_error "An operation is running on '${NEW_STACKSET_NAME}', so its parameters cannot be changed now. Wait for it to end, then --resume."
        exit 1
    fi
    log_info "Updating the parameters of '${NEW_STACKSET_NAME}' (instances already in it are not changed by this run)..."
    local args=( cloudformation update-stack-set --stack-set-name "$NEW_STACKSET_NAME" --use-previous-template
        --parameters "$( echo "$V3_BASE_PARAMS" | jq -c '.' )"
        --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND --region "$HOME_REGION" --output json )
    [[ -n "$ADMIN_ROLE_ARN" ]] && args+=( --administration-role-arn "$ADMIN_ROLE_ARN" )
    [[ -n "$EXECUTION_ROLE_NAME" ]] && args+=( --execution-role-name "$EXECUTION_ROLE_NAME" )
    local op result
    op=$( mgmt_cmd "${args[@]}" | jq -r '.OperationId' ) || { log_error "update-stack-set failed."; exit 1; }
    result=$( wait_for_stackset_operation "$NEW_STACKSET_NAME" "$op" 1800 ) || true
    [[ "$result" == "SUCCEEDED" ]] || { log_error "update-stack-set ended with ${result}."; exit 1; }
    log_info "StackSet '${NEW_STACKSET_NAME}' parameters updated."
}

ss_phase_create_stackset() {
    log_phase "Phase 4: Create v3 StackSet '${NEW_STACKSET_NAME}'"
    local existing
    if existing=$( mgmt_cmd cloudformation describe-stack-set --stack-set-name "$NEW_STACKSET_NAME" --region "$HOME_REGION" --output json 2>/dev/null ); then
        log_info "StackSet '${NEW_STACKSET_NAME}' already exists, new instances are added to it."
        ss_sync_stackset_params "$existing"
        return 0
    fi
    local args=( cloudformation create-stack-set --stack-set-name "$NEW_STACKSET_NAME" --template-url "$V3_TEMPLATE_URL"
        --parameters "$( echo "$V3_BASE_PARAMS" | jq -c '.' )"
        --capabilities CAPABILITY_IAM CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND
        --permission-model SELF_MANAGED --region "$HOME_REGION" --output json )
    [[ -n "$ADMIN_ROLE_ARN" ]] && args+=( --administration-role-arn "$ADMIN_ROLE_ARN" )
    [[ -n "$EXECUTION_ROLE_NAME" ]] && args+=( --execution-role-name "$EXECUTION_ROLE_NAME" )
    mgmt_cmd "${args[@]}" >/dev/null || { log_error "create-stack-set failed."; exit 1; }
    log_info "StackSet '${NEW_STACKSET_NAME}' created with the ${TARGET_VERSION} template."
}

# ============================================================
# Per-instance StackSet steps (replace the single-stack versions)
# ============================================================
# Instance phase 2 maps parameters. The run confirmation is Phase 2. Each instance only records its parameters: the base parameters with this instance's
# alias and buckets, which are passed as instance overrides in instance phase 7.
phase_map_and_confirm() {
    log_phase "Phase 2: Map Parameters (instance overrides)"
    local v2_params; v2_params=$( echo "$STACK_JSON" | jq '.Stacks[0].Parameters' )
    local params; params=$( map_params_v215 "$v2_params" )
    state_set '.params = $v' "$params"
    state_set '.old_stack = $v' "\"${STACK_NAME}\""
    log_info "  Alias: $( echo "$params" | jq -r '[.[] | select(.ParameterKey=="Section2aAccountAlias") | .ParameterValue][0] // ""' )"
    log_info "  Buckets: ALB=${CAPTURED_BUCKET_ALB:-<none>} CT=${CAPTURED_BUCKET_CLOUDTRAIL:-<none>} ELB=${CAPTURED_BUCKET_ELB:-<none>}"
}

# Instance phase 3 through the StackSet: a direct update-stack on an instance stack would be undone by the next StackSet operation.
phase_ensure_remove_on_delete() {
    log_phase "Phase 3: Ensure RemoveOnDeleteStack=false (StackSet instance)"
    local cur; cur=$( echo "$STACK_JSON" | jq -r '[.Stacks[0].Parameters[] | select(.ParameterKey=="Section1eSumoLogicResourceRemoveOnDeleteStack") | .ParameterValue][0] // ""' )
    if [[ "$cur" == "false" ]]; then log_info "RemoveOnDeleteStack: false ✓"; return 0; fi
    log_info "RemoveOnDeleteStack is '${cur}', updating the instance to 'false'..."
    wait_for_running_ops "$STACKSET_NAME"
    local op result
    op=$( mgmt_cmd cloudformation update-stack-instances --stack-set-name "$STACKSET_NAME" \
        --accounts "$INST_ACCOUNT" --regions "$INST_REGION" \
        --parameter-overrides "ParameterKey=Section1eSumoLogicResourceRemoveOnDeleteStack,ParameterValue=false" \
            "ParameterKey=Section1bSumoLogicAccessID,ParameterValue=${ACCESS_ID}" \
            "ParameterKey=Section1cSumoLogicAccessKey,ParameterValue=${ACCESS_KEY}" \
        --operation-preferences "MaxConcurrentCount=1,FailureToleranceCount=0" \
        --region "$HOME_REGION" --output json | jq -r '.OperationId' ) || { log_error "update-stack-instances failed."; exit 1; }
    result=$( wait_for_stackset_operation "$STACKSET_NAME" "$op" 1800 ) || true
    [[ "$result" == "SUCCEEDED" ]] || { log_error "RemoveOnDeleteStack update ended with ${result}. v2 is still running."; exit 1; }
    STACK_JSON=$( aws_cmd cloudformation describe-stacks --stack-name "${STACK_NAME}" --region "${REGION}" --output json )
    log_info "RemoveOnDeleteStack is now false."
}

# Instance phase 7 through the StackSet: one create-stack-instances for this account and region, with its own alias and buckets.
phase_deploy_v3() {
    log_phase "Phase 7: Deploy v3 Instance in '${NEW_STACKSET_NAME}' (v2 still running)"
    local sid; sid=$( instance_stack_id "$NEW_STACKSET_NAME" "$INST_ACCOUNT" "$INST_REGION" )
    if [[ -z "$sid" ]]; then
        local alias overrides
        alias=$( state_get '[.params[] | select(.ParameterKey=="Section2aAccountAlias") | .ParameterValue][0] // ""' )
        overrides=( "ParameterKey=Section2aAccountAlias,ParameterValue=${alias}"
                    "ParameterKey=Section1bSumoLogicAccessID,ParameterValue=${ACCESS_ID}"
                    "ParameterKey=Section1cSumoLogicAccessKey,ParameterValue=${ACCESS_KEY}" )
        local k b
        for k in Section5dALBS3LogsBucketName Section6cCloudTrailLogsBucketName Section8dELBS3LogsBucketName; do
            b=$( state_get "[.params[] | select(.ParameterKey==\"${k}\") | .ParameterValue][0] // \"\"" )
            [[ -n "$b" ]] && overrides+=( "ParameterKey=${k},ParameterValue=${b}" )
        done
        log_info "  Overrides: alias=${alias} ALB=${CAPTURED_BUCKET_ALB:-<none>} CT=${CAPTURED_BUCKET_CLOUDTRAIL:-<none>} ELB=${CAPTURED_BUCKET_ELB:-<none>}"
        wait_for_running_ops "$NEW_STACKSET_NAME"
        local op result
        op=$( mgmt_cmd cloudformation create-stack-instances --stack-set-name "$NEW_STACKSET_NAME" \
            --accounts "$INST_ACCOUNT" --regions "$INST_REGION" --parameter-overrides "${overrides[@]}" \
            --operation-preferences "MaxConcurrentCount=1,FailureToleranceCount=0" \
            --region "$HOME_REGION" --output json | jq -r '.OperationId' ) || { log_error "create-stack-instances failed."; exit 1; }
        result=$( wait_for_stackset_operation "$NEW_STACKSET_NAME" "$op" "$CREATE_INSTANCES_TIMEOUT" ) || true
        if [[ "$result" != "SUCCEEDED" ]]; then
            log_error "v3 instance ${INST_ACCOUNT}/${INST_REGION} ended with ${result}."
            restore_after_failed_deploy
            log_error "v2 is still running. Remove the failed instance from '${NEW_STACKSET_NAME}', fix the cause, then --resume."
            exit 1
        fi
        sid=$( instance_stack_id "$NEW_STACKSET_NAME" "$INST_ACCOUNT" "$INST_REGION" )
    else
        # An instance record can outlive its stack: after a failed create the stack is rolled back and deleted, and the record
        # stays in the StackSet. It is only the v3 instance this run needs when it is current and its stack exists.
        local ist; ist=$( instance_status "$NEW_STACKSET_NAME" "$INST_ACCOUNT" "$INST_REGION" )
        local sname; sname=$( echo "$sid" | cut -d/ -f2 )
        if [[ "$ist" != "CURRENT/SUCCEEDED" ]] || \
           ! aws_cmd cloudformation describe-stacks --stack-name "$sid" --region "$INST_REGION" >/dev/null 2>&1; then
            log_error "The v3 StackSet '${NEW_STACKSET_NAME}' already has an instance for ${INST_ACCOUNT}/${INST_REGION}, but it is not usable"
            log_error "  (instance status: ${ist:-unknown}, stack: ${sname}). It is most likely left from a failed create."
            log_error "  Remove it, then --resume. v2 is still running and nothing was lost:"
            log_error "  aws cloudformation delete-stack-instances --stack-set-name ${NEW_STACKSET_NAME} --accounts ${INST_ACCOUNT} --regions ${INST_REGION} --no-retain-stacks --region ${HOME_REGION}"
            exit 1
        fi
        log_info "v3 instance already exists (${ist}), continuing with it."
    fi
    [[ -n "$sid" ]] || { log_error "v3 instance has no stack."; exit 1; }
    NEW_STACK_NAME=$( echo "$sid" | cut -d/ -f2 )
    state_set '.new_stack = $v' "\"${NEW_STACK_NAME}\""
    log_info "v3 stack: ${NEW_STACK_NAME}"
}

# Instance phase 12 through the StackSet: remove this instance from the v2 StackSet and delete its stack. The resources protected in
# instance phase 4 stay. A failed delete falls back to deleting the stack in the member account with --retain-resources.
phase_delete_v2() {
    log_phase "Phase 12: Delete v2 Instance from '${STACKSET_NAME}' (retained resources kept)"
    if [[ -z "$( instance_stack_id "$STACKSET_NAME" "$INST_ACCOUNT" "$INST_REGION" )" ]]; then
        log_info "v2 instance is no longer in '${STACKSET_NAME}', already deleted."
    else
        wait_for_running_ops "$STACKSET_NAME"
        local op result
        op=$( mgmt_cmd cloudformation delete-stack-instances --stack-set-name "$STACKSET_NAME" \
            --accounts "$INST_ACCOUNT" --regions "$INST_REGION" --no-retain-stacks \
            --operation-preferences "MaxConcurrentCount=1,FailureToleranceCount=0" \
            --region "$HOME_REGION" --output json | jq -r '.OperationId' ) || { log_error "delete-stack-instances failed."; exit 1; }
        result=$( wait_for_stackset_operation "$STACKSET_NAME" "$op" "$DELETE_INSTANCES_TIMEOUT" ) || true
        if [[ "$result" != "SUCCEEDED" ]]; then
            log_warn "Instance delete ended with ${result}, deleting the stack in the account with retained resources..."
            phase_delete_retain_only_or_wait
            # the stack is gone, remove the instance record and keep the (already deleted) stack
            op=$( mgmt_cmd cloudformation delete-stack-instances --stack-set-name "$STACKSET_NAME" \
                --accounts "$INST_ACCOUNT" --regions "$INST_REGION" --retain-stacks \
                --operation-preferences "MaxConcurrentCount=1,FailureToleranceCount=0" \
                --region "$HOME_REGION" --output json | jq -r '.OperationId' )
            result=$( wait_for_stackset_operation "$STACKSET_NAME" "$op" "$DELETE_INSTANCES_TIMEOUT" ) || true
            [[ "$result" == "SUCCEEDED" ]] || { log_error "Could not remove the instance from '${STACKSET_NAME}' (${result})."; exit 1; }
        fi
        [[ -z "$( instance_stack_id "$STACKSET_NAME" "$INST_ACCOUNT" "$INST_REGION" )" ]] \
            || { log_error "${INST_ACCOUNT}/${INST_REGION} is still in '${STACKSET_NAME}' after the delete."; exit 1; }
        log_info "v2 instance deleted."
    fi
    cleanup_orphaned_nested_stacks "$STACK_NAME"
    local u
    while IFS= read -r u; do
        [[ -n "$u" ]] && aws_cmd s3 rm "$u" --region "${REGION}" >/dev/null 2>&1 || true
    done < <( state_jq -r '.protect_keys[]?' )
}

# The single-stack retain path, used when the StackSet delete failed: the stack is DELETE_FAILED in the member account.
phase_delete_retain_only_or_wait() {
    local st
    st=$( aws_cmd cloudformation describe-stacks --stack-name "${STACK_NAME}" --region "${REGION}" --query 'Stacks[0].StackStatus' --output text 2>/dev/null || echo "DELETE_COMPLETE" )
    case "$st" in
        DELETE_COMPLETE) log_info "v2 stack is already gone." ;;
        DELETE_FAILED)   phase_delete_retain_only ;;
        *) log_error "v2 stack is ${st} after the failed instance delete. Fix it, then --resume."; exit 1 ;;
    esac
}

# The per-instance report (run inside the instance, after Phase 13).
instance_report() {
    local c; c=$( state_jq -c '.cutover // {}' )
    log_info "Instance ${INST_ACCOUNT}/${INST_REGION} done: v2 '${STACK_NAME}' deleted, v3 '${NEW_STACK_NAME}'," \
        "sources patched ${SOURCES_PATCHED}, filters re-pointed $( echo "$c" | jq -r '.repointed // "-"' )."
}

# ============================================================
# Migrate one instance (runs in a subshell, see run_isolated)
# ============================================================
INST_ACCOUNT=""
INST_REGION=""

migrate_instance() {
    INST_ACCOUNT="$1"; INST_REGION="$2"
    LOG_PHASE_RENAME=1   # inside an instance the phases are logged as "Instance phase N" (see log_phase), not as phases of the run
    local key="${INST_ACCOUNT}_${INST_REGION}"
    REGION="$INST_REGION"; ACCOUNT_ID="$INST_ACCOUNT"
    STATE_FILE="$GLOBAL_STATE_FILE"; STATE_PATH=".instances_state[\"${INST_ACCOUNT}/${INST_REGION}\"]"   # the run file, this instance's sub-tree
    SOURCES_PATCHED=0; PATCH_FAILURES=0
    CAPTURED_BUCKET_ALB="" CAPTURED_BUCKET_CLOUDTRAIL="" CAPTURED_BUCKET_ELB=""

    use_member_account "$INST_ACCOUNT"

    local sid; sid=$( instance_stack_id "$STACKSET_NAME" "$INST_ACCOUNT" "$INST_REGION" )
    if [[ "$( state_get '. // "null"' )" == "null" ]]; then
        [[ -n "$sid" ]] || { log_error "${INST_ACCOUNT}/${INST_REGION} is not in '${STACKSET_NAME}'."; exit 1; }
        gstate_set ".instances_state[\"${INST_ACCOUNT}/${INST_REGION}\"] = \$v" \
            '{"completed":[],"params":[],"snapshot":{},"temp_trail":"","fer_renamed":0,"old_stack":"","aws_version":""}'
        state_set '.v2_stack_id = $v' "\"${sid}\""
    fi
    # The answer given once for the run, so each instance's Phase 9 does not ask again
    state_set '.repoint_subscriptions = $v' "\"${REPOINT_SUBSCRIPTIONS}\""
    sid=$( state_get '.v2_stack_id' )
    STACK_NAME=$( echo "$sid" | cut -d/ -f2 )
    NEW_STACK_NAME=$( state_get '.new_stack // ""' )

    if ! phase_is_done 12; then   # after Phase 12 the v2 stack no longer exists
        STACK_JSON=$( aws_cmd cloudformation describe-stacks --stack-name "$STACK_NAME" --region "$REGION" --output json ) \
            || { log_error "Cannot read the v2 stack ${STACK_NAME} in ${INST_ACCOUNT}/${INST_REGION}."; exit 1; }
    fi
    # On resume, the buckets come from the saved parameters (Phase 1a does not run again)
    if phase_is_done 1; then
        CAPTURED_BUCKET_ALB=$(        state_get '[.params[]|select(.ParameterKey=="Section5dALBS3LogsBucketName")|.ParameterValue][0] // ""' )
        CAPTURED_BUCKET_CLOUDTRAIL=$( state_get '[.params[]|select(.ParameterKey=="Section6cCloudTrailLogsBucketName")|.ParameterValue][0] // ""' )
        CAPTURED_BUCKET_ELB=$(        state_get '[.params[]|select(.ParameterKey=="Section8dELBS3LogsBucketName")|.ParameterValue][0] // ""' )
    fi
    log_info "v2 stack: ${STACK_NAME}   state: ${STATE_FILE} (${INST_ACCOUNT}/${INST_REGION})"

    run_phase 1  phase_snapshot
    run_phase 2  phase_map_and_confirm
    # 3 before 4: instance phase 3 is a StackSet update, which puts the StackSet's templates back on the nested stacks. instance phase 4 then sets
    # DeletionPolicy: Retain on those nested stacks directly, and Phase 12's delete-stack-instances deletes this same stack with
    # the patched templates. No StackSet operation may touch the v2 instance between 4 and 12.
    run_phase 3  phase_ensure_remove_on_delete
    run_phase 4  phase_protect_v2
    run_phase 6  phase_trail_handoff
    # A resumed instance can have phase 7 marked done while its v3 stack was rolled back and deleted afterwards (the state keeps the
    # name). Then phase 7 has to run again, so take it out of the done list instead of failing in phase 8 on a stack that is gone.
    if phase_is_done 7 && [[ -n "$NEW_STACK_NAME" ]] && \
       ! aws_cmd cloudformation describe-stacks --stack-name "$NEW_STACK_NAME" --region "$REGION" >/dev/null 2>&1; then
        log_warn "The v3 stack '${NEW_STACK_NAME}' saved for this instance no longer exists: phase 7 will run again."
        state_set '.completed -= [7, 8, 9, 10, 11]' '0'; state_set '.new_stack = $v' '""'; NEW_STACK_NAME=""
    fi
    run_phase 7  phase_deploy_v3
    run_phase 8  phase_verify_and_patch
    run_phase 9  phase_cutover_logs
    run_phase 10 phase_drain_v2
    run_phase 11 phase_predelete_gate
    run_phase 12 phase_delete_v2
    run_phase 13 phase_postdelete_repair
    instance_report
}

# ============================================================
# Phase 6 — Migration Summary
# ============================================================
ss_phase_report() {
    log_phase "Phase 6: Migration Summary"
    printf "  %-14s  %-16s  %-12s  %-10s  %s\n" "Account" "Region" "Progress" "Time" "State file" | tee >( _log_to_file )
    local inst a r k p t
    while IFS= read -r inst; do
        a=$( echo "$inst" | jq -r '.account' ); r=$( echo "$inst" | jq -r '.region' ); k="${a}/${r}"
        p=$( get_progress "$k" )
        t=$( gstate_get ".timing[\"$k\"].seconds // \"\"" )
        [[ -n "$t" ]] && t="$(( t / 60 ))m$(( t % 60 ))s"
        printf "  %-14s  %-16s  %-12s  %-10s  %s\n" "$a" "$r" "$p" "${t:--}" "${RUN_PREFIX}_${a}_${r}.json" | tee >( _log_to_file )
    done < <( echo "$INSTANCES_JSON" | jq -c '.[]' )
    echo ""
    log_info "v2 StackSet '${STACKSET_NAME}' is kept. Delete it yourself once it has no instance you still need."
    log_info "Retained v2 resources (buckets, bucket policies, DLQs, auto-enable resources) are listed in each instance's log section."
    log_info "Log: ${LOG_FILE}   Run state: ${GLOBAL_STATE_FILE}"
    log_warn "The state files hold the Sumo access key (mode 600). Delete them when the migration is finished."
}

# ============================================================
# Main
# ============================================================
ss_help_text() {
    cat <<HELP

Usage: $0 -d DEPLOYMENT -i ACCESS_ID -k ACCESS_KEY -o ORG_ID -r HOME_REGION [OPTIONS]

Zero-data-loss migration of an AWSO v2.x StackSet to a new ${TARGET_VERSION} StackSet. Each account/region instance is migrated
completely, v3 deployed while v2 keeps running and v2 deleted last, before the next one starts.

Required:
  -d DEPLOYMENT        Sumo Logic deployment (us1, us2, kr, eu, de, au, jp, ca, ch, fed, esc)
  -i ACCESS_ID         Sumo Logic access ID
  -k ACCESS_KEY        Sumo Logic access key (omit to be prompted)
  -o ORG_ID            Sumo Logic org ID
  -r HOME_REGION       Region of the StackSets (the StackSet administrator region)

Optional:
  -s STACKSET_NAME     v2 StackSet (default: SUMO-LOGIC-AWS-OBSERVABILITY)
  -n NEW_STACKSET_NAME v3 StackSet (default: sumologic-awso-${TARGET_VERSION//./}; must differ from -s)
  -v AWSO_VERSION      2.15, 2.14, 2.13, 2.12 (auto-detected if omitted)
  -p AWS_PROFILE       AWS CLI profile of the management account (default: default)
  --admin-role-arn ARN StackSet administration role (default: the v2 StackSet's)
  --execution-role N   Execution role in the member accounts (default: the v2 StackSet's, else AWSControlTowerExecution)
  --all | --select     Migrate every v2 instance, or choose them one by one (default: asked)
  --repoint-subscriptions YES|NO
                       Phase 9 of each instance: re-point the subscription filters still on the v2 destination (default: asked once)
  --install-apps YES|NO  Override Section3aInstallObservabilityApps (default: the value of the v2 StackSet)
  --dry-run            List the instances and the mapped parameters, change nothing (run this first)
  --resume             Continue an interrupted run (requires --state-file)
  --state-file PATH    Run state file (./awso_zeroloss_stackset_migration_<ts>.json)
  -h, --help

Files (one pair per run): ./awso_zeroloss_stackset_migration_<ts>.log and ./awso_zeroloss_stackset_migration_<ts>.json (run and instances)

HELP
}

ss_parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d) DEPLOYMENT="$2"; shift 2 ;;
            -i) ACCESS_ID="$2"; shift 2 ;;
            -k) ACCESS_KEY="$2"; shift 2 ;;
            -o) ORG_ID="$2"; shift 2 ;;
            -r) HOME_REGION="$2"; shift 2 ;;
            -s|--stackset-name) STACKSET_NAME="$2"; shift 2 ;;
            -n|--new-stackset-name) NEW_STACKSET_NAME="$2"; shift 2 ;;
            -v) AWSO_VERSION="$2"; shift 2 ;;
            -p) AWS_PROFILE="$2"; shift 2 ;;
            --admin-role-arn) ADMIN_ROLE_ARN="$2"; shift 2 ;;
            --execution-role) EXECUTION_ROLE_NAME="$2"; shift 2 ;;
            --all) SELECT_MODE="all"; shift ;;
            --select) SELECT_MODE="select"; shift ;;
            --repoint-subscriptions) REPOINT_SUBSCRIPTIONS="$2"; shift 2 ;;
            --install-apps) INSTALL_APPS="$2"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --resume) RESUME=true; shift ;;
            --state-file) GLOBAL_STATE_FILE="$2"; shift 2 ;;
            -h|--help) ss_help_text; exit 0 ;;
            *) echo -e "${RED}Unknown option: $1${NC}"; ss_help_text; exit 1 ;;
        esac
    done
    local missing=""
    [[ -z "$DEPLOYMENT" ]] && missing="$missing -d"
    [[ -z "$ACCESS_ID" ]]  && missing="$missing -i"
    [[ -z "$ORG_ID" ]]     && missing="$missing -o"
    [[ "$RESUME" == true && -z "$GLOBAL_STATE_FILE" ]] && missing="$missing --state-file"
    [[ "$RESUME" == true || -n "$HOME_REGION" ]] || missing="$missing -r"
    [[ -z "$missing" ]] || { echo -e "${RED}Missing required:${missing}${NC}"; ss_help_text; exit 1; }
    if [[ -z "$ACCESS_KEY" ]]; then
        read -r -s -p "Enter Sumo Logic Access Key: " ACCESS_KEY < /dev/tty; echo ""
        [[ -n "$ACCESS_KEY" ]] || { echo -e "${RED}Access key is required.${NC}"; exit 1; }
    fi
    local v
    for v in REPOINT_SUBSCRIPTIONS INSTALL_APPS; do
        case "$( echo "${!v}" | tr '[:upper:]' '[:lower:]' )" in
            "") ;; yes) printf -v "$v" 'Yes' ;; no) printf -v "$v" 'No' ;;
            *) echo -e "${RED}--$( echo "$v" | tr '[:upper:]_' '[:lower:]-' | sed 's/repoint-subscriptions/repoint-subscriptions/' ) must be Yes or No${NC}"; exit 1 ;;
        esac
    done
}

ss_main() {
    ss_parse_args "$@"
    if [[ "$RESUME" == true ]]; then
        [[ -f "$GLOBAL_STATE_FILE" ]] || { echo -e "${RED}State file not found: ${GLOBAL_STATE_FILE}${NC}"; exit 1; }
        RUN_PREFIX="${GLOBAL_STATE_FILE%.json}"
    else
        RUN_PREFIX="./awso_zeroloss_stackset_migration_$( date +%Y%m%d_%H%M%S )"
        GLOBAL_STATE_FILE="${RUN_PREFIX}.json"
    fi
    LOG_FILE="${RUN_PREFIX}.log"
    echo "AWSO Zero-Loss StackSet Migration v${SS_SCRIPT_VERSION} — $( date )" >> "$LOG_FILE"
    echo "Log: ${LOG_FILE}"
    SUMO_API_URL=$( get_sumo_api_url "$DEPLOYMENT" )

    local apps_flag="$INSTALL_APPS"   # what --install-apps said on this command line, "" when it was not passed
    if [[ "$RESUME" == true ]]; then
        gstate_load_settings
        log_info "Resuming ${GLOBAL_STATE_FILE}: run phases done: $( gstate_get '.run_phases | join(", ")' )"
        # --install-apps on a resume is applied to everything it stands for: the saved setting (it decides whether the FER and
        # metric rule steps run) and the saved base parameters (Section3aInstallObservabilityApps, which every new instance takes
        # from the v3 StackSet). The base parameters are built once, so without this the flag would only reach the first.
        if [[ -n "$apps_flag" ]]; then
            local saved; saved=$( gstate_get '.settings.install_apps // ""' )
            if [[ "$apps_flag" != "$saved" ]] || \
               [[ "$( echo "$V3_BASE_PARAMS" | jq -r '[.[]|select(.ParameterKey=="Section3aInstallObservabilityApps")|.ParameterValue][0] // ""' )" != "$apps_flag" ]]; then
                log_warn "--install-apps ${apps_flag} given on resume: saved setting was '${saved:-<none>}', applying it to the saved parameters too."
                V3_BASE_PARAMS=$( echo "$V3_BASE_PARAMS" | jq -c --arg v "$apps_flag" \
                    'map(if .ParameterKey == "Section3aInstallObservabilityApps" then .ParameterValue = $v else . end)' )
                gstate_set '.base_params = $v' "$V3_BASE_PARAMS"
                gstate_set '.settings.install_apps = $v' "\"${apps_flag}\""
                # each instance maps its own parameters once (instance phase 2). Update those that were not deployed yet.
                local k
                for k in $( gstate_get '.instances_state // {} | keys[]' ); do
                    gstate_get ".instances_state[\"$k\"].completed | index(7) // \"no\"" | grep -q '^no$' || continue
                    gstate_set ".instances_state[\"$k\"].params |= (. // [] | map(if .ParameterKey == \"Section3aInstallObservabilityApps\" then .ParameterValue = \$v else . end))" "\"${apps_flag}\""
                done
            fi
        fi
    fi
    [[ -n "$HOME_REGION" ]] || { log_error "Home region unknown, pass -r."; exit 1; }

    ss_phase_validate
    if ! run_phase_done enumerate; then
        ss_phase_enumerate
        if [[ "$DRY_RUN" != true ]]; then
            gstate_init
            gstate_set '.instances = $v' "$INSTANCES_JSON"
        fi
    fi
    if ! run_phase_done confirm; then
        ss_phase_map_and_confirm
        gstate_set '.base_params = $v' "$V3_BASE_PARAMS"
        gstate_save_settings
        run_phase_mark enumerate
        run_phase_mark confirm
    fi
    if ! run_phase_done fer_metric; then ss_phase_fer_metric; run_phase_mark fer_metric; fi
    if ! run_phase_done create_stackset; then ss_phase_create_stackset; run_phase_mark create_stackset
    else
        # a resumed run: the StackSet exists, but its parameters can differ from this run's (an edited state file, --install-apps)
        ss_sync_stackset_params "$( mgmt_cmd cloudformation describe-stack-set --stack-set-name "$NEW_STACKSET_NAME" --region "$HOME_REGION" --output json )"
    fi

    local total n=0 inst a r k p t0
    total=$( echo "$INSTANCES_JSON" | jq 'length' )
    while IFS= read -r inst; do
        n=$(( n + 1 ))
        a=$( echo "$inst" | jq -r '.account' ); r=$( echo "$inst" | jq -r '.region' ); k="${a}/${r}"
        p=$( get_progress "$k" )
        if [[ "$p" == "done" ]]; then log_info "Instance ${n}/${total} ${k}: already done, skipping."; continue; fi
        log_phase "Phase 5: Migrate Instances, instance ${n}/${total}: ${k}"
        set_progress "$k" "in_progress"
        t0=$( gstate_get ".timing[\"$k\"].start // \"\"" )
        [[ -n "$t0" ]] || { t0=$( date -u +%s ); gstate_set ".timing[\"$k\"].start = \$v" "$t0"; }

        run_isolated migrate_instance "$a" "$r"
        use_member_account ""
        if [[ $RUN_RC -ne 0 ]]; then
            set_progress "$k" "failed"
            local done_phases where
            done_phases=$( gstate_get ".instances_state[\"${a}/${r}\"].completed // [] | map(tostring) | join(\",\")" 2>/dev/null || echo "" )
            if   [[ ",${done_phases}," == *,12,* ]]; then where="v2 is deleted and v3 is running; only the post-delete checks are left."
            elif [[ ",${done_phases}," == *,7,* ]];  then where="v3 is running and v2 is still running too (both deliver until v2 is deleted)."
            else where="v2 is still running and no v3 instance was created yet."; fi
            log_error "Instance ${k} stopped (exit ${RUN_RC}) after phases [${done_phases}]: ${where}"
            log_error "Instances after it were not touched. Fix the cause, then resume:"
            log_error "  $0 --resume --state-file ${GLOBAL_STATE_FILE} -d ${DEPLOYMENT} -i ${ACCESS_ID} -k '***' -o ${ORG_ID}"
            ss_phase_report
            exit 1
        fi
        local now; now=$( date -u +%s )
        gstate_set ".timing[\"$k\"].seconds = \$v" "$(( now - t0 ))"
        set_progress "$k" "done"
    done < <( echo "$INSTANCES_JSON" | jq -c '.[]' )

    ss_phase_report
}

# exit on the same line: bash reads a script while it runs, so a file edited during a long run must not be read past this point
ss_main "$@"; exit $?
