# Deployment-agent working agreements

## Authority

- Treat the administrator's request as the authority boundary. Read-only inspection and initialization do not authorize Azure deployment, tenant writes, device disabling, permission grants, archive reads, deletion, or cleanup.
- Before a mutation, report the selected account, tenant, subscription, cloud, resource group, thresholds, exclusion group, and whether disabling or deletion is enabled.
- Obtain explicit deployment approval and review retained intent before rerunning an existing environment.
- Never enable `deleteEnabled`, reveal recovery material, or delete a tenant group without explicit approval for that action.

## Authentication and secrets

- Never use, initiate, or recommend device-code authentication.
- Use normal cached Azure Developer CLI/Azure CLI sessions and operating-system broker or browser authentication.
- Stop on authentication, tenant, consent, or authorization mismatch. Do not switch accounts, use a token supplied by the user, or weaken a check.
- Never print or persist access tokens, webhook URLs, LAPS passwords, BitLocker recovery keys, or Key Vault secret values.

## Workflow

- For a safe pilot, use the guide's fresh environment. Verify both action flags are false and both attribute slots are zero, then run `scripts/preflight.ps1 -CheckInertPilotParameters`. Obtain approval for the reviewed target, provisioning effects, and effective device-write settings before `azd up`.
- Run `scripts/preflight.ps1` and verify exact groups, permissions, lock, schedule, and safe Automation output.
- Preserve `deleteEnabled=false` until a human recovery drill succeeds.
- Explain exactly what `azd down` removes and preserves, and resolve exact owned IDs before cleanup.

Follow the local [deployment guide](docs/agent-assisted-deployment.md) for initialization and administrator review.

Maintainers can use the shared `azd-maintain` skill from `azd-reference` if installed.
