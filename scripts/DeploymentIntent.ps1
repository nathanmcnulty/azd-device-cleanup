$DeviceCleanupSettings = [ordered]@{
  disableEnabled = @{ key = 'DEVICE_DISABLE_ENABLED'; job = 'DisableEnabled'; default = $false }
  deleteEnabled = @{ key = 'DEVICE_DELETE_ENABLED'; job = 'DeleteEnabled'; default = $false }
  intuneCheckInExtensionAttributeNumber = @{ key = 'INTUNE_CHECKIN_ATTRIBUTE_NUMBER'; job = 'IntuneCheckInAttributeNumber'; default = 0 }
  defenderCheckInExtensionAttributeNumber = @{ key = 'DEFENDER_CHECKIN_ATTRIBUTE_NUMBER'; job = 'DefenderCheckInAttributeNumber'; default = 0 }
}

function ConvertTo-DeviceCleanupSetting {
  param($Value, $Setting)

  if ($Setting.default -is [bool] -and ($Value -is [bool] -or ($Value -is [string] -and $Value -match '^(true|false)$'))) {
    return [bool]::Parse([string] $Value)
  }
  if ($Setting.default -is [int] -and ($Value -is [int] -or $Value -is [long] -or $Value -is [string]) -and [string] $Value -match '^([0-9]|1[0-5])$') {
    return [int] $Value
  }
  throw "Invalid deployment setting '$($Setting.key)'. Use true/false for action flags or 0 through 15 for attribute slots."
}

function Resolve-DeviceCleanupIntent {
  param($Parameters, $EnvironmentValues, $ExistingJobParameters, [bool] $ExistingTarget)

  $values = [ordered]@{}
  $sources = [ordered]@{}
  foreach ($name in $DeviceCleanupSettings.Keys) {
    $setting = $DeviceCleanupSettings[$name]
    $inputKey = "DEVICE_CLEANUP_SET_$($setting.key)"
    $mapping = '${DEVICE_CLEANUP_EFFECTIVE_' + $setting.key + '}'
    $configured = $Parameters[$name]
    if ($null -ne $configured -and ($configured -isnot [System.Collections.IDictionary] -or -not $configured.Contains('value'))) {
      throw "Use a literal value or the template mapping for '$name'."
    }
    if ($null -ne $configured -and $configured.value -cne $mapping) {
      $value = $configured.value
      $source = 'parameter-file'
    }
    elseif ($EnvironmentValues.ContainsKey($inputKey)) {
      if ($null -eq $configured) { throw "Restore the template mapping for '$name' to use '$inputKey'." }
      $value = $EnvironmentValues[$inputKey]
      $source = 'explicit-environment'
    }
    elseif ($null -ne $ExistingJobParameters -and $ExistingJobParameters.ContainsKey($setting.job)) {
      $value = $ExistingJobParameters[$setting.job]
      $source = 'existing-schedule'
    }
    elseif ($EnvironmentValues.ContainsKey($setting.key)) {
      $value = $EnvironmentValues[$setting.key]
      $source = 'saved-deployment'
    }
    elseif (-not $ExistingTarget) {
      $value = $setting.default
      $source = 'first-deployment-default'
    }
    else {
      throw "DEVICE_CLEANUP_LEGACY_INTENT_UNKNOWN: Cannot establish '$name'. Inspect the existing published runbook and schedule, then supply a reviewed '$inputKey' value or a literal '$name' parameter before retrying."
    }
    $values[$name] = ConvertTo-DeviceCleanupSetting $value $setting
    if ($null -eq $configured -and $values[$name] -ne $setting.default) {
      throw "Restore the template mapping or a literal value for '$name' before deploying."
    }
    $sources[$name] = $source
  }
  if ($values.intuneCheckInExtensionAttributeNumber -gt 0 -and
      $values.intuneCheckInExtensionAttributeNumber -eq $values.defenderCheckInExtensionAttributeNumber) {
    throw 'Select different extension attribute slots when both Intune and Defender enrichment are enabled.'
  }
  return @{ values = $values; sources = $sources }
}

function Invoke-DeviceCleanupAzureRead {
  param([string[]] $Arguments)

  $result = az @Arguments --output json --only-show-errors
  if ($LASTEXITCODE -ne 0) { throw 'Azure read failed. Verify the selected CLI account, cloud, subscription and read access before retrying.' }
  return ,($result | ConvertFrom-Json -AsHashtable -NoEnumerate)
}

function Get-DeviceCleanupScheduleLink {
  param($AccountId, $ArmEndpoint, $RunbookName, $ScheduleName)

  $linkRoot = "$AccountId/jobSchedules/"
  $url = "$($ArmEndpoint.TrimEnd('/'))$AccountId/jobSchedules?api-version=2024-10-23"

  $links = @()
  while ($url) {
    if (([uri] $url).GetLeftPart([System.UriPartial]::Authority) -ne ([uri] $ArmEndpoint).GetLeftPart([System.UriPartial]::Authority)) {
      throw 'Unexpected endpoint in Automation schedule link pagination.'
    }
    $page = Invoke-DeviceCleanupAzureRead -Arguments @('rest', '--method', 'get', '--url', $url)
    if ($page.value -isnot [array]) { throw 'Unable to verify Automation schedule links: the response has no collection.' }
    $links += @($page.value | Where-Object { $_.properties.runbook.name -eq $RunbookName })
    $url = $page.nextLink
  }
  if ($links.Count -gt 1 -or ($links.Count -eq 1 -and $links[0].properties.schedule.name -ne $ScheduleName)) {
    throw 'DEVICE_CLEANUP_LEGACY_INTENT_UNKNOWN: Review the existing runbook links and resolve unexpected or multiple schedules before retrying.'
  }
  if ($links.Count -eq 1) {
    $link = $links[0]
    $linkId = if ($link.id -like "$linkRoot*") { $link.id.Substring($linkRoot.Length) }
    $parsedId = [guid]::Empty
    if (-not [guid]::TryParse($linkId, [ref] $parsedId)) {
      throw 'Unexpected Automation schedule link ID.'
    }
    $parameters = @{}
    if ($link.properties.parameters -is [System.Collections.IDictionary]) {
      foreach ($key in $link.properties.parameters.Keys) {
        if ($parameters.ContainsKey($key)) { throw 'Duplicate Automation schedule parameter.' }
        $parameters[$key] = $link.properties.parameters[$key]
      }
    }
    $link.properties.parameters = $parameters
    return $link
  }
}

function Get-DeviceCleanupLinkParameterMap {
  param($ExistingParameters, [hashtable] $DesiredParameters)

  # An existing job can have deliberately pinned thresholds and other overrides.
  if ($null -eq $ExistingParameters) { return $DesiredParameters }
  $parameters = @{}
  foreach ($key in $ExistingParameters.Keys) { $parameters[$key] = $ExistingParameters[$key] }
  foreach ($setting in $DeviceCleanupSettings.Values) {
    $parameters[$setting.job] = $DesiredParameters[$setting.job]
  }
  return $parameters
}

function Test-DeviceCleanupScheduleChange {
  param([hashtable] $ExistingParameters, [hashtable] $DesiredParameters)

  foreach ($setting in $DeviceCleanupSettings.Values) {
    try {
      $existing = ConvertTo-DeviceCleanupSetting $ExistingParameters[$setting.job] $setting
    }
    catch {
      return $true
    }
    if ($existing -ne $DesiredParameters[$setting.job]) { return $true }
  }
  return $false
}
