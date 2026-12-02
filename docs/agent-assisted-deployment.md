# Agent-assisted deployment

An agent can inspect prerequisites, initialize the template, explain configuration, and run tenant-independent validation. The administrator remains responsible for the selected account, tenant, subscription, exclusion scope, workload permission grants, device-state changes, and cleanup.

## Safe workflow

1. Ask the agent to inspect the repository and summarize the default behavior. Confirm it identifies that a fresh environment defaults both action flags to false and both attribute slots to zero.
2. Confirm the selected Azure CLI account, tenant, subscription, and cloud.
3. For an inert pilot, have the agent initialize the template without deploying:

   ```powershell
   azd init -t nathanmcnulty/azd-device-cleanup
   ```

4. Use a new environment. Review the first-run defaults and run the offline parameter check before authorizing deployment. [Exact settings and command](configuration.md#review-and-activate)
5. Run the planning hook and review the exact ARM target, exclusion and recovery groups, extension-attribute slots, thresholds, notification destination, and cleanup behavior. [Plan command and scope-bound approval](configuration.md#review-and-activate)
6. Explicitly authorize `azd up` before the agent runs it. Have a **Global Administrator or Privileged Role Administrator** complete or pre-stage Microsoft Graph app-role consent, then complete normal browser or operating-system authentication for the deployment operator yourself.
7. Verify the four effective action and slot values on the new schedule link before its first occurrence. Populate the exclusion group, then run `scripts/preflight.ps1` and review the safe job and authoritative portal state.
8. Authorize enabling device disabling separately and follow the [existing-schedule procedure](configuration.md#existing-deployments). Do not enable deletion until a human recovery drill succeeds.
9. Before cleanup, require the agent to resolve the exact lock, resource group, and created-versus-reused tenant objects.

## Authority boundaries

Permission to inspect or initialize does not authorize deployment. Permission to deploy does not authorize enabling deletion, revealing recovery material, deleting tenant groups, purging a vault, or changing another environment. An agent must never print a token, webhook, LAPS password, BitLocker recovery key, or archived secret.
