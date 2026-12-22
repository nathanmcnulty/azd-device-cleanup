Describe 'Offline preprovision and postprovision hooks' {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    . (Join-Path $repo 'scripts/PermissionRequirements.ps1')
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
    $env:AZURE_SUBSCRIPTION_ID = 'a0000000-0000-0000-0000-000000000001'
    $env:AZURE_TENANT_ID = 'b0000000-0000-0000-0000-000000000002'
    $env:DEVICE_CLEANUP_DEPLOYMENT_NAME = 'offline-123'
    $adminId = 'c0000000-0000-0000-0000-000000000003'
    $managedId = 'd0000000-0000-0000-0000-000000000004'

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
        'resource list' {
          ,@($fixture.resources.Values | Where-Object { $_.type })
        }
        'group exists' { $false }
        'lock list' {
          if ($arguments -contains '--resource-group') {
            if ($fixture.lock) { ,@(@{ id = "$($target.resourceGroupId)/providers/Microsoft.Authorization/locks/resource-group-delete-lock"; level = 'CanNotDelete' }) } else { ,@() }
          } else { ,@() }
        }
        'deployment sub' { $fixture.arm }
        'ad signed-in-user' {
          $fixture.directoryPrincipalReads++
          @{ id = $adminId }
        }
        'ad sp' {
          if ($arguments -contains $managedId) { @{ id = $managedId; type = 'ManagedIdentity' } }
          else {
            $fixture.servicePrincipals[$arguments[4]]
          }
        }
        'account get-access-token' { return 'offline-test-placeholder' }
        'role assignment' {
          $principal = $arguments[$arguments.IndexOf('--assignee-object-id') + 1]
          $roleId = $arguments[$arguments.IndexOf('--role') + 1]
          $key = "$principal/$roleId"
          if ($arguments[2] -eq 'list') {
            if ($fixture.vaultRoles[$key]) { ,@($fixture.vaultRoles[$key]) } else { ,@() }
          }
          else {
            if ($arguments[2] -ne 'create' -or $arguments -notcontains $target.vaultId) { throw 'Unexpected role assignment.' }
            $fixture.writes.Add('vault-role')
            $roleSubscription = if ($fixture.roleSubscription) { $fixture.roleSubscription } else { $env:AZURE_SUBSCRIPTION_ID }
            $definition = "/subscriptions/$roleSubscription/providers/Microsoft.Authorization/roleDefinitions/$roleId"
            if ($fixture.uppercaseRoleDefinitions) { $definition = $definition.ToUpperInvariant() }
            $fixture.vaultRoles[$key] = @{
              scope = $target.vaultId; principalId = $principal
              roleDefinitionId = $definition
            }
            $fixture.vaultRoles[$key]
          }
        }
        'rest --method' {
          $method = $arguments[2]
          $url = $arguments[4]
          if ($url -ceq "https://management.azure.com/subscriptions/$($env:AZURE_SUBSCRIPTION_ID)?api-version=2022-12-01") {
            if ($method -cne 'get' -or $arguments.IndexOf('--subscription') -lt 0 -or
                $arguments[$arguments.IndexOf('--subscription') + 1] -cne $env:AZURE_SUBSCRIPTION_ID) {
              throw 'Unexpected ARM subscription read scope.'
            }
            $fixture.armSubscriptionReads++
            if ($fixture.armSubscriptionReadFails) { $global:LASTEXITCODE = 1 }
            $subscription = $fixture.armSubscription.Clone()
            if ($fixture.disableAfterSubscriptionReads -and $fixture.armSubscriptionReads -gt $fixture.disableAfterSubscriptionReads) {
              $subscription.state = 'Disabled'
            }
            $subscription
          }
          elseif ($url -like '*listCallbackUrl*') {
            if ($method -ne 'post' -or $url -ne "https://management.azure.com$($target.workflowId)/triggers/manual/listCallbackUrl?api-version=2019-05-01") {
              throw 'Unexpected callback target.'
            }
            if ($fixture.callbackDenied) { throw "Synthetic callback lookup failure containing $($fixture.callback)" }
            @{ value = $fixture.callback }
          }
          elseif ($method -ne 'get') { throw 'Unexpected Azure CLI mutation.' }
          elseif ($url -like 'https://graph.microsoft.com/*') {
            $uri = [uri] $url
            if ($uri.AbsolutePath -eq '/v1.0/groups') {
              $displayName = [uri]::UnescapeDataString($uri.Query) -replace '\?\$filter=displayName eq ''(.*?)''&.*$', '$1'
              @{ value = @($fixture.groups.Values | Where-Object displayName -EQ $displayName) }
            }
            else { $fixture.groups[$uri.AbsolutePath.Split('/')[-1]] }
          }
          elseif ($url -match '/jobSchedules\?') {
            $fixture.linkReads++
            $links = @($fixture.link | Where-Object { $_ })
            if ($fixture.link -and $fixture.nullListedPins) {
              $links = @(@{ id = $fixture.link.id; properties = (@{} + $fixture.link.properties) })
              $links[0].properties.parameters = $null
              if ($fixture.listedWorker) { $links[0].properties.runOn = $fixture.listedWorker }
            }
            if ($fixture.competing -and $fixture.linkReads -ge $fixture.competing) {
              $links += @{ id = "$($target.automationAccountId)/jobSchedules/00000000-0000-0000-0000-000000000046"; properties = @{ runbook = @{ name = $target.runbook }; schedule = @{ name = $target.schedule }; parameters = @{} } }
            }
            if ($fixture.paginate -and $url -notlike '*skiptoken*') {
              @{ value = @(); nextLink = "$url&skiptoken=next" }
            }
            else { @{ value = $links } }
          }
          elseif ($url -like '*/jobSchedules/*') {
            if ($fixture.link -and $fixture.nullExactPins) {
              $exact = @{ id = $fixture.link.id; properties = (@{} + $fixture.link.properties) }
              $exact.properties.parameters = $null
              $exact
            } else { $fixture.link }
          }
          elseif ($url -match '/(runtimeEnvironments|runbooks|schedules)\?') {
            $collection = ([uri] $url).AbsolutePath
            @{ value = @($fixture.resources.Values | Where-Object { $_.id.StartsWith("$collection/") }) }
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
        tags = @{ 'azd-env-name' = $env:AZURE_ENV_NAME; purpose = 'device-cleanup'; 'device-cleanup-inert-install' = '1'; 'device-cleanup-deployment' = $env:DEVICE_CLEANUP_DEPLOYMENT_NAME }
      }
    }

    function Approve-OfflinePreview {
      param($Fixture)
      $parameters = Read-DeviceCleanupParameters
      $selected = Get-DeviceCleanupContext
      $requested = Resolve-DeviceCleanupParameters $parameters.definitions $parameters.configured ([Environment]::GetEnvironmentVariables())
      $inventory = Get-DeviceCleanupInventory $selected $requested.values
      $review = Get-DeviceCleanupReview $selected $requested $inventory
      $env:DEVICE_CLEANUP_APPROVED_PLAN = $review.plan.reviewReference
      $Fixture.arm.outputs.DEVICE_CLEANUP_REVIEWED_PLAN.value = $review.plan.reviewReference
      $previewLine = & (Join-Path $repo 'scripts/preprovision.ps1') -WarningAction SilentlyContinue
      return ($previewLine -replace '^DEVICE_CLEANUP_PREVIEW ', '') | ConvertFrom-Json
    }

    function Invoke-OfflinePost {
      if (Get-Variable -Name outputs -ErrorAction SilentlyContinue) { throw 'Caller scope contains an outputs variable.' }
      $fixture.existing = $true
      & (Join-Path $repo 'scripts/postprovision.ps1')
    }
  }

  BeforeEach {
    $env:DEVICE_CLEANUP_APPROVED_PLAN = $null
    $global:DeviceCleanupOfflineHookFixture = @{
      callback = 'https://reviewed.example.test/trigger?sig=offline-reviewed-signature'
      writes = [Collections.Generic.List[string]]::new(); lock = $false; linkReads = 0; resources = @{}
      directoryPrincipalReads = 0; armSubscriptionReads = 0
      armSubscription = @{ subscriptionId = $env:AZURE_SUBSCRIPTION_ID; tenantId = $env:AZURE_TENANT_ID; state = 'Enabled' }
      groups = @{}; vaultRoles = @{}; assignments = [Collections.Generic.List[object]]::new(); servicePrincipals = @{}
    }
    $fixture = $global:DeviceCleanupOfflineHookFixture
    $files = Read-DeviceCleanupParameters
    $intent = Resolve-DeviceCleanupParameters $files.definitions $files.configured ([Environment]::GetEnvironmentVariables())
    $context = Get-DeviceCleanupContext
    $target = Get-DeviceCleanupTarget $context $intent.values
    $fixture.target = $target
    $graphApp = '00000003-0000-0000-c000-000000000000'
    $defenderApp = 'fc780465-2017-40d4-a0c5-307022471b92'
    $graphNames = @('Device.Read.All','Device.ReadWrite.All','Group.Read.All','GroupMember.Read.All','DeviceLocalCredential.Read.All','BitlockerKey.Read.All','ThreatHunting.Read.All','DeviceManagementManagedDevices.Read.All')
    foreach ($app in @($graphApp, $defenderApp)) {
      $names = if ($app -eq $graphApp) { $graphNames } else { @('Machine.Read.All') }
      $fixture.servicePrincipals[$app] = @{
        id = [guid]::NewGuid().ToString(); appId = $app
        appRoles = @($names | ForEach-Object { @{ id = [guid]::NewGuid().ToString(); value = $_; isEnabled = $true; allowedMemberTypes = @('Application') } })
      }
    }
    $armRecordOutputs = @{
      AZURE_SUBSCRIPTION_ID = @{ value = $context.subscriptionId }
      AZURE_TENANT_ID = @{ value = $context.tenantId }
      DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID = @{ value = $context.principalId }
      DEVICE_CLEANUP_DEPLOYMENT_NAME = @{ value = $env:DEVICE_CLEANUP_DEPLOYMENT_NAME }
      DEVICE_CLEANUP_REVIEWED_PLAN = @{ value = '' }
      DEVICE_CLEANUP_ARM_SCOPE_MATCHED = @{ value = $true }
      AUTOMATION_ACCOUNT_PRINCIPAL_ID = @{ value = $managedId }
      CLEANUP_SCHEDULE_START_TIME = @{ value = [datetimeoffset]::UtcNow.AddMinutes(15).ToString('o') }
    }
    foreach ($name in $DeviceCleanupOutputs.Keys) {
      $value = $intent.values[$name]
      if ($value -is [bool]) { $value = ([string] $value).ToLowerInvariant() }
      $armRecordOutputs[$DeviceCleanupOutputs[$name]] = @{ value = [string] $value }
    }
    $armRecordOutputs.AZURE_RESOURCE_GROUP.value = $target.resourceGroup
    $armRecordOutputs.AUTOMATION_ACCOUNT_NAME.value = $target.automationAccount
    $armRecordOutputs.DEVICE_ARCHIVE_KEY_VAULT_NAME.value = $target.vault
    $armRecordOutputs.LOGIC_APP_NOTIFICATION_WORKFLOW_NAME.value = $target.workflow
    $fixture.arm = @{
      id = "/subscriptions/$($context.subscriptionId)/providers/Microsoft.Resources/deployments/$($env:DEVICE_CLEANUP_DEPLOYMENT_NAME)"
      state = 'Succeeded'; location = 'eastus'; outputs = $armRecordOutputs
    }
    $fixture.resources[$target.resourceGroupId] = New-OfflineResource $target.resourceGroupId
    $fixture.resources[$target.resourceGroupId].name = $target.resourceGroup
    $fixture.resources[$target.automationAccountId] = New-OfflineResource $target.automationAccountId
    $fixture.resources[$target.automationAccountId].name = $target.automationAccount
    $fixture.resources[$target.automationAccountId].type = 'Microsoft.Automation/automationAccounts'
    $fixture.resources[$target.automationAccountId].identity = @{ type = 'SystemAssigned'; tenantId = $context.tenantId; principalId = $managedId }
    $fixture.resources[$target.vaultId] = New-OfflineResource $target.vaultId @{ tenantId = $context.tenantId; enableRbacAuthorization = $true; enablePurgeProtection = $true; softDeleteRetentionInDays = 90 }
    $fixture.resources[$target.vaultId].name = $target.vault
    $fixture.resources[$target.vaultId].type = 'Microsoft.KeyVault/vaults'
    $fixture.resources[$target.workflowId] = New-OfflineResource $target.workflowId
    $fixture.resources[$target.workflowId].name = $target.workflow
    $fixture.resources[$target.workflowId].type = 'Microsoft.Logic/workflows'
    $fixture.resources[$target.workflowId].state = 'Enabled'
    $fixture.resources[$target.workflowId].forward = $false
    $fixture.resources[$target.runtimeId] = New-OfflineResource $target.runtimeId @{ runtime = @{ language = 'PowerShell'; version = '7.6' } }
    $fixture.resources[$target.runbookId] = New-OfflineResource $target.runbookId @{ state = 'New'; runbookType = 'PowerShell'; runtimeEnvironment = $target.runtime }
    $fixture.resources[$target.scheduleId] = New-OfflineResource $target.scheduleId @{
      startTime = $armRecordOutputs.CLEANUP_SCHEDULE_START_TIME.value; nextRun = $armRecordOutputs.CLEANUP_SCHEDULE_START_TIME.value
      isEnabled = $true; frequency = 'Day'; interval = 1; timeZone = 'UTC'
    }

    Mock Invoke-RestMethod {
      $fixture = $global:DeviceCleanupOfflineHookFixture
      if ($Method -eq 'GET' -and $Uri -like '*servicePrincipalType') { return @{ id = $managedId; servicePrincipalType = 'ManagedIdentity' } }
      if ($Method -eq 'GET' -and $Uri -like '*appRoleAssignments') { return @{ value = @($fixture.assignments.ToArray()) } }
      if ($Method -eq 'PUT' -and $Uri -like '*/locks/*') {
        $fixture.writes.Add('lock')
        if ($fixture.failLock) { throw 'offline lock write failure' }
        $fixture.lock = $true
        if ($fixture.draftDuringLock) {
          $fixture.resources[$fixture.target.runbookId].properties.state = 'Edit'
          $fixture.draft = $fixture.draftDuringLock
        }
        return
      }
      if ($Method -eq 'POST' -and $Uri -like '*/v1.0/groups') {
        $fixture.writes.Add('group')
        $group = $Body | ConvertFrom-Json -AsHashtable
        $group.id = [guid]::NewGuid().ToString()
        if (-not $group.groupTypes) { $group.groupTypes = @() }
        if ($group.displayName -eq 'device-cleanup-recovery' -and $fixture.recoveryCreateOverrides) {
          foreach ($key in $fixture.recoveryCreateOverrides.Keys) { $group[$key] = $fixture.recoveryCreateOverrides[$key] }
        }
        $fixture.groups[$group.id] = $group
        return $group
      }
      if ($Method -eq 'POST' -and $Uri -like '*appRoleAssignments') {
        if ($fixture.failGrant -and $fixture.assignments.Count -ge $fixture.failGrant) { throw 'Synthetic failed grant' }
        $assignment = $Body | ConvertFrom-Json -AsHashtable
        $fixture.assignments.Add($assignment)
        $fixture.writes.Add('app-role')
        return $assignment
      }
      throw 'Unexpected mocked REST request.'
    }
    Mock Invoke-WebRequest {
      $fixture = $global:DeviceCleanupOfflineHookFixture
      $target = $fixture.target
      $path = ([uri] $Uri).AbsolutePath
      if ($Method -eq 'PUT' -and $path -eq "$($target.runbookId)/draft/content") {
        $fixture.writes.Add('draft')
        $fixture.draft = $Body
        $fixture.resources[$target.runbookId].properties.state = 'Edit'
        if ($fixture.asyncRunbookWrites) { return @{ StatusCode = 202 } }
      } elseif ($Method -eq 'POST' -and $path -eq "$($target.runbookId)/publish") {
        $fixture.writes.Add('publish')
        if ($fixture.failPublish) { throw 'Synthetic publish failure' }
        $fixture.resources[$target.runbookId].properties.state = 'Published'
        $fixture.content = $fixture.draft
        if ($fixture.asyncRunbookWrites) { return @{ StatusCode = 202 } }
      } elseif ($Method -eq 'PUT' -and $path -like '*/jobSchedules/*') {
        $fixture.writes.Add('link')
        $parameters = ($Body | ConvertFrom-Json -AsHashtable).properties
        if ($fixture.failLink) { throw 'offline ambiguous link result' }
        $fixture.link = @{ id = $path; properties = $parameters }
        if ($fixture.lostResponse) { throw 'Synthetic transport loss after acceptance' }
      } elseif (($path -eq "$($target.runbookId)/draft/content" -or $path -eq "$($target.runbookId)/content") -and -not $Method) {
        $content = if ($path -like '*/draft/content') {
          $fixture.draftReads++
          if ($fixture.draftAfterReview -and $fixture.draftReads -ge 3) { $fixture.draftAfterReview }
          else { $fixture.draft }
        } else { $fixture.content }
        $delayKey = if ($path -like '*/draft/content') { 'asyncDraftReadDelay' } else { 'asyncPublishReadDelay' }
        if ($content -and $fixture[$delayKey] -gt 0) {
          $fixture[$delayKey]--
          $content = $null
        }
        if (-not $content) {
          $response = [System.Net.Http.HttpResponseMessage]::new([System.Net.HttpStatusCode]::NotFound)
          throw [Microsoft.PowerShell.Commands.HttpResponseException]::new('Synthetic missing runbook content', $response)
        }
        return @{ StatusCode = 200; Content = $content }
      } else { throw 'Unexpected mocked Automation request.' }
      return @{ StatusCode = 200 }
    }
  }

  AfterAll {
    Remove-Variable -Scope Global -Name DeviceCleanupOfflineHookFixture -ErrorAction SilentlyContinue
    foreach ($key in $savedEnvironment.Keys) { Set-Item "Env:$key" -Value $savedEnvironment[$key] }
  }


  It 'runs fresh hooks with stale outputs and pins inert actions, the caps and the exact exclusion' {
    $env:DEVICE_DISABLE_ENABLED = 'true'
    $env:DEVICE_DELETE_ENABLED = 'true'
    $env:INTUNE_CHECKIN_ATTRIBUTE_NUMBER = '14'
    $env:LOGIC_APP_NOTIFICATIONS_ENABLED = 'false'
    $env:LOGIC_APP_NOTIFY_ON_SUCCESS = 'false'
    $env:LOGIC_APP_NOTIFY_ON_FAILURE = 'false'
    $env:LOGIC_APP_NOTIFY_ON_NO_ACTION = 'true'
    $preview = Approve-OfflinePreview $fixture
    $preview.mode | Should -Be 'fresh'
    $preview.effective.DisableEnabled | Should -Be 'false'
    $preview.effective.IntuneCheckInAttributeNumber | Should -Be '0'
    $preview.notificationEffects.destination | Should -Be 'pending-provisioning'
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    $defaults = Get-DeviceCleanupLiteralDefaults $fixture.content
    $defaults.NotificationsEnabled | Should -BeExactly 'true'
    $defaults.TenantId | Should -BeExactly $env:AZURE_TENANT_ID
    $defaults.NotifyOnSuccess | Should -BeExactly 'true'
    $defaults.NotifyOnFailure | Should -BeExactly 'true'
    $defaults.NotifyOnNoAction | Should -BeExactly 'false'
    [string]::Equals($defaults.NotificationCallbackUrl, $fixture.callback, [StringComparison]::Ordinal) | Should -BeTrue
    $fixture.link.id | Should -Be $preview.scheduleLinkId
    $fixture.link.properties.parameters.MaxDisableCount | Should -Be '20'
    $fixture.link.properties.parameters.ExcludedDeviceGroupId | Should -BeIn $fixture.groups.Keys
    $fixture.link.properties.parameters.Contains('DisableBatchOverrideCount') | Should -BeFalse
    $fixture.writes[-1] | Should -Be 'link'
    $fixture.writes | Should -Contain 'lock'
    $fixture.writes | Should -Contain 'publish'
  }

  It 'confirms asynchronous runbook writes from the exact content when Azure omits a polling URL' {
    $fixture.asyncRunbookWrites = $true
    $fixture.asyncDraftReadDelay = 1
    $fixture.asyncPublishReadDelay = 1
    Mock Start-Sleep {}
    $null = Approve-OfflinePreview $fixture
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    @($fixture.writes | Where-Object { $_ -in 'draft','publish','link' }) | Should -Be @('draft','publish','link')
    Should -Invoke Start-Sleep -Times 2 -Exactly
  }

  It 'stops before publication or schedule attachment when asynchronous draft upload cannot be verified' {
    $fixture.asyncRunbookWrites = $true
    $fixture.asyncDraftReadDelay = 30
    Mock Start-Sleep {}
    $null = Approve-OfflinePreview $fixture
    { Invoke-OfflinePost } | Should -Throw '*Automation could not confirm*'
    @($fixture.writes | Where-Object { $_ -in 'draft','publish','link' }) | Should -Be @('draft')
  }

  It 'verifies a new association by exact pins when the Azure list summary omits them' {
    $fixture.nullListedPins = $true
    $preview = Approve-OfflinePreview $fixture
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    $fixture.link.id | Should -BeExactly $preview.scheduleLinkId
    $fixture.link.properties.parameters.DisableEnabled | Should -BeExactly 'false'
    $fixture.link.properties.parameters.DeleteEnabled | Should -BeExactly 'false'
  }

  It 'rejects a new association when the exact resource also omits the pins' {
    $fixture.nullListedPins = $true
    $fixture.nullExactPins = $true
    $null = Approve-OfflinePreview $fixture
    { Invoke-OfflinePost } | Should -Throw '*Automation link parameters are unknown*'
    @($fixture.writes | Where-Object { $_ -eq 'link' }).Count | Should -Be 1
  }

  It 'rejects an association disagreement even when only the exact resource supplies parameters' {
    $fixture.nullListedPins = $true
    $fixture.listedWorker = 'unexpected-worker'
    $null = Approve-OfflinePreview $fixture
    { Invoke-OfflinePost } | Should -Throw '*Automation link listing and exact read disagree*'
  }

  It 'rejects an unverified live subscription before any directory read in either hook: <Case>' -TestCases @(
    @{ Case = 'disabled'; Key = 'state'; Value = 'Disabled'; ErrorPattern = '*ARM subscription*Enabled*' }
    @{ Case = 'incorrect state casing'; Key = 'state'; Value = 'enabled'; ErrorPattern = '*ARM subscription*Enabled*' }
    @{ Case = 'missing state'; Key = 'state'; Value = $null; ErrorPattern = '*ARM subscription*Enabled*' }
    @{ Case = 'different subscription'; Key = 'subscriptionId'; Value = 'e0000000-0000-0000-0000-000000000005'; ErrorPattern = '*ARM subscription*Enabled*' }
    @{ Case = 'different tenant'; Key = 'tenantId'; Value = 'e0000000-0000-0000-0000-000000000005'; ErrorPattern = '*ARM subscription*Enabled*' }
    @{ Case = 'CLI read failure'; Key = ''; Value = $null; ErrorPattern = '*Azure read failed*' }
  ) {
    param($Case, $Key, $Value, $ErrorPattern)

    Approve-OfflinePreview $fixture | Out-Null
    if ($Key) { $fixture.armSubscription[$Key] = $Value }
    else { $fixture.armSubscriptionReadFails = $true }

    $principalReads = $fixture.directoryPrincipalReads
    $subscriptionReads = $fixture.armSubscriptionReads
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw $ErrorPattern
    { Invoke-OfflinePost } | Should -Throw $ErrorPattern
    $fixture.directoryPrincipalReads | Should -Be $principalReads
    $fixture.armSubscriptionReads | Should -Be ($subscriptionReads + 2)
    $fixture.writes.Count | Should -Be 0
  }

  It 'rechecks the live subscription after directory discovery and before postprovision writes' {
    Approve-OfflinePreview $fixture | Out-Null
    $fixture.disableAfterSubscriptionReads = $fixture.armSubscriptionReads + 1

    { Invoke-OfflinePost } | Should -Throw '*ARM subscription*Enabled*'
    $fixture.armSubscriptionReads | Should -Be ($fixture.disableAfterSubscriptionReads + 1)
    $fixture.writes.Count | Should -Be 0
  }

  It 'fails a fresh typed active request and an unbound write request in the entry script' {
    $env:DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED = 'true'
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw '*Unbound setting*'
    Remove-Item Env:DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED
    $testRoot = Join-Path $TestDrive 'active'
    New-Item -ItemType Directory $testRoot | Out-Null
    foreach ($folder in @('scripts', 'infra', 'runbooks')) { Copy-Item -Recurse (Join-Path $repo $folder) $testRoot }
    $path = Join-Path $testRoot 'infra/main.parameters.json'
    $json = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable
    $json.parameters.disableEnabled.value = $true
    $json | ConvertTo-Json -Depth 12 | Set-Content $path
    { & (Join-Path $testRoot 'scripts/preprovision.ps1') } | Should -Throw "*writes requested in 'disableEnabled'*"
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects a fresh unsupported secret prefix before review from either hook' {
    $null = Approve-OfflinePreview $fixture
    $testRoot = Join-Path $TestDrive 'unsupported-prefix'
    New-Item -ItemType Directory $testRoot | Out-Null
    foreach ($folder in @('scripts', 'infra', 'runbooks')) { Copy-Item -Recurse (Join-Path $repo $folder) $testRoot }
    $path = Join-Path $testRoot 'infra/main.parameters.json'
    $json = Get-Content $path -Raw | ConvertFrom-Json -AsHashtable
    $invalidPrefix = "team$([char] 0x2019)s"
    $json.parameters.secretNamePrefix = @{ value = $invalidPrefix }
    $json | ConvertTo-Json -Depth 12 | Set-Content $path
    $fixture.arm.outputs.DEVICE_SECRET_PREFIX.value = $invalidPrefix
    foreach ($hook in @('preprovision', 'postprovision')) {
      $messages = try { & (Join-Path $testRoot "scripts/$hook.ps1") *>&1 } catch { $_.Exception.Message }
      $diagnostic = $messages -join ' '
      $diagnostic | Should -Match 'secretNamePrefix'
      $diagnostic | Should -Not -Match "DEVICE_CLEANUP_PREVIEW|$invalidPrefix"
    }
    $fixture.writes.Count | Should -Be 0
  }

  It 'round-trips ASCII and typographic quotes and PowerShell metacharacters in the callback through both hooks' {
    $fixture.callback = $fixture.callback + '&token=' + [string] [char] 39 + [string] [char] 34 +
      [string] [char] 0x2018 + [string] [char] 0x2019 + [string] [char] 0x201A + [string] [char] 0x201B +
      [string] [char] 0x201C + [string] [char] 0x201D + '`$(offline-test-value)'
    $preview = Approve-OfflinePreview $fixture
    $hookOutput = Invoke-OfflinePost *>&1
    $defaults = Get-DeviceCleanupLiteralDefaults $fixture.content
    [string]::Equals($defaults.NotificationCallbackUrl, $fixture.callback, [StringComparison]::Ordinal) | Should -BeTrue
    $defaults.ExcludedDeviceGroupId | Should -BeExactly $fixture.link.properties.parameters.ExcludedDeviceGroupId
    $rerun = Approve-OfflinePreview $fixture
    $rerun.notificationEffects.destination | Should -Be 'verified'
    (@($preview | ConvertTo-Json -Depth 20) + @($hookOutput) + @($rerun | ConvertTo-Json -Depth 20) -join ' ') |
      Should -Not -Match 'offline-reviewed-signature|offline-test-value'
  }

  It 'rejects a newline in callback evidence before any postprovision writes' {
    $null = Approve-OfflinePreview $fixture
    $fixture.callback += "`r`noffline-multiline-token"
    $messages = try { Invoke-OfflinePost *>&1 } catch { $_.Exception.Message }
    ($messages -join ' ') | Should -Match 'notification destination could not be verified'
    ($messages -join ' ') | Should -Not -Match 'offline-reviewed-signature|offline-multiline-token'
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects a runbook with a parser error outside its parameter block before any postprovision writes' {
    $source = Get-Content -Raw (Join-Path $repo 'runbooks/DeviceCleanup.ps1')
    $fixture.invalidSource = "$source`nif (`$true) {`n"
    Mock Get-Content { [IO.File]::ReadAllText($LiteralPath) }
    Mock Get-Content { $fixture.invalidSource } -ParameterFilter { $LiteralPath -like '*runbooks/DeviceCleanup.ps1' }
    $null = Approve-OfflinePreview $fixture
    { Invoke-OfflinePost } | Should -Throw '*runbook template*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'runs a paginated legacy rerun with pins, published omissions, cadence and conditional assignment parity' {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $fixture.resources[$target.resourceGroupId].tags.Remove('device-cleanup-inert-install')
    $fixture.paginate = $true
    $fixture.link.id = "$($target.automationAccountId)/jobSchedules/00000000-0000-0000-0000-000000000045"
    $fixture.link.properties.parameters = @{ DisableEnabled = 'true'; MaxDisableCount = '3'; DefenderCheckInAttributeNumber = '15' }
    $fixture.link.properties.runOn = 'legacy-worker'
    $fixture.content = $fixture.content.Replace("[string] `$IntuneCheckInAttributeNumber = '0'", "[string] `$IntuneCheckInAttributeNumber = '14'").Replace("[string] `$AdvancedHuntingEnabled = 'true'", "[string] `$AdvancedHuntingEnabled = 'false'")
    $dynamicName = "$($target.environment) - Intune stale devices"
    $dynamicRule = 'device.extensionAttribute14 -startsWith "Stale|"'
    $dynamicId = '00000000-0000-0000-0000-000000000054'
    $fixture.groups[$dynamicId] = @{
      id = $dynamicId; displayName = $dynamicName; groupTypes = @('DynamicMembership'); securityEnabled = $true; mailEnabled = $false
      membershipRule = $dynamicRule; membershipRuleProcessingState = 'On'
      description = "Managed by azd-device-cleanup environment '$($target.environment)'. Default purpose: devices whose Intune-derived extension attribute is stale. Membership rule: $dynamicRule"
    }
    $fixture.resources[$target.scheduleId].properties.interval = 2
    $fixture.resources[$target.scheduleId].properties.isEnabled = $false
    $fixture.writes.Clear()
    $before = $fixture.link | ConvertTo-Json -Depth 8
    $preview = Approve-OfflinePreview $fixture
    $preview.mode | Should -Be 'linked'
    $preview.worker | Should -Be 'legacy-worker'
    $preview.effective.DisableEnabled | Should -Be 'true'
    $preview.effective.MaxDisableCount | Should -Be '3'
    $preview.effective.IntuneCheckInAttributeNumber | Should -Be '14'
    $preview.effectiveSources.IntuneCheckInAttributeNumber | Should -Be 'published-default'
    $preview.omittedParameters | Should -Contain 'ExcludedDeviceGroupId'
    $preview.graphPermissions | Should -Contain 'DeviceManagementManagedDevices.Read.All'
    $preview.graphPermissions | Should -Not -Contain 'ThreatHunting.Read.All'
    $preview.defenderPermissions | Should -Contain 'Machine.Read.All'
    $preview.cadence.enabled | Should -BeFalse
    $preview.cadence.interval | Should -Be 2
    $preview.groups.intune.id | Should -Be $dynamicId
    $null = Invoke-OfflinePost
    ($fixture.link | ConvertTo-Json -Depth 8) | Should -BeExactly $before
    @($fixture.writes | Where-Object { $_ -eq 'app-role' }).Count | Should -Be 2
    $fixture.writes | Should -Not -Contain 'link'
    $fixture.writes | Should -Not -Contain 'publish'
    $fixture.writes | Should -Not -Contain 'group'
  }

  It 'resumes partial grant failure without repeating successful assignments or groups' {
    $null = Approve-OfflinePreview $fixture
    $fixture.failGrant = 2
    { Invoke-OfflinePost } | Should -Throw '*could not verify or complete*'
    $fixture.assignments.Count | Should -Be 2
    $fixture.groups.Count | Should -Be 2
    $fixture.link | Should -BeNullOrEmpty
    $fixture.failGrant = 0
    $preview = Approve-OfflinePreview $fixture
    $preview.mode | Should -Be 'partial'
    $null = Invoke-OfflinePost
    $fixture.assignments.Count | Should -Be 7
    @($fixture.writes | Where-Object { $_ -eq 'group' }).Count | Should -Be 2
    @($fixture.writes | Where-Object { $_ -eq 'vault-role' }).Count | Should -Be 2
    $fixture.link.id | Should -Be $preview.scheduleLinkId
  }

  It 'publishes the exact interrupted draft without reupload (published source present: <HasPublished>)' -ForEach @(
    @{ HasPublished = $false }
    @{ HasPublished = $true }
  ) {
    $firstPreview = Approve-OfflinePreview $fixture
    $fixture.failPublish = $true
    { Invoke-OfflinePost } | Should -Throw '*could not confirm the requested operation*'
    $draft = $fixture.draft
    if ($HasPublished) {
      $fixture.content = $draft.Replace("[string] `$MaxDisableCount = '20'", "[string] `$MaxDisableCount = '12'")
    }
    $fixture.failPublish = $false
    $fixture.writes.Clear()
    $preview = Approve-OfflinePreview $fixture
    $preview.mode | Should -Be 'partial'
    $preview.scheduleLinkId | Should -Be $firstPreview.scheduleLinkId
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    [string]::Equals($fixture.content, $draft, [StringComparison]::Ordinal) | Should -BeTrue
    $fixture.link.id | Should -Be $firstPreview.scheduleLinkId
    $fixture.writes.ToArray() -join ',' | Should -BeExactly 'publish,link'
  }

  It 'blocks a competing draft over an inert published source in both hooks before any writes (<Case>)' -ForEach @(
    @{ Case = 'different default' }
    @{ Case = 'soft hyphen' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $fixture.link = $null
    $null = Approve-OfflinePreview $fixture
    $fixture.resources[$target.runbookId].properties.state = 'Edit'
    $fixture.draft = if ($Case -eq 'soft hyphen') {
      $fixture.content.Replace($fixture.callback, $fixture.callback.Insert($fixture.callback.Length - 1, [string] [char] 0x00AD))
    } else {
      $fixture.content.Replace("[string] `$MaxDisableCount = '20'", "[string] `$MaxDisableCount = '12'")
    }
    $competingDraft = $fixture.draft
    $fixture.writes.Clear()
    foreach ($hook in @('preprovision', 'postprovision')) {
      $messages = [Collections.Generic.List[string]]::new()
      try {
        & (Join-Path $repo "scripts/$hook.ps1") *>&1 | ForEach-Object { $messages.Add([string] $_) }
      }
      catch {
        $_.Exception.Message | Should -Match 'independent Automation draft'
        $messages.Add($_.Exception.Message)
      }
      ($messages -join ' ') | Should -Match 'independent Automation draft'
      ($messages -join ' ') | Should -Not -Match 'DEVICE_CLEANUP_PREVIEW|reviewed\.example\.test|offline-reviewed-signatur'
    }
    $fixture.writes.Count | Should -Be 0
    [string]::Equals($fixture.draft, $competingDraft, [StringComparison]::Ordinal) | Should -BeTrue
    $fixture.link | Should -BeNullOrEmpty
  }

  It 'rejects a soft hyphen added to the draft on postprovision readback before any writes' {
    $null = Approve-OfflinePreview $fixture
    $fixture.failPublish = $true
    { Invoke-OfflinePost } | Should -Throw '*could not confirm the requested operation*'
    $fixture.failPublish = $false
    $null = Approve-OfflinePreview $fixture
    $fixture.draftReads = 0
    $fixture.draftAfterReview = $fixture.draft.Replace($fixture.callback, $fixture.callback.Insert($fixture.callback.Length - 1, [string] [char] 0x00AD))
    $fixture.writes.Clear()
    $messages = [Collections.Generic.List[string]]::new()
    try { Invoke-OfflinePost *>&1 | ForEach-Object { $messages.Add([string] $_) } }
    catch { $messages.Add($_.Exception.Message) }
    ($messages -join ' ') | Should -Match 'Runbook content changed'
    ($messages -join ' ') | Should -Not -Match 'reviewed\.example\.test|offline-reviewed-signatur'
    $fixture.draftReads | Should -Be 3
    $fixture.writes.Count | Should -Be 0
    $fixture.link | Should -BeNullOrEmpty
  }

  It 'stops before grants or upload if a draft appears during lock creation' {
    $null = Approve-OfflinePreview $fixture
    $fixture.draftDuringLock = 'Synthetic competing draft'
    { Invoke-OfflinePost } | Should -Throw '*runbook state changed after review*'
    $fixture.writes | Should -Not -Contain 'vault-role'
    $fixture.writes | Should -Not -Contain 'app-role'
    $fixture.writes | Should -Not -Contain 'draft'
    $fixture.draft | Should -BeExactly $fixture.draftDuringLock
  }

  It 'reports only the verified linked destination and uses a pin over a different published default' {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $otherCallback = 'https://other.example.test/trigger?sig=offline-other-signature'
    $fixture.content = $fixture.content.Replace($fixture.callback, $otherCallback)
    $fixture.link.properties.parameters.NotificationsEnabled = 'TrUe'
    $fixture.link.properties.parameters.NotificationCallbackUrl = $fixture.callback
    $fixture.resources[$target.workflowId].forward = $true
    $preview = Approve-OfflinePreview $fixture
    $preview.notificationEffects.workflow | Should -Be $target.workflow
    $preview.notificationEffects.destination | Should -Be 'verified'
    $preview.notificationEffects.downstreamForwarding | Should -BeTrue
    $fixture.writes.Clear()
    $hookOutput = Invoke-OfflinePost *>&1
    ($preview | ConvertTo-Json -Depth 20 -Compress) | Should -Not -Match 'https://(reviewed|other)\.example\.test|offline-(reviewed|other)-signature'
    ($hookOutput | Out-String) | Should -Not -Match 'https://(reviewed|other)\.example\.test|offline-(reviewed|other)-signature'
    $fixture.writes.Count | Should -Be 0
    $fixture.content.Contains($otherCallback) | Should -BeTrue
  }

  It 'rejects a notification tenant mismatch in the <MismatchTarget> before writing' -ForEach @(
    @{ MismatchTarget = 'published default' }
    @{ MismatchTarget = 'schedule pin' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $null = Approve-OfflinePreview $fixture
    $otherTenant = [guid]::NewGuid().ToString()
    if ($MismatchTarget -eq 'published default') {
      $fixture.content = $fixture.content.Replace($env:AZURE_TENANT_ID, $otherTenant)
    } else {
      $fixture.link.properties.parameters.TenantId = $otherTenant
    }
    $fixture.writes.Clear()
    $parameterFiles = Read-DeviceCleanupParameters
    $requested = Resolve-DeviceCleanupParameters $parameterFiles.definitions $parameterFiles.configured ([Environment]::GetEnvironmentVariables())
    $selected = Get-DeviceCleanupContext
    $inventory = Get-DeviceCleanupInventory $selected $requested.values
    { Get-DeviceCleanupReview $selected $requested $inventory } | Should -Throw '*unsafe limits, exclusions, or target settings*'
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw '*unsafe limits, exclusions, or target settings*'
    { Invoke-OfflinePost } | Should -Throw '*unsafe limits, exclusions, or target settings*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects malformed linked forwarding evidence before emitting a preview or writing (<Case>)' -ForEach @(
    @{ Case = 'string'; Evidence = 'https://forwarding.example.test/trigger?sig=offline-forwarding-signature' }
    @{ Case = 'numeric'; Evidence = 1 }
    @{ Case = 'missing'; Evidence = $null }
  ) {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $null = Approve-OfflinePreview $fixture
    $fixture.resources[$target.workflowId].forward = $Evidence
    $fixture.writes.Clear()
    foreach ($hook in @('preprovision', 'postprovision')) {
      $messages = [Collections.Generic.List[string]]::new()
      try { & (Join-Path $repo "scripts/$hook.ps1") *>&1 | ForEach-Object { $messages.Add([string] $_) } }
      catch { $messages.Add($_.Exception.Message) }
      ($messages -join ' ') | Should -Match 'workflow forwarding evidence'
      ($messages -join ' ') | Should -Not -Match 'DEVICE_CLEANUP_PREVIEW|forwarding\.example\.test|offline-forwarding-signature'
    }
    $fixture.writes.Count | Should -Be 0
  }

  It 'routes an unverified linked callback to maintenance without disclosing either URL (<Case>)' -ForEach @(
    @{ Case = 'published default mismatch' }
    @{ Case = 'schedule pin mismatch' }
    @{ Case = 'schedule pin soft hyphen' }
    @{ Case = 'empty effective pin' }
    @{ Case = 'lookup failed' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $null = Approve-OfflinePreview $fixture
    $otherCallback = 'https://other.example.test/trigger?sig=offline-other-signature'
    switch ($Case) {
      'published default mismatch' { $fixture.content = $fixture.content.Replace($fixture.callback, $otherCallback) }
      'schedule pin mismatch' { $fixture.link.properties.parameters.NotificationCallbackUrl = $otherCallback }
      'schedule pin soft hyphen' {
        $otherCallback = $fixture.callback.Insert($fixture.callback.Length - 1, [string] [char] 0x00AD)
        $fixture.link.properties.parameters.NotificationCallbackUrl = $otherCallback
      }
      'empty effective pin' { $fixture.link.properties.parameters.NotificationCallbackUrl = '' }
      'lookup failed' { $fixture.callbackDenied = $true }
    }
    $fixture.writes.Clear()
    foreach ($hook in @('preprovision', 'postprovision')) {
      $messages = [Collections.Generic.List[string]]::new()
      try {
        & (Join-Path $repo "scripts/$hook.ps1") *>&1 | ForEach-Object { $messages.Add([string] $_) }
      }
      catch { $messages.Add($_.Exception.Message) }
      $diagnostic = $messages -join ' '
      $diagnostic | Should -Match 'notification destination.*controlled maintenance'
      $diagnostic | Should -Not -Match 'DEVICE_CLEANUP_PREVIEW|https://(reviewed|other)\.example\.test|offline-(reviewed|other)-signatur'
    }
    $fixture.writes.Count | Should -Be 0
    $fixture.link | Should -Not -BeNullOrEmpty
  }

  It 'preserves a linked schedule with notifications pinned off when callback lookup is unavailable' {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $fixture.link.properties.parameters.NotificationsEnabled = 'FaLsE'
    $fixture.callbackDenied = $true
    $preview = Approve-OfflinePreview $fixture
    $preview.notificationEffects.enabled | Should -BeFalse
    $preview.notificationEffects.workflow | Should -BeNullOrEmpty
    $preview.notificationEffects.destination | Should -Be 'disabled'
    $fixture.writes.Clear()
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects malformed linked pins and worker tokens in both hooks before writes (<InputName>)' -ForEach @(
    @{ InputName = 'NotificationsEnabled'; MalformedToken = "true`n"; Diagnostic = 'Cannot verify boolean runbook input' }
    @{ InputName = 'DisableEnabled'; MalformedToken = "true`n"; Diagnostic = 'Cannot verify boolean runbook input' }
    @{ InputName = 'SecretNamePrefix'; MalformedToken = "device`n"; Diagnostic = 'unsafe limits, exclusions, or target settings' }
    @{ InputName = 'Worker'; MalformedToken = "legacy-worker`n"; Diagnostic = 'worker group is unrecognized' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $null = Approve-OfflinePreview $fixture
    $fixture.callbackDenied = $true
    $fixture.link.properties.parameters.NotificationCallbackUrl = 'https://other.example.test/trigger?sig=offline-other-signature'
    if ($InputName -eq 'Worker') { $fixture.link.properties.runOn = $MalformedToken }
    else { $fixture.link.properties.parameters[$InputName] = $MalformedToken }
    $fixture.writes.Clear()
    [int][char] $MalformedToken[-1] | Should -Be 10
    $observations = @{}
    foreach ($hook in @('preprovision', 'postprovision')) {
      $messages = [Collections.Generic.List[string]]::new()
      try { & (Join-Path $repo "scripts/$hook.ps1") *>&1 | ForEach-Object { $messages.Add([string] $_) } }
      catch { $messages.Add($_.Exception.Message) }
      $observations[$hook] = $messages -join ' '
    }
    foreach ($hook in $observations.Keys) {
      ($observations[$hook] -match $Diagnostic) | Should -BeTrue -Because "$hook must reject $InputName during validation"
      ($observations[$hook] -match 'DEVICE_CLEANUP_PREVIEW|(reviewed|other)\.example\.test|offline-(reviewed|other)-signature') | Should -BeFalse
    }
    $fixture.writes.Count | Should -Be 0
  }

  It 'refuses same-name group evidence drift before either hook writes (<Case>)' -ForEach @(
    @{ Case = 'recovery marker'; Role = 'recovery' }
    @{ Case = 'recovery security flag'; Role = 'recovery' }
    @{ Case = 'dynamic rule'; Role = 'intune' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    if ($Role -eq 'intune') {
      $fixture.link.properties.parameters.IntuneCheckInAttributeNumber = '14'
      $rule = 'device.extensionAttribute14 -startsWith "Stale|"'
      $id = '00000000-0000-0000-0000-000000000054'
      $fixture.groups[$id] = @{
        id = $id; displayName = "$($target.environment) - Intune stale devices"
        groupTypes = @('DynamicMembership'); securityEnabled = $true; mailEnabled = $false
        membershipRule = $rule; membershipRuleProcessingState = 'On'
        description = "Managed by azd-device-cleanup environment '$($target.environment)'. Default purpose: devices whose Intune-derived extension attribute is stale. Membership rule: $rule"
      }
    }
    $null = Approve-OfflinePreview $fixture
    $recovery = $fixture.groups.Values | Where-Object displayName -EQ 'device-cleanup-recovery'
    $fixture.vaultRoles.Clear()
    switch ($Case) {
      'recovery marker' { $recovery.description = $recovery.description.Insert(3, [string] [char] 0x00AD) }
      'recovery security flag' { $recovery.securityEnabled = 'true' }
      'dynamic rule' { $fixture.groups[$id].membershipRule = $rule.Insert(3, [string] [char] 0x00AD) }
    }
    $fixture.writes.Clear()
    $errorsByHook = @{}
    foreach ($hook in @('preprovision', 'postprovision')) {
      try { $null = & (Join-Path $repo "scripts/$hook.ps1") -WarningAction SilentlyContinue }
      catch { $errorsByHook[$hook] = $_.Exception.Message }
    }
    $fixture.vaultRoles.Count | Should -Be 0
    $fixture.writes.Count | Should -Be 0
    foreach ($hook in @('preprovision', 'postprovision')) {
      $errorsByHook[$hook] | Should -Match "Cannot verify the exact owned $Role group"
    }
  }

  It 'stops before any vault grant if the created recovery group response differs (<Field>)' -ForEach @(
    @{ Field = 'description' }
    @{ Field = 'mailEnabled' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $group = (Get-DeviceCleanupGroups $intent.values).recovery
    $fixture.recoveryCreateOverrides = if ($Field -eq 'description') {
      @{ description = $group.description.Insert(3, [string] [char] 0x00AD) }
    } else { @{ mailEnabled = 0 } }
    $creationError = $null
    try { $null = Invoke-OfflinePost }
    catch { $creationError = $_.Exception.Message }
    $fixture.writes | Should -Contain 'group'
    $fixture.writes | Should -Not -Contain 'vault-role'
    $fixture.vaultRoles.Count | Should -Be 0
    $creationError | Should -Match 'Could not verify the created Entra group'
  }

  It 'rejects an altered inert marker in both hooks before writes' {
    $fixture.existing = $true
    $null = Approve-OfflinePreview $fixture
    $fixture.resources[$target.resourceGroupId].tags.'device-cleanup-inert-install' = "1$([char] 0x00AD)"
    foreach ($hook in @('preprovision', 'postprovision')) {
      { & (Join-Path $repo "scripts/$hook.ps1") } | Should -Throw '*without retained inert installation evidence*'
    }
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects a linguistically equal but different live ARM output before writes' {
    $null = Approve-OfflinePreview $fixture
    $fixture.arm.outputs.DEVICE_DISABLE_ENABLED.value = "false$([char] 0x00AD)"
    { Invoke-OfflinePost } | Should -Throw '*DEVICE_DISABLE_ENABLED*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'accepts casing differences in valid ARM scope and managed identity GUIDs' {
    $null = Approve-OfflinePreview $fixture
    foreach ($key in @('AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID', 'DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID', 'AUTOMATION_ACCOUNT_PRINCIPAL_ID')) {
      $fixture.arm.outputs[$key].value = $fixture.arm.outputs[$key].value.ToUpperInvariant()
    }
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
  }

  It 'rejects malformed or divergent ARM GUIDs and case drift in the approval reference (<Key>)' -ForEach @(
    @{ Key = 'AZURE_TENANT_ID'; Change = 'braced'; Diagnostic = 'AZURE_TENANT_ID' }
    @{ Key = 'DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID'; Change = 'different'; Diagnostic = 'DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID' }
    @{ Key = 'AUTOMATION_ACCOUNT_PRINCIPAL_ID'; Change = 'different'; Diagnostic = 'managed identity differ' }
    @{ Key = 'DEVICE_CLEANUP_REVIEWED_PLAN'; Change = 'case'; Diagnostic = 'DEVICE_CLEANUP_REVIEWED_PLAN' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $output = $fixture.arm.outputs[$Key]
    $output.value = switch ($Change) {
      'braced' { '{' + $output.value + '}' }
      'different' { 'e0000000-0000-0000-0000-000000000007' }
      'case' { $output.value.ToUpperInvariant() }
    }
    { Invoke-OfflinePost } | Should -Throw "*$Diagnostic*"
    $fixture.writes.Count | Should -Be 0
  }

  It 'accepts casing differences in both created and existing vault role definition IDs' {
    $null = Approve-OfflinePreview $fixture
    $fixture.uppercaseRoleDefinitions = $true
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    @($fixture.writes | Where-Object { $_ -eq 'vault-role' }).Count | Should -Be 2
    $null = Approve-OfflinePreview $fixture
    $fixture.writes.Clear()
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects a vault role creation response with the right role GUID under another subscription' {
    $null = Approve-OfflinePreview $fixture
    $fixture.roleSubscription = 'f0000000-0000-0000-0000-000000000001'
    { Invoke-OfflinePost } | Should -Throw "*Could not verify 'Key Vault Secrets Officer' on the exact vault*"
    @($fixture.writes | Where-Object { $_ -eq 'vault-role' }).Count | Should -Be 1
    $fixture.writes | Should -Not -Contain 'app-role'
    $fixture.writes | Should -Not -Contain 'draft'
  }

  It 'does not reuse existing vault roles whose definition IDs have a different subscription path' {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    foreach ($assignment in $fixture.vaultRoles.Values) {
      $assignment.roleDefinitionId = $assignment.roleDefinitionId.Replace($env:AZURE_SUBSCRIPTION_ID, 'f0000000-0000-0000-0000-000000000001')
    }
    $null = Approve-OfflinePreview $fixture
    $fixture.writes.Clear()
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    @($fixture.writes | Where-Object { $_ -eq 'vault-role' }).Count | Should -Be 2
  }

  It 'checks the same exact link after an accepted PUT loses its response' {
    $preview = Approve-OfflinePreview $fixture
    $fixture.lostResponse = $true
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    $fixture.link.id | Should -Be $preview.scheduleLinkId
    @($fixture.writes | Where-Object { $_ -eq 'link' }).Count | Should -Be 1
  }

  It 'finishes an inert ARM partial missing the runtime, runbook and schedule' {
    $fixture.existing = $true
    $missing = @{}
    foreach ($id in @($target.runtimeId, $target.runbookId, $target.scheduleId)) {
      $missing[$id] = $fixture.resources[$id]
      $fixture.resources.Remove($id)
    }
    $builtIn = "$($target.automationAccountId)/runtimeEnvironments/PowerShell72"
    $fixture.resources[$builtIn] = @{ id = $builtIn }
    $preview = Approve-OfflinePreview $fixture
    $preview.mode | Should -Be 'partial'
    $preview.existingAssets | Should -Be 'gavw'
    foreach ($id in $missing.Keys) { $fixture.resources[$id] = $missing[$id] }
    Invoke-OfflinePost | Should -Match 'Verified schedule link'
    $fixture.link.id | Should -Be $preview.scheduleLinkId
  }

  It 'rejects a scheduled batch override before ARM' {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $fixture.link.properties.parameters.DisableBatchOverrideCount = ''
    $fixture.writes.Clear()
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw '*one-off DisableBatchOverrideCount*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects scheduled manual recovery selector <selectorName> even when empty' -ForEach @(
    @{ selectorName = 'RecoveryDrillObjectId' }
    @{ selectorName = 'RecoveryDrillDeviceId' }
    @{ selectorName = 'RecoveryDrillGroupId' }
  ) {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $fixture.link.properties.parameters[$selectorName] = ''
    $fixture.writes.Clear()
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw '*pins a manual-only recovery drill selector*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'rejects a published nonempty manual recovery selector default before writes' {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $fixture.content = $fixture.content.Replace(
      "[string] `$RecoveryDrillGroupId = ''", "[string] `$RecoveryDrillGroupId = '55555555-5555-4555-8555-555555555555'")
    $fixture.writes.Clear()
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw '*manual-only recovery drill selector has a nonempty runbook default*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'blocks a changed published default between preview and postprovision' {
    $null = Approve-OfflinePreview $fixture
    $null = Invoke-OfflinePost
    $null = Approve-OfflinePreview $fixture
    $fixture.writes.Clear()
    $fixture.content = $fixture.content.Replace("[string] `$MaxDisableCount = '20'", "[string] `$MaxDisableCount = '12'")
    { Invoke-OfflinePost } | Should -Throw '*published version or effective intent changed*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'detects a competing association after an accepted PUT with a lost response' {
    $null = Approve-OfflinePreview $fixture
    $fixture.lostResponse = $true
    # Two inventories and three guard reads precede the post-PUT collection.
    $fixture.competing = 6
    { Invoke-OfflinePost } | Should -Throw '*competing Automation links*'
    @($fixture.writes | Where-Object { $_ -eq 'link' }).Count | Should -Be 1
    $fixture.link | Should -Not -BeNullOrEmpty
  }

  It 'requires separately authorized recovery for a missing legacy link' {
    $fixture.existing = $true
    $fixture.resources[$target.resourceGroupId].tags.Remove('device-cleanup-inert-install')
    { & (Join-Path $repo 'scripts/preprovision.ps1') } | Should -Throw '*separate authorization*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'blocks live ARM output drift before a mutation' {
    $null = Approve-OfflinePreview $fixture
    $fixture.arm.outputs.DEVICE_DISABLE_ENABLED.value = 'true'
    { Invoke-OfflinePost } | Should -Throw '*DEVICE_DISABLE_ENABLED*'
    $fixture.writes.Count | Should -Be 0
  }

  It 'leaves a competing link in place and stops before writing a draft' {
    $null = Approve-OfflinePreview $fixture
    $fixture.competing = 3
    $fixture.link = $null
    { Invoke-OfflinePost } | Should -Throw '*Automation*'
    $fixture.writes | Should -Not -Contain 'draft'
    $fixture.writes | Should -Not -Contain 'link'
  }

  It 'stops on an unresolved create with one deterministic PUT' {
    $null = Approve-OfflinePreview $fixture
    $fixture.failLink = $true
    { Invoke-OfflinePost } | Should -Throw '*exactly the new schedule link*'
    @($fixture.writes | Where-Object { $_ -eq 'link' }).Count | Should -Be 1
  }
  It 'declares PowerShell 7.6 before either hook or shared intent code runs' {
    foreach ($name in @('preprovision.ps1', 'postprovision.ps1', 'DeploymentIntent.ps1')) {
      $hookPath = Join-Path $repo "scripts/$name"
      $parseErrors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseFile($hookPath, [ref]$null, [ref]$parseErrors)
      $parseErrors | Should -BeNullOrEmpty
      $ast.ScriptRequirements.RequiredPSVersion | Should -Be ([version]'7.6') -Because $name
    }
  }
}
