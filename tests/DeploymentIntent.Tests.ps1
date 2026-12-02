Describe 'Device Cleanup provisioning intent' {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    . (Join-Path $root 'scripts/DeploymentIntent.ps1')
    $files = Read-DeviceCleanupParameters
    $template = Get-Content -Raw (Join-Path $root 'infra/main.json') | ConvertFrom-Json -AsHashtable
    $context = [ordered]@{
      account = 'offline@example.test'
      principalId = 'aec68719-c382-415b-8d82-1056d872898d'
      tenantId = 'ccf6cee1-b7f4-47bb-a3f1-2c5231b316df'
      subscriptionId = '78cf7161-df12-45f4-ba95-da6900f2c387'
      cloud = 'AzureCloud'
    }
    function New-OfflineArmOutputs {
      param($Intent, $Target)
      $outputs = @{
        AZURE_SUBSCRIPTION_ID = @{ value = $context.subscriptionId }
        AZURE_TENANT_ID = @{ value = $context.tenantId }
        DEVICE_CLEANUP_PROVISIONING_PRINCIPAL_ID = @{ value = $context.principalId }
        DEVICE_CLEANUP_DEPLOYMENT_NAME = @{ value = 'test-deployment' }
        DEVICE_CLEANUP_REVIEWED_PLAN = @{ value = 'fingerprint' }
        DEVICE_CLEANUP_ARM_SCOPE_MATCHED = @{ value = $true }
      }
      foreach ($name in $DeviceCleanupOutputs.Keys) {
        $value = $Intent.values[$name]
        if ($value -is [bool]) { $value = ([string] $value).ToLowerInvariant() }
        $outputs[$DeviceCleanupOutputs[$name]] = @{ value = [string] $value }
      }
      $outputs.AZURE_RESOURCE_GROUP.value = $Target.resourceGroup
      $outputs.AUTOMATION_ACCOUNT_NAME.value = $Target.automationAccount
      $outputs.DEVICE_ARCHIVE_KEY_VAULT_NAME.value = $Target.vault
      $outputs.LOGIC_APP_NOTIFICATION_WORKFLOW_NAME.value = $Target.workflow
      $outputs.CLEANUP_SCHEDULE_START_TIME = @{ value = [datetimeoffset]::UtcNow.AddMinutes(15).ToString('o') }
      return $outputs
    }
  }

  BeforeEach {
    $environment = @{ AZURE_ENV_NAME = 'test'; AZURE_LOCATION = 'eastus' }
    $configured = [ordered]@{}
    foreach ($key in $files.configured.Keys) { $configured[$key] = $files.configured[$key] }
    $intent = Resolve-DeviceCleanupParameters $files.definitions $configured $environment
    $target = Get-DeviceCleanupTarget $context $intent.values
  }

  It 'ignores stale azd outputs and only accepts explicit first-run activation inputs' {
    $environment.DEVICE_DISABLE_ENABLED = 'true'
    $environment.DEVICE_DELETE_ENABLED = 'true'
    $environment.DEVICE_CLEANUP_EFFECTIVE_DEVICE_DISABLE_ENABLED = 'true'
    $environment.INTUNE_CHECKIN_ATTRIBUTE_NUMBER = '13'
    $environment.DEVICE_CLEANUP_EXISTING_AUTOMATION_ACCOUNT = 'old-account'
    $environment.AUTOMATION_ACCOUNT_NAME = 'old-account'
    $intent = Resolve-DeviceCleanupParameters $files.definitions $configured $environment
    foreach ($name in $DeviceCleanupSettings.Keys) {
      $intent.values[$name] | Should -Be $files.definitions[$name].defaultValue
      $intent.sources[$name] | Should -Be 'arm-default'
    }
    (Get-DeviceCleanupTarget $context $intent.values).automationAccount | Should -Be $target.automationAccount
  }

  It 'keeps typed JSON action flags <Literal> distinct from mappings and matches ARM output' -ForEach @(
    @{ Literal = $true; Text = 'true'; Divergent = 'false' }
    @{ Literal = $false; Text = 'false'; Divergent = 'true' }
  ) {
    $configured.disableEnabled = @{ value = $Literal }
    $configured.deleteEnabled = @{ value = $Literal }
    $environment.DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED = $Divergent
    $intent = Resolve-DeviceCleanupParameters $files.definitions $configured $environment
    $intent.values.disableEnabled | Should -BeOfType ([bool])
    $intent.values.disableEnabled | Should -Be $Literal
    $intent.values.deleteEnabled | Should -Be $Literal
    $intent.sources.disableEnabled | Should -Be 'parameter-file'
    $outputs = New-OfflineArmOutputs $intent $target
    $outputs.DEVICE_DISABLE_ENABLED.value = $Text
    { Assert-DeviceCleanupArmOutputs $outputs $context $target $intent fingerprint test-deployment } | Should -Not -Throw
    $outputs.DEVICE_DISABLE_ENABLED.value = $Divergent
    { Assert-DeviceCleanupArmOutputs $outputs $context $target $intent fingerprint test-deployment } | Should -Throw '*DEVICE_DISABLE_ENABLED*'
  }

  It 'handles only shipped azd mappings and rejects malformed or ambiguous parameters' {
    $environment.DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED = 'true'
    $environment.DEVICE_CLEANUP_SET_INTUNE_CHECKIN_ATTRIBUTE_NUMBER = '8'
    $intent = Resolve-DeviceCleanupParameters $files.definitions $configured $environment
    $intent.values.disableEnabled | Should -BeTrue
    $intent.values.intuneCheckInExtensionAttributeNumber | Should -Be 8
    $environment.DEVICE_CLEANUP_SET_DEFENDER_CHECKIN_ATTRIBUTE_NUMBER = '8'
    { Resolve-DeviceCleanupParameters $files.definitions $configured $environment } | Should -Throw '*different extension attribute slots*'
    foreach ($bad in @(@{ value = 'true' }, @{ value = '${DEVICE_DISABLE_ENABLED}' }, $null, @{ value = @($true) })) {
      $configured.disableEnabled = $bad
      { Resolve-DeviceCleanupParameters $files.definitions $configured $environment } | Should -Throw "*'disableEnabled'*"
    }
  }

  It 'uses exactly the ARM environment, location and configured resource names' {
    $target.automationAccount | Should -Be 'aa-fb940c34c0fa5707b085'
    $target.vault | Should -Be 'kv-fb940c34c0fa5707b0854'
    $configured.location = @{ value = 'westus' }
    { Resolve-DeviceCleanupParameters $files.definitions $configured $environment } | Should -Throw '*exact azd environment and location*'
    $configured.location = @{ value = 'eastus' }
    $configured.environmentName = @{ value = 'another' }
    { Resolve-DeviceCleanupParameters $files.definitions $configured $environment } | Should -Throw '*exact azd environment and location*'
    $configured.environmentName = @{ value = 'test' }
    $configured.resourceGroupName = @{ value = 'custom-rg' }
    $configured.keyVaultName = @{ value = 'custom-vault' }
    $intent = Resolve-DeviceCleanupParameters $files.definitions $configured $environment
    $target = Get-DeviceCleanupTarget $context $intent.values
    $target.vaultId | Should -BeLike '*/resourceGroups/custom-rg/providers/Microsoft.KeyVault/vaults/custom-vault'
  }

  It 'invalidates approval when the account, Azure target, write intent or resolved group changes' {
    $groups = [ordered]@{ recovery = @{ id = 'a'; name = 'Recovery A' } }
    $plan = Get-DeviceCleanupPlan $context $intent $target $groups
    { Assert-DeviceCleanupApproval $plan $plan.approval } | Should -Not -Throw
    $plan.approval | Should -BeExactly "$($plan.fingerprint):$($context.tenantId):$($context.subscriptionId):$($context.principalId):test:eastus:rg-test"
    $groups.recovery.id = 'b'
    $changed = Get-DeviceCleanupPlan $context $intent $target $groups
    { Assert-DeviceCleanupApproval $changed $plan.approval } | Should -Throw '*changed plan*'
    $groups.recovery.id = 'a'
    $target.resourceGroup = 'other'
    (Get-DeviceCleanupPlan $context $intent $target $groups).fingerprint | Should -Not -Be $plan.fingerprint
    $target.resourceGroup = 'rg-test'
    $intent.values.disableEnabled = $true
    (Get-DeviceCleanupPlan $context $intent $target $groups).fingerprint | Should -Not -Be $plan.fingerprint
  }

  It 'gates all root ARM resources on the exact approved azd deployment scope' {
    $template.variables.approvedScope | Should -Match "tenant\(\).tenantId, subscription\(\).subscriptionId, parameters\('provisioningPrincipalId'\), parameters\('environmentName'\), parameters\('location'\), variables\('rgName'\)"
    $template.resources.Count | Should -Be 2
    foreach ($resource in $template.resources) { $resource.condition | Should -BeExactly "[variables('scopeMatches')]" }
    $template.outputs.DEVICE_CLEANUP_ARM_SCOPE_MATCHED.value | Should -BeExactly "[variables('scopeMatches')]"
    $files.configured.provisioningPrincipalId.value | Should -BeExactly '${AZURE_PRINCIPAL_ID}'
  }

  It 'rejects an ambiguous group or a different explicit object before creating or granting' {
    Mock Invoke-DeviceCleanupAzureRead { @{ value = @(@{ id = 'unexpected' }) } }
    { Get-DeviceCleanupGroups $intent.values } | Should -Throw '*already in use*'
    $intent.values.exclusionDeviceGroupObjectId = 'ec566a08-466a-4288-922b-fd6a4bffc486'
    Mock Invoke-DeviceCleanupAzureRead { @{ id = '7faddaff-3b04-4a31-85fc-384224d43201'; displayName = 'Other'; groupTypes = @(); securityEnabled = $true; mailEnabled = $false } }
    { Get-DeviceCleanupGroups $intent.values } | Should -Throw '*reviewed exclusion group ID*'
  }

  It 'blocks a retargeted environment before ARM even when the new group is absent' {
    Mock Invoke-DeviceCleanupAzureRead {
      ,@(@{ name = 'another'; id = '/subscriptions/offline/resourceGroups/another'; location = 'eastus'; tags = @{ 'azd-env-name' = 'test'; purpose = 'device-cleanup' } })
    }
    { Assert-DeviceCleanupFreshTarget $context $target $intent } | Should -Throw '*target diverges*'
  }

  It 'keeps legacy limits and exclusions as pinned, with link ID from paginated readback' {
    $linkId = "$($target.automationAccountId)/jobSchedules/11111111-1111-1111-1111-111111111111"
    Mock Invoke-DeviceCleanupAzureRead {
      if ($Arguments[-1] -notlike '*skiptoken*') {
        return @{ value = @(); nextLink = "https://management.azure.com$($target.automationAccountId)/jobSchedules?api-version=2024-10-23&skiptoken=next" }
      }
      return @{ value = @(@{
        id = $linkId
        properties = @{
          runbook = @{ name = $target.runbook }
          schedule = @{ name = $target.schedule }
          parameters = @{ disableenabled = 'True'; MaxDisableCount = '3'; MaxDeleteCount = '7'; DisableAfterDays = '117'; ExcludedDeviceGroupId = 'ec566a08-466a-4288-922b-fd6a4bffc486' }
        }
      }) }
    }
    $readback = Get-DeviceCleanupLinkEvidence (Get-DeviceCleanupScheduleLink $target.automationAccountId $target.runbook $target.schedule)
    $readback.id | Should -Be $linkId
    $readback.DisableEnabled | Should -Be 'True'
    $readback.MaxDisableCount | Should -Be '3'
    $readback.MaxDeleteCount | Should -Be '7'
    $readback.DisableAfterDays | Should -Be '117'
    $readback.ExcludedDeviceGroupId | Should -Be 'ec566a08-466a-4288-922b-fd6a4bffc486'
    $readback.DeleteAfterDays | Should -BeNullOrEmpty
    Should -Invoke Invoke-DeviceCleanupAzureRead -Times 2 -Exactly
  }

  It 'rejects a pinned one-off override even if blank, and rejects competing links' {
    $link = @{
      id = "$($target.automationAccountId)/jobSchedules/11111111-1111-1111-1111-111111111111"
      properties = @{
        runbook = @{ name = $target.runbook }
        schedule = @{ name = $target.schedule }
        parameters = @{ disablebatchoverridecount = '' }
      }
    }
    Mock Invoke-DeviceCleanupAzureRead { @{ value = @($link) } }
    { Assert-DeviceCleanupNoLink $target } | Should -Throw '*one-off DisableBatchOverrideCount*'
    Mock Invoke-DeviceCleanupAzureRead { @{ value = @($link, $link) } }
    { Assert-DeviceCleanupNoLink $target } | Should -Throw '*competing Automation links*'
  }

  It 'blocks uncertain or changed management locks' {
    Mock Invoke-DeviceCleanupAzureRead { ,@() }
    { Assert-DeviceCleanupLocks $context $target } | Should -Not -Throw
    { Assert-DeviceCleanupLocks $context $target -ExpectDeleteLock } | Should -Throw '*management locks differ*'
    $inheritedId = "/subscriptions/$($context.subscriptionId)/providers/Microsoft.Authorization/locks/other"
    Mock Invoke-DeviceCleanupAzureRead { ,@(@{ id = $inheritedId; level = 'ReadOnly' }) } -ParameterFilter { $Arguments -notcontains '--resource-group' }
    { Assert-DeviceCleanupLocks $context $target } | Should -Throw '*management locks differ*'
    Mock Invoke-DeviceCleanupAzureRead { throw 'Unable to read locks' }
    { Assert-DeviceCleanupLocks $context $target } | Should -Throw '*Unable to read locks*'
  }

  It 'fails closed when creation readback is missing, replaced, or changes pinned settings' {
    $parameters = @{ MaxDisableCount = '3'; MaxDeleteCount = '7'; ExcludedDeviceGroupId = 'ec566a08-466a-4288-922b-fd6a4bffc486' }
    { Assert-DeviceCleanupCreatedLink $null 'link' $parameters } | Should -Throw '*exactly the new schedule link*'
    $link = @{ id = 'different'; properties = @{ parameters = $parameters.Clone() } }
    { Assert-DeviceCleanupCreatedLink $link 'link' $parameters } | Should -Throw '*exactly the new schedule link*'
    $link.id = 'link'
    { Assert-DeviceCleanupCreatedLink $link 'link' $parameters } | Should -Not -Throw
    $link.properties.parameters.ExcludedDeviceGroupId = 'different'
    { Assert-DeviceCleanupCreatedLink $link 'link' $parameters } | Should -Throw '*ExcludedDeviceGroupId*'
  }

  It 'keeps a single Azure CLI list entry as an array' {
    function az { $global:LASTEXITCODE = 0; '[{"name":"aa"}]' }
    $result = Invoke-DeviceCleanupAzureRead @('resource', 'list')
    ($result -is [array]) | Should -BeTrue
    $result[0].name | Should -Be 'aa'
  }
}
