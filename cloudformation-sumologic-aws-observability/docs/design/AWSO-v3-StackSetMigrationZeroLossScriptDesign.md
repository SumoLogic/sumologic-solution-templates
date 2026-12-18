# AWSO v2.x → v3 — Zero-Loss StackSet Migration Script Design

> **Script**: `scripts/MigrateAWSOStackSetToV3ZeroLoss.sh`
> **Supported source versions**: v2.12, v2.13, v2.14, v2.15, deployed as a SELF_MANAGED StackSet
> **Target version**: v3.1.0, read from `V3_TEMPLATE_URL` in the single-stack script (`TARGET_VERSION`)
> **Built on**: `scripts/MigrateAWSOStackToV3ZeroLoss.sh`, described in `AWSO-v3-StackMigrationZeroLossScriptDesign.md`. This script sources it and runs its phases for each instance. Read that document for what each per-instance phase does.
> **Shared design** (the loss points, the overlap principle, the parameter mapping, the pipeline cut-over): section 7 of `AWSO-v3-StackMigrationZeroLossScriptDesign.md`.
> **Status**: Implemented. Tested with stubbed AWS and Sumo calls only, not against a real StackSet (section 9).

---

## 1. Why a new script

`MigrateAWSOStackSetToV3.sh` (master-v3x, PR #307, see `AWSO-v3-StackSetMigrationScriptDesign.md`) can migrate one instance at a time in "select" mode, but it deletes each instance from the v2 StackSet before it creates the v3 instance, so every account and region has a gap with no collection. In "all" mode every selected instance is deleted in one `delete-stack-instances` call before any is recreated.

This script migrates every instance the way the single-stack zero-loss script migrates a stack: the v3 instance is created while the v2 instance keeps running, every pipeline is switched, and the v2 instance is deleted last.

## 2. Design decisions

| Decision | Why |
|---|---|
| **v3 goes into a new StackSet** `sumologic-awso-<target version without dots>`, for 3.1.0 `sumologic-awso-v310` (`-n` overrides). The dots are dropped because a StackSet name cannot hold them. The old script used `sumologic-awso-v300` the same way. It is created once, with the 3.1.0 template and the mapped base parameters, and has no instance until an instance's turn | A StackSet has one template. Updating the v2 StackSet to 3.1.0 would replace the v2 instances in place, which is the upgrade path and not the migration. v2 and v3 have to exist side by side in the same account and region |
| **One account/region instance is finished before the next starts** | A failure leaves one instance half done, the rest still on v2 and untouched. The state is easy to explain and to resume |
| **The run stops on the first failed instance** | Instances after it are not touched. `--resume` continues at the failed instance, at its first incomplete phase |
| **The per-instance phases are the single-stack ones**, not copies | Every fix made to the single-stack script (region-exact bucket capture, region-scoped role patching, the Phase 9 pass, the Phase 11 checks, the Section3a mapping) applies here without a second edit |
| **The v2 StackSet is never deleted** | It may still have instances that were not selected or not reached |

Only three phases are replaced, because they must go through the StackSet:

| Phase | Single stack | StackSet |
|---|---|---|
| 3 Ensure `RemoveOnDeleteStack=false` | `update-stack` on the stack | `update-stack-instances` on the v2 StackSet, for this account and region only, with the access id and key as overrides |
| 7 Deploy v3 | `create-stack` | `create-stack-instances` on the v3 StackSet for this account and region, with overrides for the alias, the access id and key, and this region's three bucket names |
| 12 Delete v2 | `delete-stack` | `delete-stack-instances --no-retain-stacks` on the v2 StackSet for this account and region |

A direct `update-stack` on an instance stack would be undone by the next StackSet operation, which is why Phases 3, 7 and 12 use StackSet calls. `NoEcho` parameters (the Sumo access id and key) come back masked, so Phases 3 and 7 pass them as overrides.

### 2.1 Order: instance phase 3 before instance phase 4

Instance phase 3 is a StackSet operation. It puts the StackSet's templates back on the nested stacks of the instance. Instance phase 4 then sets `DeletionPolicy: Retain` on those nested stacks directly, and Phase 12's `delete-stack-instances` deletes the same stack with the patched templates. **No StackSet operation may run on the v2 instance between Phase 4 and Phase 12**, or it would reset the retain policies. The script's order (3, 4, 6, 7 ...) keeps to this: Phase 7 operates on the v3 StackSet, not the v2 one.

### 2.2 The instance phase 12 fallback

When `delete-stack-instances` does not end `SUCCEEDED`, the script deletes the stack in the member account with `--retain-resources` (`phase_delete_retain_only`, the single-stack path), then runs `delete-stack-instances --retain-stacks` to drop the instance record without touching the stack. The run stops if the instance is still in the v2 StackSet afterwards.

## 3. Member-account access

StackSet calls (`describe-stack-set`, `*-stack-instances`, operations) run in the management account with `-p`, in the home region (`-r`). The instance stacks live in member accounts, so while an instance is being migrated every `aws_cmd` call of the single-stack phases runs with the member account's credentials. The script replaces `aws_cmd`:

| Situation | Credentials |
|---|---|
| No member account active | The management profile |
| `MEMBER_ACCOUNT` set | `sts assume-role` into `arn:aws:iam::<account>:role/<execution role>`, session name `awso-zeroloss-migration` |

- **Cache file.** Most calls run inside `$( ... )` subshells, so the credentials are kept in `<prefix>_<account>.creds` (mode 600) with their expiry. They are assumed again when less than 10 minutes remain, because a chained role session lasts at most one hour and one instance can take longer (Phase 9 took 52 minutes for 2500 log groups, the v3 deploy can take 45).
- **Profile guard.** `AWS_PROFILE` and `AWS_DEFAULT_PROFILE` are unset inside each member call. With either set, the CLI would use that profile and the call would run in the management account without any error.
- **macOS.** Both paths run through `/bin/zsh -l`, which rebuilds `PATH`.
- **Cleanup.** The EXIT trap removes the `.creds` files.

The execution role is the one of the v2 StackSet (`ExecutionRoleName`), `AWSControlTowerExecution` when the StackSet has none. `--execution-role` and `--admin-role-arn` override them.

## 4. Running each instance: `run_isolated`

The single-stack phases stop with `exit`. That must end only the instance, not the run. `run_isolated` runs a function in a subshell with `set -e` in force and puts its exit code in `RUN_RC`:

```bash
run_isolated() { set +e; ( set -euo pipefail; "$@" ); RUN_RC=$?; set -e; }
```

It is not written as `( f ) || handler`: bash ignores `set -e` inside anything on the left of `||`, so a failed step would not stop the instance and the next step, possibly the delete, would run. A stub test showed this.

## 5. Phase flow

### 5.1 Phases of the run

Phases 0 to 4 run once, Phase 5 migrates the instances, Phase 6 is the summary. The phases that run inside an instance are the single-stack script's and keep its numbers, so the log calls them **Instance phase N** (section 5.2) and they cannot be mixed up with the phases of the run.

| # | Phase | What it does | If it fails |
|---|---|---|---|
| 0 | Validate Prerequisites | Tools, Sumo credentials (`GET /api/v1/collectors?limit=1`), the management identity, the v2 StackSet. Requires SELF_MANAGED. Detects the admin and execution roles. `NEW_STACKSET_NAME` defaults to `sumologic-awso-v310` and must differ from the v2 name. Refuses to start while the v2 StackSet has a RUNNING operation. Runs the trail name guard with a dummy trail | Exit; nothing changed |
| 1 | Enumerate Stack Instances | Pages `list-stack-instances`. Reads each instance's version from the stack description in its member account. Then `--all`, `--select` or a prompt. Skips v3.x instances, unsupported versions and instances whose status is not `SUCCEEDED`. Sets `AWSO_VERSION` from the first selected instance | Exit; nothing changed. Exit 0 with "No instance to migrate" when none qualify |
| 2 | Map Base Parameters and Confirm | Maps the v2 StackSet's parameters with `map_params_v215`, bucket names left empty (they differ per region and are instance overrides), prints them sorted from Section1 to Section9 and the instances in order. `--dry-run` ends here. Asks the Phase 9 question once for every instance unless `--repoint-subscriptions` was given. Lists the changes. Needs `yes` | Exit; nothing changed |
| 3 | FER Cleanup, Metric Rules Cleanup | The single-stack `phase_cleanup_fer_metric`, once, before the first v3 instance. State in `.org_state` of the run file. Skipped with `--install-apps No`. Exit 2 when the FER quota is too low, with the resume command | Exit; no instance touched |
| 4 | Create v3 StackSet | `create-stack-set`: SELF_MANAGED, `CAPABILITY_IAM`, `CAPABILITY_NAMED_IAM`, `CAPABILITY_AUTO_EXPAND`, the admin and execution roles, `V3_TEMPLATE_URL`, the base parameters. Skipped when it exists | Exit |
| 5 | Migrate Instances | One instance at a time, in order, through the instance phases of section 5.2. The log heading is `Phase 5: Migrate Instances, instance <n>/<total>: <account>/<region>` | The run stops at the first failed instance (section 7) |
| 6 | Migration Summary | A table of instance, progress and time, the kept v2 StackSet, the files, and a warning that the state files hold the Sumo key | n/a |

FER and metric rule cleanup runs once because FERs and metric rules are organisation-wide in Sumo, not per account.

### 5.2 Instance phases (Phase 5)

`migrate_instance <account> <region>`, run through `run_isolated`:

1. Sets `REGION`, `ACCOUNT_ID` and `STATE_PATH` to `.instances_state["<account>/<region>"]` of the run file, and switches `aws_cmd` to the member account.
2. For a new instance reads the instance's StackId from the v2 StackSet (`describe-stack-instance`) and saves it as `.v2_stack_id`. `STACK_NAME` is the stack name in that id.
3. Saves the Instance phase 9 answer given in Phase 2 into the instance state, so Instance phase 9 does not ask again.
4. Reads the v2 stack, unless instance phase 12 is done, since the stack no longer exists after that. On resume with instance phase 1 done, the bucket names come from the saved parameters.
5. Runs `run_phase` for 1, 2, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13 and prints the instance report.

| Phase | Source |
|---|---|
| 1 Capture Sumo Source Details, Snapshot AWS State | Single-stack `phase_snapshot`, run in the member account |
| 2 Map Parameters | StackSet version of `phase_map_and_confirm`: only records this instance's mapped parameters and `.old_stack`. The confirmation was given in Phase 2 |
| 3 Ensure `RemoveOnDeleteStack=false` | StackSet version (section 2) |
| 4 Protect v2 Resources | Single-stack `phase_protect_v2`, on the nested stacks in the member account |
| 6 Check v2 CloudTrail Trail | Single-stack `phase_trail_handoff` |
| 7 Deploy v3 Instance | StackSet version. On failure runs `restore_after_failed_deploy`, then exits. `NEW_STACK_NAME` is taken from the new instance's StackId |
| 8 Verify Deployment, Patch Source Role ARNs | Single-stack `phase_verify_and_patch`, this region's sources only |
| 9 Re-point Leftover Log Group Subscriptions (optional) | Single-stack `phase_cutover_logs` |
| 10 Drain v2 (Firehose and DLQ) | Single-stack `phase_drain_v2` |
| 11 Confirm v3 Is Delivering Before Deleting v2 | Single-stack `phase_predelete_gate`, five checks |
| 12 Delete v2 Instance | StackSet version (section 2). Afterwards cleans up orphaned nested stacks and the staged templates in S3 |
| 13 Confirm Nothing Was Lost, Repair If Needed | Single-stack `phase_postdelete_repair` |

There is no Instance phase 5 (FER and metric rule cleanup is Phase 3 of the run, done once) and no Instance phase 14 (the summary is Phase 6 of the run). The numbers are the single-stack script's, which is why they are not renumbered: they are saved in each instance state file and shown by the shared phase code. A line in the log reads `Instance phase 7: Deploy v3 Instance ...`, a heading of the run reads `Phase 6: Migration Summary`.

### 5.3 Two instances of one account share the collector

One Sumo collector exists per account and alias and holds the sources of every region, named `<type>-<region>`. Two regions of the same account therefore share the collector that v2 kept. The per-region scoping of the single-stack script (section 7.5 of the stack document: exact bucket lookup, role patching only on sources ending in `-<region>`) is what keeps one instance from touching another's sources. Each instance gets its own region's buckets as overrides in Phase 7.

## 6. State and resume

One state file holds the whole run. The single-stack phases read and write one state, so they work on a sub-tree of it: `state_set`, `state_get` and `state_jq` apply their filter to the part of the file at `STATE_PATH`. That is empty when the single-stack script runs on its own (the whole file), and `.instances_state["<account>/<region>"]` while the StackSet script migrates an instance, so every instance keeps its own `completed` list, snapshot and parameters in the one file.

| File | Content |
|---|---|
| `./awso_zeroloss_stackset_migration_<ts>.log` | Plain-text log of the whole run |
| `./awso_zeroloss_stackset_migration_<ts>.json` | Run state, mode 600: `run_phases` done (`enumerate`, `confirm`, `fer_metric`, `create_stackset`), `instances`, `progress` per `account/region`, `timing`, `base_params`, `settings` |
| `.instances_state["<account>/<region>"]` in the run file | One instance's single-stack state (phases done, snapshot, parameters, instance phase 9 counters) |
| `.org_state` in the run file | State of the once-only FER and metric rule cleanup |
| `<prefix>_<account>.creds` | Assumed-role credentials, mode 600, removed on exit |

The run file holds the Sumo access key (the base parameters and each instance's mapped parameters carry it). Delete it when the migration is finished.

`progress` values: `pending`, `in_progress`, `done`, `failed`. `settings` saves the StackSet names, home region, roles, version, `install_apps`, the Instance phase 9 answer, deployment, org id and profile, so `--resume --state-file <run.json>` does not need them again (flags given again win).

On `--resume` the run skips the run phases already done, skips instances that are `done`, and continues at the first other instance at its first incomplete phase (the instance state file's `completed` list).

## 7. When an instance fails

The run stops at the first failed instance, sets its progress to `failed`, and prints where it stopped:

| Phases done when it failed | Message | State |
|---|---|---|
| Includes 12 | "v2 is deleted and v3 is running; only the post-delete checks are left." | Resume repeats nothing destructive |
| Includes 7, not 12 | "v3 is running and v2 is still running too (both deliver until v2 is deleted)." | No loss |
| Neither | "v2 is still running and no v3 instance was created yet." | No loss |

Instances after it are not touched. The message includes the resume command and the Phase 6 summary is printed.

## 8. Usage

```
./MigrateAWSOStackSetToV3ZeroLoss.sh -d DEPLOYMENT -i ACCESS_ID -k ACCESS_KEY -o ORG_ID -r HOME_REGION [OPTIONS]
```

| Flag | Meaning |
|---|---|
| `-d` `-i` `-k` `-o` | Sumo Logic deployment, access id, access key (prompted when omitted), org id |
| `-r` | Home region: where the StackSets are administered |
| `-s` | v2 StackSet. Default `SUMO-LOGIC-AWS-OBSERVABILITY` |
| `-n` | v3 StackSet. Default `sumologic-awso-v310` (from `TARGET_VERSION`), must differ from `-s` |
| `-v` | Source version 2.12 to 2.15. Detected from the first selected instance when omitted |
| `-p` | AWS profile of the management account. Default `default` |
| `--admin-role-arn` `--execution-role` | Default: the v2 StackSet's |
| `--all` `--select` | Migrate every v2 instance, or choose one by one. Default: asked |
| `--repoint-subscriptions YES\|NO` | Instance phase 9 of each instance. Default: asked once |
| `--install-apps YES\|NO` | Overrides `Section3aInstallObservabilityApps`. Default: the v2 StackSet's |
| `--dry-run` | Lists the instances and the mapped parameters, changes nothing |
| `--resume --state-file PATH` | Continues an interrupted run |

Run `--dry-run` first, then a real run on a test StackSet with two instances in two regions of one account.

## 9. Not verified against AWS

Exercised with stubbed AWS and Sumo calls: instance order, stop on the first failure with later instances untouched and no StackSet write after the failure, resume at the failed phase, the v3 create always before the v2 delete, region-exact bucket overrides, the dry run changing nothing, the member-account credentials not falling back to the management profile.

Still to check on a test StackSet:
- The instance phase 4 retain policies surviving until instance phase 12 (that nothing between them is a StackSet operation on the v2 instance).
- Two v3 instances in one account sharing the collector that v2 left.
- The instance phase 12 fallback after a failed `delete-stack-instances`.
- Whether `update-stack-instances` for one account and region leaves the other instances unchanged.
- shellcheck: it could not be run (no Docker), only `bash -n` was.
