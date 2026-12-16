#Requires -Version 7.6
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
  if (-not (Test-DeviceCleanupString $servicePrincipal.appId $AppId OrdinalIgnoreCase) -or -not (Test-DeviceCleanupObjectId $servicePrincipal.id)) {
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
      (Test-DeviceCleanupString $_.value $permissionName OrdinalIgnoreCase) -and [object]::Equals($_.isEnabled, $true) -and
        $_.allowedMemberTypes -is [array] -and
        ($_.allowedMemberTypes | Where-Object { Test-DeviceCleanupString $_ 'Application' OrdinalIgnoreCase } | Select-Object -First 1)
    })
    if ($matchingRoles.Count -ne 1 -or -not (Test-DeviceCleanupObjectId $matchingRoles[0].id)) {
      throw "Could not resolve app role '$permissionName' on resource '$($ResourceServicePrincipal.displayName)'."
    }

    $appRole = $matchingRoles[0]
    $alreadyAssigned = $ExistingAssignments | Where-Object {
      (Test-DeviceCleanupString $_.resourceId $ResourceServicePrincipal.id OrdinalIgnoreCase) -and
        (Test-DeviceCleanupString $_.appRoleId $appRole.id OrdinalIgnoreCase)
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
    if (-not (Test-DeviceCleanupString $created.principalId $PrincipalId OrdinalIgnoreCase) -or
        -not (Test-DeviceCleanupString $created.resourceId $ResourceServicePrincipal.id OrdinalIgnoreCase) -or
        -not (Test-DeviceCleanupString $created.appRoleId $appRole.id OrdinalIgnoreCase)) {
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
  if (-not (Test-DeviceCleanupOwnedGroup $created $Group)) {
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
  $roleDefinitionId = "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/$roleId"
  $query = @('role', 'assignment', 'list', '--subscription', $SubscriptionId, '--assignee-object-id', $ObjectId, '--scope', $VaultId, '--role', $roleId)
  $assignments = Invoke-DeviceCleanupAzureRead $query
  if ($assignments -isnot [array]) { throw "Could not verify '$Role' assignments on the exact vault." }
  $matching = @($assignments | Where-Object {
    (Test-DeviceCleanupString $_.scope $VaultId OrdinalIgnoreCase) -and
      (Test-DeviceCleanupString $_.principalId $ObjectId OrdinalIgnoreCase) -and
      (Test-DeviceCleanupString $_.roleDefinitionId $roleDefinitionId OrdinalIgnoreCase)
  })
  if ($matching.Count -eq 0) {
    $result = az role assignment create --subscription $SubscriptionId --assignee-object-id $ObjectId `
      --assignee-principal-type $PrincipalType --scope $VaultId --role $roleId --output json --only-show-errors
    Assert-NativeCommandSucceeded -Description "Assigning '$Role' on the reviewed archive vault"
    $created = $result | ConvertFrom-Json -AsHashtable
    if (-not (Test-DeviceCleanupString $created.scope $VaultId OrdinalIgnoreCase) -or
        -not (Test-DeviceCleanupString $created.principalId $ObjectId OrdinalIgnoreCase) -or
        -not (Test-DeviceCleanupString $created.roleDefinitionId $roleDefinitionId OrdinalIgnoreCase)) {
      throw "Could not verify '$Role' on the exact vault."
    }
  }
}

function Invoke-DeviceCleanupAutomationWrite {
  param($Path, $Method, $Body, $ContentType = 'application/json', [scriptblock] $VerifyRunbook)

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
    if ($VerifyRunbook) {
      # A 202 can arrive without a usable operation URL. Check the exact
      # runbook and content through the same reads used for final verification.
      for ($attempt = 0; $attempt -lt 30; $attempt++) {
        if (& $VerifyRunbook) { return }
        Start-Sleep -Seconds 5
      }
      throw 'Automation runbook readback did not confirm the requested update.'
    }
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

function Test-DeviceCleanupRunbookContent {
  param($Path, [string] $Expected)

  $actual = Get-DeviceCleanupRunbookContent $context $Path -AllowMissing
  return [string]::Equals($actual, $Expected.Replace("`r`n", "`n"), [StringComparison]::Ordinal)
}

function Assert-DeviceCleanupRunbookContent {
  param($Path, [string] $Expected)

  $actual = Get-DeviceCleanupRunbookContent $context $Path
  if (-not [string]::Equals($actual, $Expected.Replace("`r`n", "`n"), [StringComparison]::Ordinal)) {
    throw "Runbook content changed at '$Path'. $DeviceCleanupMigration"
  }
}

function Assert-DeviceCleanupRunbookDraftState {
  param($Inventory, $Review)

  $runbookId = $Inventory.target.runbookId
  $runbook = Get-DeviceCleanupArmResource $runbookId '2024-10-23'
  if ($runbook.properties.state -ne $Inventory.assets.r.properties.state) {
    throw "The runbook state changed after review. $DeviceCleanupMigration"
  }
  if ($Review.draft) { Assert-DeviceCleanupRunbookContent "$runbookId/draft/content" $Review.draft }
}

function Get-DeviceCleanupAssignments {
  param($Id)

  $root = "/v1.0/servicePrincipals/$Id/appRoleAssignments"
  $url = "https://graph.microsoft.com$root"
  $visited = @{}
  while ($url) {
    $uri = [uri] $url
    if ($uri.GetLeftPart([System.UriPartial]::Authority) -ne 'https://graph.microsoft.com' -or
        -not [string]::Equals($uri.AbsolutePath, $root, [StringComparison]::OrdinalIgnoreCase) -or $visited.ContainsKey($url)) {
      throw 'Unexpected Graph assignment pagination.'
    }
    $visited[$url] = $true
    $page = Invoke-GraphJson -Method GET -Url $url
    if ($page.value -isnot [array]) { throw 'The managed identity assignments could not be verified.' }
    foreach ($assignment in $page.value) {
      if (-not (Test-DeviceCleanupString $assignment.principalId $Id OrdinalIgnoreCase) -or
          -not (Test-DeviceCleanupObjectId $assignment.resourceId) -or -not (Test-DeviceCleanupObjectId $assignment.appRoleId)) {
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
  if ($approval -cnotmatch '\A[0-9a-f]{64}(?::[^:\r\n]+){9}:(-|[gavwtrsl]+)\z') { throw 'The reviewed provisioning reference is missing or malformed.' }
  $parts = $approval.Split(':')
  $mask = $parts[10]
  $expectedAssets = 'gav' + $(if ($target.workflow) { 'w' }) + 'trs' + $(if ($mask.Contains('l')) { 'l' })
  if (-not [string]::Equals($inventory.mask, $expectedAssets, [StringComparison]::Ordinal)) { throw "ARM did not leave the expected exact resources and link. $DeviceCleanupMigration" }
  $outputs = Get-DeviceCleanupArmRecord $context $target $deploymentName
  Assert-DeviceCleanupArmOutputs $outputs $context $target $intent $approval $deploymentName
  $principalId = $inventory.assets.a.identity.principalId
  if (-not (Test-DeviceCleanupGuidMatch $outputs.AUTOMATION_ACCOUNT_PRINCIPAL_ID.value $principalId)) { throw 'ARM output and live Automation managed identity differ.' }

  $before = [ordered]@{}
  foreach ($key in $inventory.assets.Keys) {
    $asset = $inventory.assets[$key]
    if ($mask.Contains($key)) { $before[$key] = $asset }
    elseif ($key -in @('g', 'a', 'v', 'w') -and
        (-not (Test-DeviceCleanupString $asset.tags.'device-cleanup-inert-install' '1') -or
         -not (Test-DeviceCleanupString $asset.tags.'device-cleanup-deployment' $deploymentName))) {
      throw "Cannot bind newly created resource '$($asset.id)' to the exact successful deployment."
    }
  }
  if (-not $mask.Contains('r') -and $inventory.assets.r.properties.state -ne 'New') {
    throw "The new runbook was changed outside the reviewed deployment. $DeviceCleanupMigration"
  }
  $cadence = Get-DeviceCleanupCadence $inventory.assets.s
  if (-not $mask.Contains('s') -and (
      -not $cadence.enabled -or $cadence.interval -ne $values.cleanupScheduleInterval -or
      -not (Test-DeviceCleanupString $cadence.frequency $values.cleanupScheduleFrequency OrdinalIgnoreCase) -or
      -not (Test-DeviceCleanupString $cadence.timeZone $values.cleanupScheduleTimeZone OrdinalIgnoreCase) -or
      [datetimeoffset] $cadence.startTime -ne [datetimeoffset] $outputs.CLEANUP_SCHEDULE_START_TIME.value -or $cadence.advancedSchedule)) {
    throw "The new schedule differs from the live ARM configuration. $DeviceCleanupMigration"
  }
  $review = Get-DeviceCleanupReview $context $intent @{ target = $target; assets = $before; mask = $mask; link = $inventory.link }
  if (-not [string]::Equals($review.plan.reviewReference, $approval, [StringComparison]::Ordinal)) { throw "The reviewed target, published version or effective intent changed. Repeat the preview. $DeviceCleanupMigration" }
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
if (-not (Test-DeviceCleanupString $principal.id $principalId OrdinalIgnoreCase) -or
    -not (Test-DeviceCleanupString $principal.servicePrincipalType 'ManagedIdentity' OrdinalIgnoreCase)) {
  throw 'Entra did not return the exact system-assigned managed identity.'
}
$graphSp = Get-ServicePrincipalInfo -AppId '00000003-0000-0000-c000-000000000000'
$defenderSp = if ($review.plan.defenderPermissions.Count) {
  Get-ServicePrincipalInfo -AppId 'fc780465-2017-40d4-a0c5-307022471b92'
}
$existingAssignments = [System.Collections.ArrayList]::new()
foreach ($assignment in @(Get-DeviceCleanupAssignments $principalId)) { [void] $existingAssignments.Add($assignment) }
# Run the same review again after the slow reads and immediately before the first mutation.
$verifiedContext = Get-DeviceCleanupContext
if (-not [string]::Equals(
    ($verifiedContext | ConvertTo-Json -Compress), ($context | ConvertTo-Json -Compress), [StringComparison]::Ordinal)) {
  throw 'Azure CLI context changed after review.'
}
$verified = Get-DeviceCleanupPostReview
if (-not (Test-DeviceCleanupString $verified.principalId $principalId OrdinalIgnoreCase)) { throw 'The Automation managed identity changed before provisioning.' }
$inventory = $verified.inventory
$review = $verified.review
$cadence = $verified.cadence
if (-not $inventory.link -and (-not $cadence.enabled -or -not $inventory.assets.s.properties.nextRun -or
    [datetimeoffset] $inventory.assets.s.properties.nextRun -le [datetimeoffset]::UtcNow.AddMinutes(1))) {
  throw "The inert schedule is disabled or its next run is too close for verified attachment. $DeviceCleanupMigration"
}

$jobParameters = $review.job
$content = if ($inventory.link) { $review.published }
elseif ($review.draft) { $review.draft }
else {
  $callbackUrl = if ($target.workflow) { Get-DeviceCleanupNotificationCallback $context $target }
  New-DeviceCleanupInertRunbookContent $context $target $values $jobParameters $callbackUrl
}
if (-not $inventory.link) { Assert-DeviceCleanupRunbookDraftState $inventory $review }

$lockPresent = Get-DeviceCleanupLocks $context $target $true
if ($values.enableDeleteLock -and -not $lockPresent) {
  Ensure-DeleteLock -SubscriptionId $context.subscriptionId -ResourceGroupName $target.resourceGroup
  if (-not (Get-DeviceCleanupLocks $context $target $true)) { throw 'Could not verify the exact delete lock.' }
  $lockPresent = $true
}
$groupIds = @{}
foreach ($key in $review.groups.Keys) { $groupIds[$key] = New-DeviceCleanupGroup $review.groups[$key] }

if (-not $inventory.link -and -not $jobParameters.ExcludedDeviceGroupId) {
  $jobParameters.ExcludedDeviceGroupId = $groupIds.exclusion
  $content = New-DeviceCleanupInertRunbookContent $context $target $values $jobParameters $callbackUrl
}
if (-not $inventory.link) { Assert-DeviceCleanupRunbookDraftState $inventory $review }

Ensure-DeviceCleanupVaultRole $context.subscriptionId $target.vaultId $principalId ServicePrincipal 'Key Vault Secrets Officer'
Ensure-DeviceCleanupVaultRole $context.subscriptionId $target.vaultId $groupIds.recovery Group 'Key Vault Secrets User'
Ensure-AppRoleAssignments -PrincipalId $principalId -ResourceServicePrincipal $graphSp -PermissionNames $review.plan.graphPermissions -ExistingAssignments $existingAssignments
if ($defenderSp) {
  Ensure-AppRoleAssignments -PrincipalId $principalId -ResourceServicePrincipal $defenderSp -PermissionNames $review.plan.defenderPermissions -ExistingAssignments $existingAssignments
}

Assert-DeviceCleanupLinkAndCadence $inventory $cadence
if ($review.published) {
  Assert-DeviceCleanupRunbookContent "$($target.runbookId)/content" $review.published
}

if (-not [string]::Equals($content, $review.published, [StringComparison]::Ordinal) -or $review.draft) {
  Assert-DeviceCleanupRunbookDraftState $inventory $review
  if (-not [string]::Equals($content, $review.draft, [StringComparison]::Ordinal)) {
    Invoke-DeviceCleanupAutomationWrite -Path "$($target.runbookId)/draft/content" -Method PUT -Body $content -ContentType 'text/plain; charset=utf-8' -VerifyRunbook {
      Test-DeviceCleanupRunbookContent "$($target.runbookId)/draft/content" $content
    }
  }
  Assert-DeviceCleanupLinkAndCadence $inventory $cadence
  if ($review.published) { Assert-DeviceCleanupRunbookContent "$($target.runbookId)/content" $review.published }
  Assert-DeviceCleanupRunbookContent "$($target.runbookId)/draft/content" $content
  Invoke-DeviceCleanupAutomationWrite -Path "$($target.runbookId)/publish" -Method POST -VerifyRunbook {
    $published = Get-DeviceCleanupArmResource $target.runbookId '2024-10-23'
    $published.properties.state -ceq 'Published' -and (Test-DeviceCleanupRunbookContent "$($target.runbookId)/content" $content)
  }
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
  if ($exact -and -not [string]::Equals(
      (Get-DeviceCleanupLinkSnapshot (ConvertTo-DeviceCleanupScheduleLink $exact) | ConvertTo-Json -Depth 12 -Compress),
      (Get-DeviceCleanupLinkSnapshot $verifiedLink | ConvertTo-Json -Depth 12 -Compress), [StringComparison]::Ordinal)) {
    throw "The deterministic schedule link changed during readback. $DeviceCleanupMigration"
  }
}
else { $verifiedLink = $inventory.link }

azd env set RECOVERY_GROUP_OBJECT_ID $groupIds.recovery --environment $target.environment | Out-Null
Assert-NativeCommandSucceeded -Description 'Saving the exact verified recovery group ID'
Write-Output "Verified schedule link '$($verifiedLink.id)' and recovery group '$($groupIds.recovery)'."
