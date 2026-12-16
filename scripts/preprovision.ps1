#Requires -Version 7.6
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'PermissionRequirements.ps1')
. (Join-Path $PSScriptRoot 'DeploymentIntent.ps1')

$context = Get-DeviceCleanupContext
$parameters = Read-DeviceCleanupParameters
$intent = Resolve-DeviceCleanupParameters $parameters.definitions $parameters.configured ([Environment]::GetEnvironmentVariables())
$inventory = Get-DeviceCleanupInventory $context $intent.values
$review = Get-DeviceCleanupReview $context $intent $inventory
Write-Output ('DEVICE_CLEANUP_PREVIEW ' + ($review.plan | ConvertTo-Json -Depth 20 -Compress))
Write-Warning "Review the selected account and scope, device settings, and permissions in DEVICE_CLEANUP_PREVIEW before provisioning. This operation can create Azure resources, grant tenant and vault permissions, configure groups and publish a runbook. Use one writer for this environment."
if (-not [string]::Equals($review.plan.reviewReference, $env:DEVICE_CLEANUP_APPROVED_PLAN, [StringComparison]::Ordinal)) {
  throw 'After approving the preview, set DEVICE_CLEANUP_APPROVED_PLAN to its reviewReference in the selected azd environment, then run azd up or azd provision.'
}
