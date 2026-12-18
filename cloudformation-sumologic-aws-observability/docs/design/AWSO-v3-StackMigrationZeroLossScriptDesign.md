# AWSO v2.x → v3 — Zero-Loss Stack Migration Script Design

> **Script**: `scripts/MigrateAWSOStackToV3ZeroLoss.sh` (one stack, one region)
> **Supported source versions**: v2.12, v2.13, v2.14, v2.15
> **Target version**: v3.1.0, read from `V3_TEMPLATE_URL` in the script (`TARGET_VERSION`)
> **Companion script**: `scripts/MigrateAWSOStackSetToV3ZeroLoss.sh`, described in `AWSO-v3-StackSetMigrationZeroLossScriptDesign.md`. It sources this script and reuses its phases.
> **Design background** (where the old migration loses data, the overlap principle, parameter mapping, one region per run, trail name guard, cut-over, risks) is in section 7. The StackSet script shares it.
> **Status**: Implemented, not tested end to end against live accounts.

The old script, `MigrateAWSOStackToV3.sh` (see `AWSO-v3-StackMigrationScriptDesign.md`), deletes v2 first and then deploys v3, so nothing collects data in between. This script deploys v3 next to v2, switches every pipeline, protects what v2's delete would destroy, and deletes v2 last. Any failure before Phase 12 leaves v2 running.

---

## 1. Usage

```
./MigrateAWSOStackToV3ZeroLoss.sh -d DEPLOYMENT -i ACCESS_ID -k ACCESS_KEY -o ORG_ID -s STACK_NAME -r REGION [OPTIONS]
```

| Flag | Meaning |
|---|---|
| `-d` `-i` `-k` `-o` | Sumo Logic deployment, access id, access key (prompted when omitted), org id |
| `-s` | The v2 stack. Required |
| `-r` | AWS region. Required. One run migrates one region (section 7.5) |
| `-n` | v3 stack name. Default `<-s>-v3`, must differ from `-s` |
| `-v` | Source version 2.12 to 2.15. Detected when omitted |
| `-p` | AWS CLI profile. Default `default` |
| `--install-apps YES\|NO` | Overrides `Section3aInstallObservabilityApps`. Default: the value of the v2 stack |
| `--repoint-subscriptions YES\|NO` | Phase 9 answer. Default: asked in Phase 9, the answer is kept in the state file |
| `--dry-run` | Prints the mapped parameters and the snapshot summary, changes nothing, deletes its state file. Run this first |
| `--resume --state-file PATH` | Continues an interrupted run |

Needs `bash`, the aws CLI, `jq`, `curl` and `python3` with PyYAML. The 3.1.0 templates must be in S3 before the run (the trail name guard reads them).

## 2. Files

One timestamp per run, so the files pair up:

| File | Content |
|---|---|
| `./awso_zeroloss_stack_migration_<ts>.log` | Plain-text log of the run (colour codes stripped). Keep it for support |
| `./awso_zeroloss_stack_migration_<ts>.json` | State file, mode 600: phases done, the phase-1 snapshot, the mapped parameters, the Phase 9 answer and counters. **Holds the Sumo access key**, delete it when the migration is finished |

## 3. State and resume

`main` runs Phase 0, then (new run) Phases 1 and 2 and the trail name guard, then Phases 3 to 13 through `run_phase`. `run_phase` skips a phase whose number is in `completed`, runs it, and adds the number when it succeeds. A phase that fails stops the script with `exit`, so `--resume` starts again at that phase. A resumed run rebuilds the three bucket names from the saved parameters and does not read Sumo again. Phase 14 is the report and always runs.

The script can be `source`d without running `main` (`if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi`). The StackSet script depends on that.

## 4. Where it can stop, and what is left

| Stopped in | State of the account |
|---|---|
| Phases 0 to 2 | Nothing changed |
| Phases 3 to 6 | v2 running. `RemoveOnDeleteStack` is `false`, resources carry a retain policy, FERs may be renamed (`restore_fers` puts the names back) |
| Phase 7 failure | v2 running. `restore_after_failed_deploy` puts back load balancer logging, bucket notifications and FER names. Delete the failed stack, fix the cause, `--resume` |
| Phases 8 to 11 | v2 and v3 both running, both deliver |
| Phase 12 | v2 partly deleted. Retained resources stay. `--resume` continues |
| Phase 13 | v2 gone, v3 running. The phase only checks and repairs |

Exit code 2 means the FER quota is too low (Phase 0 or 5).

---

## 5. Phase details

What each phase does in the script, in the order it runs. "Safe to stop" says what state the account is in if the run ends there.
Phases 0 to 11 never remove anything v2 needs, so up to Phase 11 v2 is still delivering.

#### Phase 0. Validate Prerequisites (nothing changed)
- Needs `jq`, `curl`, `python3` with PyYAML and the aws CLI. The deployment must be one of the known Sumo deployments.
- The new stack name must differ from the v2 stack name (default `<old>-v3`), and no stack with that name may exist unless `--resume`.
- Checks the AWS credentials (account id) and the Sumo access id and key (`GET /api/v1/collectors?limit=1`, 401 means invalid).
- Reads the v2 stack. It must be `CREATE_COMPLETE`, `UPDATE_COMPLETE` or `UPDATE_ROLLBACK_COMPLETE`.
- Takes `Section3aInstallObservabilityApps` from the v2 stack unless `--install-apps` was given.
- Finds the v2 version (`-v`, else from the stack description, else the shape of the parameters, else it asks you to pass `-v`).
  Supported: 2.12, 2.13, 2.14, 2.15.
- When apps are installed, the extraction rule (FER) quota must have room for 17 more rules. v2's rules are kept as backups while
  v3 creates its own, so both sets exist for a while. If not, the run stops here with nothing changed.
- Safe to stop: nothing has been touched.

#### Phase 1. Capture Sumo Source Details and Snapshot AWS State (read-only)
Phase 1a, capture from Sumo:
- Finds the collector of the account and alias (one per account and alias), cross-checks it against the collector id of the v2
  `CreateCommonResources` stack, and lists its sources.
- Picks the ALB, CloudTrail and classic ELB buckets from the sources named exactly `alb-logs-<region>`,
  `cloudtrail-logs-<region>` and `classic-lb-logs-<region>` (section 7.5), and checks each bucket can be reached.

Snapshot (stored in the state file under `.snapshot`):
- the access-log attributes of every ALB and classic ELB in the region (`lbs`),
- the policy and the notification configuration of each AWSO bucket (`buckets`),
- the v2 trail settings (`trail`, `null` when v2 owns no trail),
- the v2 CloudWatch Logs destination, either the Firehose stream with its role or the Lambda forwarder (`v2_dest`),
- the v2 dead letter queue url, the v2 connector EventBridge rule and the nested stacks that hold them.

Subscription filters are **not** scanned here (section 7.8.2). Foreign topic notifications on the buckets that v3 may remove are
printed as warnings (loss point 11). Safe to stop: nothing has been touched.

#### Phase 2. Map Parameters and Confirm
- Builds the v3 parameters from the v2 ones (section 7.4) and refuses an empty result.
- `--dry-run` prints the parameters sorted by section and the snapshot summary, deletes the state file and exits.
- Otherwise it saves the parameters in the state file, prints them, lists the changes the run will make and asks for `yes`.
- Straight after it, `assert_trail_name_does_not_collide` runs (section 7.6). It is outside `run_phase`, so a resumed run does not
  repeat it here, but Phase 6 runs it again.
- Safe to stop: nothing has been touched.

#### Phase 3. Ensure `RemoveOnDeleteStack=false`
- If `Section1eSumoLogicResourceRemoveOnDeleteStack` is already `false` nothing happens.
- Otherwise it runs `update-stack` on the v2 stack with the previous template and every parameter as `UsePreviousValue`, except the
  flag and the access id and key, and waits for `UPDATE_COMPLETE`.
- Why: with `true` the delete of v2 would remove the Sumo collector and sources. This is the first change to v2.
- It does **not** protect the load balancer logging (the string bug, section 7.8.1.1), that is Phase 4.
- Safe to stop: v2 is unchanged except for the flag.

#### Phase 4. Protect v2 Resources (`DeletionPolicy: Retain`)
- Walks the v2 stack and its nested stacks and finds the resources in `PROTECT_LOGICAL_IDS`: `CommonS3Bucket`,
  `CommonBucketPolicy`, `SumoCWDeadLetterQueue` and `ExistingAWSResources` (the ALB and ELB auto-enable custom resources).
- For each nested stack that owns some of them: reads the original template, sets `DeletionPolicy: Retain` on those resources,
  uploads the patched copy to `s3://<bucket>/awso-migration/<v2 stack>/<nested stack>.json` (bucket of this region), and runs
  `update-stack` on the nested stack with `UsePreviousValue` parameters and its own capabilities.
- Waits for the update, reads the template back and checks every listed resource now has `Retain`. A resource without it, or a
  jq failure while checking, stops the run.
- "No updates are to be performed" is accepted as success.
- Result: deleting v2 later skips the delete handlers of these resources, so the buckets, the policy, the queue and the
  load balancer logging settings stay. The staged copies are recorded in `protect_keys` and removed in Phase 12.
- Safe to stop: v2 still runs and nothing is lost, the resources only carry a retain policy now.

#### Phase 5. FER Cleanup and Metric Rules Cleanup (only when apps are installed)
- FERs: every AWSO extraction rule (17 names) is renamed `v215_backup_<name>` and disabled, because v3 creates rules with the
  original names and Sumo does not allow two rules with one name. A rule that was already renamed by an earlier run is skipped. If
  the quota is too low to keep the backups, the run stops and lists the rules you must delete or rename yourself.
- Metric rules: the four AWSO metric entity rules (RDS cluster, RDS instance, NLB, API Gateway name) are deleted, since v3
  recreates them. HTTP 404 (already gone) and 403 are only warnings.
- Effect: fields are not extracted from logs between this phase and the end of Phase 7. That is a parsing gap, not data loss, the
  raw logs are still ingested. With `--install-apps No` the whole phase is skipped.
- Safe to stop: restorable. `restore_fers` puts the original names back.

#### Phase 6. Check v2 CloudTrail Trail
- Skipped when v2 owns no trail. Otherwise it repeats the name guard, checks that the v2 trail exists and `IsLogging` is true.
- It **creates and deletes nothing**. The v2 trail keeps writing until Phase 12. v3 (3.1.0) creates its own trail with a different name, and both write to the same bucket, so
  CloudTrail events may be delivered twice, never zero times.
- A missing or stopped v2 trail stops the run, since the gap would start now.

#### Phase 7. Deploy v3 Stack (v2 still running)
- If the new stack already exists and is `CREATE_COMPLETE` it continues, any other status stops the run.
- Prints the parameters sorted by section (secrets masked) and asks for `yes`.
- `create-stack` with `V3_TEMPLATE_URL`, the saved parameters and the IAM and auto-expand capabilities, then waits (up to 45
  minutes).
- On failure: prints the failed events, waits for the rollback to finish, then `restore_after_failed_deploy` puts back what the
  rollback may have undone (load balancer logging from the snapshot, the bucket notifications, the FER names). v2 keeps running.
  You delete the failed stack, fix the cause and `--resume`.

#### Phase 8. Verify Deployment and Patch Source Role ARNs
8a, verify:
- every v3 resource is `CREATE_COMPLETE` or `UPDATE_COMPLETE`,
- each captured bucket has a bucket policy,
- the collector is found and the number of live sources of this region is logged.

8b, patch the role ARNs:
- Reads the new `SumoLogicSourceRole` and the source types that are enabled in the v3 parameters.
- Takes the sources of **this region** whose `roleARN` is not the new one (section 7.5), and for each: `GET` with its ETag, set
  every `roleARN` to the new role, `PUT` with `If-Match`.
- The v2 role still exists, so the source is never left without a role. Any failed patch stops the run.
- Safe to stop: both stacks run, the sources use v3's role.

#### Phase 9. Re-point Leftover Log Group Subscriptions (optional)
- Skipped when v2 had no CloudWatch Logs destination.
- Resolves the v3 destination (the Firehose stream and role, or the Lambda forwarder, matching the v2 type).
- Re-points filters recorded in an earlier run, disables the v2 connector EventBridge rule (so v2 stops subscribing new log groups),
  then makes **one pass** over all log groups of the region. Every filter whose destination is the v2 destination is put again with
  the same name and pattern and the v3 destination (`put-subscription-filter`, throttling is retried).
- One filter name (`SumoLGLBDFilter`) is used by both versions, so the put replaces the filter in place, and v2's destination still
  exists at that moment.
- A failed put or a group left on v2 stops the run, and v2's destination is still there so the filter can be pointed back.
- Only groups on the v2 destination are touched. Whether v3 itself subscribes other groups depends on `Section7c`.
- **Optional:** `--repoint-subscriptions NO` skips the pass. Nothing is read from the log groups, only v2's connector rule is
  disabled (so v2 stops subscribing new groups), and Phase 10 skips the Firehose drain, because the v2 stream keeps receiving
  records while groups still point at it. The DLQ is still moved. The cost: a group left on the v2 destination delivers nothing once
  v2 is deleted, unless v3's connector re-subscribes it (`Section7c` `Existing` or `Both`, group matches `Section7d` or `Section7e`).
  Use `NO` only when that covers every group v2 subscribed. The default is `YES`.

#### Phase 10. Drain v2 (Firehose and DLQ)
- Firehose destination: waits twice the buffer interval, then requires `IncomingRecords` to be 0 for two consecutive minutes (at
  most 20 tries, else the run stops and you `--resume` later).
- Dead letter queue: receives every message from the v2 queue, sends it to the v3 queue, deletes it from v2, until the queue is
  empty three times in a row (visible and in-flight counts both 0). A failed send stops the run before anything is deleted.
- Why: both are deleted or orphaned with v2, and anything still in them would be lost.

#### Phase 11. Confirm v3 Is Delivering Before Deleting v2
Stops the run (v2 intact) unless all of these hold:
- each captured bucket has an `ObjectCreated` notification and it targets the v3 topic,
- the v3 topic has at least one confirmed subscription,
- when v2 owned a trail: a trail **other than** v2's, writing to the same bucket, is logging,
- the v3 metric stream, if there is one, is `running`,
- no load balancer differs from the snapshot.

#### Phase 12. Delete v2 Stack (retained resources kept)
- `delete-stack` and wait (up to 30 minutes). Because of Phase 4 it normally completes, the retained resources stay.
- `DELETE_FAILED`: reads the failed resources from the events, deletes again with `--retain-resources` for them, then deletes the
  retained nested stacks the same way. `TIMEOUT` stops the run and `--resume` continues from Phase 13 once AWS has finished.
- Cleans up nested stacks left in `DELETE_FAILED` with the v2 name as prefix, and removes the staged templates from S3.
- The v2 trail is part of the stack and goes with it (Phase 11 made sure v3's trail is logging).

#### Phase 13. Confirm Nothing Was Lost, Repair If Needed
- Load balancer logging attributes must equal the snapshot, any difference is re-applied.
- Each bucket policy must still exist. When it is gone the snapshot policy is put back, when it exists the snapshot statements that
  are missing (by `Sid`) are added.
- A temporary trail from an old run (`.temp_trail`) is deleted only when another trail is logging to the same bucket.
- Makes **no** log group call, Phase 9 is the only check on the subscriptions. Anything needing attention is a warning with the
  repair command.

#### Phase 14. Migration Summary
Prints the v2 and v3 stack names, region, buckets, renamed FERs and patched sources, the state and log file names, and the manual
follow-ups: the v2 resources kept by `DeletionPolicy` (bucket, bucket policy, queue, auto-enable resources) to review and delete, any
temporary trail, re-ingesting the Firehose failed-delivery backups (`SumoLogic-Kinesis-Failed-*`), and a Sumo query to check there is
no hole in the data for the migration window.


---

## 6. Not verified

The script has been read through and run with stubbed AWS and Sumo calls only. Open items are in sections 7.9 and 7.11: a DeletionPolicy-only update of the v2 nested stacks, the Sumo role change not resetting the scan position, bucket policy of older regions, and the failed-data bucket of v3.

---

## 7. Design background (shared with the StackSet script)

### 7.1 Problem: where the current migration loses data

The current script **deletes the v2 stack first, then deploys v3** (Phase 6 → Phase 9 → Phase 11). Between the delete and the end of Phase 11 nothing collects data. That gap is about 12 minutes at best, over 105 minutes with orphaned nested stacks, and open-ended on any failure exit.

#### 7.1.1 Loss points

"Permanent" means the data cannot be recovered from AWS or Sumo after the migration. "Gap" means delivery stops, but the data may be recoverable later.

| # | Phase | What is lost | Type | Why / evidence |
|---|---|---|---|---|
| 1 | 6 | ALB access logs, plus Classic ELB logs for **every CLB in the region** (including ones logging to customer buckets) | Permanent | The v2 auto-enable resource (`Custom::EnableS3LogsResources`) receives `RemoveOnDeleteStack` as the string `"false"`. `main.py:27` converts it to a boolean only for `SumoResource` types, so `if remove_on_delete_stack:` is true (`awsresource.py:262`) and `disable_s3_logs` runs (ALB `:992`, CLB `:1289`, no bucket check). Phase 5 does not prevent it. |
| 2 | 6 → 9 | CloudTrail events | Permanent | `CommonCloudTrail` (v2 `resources.template.yaml:706`) has no DeletionPolicy. Nothing writes to S3 until v3 recreates the trail. Event History only covers management events. |
| 3 | 6 → 11 | S3 sources (ALB, CLB, CloudTrail) and CloudWatch metrics polling | Gap | `SumoLogicSourceRole` is deleted. Reused sources keep the dead roleARN until Phase 11 patches them. |
| 4 | 6 → 9 | S3 event notifications to Sumo | Gap | The v2 SNS topics, subscriptions and policies are deleted. KT doc §18 wrongly says they survive. |
| 5 | 6 → 9 | ALB/CLB/CloudTrail delivery when v2 created the bucket | Gap, or permanent in older regions | `CommonBucketPolicy` is deleted, which removes the whole bucket policy. v3 re-adds it with `Custom::AddBucketPolicy`. v2 also granted the regional ELB account; v3 grants only `logdelivery.elasticloadbalancing.amazonaws.com` (`awsresource.py:1357-1368`). Unverified for older regions. |
| 6 | 6 → 9 | CloudWatch Logs via Firehose, metrics via Firehose | Permanent | Delivery streams, roles and the metric stream (the custom resource calls `delete_metric_stream`, `kinesis_firehose_cw_metrics.template.yaml:~334`) are deleted. Metric streams have no backfill. Records buffered in Firehose at delete time are lost. |
| 7 | 6 → 9 | CloudWatch Logs via Lambda forwarder | Permanent | `SumoCWLogsLambda` is deleted, and the `SumoCWDeadLetterQueue` is deleted **with its pending messages** (logs that already failed to reach Sumo). |
| 8 | 9 onward | Existing log groups | Permanent | `InvokeLambdaConnector` is `Retain` and nothing calls `DeleteSubscriptionFilter`, so old filters keep pointing at the deleted destination. v3 re-subscribes existing log groups only if `Section7c` is `Existing` or `Both`. Re-subscription is also asynchronous (50 log groups per page), and errors other than throttling are only logged. |
| 9 | 9 onward | Firehose failed-delivery backups (`SumoLogic-Kinesis-Failed-*`) | Gap | Nothing re-sends them. The v3 failed-data bucket is named from the new stack ID, so after migration backups may not be written. Unverified. |
| 10 | 7 / 9 / 11 | Everything, until a human intervenes | Gap, open-ended | Failure exits after v2 is deleted: FER quota (`exit 2`), deploy rollback, Phase 6 timeout, `DELETE_FAILED` after retain, declined prompts. Phase 11 patch failures only warn, yet the run reports success (`:1596-1720`). v3 rollback also runs the same buggy auto-enable delete and removes bucket notifications again. |
| 11 | 9 | Other subscribers on customer buckets | Permanent | v3 `_configure` (`awsresource.py:1536-1547`) removes any other topic notification for `ObjectCreated:Put` or `:*`. |

#### 7.1.2 What the current script already does

- Sets `RemoveOnDeleteStack=false` before the delete, which keeps the collector and sources.
- Retains a non-empty S3 bucket via `--retain-resources`, so historical objects survive.
- Reuses bucket names captured from the live Sumo source configs.
- Re-points source role ARNs in Phase 11.
- Saves a params file for `--resume` (a state file with the same keys as this script's, of which it fills only `params`, `old_stack` and `aws_version`).


---

### 7.2 Design principle: overlap, don't gap

```
Today:   delete v2 ─────────── gap ─────────── deploy v3 ── patch roles
Target:  deploy v3 (v2 still running) ── switch each pipeline ── protect ── delete v2
```

- At every instant at least one of v2 and v3 is delivering each pipeline.
- Where both deliver, Sumo receives duplicates for a few minutes. This is accepted.
- **Any failure before the v2 delete leaves v2 fully running**, so the script can stop and resume without loss.
- Scope is script-only. The helper Lambda of v3.0.0 and 3.1.0 has the same `RemoveOnDeleteStack` string bug as v2, so all protections live in the script.

---

### 7.3 New phase flow

| # | Phase | What it does | If it fails |
|---|---|---|---|
| 0 | Validate Prerequisites | As today, plus require a new stack name different from the old one (default `<old>-v3`). Pre-check FER quota and static-IP/SSM prerequisites **before changing anything**. | Exit; nothing changed. |
| 1 | Snapshot AWS State (read-only) | Existing capture, plus save to the state file: access-log attributes of every ALB/CLB in the region; policy and notification config of each AWSO bucket; v2 trail config; v2 CloudWatch Logs destination (Firehose or Lambda ARN); the v2 DLQ URL; v2 connector EventBridge rule name. | Exit; nothing changed. |
| 2 | Map Parameters and Confirm | As today. `Section7c` is kept as the customer set it; the script does the re-subscription itself in phase 9. | Exit. |
| 3 | Ensure `RemoveOnDeleteStack=false` | Existing `phase_ensure_remove_on_delete`. | Exit; v2 untouched. |
| 4 | **Protect v2 Resources** | Add `DeletionPolicy: Retain` to the v2 resources whose deletion or delete handler loses data: `CommonS3Bucket`, `CommonBucketPolicy`, both `ExistingAWSResources` (`Custom::EnableS3LogsResources`, ALB and ELB), and `SumoCWDeadLetterQueue`. Method: `get-template` of each nested stack, insert the policy, upload to a script-owned prefix, `update-stack` with `UsePreviousValue` parameters. A DeletionPolicy-only change does not modify the resources. **Fallback** if the spike fails: temporarily deny `elasticloadbalancing:ModifyLoadBalancerAttributes` on the auto-enable Lambda role so its delete handler fails before changing anything and the existing `--retain-resources` path keeps the resource. | Exit; v2 still running. |
| 5 | FER Cleanup, Metric Rules Cleanup | As today (rename FERs, delete 4 metric rules). The fields-not-extracted window lasts only until v3 recreates them and is not data loss. | Exit; v2 still running. |
| 6 | **Check v2 CloudTrail Trail** (only if v2 owns a trail) | v2 names its trail `Aws-Observability-<alias>` and, before 3.1.0, so did v3, so v3 could not create its trail while v2's stack owned that name (deleting the trail out of band does not release it, seen on a real run). From 3.1.0 the trail is named from the stack id (`Aws-Observability-<alias>-<first part of the stack GUID>`, `templates/resources.template.yaml`), the same way as the bucket, so the two trails coexist. Phase 6 only checks that the v2 trail exists and is logging, nothing is created or deleted. Both write to the bucket until the v2 stack goes (duplicate events, no gap). The Phase 11 gate requires a trail that is not v2's to be logging to the bucket before v2 is deleted. **This applies only when the target is a template with the stack-id trail name (3.1.0 or later), the published v3.0.0 still uses the alias name and collides.** | Exit before anything changes if the v2 trail is missing or not logging. |
| 7 | **Deploy v3 Stack** | Existing `phase_deploy` into the new stack. On failure, restore LB access-log attributes and bucket notifications from the phase-1 snapshot (a v3 rollback runs the same buggy auto-enable delete and removes notifications), restore FER names, keep v2 and its trail running, and exit. | **No gap**; v2 still running. |
| 8 | Verify Deployment, Patch Source Role ARNs | Existing `phase_verify` and `phase_patch_role_arns`. The v2 role still exists, so the source switch has no gap. Every patch or verify failure becomes a **hard error** (currently warn-only). | Exit; v2 still running. |
| 9 | **Re-point Leftover Log Group Subscriptions** | Disable the v2 connector EventBridge rule, then one sweep over the log groups of the region: every filter whose destination is the v2 destination gets `put-subscription-filter` with the same filter name and pattern, pointing at the v3 destination (and role for Firehose). The sweep is the only scan of the log groups, it is not repeated in phase 1 or 13 (an account can have thousands of log groups). Filters recorded in the state file by an earlier run are re-pointed first. A filter that still targets v2 after the sweep stops the run. | Exit; v2 destination still exists, so filters can be re-pointed back. |
| 10 | **Drain v2 (Firehose and DLQ)** | Firehose: wait at least twice the buffer interval and until `IncomingRecords` is 0 on the v2 stream. DLQ: move every message from the v2 DLQ to the v3 DLQ (receive, send, delete) until the queue is empty, including in-flight messages. | Exit; v2 still running. |
| 11 | Confirm v3 Is Delivering Before Deleting v2 | Re-check: bucket notifications deliver to the v3 topic with the source URL subscribed; v3 trail is logging; v3 metric stream is running; LB attributes equal the snapshot. | Abort; v2 still intact. |
| 12 | Delete v2 Stack (retained resources kept) | Existing `phase_delete` and retain helpers (mostly clean now because of phase 4). | Existing retry/retain handling. |
| 13 | Confirm Nothing Was Lost, Repair If Needed | LB attributes equal the snapshot (re-enable any difference); the bucket policy contains the v3 statements (re-apply the snapshot if not); the retained v2 resources are listed for cleanup. The script makes no log group calls here. | Warn with exact repair commands. |
| 14 | Migration Summary | Existing report, plus Sumo continuity queries for the migration window (per source, per minute), and a list of retained resources to clean up. | n/a |

**Resume.** The script keeps a state file, `./awso_zeroloss_stack_migration_<ts>.json`, with the completed phases (`completed`), the phase-1 snapshot (`snapshot`), the mapped parameters (`params`), the v2.x stack name (`old_stack`), the Phase 9 answer and counters, and the staged template keys of Phase 4. `--resume --state-file` skips the completed phases and continues at the first one that is not done. The old delete-first script `MigrateAWSOStackToV3.sh` writes a state file with the same keys, but fills only `params`, `old_stack` and `aws_version`.

---

### 7.4 Parameter mapping (v2 → v3)

`map_params_v215` (the same mapping as `MigrateAWSOStackToV3.sh`, used for v2.12 to v2.15):

| Change | Parameters |
|---|---|
| Removed | `Section10aAppInstallLocation`, `Section10bShare` |
| Renamed | `Section7a/7b` lose "Lambda" from the name; `Section9a`-`9e` become `Section8a`-`8e` |
| Forced | `Section1eSumoLogicResourceRemoveOnDeleteStack=false`; access id and key from the script inputs |
| Filled from Sumo | ALB, CloudTrail and ELB bucket names (phase 1a), only when that source was enabled in v2; otherwise empty |
| Cleared | `Section4c`, `5c`, `6b`, `7b`, `8c` source URLs, so v3 creates its own sources |
| From v2 | `Section3aInstallObservabilityApps` is taken from the v2 stack. `--install-apps YES|NO` overrides it. On `--resume` after v2 is gone the default is `Yes`. With `No` the FER quota check, FER cleanup and metric rule cleanup are skipped |
| New in 3.1.0 | `Section9a/9b` (SSM parameter names of the static IP network), left at the template defaults, so the feature stays unused |
| Others | Kept as v2 had them |

The parameters are printed sorted by name (Section1a to Section9b) in phase 2 (also with `--dry-run`) and again before the deploy prompt in phase 7. The secret values are masked.

### 7.5 One region per run

One Sumo collector exists per account and alias. It holds the sources of **every** region, named `<type>-<region>` (`alb-logs-us-east-1`, `cloudtrail-logs-us-west-1`, ...). A lookup of "the first source of a type" returns another region's source. Seen on a real run: all three buckets were captured from us-east-1 while the stack was in us-west-1, and phase 4 failed with an S3 endpoint error. The script therefore:
- picks the bucket of each type from the source named exactly `<type>-${REGION}` (phase 1a);
- patches role ARNs only on sources whose name ends in `-${REGION}` (phase 8b), because the other regions' sources use the roles of their own stacks and replacing them would stop their collection without any error;
- counts only this region's sources when it reports how many are alive (phase 8a).

### 7.6 Trail name guard

3.1.0 names the trail `Aws-Observability-<alias>-<first part of the stack GUID of CreateCommonResources>` (`templates/resources.template.yaml`), so it never equals v2's `Aws-Observability-<alias>`. `assert_trail_name_does_not_collide` reads the nested template from the same S3 prefix as `V3_TEMPLATE_URL` and stops the run **before** v2 is changed (after phase 2) if it still has the alias name. It is checked again in phase 6. Upload the 3.1.0 templates before running.


---

### 7.7 Pipeline-by-pipeline cut-over

| Pipeline | Zero loss? | Duplicates? | Mechanism |
|---|---|---|---|
| ALB/CLB access logs → S3 | Yes | No | Phase 4 prevents the v2 delete handler from disabling logging. Phase 13 verifies against the snapshot. |
| S3 sources (ALB/CLB/CloudTrail) | Yes | No | Sources are reused by name. Role ARN is patched in phase 8 while the v2 role still exists. v3 `BucketNotifications` replaces the v2 SNS entry in a single write. |
| CloudTrail | Yes | Until v2 is deleted | The v2 trail is never touched. v3 (3.1.0) creates its own trail with a different name and both write to the bucket. The phase 11 gate requires the v3 trail to be logging before v2 is deleted. |
| CloudWatch Logs subscriptions | Yes | Brief | Same filter name, so one `PutSubscriptionFilter` replaces v2's destination with v3's (phase 9). |
| Lambda forwarder | Yes | No | DLQ drained into v3 DLQ before delete (phase 10). |
| Firehose metric stream | Yes | During overlap | Both streams send to the same HTTP source until v2 is removed. |
| CloudWatch metrics polling | Yes | No | Role patched before v2 role is deleted. |
| Firehose failed-record backups | Yes (manual) | No | Phase 14 lists objects under `SumoLogic-Kinesis-Failed-*` for re-ingestion. |

---

### 7.8 Challenges with deploying v3 first

Deploying v3 before deleting v2 only works if v2's delete cannot undo what v3 now depends on. Three v2-owned things break that.

#### 7.8.1 ALB/CLB access logging enabled by v2

**Deploying v3 is safe.** v3 only turns logging on for load balancers where it is currently off (ALB `awsresource.py:978`, CLB `:1232`). v2 already enabled logging to the same AWSO bucket, so v3 leaves those load balancers alone and logs keep flowing.

**Deleting v2 is the problem.**
- v2's `Custom::EnableS3LogsResources` receives `RemoveOnDeleteStack` as the string `"false"`. `main.py:27` converts it to a boolean only for `SumoResource` types, so `if remove_on_delete_stack:` (`awsresource.py:262`) is true and `disable_s3_logs` runs.
- **ALB** (`:992-1001`): disables logging on every ALB whose log bucket is the AWSO bucket, which is every ALB v3 now relies on.
- **CLB** (`:1289-1299`): no bucket check, so it disables logging on **every Classic ELB in the region**, including ones logging to customer buckets.
- v3 acts only on stack create/update and on `CreateLoadBalancer` events, so it never re-enables logging. Logging stays off permanently. ALBs and CLBs do not buffer logs, so nothing can be backfilled.
- The same handler runs in v3's own rollback, so a failed v3 deploy can trigger it too.

##### 7.8.1.1 The `"false"` string bug

The helper Lambda treats `RemoveOnDeleteStack=false` as true for AWS resources, because the flag arrives as the text `"false"` and Python considers any non-empty string truthy.

1. CloudFormation passes every custom resource property to the Lambda as a **string**, so `RemoveOnDeleteStack: false` arrives as `"false"`.
2. `main.py:27` converts it to a real boolean, but only for Sumo resources:
   ```python
   if isinstance(resource, SumoResource):
       params["remove_on_delete_stack"] = props.get("RemoveOnDeleteStack") == 'true'
   ```
   Collectors and sources go through this line, so for them `"false"` becomes `False`. That is why `RemoveOnDeleteStack=false` correctly protects them.
3. `EnableS3LogsResources` is an AWS resource, so it skips that conversion. Its `extract_params` passes the raw string through:
   ```python
   "remove_on_delete_stack": props.get("RemoveOnDeleteStack"),   # still "false"
   ```
4. Its delete handler then checks (`awsresource.py:262`):
   ```python
   if remove_on_delete_stack:
       self._s3_logs_alb_resources(..., True, ...)   # disables logging
   ```
   `"false"` is non-empty, so the check passes and `disable_s3_logs` runs.

**Effect:** the flag has no effect on this resource. It always disables logging on delete, whatever the setting. That is why Phase 5 of the current script (set `RemoveOnDeleteStack=false`) does not prevent it.

**Where it runs:** the v2 auto-enable stack on a v2 delete, and the same handler in v3 (`s3_logging_auto_enable.template.yaml:382`) on a v3 delete or rollback. v3.0.0 and 3.1.0 have the same code, so the migration cannot rely on a Lambda fix.

**Fix and why it is not used here:** compare `str(value).lower() == 'true'`, or convert the flag for all resources in `main.py`. The migration targets 3.1.0, which has the same code, and the deployed v2 Lambdas cannot be changed from here, so the design works around it in the script instead (below).

**Confirmation needed:** the current repo source was read directly. An earlier investigation reported the same line in the v2.0.23 helper zips, but the deployed v2 auto-enable Lambda has not been inspected, so the spike should reproduce the bug on a real v2 stack.

**Mitigation (script-only, the target has the same bug):**
1. Phase 1: snapshot each ALB/CLB's access-log attributes.
2. Phase 4: add `DeletionPolicy: Retain` to v2's ALB and ELB `Custom::EnableS3LogsResources`, so CloudFormation skips their delete handlers. Fallback if the spike fails: temporarily deny `elasticloadbalancing:ModifyLoadBalancerAttributes` on the Lambda's role so the handler fails before changing anything and the existing `--retain-resources` path keeps the resource.
3. Phase 7 (v3 deploy failure) and phase 13 (after the v2 delete): compare attributes to the snapshot and re-enable any difference.

#### 7.8.2 CloudWatch Logs auto-subscription created by v2

**Deleting v2 does not remove the subscription filters.** `InvokeLambdaConnector` is `Retain` (`loggroup_connector.template.yaml:298`), and nothing calls `DeleteSubscriptionFilter`. The filters stay but point at v2's Firehose stream or Lambda forwarder, which are deleted with v2, so delivery fails silently.

**Both versions use the filter name `SumoLGLBDFilter`** (`loggroup-lambda-connector.js:89`), so one `PutSubscriptionFilter` per log group overwrites v2's destination with v3's. v2's destination is still alive at that moment, so nothing is missed.

**Why not rely on v3's own connector:**
- It re-subscribes existing log groups only when `Section7c` is `Existing` or `Both`. With `New`, existing log groups would be left on a dead destination.
- It runs asynchronously, 50 log groups per page (`loggroup-lambda-connector.js:143-182`), and errors other than throttling are only logged.
- v2's and v3's EventBridge rules both fire on `CreateLogGroup`, so whichever writes last wins.

**Mitigation:**
1. Phase 9: disable v2's connector EventBridge rule so it stops subscribing new log groups, then make one pass over the log groups of the region and re-point every filter that targets the v2 destination (any filter name) to the v3 destination. Nothing is scanned in phase 1, so the pass runs once, after v2 has stopped adding filters.
3. Phase 10: before deleting v2, wait for its Firehose stream to drain and move any DLQ messages to the v3 DLQ (Lambda forwarder case).

#### 7.8.3 Bucket policy wiped when v2 created the bucket

This only applies when v2 created `CommonS3Bucket`. For a customer-supplied bucket v2 has no policy resource, and v3 removes only its own statements on delete.

**How each version manages the policy:**
- **v2:** `CommonBucketPolicy` is an `AWS::S3::BucketPolicy` resource with six statements: `AWSCloudTrailAclCheck`, `AWSCloudTrailWrite`, `AWSBucketExistenceCheck`, `AWSAlbLogsPutObjects` (regional ELB account), `AWSAlbLogDeliveryAclCheck`, `AWSAlbLogDeliveryWrite`. Deleting the resource removes the **whole** bucket policy, because S3 keeps one policy document per bucket.
- **v3:** no `AWS::S3::BucketPolicy`. `Custom::AddBucketPolicy` reads the existing policy and appends its statements by Sid, skipping Sids already present (`awsresource.py:1334-1455`). Its Sids: `AWSCloudTrailAclCheck`, `AWSCloudTrailWrite`, `AWSBucketExistenceCheck`, `AWSALBLogDeliveryAclCheck`, `AddALBLogsStatement`, `AWSELBLogDeliveryAclCheck`, `AddELBLogsStatement`. On delete it removes only its own Sids.

**Flow today (delete v2, then deploy v3):** the policy is wiped with v2, so ALB, CLB and CloudTrail writes are denied during the gap. v3 then starts from `NoSuchBucketPolicy` and adds everything back. This is a gap.

**Flow when deploying v3 first:**
1. v3 `AddBucketPolicy` runs against v2's policy. For the three CloudTrail Sids that both versions use, it finds them "already present" and adds nothing. It appends its own other statements.
2. Everything works while both stacks exist.
3. Deleting v2 deletes the bucket policy completely, including the statements v3 appended and the three shared CloudTrail statements v3 never added.
4. v3 does not re-run, so **ALB, CLB and CloudTrail delivery stays denied** until someone restores the policy. This is silent and permanent.

**Mitigation:**
1. Phase 1: snapshot the bucket policy and notification configuration.
2. Phase 4: add `DeletionPolicy: Retain` to `CommonBucketPolicy` and `CommonS3Bucket`, so the combined policy survives the v2 delete.
3. Phase 13: confirm the policy contains every v3 Sid; if not, re-apply the snapshot or run the same append logic as `AddBucketPolicy`.

**Unverified:**
- That deleting `AWS::S3::BucketPolicy` calls `DeleteBucketPolicy` is standard CloudFormation behaviour, not shown in this repo. The spike should confirm it.
- v2 grants the regional ELB account (`AWSAlbLogsPutObjects`); v3 grants only the `logdelivery.elasticloadbalancing.amazonaws.com` service principal. Older regions may still need the account principal, so ALB logging there could fail even after v3's statements are in place. Which regions are affected is not yet checked. v3's `enable_s3_logs` retries with `add_bucket_policy` on "Access Denied for bucket" (`awsresource.py:983-987`), but that may add a different set of statements.

---

### 7.9 Open questions (spike before implementing)

1. A DeletionPolicy-only `update-stack` on the v2 nested stacks (resources and the SAR auto-enable stack) succeeds and modifies no resources.
2. The v3 trail (3.1.0 name) can write to the bucket while the v2 trail does, under the v2/v3 bucket policy (check `aws:SourceArn` conditions).
3. The v2 stack delete (phase 12) removes the v2 trail with the stack, since `CommonCloudTrail` is not retained, and the v3 trail keeps writing to the retained bucket (confirm no gap in CloudTrail events).
4. A Sumo S3 source PUT with a new `roleARN` does not reset the scan position or `cutoffTimestamp`.
5. Whether a bucket policy for older regions needs the regional ELB account principal (loss point 5).
6. Whether a v3 create against an existing bucket with the Firehose options creates a usable failed-data bucket (loss point 9).

---

### 7.10 Verification plan

- **Setup**: deploy v2.15 in a dev account from `templates/test/testcases/migrate/v3_0/v2_15_to_v3_0_all_sources.yaml` (ALB and CLB with `Existing` and `Both`, CloudTrail, Firehose logs, Lambda forwarder variant, Firehose metrics variant).
- **Generators** running through the whole migration, each carrying a sequence number: HTTP request to an ALB and a CLB every 10 s; a log group writing every 1 s; `PutMetricData` every 1 min; a tagged CloudTrail API call every 1 min.
- **Checks afterwards**:
  - No missing sequence numbers in Sumo for any source (duplicates allowed).
  - `describe-load-balancer-attributes` equals the snapshot.
  - No subscription filter targets a deleted ARN.
  - The v2 DLQ is empty before delete.
- **Failure injection**: force a v3 deploy failure (bad parameter), and kill the script during phases 9 and 10. v2 must keep delivering, and `--resume` must complete with no missing sequence numbers.
- `bash -n` passes and `--dry-run` still works.

---

### 7.11 Residual risks

- AWS delivers ELB access logs and CloudTrail on a best-effort basis; the migration cannot improve on that.
- Sumo-side behaviour that is not yet confirmed: scan-position handling after a role change (open question 4), ingest limits during the overlap.
- Customer buckets: v3 removes other topic notifications for `ObjectCreated:Put` or `:*` (loss point 11). The script should warn and list them before deploy.
- Log-group re-subscription errors other than throttling are only logged by the connector; phase 9 must verify rather than assume.
- Deleting the retained v2 resources (bucket, bucket policy, DLQ, auto-enable resources) is a manual cleanup, listed in the phase-14 report.
