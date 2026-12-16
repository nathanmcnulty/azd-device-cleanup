#Requires -Version 7.6
param([Parameter(Mandatory)][string] $AzdPath)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path $PSScriptRoot
$fixture = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "cleanup preview $([guid]::NewGuid())")
$environment = 'offline-preview'
$subscription = '11111111-1111-4111-8111-111111111111'
$tenant = '22222222-2222-4222-8222-222222222222'
$principal = '33333333-3333-4333-8333-333333333333'
$azd = (Resolve-Path -LiteralPath $AzdPath).Path

try {
  foreach ($path in 'azure.yaml', 'scripts', 'infra', 'runbooks') {
    Copy-Item -LiteralPath (Join-Path $root $path) -Destination $fixture.FullName -Recurse
  }
  $envPath = New-Item -ItemType Directory -Path (Join-Path $fixture.FullName ".azure/$environment") -Force
  $settings = @(
    "AZURE_ENV_NAME=$environment"
    'AZURE_LOCATION=centralus'
    "AZURE_SUBSCRIPTION_ID=$subscription"
    "AZURE_TENANT_ID=$tenant"
    "AZURE_PRINCIPAL_ID=$principal"
  )
  Set-Content -LiteralPath (Join-Path $envPath.FullName '.env') -Value $settings
  $stub = New-Item -ItemType Directory -Path (Join-Path $fixture.FullName 'stub')
  $stubScript = Join-Path $stub.FullName 'az.ps1'
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures/DeviceCleanupPreviewAz.ps1') -Destination $stubScript
  $trace = Join-Path $fixture.FullName 'azure-reads.txt'
  $paramsPath = Join-Path $fixture.FullName 'infra/main.parameters.json'
  $parameters = Get-Content -LiteralPath $paramsPath -Raw | ConvertFrom-Json -AsHashtable
  $parameters.parameters.advancedHuntingEnabled.value = $false
  $parameters.parameters.logicAppNotificationsEnabled.value = $false
  $parameters | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $paramsPath

  $overrides = @{
    PATH = $stub.FullName + [IO.Path]::PathSeparator + $env:PATH
    AZURE_CONFIG_DIR = Join-Path $fixture.FullName 'az-config'
    AZD_CONFIG_DIR = Join-Path $fixture.FullName 'azd-config'
    AZURE_DEV_COLLECT_TELEMETRY = 'no'
    AZD_SKIP_UPDATE_CHECK = 'true'
    NO_COLOR = '1'
    DEVICE_CLEANUP_FIXTURE_TRACE = $trace
  }
  foreach ($key in 'AZURE_ENV_NAME', 'AZURE_LOCATION', 'AZURE_SUBSCRIPTION_ID', 'AZURE_TENANT_ID',
      'AZURE_PRINCIPAL_ID', 'DEVICE_CLEANUP_APPROVED_PLAN') {
    $overrides[$key] = $null
  }
  $saved = @{}
  foreach ($key in $overrides.Keys) {
    $saved[$key] = [Environment]::GetEnvironmentVariable($key, 'Process')
    [Environment]::SetEnvironmentVariable($key, $overrides[$key], 'Process')
  }
  try {
    $resolvedStub = Get-Command az -ErrorAction Stop
    if ($resolvedStub.Source -ne $stubScript) { throw 'The synthetic CLI did not take precedence.' }

    $hookArguments = @('hooks', 'run', 'preprovision', '--environment', $environment, '--no-prompt', '--cwd', $fixture.FullName)
    if (-not $IsWindows) { $hookArguments += @('--platform', 'windows') }
    foreach ($case in 'missing approval', 'mismatched approval', 'exact approval') {
      $result = & $azd @hookArguments 2>&1
      $exitCode = $LASTEXITCODE
      $transcript = ($result | Out-String -Width 10000) -replace '\x1b\[[0-?]*[ -/]*[@-~]', ''
      $matches = [regex]::Matches($transcript, '(?m)DEVICE_CLEANUP_PREVIEW (\{[^\r\n]*\})')
      if ($matches.Count -ne 1) {
        throw "Expected one synthetic preview in the $case case. azd exit: $exitCode.`n$transcript"
      }
      $plan = $matches[0].Groups[1].Value | ConvertFrom-Json -AsHashtable
      if ($plan.mode -ne 'fresh' -or $plan.existingAssets -ne '-' -or
          $plan.context.subscriptionId -ne $subscription -or $plan.context.tenantId -ne $tenant -or
          $plan.context.principalId -ne $principal -or $plan.target.environment -ne $environment -or
          $plan.target.location -ne 'centralus' -or $plan.target.resourceGroup -ne 'rg-offline-preview' -or
          -not [object]::Equals($plan.armInputs.disableEnabled, $false) -or
          -not [object]::Equals($plan.armInputs.deleteEnabled, $false) -or
          $plan.armInputs.intuneCheckInExtensionAttributeNumber -ne 0 -or
          $plan.armInputs.defenderCheckInExtensionAttributeNumber -ne 0 -or
          $plan.notificationEffects.enabled) {
        throw 'Expected a fresh, inert preview for the exact fixture environment and identity.'
      }
      $reference = $plan.reviewReference
      if ($reference -cnotmatch '\A[a-fA-F0-9]{64}:') { throw 'Preview has no valid review reference.' }
      if ($case -ne 'exact approval') {
        if ($exitCode -eq 0 -or $transcript -notmatch 'After approving the preview') {
          throw "Expected the approval guard to refuse the $case case.`n$transcript"
        }
        if ($case -eq 'missing approval') {
          $originalReference = $reference
          $nextApproval = "mismatch-$reference"
        }
        else {
          $nextApproval = $originalReference
        }
        Set-Content -LiteralPath (Join-Path $envPath.FullName '.env') -Value ($settings + "DEVICE_CLEANUP_APPROVED_PLAN=$nextApproval")
      }
      elseif ($exitCode -ne 0 -or $reference -cne $originalReference) {
        throw "The hook did not accept the exact previously reviewed reference.`n$transcript"
      }
      "PASS: $case"
    }
    if (@(Get-Content -LiteralPath $trace).Count -ne 27) {
      throw 'Expected nine fixture reads per preview.'
    }
  }
  finally {
    foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key], 'Process') }
  }
}
finally {
  Remove-Item -LiteralPath $fixture.FullName -Recurse -Force
}
