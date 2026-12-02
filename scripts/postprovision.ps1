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
    MaximumRedirection = 0
  }

  if ($PSBoundParameters.ContainsKey('Body')) {
    $request.Body = $Body | ConvertTo-Json -Depth 10 -Compress
  }

  try { Invoke-RestMethod @request }
  catch {
    if ($_.Exception.Response -and [int] $_.Exception.Response.StatusCode -eq 404) { throw }
    throw "Graph could not verify or complete the requested $Method operation. Review tenant consent and access."
  }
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
    $matchingRoles = @($ResourceServicePrincipal.appRoles | Where-Object {
      $_.value -eq $permissionName -and $_.isEnabled -eq $true -and $_.allowedMemberTypes -contains 'Application'
    })
    if ($matchingRoles.Count -ne 1 -or $matchingRoles[0].id -notmatch $DeviceCleanupObjectIdPattern) {
      throw "Could not resolve app role '$permissionName' on resource '$($ResourceServicePrincipal.displayName)'."
    }

    $appRole = $matchingRoles[0]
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

    $created = Invoke-GraphJson -Method POST -Url "https://graph.microsoft.com/v1.0/servicePrincipals/$PrincipalId/appRoleAssignments" -Body $body
    if ($created.principalId -ne $PrincipalId -or $created.resourceId -ne $ResourceServicePrincipal.id -or $created.appRoleId -ne $appRole.id) {
      throw "Graph did not confirm '$permissionName' on the exact managed identity."
    }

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

  $roleId = @{
    'Key Vault Secrets Officer' = 'b86a8fe4-44ce-4948-aee5-eccb2c155cd7'
    'Key Vault Secrets User' = '4633458b-17de-408a-b874-0445c86b69e6'
  }[$Role]
  $query = @('role', 'assignment', 'list', '--subscription', $SubscriptionId, '--assignee-object-id', $ObjectId, '--scope', $VaultId, '--role', $roleId)
  $assignments = Invoke-DeviceCleanupAzureRead $query
  if ($assignments -isnot [array]) { throw "Could not verify '$Role' assignments on the exact vault." }
  $matching = @($assignments | Where-Object {
    $_.scope -eq $VaultId -and $_.principalId -eq $ObjectId -and
      $_.roleDefinitionId -eq "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/$roleId"
  })
  if ($matching.Count -eq 0) {
    $result = az role assignment create --subscription $SubscriptionId --assignee-object-id $ObjectId `
      --assignee-principal-type $PrincipalType --scope $VaultId --role $roleId --output json --only-show-errors
    Assert-NativeCommandSucceeded -Description "Assigning '$Role' on the reviewed archive vault"
    $created = $result | ConvertFrom-Json -AsHashtable
    if ($created.scope -ne $VaultId -or $created.principalId -ne $ObjectId -or $created.roleDefinitionId -notmatch "/$roleId$") {
      throw "Could not verify '$Role' on the exact vault."
    }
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

  $actual = Get-DeviceCleanupRunbookContent $context $Path
  if ($actual -cne $Expected.Replace("`r`n", "`n")) { throw "Runbook content changed at '$Path'. $DeviceCleanupMigration" }
}

function Get-DeviceCleanupAssignments {
  param($Id)

  $root = "/v1.0/servicePrincipals/$Id/appRoleAssignments"
  $url = "https://graph.microsoft.com$root"
  $visited = @{}
  while ($url) {
    $uri = [uri] $url
    if ($uri.GetLeftPart([System.UriPartial]::Authority) -ne 'https://graph.microsoft.com' -or $uri.AbsolutePath -ne $root -or $visited.ContainsKey($url)) {
      throw 'Unexpected Graph assignment pagination.'
    }
    $visited[$url] = $true
    $page = Invoke-GraphJson -Method GET -Url $url
    if ($page.value -isnot [array]) { throw 'The managed identity assignments could not be verified.' }
    foreach ($assignment in $page.value) {
      if ($assignment.principalId -ne $Id -or $assignment.resourceId -notmatch $DeviceCleanupObjectIdPattern -or
          $assignment.appRoleId -notmatch $DeviceCleanupObjectIdPattern) {
        throw 'An existing assignment does not identify the exact managed identity and application role.'
      }
      $assignment
    }
    $url = $page.'@odata.nextLink'
  }
}

function Get-DeviceCleanupPostReview {
  $inventory = Get-DeviceCleanupInventory $context $values
  $target = $inventory.target
  $deploymentName = $env:DEVICE_CLEANUP_DEPLOYMENT_NAME
  $approval = $env:DEVICE_CLEANUP_APPROVED_PLAN
  if ($approval -cnotmatch '^[0-9a-f]{64}(?::[^:]+){9}:(-|[gavwtrsl]+)$') { throw 'The reviewed provisioning reference is missing or malformed.' }
  $parts = $approval.Split(':')
  $mask = $parts[10]
  $expectedAssets = 'gav' + $(if ($target.workflow) { 'w' }) + 'trs' + $(if ($mask.Contains('l')) { 'l' })
  if ($inventory.mask -cne $expectedAssets) { throw "ARM did not leave the expected exact resources and link. $DeviceCleanupMigration" }
  $outputs = Get-DeviceCleanupArmRecord $context $target $deploymentName
  Assert-DeviceCleanupArmOutputs $outputs $context $target $intent $approval $deploymentName
  $principalId = $inventory.assets.a.identity.principalId
  if ($outputs.AUTOMATION_ACCOUNT_PRINCIPAL_ID.value -ne $principalId) { throw 'ARM output and live Automation managed identity differ.' }

  $before = [ordered]@{}
  foreach ($key in $inventory.assets.Keys) {
    $asset = $inventory.assets[$key]
    if ($mask.Contains($key)) { $before[$key] = $asset }
    elseif ($key -in @('g', 'a', 'v', 'w') -and
        ($asset.tags.'device-cleanup-inert-install' -cne '1' -or $asset.tags.'device-cleanup-deployment' -cne $deploymentName)) {
      throw "Cannot bind newly created resource '$($asset.id)' to the exact successful deployment."
    }
  }
  if (-not $mask.Contains('r') -and $inventory.assets.r.properties.state -ne 'New') {
    throw "The new runbook was changed outside the reviewed deployment. $DeviceCleanupMigration"
  }
  $cadence = Get-DeviceCleanupCadence $inventory.assets.s
  if (-not $mask.Contains('s') -and (
      $cadence.enabled -ne $true -or $cadence.frequency -ne $values.cleanupScheduleFrequency -or
      $cadence.interval -ne $values.cleanupScheduleInterval -or $cadence.timeZone -ne $values.cleanupScheduleTimeZone -or
      [datetimeoffset] $cadence.startTime -ne [datetimeoffset] $outputs.CLEANUP_SCHEDULE_START_TIME.value -or $cadence.advancedSchedule)) {
    throw "The new schedule differs from the live ARM configuration. $DeviceCleanupMigration"
  }
  $review = Get-DeviceCleanupReview $context $intent @{ target = $target; assets = $before; mask = $mask; link = $inventory.link }
  if ($review.plan.reviewReference -cne $approval) { throw "The reviewed target, published version or effective intent changed. Repeat the preview. $DeviceCleanupMigration" }
  return @{ inventory = $inventory; review = $review; principalId = $principalId; cadence = $cadence }
}

$context = Get-DeviceCleanupContext
$parameterFiles = Read-DeviceCleanupParameters
$intent = Resolve-DeviceCleanupParameters $parameterFiles.definitions $parameterFiles.configured ([Environment]::GetEnvironmentVariables())
$values = $intent.values
$state = Get-DeviceCleanupPostReview
$inventory = $state.inventory
$review = $state.review
$target = $inventory.target
$principalId = $state.principalId

$principal = $null
for ($attempt = 0; $attempt -lt 12; $attempt++) {
  try {
    $principal = Invoke-GraphJson -Method GET -Url "https://graph.microsoft.com/v1.0/servicePrincipals/${principalId}?`$select=id,servicePrincipalType"
    break
  }
  catch {
    if (-not $_.Exception.Response -or [int] $_.Exception.Response.StatusCode -ne 404 -or $attempt -eq 11) {
      throw 'Entra could not read the exact managed identity. Check identity propagation, tenant and authorization before retrying.'
    }
    Start-Sleep -Seconds 5
  }
}
if ($principal.id -ne $principalId -or $principal.servicePrincipalType -ne 'ManagedIdentity') {
  throw 'Entra did not return the exact system-assigned managed identity.'
}
$graphSp = Get-ServicePrincipalInfo -AppId '00000003-0000-0000-c000-000000000000'
$defenderSp = if ($review.plan.defenderPermissions.Count) {
  Get-ServicePrincipalInfo -AppId 'fc780465-2017-40d4-a0c5-307022471b92'
}
$existingAssignments = [System.Collections.ArrayList]::new()
foreach ($assignment in @(Get-DeviceCleanupAssignments $principalId)) { [void] $existingAssignments.Add($assignment) }
$callbackUrl = ''
if (-not $inventory.link -and $target.workflow) {
  $callbackUrl = Get-LogicAppCallbackUrl -SubscriptionId $context.subscriptionId -ResourceGroupName $target.resourceGroup -WorkflowName $target.workflow
}

# Run the same review again after the slow reads and immediately before the first mutation.
$verifiedContext = Get-DeviceCleanupContext
if (($verifiedContext | ConvertTo-Json -Compress) -cne ($context | ConvertTo-Json -Compress)) { throw 'Azure CLI context changed after review.' }
$verified = Get-DeviceCleanupPostReview
if ($verified.principalId -ne $principalId) { throw 'The Automation managed identity changed before provisioning.' }
$inventory = $verified.inventory
$review = $verified.review
$cadence = $verified.cadence
if (-not $inventory.link -and (-not $cadence.enabled -or -not $inventory.assets.s.properties.nextRun -or
    [datetimeoffset] $inventory.assets.s.properties.nextRun -le [datetimeoffset]::UtcNow.AddMinutes(1))) {
  throw "The inert schedule is disabled or its next run is too close for verified attachment. $DeviceCleanupMigration"
}

$lockPresent = Get-DeviceCleanupLocks $context $target $true
if ($values.enableDeleteLock -and -not $lockPresent) {
  Ensure-DeleteLock -SubscriptionId $context.subscriptionId -ResourceGroupName $target.resourceGroup
  if (-not (Get-DeviceCleanupLocks $context $target $true)) { throw 'Could not verify the exact delete lock.' }
  $lockPresent = $true
}
$groupIds = @{}
foreach ($key in $review.groups.Keys) { $groupIds[$key] = New-DeviceCleanupGroup $review.groups[$key] }

Ensure-DeviceCleanupVaultRole $context.subscriptionId $target.vaultId $principalId ServicePrincipal 'Key Vault Secrets Officer'
Ensure-DeviceCleanupVaultRole $context.subscriptionId $target.vaultId $groupIds.recovery Group 'Key Vault Secrets User'
Ensure-AppRoleAssignments -PrincipalId $principalId -ResourceServicePrincipal $graphSp -PermissionNames $review.plan.graphPermissions -ExistingAssignments $existingAssignments
if ($defenderSp) {
  Ensure-AppRoleAssignments -PrincipalId $principalId -ResourceServicePrincipal $defenderSp -PermissionNames $review.plan.defenderPermissions -ExistingAssignments $existingAssignments
}

$jobParameters = $review.job
$jobParameters.ExcludedDeviceGroupId = $groupIds.exclusion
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
if ($inventory.link) {
  # Keep the exact original defaults, including those hidden by pins. Secret defaults
  # stay in memory and are never included in the preview or diagnostics.
  $templateAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1'), [ref] $null, [ref] $null)
  foreach ($parameter in $templateAst.ParamBlock.Parameters) {
    $literal = $parameter.DefaultValue.Value
    if ($literal -match '^__([A-Z][A-Z_]+)__$') {
      $replacements[$Matches[1]] = $review.defaults[$parameter.Name.VariablePath.UserPath]
    }
  }
}
$template = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1') -Raw
$content = [regex]::Replace($template, "'__([A-Z][A-Z_]+)__'", {
  param($match)
  $key = $match.Groups[1].Value
  if (-not $replacements.ContainsKey($key)) { throw "Missing runbook input '$key'." }
  "'" + $replacements[$key].Replace("'", "''") + "'"
}).Replace("`r`n", "`n")
Assert-DeviceCleanupLinkAndCadence $inventory $cadence
if ($review.published) {
  Assert-DeviceCleanupRunbookContent "$($target.runbookId)/content" $review.published
}

if ($content -cne $review.published -or $review.draft) {
  if ($review.draft) {
    Assert-DeviceCleanupRunbookContent "$($target.runbookId)/draft/content" $review.draft
  }
  else {
    $runbook = Get-DeviceCleanupArmResource $target.runbookId '2024-10-23'
    if ($runbook.properties.state -ne $inventory.assets.r.properties.state) { throw "The runbook state changed before upload. $DeviceCleanupMigration" }
  }
  if ($content -cne $review.draft) {
    Invoke-DeviceCleanupAutomationWrite -Path "$($target.runbookId)/draft/content" -Method PUT -Body $content -ContentType 'text/plain; charset=utf-8'
  }
  Assert-DeviceCleanupRunbookContent "$($target.runbookId)/draft/content" $content
  Assert-DeviceCleanupLinkAndCadence $inventory $cadence
  if ($review.published) { Assert-DeviceCleanupRunbookContent "$($target.runbookId)/content" $review.published }
  Invoke-DeviceCleanupAutomationWrite -Path "$($target.runbookId)/publish" -Method POST
}
$runbook = Get-DeviceCleanupArmResource $target.runbookId '2024-10-23'
if ($runbook.properties.state -ne 'Published') { throw "Could not verify runbook publication. $DeviceCleanupMigration" }
Assert-DeviceCleanupRunbookContent "$($target.runbookId)/content" $content
if ((Get-DeviceCleanupLocks $context $target $true) -ne $lockPresent) { throw "The delete lock changed during provisioning. $DeviceCleanupMigration" }
Assert-DeviceCleanupLinkAndCadence $inventory $cadence

if (-not $inventory.link) {
  $linkId = $review.plan.scheduleLinkId
  $body = @{
    properties = @{
      runbook = @{ name = $target.runbook }
      schedule = @{ name = $target.schedule }
      parameters = $jobParameters
    }
  } | ConvertTo-Json -Depth 5 -Compress
  try { Invoke-DeviceCleanupAutomationWrite -Path $linkId -Method PUT -Body $body }
  catch { Write-Warning "Automation did not confirm creation. Checking the deterministic schedule link '$linkId'." }
  $exact = $null
  try { $exact = Get-DeviceCleanupArmResource $linkId '2024-10-23' }
  catch { Write-Warning "Could not read the expected schedule link '$linkId'. Checking for competing associations." }
  $verifiedLink = Get-DeviceCleanupScheduleLink $target.automationAccountId $target.runbook $target.schedule
  Assert-DeviceCleanupCreatedLink $verifiedLink $linkId $jobParameters
  if ($exact -and (Get-DeviceCleanupLinkSnapshot (ConvertTo-DeviceCleanupScheduleLink $exact) | ConvertTo-Json -Depth 12 -Compress) -cne
      (Get-DeviceCleanupLinkSnapshot $verifiedLink | ConvertTo-Json -Depth 12 -Compress)) {
    throw "The deterministic schedule link changed during readback. $DeviceCleanupMigration"
  }
}
else { $verifiedLink = $inventory.link }

azd env set RECOVERY_GROUP_OBJECT_ID $groupIds.recovery --environment $target.environment | Out-Null
Assert-NativeCommandSucceeded -Description 'Saving the exact verified recovery group ID'
Write-Output "Verified schedule link '$($verifiedLink.id)' and recovery group '$($groupIds.recovery)'."
