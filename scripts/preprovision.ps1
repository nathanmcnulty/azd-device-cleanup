$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'DeploymentIntent.ps1')

$environmentName = $env:AZURE_ENV_NAME
if (-not $environmentName) { throw 'Select an azd environment before provisioning.' }
$environmentValues = @{}
foreach ($setting in $DeviceCleanupSettings.Values) {
  foreach ($key in @($setting.key, "DEVICE_CLEANUP_SET_$($setting.key)")) {
    $value = [Environment]::GetEnvironmentVariable($key)
    if ($null -ne $value) { $environmentValues[$key] = $value }
  }
}
$parameters = (Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../infra/main.parameters.json') | ConvertFrom-Json -AsHashtable).parameters
if ($parameters -isnot [System.Collections.IDictionary]) { throw 'Expected a parameter map in infra/main.parameters.json.' }

$account = Invoke-DeviceCleanupAzureRead -Arguments @('account', 'show')
$cloud = Invoke-DeviceCleanupAzureRead -Arguments @('cloud', 'show')
if (-not $account.id -or -not $account.tenantId -or $account.environmentName -ne $cloud.name -or $cloud.name -ne 'AzureCloud' -or
    ($env:AZURE_SUBSCRIPTION_ID -and $env:AZURE_SUBSCRIPTION_ID -ne $account.id) -or
    ($env:AZURE_TENANT_ID -and $env:AZURE_TENANT_ID -ne $account.tenantId)) {
  throw 'The selected Azure CLI account, subscription, tenant or cloud does not match this deployment. Verify the azd and Azure CLI contexts before retrying. This template uses Azure public endpoints.'
}

function Get-LiteralTargetParameter {
  param($Name, $Default, $SavedValue)
  $value = $parameters[$Name].value
  if ([string]::IsNullOrEmpty($value)) { $value = $Default }
  if ($value -isnot [string] -or $value -match '\$\{' -or ($SavedValue -and $value -and $value -ne $SavedValue)) {
    throw "Cannot verify the target for '$Name'. Set the exact reviewed name as a literal in infra/main.parameters.json and verify the selected azd environment."
  }
  return $value
}

$groupName = Get-LiteralTargetParameter -Name resourceGroupName -Default "rg-$environmentName" -SavedValue $env:AZURE_RESOURCE_GROUP
$runbookName = Get-LiteralTargetParameter -Name automationRunbookName -Default 'DeviceCleanup' -SavedValue $env:AUTOMATION_RUNBOOK_NAME
$scheduleName = Get-LiteralTargetParameter -Name automationScheduleName -Default 'device-cleanup-daily' -SavedValue $env:AUTOMATION_SCHEDULE_NAME
$accountMapping = '${DEVICE_CLEANUP_EXISTING_AUTOMATION_ACCOUNT}'
$accountName = if ($parameters.automationAccountName.value -cne $accountMapping) {
  Get-LiteralTargetParameter -Name automationAccountName -Default '' -SavedValue $env:AUTOMATION_ACCOUNT_NAME
}
$groupExists = Invoke-DeviceCleanupAzureRead -Arguments @('group', 'exists', '--name', $groupName, '--subscription', $account.id)
if ($groupExists -isnot [bool]) { throw 'Could not verify whether the target resource group exists.' }
$link = $null
if ($groupExists) {
  $group = Invoke-DeviceCleanupAzureRead -Arguments @('group', 'show', '--name', $groupName, '--subscription', $account.id)
  if ($group.tags.'azd-env-name' -ne $environmentName -or $group.tags.purpose -ne 'device-cleanup') {
    throw 'The target resource group is not tagged for this Device Cleanup environment. Review resource ownership before retrying.'
  }
  if ($env:AZURE_LOCATION -and $group.location -ne $env:AZURE_LOCATION) {
    throw 'The selected azd location differs from the existing resource group location. Verify the existing deployment target before retrying.'
  }
  $allAccounts = Invoke-DeviceCleanupAzureRead -Arguments @('resource', 'list', '--resource-group', $groupName, '--subscription', $account.id, '--resource-type', 'Microsoft.Automation/automationAccounts')
  if ($allAccounts -isnot [array]) { throw 'Could not verify the Automation accounts in the target group.' }
  $taggedAccounts = @($allAccounts | Where-Object { $_.tags.'azd-env-name' -eq $environmentName -and $_.tags.purpose -eq 'device-cleanup' })
  $accounts = if ($accountName) { @($taggedAccounts | Where-Object name -EQ $accountName) } else { $taggedAccounts }
  $accounts = @($accounts | Where-Object { $_ })
  $unownedTarget = $accountName -and ($allAccounts.name -contains $accountName)
  if ($accountName -and $accounts.Count -eq 0 -and ($taggedAccounts.Count -gt 0 -or $unownedTarget)) {
    throw 'The configured Automation account does not match the existing Device Cleanup account.'
  }
  if ($accounts.Count -gt 1 -or ($accounts.Count -eq 1 -and $env:AUTOMATION_ACCOUNT_NAME -and $accounts[0].name -ne $env:AUTOMATION_ACCOUNT_NAME)) {
    throw 'Unable to identify the exact existing Automation account. Review its name and ownership before retrying.'
  }
  if ($accounts.Count -eq 1) {
    if (-not $accountName -and $parameters.automationAccountName.value -cne $accountMapping) {
      throw 'Restore the automationAccountName template mapping or set the exact existing Automation account name as a literal before retrying.'
    }
    $accountName = $accounts[0].name
    $link = Get-DeviceCleanupScheduleLink $accounts[0].id $cloud.endpoints.resourceManager $runbookName $scheduleName
  }
}

if (-not $accountName -and $env:DEVICE_CLEANUP_EXISTING_AUTOMATION_ACCOUNT) {
  throw 'The saved Automation account no longer exists. Confirm the target and clear DEVICE_CLEANUP_EXISTING_AUTOMATION_ACCOUNT before retrying.'
}

try {
  $intent = Resolve-DeviceCleanupIntent $parameters $environmentValues $link.properties.parameters ($groupExists -or [bool] $env:AUTOMATION_ACCOUNT_NAME)
}
catch {
  Write-Output ('DEVICE_CLEANUP_PLAN ' + (@{ schemaVersion = 1; status = 'blocked'; environment = $environmentName; subscriptionId = $account.id; tenantId = $account.tenantId; resourceGroup = $groupName; message = $_.Exception.Message } | ConvertTo-Json -Compress))
  throw
}

$plan = [ordered]@{
  schemaVersion = 1
  status = 'planned'
  environment = $environmentName
  account = $account.user.name
  tenantId = $account.tenantId
  subscriptionId = $account.id
  cloud = $cloud.name
  resourceGroup = $groupName
  automationAccount = $accountName
  runbook = $runbookName
  schedule = $scheduleName
  existingScheduleLink = [bool] $link
  maxDisableCount = [int] ($link.properties.parameters.MaxDisableCount ?? $parameters.maxDisableCount.value ?? 20)
  maxDeleteCount = [int] ($link.properties.parameters.MaxDeleteCount ?? $parameters.maxDeleteCount.value ?? 20)
  disableAfterDays = [int] ($link.properties.parameters.DisableAfterDays ?? $parameters.deviceDisableAfterDays.value ?? 90)
  deleteAfterDays = [int] ($link.properties.parameters.DeleteAfterDays ?? $parameters.deviceDeleteAfterDays.value ?? 120)
  exclusionGroupName = if ($parameters.exclusionDeviceGroupName.value) { $parameters.exclusionDeviceGroupName.value } else { "$environmentName - Device cleanup exclusions" }
  exclusionGroupObjectId = $parameters.exclusionDeviceGroupObjectId.value
  settings = $intent.values
  sources = $intent.sources
  warnings = @('review-candidates-with-preflight', 'exclusions-apply-to-lifecycle-only', 'provisioning-grants-permissions-and-configures-groups', 'teardown-retains-tenant-groups-and-device-changes', 'vault-purge-protection-retains-archives')
}
if ($link) {
  $desiredWrites = @{}
  foreach ($name in $DeviceCleanupSettings.Keys) {
    $desiredWrites[$DeviceCleanupSettings[$name].job] = $intent.values[$name]
  }
  if (Test-DeviceCleanupScheduleChange $link.properties.parameters $desiredWrites) {
    $plan.warnings += 'schedule-link-replacement-requires-unlink-access'
  }
}
if ($intent.values.disableEnabled -or $intent.values.deleteEnabled -or $intent.values.intuneCheckInExtensionAttributeNumber -or $intent.values.defenderCheckInExtensionAttributeNumber) {
  $plan.warnings += 'scheduled-device-writes-enabled'
}
Write-Output ('DEVICE_CLEANUP_PLAN ' + ($plan | ConvertTo-Json -Depth 6 -Compress))

$bindings = [ordered]@{
  AZURE_SUBSCRIPTION_ID = $account.id
}
if ($accountName) { $bindings.DEVICE_CLEANUP_EXISTING_AUTOMATION_ACCOUNT = $accountName }
if ($groupExists -and -not $env:AZURE_LOCATION) { $bindings.AZURE_LOCATION = $group.location }
foreach ($name in $DeviceCleanupSettings.Keys) {
  $bindings["DEVICE_CLEANUP_EFFECTIVE_$($DeviceCleanupSettings[$name].key)"] = ([string] $intent.values[$name]).ToLowerInvariant()
}
foreach ($key in $bindings.Keys) {
  azd env set $key $bindings[$key] --environment $environmentName | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not persist '$key' for provisioning." }
}
