Describe 'Defender machine inventory failure safety' {
    BeforeAll {
        # Load only the runbook's function definitions. Its final statement runs
        # the live job, which must never execute in an offline test.
        $runbookPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'runbooks/DeviceCleanup.ps1'
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($runbookPath, [ref] $tokens, [ref] $parseErrors)
        if ($parseErrors.Count -gt 0) { throw ($parseErrors | Out-String) }
        foreach ($definition in @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })) {
            . ([scriptblock]::Create($definition.Extent.Text))
        }
        $script:DefenderResourceUrl = 'https://api.securitycenter.microsoft.com'
        $script:DefenderApiUrl = 'https://api.security.microsoft.com'
        $script:GraphResourceUrl = 'https://graph.microsoft.com'
    }

    BeforeEach {
        Mock Get-ManagedIdentityToken { 'offline-test-token' }
        Mock Invoke-JsonRestMethod { throw 'Defender machines endpoint returned HTTP 404' }
        Mock Get-HttpStatusCode { 404 }
    }

    It 'propagates a first-page 404 instead of returning an empty healthy inventory' {
        { Get-DefenderMachines } | Should -Throw '*HTTP 404*'
        Should -Invoke Invoke-JsonRestMethod -Times 1 -Exactly
        Should -Invoke Get-HttpStatusCode -Times 0 -Exactly
    }

    It 'handles <Case> without device writes' -ForEach @(
        @{ Case = '404 with hunting disabled'; InventoryAvailable = $false; HuntingEnabled = $false; HuntingAvailable = $true; GuardRuns = $true }
        @{ Case = '404 with hunting unavailable'; InventoryAvailable = $false; HuntingEnabled = $true; HuntingAvailable = $false; GuardRuns = $true }
        @{ Case = '404 with a fresh hunting heartbeat'; InventoryAvailable = $false; HuntingEnabled = $true; HuntingAvailable = $true; GuardRuns = $false }
        @{ Case = '200 with an empty inventory and hunting unavailable'; InventoryAvailable = $true; HuntingEnabled = $true; HuntingAvailable = $false; GuardRuns = $false }
    ) {
        $now = (Get-Date).ToUniversalTime()
        $entraSignIn = if ($InventoryAvailable) { $now.AddDays(-1) } else { $now.AddDays(-120) }
        Mock Get-DeviceCleanupSettings {
            [pscustomobject]@{
                EnvironmentName = 'offline-test'; SubscriptionId = '00000000-0000-0000-0000-000000000001'
                ResourceGroupName = 'rg-offline'; AutomationAccountName = 'aa-offline'; AutomationRunbookName = 'cleanup'
                DisableAfterDays = 30; DeleteAfterDays = 90; MaxDisableCount = 10; MaxDeleteCount = 10; DisableBatchOverrideCount = $null
                DisableEnabled = $true; DeleteEnabled = $true; ExclusionGroupId = $null
                IntuneCheckInAttributeNumber = 0; DefenderCheckInAttributeNumber = 1
                AdvancedHuntingEnabled = $HuntingEnabled; AdvancedHuntingLookbackDays = 30
                NotificationsEnabled = $false
            }
        }
        Mock Invoke-JsonRestMethod {
            if (-not $InventoryAvailable) { throw 'Defender machines endpoint returned HTTP 404' }
            [pscustomobject]@{ value = @() }
        } -ParameterFilter { $Method -eq 'GET' -and $Uri -like '*/api/machines?*' }
        Mock Invoke-JsonRestMethod {
            if (-not $HuntingAvailable) { throw 'Advanced hunting endpoint unavailable' }
            [pscustomobject]@{ results = @([pscustomobject]@{
                AadDeviceId = 'device-id-1'; SourceTable = 'DeviceInfo'; DeviceName = 'Offline Device'
                HeartbeatTimestamp = $now.AddDays(-1).ToString('o')
            }) }
        } -ParameterFilter { $Method -eq 'POST' -and $Uri -eq 'https://graph.microsoft.com/v1.0/security/runHuntingQuery' }
        Mock Get-EntraDevices {
            [pscustomobject]@{
                id = 'device-1'; deviceId = 'device-id-1'; displayName = 'Offline Device'
                accountEnabled = $true; approximateLastSignInDateTime = $entraSignIn.ToString('o')
            }
        }
        Mock Sync-DeviceCheckInAttributes {
            [pscustomobject]@{ UpdatedCount = 0; RestrictedManagementUnitSkippedCount = 0; DeviceCount = 1 }
        }
        Mock Invoke-DeviceCleanupNotification {}
        Mock Disable-EntraDevice {}
        Mock Save-DeviceArchive {}
        Mock Remove-EntraDevice {}
        if ($GuardRuns) {
            Mock Get-DeviceLifecycleAction { throw 'Lifecycle selection must not run without Defender data' }
        }

        $summary = @(Invoke-DeviceCleanupJob) | Select-Object -Last 1

        $summary.counts.disableCandidates | Should -Be 0
        $summary.counts.deleteCandidates | Should -Be 0
        Should -Invoke Disable-EntraDevice -Times 0 -Exactly
        Should -Invoke Save-DeviceArchive -Times 0 -Exactly
        Should -Invoke Remove-EntraDevice -Times 0 -Exactly
        Should -Invoke Invoke-DeviceCleanupNotification -Times 1 -Exactly
        $summary.status | Should -Be 'NoAction'
        $summary.defenderApi.available | Should -Be $InventoryAvailable
        if ($InventoryAvailable) {
            $summary.defenderApi.failure | Should -BeNullOrEmpty
        } else {
            $summary.defenderApi.failure | Should -Match 'HTTP 404'
        }
        $summary.advancedHunting.enabled | Should -Be $HuntingEnabled
        $summary.advancedHunting.available | Should -Be $HuntingAvailable
        if ($GuardRuns) {
            $summary.severity | Should -Be 'Warning'
            $summary.summaryText | Should -Match 'safety failsafe skipped disable/delete actions'
            Should -Invoke Get-DeviceLifecycleAction -Times 0 -Exactly
        } else {
            $summary.summaryText | Should -Be 'No Entra devices require disable or delete actions.'
        }
    }
}
