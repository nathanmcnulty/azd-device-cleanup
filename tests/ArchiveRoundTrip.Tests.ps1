Describe 'Offline lifecycle archive round trip' {
    BeforeAll {
        $script:fixture = @{}
        $loadFixture = {
            param([string]$Source, [hashtable]$Fixture, [bool]$Writer)

            $ErrorActionPreference = 'Stop'
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($Source, [ref]$tokens, [ref]$errors)
            if ($errors.Count) { throw ($errors | Out-String) }
            foreach ($function in $ast.EndBlock.Statements.Where({ $_ -is [System.Management.Automation.Language.FunctionDefinitionAst] })) {
                . ([scriptblock]::Create($function.Extent.Text))
            }

            if ($Writer) {
                $script:GraphResourceUrl = 'https://graph.microsoft.com/'
                $script:KeyVaultResourceUrl = 'https://vault.azure.net'
                $script:ArchiveIndexKind = 'device-archive-index'
                $script:ArchiveIndexSchemaVersion = '1.0'
                $script:ArchiveIndexContentType = 'application/vnd.azd-device-cleanup.archive-index+json;v=1'
                $script:ArchiveIndexMaxBytes = 8192

                function Get-DeviceCleanupSettings { $Fixture.Settings }
                function Get-ManagedIdentityToken {
                    param([string]$ResourceUrl)
                    if ($ResourceUrl -notin @($script:GraphResourceUrl, $script:KeyVaultResourceUrl)) {
                        throw 'Unexpected fixture managed identity resource.'
                    }
                    'synthetic-writer-token'
                }
                function Invoke-JsonRestMethod {
                    param([string]$Method, [string]$Uri, [string]$AccessToken, [object]$Body)

                    $request = [uri]$Uri
                    if ($AccessToken -cne 'synthetic-writer-token') { throw 'Unexpected fixture writer authorization.' }
                    $Fixture.WriterRequests.Add([pscustomobject]@{ Method = $Method; Path = $request.AbsolutePath })
                    if ($request.Host -ceq 'graph.microsoft.com') {
                        if ($Method -eq 'GET') {
                            switch -Exact ($request.AbsolutePath) {
                                '/v1.0/devices' { return [pscustomobject]@{ value = @($Fixture.Device) } }
                                "/v1.0/devices/$($Fixture.Device.id)" { return $Fixture.Device }
                                "/v1.0/groups/$($Fixture.TrialGroupId)" {
                                    [uri]::UnescapeDataString($request.Query) | Should -BeExactly '?$expand=members'
                                    return $Fixture.TrialGroup
                                }
                                "/v1.0/groups/$($Fixture.Settings.ExclusionGroupId)/members/microsoft.graph.device" {
                                    $Fixture.MembershipReads++
                                    $members = @()
                                    if ($Fixture.ProtectedAt -eq 'initial' -or
                                        ($Fixture.ProtectedAt -eq 'before archive' -and $Fixture.MembershipReads -ge 2) -or
                                        ($Fixture.ProtectedAt -eq 'after archive' -and $Fixture.Store.Count -eq 2)) {
                                        $members = @([pscustomobject]@{ id = $Fixture.Device.id })
                                    }
                                    return [pscustomobject]@{ value = $members }
                                }
                                "/v1.0/directory/deviceLocalCredentials/$($Fixture.Device.deviceId)" {
                                    if ($Fixture.DenyGraphEscrow) { throw [System.Net.Http.HttpRequestException]::new('Synthetic escrow denial.', $null, [System.Net.HttpStatusCode]::Forbidden) }
                                    return $Fixture.Laps
                                }
                                '/v1.0/informationProtection/bitlocker/recoveryKeys' {
                                    [uri]::UnescapeDataString($request.Query) | Should -BeExactly ('?$filter=deviceId eq ''{0}''' -f $Fixture.Device.deviceId)
                                    if ($Fixture.InvalidBitLockerCollection) { return [pscustomobject]@{ unexpected = 'fixture' } }
                                    return [pscustomobject]@{ value = @($Fixture.Keys) }
                                }
                            }
                            foreach ($key in $Fixture.Keys) {
                                if ($request.AbsolutePath -ceq "/v1.0/informationProtection/bitlocker/recoveryKeys/$($key.id)") {
                                    if ($Fixture.SparseBitLockerResponse) {
                                        return [pscustomobject]@{ key = "OFFLINE-BITLOCKER-FIXTURE-$($key.id)" }
                                    }
                                    return [pscustomobject]@{
                                        id = if ($Fixture.WrongKeyResponseId) { 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb' } else { $key.id }
                                        deviceId = $key.deviceId
                                        key = "OFFLINE-BITLOCKER-FIXTURE-$($key.id)"
                                    }
                                }
                            }
                        }
                        if ($Method -eq 'DELETE' -and $request.AbsolutePath -ceq "/v1.0/devices/$($Fixture.Device.id)") {
                            $Fixture.Store.Count | Should -Be 2
                            $Fixture.MembershipReads | Should -Be 3
                            $Fixture.Deletions++
                            return
                        }
                    }
                    elseif ($request.Host -ceq 'archive-fixture.vault.azure.net' -and $Method -eq 'PUT') {
                        $name = $request.AbsolutePath.Split('/')[-1]
                        $version = if ($name.StartsWith('device-archive-index-')) { '22222222222222222222222222222222' } else { '11111111111111111111111111111111' }
                        $Fixture.Store.Add($name, @{
                            id = "https://$($request.Host)/secrets/$name/$version"
                            value = $Body.value
                            contentType = $Body.contentType
                            tags = $Body.tags
                        })
                        return [pscustomobject]@{ id = $Fixture.Store[$name].id }
                    }
                    throw 'Unexpected fixture writer request.'
                }

                $entrypoint = 'param([string]$RecoveryDrillObjectId, [string]$RecoveryDrillDeviceId, [string]$RecoveryDrillGroupId)' +
                    [Environment]::NewLine + $ast.EndBlock.Statements[-1].Extent.Text
                Set-Item -Path Function:Invoke-ArchiveFixtureEntrypoint -Value ([scriptblock]::Create($entrypoint))

                Export-ModuleMember -Function Invoke-DeviceCleanupJob, Invoke-DeviceRecoveryDrill, Invoke-ArchiveFixtureEntrypoint
            }
            else {
                function Ensure-AzureCli {}
                function Get-KeyVaultAccessToken { 'synthetic-reader-token' }
                function Invoke-WebRequest {
                    param([string]$Method, [string]$Uri, [hashtable]$Headers)

                    $request = [uri]$Uri
                    if ($Method -ne 'GET' -or $request.Host -cne 'archive-fixture.vault.azure.net' -or
                        $Headers.Authorization -cne 'Bearer synthetic-reader-token') { throw 'Unexpected fixture Key Vault read.' }
                    $Fixture.ReaderRequests.Add($request.AbsolutePath)
                    $response = if ($request.AbsolutePath -ceq '/secrets') {
                        @{ value = @($Fixture.Store.Values | ForEach-Object {
                            @{ id = $_.id.Substring(0, $_.id.LastIndexOf('/')); tags = $_.tags; contentType = $_.contentType }
                        }) }
                    }
                    else {
                        $parts = $request.AbsolutePath.Split('/')
                        $secret = $Fixture.Store[$parts[2]]
                        if ($null -eq $secret) { throw 'Unknown fixture secret.' }
                        if ($parts.Count -eq 4) {
                            $secret.id | Should -BeExactly "https://$($request.Host)$($request.AbsolutePath)"
                        }
                        if ($secret.contentType -eq 'application/json' -and $Fixture.DenyArchiveRead) {
                            throw [System.Net.Http.HttpRequestException]::new('Synthetic denial containing OFFLINE-LAPS-FIXTURE.', $null, [System.Net.HttpStatusCode]::Forbidden)
                        }
                        $secret
                    }
                    [pscustomobject]@{ Content = ($response | ConvertTo-Json -Depth 20 -Compress) }
                }

                Export-ModuleMember -Function Invoke-ArchivedDeviceLookup
            }
        }

        $script:writer = New-Module -Name OfflineArchiveWriter -ScriptBlock $loadFixture -ArgumentList @(
            (Join-Path $PSScriptRoot '../runbooks/DeviceCleanup.ps1'), $script:fixture, $true
        )
        $script:reader = New-Module -Name OfflineArchiveReader -ScriptBlock $loadFixture -ArgumentList @(
            (Join-Path $PSScriptRoot '../scripts/Get-ArchivedDevice.ps1'), $script:fixture, $false
        )
        Import-Module $script:writer, $script:reader -Force
    }

    AfterAll {
        Remove-Module OfflineArchiveWriter, OfflineArchiveReader -ErrorAction SilentlyContinue
    }

    BeforeEach {
        $script:fixture.Clear()
        $script:fixture.Settings = [pscustomobject]@{
            EnvironmentName = 'offline'; SubscriptionId = 'offline'; ResourceGroupName = 'offline'
            AutomationAccountName = 'offline'; AutomationRunbookName = 'offline'
            SecretPrefix = 'offline'; VaultName = 'archive-fixture'
            DisableAfterDays = 30; DeleteAfterDays = 90; MaxDisableCount = 1; MaxDeleteCount = 1
            DisableBatchOverrideCount = $null; DisableEnabled = $false; DeleteEnabled = $true
            ExclusionGroupId = '44444444-4444-4444-8444-444444444444'
            IntuneCheckInAttributeNumber = 0; DefenderCheckInAttributeNumber = 0
            AdvancedHuntingEnabled = $false; AdvancedHuntingLookbackDays = 30; NotificationsEnabled = $false
            PrimaryArchiveUserCollectionEnabled = $false
        }
        $script:fixture.Device = [pscustomobject]@{
            id = '11111111-1111-4111-8111-111111111111'
            deviceId = '22222222-2222-4222-8222-222222222222'
            displayName = 'Synthetic archived device'
            accountEnabled = $false
            approximateLastSignInDateTime = '2020-01-01T00:00:00Z'
            operatingSystem = 'Windows'; operatingSystemVersion = '11'; trustType = 'AzureAd'
            extensionAttributes = $null
        }
        $script:fixture.TrialGroupId = '55555555-5555-4555-8555-555555555555'
        $script:fixture.TrialGroup = [pscustomobject]@{
            id = $script:fixture.TrialGroupId; groupTypes = @(); securityEnabled = $true; mailEnabled = $false
            members = @([pscustomobject]@{
            id = $script:fixture.Device.id
            '@odata.type' = '#microsoft.graph.device'
        }) }
        $script:fixture.Laps = [pscustomobject]@{
            id = $script:fixture.Device.deviceId
            deviceName = $script:fixture.Device.displayName
            lastBackupDateTime = '2020-01-01T00:00:00Z'
            refreshDateTime = $null
            credentials = @([pscustomobject]@{
                accountName = 'fixture'; accountSid = 'fixture'; backupDateTime = '2020-01-01T00:00:00Z'
                passwordBase64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes('OFFLINE-LAPS-FIXTURE'))
            })
        }
        $script:fixture.Keys = @()
        $script:fixture.ProtectedAt = ''
        $script:fixture.MembershipReads = 0
        $script:fixture.Deletions = 0
        $script:fixture.Store = @{}
        $script:fixture.ReaderRequests = [System.Collections.Generic.List[string]]::new()
        $script:fixture.WriterRequests = [System.Collections.Generic.List[object]]::new()
    }

    Context 'Disposable-only recovery drill' {
        BeforeEach {
            $script:fixture.Settings.DeleteEnabled = $false
            $script:fixture.Device.accountEnabled = $true
            $script:fixture.Keys = @([pscustomobject]@{
                id = '66666666-6666-4666-8666-666666666666'
                deviceId = $script:fixture.Device.deviceId
                createdDateTime = '2020-01-01T00:00:00Z'
                volumeType = 'operatingSystemVolume'
            })
            $script:drill = @{
                ObjectId = $script:fixture.Device.id
                DeviceId = $script:fixture.Device.deviceId
                GroupId = $script:fixture.TrialGroupId
            }
        }

        It 'archives and recovers one exact enabled device without enumerating or mutating devices' {
            $receipt = Invoke-ArchiveFixtureEntrypoint -RecoveryDrillObjectId $drill.ObjectId `
                -RecoveryDrillDeviceId $drill.DeviceId -RecoveryDrillGroupId $drill.GroupId
            $script:fixture.Store.Count | Should -Be 2
            $script:fixture.Deletions | Should -Be 0
            @($script:fixture.WriterRequests | Where-Object Path -eq '/v1.0/devices').Count | Should -Be 0
            @($script:fixture.WriterRequests | Where-Object Method -ne 'GET').Count | Should -Be 2
            $receipt | ConvertTo-Json | Should -Not -Match 'OFFLINE-LAPS|OFFLINE-BITLOCKER'
            $view = Invoke-ArchivedDeviceLookup -KeyVaultName 'archive-fixture' -SecretName $receipt.SecretName -ArchiveVersion $receipt.SecretVersion -ShowRecoveryMaterial -AsJson | ConvertFrom-Json -DateKind String
            $view.cleanupContext.action | Should -BeExactly 'RecoveryDrillArchiveOnly'
            $view.device.deviceId | Should -BeExactly $drill.DeviceId
            $view.device.trustType | Should -BeExactly 'AzureAd'
            $view.lapsCredentialCount | Should -Be 1
            $view.bitLockerKeyCount | Should -Be 1
        }

        It 'rejects <reason> before any recovery drill archive work' -ForEach @(
            @{ reason = 'Workplace registration'; trust = 'Workplace' }
            @{ reason = 'hybrid join'; trust = 'ServerAd' }
            @{ reason = 'unknown trust'; trust = 'Unsupported' }
            @{ reason = 'missing trust'; trust = $null; missing = $true }
            @{ reason = 'null trust'; trust = $null }
            @{ reason = 'empty trust'; trust = '' }
            @{ reason = 'padded trust'; trust = 'AzureAd ' }
            @{ reason = 'wrong case'; trust = 'azuread' }
            @{ reason = 'embedded null'; trust = "Azure`0Ad" }
            @{ reason = 'boolean trust'; trust = $true }
            @{ reason = 'array trust'; trust = @('AzureAd') }
            @{ reason = 'object trust'; trust = [pscustomobject]@{ value = 'AzureAd' } }
        ) {
            if ($_.missing) { $script:fixture.Device.PSObject.Properties.Remove('trustType') }
            else { $script:fixture.Device.trustType = $trust }
            Mock Save-DeviceArchive -ModuleName OfflineArchiveWriter { throw 'Unexpected archive call.' }

            { Invoke-ArchiveFixtureEntrypoint -RecoveryDrillObjectId $drill.ObjectId `
                -RecoveryDrillDeviceId $drill.DeviceId -RecoveryDrillGroupId $drill.GroupId } |
                Should -Throw '*refreshed recovery drill target*'

            Should -Invoke Save-DeviceArchive -ModuleName OfflineArchiveWriter -Exactly -Times 0
            @($script:fixture.WriterRequests.Path) | Should -Be @(
                "/v1.0/groups/$($drill.GroupId)"
                "/v1.0/groups/$($script:fixture.Settings.ExclusionGroupId)/members/microsoft.graph.device"
                "/v1.0/devices/$($drill.ObjectId)"
            )
            @($script:fixture.WriterRequests.Method) | Should -Be @('GET', 'GET', 'GET')
            $script:fixture.Store.Count | Should -Be 0
            $script:fixture.ReaderRequests.Count | Should -Be 0
            $script:fixture.Deletions | Should -Be 0
        }

        It 'stops before recovery reads or writes for <reason>' -ForEach @(
            @{ reason = 'missing device identity'; change = { $script:drill.Remove('DeviceId') } }
            @{ reason = 'deletion enabled'; change = { $script:fixture.Settings.DeleteEnabled = $true } }
            @{ reason = 'attribute writes enabled'; change = { $script:fixture.Settings.IntuneCheckInAttributeNumber = 1 } }
            @{ reason = 'notifications enabled'; change = { $script:fixture.Settings.NotificationsEnabled = $true } }
            @{ reason = 'another trial group member'; change = { $script:fixture.TrialGroup.members += $script:fixture.TrialGroup.members[0] } }
            @{ reason = 'paged trial group'; change = { $script:fixture.TrialGroup | Add-Member -NotePropertyName 'members@odata.nextLink' -NotePropertyValue 'https://graph.microsoft.com/continuation' } }
            @{ reason = 'changed trial group identity'; change = { $script:fixture.TrialGroup.id = '77777777-7777-4777-8777-777777777777' } }
            @{ reason = 'dynamic trial group'; change = { $script:fixture.TrialGroup.groupTypes = @('DynamicMembership') } }
            @{ reason = 'non-device trial group member'; change = { $script:fixture.TrialGroup.members[0].'@odata.type' = '#microsoft.graph.servicePrincipal' } }
            @{ reason = 'nested trial group'; change = { $script:fixture.TrialGroup.members[0].'@odata.type' = '#microsoft.graph.group' } }
            @{ reason = 'protected fixture'; change = { $script:fixture.ProtectedAt = 'initial' } }
            @{ reason = 'changed directory device ID'; change = { $script:fixture.Device.deviceId = '77777777-7777-4777-8777-777777777777' } }
            @{ reason = 'disabled fixture'; change = { $script:fixture.Device.accountEnabled = $false } }
        ) {
            & $change
            { Invoke-DeviceRecoveryDrill @drill } | Should -Throw
            $script:fixture.Store.Count | Should -Be 0
            @($script:fixture.WriterRequests | Where-Object { $_.Method -ne 'GET' -or $_.Path -match 'deviceLocalCredentials|bitlocker' }).Count | Should -Be 0
        }

        It 'refuses an explicitly empty drill selector without falling through to lifecycle inventory' {
            { Invoke-ArchiveFixtureEntrypoint -RecoveryDrillObjectId '' } | Should -Throw '*exact nonempty*'
            $script:fixture.WriterRequests.Count | Should -Be 0
        }

        It 'stops before BitLocker and either vault write when LAPS returns the Entra object ID' {
            $script:fixture.Laps.id = $script:fixture.Device.id
            { Invoke-DeviceRecoveryDrill @drill } | Should -Throw 'Archive recovery evidence collection failed.'
            $script:fixture.Store.Count | Should -Be 0
            @($script:fixture.WriterRequests | Where-Object { $_.Method -ne 'GET' -or $_.Path -match 'bitlocker' }).Count | Should -Be 0
        }

        It 'stops before archive and BitLocker reads for an invalid synthetic LAPS password payload' {
            $script:fixture.Laps.credentials[0].passwordBase64 = 'QQ=='
            { Invoke-DeviceRecoveryDrill @drill } | Should -Throw 'Archive recovery evidence collection failed.'
            $script:fixture.Store.Count | Should -Be 0
            @($script:fixture.WriterRequests | Where-Object { $_.Method -ne 'GET' -or $_.Path -match 'bitlocker' }).Count | Should -Be 0
        }

        It 'stops before either vault write when escrow is incomplete' {
            $script:fixture.Keys = @()
            { Invoke-DeviceRecoveryDrill @drill } | Should -Throw '*requires escrowed LAPS and BitLocker*'
            $script:fixture.Store.Count | Should -Be 0
            @($script:fixture.WriterRequests | Where-Object Method -ne 'GET').Count | Should -Be 0
        }
    }

    It 'preserves archive and historical reader output for <count> BitLocker entries' -ForEach @(
        @{ count = 0; shape = 'null' }
        @{ count = 1; shape = 'object' }
        @{ count = 3; shape = 'array' }
    ) {
        $script:fixture.Keys = @(for ($i = 1; $i -le $count; $i++) {
            [pscustomobject]@{
                id = ('33333333-3333-4333-8333-{0:D12}' -f $i)
                deviceId = $script:fixture.Device.deviceId
                createdDateTime = '2020-01-01T00:00:00Z'
                volumeType = 'operatingSystemVolume'
            }
        })
        $script:fixture.SparseBitLockerResponse = $count -eq 1
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.counts.archivedDeletedDevices | Should -Be 1
        $script:fixture.Deletions | Should -Be 1
        $name = $summary.results.archivedDeletedDevices[0].secretName
        $archive = ConvertFrom-Json $script:fixture.Store[$name].value -DateKind String
        ($archive.bitlocker -is [array]) | Should -BeTrue
        $archive.bitlocker.Length | Should -Be $count
        $metadata = @(Invoke-ArchivedDeviceLookup -KeyVaultName 'archive-fixture' -SecretName $name -AsJson)
        ($metadata -join '') | Should -Not -Match 'OFFLINE-LAPS|OFFLINE-BITLOCKER'
        @($script:fixture.ReaderRequests) | Should -Be @('/secrets')
        $view = Invoke-ArchivedDeviceLookup -KeyVaultName 'archive-fixture' -SecretName $name -ArchiveVersion '11111111111111111111111111111111' -ShowRecoveryMaterial -AsJson | ConvertFrom-Json -DateKind String
        $view.laps.credentials[0].password | Should -BeExactly 'OFFLINE-LAPS-FIXTURE'
        $view.bitLockerKeyCount | Should -Be $count
        $actualShape = if ($null -eq $view.bitlocker) { 'null' } elseif ($view.bitlocker -is [array]) { 'array' } else { 'object' }
        $actualShape | Should -Be $shape
        if ($count -gt 0) {
            @($view.bitlocker).key | Should -Be @($script:fixture.Keys | ForEach-Object { "OFFLINE-BITLOCKER-FIXTURE-$($_.id)" })
        }
    }

    It 'withholds recovery and all vault or lifecycle calls for protection at <phase>' -ForEach @(
        @{ phase = 'initial' }
        @{ phase = 'before archive' }
    ) {
        $script:fixture.ProtectedAt = $phase
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.counts.archivedDeletedDevices | Should -Be 0
        $script:fixture.Deletions | Should -Be 0
        $script:fixture.Store.Count | Should -Be 0
        @($script:fixture.WriterRequests | Where-Object Path -match 'deviceLocalCredentials|bitlocker|/secrets').Count | Should -Be 0
        $recovery = @(Invoke-ArchivedDeviceLookup -KeyVaultName 'archive-fixture' -EntraObjectId $script:fixture.Device.id -ShowRecoveryMaterial -AsJson)
        $recovery.Count | Should -Be 0
        @($script:fixture.ReaderRequests) | Should -Be @('/secrets')
    }

    It 'preserves the completed indexed archive when protection appears after archival' {
        $script:fixture.ProtectedAt = 'after archive'
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.results.failedActions[0].reason | Should -Be 'DeleteEligibilityFailed'
        $script:fixture.Store.Count | Should -Be 2
        $script:fixture.Deletions | Should -Be 0
    }

    It 'withholds a recovery view if the writer-created payload identity is changed' {
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $name = $summary.results.archivedDeletedDevices[0].secretName
        $record = $script:fixture.Store[$name]
        $payload = ConvertFrom-Json $record.value -DateKind String
        $payload.device.entraObjectId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
        $record.value = ConvertTo-Json $payload -Depth 20 -Compress
        $rendered = [System.Collections.Generic.List[object]]::new()
        {
            Invoke-ArchivedDeviceLookup -KeyVaultName 'archive-fixture' -SecretName $name -ArchiveVersion '11111111111111111111111111111111' -ShowRecoveryMaterial -AsJson |
                ForEach-Object { $rendered.Add($_) }
        } | Should -Throw '*payload identity does not match*'
        ($rendered -join '') | Should -Not -Match 'OFFLINE-LAPS|OFFLINE-BITLOCKER'
    }

    It 'withholds recovery values when the exact archive value is denied' {
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $name = $summary.results.archivedDeletedDevices[0].secretName
        $script:fixture.DenyArchiveRead = $true
        $rendered = [System.Collections.Generic.List[object]]::new()
        {
            Invoke-ArchivedDeviceLookup -KeyVaultName 'archive-fixture' -SecretName $name -ArchiveVersion '11111111111111111111111111111111' -ShowRecoveryMaterial -AsJson |
                ForEach-Object { $rendered.Add($_) }
        } | Should -Throw 'Key Vault request failed.'
        ($rendered -join '') | Should -Not -Match 'OFFLINE-LAPS|OFFLINE-BITLOCKER'
        @($script:fixture.ReaderRequests | Where-Object { $_ -eq "/secrets/$name/11111111111111111111111111111111" }).Count | Should -Be 1
    }

    It 'does not archive or delete when Graph escrow is forbidden' {
        $script:fixture.DenyGraphEscrow = $true
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.results.failedActions[0].reason | Should -Be 'ArchiveFailed'
        $summary.results.failedActions[0].message | Should -Be 'Archive recovery evidence collection failed.'
        $script:fixture.Store.Count | Should -Be 0
        $script:fixture.Deletions | Should -Be 0
    }

    It 'rejects another device in the whole BitLocker metadata page before fetching any key' {
        $script:fixture.Keys = @(
            [pscustomobject]@{ id = '33333333-3333-4333-8333-111111111111'; deviceId = $script:fixture.Device.deviceId }
            [pscustomobject]@{ id = '33333333-3333-4333-8333-222222222222'; deviceId = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa' }
        )
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.results.failedActions[0].reason | Should -Be 'ArchiveFailed'
        @($script:fixture.WriterRequests | Where-Object Path -like '*/recoveryKeys/*').Count | Should -Be 0
        $script:fixture.Store.Count | Should -Be 0
        $script:fixture.Deletions | Should -Be 0
    }

    It 'does not treat a malformed BitLocker inventory as zero escrow records' {
        $script:fixture.InvalidBitLockerCollection = $true
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.results.failedActions[0].reason | Should -Be 'ArchiveFailed'
        $script:fixture.Store.Count | Should -Be 0
        $script:fixture.Deletions | Should -Be 0
    }

    It 'refuses to archive when key detail returns a conflicting identity' {
        $script:fixture.Keys = @([pscustomobject]@{ id = '33333333-3333-4333-8333-111111111111'; deviceId = $script:fixture.Device.deviceId })
        $script:fixture.WrongKeyResponseId = $true
        $summary = @(Invoke-DeviceCleanupJob)[-1]
        $summary.results.failedActions[0].reason | Should -Be 'ArchiveFailed'
        $script:fixture.Store.Count | Should -Be 0
        $script:fixture.Deletions | Should -Be 0
    }
}
