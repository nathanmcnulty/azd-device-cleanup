Describe 'Offline preprovision and postprovision hooks' {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    . (Join-Path $repo 'scripts/DeploymentIntent.ps1')
    $environmentKeys = @('AZURE_ENV_NAME', 'AZURE_LOCATION', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'AZURE_PRINCIPAL_ID', 'DEVICE_CLEANUP_APPROVED_PLAN', 'DEVICE_CLEANUP_DEPLOYMENT_NAME') +
      @($DeviceCleanupSettings.Values | ForEach-Object { $_; "DEVICE_CLEANUP_SET_$_" })
    $savedEnvironment = @{}
    foreach ($key in $environmentKeys) {
      $savedEnvironment[$key] = [Environment]::GetEnvironmentVariable($key)
      Remove-Item "Env:$key" -ErrorAction SilentlyContinue
    }
    $env:AZURE_ENV_NAME = 'offline-hook'
    $env:AZURE_LOCATION = 'eastus'
    $env:AZURE_SUBSCRIPTION_ID = '00000000-0000-0000-0000-000000000001'
    $env:AZURE_TENANT_ID = '00000000-0000-0000-0000-000000000002'
    $env:DEVICE_CLEANUP_DEPLOYMENT_NAME = 'offline-123'
    $adminId = '00000000-0000-0000-0000-000000000003'
    $managedId = '00000000-0000-0000-0000-000000000004'

    function az {
      $global:LASTEXITCODE = 0
      $arguments = @($args)
      $command = "$($arguments[0]) $($arguments[1])"
      $fixture = $global:DeviceCleanupOfflineHookFixture
      $target = $fixture.target
      $response = switch ($command) {
        'account show' { @{ id = $env:AZURE_SUBSCRIPTION_ID; tenantId = $env:AZURE_TENANT_ID; environmentName = 'AzureCloud'; user = @{ name = 'offline@example.test'; type = 'user' } } }
        'cloud show' { @{ name = 'AzureCloud'; endpoints = @{ resourceManager = 'https://management.azure.com/' } } }
        'group list' {
          if ($fixture.existing) { ,@($fixture.resources[$target.resourceGroupId]) } else { ,@() }
        }
        'resource list' { ,@($fixture.resources[$target.automationAccountId]) }
        'group exists' { $false }
        'lock list' {
          if ($arguments -contains '--resource-group') {
            if ($fixture.lock) { ,@(@{ id = "$($target.resourceGroupId)/providers/Microsoft.Authorization/locks/resource-group-delete-lock"; level = 'CanNotDelete' }) } else { ,@() }
          } else { ,@() }
        }
        'deployment sub' { $fixture.arm }
        'ad signed-in-user' { @{ id = $adminId } }
        'ad sp' {
          if ($arguments -contains $managedId) { @{ id = $managedId; type = 'ManagedIdentity' } }
          elseif ($arguments -contains '00000003-0000-0000-c000-000000000000') {
            $names = @('Device.Read.All','Device.ReadWrite.All','Group.Read.All','GroupMember.Read.All','DeviceLocalCredential.Read.All','BitlockerKey.Read.All','ThreatHunting.Read.All')
            @{ id = '00000000-0000-0000-0000-000000000006'; appId = '00000003-0000-0000-c000-000000000000'
               appRoles = @($names | ForEach-Object { @{ id = [guid]::NewGuid().ToString(); value = $_; allowedMemberTypes = @('Application') } }) }
          } else { throw 'Unexpected service principal lookup.' }
        }
        'account get-access-token' { return 'offline-test-placeholder' }
        'role assignment' {
          if ($arguments[2] -eq 'list') { return }
          if ($arguments[2] -ne 'create' -or $arguments -notcontains $target.vaultId) { throw 'Unexpected role assignment.' }
          $fixture.writes.Add('vault-role')
          return
        }
        'rest --method' {
          $method = $arguments[2]
          $url = $arguments[4]
          if ($url -like '*listCallbackUrl*') {
            if ($method -ne 'post') { throw 'Unexpected callback method.' }
            @{ value = 'offline-callback-placeholder' }
          }
          elseif ($method -ne 'get') { throw 'Unexpected Azure CLI mutation.' }
          elseif ($url -like 'https://graph.microsoft.com/*') { @{ value = @() } }
          elseif ($url -like '*/jobSchedules?*') {
            $fixture.linkReads++
            if ($fixture.competing -and $fixture.linkReads -ge 3) {
              @{ value = @(@{ id = "$($target.automationAccountId)/jobSchedules/00000000-0000-0000-0000-000000000045"; properties = @{ runbook = @{ name = $target.runbook }; schedule = @{ name = $target.schedule }; parameters = @{} } }) }
            } elseif ($fixture.link) { @{ value = @($fixture.link) } } else { @{ value = @() } }
          }
          else {
            $id = ([uri] $url).AbsolutePath
            if (-not $fixture.resources.ContainsKey($id)) { throw "Unexpected ARM resource $id." }
            $fixture.resources[$id]
          }
        }
        default { throw "Unexpected Azure CLI command '$command'." }
      }
      return (ConvertTo-Json -InputObject $response -Compress -Depth 12)
    }

    function azd {
      if ($args[0] -ne 'env' -or $args[1] -ne 'set' -or $args[2] -ne 'RECOVERY_GROUP_OBJECT_ID') { throw 'Unexpected azd command.' }
      $global:LASTEXITCODE = 0
    }

    function New-OfflineResource {
      param($Id, $Properties)
      return @{
        id = $Id; location = 'eastus'; properties = $Properties
        tags = @{ 'azd-env-name' = $env:AZURE_ENV_NAME; purpose = 'device-cleanup'; 'device-cleanup-plan' = $env:DEVICE_CLEANUP_APPROVED_PLAN.Split(':')[0]; 'device-cleanup-deployment' = $env:DEVICE_CLEANUP_DEPLOYMENT_NAME }
      }
    }
  }

  BeforeEach {
    $env:DEVICE_CLEANUP_APPROVED_PLAN = $null
    $global:DeviceCleanupOfflineHookFixture = @{ writes = [Collections.Generic.List[string]]::new(); lock = $false; linkReads = 0; resources = @{} }
    $fixture = $global:DeviceCleanupOfflineHookFixture
    $files = Read-DeviceCleanupParameters
    $intent = Resolve-DeviceCleanupParameters $files.definitions $files.configured ([Environment]::GetEnvironmentVariables())
    $context = Get-DeviceCleanupContext
    $target = Get-DeviceCleanupTarget $context $intent.values
    $fixture.target = $target
    $groups = Get-DeviceCleanupGroups $intent.values
    $plan = Get-DeviceCleanupPlan $context $intent $target $groups
    $env:DEVICE_CLEANUP_APPROVED_PLAN = $plan.approval
    $outputs = @{
      AZURE_SUBSCRIPTION_ID = @{ value = $context.subscriptionId }
      AZURE_TENANT_ID = @{ value = $context.tenantId }
      DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID = @{ value = $context.principalId }
      DEVICE_CLEANUP_DEPLOYMENT_NAME = @{ value = $env:DEVICE_CLEANUP_DEPLOYMENT_NAME }
      DEVICE_CLEANUP_REVIEWED_PLAN = @{ value = $plan.fingerprint }
      DEVICE_CLEANUP_ARM_SCOPE_MATCHED = @{ value = $true }
      AUTOMATION_ACCOUNT_PRINCIPAL_ID = @{ value = $managedId }
      CLEANUP_SCHEDULE_START_TIME = @{ value = [datetimeoffset]::UtcNow.AddMinutes(15).ToString('o') }
    }
    foreach ($name in $DeviceCleanupOutputs.Keys) {
      $value = $intent.values[$name]
      if ($value -is [bool]) { $value = ([string] $value).ToLowerInvariant() }
      $outputs[$DeviceCleanupOutputs[$name]] = @{ value = [string] $value }
    }
    $outputs.AZURE_RESOURCE_GROUP.value = $target.resourceGroup
    $outputs.AUTOMATION_ACCOUNT_NAME.value = $target.automationAccount
    $outputs.DEVICE_ARCHIVE_KEY_VAULT_NAME.value = $target.vault
    $outputs.LOGIC_APP_NOTIFICATION_WORKFLOW_NAME.value = $target.workflow
    $fixture.arm = @{
      id = "/subscriptions/$($context.subscriptionId)/providers/Microsoft.Resources/deployments/$($env:DEVICE_CLEANUP_DEPLOYMENT_NAME)"
      state = 'Succeeded'; location = 'eastus'; outputs = $outputs
    }
    $fixture.resources[$target.resourceGroupId] = New-OfflineResource $target.resourceGroupId
    $fixture.resources[$target.resourceGroupId].name = $target.resourceGroup
    $fixture.resources[$target.automationAccountId] = New-OfflineResource $target.automationAccountId
    $fixture.resources[$target.automationAccountId].name = $target.automationAccount
    $fixture.resources[$target.automationAccountId].identity = @{ type = 'SystemAssigned'; tenantId = $context.tenantId; principalId = $managedId }
    $fixture.resources[$target.vaultId] = New-OfflineResource $target.vaultId @{ tenantId = $context.tenantId; enableRbacAuthorization = $true; enablePurgeProtection = $true; softDeleteRetentionInDays = 90 }
    $fixture.resources[$target.workflowId] = New-OfflineResource $target.workflowId
    $fixture.resources[$target.workflowId].state = 'Enabled'
    $fixture.resources[$target.workflowId].forward = $false
    $fixture.resources[$target.runtimeId] = New-OfflineResource $target.runtimeId @{ runtime = @{ language = 'PowerShell'; version = '7.6' } }
    $fixture.resources[$target.runbookId] = New-OfflineResource $target.runbookId @{ state = 'New'; runtimeEnvironment = $target.runtime }
    $fixture.resources[$target.scheduleId] = New-OfflineResource $target.scheduleId @{
      startTime = $outputs.CLEANUP_SCHEDULE_START_TIME.value; nextRun = $outputs.CLEANUP_SCHEDULE_START_TIME.value
      isEnabled = $true; frequency = 'Day'; interval = 1; timeZone = 'UTC'
    }

    Mock Invoke-RestMethod {
      $fixture = $global:DeviceCleanupOfflineHookFixture
      if ($Method -eq 'GET' -and $Uri -like '*appRoleAssignments') { return @{ value = @() } }
      if ($Method -eq 'PUT' -and $Uri -like '*/locks/*') {
        $fixture.writes.Add('lock')
        if ($fixture.failLock) { throw 'offline lock write failure' }
        $fixture.lock = $true
        return
      }
      if ($Method -eq 'POST' -and $Uri -like '*/v1.0/groups') {
        $fixture.writes.Add('group')
        $group = $Body | ConvertFrom-Json -AsHashtable
        $group.id = [guid]::NewGuid().ToString()
        $group.groupTypes = @()
        return $group
      }
      if ($Method -eq 'POST' -and $Uri -like '*appRoleAssignments') { $fixture.writes.Add('app-role'); return }
      throw 'Unexpected mocked REST request.'
    }
    Mock Invoke-WebRequest {
      $fixture = $global:DeviceCleanupOfflineHookFixture
      $target = $fixture.target
      $path = ([uri] $Uri).AbsolutePath
      if ($Method -eq 'PUT' -and $path -eq "$($target.runbookId)/draft/content") {
        $fixture.writes.Add('draft')
        $fixture.content = $Body
      } elseif ($Method -eq 'POST' -and $path -eq "$($target.runbookId)/publish") {
        $fixture.writes.Add('publish')
        $fixture.resources[$target.runbookId].properties.state = 'Published'
      } elseif ($Method -eq 'PUT' -and $path -like '*/jobSchedules/*') {
        $fixture.writes.Add('link')
        $parameters = ($Body | ConvertFrom-Json -AsHashtable).properties
        if ($fixture.failLink) { throw 'offline ambiguous link result' }
        $fixture.link = @{ id = $path; properties = $parameters }
      } elseif (($path -eq "$($target.runbookId)/draft/content" -or $path -eq "$($target.runbookId)/content") -and -not $Method) {
        return @{ StatusCode = 200; Content = $fixture.content }
      } else { throw 'Unexpected mocked Automation request.' }
      return @{ StatusCode = 200 }
    }
  }

  AfterAll {
    Remove-Variable -Scope Global -Name DeviceCleanupOfflineHookFixture -ErrorAction SilentlyContinue
    foreach ($key in $savedEnvironment.Keys) { Set-Item "Env:$key" -Value $savedEnvironment[$key] }
  }

  It 'applies the reviewed fresh plan and emits the exact readback ID, caps and exclusion' {
    $preview = & (Join-Path $repo 'scripts/preprovision.ps1')
    $preview | Should -Match $env:DEVICE_CLEANUP_APPROVED_PLAN
    $applied = & (Join-Path $repo 'scripts/postprovision.ps1')
    $record = ($applied -replace '^DEVICE_CLEANUP_APPLIED ', '') | ConvertFrom-Json
    $record.scheduleLink.id | Should -Be $fixture.link.id
    $record.scheduleLink.DisableEnabled | Should -BeExactly 'false'
    $record.scheduleLink.MaxDisableCount | Should -BeExactly '20'
    $record.scheduleLink.ExcludedDeviceGroupId | Should -Be $fixture.link.properties.parameters.ExcludedDeviceGroupId
    $fixture.link.properties.parameters.Contains('DisableBatchOverrideCount') | Should -BeFalse
    $fixture.writes | Should -Contain 'link'
  }

  It 'blocks <Fault> drift before any mutation' -ForEach @(
    @{ Fault = 'scope'; Message = '*ARM rejected the approved scope*' }
    @{ Fault = 'setting'; Message = '*DEVICE_DISABLE_ENABLED*' }
    @{ Fault = 'account'; Message = '*ownership*' }
    @{ Fault = 'vault'; Message = '*ARM resource ID differs*' }
    @{ Fault = 'workflow'; Message = '*notification workflow*' }
    @{ Fault = 'identity'; Message = '*Automation managed identity differs*' }
    @{ Fault = 'partial'; Message = '*expected fresh state*' }
  ) {
    switch ($Fault) {
      scope { $fixture.arm.outputs.DEVICE_CLEANUP_ARM_SCOPE_MATCHED.value = $false }
      setting { $fixture.arm.outputs.DEVICE_DISABLE_ENABLED.value = 'true' }
      account { $fixture.resources[$target.automationAccountId].tags.'device-cleanup-deployment' = 'competing' }
      vault { $fixture.resources[$target.vaultId].id = "$($target.vaultId)-other" }
      workflow { $fixture.resources[$target.workflowId].forward = $true }
      identity { $fixture.resources[$target.automationAccountId].identity.principalId = $context.principalId }
      partial { $fixture.resources[$target.runbookId].properties.state = 'Published' }
    }
    { & (Join-Path $repo 'scripts/postprovision.ps1') } | Should -Throw $Message
    $fixture.writes.Count | Should -Be 0
  }

  It 'stops before ARM on an existing target with or without an exact link' -ForEach @(@{ HasLink = $true }, @{ HasLink = $false }) {
    $fixture.existing = $true
    if ($HasLink) {
      $fixture.link = @{
        id = "$($target.automationAccountId)/jobSchedules/00000000-0000-0000-0000-000000000045"
        properties = @{
          runbook = @{ name = $target.runbook }
          schedule = @{ name = $target.schedule }
          parameters = @{ DisableEnabled = 'true'; MaxDisableCount = '3'; ExcludedDeviceGroupId = 'ec566a08-466a-4288-922b-fd6a4bffc486' }
        }
      }
    }
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw '*Existing or partial deployment*'
    $fixture.writes.Count | Should -Be 0
    if ($HasLink) { $fixture.link.properties.parameters.MaxDisableCount | Should -Be '3' }
  }

  It 'stops after lock failure before group, permission or runbook changes' {
    $fixture.failLock = $true
    { & (Join-Path $repo 'scripts/postprovision.ps1') } | Should -Throw '*lock write failure*'
    ($fixture.writes -join ',') | Should -Be 'lock'
  }

  It 'leaves a competing link untouched and performs no write to runbook content' {
    $fixture.competing = $true
    { & (Join-Path $repo 'scripts/postprovision.ps1') } | Should -Throw '*link already exists or appeared*'
    $fixture.writes | Should -Not -Contain 'draft'
    $fixture.writes | Should -Not -Contain 'link'
  }

  It 'stops on an ambiguous create result without retrying or removing links' {
    $fixture.failLink = $true
    { & (Join-Path $repo 'scripts/postprovision.ps1') } | Should -Throw '*Automation could not confirm*'
    @($fixture.writes | Where-Object { $_ -eq 'link' }).Count | Should -Be 1
  }
}
