# Test Cases

## Categories

| Category | Description | Test Cases |
|---|---|---|
| **`common/`** | No CW log source dependency — LB auto-enable, existing sources, apps-only, nothing-to-install | `nothing_to_install`, `only_apps_install`, `existing_cloudtrail_alb_source`, `existing_cloudtrail_elb_source`, `permission_checker`, `s3_bucket_retention`, `alb_auto_enable_existing`, `elb_auto_enable_existing`, `existing_source_with_alb_bucket`, `existing_source_with_elb_bucket`, `alb_new_elb_existing`, `elb_new_alb_existing`, `all_existing_buckets`, `all_existing_source_urls`, `all_same_existing_bucket`, `mixed_new_existing_bucket` |
| **`kf/`** | Kinesis Firehose log source — **recommended path** | `default_param_no_alias_and_csv`, `default_param_no_cloudtrail_invalid_mapping_csv`, `default_param_no_cloudtrail_valid_mapping_csv`, `kinesis_firehose_all_sources`, `kinesis_firehose_all_sources_no_apps`, `only_cloudtrail_with_loggroup_tags`, `remove_on_delete_false`, `create_source_existing_bucket_existing_sources`, `no_metrics_source`, `kf_logs_subscribe_new_only`, `kinesis_existing_source_urls` |
| **`cw/`** | CloudWatch Lambda Forwarder log source — legacy | `cw_metrics_lambda_log_forwarder`, `no_cloudtrail`, `existing_cloudtrail_bucket`, `tag_filters_for_cw_metric_source_with_custom_namespaces` |
| **`migrate/v3_0/`** | Stack migration from older AWSO versions to v3.0.0 | `v2_12_to_v3_0_all_sources`, `v2_13_to_v3_0_all_sources`, `v2_14_to_v3_0_all_sources`, `v2_15_to_v3_0_all_sources` |
| **`migrate/v3_1/`** | Stack migration from older AWSO versions to v3.1.0 | `v2_12_to_v3_1_all_sources`, `v2_13_to_v3_1_all_sources`, `v2_14_to_v3_1_all_sources`, `v2_15_to_v3_1_all_sources` |
| **`static_ip/`** | Sumo Logic API allowlist — AWSO Lambda functions in a VPC behind a NAT Gateway with a static IP | `no_static_ip`, `new_vpc_cf_default`, `new_vpc_cf_eip`, `new_vpc_cf_default_apps`, `new_vpc_ssm_custom_names`, `existing_vpc_cf_ids`, `existing_vpc_ssm_vpcid_only`, `existing_vpc_ssm_all` |
| **`upgrade_update/update/v3_0/`** | In-place stack updates on v3.0.0 — parameter changes, source type switches | `account_alias_update`, `add_apps_on_update`, `add_cloudtrail_source`, `alb_enable_mode_new_to_both`, `cw_metrics_to_kf_metrics`, `disabled_telemetry`, `enable_telemetry`, `lambda_to_kf_logs`, `namespace_update` |
| **`upgrade_update/upgrade/v3_1/`** | In-place upgrade of a v2.x stack to v3.1.0 (`UpgradeTemplatePath`) | `v2_12_to_v3_1_all_sources`, `v2_13_to_v3_1_all_sources`, `v2_14_to_v3_1_all_sources`, `v2_15_to_v3_1_all_sources` |
| **`upgrade_update/v3_1/`** | Upgrade to v3.1.0 and change a parameter in the same case (update_upgrade) | `v3_0_disabled_telemetry` |
| **`upgrade_update/update/v3_1/`** | The same nine in-place updates, run on v3.1.0 | the same nine cases, with their own aliases |

---

## Test Case Comparison (vs `default_param_no_alias_and_csv`)

**Baseline (`default_param_no_alias_and_csv`):** Alias=infrat1, ALB=Both, ELB=Both, CW LogGroups=Both(pattern), CloudTrail=Yes(KF), Metrics=KF, CW Logs=KF, Apps=Yes, AutoSubscribe=Kinesis, Tags=none, CSV=none

### `no_cloudtrail`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat4 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **ALB Auto-Enable** | Both (2 LBs) | New (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | New (1 LB) |
| **CW LogGroups** | Existing + New | New only |
| **CloudTrail** | Yes (KF source) | No (disabled) |
| **Metrics Source** | KinesisFirehoseMetricsSource | CloudWatchMetricsSource (polling) |
| **CW Logs Source** | KinesisFirehoseLogsSource | CloudWatchLogsSource (Lambda Forwarder) |
| **Apps** | Yes | No |
| **Auto-Subscribe Dest** | Kinesis | Lambda |
| **Log Group Tags** | Not set | Environment=production,CreatedBy=sumocfntester |

### `kinesis_firehose_all_sources`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | kfall |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **ALB Auto-Enable** | Both (2 LBs) | Both (2 LBs) |
| **ELB Auto-Enable** | Both (2 LBs) | Both (2 LBs) |
| **CW LogGroups** | Existing + New | Existing + New |
| **CloudTrail** | Yes (KF source) | Yes (new source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource |
| **Apps** | Yes | Yes |
| **Auto-Subscribe Dest** | Kinesis | Kinesis |
| **Difference** | — | Nearly identical to baseline. Same assertion structure. The `OutputsCheck` also asserts `CreateCommonResources.CommonCloudTrailName` (trail created with a new bucket). |

### `cw_metrics_lambda_log_forwarder`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | cwllf |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **ALB Auto-Enable** | Both (2 LBs) | Both (2 LBs) |
| **ELB Auto-Enable** | Both (2 LBs) | Both (2 LBs) |
| **CW LogGroups** | Existing + New | Existing + New |
| **CloudTrail** | Yes (KF source) | Yes (new source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | CloudWatchMetricsSource (polling) |
| **CW Logs Source** | KinesisFirehoseLogsSource | CloudWatchLogsSource (Lambda Forwarder) |
| **Apps** | Yes | Yes |
| **Auto-Subscribe Dest** | Kinesis | Lambda |
| **Difference** | — | CW Metrics + Lambda Forwarder instead of Kinesis Firehose |

### `only_cloudtrail_with_loggroup_tags`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat6 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | Dummy Lambda (`CreateLambdaFunction`) + CW LogGroups (`CreateTagTestGroups: 'true'`, 7 groups) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | `TagLogGroupLater` (adds `Environment=production`), then `UntagLogGroupRemoved` (removes it), both `change_loggroup_tags.yaml`, `WaitSeconds: 90` |
| **ALB Auto-Enable** | Both (2 LBs) | New (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | New (1 LB) |
| **CW LogGroups** | Existing + New | Existing only, plus tag added and tag removed after the stack exists (see Log Group Connector Tag Scenarios) |
| **CloudTrail** | Yes (KF source) | Yes (new source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource |
| **Apps** | Yes | No |
| **Auto-Subscribe Dest** | Kinesis | Kinesis |
| **Auto-Subscribe Option** | Both | Existing |
| **Log Group Tags** | Not set | Environment=production,CreatedBy=sumocfntester |
| **ALB/ELB sources** | Created new | Not created (No) |
| **Custom namespaces** | Standard | Includes `cwgent` |
| **Lambda traffic** | None | The harness invokes the dummy Lambda every 30s (`Lambda.Functions` in `AWSResourceValidation`), so `AWS/Lambda` metrics and Lambda CloudTrail events exist for the queries |
| **Difference** | — | Tags-based subscription, Existing-only CW LogGroups, tag added / tag removed scenarios, no ALB/ELB source creation |

### `all_existing_buckets`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | alleb1 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB infra + ELB infra + 3 S3 buckets (ALB, ELB, CloudTrail) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | Existing (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | Existing (1 LB) |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source, new bucket) | Yes (new source, **existing bucket**) |
| **ALB Source** | New bucket | New source, **existing bucket** |
| **ELB Source** | New bucket | New source, **existing bucket** |
| **Metrics Source** | KinesisFirehoseMetricsSource | None |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **CommonS3Bucket** | Created | **Not created** (all Create*Bucket=No) |
| **New Resources** | — | `ALBExistingBucketPolicy`, `ELBExistingBucketPolicy`, `CloudTrailExistingBucketPolicy`, `CommonCloudTrail` |
| **Difference** | — | All three bucket flags=No with non-empty bucket names. Tests `Custom::AddBucketPolicy` for all services and `CommonCloudTrail` pointing at existing bucket. The `OutputsCheck` also asserts `CreateCommonResources.CommonCloudTrailName`, the trail name (`Aws-Observability-<alias>-<first part of the stack id>`), which exists only when the stack creates a trail. |

### `all_existing_source_urls`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | alleu1 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB infra + ELB infra + 2 S3 buckets (ALB, ELB) + Sumo prereqs + 3 pre-created sources (ALB, ELB, CloudTrail) + CloudTrail S3 bucket (for source prereq only) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | Existing (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | Existing (1 LB) |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (new source, new bucket) | No new source — **existing source URL** (`Section6bCloudTrailLogsSourceUrl`) |
| **ALB Source** | New source, new bucket | No new source — **existing source URL** (`Section5cALBLogsSourceUrl`) |
| **ELB Source** | New source, new bucket | No new source — **existing source URL** (`Section8cELBLogsSourceUrl`) |
| **Metrics Source** | KinesisFirehoseMetricsSource | None |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **CommonS3Bucket** | Created | **Not created** (no new sources, all Create*Bucket=No) |
| **New Resources** | — | `SumoALBLogsUpdateSource`, `SumoELBLogsUpdateSource`, `SumoCloudTrailLogsUpdateSource` (update_* conditions = True) |
| **Difference** | — | All three sources use existing source URLs. Tests `Custom::SumoLogicUpdateFields` for ALB, ELB, and CloudTrail simultaneously. Bucket policy is added to ALB + ELB buckets via AutoEnable; no CloudTrail trail created |

### `permission_checker`

> **Special case** — deploys a dedicated `PermissionStack` template (not the master template). Not comparable against baseline parameters. Validates that the Lambda IAM role has sufficient permissions to create all AWSO sub-resources (KF metrics, auto-enable, auto-subscribe, etc.) before any real deployment.

### `s3_bucket_retention`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | s3ret |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | None |
| **ELB Auto-Enable** | Both (2 LBs) | None |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source) | Yes (new source, new bucket) |
| **ALB Source** | Yes | Yes (new bucket) |
| **ELB Source** | Yes | No |
| **Metrics Source** | KinesisFirehoseMetricsSource | None |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **RemoveOnDeleteStack** | true | **false** |
| **Difference** | — | Tests that the `CommonS3Bucket` is NOT deleted when stack is cleaned up with `RemoveOnDeleteStack=false` |

### `alb_auto_enable_existing`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | albexist |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB only (existing LB) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | **Existing** (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | None |
| **CW LogGroups** | Existing + New | Auto-subscribe Lambda (both) |
| **CloudTrail** | Yes (KF source) | No |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | Lambda Log Forwarder |
| **Apps** | Yes | No |
| **Difference** | — | ALB-only Existing auto-enable with Lambda log forwarder. No ELB, no CloudTrail |

### `elb_auto_enable_existing`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | elbexist |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ELB only (existing LB) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | None |
| **ELB Auto-Enable** | Both (2 LBs) | **Existing** (1 LB) |
| **CW LogGroups** | Existing + New | Auto-subscribe Lambda (both) |
| **CloudTrail** | Yes (KF source) | No |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | Lambda Log Forwarder |
| **Apps** | Yes | No |
| **Difference** | — | Mirror of `alb_auto_enable_existing` for ELB. ELB-only Existing auto-enable |

### `existing_source_with_alb_bucket`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | lbt1 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB infra + S3 bucket (for ALB) + Sumo prereqs (collector, CW log src, role, KF metrics src) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | Existing (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | None |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source, new bucket) | Yes (new source, **new bucket**) |
| **ALB Source** | New bucket | New source, **existing bucket** (`CreateALBS3Bucket=No`) |
| **Metrics Source** | KinesisFirehoseMetricsSource | None (existing source URL) |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **Difference** | — | Tests `ALBExistingBucketPolicy` Custom Resource. ALB logs to an existing S3 bucket with bucket policy appended at deploy time |

### `existing_source_with_elb_bucket`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | lbt2 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | S3 bucket (for ELB) + Sumo prereqs + ELB infra |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | None |
| **ELB Auto-Enable** | Both (2 LBs) | Existing (1 LB) |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source, new bucket) | Yes (new source, **new bucket**) |
| **ELB Source** | New bucket | New source, **existing bucket** (`CreateELBS3Bucket=No`) |
| **Metrics Source** | KinesisFirehoseMetricsSource | None (existing source URL) |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **Difference** | — | Mirror of `existing_source_with_alb_bucket` for ELB. Tests `ELBExistingBucketPolicy` Custom Resource |

### `existing_cloudtrail_alb_source`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat8 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | S3 bucket + Sumo collector/sources (pre-creates ALB+CloudTrail+Metrics sources) + existing ALB |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB (triggers auto-enable on new ALB) |
| **ALB Auto-Enable** | Both (2 LBs) | Both (existing + new) |
| **ELB Auto-Enable** | Both (2 LBs) | None |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source) | No (uses existing pre-created source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource (with new S3 bucket) |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | Yes |
| **ALB Source** | Created new | Uses existing (`Section5cALBLogsSourceUrl`) |
| **Difference** | — | Tests existing source reuse. No ELB, no CW logs, no CloudTrail source queries |

### `existing_cloudtrail_elb_source`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat10 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | S3 bucket + Sumo collector/sources (pre-creates ELB+CloudTrail+Metrics sources) + existing ELB |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ELB (triggers auto-enable on new ELB) |
| **ALB Auto-Enable** | Both (2 LBs) | None |
| **ELB Auto-Enable** | Both (2 LBs) | Both (existing + new) |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source) | No (uses existing pre-created source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource (with new S3 bucket) |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | Yes |
| **ELB Source** | Created new | Uses existing (`Section8cELBLogsSourceUrl`) |
| **Difference** | — | Mirror of existing_cloudtrail_alb_source but for ELB |

### `existing_cloudtrail_bucket`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat9 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | S3 bucket (for CloudTrail) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both (2 LBs) | None |
| **ELB Auto-Enable** | Both (2 LBs) | None |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source) | Yes (existing bucket, custom path `*abc*`) |
| **Metrics Source** | KinesisFirehoseMetricsSource | CloudWatchMetricsSource (polling) |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **Difference** | — | Tests CloudTrail with existing S3 bucket. No auto-enable, no CW logs, no apps |

### `nothing_to_install`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat5 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both | None |
| **ELB Auto-Enable** | Both | None |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes | No |
| **Metrics Source** | KinesisFirehoseMetricsSource | None |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **E2E Assertions** | Full | None (HEALTH only — minimal resource check) |
| **Difference** | — | Everything disabled. Only validates base Lambda infrastructure deploys |

### `only_apps_install`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | appsonly |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both | None |
| **ELB Auto-Enable** | Both | None |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes | No |
| **Metrics Source** | KinesisFirehoseMetricsSource | None |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | Yes (only feature enabled) |
| **E2E Assertions** | Full | SumoAppInstallationValidation only |
| **Difference** | — | Only installs apps. No sources, no auto-enable. Validates apps deploy independently |

### `remove_on_delete_false`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | nodelete |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **ALB Auto-Enable** | Both | None |
| **ELB Auto-Enable** | Both | None |
| **CW LogGroups** | Existing + New | Both (auto-subscribe) |
| **CloudTrail** | Yes (KF) | Yes (new source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource |
| **Apps** | Yes | Yes |
| **RemoveOnDeleteStack** | true | **false** |
| **E2E Assertions** | Full | SumoSourceExistence + SumoApp + **SumoSourcePreservedAfterDelete** |
| **Difference** | — | Tests that Sumo Logic resources (collector, sources, apps) are NOT deleted when stack is cleaned up with RemoveOnDeleteStack=false |

### `kinesis_firehose_all_sources_no_apps`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | kfnoapp |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **ALB Auto-Enable** | Both (2 LBs) | Both (2 LBs) |
| **ELB Auto-Enable** | Both (2 LBs) | Both (2 LBs) |
| **CW LogGroups** | Existing + New | Existing + New |
| **CloudTrail** | Yes (KF source) | Yes (new source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource |
| **Apps** | Yes | No |
| **Auto-Subscribe Dest** | Kinesis | Kinesis |
| **Difference** | — | Identical to baseline but apps disabled. Tests all sources deploy independently of apps |

### `default_param_no_cloudtrail_invalid_mapping_csv`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat2 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **ALB/ELB Auto-Enable** | Both | Both (defaults) |
| **CloudTrail** | Yes (KF) | Yes (defaults) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource (defaults) |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource (defaults) |
| **Apps** | Yes | Yes (defaults) |
| **Mapping CSV** | None | Invalid CSV URL |
| **AccountAlias** | infrat2 (from parameter) | Resolves to "" (CSV invalid, fallback fails) |
| **Difference** | — | Tests invalid CSV fallback. Same assertion structure, but AccountAlias check differs |

### `default_param_no_cloudtrail_valid_mapping_csv`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat3 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups |
| **ALB/ELB Auto-Enable** | Both | Both (defaults) |
| **CloudTrail** | Yes (KF) | Yes (defaults) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource (defaults) |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource (defaults) |
| **Apps** | Yes | Yes (defaults) |
| **Mapping CSV** | None | Valid CSV URL |
| **AccountAlias** | infrat3 (from parameter) | Resolves from CSV mapping |
| **Difference** | — | Tests valid CSV mapping. Same assertion structure, AccountAlias from CSV |

### `tag_filters_for_cw_metric_source_with_custom_namespaces`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat11 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | S3 bucket (for CloudTrail) + CW LogGroups |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | CW LogGroups (auto-subscribe Both) |
| **ALB Auto-Enable** | Both | None |
| **ELB Auto-Enable** | Both | None |
| **CW LogGroups** | Existing + New (pattern) | Existing + New (tags: Environment=production,CreatedBy=sumocfntester) |
| **CloudTrail** | Yes (KF) | Yes (existing bucket, path `*abc*`) |
| **Metrics Source** | KinesisFirehoseMetricsSource | CloudWatchMetricsSource (polling) |
| **CW Logs Source** | KinesisFirehoseLogsSource | CloudWatchLogsSource (Lambda Forwarder) |
| **Apps** | Yes | No |
| **MetricsNameSpaces** | All defaults | `AWS/Lambda` only |
| **Tag Filters** | None | JSON tag filter per namespace (`Section4dAWSMetricsTagFilters`) |
| **Difference** | — | CW Metrics with tag filters on AWS namespaces. No auto-enable for LBs |

### `no_metrics_source`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | nometrics |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | CW LogGroups (existing) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | CW LogGroups (new, WaitSeconds:30) |
| **ALB Auto-Enable** | Both (2 LBs) | None |
| **ELB Auto-Enable** | Both (2 LBs) | None |
| **CW LogGroups** | Existing + New | Existing + New |
| **CloudTrail** | Yes (KF source) | Yes (new source) |
| **Metrics Source** | KinesisFirehoseMetricsSource | **None** (Section4a=None) |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource |
| **Apps** | Yes | Yes |
| **Auto-Subscribe Option** | Both | Both |
| **Difference** | — | Tests the case where metrics collection is fully disabled. Only CloudTrail + KF Logs + Apps |

### `alb_new_elb_existing`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | albewelb |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ELB only (existing LB for Existing mode) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB only (new LB for New mode) |
| **ALB Auto-Enable** | Both (2 LBs) | **New** (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | **Existing** (1 LB) |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source) | No |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **Difference** | — | Mixed auto-enable: ALB=New + ELB=Existing. Tests that New uses EventBridge rule while Existing uses Lambda invocation |

### `elb_new_alb_existing`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | elbwealb |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | ALB only (existing LB for Existing mode) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ELB only (new LB for New mode) |
| **ALB Auto-Enable** | Both (2 LBs) | **Existing** (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | **New** (1 LB) |
| **CW LogGroups** | Existing + New | None |
| **CloudTrail** | Yes (KF source) | No |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | None |
| **Apps** | Yes | No |
| **Difference** | — | Mirror of `alb_new_elb_existing` with ALB and ELB roles swapped. ALB=Existing + ELB=New |

### `kf_logs_subscribe_new_only`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | kfnew |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | None |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | ALB + ELB + CW LogGroups (`CreateTagTestGroups: 'true'`, 7 groups) in one wave, then `UntagLogGroupRemoved` (`DependsOn: CreateCWLogGroups`, `WaitSeconds: 90`) |
| **ALB Auto-Enable** | Both (2 LBs) | New (1 LB) |
| **ELB Auto-Enable** | Both (2 LBs) | New (1 LB) |
| **CW LogGroups** | Existing + New | **New only** (Section7c=New) |
| **CloudTrail** | Yes (KF source) | **Yes** (needed: the New paths get their CreateLogGroup / TagResource / UntagResource events through CloudTrail and EventBridge) |
| **Metrics Source** | KinesisFirehoseMetricsSource | KinesisFirehoseMetricsSource |
| **CW Logs Source** | KinesisFirehoseLogsSource | KinesisFirehoseLogsSource |
| **Apps** | Yes | No |
| **Auto-Subscribe Option** | Both | **New** (UseExistingLogs=false) |
| **Auto-Subscribe Dest** | Kinesis | Kinesis |
| **Log Group Tags** | Not set | Environment=production,CreatedBy=sumocfntester |
| **Difference** | — | KF mirror of `no_cloudtrail` (cw/), but with a CloudTrail trail. Section7c=New-only subscribe. No pre-existing log groups, tag-created groups and a tag removal |

### `create_source_existing_bucket_existing_sources`

| Aspect | Baseline | This Test Case |
|---|---|---|
| **Alias** | infrat1 | infrat7 |
| **PreRequisitesInfra** | ALB + ELB + CW LogGroups | S3 bucket (shared for ALB/CloudTrail/ELB) |
| **PostRequisitesInfra** | ALB + ELB + CW LogGroups | CW LogGroups (auto-subscribe Both) |
| **ALB Auto-Enable** | Both | None |
| **ELB Auto-Enable** | Both | None |
| **CW LogGroups** | Existing + New | Existing + New |
| **CloudTrail** | Yes (KF) | Yes (existing source + existing bucket) |
| **Metrics Source** | KinesisFirehoseMetricsSource | CloudWatchMetricsSource (existing source URL) |
| **CW Logs Source** | KinesisFirehoseLogsSource | Both (Switch from Lambda to KF) |
| **Apps** | Yes | No |
| **ALB Source** | Created new | Uses existing (`Section5cALBLogsSourceUrl`) |
| **ELB Source** | Created new | Uses existing (`Section8cELBLogsSourceUrl`) |
| **CloudTrail Source** | Created new | Uses existing (`Section6bCloudTrailLogsSourceUrl`) |
| **CW Logs Source** | Created new | Uses existing (`Section7bCloudWatchLogsSourceUrl`) + creates KF |
| **ScanInterval** | 300000 (default) | 30000 (10x faster) |
| **Difference** | — | Most complex. All sources pre-existing. Tests migration path (Lambda→KF) |

---

## Migrate Test Cases (`migrate/v3_0/`)

> These tests deploy an older AWSO version first, then perform a stack update to v3.0.0. All four cases use the same post-update configuration (all sources enabled, ALB+ELB Both auto-enable). The only difference is the source version being migrated from.

| Test Case | From Version | Alias | ALB | ELB | CloudTrail | Metrics | CW Logs |
|---|---|---|---|---|---|---|---|
| `v2_12_to_v3_0_all_sources` | v2.12 | mgrt1 | Both | Both | Yes | KF | KF |
| `v2_13_to_v3_0_all_sources` | v2.13 | mgrt1 | Both | Both | Yes | KF | KF |
| `v2_14_to_v3_0_all_sources` | v2.14 | mgrt1 | Both | Both | Yes | KF | KF |
| `v2_15_to_v3_0_all_sources` | v2.15 | mgrt1 | Both | Both | Yes | KF | KF |

Parameter renames handled during migration (old → new): `Section9a→Section8a` (ELB auto-enable), `Section7aLambda→Section7a` (CW logs), `Section10a/b` (app install location) removed.

## Migrate Test Cases (`migrate/v3_1/`)

> Same flow as `migrate/v3_0/`, but the stack is migrated to v3.1.0 (`MigrateTemplatePath` points at the v3.1.0 master template). The 3.1.0 template adds the static outbound IP parameters (`Section9a`/`Section9b`, left at their defaults here, so no VPC is attached). The old `Section9*` ELB parameters are still renamed to `Section8*`. Each case uses its own alias so the cases can run side by side.

| Test Case | From Version | Alias | ALB | ELB | CloudTrail | Metrics | CW Logs |
|---|---|---|---|---|---|---|---|
| `v2_12_to_v3_1_all_sources` | v2.12 | mgr2120310 | Both | Both | Yes | KF | KF |
| `v2_13_to_v3_1_all_sources` | v2.13 | mgr2130310 | Both | Both | Yes | KF | KF |
| `v2_14_to_v3_1_all_sources` | v2.14 | mgr2140310 | Both | Both | Yes | KF | KF |
| `v2_15_to_v3_1_all_sources` | v2.15 | mgr2150310 | Both | Both | Yes | KF | KF |

---

## Upgrade Test Cases (`upgrade_update/upgrade/v3_1/`)

> Each case deploys a v2.x stack (`TemplatePath`), then upgrades the same stack in place to v3.1.0 (`UpgradeTemplatePath`) without deleting it. Same sources and assertions as `migrate/v3_1/`. Suite: `upgrade_v3_1_testsuite.yaml`.

| Test Case | From Version | Alias | ALB | ELB | CloudTrail | Metrics | CW Logs |
|---|---|---|---|---|---|---|---|
| `v2_12_to_v3_1_all_sources` | v2.12 | upg120310 | Both | Both | Yes | KF | KF |
| `v2_13_to_v3_1_all_sources` | v2.13 | upg130310 | Both | Both | Yes | KF | KF |
| `v2_14_to_v3_1_all_sources` | v2.14 | upg140310 | Both | Both | Yes | KF | KF |
| `v2_15_to_v3_1_all_sources` | v2.15 | upg150310 | Both | Both | Yes | KF | KF |

---

## Update-Upgrade Test Cases (`upgrade_update/v3_1/`)

> Each case deploys an older version, upgrades the same stack in place to v3.1.0 (`UpgradeTemplatePath`), and changes a parameter (`UpdateParameters`) in the same case. Suite: `upgrade_update_v3_1_testsuite.yaml`.

| Test Case | From Version | Alias | Initial Deploy | Upgrade + Update | What It Tests |
|---|---|---|---|---|---|
| `v3_0_disabled_telemetry` | v3.0.0 | upg31t1 | ALB Existing, **Telemetry=true**, existing S3 + CW log source | v3.1.0 template, **Telemetry=false** | Telemetry can be turned off as part of the 3.0.0 to 3.1.0 upgrade |

---

## Update Test Cases (`upgrade_update/update/v3_0/`)

> Each test deploys an initial stack, then updates it with changed parameters. The table shows initial deploy → update change.

| Test Case | Alias | Initial Deploy | Update Change | What It Tests |
|---|---|---|---|---|
| `account_alias_update` | updateaa1 | ALB+ELB New, CloudTrail, KF metrics+logs, Apps=No, Tags | Same but AccountAlias changes | Alias rename propagates to source names and collector |
| `add_apps_on_update` | updateap | ALB+ELB New, CloudTrail, KF metrics+logs, Apps=**No** | Apps=**Yes** | Apps install correctly on stack update |
| `add_cloudtrail_source` | updatect | ALB+ELB New, **CloudTrail=No**, KF metrics+logs | **CloudTrail=Yes** | CloudTrail source + bucket added mid-lifecycle |
| `alb_enable_mode_new_to_both` | updateab | ALB=**New**, ELB=New, CloudTrail, KF metrics+logs | ALB=**Both** | ALB auto-enable mode switch from New to Both (adds Existing path) |
| `cw_metrics_to_kf_metrics` | updatecm | ALB+ELB New, CloudTrail, **CW Metrics**, KF logs | **KF Metrics** | Metrics source swap: CloudWatch polling → Kinesis Firehose |
| `disabled_telemetry` | updatet1 | ALB Existing, **Telemetry=true**, existing S3+CW log src | **Telemetry=false** | Telemetry can be disabled mid-lifecycle |
| `enable_telemetry` | updatetl | CW Metrics, **Telemetry=false**, no ALB/ELB/CloudTrail | **Telemetry=true** | Telemetry can be enabled mid-lifecycle |
| `lambda_to_kf_logs` | updatelf | ALB+ELB New, **Lambda Log Forwarder**, CW Metrics | **KF Log Source** | CW logs source swap: Lambda Forwarder → Kinesis Firehose |
| `namespace_update` | updatens | CloudTrail, CW Metrics (3 namespaces) | CW Metrics (**5 namespaces**) | Namespace list expansion updates metrics source subscription filters |

---

## Update Test Cases (`upgrade_update/update/v3_1/`)

> Same updates as `v3_0`, deployed and updated on the v3.1.0 template. Suite: `update_v3_1_testsuite.yaml`. Aliases are `u31xx` so both sets can run in one account. `account_alias_update` goes `u31aa1` → `u31aa2`.

| Test Case | Alias | Initial Deploy | Update Change | What It Tests |
|---|---|---|---|---|
| `account_alias_update` | u31aa1 | ALB+ELB New, CloudTrail, KF metrics+logs, Apps=No, Tags | Same but AccountAlias changes | Alias rename propagates to source names and collector |
| `add_apps_on_update` | u31ap | ALB+ELB New, CloudTrail, KF metrics+logs, Apps=**No** | Apps=**Yes** | Apps install correctly on stack update |
| `add_cloudtrail_source` | u31ct | ALB+ELB New, **CloudTrail=No**, KF metrics+logs | **CloudTrail=Yes** | CloudTrail source + bucket added mid-lifecycle |
| `alb_enable_mode_new_to_both` | u31ab | ALB=**New**, ELB=New, CloudTrail, KF metrics+logs | ALB=**Both** | ALB auto-enable mode switch from New to Both (adds Existing path) |
| `cw_metrics_to_kf_metrics` | u31cm | ALB+ELB New, CloudTrail, **CW Metrics**, KF logs | **KF Metrics** | Metrics source swap: CloudWatch polling → Kinesis Firehose |
| `disabled_telemetry` | u31t1 | ALB Existing, **Telemetry=true**, existing S3+CW log src | **Telemetry=false** | Telemetry can be disabled mid-lifecycle |
| `enable_telemetry` | u31tl | CW Metrics, **Telemetry=false**, no ALB/ELB/CloudTrail | **Telemetry=true** | Telemetry can be enabled mid-lifecycle |
| `lambda_to_kf_logs` | u31lf | ALB+ELB New, **Lambda Log Forwarder**, CW Metrics | **KF Log Source** | CW logs source swap: Lambda Forwarder → Kinesis Firehose |
| `namespace_update` | u31ns | CloudTrail, CW Metrics (3 namespaces) | CW Metrics (**5 namespaces**) | Namespace list expansion updates metrics source subscription filters |

---

## Static IP Test Cases (`static_ip/`)

> AWSO calls the Sumo Logic APIs from Lambda functions. When the org has the Service Allowlist on, those calls have to
> come from an allowlisted IP, so the functions run in a VPC behind a NAT Gateway whose Elastic IP is the static IP.
> `static_outbound_ip.template.yaml` builds or validates that network and writes it to SSM. AWSO reads the subnet IDs
> and security group from SSM (`Section9a`, `Section9b`) and attaches `LambdaHelper` and `LambdaHelperAlias` to it.
> Suite: `testsuites/static_ip_testsuite.yaml`. Run one case at a time, they share SSM names and an org-wide allowlist.

**Pre-requisites used by these cases (`setup-infra/`)**

| Template | What it does |
|---|---|
| `create_vpc_with_ssm_input.yaml` | A bare VPC (no IGW, NAT or subnets) and its `/sumologic/awso/network/vpc-id` input |
| `create_customer_network.yaml` | A complete customer network: VPC, IGW, NAT, two private subnets, security group (outbound 443). `PublishSsmInputs: 'true'` also publishes `vpc-id`, `private-subnet-ids`, `security-group-id`, `elastic-ip-allocation-id` as SSM inputs |
| `create_elastic_ip.yaml` | An unattached Elastic IP the customer allocated |
| `create_sumo_service_allowlist.yaml` | Lambda in the VPC that adds the NAT IP **and the IP(s) of the machine running the test** (`RunnerPublicIp`, one address or several separated by commas) to the Sumo Service Allowlist, then enables it (`allowlistType`, default `Login`), and on delete disables it and removes only the IPs it added. Runs inside the VPC so its calls leave through the NAT IP |

**The test machine's IP is allowlisted too.** The harness checks sources, apps and logs with the Sumo Logic API from the machine
running the test (`SumoSourceExistenceValidation` and the other Sumo validations). With the allowlist on, only the NAT IP would be
allowed and those calls get `401 Credential could not be verified`. The cases pass `RunnerPublicIp: '${RUNNER_PUBLIC_IP}'` to the
allowlist step.

`RUNNER_PUBLIC_IP` is one IPv4 address or several separated by commas. When it is not exported the harness asks four services
(`checkip.amazonaws.com`, `api.ipify.org`, `ifconfig.me`, `icanhazip.com`) and uses **every distinct address they report**. A machine
behind a company network or a VPN can have more than one outbound address and different services can see different ones, so
allowlisting only one can still end in a 401. Export `RUNNER_PUBLIC_IP` yourself when you know the address Sumo Logic sees, an
exported value is used as it is and nothing is looked up. If no service answers the harness logs a warning and the allowlist stack
fails on the unresolved `${RUNNER_PUBLIC_IP}` (the stack never enables the allowlist without a runner address). The allowlist is
org wide for the length of a run (about 40 minutes), use a test org, and the extra addresses are removed again on delete unless
they were on the list before the run.

**SSM parameters are shared between cases.** Every case writes or reads `/sumologic/awso/network/*` (the custom-names case uses
`/sumologic/awso/test/network/*`). Before each case is deployed the harness (`Ssm-Network-Parameters` pre-deployment check) **deletes
every parameter under `/sumologic/awso`**, tagged or not, and reports each one as a warning (`Deleted <name>, it was there before this
test case.`). A parameter that cannot be deleted fails the case. After cleanup it also removes any parameter tagged
`CreatedBy=sumologic-awso` whose stack no longer exists. Use these cases only in a test account, never in one that holds
parameters you publish under `/sumologic/awso`. Run them one at a time (`ParallelTestsRun: 1`): with more than one case in the same
region they delete each other's parameters. The check runs before the pre-requisites, so the parameters a case's own network stack
writes are not affected. To clear a leftover by hand: `aws ssm delete-parameters --region <region> --names <names>`.

Pre-requisites deploy in the order `DependsOn` gives. Cleanup deletes AWSO first, then the pre-requisites in reverse
dependency order (allowlist stack before the network stack).

| Test Case | Alias | Network | Network input option | What It Tests |
|---|---|---|---|---|
| `no_static_ip` | infrat5 | None | — | No network SSM parameters: AWSO runs unchanged, Lambda functions stay outside a VPC |
| `new_vpc_cf_default` | infrat5 | `NewVPC` | defaults | AWSO picks the new VPC up from SSM and attaches to it. Light: all sources off |
| `new_vpc_cf_eip` | infrat7 | `NewVPC` | 3 (`Section1b` Elastic IP) | Customer's own Elastic IP used for the NAT (helper EIP lookup path) |
| `new_vpc_cf_default_apps` | infrat9 | `NewVPC` | defaults | Apps install (largest burst of Sumo API calls) works from the NAT IP |
| `new_vpc_ssm_custom_names` | infrat11 | `NewVPC` | 4 (names under `/sumologic/awso/test/network/`) | Non-default SSM names through the network stack, the allowlist stack and AWSO `Section9a/9b` |
| `existing_vpc_cf_ids` | infrat8 | `ExistingVPC`, complete network | 3 alone (`Section3a/b/c`) | Helper validates the given VPC, subnets and security group and creates nothing |
| `existing_vpc_ssm_vpcid_only` | infrat6 | `ExistingVPC` on a bare VPC | 4 in part (only `vpc-id` in SSM) | Helper builds IGW, public subnet, EIP, NAT, private subnets, security group. AWSO makes real Sumo calls through the NAT with the allowlist on |
| `existing_vpc_ssm_all` | infrat10 | `ExistingVPC`, complete network | 4 alone (all inputs in SSM, `Section3*` blank) | Helper reads every input from SSM, creates nothing, writes `nat-public-ip` |

The network template has two input groups, `3. Existing VPC Configuration` (direct IDs) and `4. SSM Parameter Names`.
Per value, a direct input wins, otherwise the SSM parameter is read, otherwise the helper discovers or creates it, so the
options can be mixed. These cases test each option on its own and do not test a mix.

**What is asserted:** `ResourceExistence` and `OutputsCheck` (`LambdaVpcAttached`, `LambdaSubnetIds`), `ParameterCheck` on
`CreateCommonResources` (`LambdaSubnetIds: "subnet-"`, `LambdaSecurityGroupIds: "sg-"` — non-empty on purpose, `ParameterCheck`
passes for any value when the expected one is blank) and `SumoSourceExistenceValidation`. `new_vpc_cf_default_apps` also runs
`SumoAppInstallationValidation`. Nothing checks SSM values or EC2 state directly.

**Not covered:** negative cases (the harness records any failed deploy as an error, there is no expected-failure support), a
mix of options 3 and 4, and update scenarios (turning static IP on for an existing stack).

**Network-only cases:** none. Earlier `network_new_vpc` and `network_existing_vpc_ssm` deployed only
`static_outbound_ip.template.yaml`, with no AWSO. They were removed from the suite and the folder. Every network
path (`NewVPC`, `ExistingVPC`, direct IDs, SSM names) is now exercised through an AWSO case, so a network failure shows
up as a failed pre-requisite stack of that case.

---

## Log Group Connector Tag Scenarios (tag_fixes_log_connector, connector v1.0.17)

> The log group connector Lambda (`helper/LambdaFuncs/loggroup-lambda-connector/v1.0.17/`, source in the `sumologic-aws-lambda`
> repo) subscribes a log group when a tag matching `Section7eAutoSubscribeLogGroupByTags` is **added** after the group exists
> (`TagResource` / `TagLogGroup`) and removes its `SumoLGLBDFilter` filter when the last matching tag is **removed**
> (`UntagResource` / `UntagLogGroup`). These events reach the Lambda through CloudTrail and EventBridge. Matching is **any one**
> `Key=Value` pair (not all), case sensitive, and a name-pattern match keeps the subscription. These scenarios are added to two
> existing cases and are switched on with `CreateTagTestGroups: 'true'` in `setup-infra/create_cloudwatch_loggroups.yaml`
> (default `false`, every other case is unchanged).
>
> **The account needs a CloudTrail trail.** The connector gets `CreateLogGroup`, `TagResource` and `UntagResource` only through
> CloudTrail and EventBridge. Both cases create the AWSO trail (`Section6aCreateCloudTrailLogSource: 'Yes'`). With `'No'`
> (as `cw/no_cloudtrail` has it) no event reaches the connector and the New-group subscriptions never happen.

| Case | Section7c | Scenario | Expected |
|---|---|---|---|
| `kf/only_cloudtrail_with_loggroup_tags` | Existing | Group with only `Owner=other` (`TagNoMatch`) | not subscribed, the scan of existing groups skips it |
| | | Group with no tag, then `Environment=production` added (`TagLater`) | subscribed after the tag is added |
| | | Group with only the matching tag, then the tag removed (`TagRemoved`) | not subscribed after the removal |
| | | Twin with only the matching tag, never untagged (`TagKept`) | still subscribed, so the removal is what unsubscribed `TagRemoved` |
| `kf/kf_logs_subscribe_new_only` | New | Group created after the stack with only `Owner=other` (`TagNoMatch`) or no tag (`TagLater`) | not subscribed |
| | | Group created after the stack with the matching tag (`TagKept`, `TagRemoved`) | subscribed on `CreateLogGroup` |
| | | Matching tag then removed from `TagRemoved` | `TagRemoved` not subscribed, `TagKept` still subscribed |

**New in the test tooling**
- `setup-infra/change_loggroup_tags.yaml` adds or removes one tag with `TagResource` / `UntagResource`, used as a
  `PostRequisitesInfra` step with `WaitSeconds: 90` for the CloudTrail and EventBridge delay.
- **Step order:** post-requisite steps that have a `Name` and no `DependsOn` run in parallel. A step that needs an output of
  another step (here the log group name, passed as `${LogGroupTagRemovedName}`) must say `DependsOn`, otherwise the literal
  `${...}` is passed. `UntagLogGroupRemoved` depends on `CreateCWLogGroups` in `kf_logs_subscribe_new_only` and on
  `TagLogGroupLater` in `only_cloudtrail_with_loggroup_tags`.
- `only_cloudtrail_with_loggroup_tags` also lists its dummy Lambda under `Lambda.Functions` so the harness keeps invoking it.
- `CloudWatchLogGroups` assertion (`AWSResourceValidation`): `NotSubscribedLogGroups` (list of `Name`, `Arn`, `Type`) passes when
  the connector's filter is absent, and `ExpectedFilterName` makes the subscribed check require that filter name. The filter
  must be named `SumoLGLBDFilter` and point at this stack's destination to count, other filters are ignored.

**Why a twin group:** assertions run once, after the post-requisites, so "not subscribed" alone cannot tell "never
subscribed" from "unsubscribed". `TagKept` has the same setup as `TagRemoved` and is never untagged.

**Not covered here** (see the connector's Node unit tests in `sumologic-aws-lambda/loggroup-lambda-connector/test/`):
matching on one of several tags, case sensitivity, a tag value that contains `=`, an empty `Section7e`, keeping a name-matched
subscription, a log group that already has two other subscription filters, the Lambda forwarder destination (the destination
ARN is not checked for it), and changing `Section7e` on an existing stack (groups that no longer match are not unsubscribed).

---

## SourceQueryFilters by Test Case

| Test Case | CloudtrailSourceQueries | Metrics Queries | CW Logs Queries |
|---|---|---|---|
| `default_param_no_alias_and_csv` | lambda, ALBv2(2015-12-01), ELB(2012-06-01) | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |
| `no_cloudtrail` | — (disabled) | CW: namespace=Lambda,ApplicationELB,ELB | CWLogs: matches lambda |
| `kinesis_firehose_all_sources` | lambda, ALBv2(2015-12-01), ELB(2012-06-01) | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |
| `cw_metrics_lambda_log_forwarder` | lambda, ALBv2(2015-12-01), ELB(2012-06-01) | CW: namespace=Lambda,ApplicationELB,ELB | CWLogs: matches lambda |
| `only_cloudtrail_with_loggroup_tags` | lambda | KF: namespace=Lambda | — |
| `all_existing_buckets` | lambda | — (no metrics source) | — |
| `existing_cloudtrail_alb_source` | — (existing source) | KF: namespace=ApplicationELB,Lambda | — |
| `existing_cloudtrail_elb_source` | — (existing source) | KF: namespace=ELB,EC2,Lambda | — |
| `existing_cloudtrail_bucket` | lambda | CW: namespace=Lambda | — |
| `nothing_to_install` | — | — | — |
| `only_apps_install` | — | — | — |
| `kinesis_firehose_all_sources_no_apps` | lambda, ALBv2(2015-12-01), ELB(2012-06-01) | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | — |
| `remove_on_delete_false` | — | — | — (validates sources PRESERVED after cleanup) |
| `default_param_no_cloudtrail_invalid_mapping_csv` | lambda, ALBv2, ELB | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |
| `default_param_no_cloudtrail_valid_mapping_csv` | lambda, ALBv2, ELB | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |
| `tag_filters_for_cw_metric_source_with_custom_namespaces` | lambda | CW: namespace=Lambda | CWLogs: matches lambda |
| `create_source_existing_bucket_existing_sources` | lambda | CW: namespace=EC2 | CWLogs: matches lambda |
| `no_metrics_source` | lambda | — (no metrics source) | KF: namespace=aws/lambda |
| `alb_new_elb_existing` | — | KF: namespace=ApplicationELB,ELB,EC2 | — |
| `elb_new_alb_existing` | — | KF: namespace=ApplicationELB,ELB,EC2 | — |
| `kf_logs_subscribe_new_only` | — | KF: namespace=EC2,ApplicationELB,ELB | — |
| `alb_auto_enable_existing` | — | KF: namespace=ApplicationELB,Lambda | — |
| `elb_auto_enable_existing` | — | KF: namespace=ELB,Lambda | — |
| `existing_source_with_alb_bucket` | lambda | — (no metrics source) | — |
| `existing_source_with_elb_bucket` | lambda | — (no metrics source) | — |
| `all_existing_source_urls` | — (existing sources updated via SumoLogicUpdateFields) | — (no metrics source) | — |
| `permission_checker` | — (no E2E) | — | — |
| `s3_bucket_retention` | lambda | — (no metrics source) | — |
| `v2_12_to_v3_0_all_sources` | lambda, ALBv2, ELB | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |
| `v2_13_to_v3_0_all_sources` | lambda, ALBv2, ELB | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |
| `v2_14_to_v3_0_all_sources` | lambda, ALBv2, ELB | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |
| `v2_15_to_v3_0_all_sources` | lambda, ALBv2, ELB | KF: namespace=ApplicationELB,ELB,Lambda,EC2 | KF: namespace=aws/lambda |

## Parameter → Assertion Mapping

### Auto-Enable Options

| `Section5a` (ALB) / `Section8a` (ELB) | PreRequisitesInfra | PostRequisitesInfra | LoadBalancers Count |
|---|---|---|---|
| `Both` | Create existing LB | Create new LB | 2 |
| `Existing` | Create existing LB | None | 1 |
| `New` | None | Create new LB | 1 |
| `None` | None | None | 0 (skip assertion) |

### CloudWatch LogGroups (`Section7c`)

| `Section7c` | ExistingLogGroups | NewLogGroups |
|---|---|---|
| `Both` | Yes (PreRequisitesInfra) | Yes (PostRequisitesInfra) |
| `Existing` | Yes (PreRequisitesInfra) | No |
| `New` | No | Yes (PostRequisitesInfra) |
| `None` | No | No (skip assertion) |

### Source Types

| `Section4a` (Metrics) | Source Created | ContentType | SourceQueryFilters Key |
|---|---|---|---|
| `CloudWatch Metrics Source` | `cloudwatch-metrics-<REGION>-<NS>` (Polling) | `AwsCloudWatch` | `CloudWatchMetricsSourceQueries` |
| `Kinesis Firehose Metrics Source` | `cloudwatch-metrics-<REGION>` (HTTP) | `KinesisMetric` | `KinesisFirehoseMetricsSourceQueries` |
| `None` | — | — | Skip |

| `Section7a` (CW Logs) | Source Created | ContentType | SourceQueryFilters Key |
|---|---|---|---|
| `Lambda Log Forwarder` | `cloudwatch-logs-<REGION>` (HTTP) | (empty) | `CloudWatchLogsSourceQueries` |
| `Kinesis Firehose Log Source` | `kinesis-firehose-cloudwatch-logs-<REGION>` (HTTP) | `KinesisLog` | `KinesisFirehoseLogsSourceQueries` |
| `Both` | Both created | Both | Both keys available |
| `None` | — | — | Skip |

### Auto-Subscribe Destination (`Section7c` + `Section7a`)

| `Section7a` | Destination Type | Expected Subscription ARN |
|---|---|---|
| `Kinesis Firehose Log Source` | Kinesis | `KinesisLogsDeliveryStreamARN` from stack output |
| `Lambda Log Forwarder` | Lambda | `CloudWatchLambdaARN` from stack output |

### Conditional Query Rules

**`KinesisFirehoseLogsSourceQueries` namespace filter requires Apps installed**

AWSO Apps install Field Extraction Rules (FERs) that parse CloudWatch log records flowing through Kinesis Firehose and stamp the `namespace` field. When `Section3aInstallObservabilityApps: 'No'`, FERs are absent — `namespace` is not parsed, so any `| where namespace="aws/lambda"` query returns 0 results.

Affected test cases (Apps=No): `kinesis_firehose_all_sources_no_apps`, `only_cloudtrail_with_loggroup_tags`, `kf_logs_subscribe_new_only`, `create_source_existing_bucket_existing_sources`, `alb_auto_enable_existing`, `elb_auto_enable_existing`

**Resolution**: `KinesisFirehoseLogsSourceQueries` namespace filters are omitted from all affected test cases. `SumoSourceExistenceValidation` still confirms the KFLogs source exists.

**`Section4bMetricsNameSpaces` must match deployed infra**

`MetricsSourceQueries` must only validate namespaces where AWS resources exist in the test environment:

| Infrastructure | Namespace |
|---|---|
| `create_alb_infra.yaml` (any Pre/PostReq) | `AWS/ApplicationELB` |
| `create_elb_infra.yaml` (any Pre/PostReq) | `AWS/ELB`, `AWS/EC2` |
| AWSO stack (always deploys Lambda) | `AWS/Lambda` |

CW Metrics Source (`CloudWatch Metrics Source`): `Section4bMetricsNameSpaces` directly controls which namespaces are polled — queries must only use namespaces in Section4b.

KF Metrics Source (`Kinesis Firehose Metrics Source`): standard namespaces always flow through the stream; queries target only namespaces where infra data exists.

---

### CloudTrail (`Section6a`)

| `Section6a` | CloudtrailSourceQueries |
|---|---|
| `Yes` (new source) | lambda, ALBv2, ELB event sources |
| `No` | Skip — no source to query |
| Existing source (`Section6bCloudTrailLogsSourceUrl` set) | Skip — source is pre-created, not by AWSO |

### Apps (`Section3a`)

| `Section3a` | SumoAppInstallationValidation |
|---|---|
| `Yes` | Run |
| `No` | Skip |
