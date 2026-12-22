#Requires -Version 7.6
$DeviceCleanupSettings = [ordered]@{
  disableEnabled = 'DEVICE_DISABLE_ENABLED'
  deleteEnabled = 'DEVICE_DELETE_ENABLED'
  intuneCheckInExtensionAttributeNumber = 'INTUNE_CHECKIN_ATTRIBUTE_NUMBER'
  defenderCheckInExtensionAttributeNumber = 'DEFENDER_CHECKIN_ATTRIBUTE_NUMBER'
}

# Each value consumed by postprovision is checked against its reviewed ARM parameter.
$DeviceCleanupOutputs = [ordered]@{
  environmentName = 'DEVICE_CLEANUP_ARM_ENVIRONMENT'
  location = 'AZURE_LOCATION'
  resourceGroupName = 'AZURE_RESOURCE_GROUP'
  automationAccountName = 'AUTOMATION_ACCOUNT_NAME'
  automationRunbookName = 'AUTOMATION_RUNBOOK_NAME'
  automationRuntimeEnvironmentName = 'AUTOMATION_RUNTIME_ENVIRONMENT_NAME'
  automationScheduleName = 'AUTOMATION_SCHEDULE_NAME'
  keyVaultName = 'DEVICE_ARCHIVE_KEY_VAULT_NAME'
  logicAppNotificationWorkflowName = 'LOGIC_APP_NOTIFICATION_WORKFLOW_NAME'
  logicAppNotificationsEnabled = 'LOGIC_APP_NOTIFICATIONS_ENABLED'
  logicAppNotifyOnSuccess = 'LOGIC_APP_NOTIFY_ON_SUCCESS'
  logicAppNotifyOnFailure = 'LOGIC_APP_NOTIFY_ON_FAILURE'
  logicAppNotifyOnNoAction = 'LOGIC_APP_NOTIFY_ON_NO_ACTION'
  cleanupScheduleFrequency = 'CLEANUP_SCHEDULE_FREQUENCY'
  cleanupScheduleInterval = 'CLEANUP_SCHEDULE_INTERVAL'
  cleanupScheduleTimeZone = 'CLEANUP_SCHEDULE_TIME_ZONE'
  deviceDisableAfterDays = 'DEVICE_DISABLE_AFTER_DAYS'
  deviceDeleteAfterDays = 'DEVICE_DELETE_AFTER_DAYS'
  maxDisableCount = 'DEVICE_MAX_DISABLE_COUNT'
  maxDeleteCount = 'DEVICE_MAX_DELETE_COUNT'
  exclusionDeviceGroupName = 'EXCLUSION_DEVICE_GROUP_NAME'
  exclusionDeviceGroupObjectId = 'EXCLUSION_DEVICE_GROUP_OBJECT_ID'
  recoveryGroupName = 'RECOVERY_GROUP_NAME'
  recoveryGroupObjectId = 'RECOVERY_GROUP_OBJECT_ID'
  intuneDynamicGroupEnabled = 'INTUNE_DYNAMIC_GROUP_ENABLED'
  intuneDynamicGroupName = 'INTUNE_DYNAMIC_GROUP_NAME'
  intuneDynamicGroupRule = 'INTUNE_DYNAMIC_GROUP_RULE'
  defenderDynamicGroupEnabled = 'DEFENDER_DYNAMIC_GROUP_ENABLED'
  defenderDynamicGroupName = 'DEFENDER_DYNAMIC_GROUP_NAME'
  defenderDynamicGroupRule = 'DEFENDER_DYNAMIC_GROUP_RULE'
  advancedHuntingEnabled = 'ADVANCED_HUNTING_ENABLED'
  advancedHuntingLookbackDays = 'ADVANCED_HUNTING_LOOKBACK_DAYS'
  primaryArchiveUserCollectionEnabled = 'PRIMARY_ARCHIVE_USER_COLLECTION_ENABLED'
  secretNamePrefix = 'DEVICE_SECRET_PREFIX'
  retentionInDays = 'DEVICE_ARCHIVE_RETENTION_IN_DAYS'
  enableDeleteLock = 'ENABLE_DELETE_LOCK'
}
foreach ($name in $DeviceCleanupSettings.Keys) { $DeviceCleanupOutputs[$name] = $DeviceCleanupSettings[$name] }

$DeviceCleanupMigration = 'Inspect the exact resources and retained schedule evidence. Follow docs/configuration.md#existing-deployments for controlled maintenance or link recovery.'

function Test-DeviceCleanupObjectId {
  param($Value)

  return $Value -is [string] -and $Value -cmatch '\A[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z'
}

function Test-DeviceCleanupString {
  param($Actual, $Expected, [StringComparison] $Comparison = [StringComparison]::Ordinal)

  return $Actual -is [string] -and $Expected -is [string] -and [string]::Equals($Actual, $Expected, $Comparison)
}

function Test-DeviceCleanupGuidMatch {
  param($Actual, $Expected)

  return (Test-DeviceCleanupObjectId $Actual) -and (Test-DeviceCleanupObjectId $Expected) -and
    (Test-DeviceCleanupString -Actual $Actual -Expected $Expected -Comparison OrdinalIgnoreCase)
}

function Test-DeviceCleanupSecretNamePrefix {
  param($Value)

  return $Value -is [string] -and $Value -cmatch '\A[a-zA-Z0-9-]{1,90}\z'
}

function Get-DeviceCleanupHash {
  param([string] $Text)
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Text))).ToLowerInvariant()
}

function Get-DeviceCleanupNameToken {
  param([string] $SubscriptionId, [string] $EnvironmentName, [string] $Location)

  # ARM guid() uses UUID v5, its fixed namespace in network byte order, and hyphen-delimited inputs.
  $namespace = [Convert]::FromHexString('11fb06fb712d4ddd98c7e71bbd588830')
  $name = [Text.Encoding]::UTF8.GetBytes("$($SubscriptionId.ToLowerInvariant())-$EnvironmentName-$Location")
  $hash = [Security.Cryptography.SHA1]::HashData([byte[]] ($namespace + $name))
  $hash[6] = ($hash[6] -band 0x0f) -bor 0x50
  $hash[8] = ($hash[8] -band 0x3f) -bor 0x80
  return [Convert]::ToHexString($hash[0..15]).ToLowerInvariant()
}

function Read-DeviceCleanupParameters {
  $template = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../infra/main.json') | ConvertFrom-Json -AsHashtable -DateKind String
  $file = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot '../infra/main.parameters.json') | ConvertFrom-Json -AsHashtable -DateKind String
  return @{ definitions = $template.parameters; configured = $file.parameters }
}

function Resolve-DeviceCleanupParameters {
  param($Definitions, $Configured, $EnvironmentValues)

  if ($Configured -isnot [System.Collections.IDictionary]) { throw 'Expected a parameter map in infra/main.parameters.json.' }
  foreach ($name in $DeviceCleanupSettings.Keys) {
    $unbound = "DEVICE_CLEANUP_SET_$($DeviceCleanupSettings[$name])"
    if ($EnvironmentValues.Contains($unbound)) {
      throw "Unbound setting '$unbound'. Remove it and use the typed parameters and controlled maintenance procedure."
    }
  }
  $mappings = @{
    environmentName = 'AZURE_ENV_NAME'
    location = 'AZURE_LOCATION'
    reviewedPlan = 'DEVICE_CLEANUP_APPROVED_PLAN'
    provisioningPrincipalId = 'AZURE_PRINCIPAL_ID'
  }

  $knownParameters = @($Definitions.Keys)
  foreach ($name in $Configured.Keys) {
    if ([array]::IndexOf($knownParameters, $name) -lt 0) { throw "Unknown or incorrectly cased ARM parameter '$name'." }
  }
  $values = [ordered]@{}
  $sources = [ordered]@{}
  foreach ($name in ($Definitions.Keys | Sort-Object)) {
    $definition = $Definitions[$name]
    $entry = $Configured[$name]
    $mapping = '${' + $mappings[$name] + '}'
    if ($Configured.Contains($name) -and ($entry -isnot [System.Collections.IDictionary] -or $entry.Count -ne 1 -or -not $entry.Contains('value'))) {
      throw "Use a typed literal or the shipped environment mapping for ARM parameter '$name'."
    }
    $isMapping = $mappings.ContainsKey($name) -and (Test-DeviceCleanupString $entry.value $mapping)
    if ($name -in @('reviewedPlan', 'provisioningPrincipalId')) {
      if (-not $isMapping) { throw "Restore the shipped mapping for '$name'." }
      continue
    }
    $value = $definition.defaultValue
    $source = 'arm-default'
    if ($isMapping) {
      $key = $mappings[$name]
      if ($EnvironmentValues.Contains($key)) {
        $value = $EnvironmentValues[$key]
        $source = 'explicit-environment'
      }
    }
    elseif ($Configured.Contains($name)) {
      $value = $entry.value
      $source = 'parameter-file'
      if ($value -is [string] -and ($value.Contains('$') -or $value -match '[\r\n]')) {
        throw "Unsupported substitution or multiline value for ARM parameter '$name'. Use its shipped mapping or a single-line literal."
      }
    }
    switch ($definition.type) {
      'bool' { $valid = $value -is [bool] }
      'int' {
        $valid = ($value -is [int] -or $value -is [long]) -and $value -le [int]::MaxValue -and
          ($null -eq $definition.minValue -or $value -ge $definition.minValue) -and
          ($null -eq $definition.maxValue -or $value -le $definition.maxValue)
      }
      'string' { $valid = $value -is [string] }
      'secureString' { $valid = (Test-DeviceCleanupString $value '') }
      default { $valid = $false }
    }
    if (-not $valid -or ($definition.allowedValues -and [array]::IndexOf($definition.allowedValues, $value) -lt 0)) {
      throw "Invalid or unsupported value for ARM parameter '$name'. Check its type and supported range in infra/main.bicep."
    }
    $values[$name] = $value
    $sources[$name] = $source
  }
  if (-not (Test-DeviceCleanupString $EnvironmentValues.AZURE_ENV_NAME $values.environmentName) -or
      $values.environmentName -cnotmatch '\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z' -or
      -not (Test-DeviceCleanupString $EnvironmentValues.AZURE_LOCATION $values.location) -or $values.location -cnotmatch '\A[a-z0-9]+\z') {
    throw 'Set an explicit AZURE_LOCATION and use the exact azd environment and location in ARM parameters.'
  }
  if ($values.intuneCheckInExtensionAttributeNumber -gt 0 -and
      $values.intuneCheckInExtensionAttributeNumber -eq $values.defenderCheckInExtensionAttributeNumber) {
    throw 'Select different extension attribute slots when both Intune and Defender enrichment are enabled.'
  }
  foreach ($name in @('exclusionDeviceGroupObjectId', 'recoveryGroupObjectId')) {
    if ($values[$name] -and -not (Test-DeviceCleanupObjectId $values[$name])) {
      throw "Specify the exact Entra group object ID for '$name'."
    }
  }
  if ($sources.cleanupScheduleStartTime -eq 'parameter-file' -and $values.cleanupScheduleStartTime -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\z') {
    throw 'Use a UTC timestamp for cleanupScheduleStartTime.'
  }
  if ($values.deviceDeleteAfterDays -le $values.deviceDisableAfterDays) {
    throw 'deviceDeleteAfterDays must exceed deviceDisableAfterDays.'
  }
  if (-not (Test-DeviceCleanupSecretNamePrefix $values.secretNamePrefix)) {
    throw "Invalid ARM parameter 'secretNamePrefix'. Use 1 to 90 ASCII letters, digits or hyphens."
  }
  return @{ values = $values; sources = $sources }
}

function Invoke-DeviceCleanupAzureRead {
  param([string[]] $Arguments)

  $result = az @Arguments --output json --only-show-errors
  if ($LASTEXITCODE -ne 0) { throw 'Azure read failed. Verify the selected CLI account, cloud, subscription and read access before retrying.' }
  return ,($result | ConvertFrom-Json -AsHashtable -NoEnumerate -DateKind String)
}

function Get-DeviceCleanupContext {
  $account = Invoke-DeviceCleanupAzureRead @('account', 'show')
  $cloud = Invoke-DeviceCleanupAzureRead @('cloud', 'show')
  if (-not (Test-DeviceCleanupObjectId $account.id) -or -not (Test-DeviceCleanupObjectId $account.tenantId) -or
      $account.user.name -isnot [string] -or -not $account.user.name -or $account.user.type -isnot [string] -or
      -not (Test-DeviceCleanupString $account.environmentName 'AzureCloud' OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $cloud.name 'AzureCloud' OrdinalIgnoreCase) -or
      $cloud.endpoints.resourceManager -isnot [string] -or
      -not (Test-DeviceCleanupString $cloud.endpoints.resourceManager.TrimEnd('/') 'https://management.azure.com' OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $env:AZURE_SUBSCRIPTION_ID $account.id OrdinalIgnoreCase) -or
      ($env:AZURE_TENANT_ID -and -not (Test-DeviceCleanupString $env:AZURE_TENANT_ID $account.tenantId OrdinalIgnoreCase))) {
    throw 'Set AZURE_SUBSCRIPTION_ID to the reviewed subscription and verify the azd and Azure CLI account, tenant and public cloud.'
  }
  $subscription = Invoke-DeviceCleanupAzureRead @(
    'rest', '--method', 'get', '--url', "https://management.azure.com/subscriptions/$($account.id)?api-version=2022-12-01",
    '--subscription', $account.id
  )
  if ($subscription -isnot [System.Collections.IDictionary] -or
      -not (Test-DeviceCleanupGuidMatch $subscription.subscriptionId $account.id) -or
      -not (Test-DeviceCleanupGuidMatch $subscription.tenantId $account.tenantId) -or
      -not (Test-DeviceCleanupString $subscription.state 'Enabled')) {
    throw 'The live ARM subscription must match the reviewed subscription and tenant and be Enabled.'
  }

  $principal = switch ($account.user.type) {
    'user' { Invoke-DeviceCleanupAzureRead @('ad', 'signed-in-user', 'show', '--query', '{id:id}') }
    'servicePrincipal' { Invoke-DeviceCleanupAzureRead @('ad', 'sp', 'show', '--id', $account.user.name, '--query', '{id:id,appId:appId}') }
    default { throw 'Cannot verify the Azure CLI principal type.' }
  }
  if (-not (Test-DeviceCleanupObjectId $principal.id) -or
      ($account.user.type -eq 'servicePrincipal' -and -not (Test-DeviceCleanupString $principal.appId $account.user.name OrdinalIgnoreCase)) -or
      ($env:AZURE_PRINCIPAL_ID -and -not (Test-DeviceCleanupString $env:AZURE_PRINCIPAL_ID $principal.id OrdinalIgnoreCase))) {
    throw 'The Azure CLI and azd principals could not be matched.'
  }
  return [ordered]@{
    account = $account.user.name
    principalId = $principal.id
    tenantId = $account.tenantId
    subscriptionId = $account.id
    cloud = $cloud.name
  }
}

function Get-DeviceCleanupTarget {
  param($Context, $Values, $Names = @{})

  $token = Get-DeviceCleanupNameToken $Context.subscriptionId $Values.environmentName $Values.location
  $group = if ($Values.resourceGroupName) { $Values.resourceGroupName } else { "rg-$($Values.environmentName)" }
  $account = if ($Names.account) { $Names.account } elseif ($Values.automationAccountName) { $Values.automationAccountName } else { "aa-$($token.Substring(0, 20))" }
  $vault = if ($Names.vault) { $Names.vault } elseif ($Values.keyVaultName) { $Values.keyVaultName } else { "kv-$($token.Substring(0, 21))" }
  $workflow = if ($Names.workflow) { $Names.workflow } elseif ($Values.logicAppNotificationWorkflowName) { $Values.logicAppNotificationWorkflowName } else { "la-$($token.Substring(0, 20))-cleanup" }
  foreach ($name in @($group, $account, $vault, $workflow, $Values.automationRunbookName, $Values.automationScheduleName, $Values.automationRuntimeEnvironmentName)) {
    if ($name -isnot [string] -or $name -cnotmatch '\A[a-zA-Z0-9_][a-zA-Z0-9_.()-]{0,89}\z' -or $name.EndsWith('.')) {
      throw 'Invalid or empty ARM resource name in the deployment target.'
    }
  }
  if (-not $Values.logicAppNotificationsEnabled) { $workflow = '' }
  $root = "/subscriptions/$($Context.subscriptionId)/resourceGroups/$group"
  $automationId = "$root/providers/Microsoft.Automation/automationAccounts/$account"
  return [ordered]@{
    resourceGroup = $group
    location = $Values.location
    environment = $Values.environmentName
    automationAccount = $account
    vault = $vault
    workflow = $workflow
    runbook = $Values.automationRunbookName
    schedule = $Values.automationScheduleName
    runtime = $Values.automationRuntimeEnvironmentName
    resourceGroupId = $root
    automationAccountId = $automationId
    vaultId = "$root/providers/Microsoft.KeyVault/vaults/$vault"
    workflowId = if ($workflow) { "$root/providers/Microsoft.Logic/workflows/$workflow" } else { '' }
    runbookId = "$automationId/runbooks/$($Values.automationRunbookName)"
    scheduleId = "$automationId/schedules/$($Values.automationScheduleName)"
    runtimeId = "$automationId/runtimeEnvironments/$($Values.automationRuntimeEnvironmentName)"
  }
}

function Get-DeviceCleanupScheduleLink {
  param($AccountId, $RunbookName, $ScheduleName)

  $root = "$AccountId/jobSchedules"
  $deterministicId = Get-DeviceCleanupNewLinkId @{
    automationAccountId = $AccountId
    runbookId = "$AccountId/runbooks/$RunbookName"
    scheduleId = "$AccountId/schedules/$ScheduleName"
  }
  $links = @(Get-DeviceCleanupArmCollection $root | Where-Object {
    if (-not $_.properties.runbook.name -or -not $_.properties.schedule.name) {
      throw "An Automation link has an unknown runbook or schedule. $DeviceCleanupMigration"
    }
    $_.properties.runbook.name -eq $RunbookName -or $_.properties.schedule.name -eq $ScheduleName -or $_.id -eq $deterministicId
  })
  if ($links.Count -eq 0) { return }
  if ($links.Count -ne 1 -or -not (Test-DeviceCleanupString $links[0].properties.schedule.name $ScheduleName OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $links[0].properties.runbook.name $RunbookName OrdinalIgnoreCase) -or
      $links[0].id -isnot [string] -or -not $links[0].id.StartsWith("$root/", [StringComparison]::OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupObjectId $links[0].id.Substring($root.Length + 1))) {
    throw "Unexpected or competing Automation links. $DeviceCleanupMigration"
  }
  $listed = $links[0]
  # Azure can omit pins from the list response. The exact read must still
  # supply them, and any pins returned by both endpoints must agree.
  $associationOnly = $null -eq $listed.properties['parameters']
  if (-not $associationOnly) { $listed = ConvertTo-DeviceCleanupScheduleLink $listed }
  $exact = ConvertTo-DeviceCleanupScheduleLink (Get-DeviceCleanupArmResource $listed.id '2024-10-23')
  if (-not [string]::Equals(
      (Get-DeviceCleanupLinkSnapshot $listed -AssociationOnly:$associationOnly | ConvertTo-Json -Depth 12 -Compress),
      (Get-DeviceCleanupLinkSnapshot $exact -AssociationOnly:$associationOnly | ConvertTo-Json -Depth 12 -Compress), [StringComparison]::Ordinal)) {
    throw "Automation link listing and exact read disagree. $DeviceCleanupMigration"
  }
  return $exact
}

function ConvertTo-DeviceCleanupScheduleLink {
  param($Link)
  $worker = $Link.properties['runOn']
  if ($null -ne $worker -and ($worker -isnot [string] -or $worker -cnotmatch '\A[a-zA-Z0-9_. -]{0,128}\z')) {
    throw "The Automation worker group is unrecognized. $DeviceCleanupMigration"
  }
  $rawParameters = $Link.properties.parameters
  if ($rawParameters -isnot [System.Collections.IDictionary]) { throw "Automation link parameters are unknown. $DeviceCleanupMigration" }
  $parameters = @{}
  foreach ($key in $rawParameters.Keys) {
    if ($parameters.ContainsKey($key)) { throw "Duplicate Automation schedule parameter. $DeviceCleanupMigration" }
    $parameters[$key] = $rawParameters[$key]
  }
  if ($parameters.ContainsKey('DisableBatchOverrideCount')) { throw "Schedule link '$($Link.id)' pins the one-off DisableBatchOverrideCount. $DeviceCleanupMigration" }
  foreach ($name in @('RecoveryDrillObjectId', 'RecoveryDrillDeviceId', 'RecoveryDrillGroupId')) {
    if ($parameters.ContainsKey($name)) { throw "Schedule link '$($Link.id)' pins a manual-only recovery drill selector. $DeviceCleanupMigration" }
  }
  $Link.properties.parameters = $parameters
  return $Link
}

function Test-DeviceCleanupGroupType {
  param($Record, $Rule)

  if (-not [object]::Equals($Record.securityEnabled, $true) -or -not [object]::Equals($Record.mailEnabled, $false) -or
      $Record.groupTypes -isnot [array]) { return $false }
  if (-not $Rule) { return $Record.groupTypes.Count -eq 0 }
  return $Record.groupTypes.Count -eq 1 -and
    (Test-DeviceCleanupString $Record.groupTypes[0] 'DynamicMembership' OrdinalIgnoreCase) -and
    (Test-DeviceCleanupString $Record.membershipRule $Rule) -and
    (Test-DeviceCleanupString $Record.membershipRuleProcessingState 'On' OrdinalIgnoreCase)
}

function Test-DeviceCleanupOwnedGroup {
  param($Record, $Group)

  return (Test-DeviceCleanupObjectId $Record.id) -and
    (Test-DeviceCleanupString $Record.displayName $Group.name OrdinalIgnoreCase) -and
    (Test-DeviceCleanupString $Record.description $Group.description) -and
    (Test-DeviceCleanupGroupType $Record $Group.rule)
}

function Get-DeviceCleanupGroups {
  param($Values, [switch] $Existing, $Effective)

  $environment = $Values.environmentName
  $groups = [ordered]@{
    exclusion = @{
      name = $Values.exclusionDeviceGroupName
      id = $Values.exclusionDeviceGroupObjectId
      description = "Managed by azd-device-cleanup environment '$environment'. Add device objects that should be excluded from disable and delete actions."
    }
    recovery = @{
      name = $Values.recoveryGroupName
      id = $Values.recoveryGroupObjectId
      description = "Managed by azd-device-cleanup environment '$environment'. Add authorized recovery operators who may read archived LAPS and BitLocker secrets."
    }
  }
  if (-not $groups.exclusion.name -and -not $groups.exclusion.id) { $groups.exclusion.name = "$environment - Device cleanup exclusions" }
  if (-not $groups.recovery.name -and -not $groups.recovery.id) { $groups.recovery.name = 'device-cleanup-recovery' }

  if ($Effective) {
    if ($groups.exclusion.id -and -not (Test-DeviceCleanupString $Effective.ExcludedDeviceGroupId $groups.exclusion.id OrdinalIgnoreCase)) {
      throw "Configured exclusion ID differs from the effective exclusion. $DeviceCleanupMigration"
    }
    $groups.exclusion.id = $Effective.ExcludedDeviceGroupId
    if (-not $groups.exclusion.id) { throw "The existing schedule has no verified exclusion group. $DeviceCleanupMigration" }
    if (-not $Values.exclusionDeviceGroupName) { $groups.exclusion.name = '' }
  }
  foreach ($source in @('Intune', 'Defender')) {
    $slot = $Values["${source}CheckInExtensionAttributeNumber"]
    if ($Effective) { $slot = [int] $Effective["${source}CheckInAttributeNumber"] }
    $rule = $Values["${source}DynamicGroupRule"]
    if (($Values["${source}DynamicGroupEnabled"] -or ($Effective -and $slot -gt 0)) -and ($slot -gt 0 -or $rule)) {
      if (-not $rule) { $rule = "device.extensionAttribute$slot -startsWith `"Stale|`"" }
      $name = $Values["${source}DynamicGroupName"]
      if (-not $name) { $name = "$environment - $source stale devices" }
      $groups[$source.ToLowerInvariant()] = @{
        name = $name
        rule = $rule
        inspectOnly = -not $Values["${source}DynamicGroupEnabled"]
        description = "Managed by azd-device-cleanup environment '$environment'. Default purpose: devices whose ${source}-derived extension attribute is stale. Membership rule: $rule"
      }
    }
  }

  $names = @{}
  $ids = @{}
  $graph = 'https://graph.microsoft.com/v1.0/groups'
  $select = 'id,displayName,description,securityEnabled,mailEnabled,groupTypes,membershipRule,membershipRuleProcessingState'
  $groupsToOmit = @()
  foreach ($role in $groups.Keys) {
    $group = $groups[$role]
    if ($group.id) {
      $record = Invoke-DeviceCleanupAzureRead @('rest', '--method', 'get', '--url', "$graph/$($group.id)?`$select=$select")
      if (-not (Test-DeviceCleanupString $record.id $group.id OrdinalIgnoreCase) -or
          -not (Test-DeviceCleanupGroupType $record) -or $record.displayName -isnot [string] -or
          ($group.name -and -not (Test-DeviceCleanupString $record.displayName $group.name OrdinalIgnoreCase))) {
        throw "The reviewed $role group ID, name or assigned security-group type does not match Entra."
      }
      $group.name = $record.displayName
      if ($ids.ContainsKey($group.id)) { throw 'The same Entra group ID is configured for multiple roles.' }
      $ids[$group.id] = $role
    }
    else {
      $escaped = $group.name.Replace("'", "''")
      $filter = [Uri]::EscapeDataString("displayName eq '$escaped'")
      $result = Invoke-DeviceCleanupAzureRead @('rest', '--method', 'get', '--url', "$graph`?`$filter=$filter&`$select=$select")
      if ($result.value -isnot [array] -or $result.'@odata.nextLink' -or $result.value.Count -gt 1) {
        throw "The $role group name '$($group.name)' is ambiguous. Specify its exact reviewed target."
      }
      if ($result.value.Count -eq 0) {
        if ($group.inspectOnly) { $groupsToOmit += $role }
      }
      else {
        $record = $result.value[0]
        if (-not $Existing -or -not (Test-DeviceCleanupOwnedGroup $record $group) -or $ids.ContainsKey($record.id)) {
          throw "Cannot verify the exact owned $role group '$($group.name)'. Use an explicit ID for an assigned group or reconcile its ownership and settings."
        }
        $group.id = $record.id
        $ids[$group.id] = $role
      }
    }
    if (-not $group.name -or $names.ContainsKey($group.name)) { throw 'Entra group names must identify distinct group targets.' }
    $names[$group.name] = $role
  }
  foreach ($role in $groupsToOmit) { $groups.Remove($role) }
  return $groups
}

function Assert-DeviceCleanupArmOutputs {
  param($Outputs, $Context, $Target, $Intent, $Approval, $DeploymentName)

  if ($Outputs.DEVICE_CLEANUP_ARM_SCOPE_MATCHED.value -isnot [bool] -or -not $Outputs.DEVICE_CLEANUP_ARM_SCOPE_MATCHED.value) {
    throw 'ARM rejected the approved scope. Verify the azd principal, tenant, subscription, environment, location and resource group.'
  }
  $values = $Intent.values
  $expected = [ordered]@{
    DEVICE_CLEANUP_DEPLOYMENT_NAME = $DeploymentName
    DEVICE_CLEANUP_REVIEWED_PLAN = $Approval
  }
  $scopeIds = [ordered]@{
    AZURE_SUBSCRIPTION_ID = $Context.subscriptionId
    AZURE_TENANT_ID = $Context.tenantId
    DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID = $Context.principalId
  }
  foreach ($name in $DeviceCleanupOutputs.Keys) {
    $value = $values[$name]
    if ($value -is [bool]) { $value = ([string] $value).ToLowerInvariant() }
    $expected[$DeviceCleanupOutputs[$name]] = [string] $value
  }
  $expected.AZURE_RESOURCE_GROUP = $Target.resourceGroup
  $expected.AUTOMATION_ACCOUNT_NAME = $Target.automationAccount
  $expected.DEVICE_ARCHIVE_KEY_VAULT_NAME = $Target.vault
  $expected.LOGIC_APP_NOTIFICATION_WORKFLOW_NAME = $Target.workflow
  if ($Intent.sources.cleanupScheduleStartTime -eq 'parameter-file') {
    $expected.CLEANUP_SCHEDULE_START_TIME = $values.cleanupScheduleStartTime
  }
  foreach ($key in $scopeIds.Keys) {
    if (-not (Test-DeviceCleanupGuidMatch $Outputs[$key].value $scopeIds[$key])) {
      throw "ARM output '$key' differs from DEVICE_CLEANUP_PLAN. Stop and inspect the exact deployment before any post-provision changes."
    }
  }
  foreach ($key in $expected.Keys) {
    $output = $Outputs[$key].value
    if (-not (Test-DeviceCleanupString $output $expected[$key])) {
      throw "ARM output '$key' differs from DEVICE_CLEANUP_PLAN. Stop and inspect the exact deployment before any post-provision changes."
    }
  }
}

function Get-DeviceCleanupArmRecord {
  param($Context, $Target, [string] $DeploymentName)

  if ($DeploymentName -cnotmatch '\A[a-zA-Z0-9_.()-]{1,64}\z') { throw 'The ARM deployment name was not supplied by azd.' }
  $deployment = Invoke-DeviceCleanupAzureRead @('deployment', 'sub', 'show', '--subscription', $Context.subscriptionId, '--name', $DeploymentName, '--query', '{id:id,location:location,state:properties.provisioningState,outputs:properties.outputs}')
  if (-not (Test-DeviceCleanupString $deployment.id "/subscriptions/$($Context.subscriptionId)/providers/Microsoft.Resources/deployments/$DeploymentName" OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $deployment.location $Target.location OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $deployment.state 'Succeeded' OrdinalIgnoreCase) -or $deployment.outputs -isnot [System.Collections.IDictionary]) {
    throw 'The exact successful ARM deployment and its outputs could not be verified.'
  }
  return $deployment.outputs
}

function Get-DeviceCleanupArmResource {
  param($Id, $ApiVersion, [string] $Query)

  $arguments = @('rest', '--method', 'get', '--url', "https://management.azure.com${Id}?api-version=$ApiVersion")
  if ($Query) { $arguments += @('--query', $Query) }
  $resource = Invoke-DeviceCleanupAzureRead $arguments
  if (-not (Test-DeviceCleanupString $resource.id $Id OrdinalIgnoreCase)) { throw "ARM resource ID differs from the reviewed '$Id'." }
  return $resource
}

function Assert-DeviceCleanupOwnership {
  param($Resource, $Target)

  if (-not (Test-DeviceCleanupString $Resource.tags.'azd-env-name' $Target.environment) -or
      -not (Test-DeviceCleanupString $Resource.tags.purpose 'device-cleanup') -or
      -not (Test-DeviceCleanupString $Resource.location $Target.location OrdinalIgnoreCase)) {
    throw "ARM ownership or location differs for '$($Resource.id)'. $DeviceCleanupMigration"
  }
}

function Assert-DeviceCleanupCreatedLink {
  param($Link, $Id, $Parameters)

  if (-not (Test-DeviceCleanupString $Link.id $Id OrdinalIgnoreCase) -or $Link.properties.runOn -or $Link.properties.parameters.Count -ne $Parameters.Count) {
    throw "Automation did not return exactly the new schedule link and reviewed parameters. $DeviceCleanupMigration"
  }
  foreach ($key in $Parameters.Keys) {
    $value = $Link.properties.parameters[$key]
    if ($value -isnot [string] -or -not [string]::Equals($value, $Parameters[$key], [StringComparison]::Ordinal)) {
      throw "The scheduled argument '$key' differs from the reviewed value. $DeviceCleanupMigration"
    }
  }
}

function Get-DeviceCleanupArmCollection {
  param([string] $Path)

  $url = "https://management.azure.com${Path}?api-version=2024-10-23"
  $visited = @{}
  while ($url) {
    $uri = [uri] $url
    if ($uri.GetLeftPart([System.UriPartial]::Authority) -ne 'https://management.azure.com' -or
        -not [string]::Equals($uri.AbsolutePath, $Path, [StringComparison]::OrdinalIgnoreCase) -or $visited.ContainsKey($url)) {
      throw "Unexpected Automation collection pagination. $DeviceCleanupMigration"
    }
    $visited[$url] = $true
    $page = Invoke-DeviceCleanupAzureRead @('rest', '--method', 'get', '--url', $url)
    if ($page.value -isnot [array]) { throw "Could not verify the Automation collection '$Path'." }
    $page.value
    $url = $page['nextLink']
  }
}

function Get-DeviceCleanupInventory {
  param($Context, $Values)

  $target = Get-DeviceCleanupTarget $Context $Values
  $groups = Invoke-DeviceCleanupAzureRead @('group', 'list', '--subscription', $Context.subscriptionId)
  if ($groups -isnot [array]) { throw 'Could not verify resource group ownership in the selected subscription.' }
  $matching = @($groups | Where-Object { $_.name -eq $target.resourceGroup -or $_.tags.'azd-env-name' -eq $target.environment })
  $assets = [ordered]@{}
  if ($matching.Count -eq 0) {
    $exists = Invoke-DeviceCleanupAzureRead @('group', 'exists', '--subscription', $Context.subscriptionId, '--name', $target.resourceGroup)
    if ($exists -isnot [bool] -or $exists) { throw 'Exact resource group absence could not be established.' }
    return @{ target = $target; assets = $assets; mask = '-'; link = $null }
  }
  if ($matching.Count -ne 1 -or -not (Test-DeviceCleanupString $matching[0].id $target.resourceGroupId OrdinalIgnoreCase)) {
    throw "Resource group selection or ownership is ambiguous. $DeviceCleanupMigration"
  }
  $assets.g = Get-DeviceCleanupArmResource $target.resourceGroupId '2024-03-01'
  Assert-DeviceCleanupOwnership $assets.g $target

  $resources = Invoke-DeviceCleanupAzureRead @('resource', 'list', '--subscription', $Context.subscriptionId, '--resource-group', $target.resourceGroup)
  if ($resources -isnot [array]) { throw 'Could not verify the resources in the exact resource group.' }
  $names = @{}
  $top = @(
    @{ key = 'a'; name = 'account'; type = 'Microsoft.Automation/automationAccounts'; parameter = 'automationAccountName'; api = '2024-10-23'; id = 'automationAccountId' }
    @{ key = 'v'; name = 'vault'; type = 'Microsoft.KeyVault/vaults'; parameter = 'keyVaultName'; api = '2023-07-01'; id = 'vaultId' }
    @{ key = 'w'; name = 'workflow'; type = 'Microsoft.Logic/workflows'; parameter = 'logicAppNotificationWorkflowName'; api = '2019-05-01'; id = 'workflowId' }
  )
  foreach ($item in $top) {
    if ($item.key -eq 'w' -and -not $target.workflow) { continue }
    $configured = $Values[$item.parameter]
    $matches = @($resources | Where-Object {
      (Test-DeviceCleanupString $_.type $item.type OrdinalIgnoreCase) -and
        (-not $configured -or (Test-DeviceCleanupString $_.name $configured OrdinalIgnoreCase))
    })
    if ($matches.Count -gt 1) { throw "Multiple $($item.type) targets. Specify the exact existing name in '$($item.parameter)'." }
    if ($matches.Count -eq 0) {
      if ($configured -and @($resources | Where-Object { $_.type -eq $item.type -and $_.tags.'azd-env-name' -eq $target.environment }).Count) {
        throw "Configured '$($item.parameter)' diverges from an owned resource. $DeviceCleanupMigration"
      }
      continue
    }
    $names[$item.name] = $matches[0].name
    $target = Get-DeviceCleanupTarget $Context $Values $names
    if (-not (Test-DeviceCleanupString $matches[0].id $target[$item.id] OrdinalIgnoreCase)) { throw "The exact $($item.name) resource ID could not be verified." }
    $query = if ($item.key -eq 'w') { '{id:id,tags:tags,location:location,state:properties.state,forward:properties.parameters.forwardNotifications.value}' }
    $assets[$item.key] = Get-DeviceCleanupArmResource $target[$item.id] $item.api $query
    Assert-DeviceCleanupOwnership $assets[$item.key] $target
  }
  $link = $null
  if ($assets.a) {
    if ($assets.a.identity.type -ne 'SystemAssigned' -or -not (Test-DeviceCleanupString $assets.a.identity.tenantId $Context.tenantId OrdinalIgnoreCase) -or
        -not (Test-DeviceCleanupObjectId $assets.a.identity.principalId)) {
      throw 'The Automation managed identity differs from the exact ARM account and tenant.'
    }
    $link = Get-DeviceCleanupScheduleLink $target.automationAccountId $target.runbook $target.schedule
    foreach ($child in @(
      @{ key = 't'; collection = 'runtimeEnvironments'; id = $target.runtimeId }
      @{ key = 'r'; collection = 'runbooks'; id = $target.runbookId }
      @{ key = 's'; collection = 'schedules'; id = $target.scheduleId }
    )) {
      $entries = @(Get-DeviceCleanupArmCollection "$($target.automationAccountId)/$($child.collection)")
      $matches = @($entries | Where-Object { Test-DeviceCleanupString $_.id $child.id OrdinalIgnoreCase })
      if ($matches.Count -gt 1 -or @($entries | Where-Object { -not $_.id }).Count) {
        throw "Could not identify the exact Automation $($child.collection) target."
      }
      if ($matches.Count -eq 1) { $assets[$child.key] = Get-DeviceCleanupArmResource $child.id '2024-10-23' }
      elseif ($entries.Count -gt 0 -and $child.key -ne 't') {
        throw "The configured $($child.collection) target is missing while other assets exist. Confirm the exact names before repair."
      }
    }
  }
  if ($assets.t -and ($assets.t.properties.runtime.language -ne 'PowerShell' -or $assets.t.properties.runtime.version -ne '7.6')) {
    throw 'The live Automation runtime differs from PowerShell 7.6.'
  }
  if ($assets.r -and ($assets.r.properties.runbookType -ne 'PowerShell' -or $assets.r.properties.runtimeEnvironment -ne $target.runtime -or
      $assets.r.properties.state -notin @('New', 'Edit', 'Published'))) {
    throw 'The exact Automation runbook has an unexpected state, type or runtime.'
  }
  if ($assets.v -and (-not (Test-DeviceCleanupString $assets.v.properties.tenantId $Context.tenantId OrdinalIgnoreCase) -or
      -not [object]::Equals($assets.v.properties.enableRbacAuthorization, $true) -or
      -not [object]::Equals($assets.v.properties.enablePurgeProtection, $true) -or (-not $link -and $assets.v.properties.softDeleteRetentionInDays -ne $Values.retentionInDays))) {
    throw 'The archive vault has a different tenant or protection configuration.'
  }
  if ($assets.w) {
    if ($assets.w.forward -isnot [bool]) {
      throw 'The notification workflow forwarding evidence must be a Boolean.'
    }
    if (-not $link -and (-not (Test-DeviceCleanupString $assets.w.state 'Enabled' OrdinalIgnoreCase) -or $assets.w.forward)) {
      throw 'The notification workflow differs from the inert installation configuration.'
    }
  }
  $mask = ($assets.Keys -join '') + $(if ($link) { 'l' })
  return @{ target = $target; assets = $assets; mask = $mask; link = $link }
}

$DeviceCleanupJobInputs = [ordered]@{
  SecretNamePrefix = 'secretNamePrefix'
  DisableAfterDays = 'deviceDisableAfterDays'
  DeleteAfterDays = 'deviceDeleteAfterDays'
  MaxDisableCount = 'maxDisableCount'
  MaxDeleteCount = 'maxDeleteCount'
  DisableEnabled = 'disableEnabled'
  DeleteEnabled = 'deleteEnabled'
  IntuneCheckInAttributeNumber = 'intuneCheckInExtensionAttributeNumber'
  DefenderCheckInAttributeNumber = 'defenderCheckInExtensionAttributeNumber'
  PrimaryArchiveUserCollectionEnabled = 'primaryArchiveUserCollectionEnabled'
  AdvancedHuntingEnabled = 'advancedHuntingEnabled'
  AdvancedHuntingLookbackDays = 'advancedHuntingLookbackDays'
}
$DeviceCleanupWritePins = @('DisableEnabled', 'DeleteEnabled', 'IntuneCheckInAttributeNumber', 'DefenderCheckInAttributeNumber')

function ConvertTo-DeviceCleanupArgument {
  param($Value)
  if ($Value -is [bool]) { return ([string] $Value).ToLowerInvariant() }
  return [string] $Value
}

function Get-DeviceCleanupNotificationCallback {
  param($Context, $Target)

  try {
    $url = "https://management.azure.com$($Target.workflowId)/triggers/manual/listCallbackUrl?api-version=2019-05-01"
    $response = az rest --method post --url $url --subscription $Context.subscriptionId --query '{value:value}' --output json --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'Callback lookup failed.' }
    $value = ($response | ConvertFrom-Json -AsHashtable).value
    $uri = $null
    if ($value -isnot [string] -or $value -match '\s' -or
        -not [uri]::TryCreate($value, [UriKind]::Absolute, [ref] $uri) -or $uri.Scheme -ne 'https') {
      throw 'Invalid callback response.'
    }
    return $value
  }
  catch {
    # Request errors or malformed responses can contain the signed URL.
    throw "The notification destination could not be verified. $DeviceCleanupMigration"
  }
}

function New-DeviceCleanupInertRunbookContent {
  param($Context, $Target, $Values, $Job, [string] $Callback)

  $defaults = @{
    NotificationsEnabled = ConvertTo-DeviceCleanupArgument $Values.logicAppNotificationsEnabled
    NotificationCallbackUrl = $Callback
    NotifyOnSuccess = ConvertTo-DeviceCleanupArgument $Values.logicAppNotifyOnSuccess
    NotifyOnFailure = ConvertTo-DeviceCleanupArgument $Values.logicAppNotifyOnFailure
    NotifyOnNoAction = ConvertTo-DeviceCleanupArgument $Values.logicAppNotifyOnNoAction
    EnvironmentName = $Target.environment
    TenantId = $Context.tenantId
    SubscriptionId = $Context.subscriptionId
    ResourceGroupName = $Target.resourceGroup
    AutomationAccountName = $Target.automationAccount
    AutomationRunbookName = $Target.runbook
  }
  foreach ($name in $Job.Keys) { $defaults[$name] = $Job[$name] }

  $template = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1') -Raw).Replace("`r`n", "`n")
  $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseInput($template, [ref] $null, [ref] $errors)
  if (@($errors).Count -or -not $ast.ParamBlock) { throw 'The runbook template could not be parsed.' }

  $content = $template
  $injected = @{}
  # Replace only parameter literals. Working backwards preserves the source offsets.
  for ($i = $ast.ParamBlock.Parameters.Count - 1; $i -ge 0; $i--) {
    $parameter = $ast.ParamBlock.Parameters[$i]
    $literal = $parameter.DefaultValue
    if ($literal.Value -cnotmatch '\A__[A-Z][A-Z_]+__\z') { continue }

    $name = $parameter.Name.VariablePath.UserPath
    if (-not $defaults.ContainsKey($name)) { throw 'The runbook template requires an unknown input.' }
    $value = [string] $defaults[$name]
    if ($value -match '[\p{Cc}\p{Zl}\p{Zp}]') { throw "Runbook input '$name' must be a single-line value without control characters." }
    # PowerShell treats ASCII and typographic apostrophes as single-quote delimiters.
    $escaped = "'" + [regex]::Replace($value, '[\u0027\u2018-\u201B]', '$0$0') + "'"
    $extent = $literal.Extent
    $content = $content.Substring(0, $extent.StartOffset) + $escaped + $content.Substring($extent.EndOffset)
    $injected[$name] = $value
  }

  # This parses the entire script, verifies the shipped source outside the defaults,
  # and accepts only literal strings. Diagnostics must omit parser excerpts and values.
  $actual = Get-DeviceCleanupLiteralDefaults $content
  foreach ($name in $defaults.Keys) {
    if (-not $injected.ContainsKey($name) -or -not (Test-DeviceCleanupString $actual[$name] $injected[$name])) {
      throw "The rendered runbook did not preserve the literal default for '$name'."
    }
  }
  return $content
}

function Get-DeviceCleanupRunbookContent {
  param($Context, $Path, [switch] $AllowMissing)

  $token = az account get-access-token --subscription $Context.subscriptionId --resource https://management.azure.com/ --query accessToken --output tsv --only-show-errors
  if ($LASTEXITCODE -ne 0 -or -not $token) { throw 'Could not authenticate the runbook content read.' }
  try {
    $response = Invoke-WebRequest -Uri "https://management.azure.com${Path}?api-version=2024-10-23" -Headers @{ Authorization = "Bearer $token" } -MaximumRedirection 0
    if ($response.StatusCode -ne 200) { throw 'Unexpected content response.' }
    $content = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string] $response.Content }
    if ([string]::IsNullOrWhiteSpace($content)) { throw 'Empty content response.' }
    return $content.Replace("`r`n", "`n")
  }
  catch {
    if ($AllowMissing -and $_.Exception.Response -and [int] $_.Exception.Response.StatusCode -eq 404) { return }
    throw "Runbook content could not be verified at '$Path'. $DeviceCleanupMigration"
  }
}

function Get-DeviceCleanupLiteralDefaults {
  param([string] $Content)

  $template = (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1') -Raw).Replace("`r`n", "`n")
  $errors = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseInput($Content, [ref] $null, [ref] $errors)
  $expected = [System.Management.Automation.Language.Parser]::ParseInput($template, [ref] $null, [ref] $null)
  if (@($errors).Count -or -not $ast.ParamBlock -or $ast.ParamBlock.Parameters.Count -ne $expected.ParamBlock.Parameters.Count) {
    throw "The exact published or draft runbook has an unknown parameter signature. $DeviceCleanupMigration"
  }
  $defaults = @{}
  $normalized = $Content
  # Reverse order keeps the original AST offsets valid as literals are replaced.
  for ($i = $ast.ParamBlock.Parameters.Count - 1; $i -ge 0; $i--) {
    $current = $ast.ParamBlock.Parameters[$i]
    $shipped = $expected.ParamBlock.Parameters[$i]
    $name = $current.Name.VariablePath.UserPath
    $literal = $current.DefaultValue
    if (-not [string]::Equals($name, $shipped.Name.VariablePath.UserPath, [StringComparison]::Ordinal) -or
        $literal -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or
        $literal.StringConstantType -ne 'SingleQuoted' -or $literal.Value -match '\A__[A-Z][A-Z_]+__\z|[\r\n]') {
      throw "A runbook default is missing, computed or unrecognized. $DeviceCleanupMigration"
    }
    if ($name -cin @('RecoveryDrillObjectId', 'RecoveryDrillDeviceId', 'RecoveryDrillGroupId') -and $literal.Value -cne '') {
      throw "A manual-only recovery drill selector has a nonempty runbook default. $DeviceCleanupMigration"
    }
    $defaults[$name] = $literal.Value
    $extent = $literal.Extent
    $normalized = $normalized.Substring(0, $extent.StartOffset) + $shipped.DefaultValue.Extent.Text + $normalized.Substring($extent.EndOffset)
  }
  if (-not [string]::Equals($normalized.TrimEnd(), $template.TrimEnd(), [StringComparison]::Ordinal)) {
    throw "The published or draft runbook is outside the supported Device Cleanup revision. Review the exact source and defaults in controlled maintenance. $DeviceCleanupMigration"
  }
  return $defaults
}

function Assert-DeviceCleanupJobArguments {
  param($Arguments, $Context, $Target)

  foreach ($name in @('DisableEnabled', 'DeleteEnabled', 'PrimaryArchiveUserCollectionEnabled', 'AdvancedHuntingEnabled',
      'NotificationsEnabled', 'NotifyOnSuccess', 'NotifyOnFailure', 'NotifyOnNoAction')) {
    if (-not (Test-DeviceCleanupString $Arguments[$name] 'true' OrdinalIgnoreCase) -and
        -not (Test-DeviceCleanupString $Arguments[$name] 'false' OrdinalIgnoreCase)) {
      throw "Cannot verify boolean runbook input '$name'. $DeviceCleanupMigration"
    }
  }
  $ranges = @{
    IntuneCheckInAttributeNumber = @(0, 15); DefenderCheckInAttributeNumber = @(0, 15); AdvancedHuntingLookbackDays = @(1, 30)
    DisableAfterDays = @(1, [int]::MaxValue); DeleteAfterDays = @(1, [int]::MaxValue)
    MaxDisableCount = @(1, [int]::MaxValue); MaxDeleteCount = @(1, [int]::MaxValue)
  }
  foreach ($name in $ranges.Keys) {
    $number = 0
    if (-not [int]::TryParse($Arguments[$name], [ref] $number) -or $number -lt $ranges[$name][0] -or $number -gt $ranges[$name][1]) {
      throw "Cannot verify integer runbook input '$name'. $DeviceCleanupMigration"
    }
  }
  if ([int] $Arguments.DeleteAfterDays -le [int] $Arguments.DisableAfterDays -or
      ([int] $Arguments.IntuneCheckInAttributeNumber -gt 0 -and [int] $Arguments.IntuneCheckInAttributeNumber -eq [int] $Arguments.DefenderCheckInAttributeNumber) -or
      $Arguments.DisableBatchOverrideCount -or -not (Test-DeviceCleanupSecretNamePrefix $Arguments.SecretNamePrefix) -or
      -not (Test-DeviceCleanupObjectId $Arguments.ExcludedDeviceGroupId) -or
      -not (Test-DeviceCleanupString $Arguments.KeyVaultName $Target.vault OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $Arguments.EnvironmentName $Target.environment OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupGuidMatch $Arguments.TenantId $Context.tenantId) -or
      -not (Test-DeviceCleanupString $Arguments.SubscriptionId $Context.subscriptionId OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $Arguments.ResourceGroupName $Target.resourceGroup OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $Arguments.AutomationAccountName $Target.automationAccount OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $Arguments.AutomationRunbookName $Target.runbook OrdinalIgnoreCase)) {
    throw "The exact runbook defaults or pins have unsafe limits, exclusions, or target settings. $DeviceCleanupMigration"
  }
}

function Resolve-DeviceCleanupScheduledArguments {
  param($Pins, $Defaults, $Context, $Target)

  $resolved = @{} + $defaults
  foreach ($name in $pins.Keys) {
    $value = $pins[$name]
    if (-not $defaults.ContainsKey($name) -or $null -eq $value -or ($value -isnot [string] -and $value -isnot [bool] -and $value -isnot [int] -and $value -isnot [long])) {
      throw "Unrecognized scheduled argument. Inspect the exact link and its published runbook. $DeviceCleanupMigration"
    }
    $resolved[$name] = ConvertTo-DeviceCleanupArgument $value
  }
  Assert-DeviceCleanupJobArguments $resolved $Context $target
  return $resolved
}

function Get-DeviceCleanupCadence {
  param($Schedule)
  if (-not $Schedule) { return }
  $p = $Schedule.properties
  if ($p.isEnabled -isnot [bool] -or -not $p.frequency -or -not $p.timeZone -or -not $p.startTime -or
      ($p.interval -isnot [long] -and $p.interval -isnot [int]) -or $p.interval -lt 1) {
    throw "The effective schedule cadence could not be established. $DeviceCleanupMigration"
  }
  return [ordered]@{
    enabled = $p.isEnabled; frequency = $p.frequency; interval = $p.interval; timeZone = $p.timeZone
    startTime = $p.startTime; expiryTime = $p.expiryTime; advancedSchedule = $p.advancedSchedule
  }
}

function Get-DeviceCleanupLocks {
  param($Context, $Target, [bool] $GroupExists)

  $locks = Invoke-DeviceCleanupAzureRead @('lock', 'list', '--subscription', $Context.subscriptionId)
  if ($locks -isnot [array]) { throw 'Could not verify inherited management locks.' }
  $subscriptionPrefix = "/subscriptions/$($Context.subscriptionId)/providers/Microsoft.Authorization/locks/"
  $locks = @($locks | Where-Object { -not $_.id -or $_.id.StartsWith($subscriptionPrefix, [StringComparison]::OrdinalIgnoreCase) })
  if ($GroupExists) {
    $groupLocks = Invoke-DeviceCleanupAzureRead @('lock', 'list', '--subscription', $Context.subscriptionId, '--resource-group', $Target.resourceGroup)
    if ($groupLocks -isnot [array]) { throw 'Could not verify the exact resource group locks.' }
    $locks += $groupLocks
  }
  $expected = "$($Target.resourceGroupId)/providers/Microsoft.Authorization/locks/resource-group-delete-lock"
  if ($locks.Count -gt 1 -or ($locks.Count -eq 1 -and (
      -not (Test-DeviceCleanupString $locks[0].id $expected OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $locks[0].level 'CanNotDelete' OrdinalIgnoreCase)))) {
    throw "Unexpected management lock. Inspect the exact locks before retrying. $DeviceCleanupMigration"
  }
  return $locks.Count -eq 1
}

function Get-DeviceCleanupReview {
  param($Context, $Intent, $Inventory)

  $target = $Inventory.target
  $assets = $Inventory.assets
  $values = $Intent.values
  $link = $Inventory.link
  $cadence = Get-DeviceCleanupCadence $assets.s
  $lockPresent = Get-DeviceCleanupLocks $Context $target ([bool] $assets.g)
  $effective = [ordered]@{}
  $publishedDefaults = [ordered]@{}
  $effectiveSources = [ordered]@{}
  $defaults = $null
  $published = $null
  $draft = $null
  $mode = if ($link) { 'linked' } elseif ($assets.g) { 'partial' } else { 'fresh' }

  if (-not $link) {
    foreach ($name in $DeviceCleanupSettings.Keys) {
      if ($values[$name]) { throw "Device writes requested in '$name' for an unlinked installation. Use the controlled maintenance procedure." }
    }
    if ($values.intuneDynamicGroupEnabled -or $values.defenderDynamicGroupEnabled -or $values.intuneDynamicGroupRule -or $values.defenderDynamicGroupRule -or
        -not $values.enableDeleteLock) {
      throw 'An unlinked installation requires derived groups off and the delete lock enabled.'
    }
    if ($assets.g -and -not (Test-DeviceCleanupString $assets.g.tags.'device-cleanup-inert-install' '1')) {
      throw "Missing link without retained inert installation evidence. Establish the former link, effective arguments and separate authorization for active restoration. $DeviceCleanupMigration"
    }
  }
  elseif (-not ($assets.t -and $assets.r -and $assets.s -and $assets.v) -or
      ($target.workflow -and -not $assets.w) -or $assets.r.properties.state -eq 'New') {
    throw "The existing link has missing or unknown dependencies. $DeviceCleanupMigration"
  }

  if ($assets.r.properties.state -in @('Published', 'Edit')) {
    $published = Get-DeviceCleanupRunbookContent $Context "$($target.runbookId)/content" -AllowMissing:($assets.r.properties.state -eq 'Edit' -and -not $link)
    if ($published) { $defaults = Get-DeviceCleanupLiteralDefaults $published }
    if ($assets.r.properties.state -eq 'Edit') {
      $draft = Get-DeviceCleanupRunbookContent $Context "$($target.runbookId)/draft/content"
      if ($link -and -not [string]::Equals($draft, $published, [StringComparison]::Ordinal)) {
        throw "An independent Automation draft already exists. Resolve it before republication. $DeviceCleanupMigration"
      }
      if (-not $defaults) { $defaults = Get-DeviceCleanupLiteralDefaults $draft }
    }
  }

  $job = [ordered]@{ KeyVaultName = $target.vault }
  foreach ($name in $DeviceCleanupJobInputs.Keys) { $job[$name] = ConvertTo-DeviceCleanupArgument $values[$DeviceCleanupJobInputs[$name]] }
  if ($defaults) {
    Assert-DeviceCleanupJobArguments $defaults $Context $target
    if (-not $link) {
      foreach ($name in $DeviceCleanupWritePins) {
        if ($defaults[$name] -ne $job[$name]) { throw "Missing link with active runbook defaults. Separately authorize any active restoration. $DeviceCleanupMigration" }
      }
    }
  }
  $notificationsEnabled = $values.logicAppNotificationsEnabled
  if ($link) {
    $pins = $link.properties.parameters
    $resolved = Resolve-DeviceCleanupScheduledArguments $pins $defaults $Context $target
    $notificationsEnabled = Test-DeviceCleanupString $resolved.NotificationsEnabled 'true' OrdinalIgnoreCase
    if ($notificationsEnabled) {
      if (-not $assets.w -or -not $resolved.NotificationCallbackUrl) {
        throw "The effective notification destination could not be verified. $DeviceCleanupMigration"
      }
      $callback = Get-DeviceCleanupNotificationCallback $Context $target
      if (-not [string]::Equals($resolved.NotificationCallbackUrl, $callback, [StringComparison]::Ordinal)) {
        throw "The effective notification destination differs from the verified workflow. $DeviceCleanupMigration"
      }
    }
    foreach ($name in $DeviceCleanupWritePins) {
      $requested = $values[$DeviceCleanupJobInputs[$name]]
      if ($requested -and (ConvertTo-DeviceCleanupArgument $requested) -ne $resolved[$name]) {
        throw "Requested '$name' differs from the effective link. Use controlled maintenance to change pins or defaults."
      }
    }
  }
  else { $resolved = $job }

  $groups = Get-DeviceCleanupGroups $values -Existing:([bool] $assets.g) -Effective $(if ($link) { $resolved })
  if (-not $link) {
    $job.ExcludedDeviceGroupId = $groups.exclusion.id
    if ($draft) {
      if (-not $job.ExcludedDeviceGroupId -or ($target.workflow -and -not $assets.w)) {
        throw "The Automation draft cannot be tied to the interrupted inert installation. $DeviceCleanupMigration"
      }
      $callback = if ($target.workflow) { Get-DeviceCleanupNotificationCallback $Context $target }
      $expectedDraft = New-DeviceCleanupInertRunbookContent $Context $target $values $job $callback
      if (-not [string]::Equals($draft, $expectedDraft, [StringComparison]::Ordinal)) {
        throw "An independent Automation draft already exists. Resolve it before inert repair. $DeviceCleanupMigration"
      }
    }
  }
  foreach ($name in @('KeyVaultName') + @($DeviceCleanupJobInputs.Keys) + @('ExcludedDeviceGroupId')) {
    $effective[$name] = $resolved[$name]
    if ($defaults) { $publishedDefaults[$name] = $defaults[$name] }
    $effectiveSources[$name] = if ($link -and $pins.ContainsKey($name)) { 'schedule-pin' }
      elseif ($link) { 'published-default' }
      elseif ($name -eq 'ExcludedDeviceGroupId') { 'verified-group-or-create' }
      elseif ($name -eq 'KeyVaultName') { 'target' }
      else { $Intent.sources[$DeviceCleanupJobInputs[$name]] }
  }
  $groupTargets = [ordered]@{}
  foreach ($role in $groups.Keys) {
    $groupTargets[$role] = [ordered]@{ name = $groups[$role].name; id = $groups[$role].id; rule = $groups[$role].rule }
  }
  $graphPermissions = @(Get-RequiredGraphPermissionNames -IntuneCheckInAttributeNumber ([int] $effective.IntuneCheckInAttributeNumber) `
    -PrimaryArchiveUserCollectionEnabled ($effective.PrimaryArchiveUserCollectionEnabled -eq 'true') -AdvancedHuntingEnabled ($effective.AdvancedHuntingEnabled -eq 'true'))
  $defenderPermissions = @()
  if ([int] $effective.DefenderCheckInAttributeNumber -gt 0) { $defenderPermissions = @('Machine.Read.All') }
  $plan = [ordered]@{
    schemaVersion = 3; mode = $mode; context = $Context; target = $target
    existingAssets = $Inventory.mask; managedIdentity = $assets.a.identity.principalId
    armInputs = $values; armInputSources = $Intent.sources
    cadence = if ($cadence) { $cadence } else {
      [ordered]@{ frequency = $values.cleanupScheduleFrequency; interval = $values.cleanupScheduleInterval; timeZone = $values.cleanupScheduleTimeZone
        startTime = $values.cleanupScheduleStartTime }
    }
    scheduleLinkId = if ($link) { $link.id } else { Get-DeviceCleanupNewLinkId $target }
    worker = if ($link) { $link.properties['runOn'] }
    omittedParameters = if ($link) { @($defaults.Keys | Where-Object { -not $pins.ContainsKey($_) } | Sort-Object) } else { @() }
    effective = $effective; effectiveSources = $effectiveSources; publishedDefaults = $publishedDefaults; groups = $groupTargets
    vaultRetentionInDays = if ($assets.v) { $assets.v.properties.softDeleteRetentionInDays } else { $values.retentionInDays }
    notificationEffects = [ordered]@{
      workflow = if (-not $link -or $notificationsEnabled) { $target.workflow }
      destination = if ($link -and $notificationsEnabled) { 'verified' }
        elseif (-not $link -and $target.workflow) { 'pending-provisioning' }
        else { 'disabled' }
      enabled = $notificationsEnabled
      onSuccess = if ($link) { $resolved.NotifyOnSuccess -eq 'true' } else { $values.logicAppNotifyOnSuccess }
      onFailure = if ($link) { $resolved.NotifyOnFailure -eq 'true' } else { $values.logicAppNotifyOnFailure }
      onNoAction = if ($link) { $resolved.NotifyOnNoAction -eq 'true' } else { $values.logicAppNotifyOnNoAction }
      downstreamForwarding = if ($assets.w -and (-not $link -or $notificationsEnabled)) { $assets.w.forward } else { $false }
    }
    graphPermissions = $graphPermissions; defenderPermissions = $defenderPermissions
    vaultGrants = @('Key Vault Secrets Officer on the managed identity', 'Key Vault Secrets User on the recovery group')
    deleteLock = [ordered]@{ present = $lockPresent; ensure = $values.enableDeleteLock }
    publication = if ($link) { 'preserve published defaults and existing link' } else { 'publish and verify before attaching inert schedule' }
  }
  $evidence = [ordered]@{
    plan = $plan
    link = Get-DeviceCleanupLinkSnapshot $link
    published = if ($published) { Get-DeviceCleanupHash $published }
    draft = if ($draft) { Get-DeviceCleanupHash $draft }
    renderedSource = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1')).Hash
  }
  $digest = Get-DeviceCleanupHash ($evidence | ConvertTo-Json -Depth 20 -Compress)
  $workflowName = if ($target.workflow) { $target.workflow } else { '-' }
  $plan.reviewReference = $digest, $Context.tenantId, $Context.subscriptionId, $Context.principalId, $Target.environment, $Target.location,
    $Target.resourceGroup, $Target.automationAccount, $Target.vault, $workflowName, $Inventory.mask -join ':'
  return @{ plan = $plan; groups = $groups; job = $job; published = $published; draft = $draft }
}

function Get-DeviceCleanupLinkSnapshot {
  param($Link, [switch] $AssociationOnly)
  if (-not $Link) { return }
  $snapshot = [ordered]@{ id = $Link.id; runbook = $Link.properties.runbook.name; schedule = $Link.properties.schedule.name; runOn = $Link.properties['runOn'] }
  if (-not $AssociationOnly) {
    $pins = [ordered]@{}
    foreach ($key in ($Link.properties.parameters.Keys | Sort-Object)) { $pins[$key.ToLowerInvariant()] = $Link.properties.parameters[$key] }
    $snapshot.pins = $pins
  }
  return $snapshot
}

function Get-DeviceCleanupNewLinkId {
  param($Target)
  $hash = Get-DeviceCleanupHash ("azd-device-cleanup/jobschedule/v1|$($Target.runbookId)|$($Target.scheduleId)".ToLowerInvariant())
  $id = $hash.Substring(0, 8) + '-' + $hash.Substring(8, 4) + '-8' + $hash.Substring(13, 3) + '-8' + $hash.Substring(17, 3) + '-' + $hash.Substring(20, 12)
  return "$($Target.automationAccountId)/jobSchedules/$id"
}

function Assert-DeviceCleanupLinkAndCadence {
  param($Inventory, $ExpectedCadence)
  $target = $Inventory.target
  $current = Get-DeviceCleanupScheduleLink $target.automationAccountId $target.runbook $target.schedule
  if (-not [string]::Equals(
      (Get-DeviceCleanupLinkSnapshot $current | ConvertTo-Json -Depth 12 -Compress),
      (Get-DeviceCleanupLinkSnapshot $Inventory.link | ConvertTo-Json -Depth 12 -Compress), [StringComparison]::Ordinal)) {
    throw "The schedule link or its pins changed after review. $DeviceCleanupMigration"
  }
  $schedule = Get-DeviceCleanupArmResource $target.scheduleId '2024-10-23'
  if (-not [string]::Equals(
      (Get-DeviceCleanupCadence $schedule | ConvertTo-Json -Depth 12 -Compress),
      ($ExpectedCadence | ConvertTo-Json -Depth 12 -Compress), [StringComparison]::Ordinal)) {
    throw "The schedule cadence changed after review. $DeviceCleanupMigration"
  }
}
