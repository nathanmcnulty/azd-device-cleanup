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
| `logicAppNotificationWebhookUrl` | empty | Optional secure HTTPS receiver for the version 1.0 notification envelope |
| `logicAppTeamsWebhookUrl` | empty | Optional secure HTTPS Teams Workflow receiver for an Adaptive Card message |
| `logicAppEmailWebhookUrl` | empty | Optional secure HTTPS email workflow receiver; receiver owner chooses recipients/credentials |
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
| `intuneDynamicGroupEnabled` | `false` | Create a group when an Intune slot or an explicit rule is configured |
| `intuneDynamicGroupName` | empty | Optional display name override for the Intune dynamic group |
| `intuneDynamicGroupRule` | empty | Optional membership rule override for the Intune dynamic group |
| `defenderDynamicGroupEnabled` | `false` | Create a group when a Defender slot or an explicit rule is configured |
| `defenderDynamicGroupName` | empty | Optional display name override for the Defender dynamic group |
| `defenderDynamicGroupRule` | empty | Optional membership rule override for the Defender dynamic group |
| `advancedHuntingEnabled` | `true` | Enable optional Microsoft Graph security advanced hunting for supplemental Defender state and heartbeat signals |
| `advancedHuntingLookbackDays` | `30` | Timespan for optional Graph advanced hunting queries; maximum 30 days |
| `secretNamePrefix` | `device-cleanup` | Key Vault secret name prefix |
| `retentionInDays` | `90` | Key Vault soft-delete retention |

The scheduled job never supplies `DisableBatchOverrideCount`. If an authorized operator reviews an above-limit candidate batch and chooses to run it once, start a manual Automation job with `DisableBatchOverrideCount` equal to that run's exact disable candidate count. A mismatch, a stale override on a within-limit run, or a non-positive `maxDisableCount` fails before any disable/delete action. A dry run with `disableEnabled=false` can still report a larger candidate count without using an override.

The four device-write settings are typed JSON literals. A new or unlinked inert installation requires `false` for both flags and `0` for both slots. Both dynamic-group switches must be false and both custom rules empty. The hooks reject explicit write requests for an unlinked installation, including old `DEVICE_CLEANUP_SET_*` inputs. Saved azd outputs have no effect on those inputs.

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

For a new environment, check the typed inert parameters locally.

```powershell
pwsh -NoProfile -File scripts/preflight.ps1 -CheckInertPilotParameters
```

Use the same cached azd and Azure CLI operator in the exact subscription and tenant. Set the subscription and location in the azd environment before the read-only preview. The preview command exits with approval instructions when the review reference is absent or has changed.

```powershell
azd env set AZURE_SUBSCRIPTION_ID <subscription-id> -e <environment>
azd env set AZURE_LOCATION <arm-location> -e <environment>
azd hooks run preprovision -e <environment>
```

Review the account, tenant, subscription, resource IDs, permissions, thresholds, caps, cadence, and exclusion and recovery groups in `DEVICE_CLEANUP_PREVIEW`. After explicit authorization, set its `reviewReference` and run the ordinary azd workflow without changing the target or disabling hooks.

```powershell
azd env set DEVICE_CLEANUP_APPROVED_PLAN <review-reference> -e <environment>
azd up -e <environment>
```

`azd provision -e <environment>` uses the same hooks. Repeat the preview when the reviewed evidence changes. A review reference identifies the observed settings and scope. Authorization comes from the administrator and the authenticated Azure and tenant roles.

After the first deployment, verify the exact link pins both action flags false and both attribute slots zero. Add direct device members to the exclusion group and run `scripts/preflight.ps1`. Review the safe job output, candidate counts, exclusions and heartbeat sources. The preflight job supplies its own inert overrides.

To reuse an assigned Entra group across environments, configure its reviewed object ID and match its display name or clear the name. Repair can also reuse a unique, verifiably owned same-name group for the selected environment.

## Existing deployments

Use the same preview and `azd up` or `azd provision` sequence. Retain the existing environment, location, resource group, runbook and schedule settings. The hook identifies legacy resource names from the exact owned group and checks the live managed identity. Specify retained custom names and group settings when discovery is ambiguous. ARM skips existing assets, including the schedule, preserving its cadence and enabled state.

For an exact existing association, the hooks inspect the full paginated collection and compare the selected link with a read by ID. Pins, omitted arguments and the worker setting stay on that link. The hook derives omitted arguments from literal defaults in the exact published runbook and preserves those defaults. It leaves an already-matching published version in place. An unrecognized runbook revision, independent draft, competing association or any scheduled `DisableBatchOverrideCount` requires operator inspection. Existing conditional grants and groups are preserved. The hook ensures missing roles required by the effective schedule. Set retained dynamic-group options explicitly to repair a missing conditional group.

When linked notifications are enabled, the hooks compare the effective callback with the exact workflow's current callback in memory. A mismatch or an unavailable callback requires controlled maintenance before proceeding. The preview reports the verification status without exposing the signed URL.

An interrupted inert installation can be rerun after a new preview. The resource group carries an inert-installation marker established when ARM creates it. The hooks verify ownership, live identity, any available runbook defaults, and the absence of a conflicting association. They reuse verified groups and grants and complete the remaining steps. Link creation uses one target-derived ID. After an uncertain PUT, the hook reads that ID and checks the paginated collection for competitors. If the state remains uncertain, inspect the exact ID, refresh the preview and resolve the uncertainty before retrying. A missing legacy link without retained inert evidence requires separate authorization and the prior link, pins, published defaults and cadence to restore active behavior. Treat a missing marker as missing evidence.

If an interrupted installation has a draft, it must exactly match the runbook rendered from the current reviewed settings, verified exclusion group, and current callback when enabled. The hook can publish a matching draft directly. Resolve any divergent draft in controlled maintenance before resuming deployment.

Use one writer per target across azd, the portal, CI and API clients. Reads before and after a mutation reduce the race window. ARM and Automation do not provide a transaction spanning inventory, publication and association creation. A competing writer can still change state between the last check and the write.

### Controlled schedule maintenance

Use a separately authorized window for activation, deactivation, pin or default changes, cadence changes, or active-link restoration.

1. Record the exact environment, Azure resource IDs, Automation schedule and link, every pin and omission, effective published defaults, worker, cadence, groups, assignments and locks. Keep any secret-bearing material out of logs and review records. Obtain specific approval for device writes. Keep deletion off until a human recovery drill succeeds.
2. Pause the schedule and prevent other writers and manual starts. Drain queued and running jobs. Record the prior enablement state for restoration.
3. Before enabling lifecycle actions or attribute writes, retire the resource group's `device-cleanup-inert-install` marker so a future missing association requires active recovery evidence. Apply only the approved settings. Never place a one-off batch override on the schedule. If a separately authorized change requires lock removal, resolve the exact lock and restore it before resuming.
4. Read back the exact association, pins and omissions, resulting defaults, exclusions, thresholds, caps, cadence, grants and lock. Run an inert validation job. Resume only after these checks. On a failed change, keep the schedule paused while restoring the recorded configuration and validating it.

## CLI evidence

Both hook wrappers emit the same schema-versioned `DEVICE_CLEANUP_PREVIEW` and warning. The preview reports the target, effective settings and their sources, published defaults, group targets, planned permissions, lock and cadence. After ARM, the hook rereads the named successful deployment, checks actual outputs against the requested ARM inputs and inspects live resources before making further changes. Preflight reports the effective link values as `DEVICE_CLEANUP_SCHEDULE`. These records exclude credentials, webhook URLs and archive data.

## Notification destination

The Logic App records run history without an external connector. Configure only selected secure HTTPS routes through an approved secret-handling deployment process. Do not commit real URLs to `infra/main.parameters.json`. See [notification formats and receiver migration](notifications.md) for the bounded envelope, independent optional Teams/email routes and delivery proof limits. Leave destination parameters empty in the reviewed hooks. A new or existing destination is configured separately on the verified workflow. The hooks preserve an existing Logic App workflow and its configured routes. The preview’s downstream forwarding flag describes the generic envelope route. Verify Teams and email destination configuration separately.

## Automation

Noninteractive deployment requires an already authorized Azure/tenant identity and every required value. It does not bypass permission grants, group ownership checks, the delete lock, or the explicit `deleteEnabled` switch.
