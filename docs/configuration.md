# Configuration

## Before deploying

A new environment runs candidate discovery on the daily schedule, starting about 15 minutes after deployment. Both lifecycle actions are off and both check-in attribute slots are zero. Optional advanced hunting remains enabled. Intune and Defender machines API heartbeat reads associated with attribute enrichment are off until their respective slots are enabled.

Provisioning deploys Azure resources, publishes and schedules the runbook, creates or reuses the assigned exclusion and recovery groups, and grants managed identity and recovery permissions. These include device-write and archive permissions even in candidate-review mode. Review the selected Azure CLI account, tenant, subscription, target group, notification destination and consent before deployment. Set the exact subscription and location in the selected azd environment before planning. The hooks stop when the selected Azure CLI context or the deployed ARM outputs diverge from the reviewed target. This template uses Azure public cloud endpoints.

`azd down` removes the deployed resource group and ARM-managed resources after the exact delete lock is removed. Key Vault purge protection retains the soft-deleted vault and archive for the configured recovery period. Entra groups, changes to device state and attributes, and downstream actions remain after teardown. Review exact Azure and tenant object IDs and ownership before cleanup.

## Configuration

The default deployment wires these settings into the published runbook:

| Setting | Default | Purpose |
| --- | --- | --- |
| `cleanupScheduleFrequency` | `Day` | Runbook cadence |
| `cleanupScheduleInterval` | `1` | Every N days or hours |
| `cleanupScheduleTimeZone` | `UTC` | Schedule time zone |
| `cleanupScheduleStartTime` | computed | Defaults to 15 minutes after deployment unless overridden |
| `logicAppNotificationsEnabled` | `true` | Deploy the Logic App workflow and let the runbook send summary events to it |
| `logicAppNotificationWorkflowName` | computed | Optional Logic App workflow name override |
| `logicAppNotificationWebhookUrl` | empty | Optional secure downstream webhook URL, such as a Teams workflow trigger URL |
| `logicAppNotifyOnSuccess` | `true` | Send notifications for successful runs |
| `logicAppNotifyOnFailure` | `true` | Send notifications for failed runs |
| `logicAppNotifyOnNoAction` | `false` | Send notifications when no disable/delete candidates are found |
| `deviceDisableAfterDays` | `90` | Disable threshold based on inactivity |
| `deviceDeleteAfterDays` | `120` | Delete threshold for already-disabled devices |
| `disableEnabled` | `false` | Enable device disabling after candidate review |
| `maxDisableCount` | `20` | Abort an enabled disable batch above 20 candidates unless a one-off run supplies the exact count |
| `maxDeleteCount` | `20` | Safety stop for bulk deletion |
| `deleteEnabled` | `false` | **No deletion by default** |
| `exclusionDeviceGroupObjectId` | empty | Optional existing Microsoft Entra security group object ID for devices excluded from disable/delete |
| `exclusionDeviceGroupName` | empty | Optional display name override for the exclusion security group created by post-provision |
| `recoveryGroupObjectId` | empty | Optional existing assigned Microsoft Entra security group object ID for archive recovery operators |
| `recoveryGroupName` | `device-cleanup-recovery` | Name of the new group when no recovery group object ID is supplied |
| `intuneCheckInExtensionAttributeNumber` | `0` | Device extensionAttribute slot for Intune check-in state; set `0` to disable |
| `primaryArchiveUserCollectionEnabled` | `false` | Collect the bounded Intune primary-user relationship only for an archive-producing delete candidate |
| `defenderCheckInExtensionAttributeNumber` | `0` | Device extensionAttribute slot for Defender check-in state from the Defender machines API; set `0` to disable that source |
| `intuneDynamicGroupEnabled` | `true` | Create a group when an Intune slot or an explicit rule is configured |
| `intuneDynamicGroupName` | empty | Optional display name override for the Intune dynamic group |
| `intuneDynamicGroupRule` | empty | Optional membership rule override for the Intune dynamic group |
| `defenderDynamicGroupEnabled` | `true` | Create a group when a Defender slot or an explicit rule is configured |
| `defenderDynamicGroupName` | empty | Optional display name override for the Defender dynamic group |
| `defenderDynamicGroupRule` | empty | Optional membership rule override for the Defender dynamic group |
| `advancedHuntingEnabled` | `true` | Enable optional Microsoft Graph security advanced hunting for supplemental Defender state and heartbeat signals |
| `advancedHuntingLookbackDays` | `30` | Timespan for optional Graph advanced hunting queries; maximum 30 days |
| `secretNamePrefix` | `device-cleanup` | Key Vault secret name prefix |
| `retentionInDays` | `90` | Key Vault soft-delete retention |

The scheduled job never supplies `DisableBatchOverrideCount`. If an authorized operator reviews an above-limit candidate batch and chooses to run it once, start a manual Automation job with `DisableBatchOverrideCount` equal to that run's exact disable candidate count. A mismatch, a stale override on a within-limit run, or a non-positive `maxDisableCount` fails before any disable/delete action. A dry run with `disableEnabled=false` can still report a larger candidate count without using an override.

For environments created before `PRIMARY_ARCHIVE_USER_COLLECTION_ENABLED` was emitted, post-provision and preflight treat the missing value as `false`. Supplying an invalid non-boolean value still fails closed.

Most settings are literals in `infra/main.parameters.json`. For the four device-write settings, use the shipped parameter mappings or supply typed JSON literals. A literal takes precedence, including `false` and `0`. A mapped setting uses only its explicit `DEVICE_CLEANUP_SET_*` input or the inert ARM default. Deployment output variables cannot activate a fresh schedule.

## Exclusion security group

The deployment creates or uses an explicitly identified **assigned Microsoft Entra security group** for devices that must never be disabled or deleted by the runbook.

Default name:

- `<AZURE_ENV_NAME> - Device cleanup exclusions`

Use one of these patterns:

- leave both exclusion settings empty and let post-provision create the default group
- set `exclusionDeviceGroupName` to change the name of the new group
- set `exclusionDeviceGroupObjectId` to the reviewed object ID of an existing group you already manage. Leave the name empty or enter its exact display name

Add excluded devices directly to that group. The runbook reads the group's direct device membership, still updates Intune and Defender extension attributes for excluded devices, and skips those devices during disable/delete candidate selection.

## Review and activate

Use a new environment for candidate review. The optional offline check verifies the shipped first-run mappings or explicit inert literals. It reads the parameter file only. Review the effective plan separately because the check cannot see environment inputs or existing schedules.

```powershell
pwsh -NoProfile -File scripts/preflight.ps1 -CheckInertPilotParameters
```

After provisioning, verify the schedule link has `DisableEnabled=false`, `DeleteEnabled=false`, `IntuneCheckInAttributeNumber=0` and `DefenderCheckInAttributeNumber=0`. Populate the assigned exclusion group with direct device members. Run `scripts/preflight.ps1` and review the safe job output, including the candidate counts, candidate targets, exclusions and available heartbeat sources. Its overrides apply to that single job. Review notification routing separately.

After selecting a fresh azd environment and authenticating azd and Azure CLI as the same operator, set the subscription and ARM location. Run the read-only hook to produce the plan. The first call exits with the approval instruction after printing the plan.

```powershell
azd env set AZURE_SUBSCRIPTION_ID <subscription-id> -e <environment>
azd env set AZURE_LOCATION <arm-location> -e <environment>
azd hooks run preprovision -e <environment>
```

Review the account, tenant, subscription, resource IDs, groups, thresholds, batch limits, lock, and the four write settings. To authorize the exact plan, copy its `plan.approval` value into the selected environment and run provisioning.

```powershell
azd env set DEVICE_CLEANUP_APPROVED_PLAN <plan-approval-value> -e <environment>
azd up -e <environment>
```

A changed target, setting, group, template, or runbook requires a new review. For a fresh deployment with separately approved action or enrichment settings, set the relevant inputs before planning.

| Input | Inert | Explicit activation |
| --- | --- | --- |
| `DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED` | `false` | `true` after candidate and exclusion review |
| `DEVICE_CLEANUP_SET_DEVICE_DELETE_ENABLED` | `false` | `true` only with explicit approval after a successful human recovery drill |
| `DEVICE_CLEANUP_SET_INTUNE_CHECKIN_ATTRIBUTE_NUMBER` | `0` | Reviewed slot from `1` to `15` |
| `DEVICE_CLEANUP_SET_DEFENDER_CHECKIN_ATTRIBUTE_NUMBER` | `0` | Reviewed slot from `1` to `15` |

For a previously created recovery group, specify its exact reviewed object ID and clear the default name or match the existing display name. The hook requires unused names for newly created groups and never adopts a same-name group.

## Existing deployments

The provision hooks support fresh deployments only. They stop before ARM provisioning when they find an existing or partial target or a target with ambiguous ownership. When the exact existing link can be read, the blocked plan reports its ID and pinned settings, including any custom limits, thresholds, and exclusion ID. A missing pin means the effective value is unresolved by link readback. Inspect the exact published runbook in that case. The hooks leave every existing link and its parameters intact.

For activation, deactivation, a change to pinned settings, or partial recovery, use a separately authorized maintenance window. Resolve the exact resource group, Automation account, runbook, schedule, job link, Entra group IDs, and applicable locks. Export the complete linked argument map and establish the published defaults for any missing pins. Exclude other writers, pause scheduling under separate authorization, and allow queued and running jobs to finish before changing anything. Confirm the lock posture and arrange a tested recovery procedure before applying an approved change. Read the link and exact parameters back before resuming. Keep the previous limits and exclusion unless the administrator expressly changes them. Clear any scheduled one-off `DisableBatchOverrideCount` through that separate procedure.

If fresh provisioning partially fails, inspect what ARM and post-provision already created. If link creation returned an uncertain result, read the Azure link collection and reconcile it under that same maintenance procedure. Neither removing a lock nor resetting local azd values makes a rerun safe. Serialize fresh provisioning for a given target and keep other writers out during the operation. Automation does not expose an atomic check-and-replace operation for an existing association.

## CLI evidence

`DEVICE_CLEANUP_PLAN` contains the target, proposed effects, settings and sources, group targets, and both the fingerprint and its scope-bound approval value for a fresh plan. ARM checks the approval scope against the azd principal and deployment target before creating resources. The post-provision hook rederives that plan, reads the named ARM deployment and the live resource IDs, and checks the actual ARM outputs before granting permissions or making updates. Its `DEVICE_CLEANUP_APPLIED` record reports the link ID, action flags, slots, limits, thresholds, and exclusion group from the Automation readback. Preflight also prints the verified link pins as `DEVICE_CLEANUP_SCHEDULE`. The records exclude credentials, callback URLs and archive data.

## Notification destination

The Logic App records run history without an external connector. Provisioning through the reviewed hooks uses this configuration. Configure optional downstream forwarding through a separately approved secret-handling process against the verified workflow. Do not commit a real webhook URL to `infra/main.parameters.json`.

## Automation

Noninteractive deployment requires an already authorized Azure/tenant identity and every required value. It does not bypass permission grants, group ownership checks, the delete lock, or the explicit `deleteEnabled` switch.
