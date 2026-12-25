# dsh-pc-control / check-uia.ps1
# Self test for backend/uia.ps1 (ui_tree / ui_find / ui_act).
#
# The script launches test/target-uia.ps1 (a WPF fixture window) in a separate
# Windows PowerShell 5.1 process, drives it through UI Automation, then closes
# both the fixture and any helper process it started. WPF is used because
# WinForms controls hosted by powershell.exe show up in the cross process UIA
# tree as ControlType.Pane with no patterns and an empty rectangle.
#
# Assertions:
#   1. ui_tree lists the window and its controls; the OK Button node has a sane
#      rectangle.
#   2. ui_find name="ok" hits the button (case insensitive substring); ui_find
#      type="Button" hits several buttons.
#   3. ui_act invoke on the button increments the click counter (verified by
#      reading the label text back).
#   4. ui_act setvalue writes "Hello UIA" into the TextBox and reports
#      verified=true.
#   5. ui_act toggle flips the CheckBox and the reported state changes.
#   6. A ref with the last index bumped by 10 raises E_STALE_REF; a wrong
#      expectName raises E_STALE_REF as well.
#   7. ui_tree on a real (non fixture) window does not crash, returns nodes and
#      finishes in under 3000 ms.
#   8. uia.ps1 / target-uia.ps1 / check-uia.ps1 contain no byte above 127.
#
# ASCII only. Run with:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\check-uia.ps1
# Exit code 0 means every assertion passed.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$script:TestDir = $PSScriptRoot
$script:PluginRoot = Split-Path -Parent $script:TestDir
$script:BackendDir = Join-Path $script:PluginRoot 'backend'
$script:PassCount = 0
$script:FailCount = 0

function Write-PcTestLine {
  param([string]$Text)
  [Console]::Out.WriteLine($Text)
  [Console]::Out.Flush()
}

function Add-Result {
  param(
    [bool]$Ok,
    [string]$Name,
    [string]$Detail = ''
  )
  $line = ''
  if ($Ok) {
    $script:PassCount = [int]$script:PassCount + 1
    $line = ('PASS  ' + $Name)
  } else {
    $script:FailCount = [int]$script:FailCount + 1
    $line = ('FAIL  ' + $Name)
  }
  if (-not [string]::IsNullOrEmpty($Detail)) {
    $line = ($line + '  [' + $Detail + ']')
  }
  Write-PcTestLine $line
}

function Get-PcErrorCode {
  param($ErrorRecord)
  if ($null -eq $ErrorRecord) { return '' }
  $exception = $ErrorRecord.Exception
  $guard = 0
  while ($null -ne $exception -and $guard -lt 8) {
    if ($exception -is [PcOpException]) { return [string]$exception.Code }
    $exception = $exception.InnerException
    $guard = $guard + 1
  }
  return ''
}

function Wait-PcWindowByTitle {
  param(
    [string]$Title,
    [int]$TimeoutMs
  )
  $deadline = [datetime]::UtcNow.AddMilliseconds($TimeoutMs)
  while ([datetime]::UtcNow -lt $deadline) {
    try {
      foreach ($window in [DshPc.Win32]::GetWindows($true)) {
        if ([string]$window.Title -eq $Title) { return [long]$window.Hwnd }
      }
    } catch {
    }
    Start-Sleep -Milliseconds 120
  }
  return [long]0
}

function Wait-PcWindowByPid {
  param(
    [int]$ProcessId,
    [int]$TimeoutMs
  )
  $deadline = [datetime]::UtcNow.AddMilliseconds($TimeoutMs)
  while ([datetime]::UtcNow -lt $deadline) {
    try {
      foreach ($window in [DshPc.Win32]::GetWindows($false)) {
        if ([int]$window.Pid -eq $ProcessId) { return [long]$window.Hwnd }
      }
    } catch {
    }
    Start-Sleep -Milliseconds 120
  }
  return [long]0
}

function Get-PcFallbackWindow {
  param([int[]]$ExcludePids)
  foreach ($window in [DshPc.Win32]::GetWindows($false)) {
    if ([long]$window.Hwnd -le 0) { continue }
    if ($ExcludePids -contains [int]$window.Pid) { continue }
    return [long]$window.Hwnd
  }
  return [long]0
}

function Get-PcNode {
  param(
    $Nodes,
    [string]$Type,
    [string]$NamePart
  )
  if ($null -eq $Nodes) { return $null }
  foreach ($node in $Nodes) {
    if (-not [string]::IsNullOrEmpty($Type)) {
      if ([string]$node['type'] -ne $Type) { continue }
    }
    if (-not [string]::IsNullOrEmpty($NamePart)) {
      $nodeName = [string]$node['name']
      if ($nodeName.IndexOf($NamePart, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
    }
    return $node
  }
  return $null
}

function Format-PcNodeBrief {
  param(
    $Nodes,
    [int]$Max
  )
  if ($null -eq $Nodes) { return 'no nodes' }
  $parts = @()
  $index = 0
  foreach ($node in $Nodes) {
    if ($index -ge $Max) { break }
    $parts = $parts + ([string]$node['type'] + ':' + [string]$node['name'])
    $index = $index + 1
  }
  return ($parts -join ' | ')
}

function Get-PcCounterValue {
  # Read the "Clicks: N" label through ui_find; -1 means it could not be read.
  param([long]$Hwnd)
  $found = $null
  try {
    $found = Invoke-UiaOp -Op 'ui_find' -Args @{ hwnd = $Hwnd; regex = '^Clicks: [0-9]+$'; interactiveOnly = $false }
  } catch {
    return -1
  }
  $list = @($found['matches'])
  if ($list.Count -lt 1) { return -1 }
  $text = [string]$list[0]['name']
  $match = [regex]::Match($text, '[0-9]+')
  if (-not $match.Success) { return -1 }
  return [int]$match.Value
}

if ([int]$PSVersionTable.PSVersion.Major -ne 5) {
  Write-PcTestLine ('WARN: this self test targets Windows PowerShell 5.1; current host is ' + [string]$PSVersionTable.PSVersion)
}

# Shared backend layer must be loaded before the fixture is driven. Both files
# are silent when dot-sourced.
. (Join-Path $script:BackendDir 'win32.ps1')
. (Join-Path $script:BackendDir 'uia.ps1')

$script:TargetTitle = 'DSH PC Control Test - UIA'
$script:Ps51 = 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
$script:TargetPath = Join-Path $script:TestDir 'target-uia.ps1'
$script:StdoutLog = Join-Path $env:TEMP ('dsh-uia-target-out-' + [string]$PID + '.log')
$script:StderrLog = Join-Path $env:TEMP ('dsh-uia-target-err-' + [string]$PID + '.log')

$targetProc = $null
$targetHwnd = [long]0
$notepadProc = $null
$notepadHwnd = [long]0

try {
  if (-not (Test-Path -LiteralPath $script:Ps51)) {
    throw [PcOpException]::new('E_SELFTEST', ('Windows PowerShell 5.1 not found: ' + $script:Ps51))
  }
  if (-not (Test-Path -LiteralPath $script:TargetPath)) {
    throw [PcOpException]::new('E_SELFTEST', ('fixture script not found: ' + $script:TargetPath))
  }

  # -- start fixture ----------------------------------------------------
  $targetArgs = ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -STA -File "' + $script:TargetPath + '" -AutoCloseMs 120000')
  $targetProc = Start-Process -FilePath $script:Ps51 -ArgumentList $targetArgs -PassThru -RedirectStandardOutput $script:StdoutLog -RedirectStandardError $script:StderrLog
  $targetHwnd = Wait-PcWindowByTitle -Title $script:TargetTitle -TimeoutMs 20000
  Add-Result ([bool]($targetHwnd -gt 0)) 'harness: fixture window appeared' ('hwnd=' + [string]$targetHwnd)

  if ($targetHwnd -le 0) {
    $targetErrorText = ''
    if (Test-Path -LiteralPath $script:StderrLog) {
      try { $targetErrorText = [System.IO.File]::ReadAllText($script:StderrLog) } catch { $targetErrorText = '' }
    }
    Write-PcTestLine ('DIAG fixture stderr: ' + $targetErrorText)
    throw [PcOpException]::new('E_SELFTEST', 'fixture window did not appear')
  }

  # -- 1. ui_tree -------------------------------------------------------
  $treeWatch = [System.Diagnostics.Stopwatch]::StartNew()
  $tree = Invoke-UiaOp -Op 'ui_tree' -Args @{ hwnd = $targetHwnd; depth = 8; maxNodes = 400; includeOffscreen = $true }
  $treeWatch.Stop()
  $treeNodes = @($tree['nodes'])

  Add-Result ([bool]($null -ne $tree['root'])) 'tree: root node returned'
  Add-Result ([bool]($treeNodes.Count -ge 5)) 'tree: fixture controls listed' ('nodes=' + [string]$treeNodes.Count + ' scanned=' + [string]$tree['scanned'] + ' ms=' + [string]$treeWatch.ElapsedMilliseconds + ' truncated=' + [string]$tree['truncated'])
  if ($treeNodes.Count -gt 0) {
    Write-PcTestLine ('INFO tree nodes: ' + (Format-PcNodeBrief -Nodes $treeNodes -Max 14))
  }

  $okNode = Get-PcNode -Nodes $treeNodes -Type 'Button' -NamePart 'OK'
  Add-Result ([bool]($null -ne $okNode)) 'tree: Button node with name OK found'

  $okWidth = 0
  $okHeight = 0
  if ($null -ne $okNode) {
    $okRect = $okNode['rect']
    if ($null -ne $okRect) {
      $okWidth = [int]$okRect['width']
      $okHeight = [int]$okRect['height']
    }
  }
  Add-Result ([bool]($okWidth -ge 20 -and $okHeight -ge 10)) 'tree: OK button rectangle looks sane' ('w=' + [string]$okWidth + ' h=' + [string]$okHeight)

  # -- 2. ui_find -------------------------------------------------------
  $findByName = Invoke-UiaOp -Op 'ui_find' -Args @{ hwnd = $targetHwnd; name = 'ok' }
  $findByNameMatches = @($findByName['matches'])
  Add-Result ([bool]($findByNameMatches.Count -ge 1)) 'find: name=ok is a case insensitive substring match' ('matches=' + [string]$findByNameMatches.Count)

  $buttonRef = ''
  foreach ($match in $findByNameMatches) {
    if ([string]$match['type'] -eq 'Button') {
      $buttonRef = [string]$match['ref']
      break
    }
  }
  $firstMatchType = 'none'
  if ($findByNameMatches.Count -ge 1) { $firstMatchType = [string]$findByNameMatches[0]['type'] }
  Add-Result ([bool](-not [string]::IsNullOrEmpty($buttonRef))) 'find: matched node is the OK button' ('ref=' + $buttonRef + ' type=' + $firstMatchType)

  $findByType = Invoke-UiaOp -Op 'ui_find' -Args @{ hwnd = $targetHwnd; type = 'Button' }
  $findByTypeMatches = @($findByType['matches'])
  Add-Result ([bool]($findByTypeMatches.Count -ge 2)) 'find: type=Button matches several buttons' ('matches=' + [string]$findByTypeMatches.Count)

  # -- 3. ui_act invoke -------------------------------------------------
  $countBefore = Get-PcCounterValue -Hwnd $targetHwnd
  Add-Result ([bool]($countBefore -ge 0)) 'act: counter label readable before invoke' ('value=' + [string]$countBefore)

  $invokeOk = $false
  $invokeError = ''
  if (-not [string]::IsNullOrEmpty($buttonRef)) {
    try {
      $null = Invoke-UiaOp -Op 'ui_act' -Args @{ ref = $buttonRef; action = 'invoke'; expectName = 'OK' }
      $invokeOk = $true
    } catch {
      $invokeError = [string]$_.Exception.Message
    }
  }
  Start-Sleep -Milliseconds 350
  $countAfter = Get-PcCounterValue -Hwnd $targetHwnd
  Add-Result ([bool]$invokeOk) 'act: invoke accepted' $invokeError
  Add-Result ([bool]($countAfter -eq ($countBefore + 1))) 'act: invoke incremented the click counter' ('before=' + [string]$countBefore + ' after=' + [string]$countAfter)

  # -- 4. ui_act setvalue ----------------------------------------------
  $editNode = Get-PcNode -Nodes $treeNodes -Type 'Edit' -NamePart ''
  $editRef = ''
  if ($null -ne $editNode) { $editRef = [string]$editNode['ref'] }
  Add-Result ([bool](-not [string]::IsNullOrEmpty($editRef))) 'find: TextBox (Edit) node found' ('ref=' + $editRef)

  $setValueOk = $false
  $setValueVerified = $false
  $setValueText = ''
  $setValueError = ''
  if (-not [string]::IsNullOrEmpty($editRef)) {
    try {
      $setResult = Invoke-UiaOp -Op 'ui_act' -Args @{ ref = $editRef; action = 'setvalue'; value = 'Hello UIA' }
      $setValueOk = $true
      $setValueVerified = [bool]$setResult['verified']
      $setValueText = [string]$setResult['value']
    } catch {
      $setValueError = [string]$_.Exception.Message
    }
  }
  Add-Result ([bool]$setValueOk) 'act: setvalue accepted' $setValueError
  Add-Result ([bool]$setValueVerified) 'act: setvalue verified by read back' ('readBack=' + $setValueText)
  Add-Result ([bool]($setValueText -eq 'Hello UIA')) 'act: setvalue value matches Hello UIA'

  $editFind = Invoke-UiaOp -Op 'ui_find' -Args @{ hwnd = $targetHwnd; type = 'Edit'; interactiveOnly = $false }
  $editMatches = @($editFind['matches'])
  $editValue = ''
  if ($editMatches.Count -ge 1) {
    if ($editMatches[0].Contains('value')) { $editValue = [string]$editMatches[0]['value'] }
  }
  Add-Result ([bool]($editValue -eq 'Hello UIA')) 'find: TextBox value readable through ui_find' ('value=' + $editValue)

  # -- 5. ui_act toggle -------------------------------------------------
  $checkNode = Get-PcNode -Nodes $treeNodes -Type 'CheckBox' -NamePart 'Enable'
  $checkRef = ''
  if ($null -ne $checkNode) { $checkRef = [string]$checkNode['ref'] }
  Add-Result ([bool](-not [string]::IsNullOrEmpty($checkRef))) 'find: CheckBox node found' ('ref=' + $checkRef)

  $toggleFirstOk = $false
  $toggleFirstVerified = $false
  $toggleFirstValue = ''
  $toggleError = ''
  if (-not [string]::IsNullOrEmpty($checkRef)) {
    try {
      $toggleFirst = Invoke-UiaOp -Op 'ui_act' -Args @{ ref = $checkRef; action = 'toggle'; expectName = 'Enable' }
      $toggleFirstOk = $true
      $toggleFirstVerified = [bool]$toggleFirst['verified']
      $toggleFirstValue = [string]$toggleFirst['value']
    } catch {
      $toggleError = [string]$_.Exception.Message
    }
  }
  Add-Result ([bool]$toggleFirstOk) 'act: toggle accepted' $toggleError
  Add-Result ([bool]$toggleFirstVerified) 'act: toggle verified the state change' ('state=' + $toggleFirstValue)

  $toggleSecondVerified = $false
  $toggleSecondValue = ''
  if ($toggleFirstOk) {
    try {
      $toggleSecond = Invoke-UiaOp -Op 'ui_act' -Args @{ ref = $checkRef; action = 'toggle' }
      $toggleSecondVerified = [bool]$toggleSecond['verified']
      $toggleSecondValue = [string]$toggleSecond['value']
    } catch {
      $toggleSecondValue = ''
    }
  }
  Add-Result ([bool]($toggleSecondVerified -and $toggleSecondValue -ne $toggleFirstValue)) 'act: toggle flips back on the second call' ('state=' + $toggleSecondValue)

  # -- 6. stale refs ----------------------------------------------------
  $staleRef = ''
  $staleCode = ''
  if (-not [string]::IsNullOrEmpty($buttonRef)) {
    $segments = @($buttonRef.Split('/'))
    $lastIndex = [int]$segments[$segments.Count - 1]
    $segments[$segments.Count - 1] = [string]($lastIndex + 10)
    $staleRef = $segments -join '/'
    try {
      $null = Invoke-UiaOp -Op 'ui_act' -Args @{ ref = $staleRef; action = 'invoke' }
    } catch {
      $staleCode = Get-PcErrorCode $_
    }
  }
  Add-Result ([bool]($staleCode -eq 'E_STALE_REF')) 'act: out of range ref raises E_STALE_REF' ('ref=' + $staleRef + ' code=' + $staleCode)

  $expectCode = ''
  if (-not [string]::IsNullOrEmpty($buttonRef)) {
    try {
      $null = Invoke-UiaOp -Op 'ui_act' -Args @{ ref = $buttonRef; action = 'invoke'; expectName = 'Not The Button' }
    } catch {
      $expectCode = Get-PcErrorCode $_
    }
  }
  Add-Result ([bool]($expectCode -eq 'E_STALE_REF')) 'act: mismatched expectName raises E_STALE_REF' ('code=' + $expectCode)

  # -- 7. real window ---------------------------------------------------
  $realHwnd = [long]0
  $realLabel = ''
  try {
    $notepadProc = Start-Process -FilePath 'notepad.exe' -PassThru
  } catch {
    $notepadProc = $null
  }
  if ($null -ne $notepadProc) {
    $notepadHwnd = Wait-PcWindowByPid -ProcessId ([int]$notepadProc.Id) -TimeoutMs 10000
    if ($notepadHwnd -gt 0) {
      $realHwnd = $notepadHwnd
      $realLabel = 'notepad'
    }
  }
  if ($realHwnd -le 0) {
    $excludeList = @([int]$PID)
    if ($null -ne $targetProc) { $excludeList = $excludeList + [int]$targetProc.Id }
    $realHwnd = Get-PcFallbackWindow -ExcludePids $excludeList
    $realLabel = 'existing app window'
  }
  Add-Result ([bool]($realHwnd -gt 0)) 'real window: a live window was selected' ($realLabel + ' hwnd=' + [string]$realHwnd)

  if ($realHwnd -gt 0) {
    $realWatch = [System.Diagnostics.Stopwatch]::StartNew()
    $realTree = Invoke-UiaOp -Op 'ui_tree' -Args @{ hwnd = $realHwnd; depth = 6; maxNodes = 400 }
    $realWatch.Stop()
    $realNodes = @($realTree['nodes'])
    Add-Result ([bool]($realNodes.Count -gt 0)) 'real window: ui_tree returned nodes' ('nodes=' + [string]$realNodes.Count)
    Add-Result ([bool]($realWatch.ElapsedMilliseconds -lt 3000)) 'real window: ui_tree completes under 3000 ms' ('ms=' + [string]$realWatch.ElapsedMilliseconds)
    Write-PcTestLine ('INFO real window ' + $realLabel + ': nodes=' + [string]$realNodes.Count + ' scanned=' + [string]$realTree['scanned'] + ' elapsedMs=' + [string]$realWatch.ElapsedMilliseconds + ' truncated=' + [string]$realTree['truncated'])
  }

  # -- 8. pure ASCII ----------------------------------------------------
  $asciiPaths = @(
    (Join-Path $script:BackendDir 'uia.ps1'),
    (Join-Path $script:TestDir 'target-uia.ps1'),
    (Join-Path $script:TestDir 'check-uia.ps1')
  )
  foreach ($asciiPath in $asciiPaths) {
    $leaf = Split-Path -Path $asciiPath -Leaf
    $maxByte = -1
    if (Test-Path -LiteralPath $asciiPath) {
      $bytes = [System.IO.File]::ReadAllBytes($asciiPath)
      $maxByte = 0
      foreach ($byte in $bytes) {
        if ([int]$byte -gt $maxByte) { $maxByte = [int]$byte }
      }
    }
    Add-Result ([bool]($maxByte -ge 0 -and $maxByte -le 127)) ('ascii: ' + $leaf + ' is pure ASCII') ('maxByte=' + [string]$maxByte)
  }
} catch {
  Add-Result ([bool]$false) 'harness: unhandled error' ([string]$_.Exception.Message)
} finally {
  # -- teardown ---------------------------------------------------------
  if ($null -ne $notepadProc) {
    try { if (-not $notepadProc.HasExited) { $null = $notepadProc.CloseMainWindow() } } catch { }
    Start-Sleep -Milliseconds 300
    try { if (-not $notepadProc.HasExited) { Stop-Process -Id $notepadProc.Id -Force } } catch { }
  }

  if ($null -ne $targetProc) {
    try { if (-not $targetProc.HasExited) { $null = $targetProc.CloseMainWindow() } } catch { }
    Start-Sleep -Milliseconds 400
    try { if (-not $targetProc.HasExited) { Stop-Process -Id $targetProc.Id -Force } } catch { }
  }
  Start-Sleep -Milliseconds 500

  if ($targetHwnd -gt 0) {
    $stillOpen = $false
    try { $stillOpen = [bool][DshPc.Win32]::IsWindowPresent($targetHwnd) } catch { $stillOpen = $false }
    Add-Result ([bool](-not $stillOpen)) 'cleanup: fixture window closed'
  }

  foreach ($logPath in @($script:StdoutLog, $script:StderrLog)) {
    try { Remove-Item -LiteralPath $logPath -Force -ErrorAction SilentlyContinue } catch { }
  }

  Write-PcTestLine ''
  Write-PcTestLine ('SUMMARY pass=' + [string]$script:PassCount + ' fail=' + [string]$script:FailCount)
  if ([int]$script:FailCount -eq 0) {
    Write-PcTestLine 'RESULT PASS'
    exit 0
  }
  Write-PcTestLine 'RESULT FAIL'
  exit 1
}
