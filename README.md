# azd-device-cleanup

Deploy a heartbeat-aware Microsoft Entra device cleanup workflow with Azure Developer CLI.

This template helps an administrator:

1. Identify stale devices from the newest available Entra, Intune, Defender for Endpoint, or advanced-hunting heartbeat.
2. Disable stale Entra devices and protect explicitly excluded devices.
3. Optionally archive LAPS, BitLocker, device, and heartbeat evidence to Azure Key Vault before deleting an already-disabled device.
4. Review cleanup results in Azure Automation and an optional downstream notification workflow.

> [!WARNING]
> A fresh environment schedules candidate discovery with both lifecycle actions off and both check-in attribute slots set to zero. Provisioning still grants workload permissions and creates or reuses tenant groups. Review [configuration and retained teardown effects](docs/configuration.md#before-deploying) before running `azd up`.

## Quickstart

### Before you begin

Install:

- [Azure Developer CLI](https://learn.microsoft.com/azure/developer/azure-developer-cli/install-azd)
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli)
- PowerShell 7.6 or later

Use an Azure deployment operator who can deploy the resources and create Azure role assignments, and a feature operator who can create or update the configured Entra groups. Some environments already have the required Microsoft Graph permissions consented. If Graph consent has not been completed previously, the deployment may require a **Global Administrator or Privileged Role Administrator**. Defender for Endpoint follows its own consent path. Review [identity and authentication](docs/identity-and-authentication.md) for the exact permissions and role boundaries before production deployment.

The hooks reuse the selected Azure CLI session and its normal operating-system broker or browser authentication. Device-code authentication is not required or supported by this deployment guidance.

### Deploy

```powershell
azd init -t nathanmcnulty/azd-device-cleanup
```

Review the selected Azure CLI account, subscription and tenant. Generate and approve the [deployment preview](docs/configuration.md#review-and-activate) before running `azd up`. Verify the schedule and review candidates before authorizing any later [activation or schedule changes](docs/configuration.md#existing-deployments).

## What gets deployed

```mermaid
flowchart LR
  Admin[Administrator] --> azd[azd up]
  azd --> Automation[Azure Automation<br/>PowerShell 7.6 runbook]
  azd --> Vault[Azure Key Vault]
  azd --> Groups[Entra exclusion, recovery,<br/>and dynamic device groups]
  Automation --> Graph[Microsoft Graph]
  Automation --> Defender[Defender for Endpoint]
  Automation --> Vault
  Automation --> Logic[Logic App run summary]
  Logic --> Webhook[Optional downstream webhook]
```

The Automation Account uses a system-assigned managed identity. It evaluates the newest available heartbeat, writes derived Intune and Defender state to configurable device extension attributes, and disables qualifying devices. When deletion is explicitly enabled, it archives recovery evidence before deleting the Entra device.

The archive contains privileged recovery material. A separate version-bound metadata index supports exact recovery and optional primary-user lookup without putting a UPN in Key Vault tags. Primary-user collection is disabled by default. Human recovery access is assigned through the configured recovery group, not directly to the deploying user. See [architecture](docs/architecture.md) and [archive and recovery](docs/archive-and-recovery.md).

## Important choices

| Choice | Default | Administrator impact |
| --- | --- | --- |
| Disable stale devices | Off, with a 90-day inactivity threshold | Review candidates and explicitly enable disabling |
| Delete already-disabled devices | Disabled | Must be enabled explicitly; threshold is 120 inactive days |
| Exclusion group | Created or reused | Direct device members are never disabled or deleted |
| Intune and Defender enrichment | Both slots set to zero | Select reviewed slots to enable device attribute writes |
| Advanced hunting | Enabled, 30-day lookback | Adds supplemental heartbeat evidence when licensed |
| Notifications | Logic App enabled | Run history is retained; downstream webhook is optional |
| Resource-group lock | Enabled | Must be removed explicitly before `azd down` |

All inputs and supported combinations are in [configuration](docs/configuration.md).

## Verify the deployment

Run the preflight validator from the initialized project:

```powershell
.\scripts\preflight.ps1
```

The deployment validator uses Az.Automation 1.13.0 or later for Azure Automation readback and installs a compatible version if needed.

The validator checks workload permissions, Key Vault RBAC and purge protection, groups and membership rules, the published runbook and schedule, the resource-group lock, the Logic App, and a safe Automation job with both disable and delete actions turned off.

Then:

1. Add every protected device to the assigned exclusion group before the production schedule runs.
2. Review the safe preflight job output and the latest Logic App run.
3. Confirm the Automation Account managed identity has only the documented application permissions.
4. Keep `deleteEnabled=false` until a non-critical device passes the documented recovery drill.

Do not consider deletion ready until recovery operators can locate one archive without revealing its secret, reveal only the intended record, and validate the LAPS or BitLocker recovery procedure.

## Documentation

| Guide | Use it for |
| --- | --- |
| [Identity and authentication](docs/identity-and-authentication.md) | Administrator authority, workload permissions, RBAC, authentication, and secret boundaries |
| [Configuration](docs/configuration.md) | Complete defaults, thresholds, groups, enrichment, notifications, and pilot settings |
| [Architecture](docs/architecture.md) | Components, device lifecycle, heartbeat selection, dynamic groups, and trust boundaries |
| [Archive and recovery](docs/archive-and-recovery.md) | Archive schema, lookup commands, recovery material, and the recovery drill |
| [Operations](docs/operations.md) | Verification, reruns, notifications, troubleshooting, and precise cleanup |
| [Agent-assisted deployment](docs/agent-assisted-deployment.md) | Safely deploying while working with an agent |
| [Development](docs/development.md) | Contributor validation, Bicep generation, and publication checks |

## Cleanup

The resource group has a `CanNotDelete` lock. Remove that exact lock, then remove the Azure deployment:

```powershell
$resourceGroup = azd env get-value AZURE_RESOURCE_GROUP
az lock delete --name resource-group-delete-lock --resource-group $resourceGroup
azd down --purge --force
```

This removes the Automation Account, schedule, Logic App, managed identity, and other ARM-managed resources. Key Vault purge protection prevents immediate permanent purge; the soft-deleted vault and archived secrets remain recoverable for the configured retention period.

`azd down` does **not** re-enable or recreate devices, clear device extension attributes, delete the exclusion/recovery/dynamic groups created or reused by post-provisioning, or reverse downstream actions. Review exact group ownership before manual tenant cleanup. See [operations](docs/operations.md#cleanup).

## Security

This workflow can disable devices, read LAPS and BitLocker recovery material, and optionally delete Entra device objects. Keep deletion disabled until the exclusion and recovery processes are proven, restrict recovery-group membership, and treat archive reads as privileged actions.

## Local template upgrades

From the initialized project's root, use the helper from a separate trusted
Git checkout of the approved target. The checkout must have both version tags.
Use versions that match the installed source and approved target.

```powershell
../upstream/scripts/Update-Solution.ps1 -Source ../upstream -From v0.1.0 -To v0.1.1
```

Review the preview and migration notes before repeating with `-Apply`.
The helper updates project source and preserves `.azure/`, local reports,
and GitHub workflows. Follow [Archive and recovery](docs/archive-and-recovery.md) before
any deployment or recovery operation. An installation without a verified
source tag needs manual review.

The existing source-attestation run uploads a separate verified
`azd-solution-update.json` artifact when an annotated stable tag matches
`azure.yaml` and contains release notes. Put migration and impact notes in the approved tag annotation. Review the notice
and its provenance before attaching it to a GitHub Release for that same tag.
