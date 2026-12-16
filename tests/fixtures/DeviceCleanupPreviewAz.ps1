#Requires -Version 7.6
$ErrorActionPreference = 'Stop'
$subscription = '11111111-1111-4111-8111-111111111111'
$tenant = '22222222-2222-4222-8222-222222222222'
$principal = '33333333-3333-4333-8333-333333333333'
$arm = 'https://management.azure.com'
$command = $args -join ' '
$output = ' --output json --only-show-errors'
$global:LASTEXITCODE = 1
switch -CaseSensitive ($command) {
  "account show$output" {
    @{ id = $subscription; tenantId = $tenant; environmentName = 'AzureCloud'
      user = @{ name = 'offline@example.test'; type = 'user' } } | ConvertTo-Json -Compress
    break
  }
  "cloud show$output" {
    @{ name = 'AzureCloud'; endpoints = @{ resourceManager = "$arm/" } } | ConvertTo-Json -Compress
    break
  }
  "rest --method get --url $arm/subscriptions/${subscription}?api-version=2022-12-01 --subscription $subscription$output" {
    @{ subscriptionId = $subscription; tenantId = $tenant; state = 'Enabled' } | ConvertTo-Json -Compress
    break
  }
  "ad signed-in-user show --query {id:id}$output" { @{ id = $principal } | ConvertTo-Json -Compress; break }
  "group list --subscription $subscription$output" { '[]'; break }
  "lock list --subscription $subscription$output" { '[]'; break }
  "group exists --subscription $subscription --name rg-offline-preview$output" { 'false'; break }
  default {
    $select = 'id,displayName,description,securityEnabled,mailEnabled,groupTypes,membershipRule,membershipRuleProcessingState'
    $filters = 'offline-preview - Device cleanup exclusions', 'device-cleanup-recovery' | ForEach-Object {
      [Uri]::EscapeDataString("displayName eq '$_'")
    }
    $groupReads = $filters | ForEach-Object {
      "rest --method get --url https://graph.microsoft.com/v1.0/groups?`$filter=$_&`$select=$select$output"
    }
    if ($groupReads -cnotcontains $command) {
      throw 'Unexpected command in the synthetic Azure CLI. Only the fixture reads are permitted.'
    }
    '{"value":[]}'
  }
}
[IO.File]::AppendAllLines($env:DEVICE_CLEANUP_FIXTURE_TRACE, [string[]]@($command))
$global:LASTEXITCODE = 0
