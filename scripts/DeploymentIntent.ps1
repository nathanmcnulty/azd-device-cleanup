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

$DeviceCleanupObjectIdPattern = '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$'
$DeviceCleanupMigration = 'Existing or partial deployment. Keep the existing schedule link intact. Follow docs/configuration.md#existing-deployments for a separately authorized migration or recovery.'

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
  $mappings = @{
    environmentName = 'AZURE_ENV_NAME'
    location = 'AZURE_LOCATION'
    reviewedPlan = 'DEVICE_CLEANUP_APPROVED_PLAN'
    provisioningPrincipalId = 'AZURE_PRINCIPAL_ID'
  }
  foreach ($name in $DeviceCleanupSettings.Keys) { $mappings[$name] = "DEVICE_CLEANUP_SET_$($DeviceCleanupSettings[$name])" }

  foreach ($name in $Configured.Keys) {
    if ($name -cnotin $Definitions.Keys) { throw "Unknown or incorrectly cased ARM parameter '$name'." }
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
    $isMapping = $mappings.ContainsKey($name) -and $entry.value -is [string] -and $entry.value -ceq $mapping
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
        if ($definition.type -eq 'bool' -and $value -cmatch '^(true|false)$') { $value = [bool]::Parse($value) }
        if ($definition.type -eq 'int' -and $value -match '^(?:[0-9]|1[0-5])$') { $value = [int] $value }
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
      'secureString' { $valid = $value -is [string] -and $value -ceq '' }
      default { $valid = $false }
    }
    if (-not $valid -or ($definition.allowedValues -and $value -cnotin $definition.allowedValues)) {
      throw "Invalid or unsupported value for ARM parameter '$name'. Check its type and supported range in infra/main.bicep."
    }
    $values[$name] = $value
    $sources[$name] = $source
  }
  if ($values.environmentName -cne $EnvironmentValues.AZURE_ENV_NAME -or $values.environmentName -cnotmatch '^[a-z0-9][a-z0-9-]{0,62}[a-z0-9]$|^[a-z0-9]$' -or
      $values.location -cne $EnvironmentValues.AZURE_LOCATION -or $values.location -cnotmatch '^[a-z0-9]+$') {
    throw 'Set an explicit AZURE_LOCATION and use the exact azd environment and location in ARM parameters.'
  }
  if ($values.intuneCheckInExtensionAttributeNumber -gt 0 -and
      $values.intuneCheckInExtensionAttributeNumber -eq $values.defenderCheckInExtensionAttributeNumber) {
    throw 'Select different extension attribute slots when both Intune and Defender enrichment are enabled.'
  }
  foreach ($name in @('exclusionDeviceGroupObjectId', 'recoveryGroupObjectId')) {
    if ($values[$name] -and $values[$name] -notmatch $DeviceCleanupObjectIdPattern) {
      throw "Specify the exact Entra group object ID for '$name'."
    }
  }
  if ($sources.cleanupScheduleStartTime -eq 'parameter-file' -and $values.cleanupScheduleStartTime -cnotmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$') {
    throw 'Use a UTC timestamp for cleanupScheduleStartTime.'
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
  if ($account.id -notmatch $DeviceCleanupObjectIdPattern -or $account.tenantId -notmatch $DeviceCleanupObjectIdPattern -or
      -not $account.user.name -or $account.environmentName -ne 'AzureCloud' -or $cloud.name -ne 'AzureCloud' -or
      $cloud.endpoints.resourceManager.TrimEnd('/') -ne 'https://management.azure.com' -or
      $env:AZURE_SUBSCRIPTION_ID -ne $account.id -or ($env:AZURE_TENANT_ID -and $env:AZURE_TENANT_ID -ne $account.tenantId)) {
    throw 'Set AZURE_SUBSCRIPTION_ID to the reviewed subscription and verify the azd and Azure CLI account, tenant and public cloud.'
  }
  $principal = switch ($account.user.type) {
    'user' { Invoke-DeviceCleanupAzureRead @('ad', 'signed-in-user', 'show', '--query', '{id:id}') }
    'servicePrincipal' { Invoke-DeviceCleanupAzureRead @('ad', 'sp', 'show', '--id', $account.user.name, '--query', '{id:id,appId:appId}') }
    default { throw 'Cannot verify the Azure CLI principal type.' }
  }
  if ($principal.id -notmatch $DeviceCleanupObjectIdPattern -or
      ($account.user.type -eq 'servicePrincipal' -and $principal.appId -ne $account.user.name) -or
      ($env:AZURE_PRINCIPAL_ID -and $env:AZURE_PRINCIPAL_ID -ne $principal.id)) {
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
  param($Context, $Values)

  $token = Get-DeviceCleanupNameToken $Context.subscriptionId $Values.environmentName $Values.location
  $group = if ($Values.resourceGroupName) { $Values.resourceGroupName } else { "rg-$($Values.environmentName)" }
  $account = if ($Values.automationAccountName) { $Values.automationAccountName } else { "aa-$($token.Substring(0, 20))" }
  $vault = if ($Values.keyVaultName) { $Values.keyVaultName } else { "kv-$($token.Substring(0, 21))" }
  $workflow = if ($Values.logicAppNotificationWorkflowName) { $Values.logicAppNotificationWorkflowName } else { "la-$($token.Substring(0, 20))-cleanup" }
  foreach ($name in @($group, $account, $vault, $workflow, $Values.automationRunbookName, $Values.automationScheduleName, $Values.automationRuntimeEnvironmentName)) {
    if ($name -cnotmatch '^[a-zA-Z0-9_][a-zA-Z0-9_.()-]{0,89}$' -or $name.EndsWith('.')) { throw 'Invalid or empty ARM resource name in the deployment target.' }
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
  $url = "https://management.azure.com${root}?api-version=2024-10-23"
  $visited = @{}
  $links = @()
  while ($url) {
    $uri = [uri] $url
    if ($uri.GetLeftPart([System.UriPartial]::Authority) -ne 'https://management.azure.com' -or
        $uri.AbsolutePath -ne $root -or $visited.ContainsKey($url)) {
      throw "Unexpected Automation link collection or pagination. $DeviceCleanupMigration"
    }
    $visited[$url] = $true
    $page = Invoke-DeviceCleanupAzureRead @('rest', '--method', 'get', '--url', $url)
    if ($page.value -isnot [array]) { throw "Could not verify the Automation links. $DeviceCleanupMigration" }
    foreach ($entry in $page.value) {
      if (-not $entry.properties.runbook.name -or -not $entry.properties.schedule.name) {
        throw "An Automation link has an unknown runbook or schedule. $DeviceCleanupMigration"
      }
      if ($entry.properties.runbook.name -eq $RunbookName -or $entry.properties.schedule.name -eq $ScheduleName) {
        $links += $entry
      }
    }
    $url = $page['nextLink']
  }
  if ($links.Count -eq 0) { return }
  if ($links.Count -ne 1 -or $links[0].properties.schedule.name -ne $ScheduleName -or $links[0].properties.runbook.name -ne $RunbookName -or
      $links[0].id -notmatch ('^' + [regex]::Escape($root) + '/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')) {
    throw "Unexpected or competing Automation links. $DeviceCleanupMigration"
  }
  $link = $links[0]
  $rawParameters = $link.properties.parameters
  if ($rawParameters -isnot [System.Collections.IDictionary]) { throw "Automation link parameters are unknown. $DeviceCleanupMigration" }
  $parameters = @{}
  foreach ($key in $rawParameters.Keys) {
    if ($parameters.ContainsKey($key)) { throw "Duplicate Automation schedule parameter. $DeviceCleanupMigration" }
    $parameters[$key] = $rawParameters[$key]
  }
  if ($parameters.ContainsKey('DisableBatchOverrideCount')) { throw "Schedule link '$($link.id)' pins the one-off DisableBatchOverrideCount. $DeviceCleanupMigration" }
  $link.properties.parameters = $parameters
  return $link
}

function Get-DeviceCleanupLinkEvidence {
  param($Link)

  if (-not $Link) { return }
  $evidence = [ordered]@{ id = $Link.id }
  foreach ($key in @('DisableEnabled', 'DeleteEnabled', 'IntuneCheckInAttributeNumber', 'DefenderCheckInAttributeNumber',
                    'DisableAfterDays', 'DeleteAfterDays', 'MaxDisableCount', 'MaxDeleteCount', 'ExcludedDeviceGroupId')) {
    $value = $Link.properties.parameters[$key]
    $evidence[$key] = if ($value -is [string] -and $value -match '^(true|false|[0-9]+|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})$') { $value }
    elseif ($value -is [bool] -or $value -is [int] -or $value -is [long]) { $value } else { $null }
  }
  return $evidence
}

function Get-DeviceCleanupGroups {
  param($Values)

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

  foreach ($source in @('Intune', 'Defender')) {
    $slot = $Values["${source}CheckInExtensionAttributeNumber"]
    $rule = $Values["${source}DynamicGroupRule"]
    if ($Values["${source}DynamicGroupEnabled"] -and ($slot -gt 0 -or $rule)) {
      if (-not $rule) { $rule = "device.extensionAttribute$slot -startsWith `"Stale|`"" }
      $name = $Values["${source}DynamicGroupName"]
      if (-not $name) { $name = "$environment - $source stale devices" }
      $groups[$source.ToLowerInvariant()] = @{
        name = $name
        rule = $rule
        description = "Managed by azd-device-cleanup environment '$environment'. Default purpose: devices whose ${source}-derived extension attribute is stale. Membership rule: $rule"
      }
    }
  }

  $names = @{}
  $ids = @{}
  $graph = 'https://graph.microsoft.com/v1.0/groups'
  $select = 'id,displayName,securityEnabled,mailEnabled,groupTypes'
  foreach ($role in $groups.Keys) {
    $group = $groups[$role]
    if ($group.id) {
      $record = Invoke-DeviceCleanupAzureRead @('rest', '--method', 'get', '--url', "$graph/$($group.id)?`$select=$select")
      if ($record.id -ne $group.id -or $record.securityEnabled -ne $true -or $record.mailEnabled -ne $false -or
          $record.groupTypes -isnot [array] -or $record.groupTypes.Count -ne 0 -or
          ($group.name -and $group.name -ne $record.displayName)) {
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
      if ($result.value -isnot [array] -or $result.'@odata.nextLink' -or $result.value.Count -ne 0) {
        throw "The $role name '$($group.name)' is already in use or its uniqueness is unknown. For an assigned group, specify its reviewed object ID, or choose a unique name."
      }
    }
    if (-not $group.name -or $names.ContainsKey($group.name)) { throw 'Entra group names must identify distinct group targets.' }
    $names[$group.name] = $role
  }
  return $groups
}

function Get-DeviceCleanupPlan {
  param($Context, $Intent, $Target, $Groups)

  $groupTargets = [ordered]@{}
  foreach ($role in $Groups.Keys) {
    $groupTargets[$role] = [ordered]@{ name = $Groups[$role].name; id = $Groups[$role].id }
  }
  $plan = [ordered]@{
    context = $Context
    target = $Target
    parameters = $Intent.values
    groups = $groupTargets
    templateHash = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot '../infra/main.json')).Hash
    runbookHash = (Get-FileHash -LiteralPath (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1')).Hash
  }
  $plan.fingerprint = Get-DeviceCleanupHash ($plan | ConvertTo-Json -Depth 8 -Compress)
  $plan.approval = $plan.fingerprint, $Context.tenantId, $Context.subscriptionId, $Context.principalId, $Target.environment, $Target.location, $Target.resourceGroup -join ':'
  $plan.sources = $Intent.sources
  $plan.effects = @('deploy Azure resources', 'grant managed identity API and Key Vault permissions', 'configure Entra groups and recovery access', 'publish and link the scheduled runbook')
  return $plan
}

function Assert-DeviceCleanupApproval {
  param($Plan, $Approval)

  if ($Plan.approval -cne $Approval) {
    throw 'Review DEVICE_CLEANUP_PLAN, then set DEVICE_CLEANUP_APPROVED_PLAN to its exact approval value in the selected azd environment before provisioning. A changed plan requires a new review.'
  }
}

function Assert-DeviceCleanupLocks {
  param($Context, $Target, [switch] $BeforeArm, [switch] $ExpectDeleteLock)

  $arguments = @('lock', 'list', '--subscription', $Context.subscriptionId)
  if (-not $BeforeArm) { $arguments += @('--resource-group', $Target.resourceGroup) }
  $locks = Invoke-DeviceCleanupAzureRead $arguments
  if ($locks -isnot [array]) { throw "Unable to verify the management locks. $DeviceCleanupMigration" }
  $subscriptionPrefix = "/subscriptions/$($Context.subscriptionId)/providers/Microsoft.Authorization/locks/"
  if ($BeforeArm) {
    $locks = @($locks | Where-Object { -not $_.id -or $_.id.StartsWith($subscriptionPrefix, [StringComparison]::OrdinalIgnoreCase) })
  }
  else {
    # Group-scoped listing alone does not establish inherited subscription locks.
    $subscriptionLocks = Invoke-DeviceCleanupAzureRead @('lock', 'list', '--subscription', $Context.subscriptionId)
    if ($subscriptionLocks -isnot [array]) { throw "Unable to verify inherited management locks. $DeviceCleanupMigration" }
    $locks = @($locks) + @($subscriptionLocks | Where-Object { -not $_.id -or $_.id.StartsWith($subscriptionPrefix, [StringComparison]::OrdinalIgnoreCase) })
  }
  $expectedId = "$($Target.resourceGroupId)/providers/Microsoft.Authorization/locks/resource-group-delete-lock"
  if (($ExpectDeleteLock -and ($locks.Count -ne 1 -or $locks[0].id -ne $expectedId -or $locks[0].level -ne 'CanNotDelete')) -or
      (-not $ExpectDeleteLock -and $locks.Count -ne 0)) {
    throw "The management locks differ from the expected fresh deployment state. $DeviceCleanupMigration"
  }
}

function Assert-DeviceCleanupFreshTarget {
  param($Context, $Target, $Intent)

  $groups = Invoke-DeviceCleanupAzureRead @('group', 'list', '--subscription', $Context.subscriptionId)
  if ($groups -isnot [array]) { throw 'Could not verify resource group ownership in the selected subscription.' }
  $matching = @($groups | Where-Object { $_.name -eq $Target.resourceGroup -or $_.tags.'azd-env-name' -eq $Target.environment })
  if ($matching.Count -eq 0) {
    $exists = Invoke-DeviceCleanupAzureRead @('group', 'exists', '--subscription', $Context.subscriptionId, '--name', $Target.resourceGroup)
    if ($exists -isnot [bool] -or $exists) { throw "The exact target group is present or its absence is unknown. $DeviceCleanupMigration" }
    return
  }
  if ($matching.Count -ne 1 -or $matching[0].id -ne $Target.resourceGroupId -or
      $matching[0].location -ne $Target.location -or $matching[0].tags.'azd-env-name' -ne $Target.environment -or
      $matching[0].tags.purpose -ne 'device-cleanup') {
    throw "The selected target diverges from existing resources or ownership is ambiguous. $DeviceCleanupMigration"
  }

  $accounts = Invoke-DeviceCleanupAzureRead @('resource', 'list', '--subscription', $Context.subscriptionId, '--resource-group', $Target.resourceGroup, '--resource-type', 'Microsoft.Automation/automationAccounts')
  if ($accounts -isnot [array] -or $accounts.Count -ne 1) { throw "Cannot identify the exact existing Automation account. $DeviceCleanupMigration" }
  $account = $accounts[0]
  if ($account.id -ne "$($Target.resourceGroupId)/providers/Microsoft.Automation/automationAccounts/$($account.name)" -or
      $account.name -notmatch '^[a-zA-Z0-9-]+$' -or $account.location -ne $Target.location -or
      $account.tags.'azd-env-name' -ne $Target.environment -or $account.tags.purpose -ne 'device-cleanup' -or
      ($Intent.values.automationAccountName -and $account.name -ne $Target.automationAccount)) {
    throw "The existing Automation account differs from the selected target or its ownership is unknown. $DeviceCleanupMigration"
  }
  $link = Get-DeviceCleanupScheduleLink $account.id $Target.runbook $Target.schedule
  $record = [ordered]@{
    schemaVersion = 2
    status = 'blocked'
    context = $Context
    resourceGroupId = $Target.resourceGroupId
    automationAccountId = $account.id
    runbook = $Target.runbook
    schedule = $Target.schedule
    observedLink = Get-DeviceCleanupLinkEvidence $link
  }
  Write-Host ('DEVICE_CLEANUP_PLAN ' + ($record | ConvertTo-Json -Depth 6 -Compress))
  throw $DeviceCleanupMigration
}

function Assert-DeviceCleanupArmOutputs {
  param($Outputs, $Context, $Target, $Intent, $Fingerprint, $DeploymentName)

  if ($Outputs.DEVICE_CLEANUP_ARM_SCOPE_MATCHED.value -isnot [bool] -or -not $Outputs.DEVICE_CLEANUP_ARM_SCOPE_MATCHED.value) {
    throw 'ARM rejected the approved scope. Verify the azd principal, tenant, subscription, environment, location and resource group.'
  }
  $values = $Intent.values
  $expected = [ordered]@{
    AZURE_SUBSCRIPTION_ID = $Context.subscriptionId
    AZURE_TENANT_ID = $Context.tenantId
    DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID = $Context.principalId
    DEVICE_CLEANUP_DEPLOYMENT_NAME = $DeploymentName
    DEVICE_CLEANUP_REVIEWED_PLAN = $Fingerprint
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
  foreach ($key in $expected.Keys) {
    $output = $Outputs[$key].value
    if ($output -isnot [string] -or $output -cne $expected[$key]) {
      throw "ARM output '$key' differs from DEVICE_CLEANUP_PLAN. Stop and inspect the exact deployment before any post-provision changes."
    }
  }
}

function Get-DeviceCleanupArmRecord {
  param($Context, $Target, [string] $DeploymentName)

  if ($DeploymentName -cnotmatch '^[a-zA-Z0-9_.()-]{1,64}$') { throw 'The ARM deployment name was not supplied by azd.' }
  $deployment = Invoke-DeviceCleanupAzureRead @('deployment', 'sub', 'show', '--subscription', $Context.subscriptionId, '--name', $DeploymentName, '--query', '{id:id,location:location,state:properties.provisioningState,outputs:properties.outputs}')
  if ($deployment.id -ne "/subscriptions/$($Context.subscriptionId)/providers/Microsoft.Resources/deployments/$DeploymentName" -or
      $deployment.location -ne $Target.location -or $deployment.state -ne 'Succeeded' -or $deployment.outputs -isnot [System.Collections.IDictionary]) {
    throw 'The exact successful ARM deployment and its outputs could not be verified.'
  }
  return $deployment.outputs
}

function Get-DeviceCleanupArmResource {
  param($Id, $ApiVersion, [string] $Query)

  $arguments = @('rest', '--method', 'get', '--url', "https://management.azure.com${Id}?api-version=$ApiVersion")
  if ($Query) { $arguments += @('--query', $Query) }
  $resource = Invoke-DeviceCleanupAzureRead $arguments
  if ($resource.id -ne $Id) { throw "ARM resource ID differs from the reviewed '$Id'." }
  return $resource
}

function Assert-DeviceCleanupOwnership {
  param($Resource, $Target, $Fingerprint, $DeploymentName)

  if ($Resource.tags.'azd-env-name' -cne $Target.environment -or $Resource.tags.purpose -cne 'device-cleanup' -or
      $Resource.location -ne $Target.location -or $Resource.tags.'device-cleanup-deployment' -cne $DeploymentName -or
      $Resource.tags.'device-cleanup-plan' -cne $Fingerprint) {
    throw "ARM ownership, location or deployment stamp differs for '$($Resource.id)'."
  }
}

function Assert-DeviceCleanupResourceTargets {
  param($Context, $Target, $Values, $Outputs, $Fingerprint, $DeploymentName)

  $group = Get-DeviceCleanupArmResource $Target.resourceGroupId '2024-03-01'
  $account = Get-DeviceCleanupArmResource $Target.automationAccountId '2024-10-23'
  $vault = Get-DeviceCleanupArmResource $Target.vaultId '2023-07-01'
  foreach ($resource in @($group, $account, $vault)) {
    Assert-DeviceCleanupOwnership $resource $Target $Fingerprint $DeploymentName
  }
  $principalId = $Outputs.AUTOMATION_ACCOUNT_PRINCIPAL_ID.value
  if ($account.identity.type -ne 'SystemAssigned' -or $account.identity.tenantId -ne $Context.tenantId -or
      $principalId -notmatch $DeviceCleanupObjectIdPattern -or $principalId -ne $account.identity.principalId) {
    throw 'The Automation managed identity differs from the exact ARM account and tenant.'
  }
  if ($vault.properties.tenantId -ne $Context.tenantId -or $vault.properties.enableRbacAuthorization -ne $true -or
      $vault.properties.enablePurgeProtection -ne $true -or $vault.properties.softDeleteRetentionInDays -ne $Values.retentionInDays) {
    throw 'The archive vault has a different tenant or protection configuration.'
  }
  if ($Target.workflowId) {
    $workflow = Get-DeviceCleanupArmResource $Target.workflowId '2019-05-01' '{id:id,tags:tags,location:location,state:properties.state,forward:properties.parameters.forwardNotifications.value}'
    Assert-DeviceCleanupOwnership $workflow $Target $Fingerprint $DeploymentName
    if ($workflow.state -ne 'Enabled' -or $workflow.forward -ne $false) { throw 'The notification workflow differs from the reviewed configuration.' }
  }
  $runtime = Get-DeviceCleanupArmResource $Target.runtimeId '2024-10-23'
  $runbook = Get-DeviceCleanupArmResource $Target.runbookId '2024-10-23'
  if ($runtime.properties.runtime.language -ne 'PowerShell' -or $runtime.properties.runtime.version -ne '7.6' -or
      $runbook.properties.runtimeEnvironment -ne $Target.runtime -or $runbook.properties.state -ne 'New') {
    throw "The Automation runtime or runbook differs from the expected fresh state. $DeviceCleanupMigration"
  }
  Assert-DeviceCleanupSchedule $Target $Values $Outputs
  return $principalId
}

function Assert-DeviceCleanupSchedule {
  param($Target, $Values, $Outputs)

  $schedule = Get-DeviceCleanupArmResource $Target.scheduleId '2024-10-23'
  $start = [datetimeoffset] $Outputs.CLEANUP_SCHEDULE_START_TIME.value
  if ($start -le [datetimeoffset]::UtcNow.AddMinutes(1) -or -not $schedule.properties.startTime -or
      [datetimeoffset] $schedule.properties.startTime -ne $start -or $schedule.properties.isEnabled -ne $true -or
      $schedule.properties.frequency -ne $Values.cleanupScheduleFrequency -or $schedule.properties.interval -ne $Values.cleanupScheduleInterval -or
      $schedule.properties.timeZone -ne $Values.cleanupScheduleTimeZone -or -not $schedule.properties.nextRun -or
      [datetimeoffset] $schedule.properties.nextRun -le [datetimeoffset]::UtcNow.AddMinutes(1)) {
    throw "The schedule differs from the reviewed cadence or its next run is too close to verify safely. $DeviceCleanupMigration"
  }
}

function Assert-DeviceCleanupNoLink {
  param($Target)

  if (Get-DeviceCleanupScheduleLink $Target.automationAccountId $Target.runbook $Target.schedule) {
    throw "A schedule link already exists or appeared during provisioning. $DeviceCleanupMigration"
  }
}

function Assert-DeviceCleanupCreatedLink {
  param($Link, $Id, $Parameters)

  if ($Link.id -ne $Id -or $Link.properties.runOn -or $Link.properties.parameters.Count -ne $Parameters.Count) {
    throw "Automation did not return exactly the new schedule link and reviewed parameters. $DeviceCleanupMigration"
  }
  foreach ($key in $Parameters.Keys) {
    $value = $Link.properties.parameters[$key]
    if ($value -isnot [string] -or $value -ne $Parameters[$key]) {
      throw "The scheduled argument '$key' differs from the reviewed value. $DeviceCleanupMigration"
    }
  }
}
