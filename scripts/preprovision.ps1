$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'DeploymentIntent.ps1')

$context = Get-DeviceCleanupContext
$parameters = Read-DeviceCleanupParameters
$intent = Resolve-DeviceCleanupParameters $parameters.definitions $parameters.configured ([Environment]::GetEnvironmentVariables())
$target = Get-DeviceCleanupTarget $context $intent.values
Assert-DeviceCleanupFreshTarget $context $target $intent
Assert-DeviceCleanupLocks $context $target -BeforeArm
$groups = Get-DeviceCleanupGroups $intent.values
$plan = Get-DeviceCleanupPlan $context $intent $target $groups
Write-Output ('DEVICE_CLEANUP_PLAN ' + ([ordered]@{ schemaVersion = 2; status = 'planned'; plan = $plan } | ConvertTo-Json -Depth 10 -Compress))
Assert-DeviceCleanupApproval $plan $env:DEVICE_CLEANUP_APPROVED_PLAN
