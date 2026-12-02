# Configuration

## Before deploying

A new environment runs candidate discovery on the daily schedule, starting about 15 minutes after deployment. Both lifecycle actions are off and both check-in attribute slots are zero. Optional advanced hunting remains enabled. Intune and Defender machines API heartbeat reads associated with attribute enrichment are off until their respective slots are enabled.

Provisioning deploys Azure resources, publishes and schedules the runbook, creates or reuses the assigned exclusion and recovery groups, and grants managed identity and recovery permissions. These include device-write and archive permissions even in candidate-review mode. Review the selected Azure CLI account, tenant, subscription, target group, notification destination and consent before deployment. The hook binds an unset azd subscription to the selected Azure CLI subscription and stops on a mismatch. This template uses Azure public cloud endpoints.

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
| `recoveryGroupName` | `device-cleanup-recovery` | Group created or reused when no recovery group object ID is supplied |
| `intuneCheckInExtensionAttributeNumber` | `0` | Device extensionAttribute slot for Intune check-in state; set `0` to disable |
| `primaryArchiveUserCollectionEnabled` | `false` | Collect the bounded Intune primary-user relationship only for an archive-producing delete candidate |
| `defenderCheckInExtensionAttributeNumber` | `0` | Device extensionAttribute slot for Defender check-in state from the Defender machines API; set `0` to disable that source |
| `intuneDynamicGroupEnabled` | `true` | Create or update a group when an Intune slot or an explicit rule is configured |
| `intuneDynamicGroupName` | empty | Optional display name override for the Intune dynamic group |
| `intuneDynamicGroupRule` | empty | Optional membership rule override for the Intune dynamic group |
| `defenderDynamicGroupEnabled` | `true` | Create or update a group when a Defender slot or an explicit rule is configured |
| `defenderDynamicGroupName` | empty | Optional display name override for the Defender dynamic group |
| `defenderDynamicGroupRule` | empty | Optional membership rule override for the Defender dynamic group |
| `advancedHuntingEnabled` | `true` | Enable optional Microsoft Graph security advanced hunting for supplemental Defender state and heartbeat signals |
| `advancedHuntingLookbackDays` | `30` | Timespan for optional Graph advanced hunting queries; maximum 30 days |
| `secretNamePrefix` | `device-cleanup` | Key Vault secret name prefix |
| `retentionInDays` | `90` | Key Vault soft-delete retention |

The scheduled job never supplies `DisableBatchOverrideCount`. If an authorized operator reviews an above-limit candidate batch and chooses to run it once, start a manual Automation job with `DisableBatchOverrideCount` equal to that run's exact disable candidate count. A mismatch, a stale override on a within-limit run, or a non-positive `maxDisableCount` fails before any disable/delete action. A dry run with `disableEnabled=false` can still report a larger candidate count without using an override.

For environments created before `PRIMARY_ARCHIVE_USER_COLLECTION_ENABLED` was emitted, post-provision and preflight treat the missing value as `false`. Supplying an invalid non-boolean value still fails closed.

Most settings are literals in `infra/main.parameters.json`. For the four device-write settings, use the shipped parameter mappings or supply typed JSON literals. A literal takes precedence, including `false` and `0`.

## Exclusion security group

The deployment now creates or reuses one **assigned Microsoft Entra security group** for devices that must never be disabled or deleted by the runbook.

Default name:

- `<AZURE_ENV_NAME> - Device cleanup exclusions`

Use one of these patterns:

- leave both exclusion settings empty and let post-provision create the default group
- set `exclusionDeviceGroupName` to change the created/reused group name
- set `exclusionDeviceGroupObjectId` to point at an existing group you already manage

Add excluded devices directly to that group. The runbook reads the group's direct device membership, still updates Intune and Defender extension attributes for excluded devices, and skips those devices during disable/delete candidate selection.

## Review and activate

Use a new environment for candidate review. The optional offline check verifies the shipped first-run mappings or explicit inert literals. It reads the parameter file only. Review the effective plan separately because the check cannot see environment inputs or existing schedules.

```powershell
pwsh -NoProfile -File scripts/preflight.ps1 -CheckInertPilotParameters
```

After provisioning, verify the schedule link has `DisableEnabled=false`, `DeleteEnabled=false`, `IntuneCheckInAttributeNumber=0` and `DefenderCheckInAttributeNumber=0`. Populate the assigned exclusion group with direct device members. Run `scripts/preflight.ps1` and review the safe job output, including the candidate counts, candidate targets, exclusions and available heartbeat sources. Its overrides apply to that single job. Review notification routing separately.

With the shipped mappings, set the relevant value in the **selected** azd environment and run `azd provision` after reviewing the target and approving the change. For example, to enable disabling only after reviewing candidates and exclusions:

```powershell
azd env set DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED true
azd provision
```

| Input | Explicit off | Activation |
| --- | --- | --- |
| `DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED` | `false` | `true` after candidate and exclusion review |
| `DEVICE_CLEANUP_SET_DEVICE_DELETE_ENABLED` | `false` | `true` only with explicit approval after a successful human recovery drill |
| `DEVICE_CLEANUP_SET_INTUNE_CHECKIN_ATTRIBUTE_NUMBER` | `0` | Reviewed slot from `1` to `15` |
| `DEVICE_CLEANUP_SET_DEFENDER_CHECKIN_ATTRIBUTE_NUMBER` | `0` | Reviewed slot from `1` to `15` |

Keep explicit off values when turning a feature off. Removing an override requests preservation of the current scheduled intent on the next rerun. Use the applied record and Automation portal to verify the final schedule link. Existing device changes and previously created groups remain after switching off.

## Existing deployments

With no explicit override, the pre-provision hook uses the parameters pinned to the exact existing schedule link before falling back to saved deployment outputs. Thus a legacy environment can retain its scheduled intent even with no saved local values. An unchanged link is retained. If the four write settings change, post-provision replaces the link and keeps its other pinned parameters. The Azure resource-group `CanNotDelete` lock can block unlinking. Plan a maintenance window and arrange authorized removal of the exact owned lock before retrying a link change. The post-provision hook restores the configured lock on success. Allow already queued or running jobs to finish before treating an off change as effective.

If the hook reports `DEVICE_CLEANUP_LEGACY_INTENT_UNKNOWN`, verify the exact Automation account, runbook, schedule and link. Inspect the published runbook defaults and any linked overrides. Restore reviewed saved output values with `azd env refresh` where applicable, or supply every unresolved setting explicitly using the table above or a typed literal. Resolve multiple or unexpected links before retrying. If replacement fails after unlinking, the schedule can be left without a link. Restore any reviewed custom schedule parameters before resuming, re-run provisioning and verify the new link.

## CLI evidence

`DEVICE_CLEANUP_PLAN` contains versioned JSON with the target, effective write settings and their sources, thresholds, batch limits, configured exclusion, existing-link indicator and warning codes. Run `azd hooks run preprovision -e <environment>` to see the plan before provisioning. This reads Azure and saves the resolved values to the selected local azd environment. A blocked intent record contains the scope and recovery error. `DEVICE_CLEANUP_APPLIED` contains the resolved exclusion-group ID, target, write settings and whether the link was created, kept or replaced. The applied record follows a readback of the effective linked settings. For candidate counts and job completion, use preflight and Automation. The records exclude credentials, callback URLs and archive data.

## Notification destination

The Logic App records run history without an external connector. To forward the normalized summary, set the sensitive `logicAppNotificationWebhookUrl` Bicep parameter through an approved secret-handling deployment process. Do not commit a real webhook URL to `infra/main.parameters.json`.

## Automation

Noninteractive deployment requires an already authorized Azure/tenant identity and every required value. It does not bypass permission grants, group ownership checks, the delete lock, or the explicit `deleteEnabled` switch.
