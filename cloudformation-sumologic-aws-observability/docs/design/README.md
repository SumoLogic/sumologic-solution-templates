# Design documents

| Document | Describes |
|---|---|
| [AWSO-StaticOutboundIP-Design.md](AWSO-StaticOutboundIP-Design.md) | Static outbound IP (NAT gateway with Elastic IP) so AWSO works with the Sumo Logic API allowlist: network template, SSM handoff, StackSet flow and the CSV populate script |
| [DESIGN.md](DESIGN.md) | AWSO CloudFormation stack design (v3.0.0) |
| [STACK_FLOW.md](STACK_FLOW.md) | AWSO stack execution flow for each deployment scenario |
| [AWSO-v3-StackMigrationScriptDesign.md](AWSO-v3-StackMigrationScriptDesign.md) | Design of `scripts/MigrateAWSOStackToV3.sh`: v2.x to v3.1.0 for one stack, v2.x is deleted first |
| [AWSO-v3-StackSetMigrationScriptDesign.md](AWSO-v3-StackSetMigrationScriptDesign.md) | Design of `scripts/MigrateAWSOStackSetToV3.sh`: v2.x to v3.1.0 for a StackSet, the v2.x instances are deleted first |
| [AWSO-v3-StackMigrationZeroLossScriptDesign.md](AWSO-v3-StackMigrationZeroLossScriptDesign.md) | Design of `scripts/MigrateAWSOStackToV3ZeroLoss.sh`: v2.x to v3.1.0 for one stack with near-zero data loss (v3 is deployed next to v2.x, v2.x is deleted last), plus the shared design background |
| [AWSO-v3-StackSetMigrationZeroLossScriptDesign.md](AWSO-v3-StackSetMigrationZeroLossScriptDesign.md) | Design of `scripts/MigrateAWSOStackSetToV3ZeroLoss.sh`: the same for a StackSet, one account/region instance at a time, into a new v3.1.0 StackSet |
