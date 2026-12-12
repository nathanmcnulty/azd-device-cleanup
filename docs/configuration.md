# Configuration

## Default behavior

By default, the solution **does disable stale devices** and **does not delete devices**.

- `disableEnabled=true`
- `deleteEnabled=false`

That means a fresh deployment will start disabling devices that cross the disable threshold, but it **will not archive-and-delete anything** until you explicitly turn deletion on.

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
| `logicAppNotificationWebhookUrl` | empty | Optional secure HTTPS receiver for the version 1.0 notification envelope |
| `logicAppTeamsWebhookUrl` | empty | Optional secure HTTPS Teams Workflow receiver for an Adaptive Card message |
| `logicAppEmailWebhookUrl` | empty | Optional secure HTTPS email workflow receiver; receiver owner chooses recipients/credentials |
| `logicAppNotifyOnSuccess` | `true` | Send notifications for successful runs |
| `logicAppNotifyOnFailure` | `true` | Send notifications for failed runs |
| `logicAppNotifyOnNoAction` | `false` | Send notifications when no disable/delete candidates are found |
| `deviceDisableAfterDays` | `90` | Disable threshold based on inactivity |
| `deviceDeleteAfterDays` | `120` | Delete threshold for already-disabled devices |
| `disableEnabled` | `true` | Default action is to disable stale devices |
| `maxDisableCount` | `20` | Abort an enabled disable batch above 20 candidates unless a one-off run supplies the exact count |
| `maxDeleteCount` | `20` | Safety stop for bulk deletion |
| `deleteEnabled` | `false` | **No deletion by default** |
| `exclusionDeviceGroupObjectId` | empty | Optional existing Microsoft Entra security group object ID for devices excluded from disable/delete |
| `exclusionDeviceGroupName` | empty | Optional display name override for the exclusion security group created by post-provision |
| `recoveryGroupObjectId` | empty | Optional existing assigned Microsoft Entra security group object ID for archive recovery operators |
| `recoveryGroupName` | `device-cleanup-recovery` | Group created or reused when no recovery group object ID is supplied |
| `intuneCheckInExtensionAttributeNumber` | `14` | Device extensionAttribute slot for Intune check-in state; set `0` to disable |
| `primaryArchiveUserCollectionEnabled` | `false` | Collect the bounded Intune primary-user relationship only for an archive-producing delete candidate |
| `defenderCheckInExtensionAttributeNumber` | `15` | Device extensionAttribute slot for Defender check-in state from the Defender machines API; set `0` to disable that source |
| `intuneDynamicGroupEnabled` | `true` | Create or update a dynamic device group for the Intune check-in attribute |
| `intuneDynamicGroupName` | empty | Optional display name override for the Intune dynamic group |
| `intuneDynamicGroupRule` | empty | Optional membership rule override for the Intune dynamic group |
| `defenderDynamicGroupEnabled` | `true` | Create or update a dynamic device group for the Defender check-in attribute |
| `defenderDynamicGroupName` | empty | Optional display name override for the Defender dynamic group |
| `defenderDynamicGroupRule` | empty | Optional membership rule override for the Defender dynamic group |
| `advancedHuntingEnabled` | `true` | Enable optional Microsoft Graph security advanced hunting for supplemental Defender state and heartbeat signals |
| `advancedHuntingLookbackDays` | `30` | Timespan for optional Graph advanced hunting queries; maximum 30 days |
| `secretNamePrefix` | `device-cleanup` | Key Vault secret name prefix |
| `retentionInDays` | `90` | Key Vault soft-delete retention |

The scheduled job never supplies `DisableBatchOverrideCount`. If an authorized operator reviews an above-limit candidate batch and chooses to run it once, start a manual Automation job with `DisableBatchOverrideCount` equal to that run's exact disable candidate count. A mismatch, a stale override on a within-limit run, or a non-positive `maxDisableCount` fails before any disable/delete action. A dry run with `disableEnabled=false` can still report a larger candidate count without using an override.

For environments created before `PRIMARY_ARCHIVE_USER_COLLECTION_ENABLED` was emitted, post-provision and preflight treat the missing value as `false`. Supplying an invalid non-boolean value still fails closed.

> [!NOTE]
> This repository currently supplies these values directly through `infra/main.parameters.json`. Edit that file in the initialized project before `azd up` or a later `azd provision`; an arbitrary `azd env set <parameter-name>` does not override a literal value in that file.

## Exclusion security group

The deployment now creates or reuses one **assigned Microsoft Entra security group** for devices that must never be disabled or deleted by the runbook.

Default name:

- `<AZURE_ENV_NAME> - Device cleanup exclusions`

Use one of these patterns:

- leave both exclusion settings empty and let post-provision create the default group
- set `exclusionDeviceGroupName` to change the created/reused group name
- set `exclusionDeviceGroupObjectId` to point at an existing group you already manage

Add excluded devices directly to that group. The runbook reads the group's direct device membership, still updates Intune and Defender extension attributes for excluded devices, and skips those devices during disable/delete candidate selection.

## Safe pilot

Use a new environment for a first deployment with lifecycle actions and extension-attribute writes disabled. Set these literal values in `infra/main.parameters.json`:

| Parameter | Value |
|---|---|
| `disableEnabled` | `false` |
| `deleteEnabled` | `false` |
| `intuneCheckInExtensionAttributeNumber` | `0` |
| `defenderCheckInExtensionAttributeNumber` | `0` |
| `intuneDynamicGroupEnabled` | `false` |
| `defenderDynamicGroupEnabled` | `false` |

Run the offline check before deploying or scheduling the pilot:

```powershell
pwsh -NoProfile -File scripts/preflight.ps1 -CheckInertPilotParameters
```

The check reads the local parameter file. Preserve those values in the deployment and verify the effective schedule-link parameters before the first scheduled or manual invocation. Expect `DisableEnabled=false`, `DeleteEnabled=false`, `IntuneCheckInAttributeNumber=0`, and `DefenderCheckInAttributeNumber=0`. Existing schedule links can retain their original parameters. Use a new link for a new pilot and schedule its first occurrence after verification.

Populate and verify the exclusion group, run `scripts/preflight.ps1`, and inspect the safe job. Its explicit inert job parameters apply to that one invocation. Review notification settings separately. Enable device disabling only after reviewing the selected scope. Keep deletion disabled until the recovery drill succeeds. A later attribute-only deployment can leave both lifecycle actions off and explicitly configure reviewed slots.

## Notification destination

The Logic App records run history without an external connector. Configure only selected secure HTTPS routes through an approved secret-handling deployment process. Do not commit real URLs to `infra/main.parameters.json`. See [notification formats and receiver migration](notifications.md) for the bounded envelope, independent optional Teams/email routes and delivery proof limits.

## Automation

Noninteractive deployment requires an already authorized Azure/tenant identity and every required value. It does not bypass permission grants, group ownership checks, the delete lock, or the explicit `deleteEnabled` switch.
