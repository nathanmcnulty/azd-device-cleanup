$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PermissionRequirements.ps1')
. (Join-Path $PSScriptRoot 'DeploymentIntent.ps1')

function Assert-NativeCommandSucceeded {
  param(
    [Parameter(Mandatory = $true)]
    [string] $Description
  )

  if ($LASTEXITCODE -ne 0) {
    throw "$Description failed with exit code $LASTEXITCODE."
  }
}

function Get-GraphAccessToken {
  $token = az account get-access-token --subscription $context.subscriptionId --resource-type ms-graph --query accessToken --output tsv --only-show-errors
  Assert-NativeCommandSucceeded -Description 'Obtaining the Graph token for the verified subscription'
  return $token
}

function Invoke-GraphJson {
  param(
    [Parameter(Mandatory = $true)]
    [string] $Method,
    [Parameter(Mandatory = $true)]
    [string] $Url,
    [object] $Body
  )

  $headers = @{
    Authorization = "Bearer $(Get-GraphAccessToken)"
    'Content-Type' = 'application/json'
  }

  $request = @{
    Method = $Method
    Uri = $Url
    Headers = $headers
    ErrorAction = 'Stop'
  }

  if ($PSBoundParameters.ContainsKey('Body')) {
    $request.Body = $Body | ConvertTo-Json -Depth 10 -Compress
  }

  Invoke-RestMethod @request
}

function Get-ArmAccessToken {
  $token = az account get-access-token --subscription $context.subscriptionId --resource https://management.azure.com/ --query accessToken --output tsv --only-show-errors
  Assert-NativeCommandSucceeded -Description 'Obtaining the ARM token for the verified subscription'
  return $token
}

function Get-LogicAppCallbackUrl {
  param(
    [Parameter(Mandatory = $true)]
    [string] $SubscriptionId,
    [Parameter(Mandatory = $true)]
    [string] $ResourceGroupName,
    [Parameter(Mandatory = $true)]
    [string] $WorkflowName
  )

  $url = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Logic/workflows/$WorkflowName/triggers/manual/listCallbackUrl?api-version=2019-05-01"
  $response = az rest --method post --url $url --query '{value:value}' --output json --only-show-errors | ConvertFrom-Json
  Assert-NativeCommandSucceeded -Description 'Resolving the verified notification callback'
  if ($null -eq $response -or [string]::IsNullOrWhiteSpace($response.value)) {
    throw "Unable to resolve the callback URL for Logic App workflow '$WorkflowName'."
  }

  return $response.value
}

function Get-GroupMailNickname {
  param(
    [Parameter(Mandatory = $true)]
    [string] $DisplayName
  )

  $nickname = $DisplayName.ToLowerInvariant() -replace '[^a-z0-9]', '-'
  $nickname = $nickname -replace '-{2,}', '-'
  $nickname = $nickname.Trim('-')
  if ([string]::IsNullOrWhiteSpace($nickname)) {
    $nickname = 'device-cleanup-group'
  }

  if ($nickname.Length -gt 64) {
    $nickname = $nickname.Substring(0, 64).Trim('-')
  }

  if ([string]::IsNullOrWhiteSpace($nickname)) {
    return 'device-cleanup-group'
  }

  return $nickname
}

function Ensure-DeleteLock {
  param(
    [Parameter(Mandatory = $true)]
    [string] $SubscriptionId,
    [Parameter(Mandatory = $true)]
    [string] $ResourceGroupName
  )

  $headers = @{
    Authorization = "Bearer $(Get-ArmAccessToken)"
    'Content-Type' = 'application/json'
  }

  $body = @{
    properties = @{
      level = 'CanNotDelete'
      notes = 'Protects device cleanup resources from accidental deletion. Remove this lock before running azd down.'
    }
  } | ConvertTo-Json -Depth 10 -Compress

  Invoke-RestMethod `
    -Method 'PUT' `
    -Uri "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Authorization/locks/resource-group-delete-lock?api-version=2020-05-01" `
    -Headers $headers `
    -Body $body `
    -ErrorAction Stop | Out-Null
}

function Get-ServicePrincipalInfo {
  param(
    [Parameter(Mandatory = $true)]
    [string] $AppId
  )

  $servicePrincipal = az ad sp show --id $AppId --query '{id:id,appId:appId,displayName:displayName,appRoles:appRoles}' --output json --only-show-errors | ConvertFrom-Json
  Assert-NativeCommandSucceeded -Description "Resolving application '$AppId'"
  if ($servicePrincipal.appId -ne $AppId -or $servicePrincipal.id -notmatch $DeviceCleanupObjectIdPattern) {
    throw "Could not resolve service principal for appId '$AppId'."
  }

  return $servicePrincipal
}

function Ensure-AppRoleAssignments {
  param(
    [Parameter(Mandatory = $true)]
    [string] $PrincipalId,
    [Parameter(Mandatory = $true)]
    [object] $ResourceServicePrincipal,
    [Parameter(Mandatory = $true)]
    [string[]] $PermissionNames,
    [Parameter(Mandatory = $true)][AllowEmptyCollection()]
    [System.Collections.ArrayList] $ExistingAssignments
  )

  foreach ($permissionName in $PermissionNames) {
    $appRole = $ResourceServicePrincipal.appRoles | Where-Object {
      $_.value -eq $permissionName -and $_.allowedMemberTypes -contains 'Application'
    } | Select-Object -First 1

    if (-not $appRole) {
      throw "Could not resolve app role '$permissionName' on resource '$($ResourceServicePrincipal.displayName)'."
    }

    $alreadyAssigned = $ExistingAssignments | Where-Object {
      $_.resourceId -eq $ResourceServicePrincipal.id -and $_.appRoleId -eq $appRole.id
    } | Select-Object -First 1

    if ($alreadyAssigned) {
      Write-Host "App role already assigned: $($ResourceServicePrincipal.displayName) / $permissionName"
      continue
    }

    $body = @{
      principalId = $PrincipalId
      resourceId  = $ResourceServicePrincipal.id
      appRoleId   = $appRole.id
    }

    Invoke-GraphJson `
      -Method 'POST' `
      -Url "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalId/appRoleAssignments" `
      -Body $body | Out-Null

    [void] $ExistingAssignments.Add([pscustomobject]@{
        resourceId = $ResourceServicePrincipal.id
        appRoleId = $appRole.id
      })

    Write-Host "Assigned app role: $($ResourceServicePrincipal.displayName) / $permissionName"
  }
}

function New-DeviceCleanupGroup {
  param($Group)

  if ($Group.id) { return $Group.id }
  $body = @{
    displayName = $Group.name
    description = $Group.description
    mailNickname = Get-GroupMailNickname $Group.name
    mailEnabled = $false
    securityEnabled = $true
  }
  if ($Group.rule) {
    $body.groupTypes = @('DynamicMembership')
    $body.membershipRule = $Group.rule
    $body.membershipRuleProcessingState = 'On'
  }
  $created = Invoke-GraphJson -Method 'POST' -Url 'https://graph.microsoft.com/v1.0/groups' -Body $body
  if ($created.id -notmatch $DeviceCleanupObjectIdPattern -or $created.displayName -ne $Group.name -or $created.description -ne $Group.description -or
      $created.securityEnabled -ne $true -or $created.mailEnabled -ne $false -or
      ($Group.rule -and ($created.groupTypes -notcontains 'DynamicMembership' -or $created.membershipRule -ne $Group.rule -or $created.membershipRuleProcessingState -ne 'On')) -or
      (-not $Group.rule -and $created.groupTypes.Count -ne 0)) {
    throw "Could not verify the created Entra group '$($Group.name)'. $DeviceCleanupMigration"
  }
  return $created.id
}

function Ensure-DeviceCleanupVaultRole {
  param($SubscriptionId, $VaultId, $ObjectId, $PrincipalType, $Role)

  $existing = az role assignment list --subscription $SubscriptionId --assignee-object-id $ObjectId --scope $VaultId --role $Role --query '[0].id' --output tsv --only-show-errors
  Assert-NativeCommandSucceeded -Description "Checking '$Role' on the reviewed archive vault"
  if (-not $existing) {
    az role assignment create --subscription $SubscriptionId --assignee-object-id $ObjectId --assignee-principal-type $PrincipalType --scope $VaultId --role $Role --only-show-errors --output none
    Assert-NativeCommandSucceeded -Description "Assigning '$Role' on the reviewed archive vault"
  }
}

function Invoke-DeviceCleanupAutomationWrite {
  param($Path, $Method, $Body, $ContentType = 'application/json')

  $headers = @{ Authorization = "Bearer $(Get-ArmAccessToken)" }
  $request = @{
    Uri = "https://management.azure.com${Path}?api-version=2024-10-23"
    Method = $Method
    Headers = $headers
    MaximumRedirection = 0
  }
  if ($null -ne $Body) {
    $request.Body = $Body
    $request.ContentType = $ContentType
  }
  try {
    $response = Invoke-WebRequest @request
    if ($response.StatusCode -ne 202) { return }
    $location = [uri] @($response.Headers.Location)[0]
    if ($location.GetLeftPart([System.UriPartial]::Authority) -ne 'https://management.azure.com' -or
        -not $location.AbsolutePath.StartsWith("$Path/operationResults/", [StringComparison]::OrdinalIgnoreCase)) {
      throw 'Unexpected Automation operation status URL.'
    }
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
      Start-Sleep -Seconds 5
      $response = Invoke-WebRequest -Uri $location -Headers $headers -MaximumRedirection 0
      if ($response.StatusCode -ne 202) { return }
    }
    throw 'Automation operation completion could not be confirmed.'
  }
  catch {
    # Suppress request/response details, which can contain rendered runbook content.
    throw "Automation could not confirm the requested operation at '$Path'. $DeviceCleanupMigration"
  }
}

function Assert-DeviceCleanupRunbookContent {
  param($Path, [string] $Expected)

  $headers = @{ Authorization = "Bearer $(Get-ArmAccessToken)" }
  try {
    $response = Invoke-WebRequest -Uri "https://management.azure.com${Path}?api-version=2024-10-23" -Headers $headers -MaximumRedirection 0
    $actual = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string] $response.Content }
    if ($actual.Replace("`r`n", "`n") -cne $Expected.Replace("`r`n", "`n")) { throw 'Unexpected runbook content.' }
  }
  catch {
    throw "Runbook content could not be verified at '$Path'. $DeviceCleanupMigration"
  }
}

$context = Get-DeviceCleanupContext
$parameterFiles = Read-DeviceCleanupParameters
$intent = Resolve-DeviceCleanupParameters $parameterFiles.definitions $parameterFiles.configured ([Environment]::GetEnvironmentVariables())
$values = $intent.values
$target = Get-DeviceCleanupTarget $context $values
$deploymentName = $env:DEVICE_CLEANUP_DEPLOYMENT_NAME
$outputs = Get-DeviceCleanupArmRecord $context $target $deploymentName
$groups = Get-DeviceCleanupGroups $values
$plan = Get-DeviceCleanupPlan $context $intent $target $groups
Assert-DeviceCleanupApproval $plan $env:DEVICE_CLEANUP_APPROVED_PLAN
Assert-DeviceCleanupArmOutputs $outputs $context $target $intent $plan.fingerprint $deploymentName
$principalId = Assert-DeviceCleanupResourceTargets $context $target $values $outputs $plan.fingerprint $deploymentName
Assert-DeviceCleanupLocks $context $target
Assert-DeviceCleanupNoLink $target

$principal = Invoke-DeviceCleanupAzureRead @('ad', 'sp', 'show', '--id', $principalId, '--query', '{id:id,type:servicePrincipalType}')
if ($principal.id -ne $principalId -or $principal.type -ne 'ManagedIdentity') {
  throw 'Entra did not return the exact system-assigned managed identity.'
}
$graphSp = Get-ServicePrincipalInfo -AppId '00000003-0000-0000-c000-000000000000'
$defenderSp = if ($values.defenderCheckInExtensionAttributeNumber -gt 0) {
  Get-ServicePrincipalInfo -AppId 'fc780465-2017-40d4-a0c5-307022471b92'
}
$existingAssignments = [System.Collections.ArrayList]::new()
$assignmentList = Invoke-GraphJson -Method 'GET' -Url "https://graph.microsoft.com/v1.0/servicePrincipals/$principalId/appRoleAssignments"
if ($null -eq $assignmentList.value -or $assignmentList.'@odata.nextLink' -or $assignmentList.value.Count -ne 0) {
  throw "Existing or unknown app-role assignments on the expected fresh identity. $DeviceCleanupMigration"
}

$callbackUrl = ''
if ($target.workflow) {
  $callbackUrl = Get-LogicAppCallbackUrl -SubscriptionId $context.subscriptionId -ResourceGroupName $target.resourceGroup -WorkflowName $target.workflow
}

# Revalidate the preconditions after all slow reads, before the first mutation.
$verifiedPrincipalId = Assert-DeviceCleanupResourceTargets $context $target $values $outputs $plan.fingerprint $deploymentName
if ($verifiedPrincipalId -ne $principalId) { throw 'The Automation managed identity changed before provisioning.' }
$groups = Get-DeviceCleanupGroups $values
$plan = Get-DeviceCleanupPlan $context $intent $target $groups
Assert-DeviceCleanupApproval $plan $env:DEVICE_CLEANUP_APPROVED_PLAN
Assert-DeviceCleanupLocks $context $target
Assert-DeviceCleanupNoLink $target

if ($values.enableDeleteLock) {
  Ensure-DeleteLock -SubscriptionId $context.subscriptionId -ResourceGroupName $target.resourceGroup
  Assert-DeviceCleanupLocks $context $target -ExpectDeleteLock
}
$groupIds = @{}
foreach ($key in $groups.Keys) { $groupIds[$key] = New-DeviceCleanupGroup $groups[$key] }

Ensure-DeviceCleanupVaultRole $context.subscriptionId $target.vaultId $principalId ServicePrincipal 'Key Vault Secrets Officer'
Ensure-DeviceCleanupVaultRole $context.subscriptionId $target.vaultId $groupIds.recovery Group 'Key Vault Secrets User'
$graphPermissionNames = @(Get-RequiredGraphPermissionNames -IntuneCheckInAttributeNumber $values.intuneCheckInExtensionAttributeNumber `
  -PrimaryArchiveUserCollectionEnabled $values.primaryArchiveUserCollectionEnabled -AdvancedHuntingEnabled $values.advancedHuntingEnabled)
Ensure-AppRoleAssignments -PrincipalId $principalId -ResourceServicePrincipal $graphSp -PermissionNames $graphPermissionNames -ExistingAssignments $existingAssignments
if ($defenderSp) {
  Ensure-AppRoleAssignments -PrincipalId $principalId -ResourceServicePrincipal $defenderSp -PermissionNames @('Machine.Read.All') -ExistingAssignments $existingAssignments
}

$jobParameters = @{
  KeyVaultName = $target.vault
  SecretNamePrefix = $values.secretNamePrefix
  DisableAfterDays = [string] $values.deviceDisableAfterDays
  DeleteAfterDays = [string] $values.deviceDeleteAfterDays
  MaxDisableCount = [string] $values.maxDisableCount
  MaxDeleteCount = [string] $values.maxDeleteCount
  DisableEnabled = $outputs.DEVICE_DISABLE_ENABLED.value
  DeleteEnabled = $outputs.DEVICE_DELETE_ENABLED.value
  IntuneCheckInAttributeNumber = $outputs.INTUNE_CHECKIN_ATTRIBUTE_NUMBER.value
  DefenderCheckInAttributeNumber = $outputs.DEFENDER_CHECKIN_ATTRIBUTE_NUMBER.value
  PrimaryArchiveUserCollectionEnabled = $outputs.PRIMARY_ARCHIVE_USER_COLLECTION_ENABLED.value
  AdvancedHuntingEnabled = $outputs.ADVANCED_HUNTING_ENABLED.value
  AdvancedHuntingLookbackDays = [string] $values.advancedHuntingLookbackDays
  ExcludedDeviceGroupId = $groupIds.exclusion
}
$replacements = @{
  DEVICE_ARCHIVE_KEY_VAULT_NAME = $jobParameters.KeyVaultName
  DEVICE_SECRET_PREFIX = $jobParameters.SecretNamePrefix
  DEVICE_DISABLE_AFTER_DAYS = $jobParameters.DisableAfterDays
  DEVICE_DELETE_AFTER_DAYS = $jobParameters.DeleteAfterDays
  DEVICE_MAX_DISABLE_COUNT = $jobParameters.MaxDisableCount
  DEVICE_MAX_DELETE_COUNT = $jobParameters.MaxDeleteCount
  DEVICE_DISABLE_ENABLED = $jobParameters.DisableEnabled
  DEVICE_DELETE_ENABLED = $jobParameters.DeleteEnabled
  EXCLUSION_DEVICE_GROUP_ID = $jobParameters.ExcludedDeviceGroupId
  INTUNE_CHECKIN_ATTRIBUTE_NUMBER = $jobParameters.IntuneCheckInAttributeNumber
  PRIMARY_ARCHIVE_USER_COLLECTION_ENABLED = $jobParameters.PrimaryArchiveUserCollectionEnabled
  DEFENDER_CHECKIN_ATTRIBUTE_NUMBER = $jobParameters.DefenderCheckInAttributeNumber
  ADVANCED_HUNTING_ENABLED = $jobParameters.AdvancedHuntingEnabled
  ADVANCED_HUNTING_LOOKBACK_DAYS = $jobParameters.AdvancedHuntingLookbackDays
  LOGIC_APP_NOTIFICATIONS_ENABLED = $outputs.LOGIC_APP_NOTIFICATIONS_ENABLED.value
  LOGIC_APP_NOTIFICATION_CALLBACK_URL = $callbackUrl
  LOGIC_APP_NOTIFY_ON_SUCCESS = $outputs.LOGIC_APP_NOTIFY_ON_SUCCESS.value
  LOGIC_APP_NOTIFY_ON_FAILURE = $outputs.LOGIC_APP_NOTIFY_ON_FAILURE.value
  LOGIC_APP_NOTIFY_ON_NO_ACTION = $outputs.LOGIC_APP_NOTIFY_ON_NO_ACTION.value
  AZURE_ENV_NAME = $target.environment
  AZURE_SUBSCRIPTION_ID = $context.subscriptionId
  AZURE_RESOURCE_GROUP = $target.resourceGroup
  AUTOMATION_ACCOUNT_NAME = $target.automationAccount
  AUTOMATION_RUNBOOK_NAME = $target.runbook
}
$template = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1') -Raw
$content = [regex]::Replace($template, "'__([A-Z][A-Z_]+)__'", {
  param($match)
  $key = $match.Groups[1].Value
  if (-not $replacements.ContainsKey($key)) { throw "Missing runbook input '$key'." }
  "'" + $replacements[$key].Replace("'", "''") + "'"
})
Assert-DeviceCleanupNoLink $target
Invoke-DeviceCleanupAutomationWrite -Path "$($target.runbookId)/draft/content" -Method PUT -Body $content -ContentType 'text/plain; charset=utf-8'
Assert-DeviceCleanupRunbookContent "$($target.runbookId)/draft/content" $content
Assert-DeviceCleanupNoLink $target
$runbook = Get-DeviceCleanupArmResource $target.runbookId '2024-10-23'
if ($runbook.properties.state -notin @('New', 'Edit')) { throw "The runbook changed before publication. $DeviceCleanupMigration" }
Invoke-DeviceCleanupAutomationWrite -Path "$($target.runbookId)/publish" -Method POST
$runbook = Get-DeviceCleanupArmResource $target.runbookId '2024-10-23'
if ($runbook.properties.state -ne 'Published') { throw "Could not verify runbook publication. $DeviceCleanupMigration" }

Assert-DeviceCleanupRunbookContent "$($target.runbookId)/content" $content
Assert-DeviceCleanupLocks $context $target -ExpectDeleteLock:$values.enableDeleteLock
Assert-DeviceCleanupSchedule $target $values $outputs
Assert-DeviceCleanupNoLink $target
$linkId = "$($target.automationAccountId)/jobSchedules/$([guid]::NewGuid())"
$body = @{
  properties = @{
    runbook = @{ name = $target.runbook }
    schedule = @{ name = $target.schedule }
    parameters = $jobParameters
  }
} | ConvertTo-Json -Depth 5 -Compress
Invoke-DeviceCleanupAutomationWrite -Path $linkId -Method PUT -Body $body
$verifiedLink = Get-DeviceCleanupScheduleLink $target.automationAccountId $target.runbook $target.schedule
Assert-DeviceCleanupCreatedLink $verifiedLink $linkId $jobParameters

azd env set RECOVERY_GROUP_OBJECT_ID $groupIds.recovery --environment $target.environment | Out-Null
Assert-NativeCommandSucceeded -Description 'Saving the exact verified recovery group ID'
Write-Output ('DEVICE_CLEANUP_APPLIED ' + ([ordered]@{
  schemaVersion = 2
  plan = $plan.fingerprint
  tenantId = $context.tenantId
  target = $target
  scheduleLink = Get-DeviceCleanupLinkEvidence $verifiedLink
  recoveryGroupObjectId = $groupIds.recovery
} | ConvertTo-Json -Depth 6 -Compress))
