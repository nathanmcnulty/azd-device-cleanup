Describe 'Device lifecycle refresh' {
    BeforeAll {
        $runbook = Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1'
        $tokens = $null
        $errors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($runbook, [ref] $tokens, [ref] $errors)
        if ($errors.Count) { throw ($errors | Out-String) }
        foreach ($definition in $ast.EndBlock.Statements.Where({ $_ -is [Management.Automation.Language.FunctionDefinitionAst] })) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        $script:GraphResourceUrl = 'https://graph.microsoft.com/'
    }

    BeforeEach {
        $script:device = [pscustomobject]@{
            id = '11111111-1111-1111-1111-111111111111'
            deviceId = '22222222-2222-2222-2222-222222222222'
            displayName = 'Offline candidate'
            accountEnabled = $true
            approximateLastSignInDateTime = '2020-01-01T00:00:00Z'
            extensionAttributes = $null
        }
        $script:other = $script:device.PSObject.Copy()
        $script:other.id = '33333333-3333-3333-3333-333333333333'
        $script:other.accountEnabled = $false
        $script:groupId = '44444444-4444-4444-4444-444444444444'
        $script:archived = $false
        $script:deleteEnabled = $false
        $script:devices = @($script:device)
        $script:failure = ''
        $script:maxDelete = 10
        Mock Get-DeviceCleanupSettings {
            [pscustomobject]@{
                EnvironmentName = 'offline'; SubscriptionId = 'offline'; ResourceGroupName = 'offline'
                AutomationAccountName = 'offline'; AutomationRunbookName = 'offline'; SecretPrefix = 'test'
                DisableAfterDays = 30; DeleteAfterDays = 90; MaxDisableCount = 10; MaxDeleteCount = $script:maxDelete
                DisableBatchOverrideCount = $null; DisableEnabled = $true; DeleteEnabled = $script:deleteEnabled
                ExclusionGroupId = $script:groupId; IntuneCheckInAttributeNumber = 0; DefenderCheckInAttributeNumber = 0
                AdvancedHuntingEnabled = $false; AdvancedHuntingLookbackDays = 30; NotificationsEnabled = $false
            }
        }
        Mock Get-EntraDevices { $script:devices }
        Mock Get-ManagedIdentityToken { 'offline-token' }
        Mock Invoke-JsonRestMethod {
            if ($Method -eq 'GET' -and $Uri -match '/groups/') {
                if ($script:failure -eq 'malformed membership' -or ($script:archived -and $script:failure -eq 'late malformed membership')) {
                    return [pscustomobject]@{ value = $null }
                }
                $members = if ($script:archived -and $script:failure -eq 'late exclusion') {
                    [pscustomobject]@{ id = $script:device.id }
                }
                return [pscustomobject]@{ value = @($members | Where-Object { $null -ne $_ }) }
            }
            if ($Method -eq 'GET' -and $Uri -match "/devices/$($script:device.id)\?") {
                $fresh = $script:device.PSObject.Copy()
                switch ($script:failure) {
                    'lookup throws' { throw 'offline lookup failure' }
                    'absent' { return $null }
                    'wrong identity' { $fresh.deviceId = $script:other.id }
                    'changed account state' { $fresh.accountEnabled = -not $fresh.accountEnabled }
                    'malformed account state' { $fresh.accountEnabled = 'false' }
                    'malformed timestamp' { $fresh.approximateLastSignInDateTime = 'January 2020' }
                    'missing timestamp' { $fresh.PSObject.Properties.Remove('approximateLastSignInDateTime') }
                    'newer stale sign-in' { $fresh.approximateLastSignInDateTime = '2020-01-02T00:00:00Z' }
                }
                return $fresh
            }
            throw 'Unexpected synthetic request.'
        }
        Mock Invoke-DeviceCleanupNotification {}
        Mock Disable-EntraDevice {}
        Mock Remove-EntraDevice {
            if (-not $script:archived) { throw 'Synthetic archive must complete first.' }
        }
        Mock Save-DeviceArchive {
            $script:archived = $true
            [pscustomobject]@{ SecretName = 'offline-archive'; CleanupRunId = 'offline'; LapsCredentialCount = 0; BitLockerKeyCount = 0 }
        }
    }

    It 'allows a disable after an unchanged exact lookup' {
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.counts.disabledDevices | Should -Be 1
        Should -Invoke Disable-EntraDevice -Exactly -Times 1
    }

    It 'fails closed for <failure>' -ForEach @(
        @{ failure = 'lookup throws' }, @{ failure = 'absent' }, @{ failure = 'wrong identity' },
        @{ failure = 'changed account state' }, @{ failure = 'malformed account state' }, @{ failure = 'malformed timestamp' },
        @{ failure = 'missing timestamp' }, @{ failure = 'newer stale sign-in' }
    ) {
        $script:failure = $failure
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.counts.actionFailures | Should -Be 1
        Should -Invoke Disable-EntraDevice -Exactly -Times 0
    }

    It 'blocks the run on a malformed initial exclusion response' {
        $script:failure = 'malformed membership'
        { Invoke-DeviceCleanupJob } | Should -Throw '*invalid collection*'
        Should -Invoke Disable-EntraDevice -Exactly -Times 0
    }

    It 'preserves the archive and skips deletion after <failure>' -ForEach @(
        @{ failure = 'late exclusion' }, @{ failure = 'late malformed membership' }
    ) {
        $script:failure = $failure
        $script:device.accountEnabled = $false
        $script:deleteEnabled = $true
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.results.failedActions[0].reason | Should -Be 'DeleteEligibilityFailed'
        $summary.results.failedActions[0].secretName | Should -Be 'offline-archive'
        Should -Invoke Save-DeviceArchive -Exactly -Times 1
        Should -Invoke Remove-EntraDevice -Exactly -Times 0
    }

    It 'refreshes again after archiving and deletes an unchanged device' {
        $script:device.accountEnabled = $false
        $script:deleteEnabled = $true
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.counts.archivedDeletedDevices | Should -Be 1
        Should -Invoke Invoke-JsonRestMethod -ParameterFilter { $Uri -match '/devices/' } -Exactly -Times 2
        Should -Invoke Remove-EntraDevice -Exactly -Times 1
    }

    It 'continues eligible disables and reports dry-run deletes above the cap when deletion is off' {
        $script:devices = @($script:device, $script:other)
        $script:maxDelete = 0
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.counts.disabledDevices | Should -Be 1
        $summary.counts.dryRunDeleteCandidates | Should -Be 1
        Should -Invoke Save-DeviceArchive -Exactly -Times 0
    }

    It 'stops lifecycle writes above the cap when deletion is enabled' {
        $script:devices = @($script:device, $script:other)
        $script:maxDelete = 0
        $script:deleteEnabled = $true
        { Invoke-DeviceCleanupJob } | Should -Throw '*exceeds the configured maximum*'
        Should -Invoke Disable-EntraDevice -Exactly -Times 0
        Should -Invoke Save-DeviceArchive -Exactly -Times 0
    }

    It 'syncs explicitly configured attributes only for devices outside the exclusion snapshot' {
        Mock Set-DeviceExtensionAttributes {}
        $settings = @{
            IntuneCheckInAttributeNumber = 14; IntuneCheckInAttributeName = 'extensionAttribute14'
            DefenderCheckInAttributeNumber = 0; AdvancedHuntingEnabled = $false
            DisableAfterDays = 30; DisableEnabled = $false; DeleteEnabled = $false
        }
        $excluded = @{}
        $excluded[$script:device.id] = $true
        $results = @(Sync-DeviceCheckInAttributes -Devices @($script:device, $script:other) -Settings $settings -ReferenceTime ([datetime]::UtcNow) -ExcludedDeviceIdSet $excluded -ManagedDeviceIndex @{})
        $results[-1].UpdatedCount | Should -Be 1
        Should -Invoke Set-DeviceExtensionAttributes -ParameterFilter { $EntraObjectId -eq $script:device.id } -Exactly -Times 0
        Should -Invoke Set-DeviceExtensionAttributes -ParameterFilter { $EntraObjectId -eq $script:other.id } -Exactly -Times 1
    }

}

Describe 'Runbook threshold validation' {
    BeforeAll {
        # Replace discovery in a temporary script so even a validation regression cannot reach the network.
        $source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1') -Raw
        $source = $source.Replace('function Get-EntraDevices {', "function Get-EntraDevices { throw 'Unexpected discovery.' }; function Unused-EntraDiscovery {")
        $runbook = Join-Path $TestDrive 'ThresholdValidation.ps1'
        Set-Content -LiteralPath $runbook -Value $source
    }

    It 'rejects thresholds <disable>/<delete> before discovery' -ForEach @(
        @{ disable = 0; delete = 90; expected = '*each be at least 1*' },
        @{ disable = -2; delete = -1; expected = '*each be at least 1*' },
        @{ disable = 1; delete = 0; expected = '*each be at least 1*' },
        @{ disable = 30; delete = 30; expected = '*greater than DisableAfterDays*' }
    ) {
        # Invalid inputs throw before any token acquisition or other I/O.
        { & $runbook -KeyVaultName 'offline' -SecretNamePrefix 'offline' -DisableAfterDays $disable -DeleteAfterDays $delete } |
            Should -Throw $expected
    }
}
