Describe 'Device Cleanup provisioning intent' {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    . (Join-Path $root 'scripts/DeploymentIntent.ps1')
    $parameters = (Get-Content -Raw (Join-Path $root 'infra/main.parameters.json') | ConvertFrom-Json -AsHashtable).parameters
    $compiled = Get-Content -Raw (Join-Path $root 'infra/main.json') | ConvertFrom-Json -AsHashtable
    $legacy = @{
      DisableEnabled = 'True'
      DeleteEnabled = 'False'
      IntuneCheckInAttributeNumber = '14'
      DefenderCheckInAttributeNumber = '15'
      DisableAfterDays = '117'
    }
  }

  It 'uses inert first-run defaults that agree with the compiled template' {
    $intent = Resolve-DeviceCleanupIntent $parameters @{} $null $false
    foreach ($name in $DeviceCleanupSettings.Keys) {
      $intent.values[$name] | Should -Be $DeviceCleanupSettings[$name].default
      $intent.values[$name] | Should -Be $compiled.parameters[$name].defaultValue
      $intent.sources[$name] | Should -Be 'first-deployment-default'
    }
  }

  It 'opts in only to explicitly enabled writes' {
    $intent = Resolve-DeviceCleanupIntent $parameters @{
      DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED = 'true'
      DEVICE_CLEANUP_SET_INTUNE_CHECKIN_ATTRIBUTE_NUMBER = '8'
    } $null $false
    $intent.values.disableEnabled | Should -BeTrue
    $intent.values.deleteEnabled | Should -BeFalse
    $intent.values.intuneCheckInExtensionAttributeNumber | Should -Be 8
    $intent.values.defenderCheckInExtensionAttributeNumber | Should -Be 0
  }

  It 'recovers effective legacy intent from the schedule without saved output values' {
    $intent = Resolve-DeviceCleanupIntent $parameters @{} $legacy $true
    $intent.values.disableEnabled | Should -BeTrue
    $intent.values.deleteEnabled | Should -BeFalse
    $intent.values.intuneCheckInExtensionAttributeNumber | Should -Be 14
    $intent.values.defenderCheckInExtensionAttributeNumber | Should -Be 15
    $intent.sources.disableEnabled | Should -Be 'existing-schedule'
    Test-DeviceCleanupScheduleChange $legacy @{
      DisableEnabled = $true; DeleteEnabled = $false; IntuneCheckInAttributeNumber = 14; DefenderCheckInAttributeNumber = 15
    } | Should -BeFalse
  }

  It 'preserves saved settings on a partial deployment rerun before a link exists' {
    $intent = Resolve-DeviceCleanupIntent $parameters @{
      DEVICE_DISABLE_ENABLED = 'false'
      DEVICE_DELETE_ENABLED = 'false'
      INTUNE_CHECKIN_ATTRIBUTE_NUMBER = '7'
      DEFENDER_CHECKIN_ATTRIBUTE_NUMBER = '0'
    } $null $true
    $intent.values.intuneCheckInExtensionAttributeNumber | Should -Be 7
    $intent.sources.intuneCheckInExtensionAttributeNumber | Should -Be 'saved-deployment'
  }

  It 'relinks explicit off and preserves other saved schedule parameters' {
    $intent = Resolve-DeviceCleanupIntent $parameters @{
      DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED = 'false'
      DEVICE_CLEANUP_SET_INTUNE_CHECKIN_ATTRIBUTE_NUMBER = '0'
      DEVICE_CLEANUP_SET_DEFENDER_CHECKIN_ATTRIBUTE_NUMBER = '0'
    } $legacy $true
    $intent.values.disableEnabled | Should -BeFalse
    $intent.values.intuneCheckInExtensionAttributeNumber | Should -Be 0
    $intent.values.defenderCheckInExtensionAttributeNumber | Should -Be 0

    $desired = @{ DisableEnabled = $false; DeleteEnabled = $false; IntuneCheckInAttributeNumber = 0; DefenderCheckInAttributeNumber = 0 }
    Test-DeviceCleanupScheduleChange $legacy $desired | Should -BeTrue
    $updated = Get-DeviceCleanupLinkParameterMap $legacy $desired
    $updated.DisableEnabled | Should -BeFalse
    $updated.DisableAfterDays | Should -Be '117'
    $legacy.DisableEnabled | Should -Be 'True'
    Test-DeviceCleanupScheduleChange $updated $desired | Should -BeFalse
  }

  It 'honors a literal false ahead of a conflicting environment opt-in' {
    $configured = @{ disableEnabled = @{ value = $false } }
    $intent = Resolve-DeviceCleanupIntent $configured @{ DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED = 'true' } $null $false
    $intent.values.disableEnabled | Should -BeFalse
    $intent.sources.disableEnabled | Should -Be 'parameter-file'
  }

  It 'fails closed for unknown or invalid intent' {
    { Resolve-DeviceCleanupIntent $parameters @{} $null $true } | Should -Throw '*DEVICE_CLEANUP_LEGACY_INTENT_UNKNOWN*'
    { Resolve-DeviceCleanupIntent $parameters @{ DEVICE_CLEANUP_SET_DEVICE_DISABLE_ENABLED = 'maybe' } $null $false } | Should -Throw '*Invalid deployment setting*'
  }

  It 'rejects overlapping nonzero attribute slots before deployment' {
    { Resolve-DeviceCleanupIntent $parameters @{
      DEVICE_CLEANUP_SET_INTUNE_CHECKIN_ATTRIBUTE_NUMBER = '8'
      DEVICE_CLEANUP_SET_DEFENDER_CHECKIN_ATTRIBUTE_NUMBER = '8'
    } $null $false } | Should -Throw '*different extension attribute slots*'
  }

  It 'recovers a lower-case link parameter on a later ARM page' {
    $account = '/subscriptions/sub/resourceGroups/rg/providers/Microsoft.Automation/automationAccounts/aa'
    Mock Invoke-DeviceCleanupAzureRead {
      if ($Arguments[-1] -like '*api-version=*') {
        return @{ value = @(); nextLink = 'https://management.azure.com/next' }
      }
      return @{ value = @(@{
        id = "$account/jobSchedules/11111111-1111-1111-1111-111111111111"
        properties = @{
          runbook = @{ name = 'DeviceCleanup' }
          schedule = @{ name = 'daily' }
          parameters = @{ disableenabled = 'True' }
        }
      }) }
    }
    $link = Get-DeviceCleanupScheduleLink $account 'https://management.azure.com/' 'DeviceCleanup' 'daily'
    $link.properties.parameters['DisableEnabled'] | Should -Be 'True'
    Should -Invoke Invoke-DeviceCleanupAzureRead -Times 2 -Exactly
  }

  It 'keeps a single Azure CLI list entry as an array' {
    function az { $global:LASTEXITCODE = 0; '[{"name":"aa"}]' }
    $result = Invoke-DeviceCleanupAzureRead -Arguments @('resource', 'list')
    ($result -is [array]) | Should -BeTrue
    $result[0].name | Should -Be 'aa'
  }
}
