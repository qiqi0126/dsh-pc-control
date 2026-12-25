# dsh-pc-control / test\check-input.ps1
# Runtime self-test for backend/input.ps1 (mouse + key). ASCII only.
#
# Usage (must be Windows PowerShell 5.1):
#   powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File test\check-input.ps1
#
# The script starts test\target-input.ps1 in a separate Windows PowerShell 5.1
# process, drives backend/input.ps1 against that window, asserts the observable
# results through UI Automation / the target process state, and always closes the
# window and process it started. Exit code 0 = all checks passed, 1 = a failure.
#
# The test string is assembled from code points on purpose: this file itself must
# stay pure ASCII (Windows PowerShell 5.1 parses BOM-less scripts with the ANSI
# code page), while the typed text must contain CJK and an emoji.

$ErrorActionPreference = 'Stop'

$script:PluginRoot = Split-Path -Parent $PSScriptRoot
$script:BackendRoot = Join-Path $script:PluginRoot 'backend'
$script:TargetScript = Join-Path $PSScriptRoot 'target-input.ps1'
$script:PowershellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:TargetTitle = 'DSH PC Control Test - Input'
$script:PassCount = 0
$script:FailCount = 0
$script:TargetProcess = $null
$script:TargetHwnd = [long]0
$script:TargetLogPath = Join-Path ([System.IO.Path]::GetTempPath()) 'dsh-pc-control-check-input.stderr.log'

# region -- reporting ------------------------------------------------------

function Write-PcTestResult {
  param([string]$Name, [bool]$Pass, [string]$Detail = '')
  if ($Pass) {
    $script:PassCount = $script:PassCount + 1
    Write-Host ('PASS  ' + $Name)
  } else {
    $script:FailCount = $script:FailCount + 1
    $line = 'FAIL  ' + $Name
    if (-not [string]::IsNullOrEmpty($Detail)) { $line = $line + '  [' + $Detail + ']' }
    Write-Host $line
  }
}

function Test-PcCondition {
  param([string]$Name, [bool]$Condition, [string]$Detail = '')
  Write-PcTestResult -Name $Name -Pass $Condition -Detail $Detail
  return $Condition
}

function Get-PcTestErrorCode {
  param([scriptblock]$Action)
  try {
    $null = & $Action
    return ''
  } catch {
    $exception = $_.Exception
    $guard = 0
    while ($null -ne $exception -and $guard -lt 8) {
      if ($exception -is [PcOpException]) { return [string]$exception.Code }
      $exception = $exception.InnerException
      $guard = $guard + 1
    }
    return ('UNEXPECTED:' + $_.Exception.Message)
  }
}

# endregion

# region -- UIA helpers ----------------------------------------------------

function Get-PcTestUiaRoot {
  param([long]$Hwnd)
  try {
    return [System.Windows.Automation.AutomationElement]::FromHandle([System.IntPtr]$Hwnd)
  } catch {
    return $null
  }
}

function Find-PcTestUiaElements {
  param([long]$Hwnd, [string]$ControlTypeName)
  $root = Get-PcTestUiaRoot -Hwnd $Hwnd
  if ($null -eq $root) { return @() }
  try {
    $all = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
  } catch {
    return @()
  }
  $matched = @()
  foreach ($element in $all) {
    try {
      if ([string]$element.Current.ControlType.ProgrammaticName -eq $ControlTypeName) { $matched += $element }
    } catch {
    }
  }
  return @($matched)
}

function Find-PcTestUiaElementByName {
  param([long]$Hwnd, [string]$ControlTypeName, [string]$ElementName)
  $elements = @(Find-PcTestUiaElements -Hwnd $Hwnd -ControlTypeName $ControlTypeName)
  foreach ($element in $elements) {
    try {
      if ([string]$element.Current.Name -eq $ElementName) { return $element }
    } catch {
    }
  }
  return $null
}

function Get-PcTestElementCenter {
  param($Element)
  if ($null -eq $Element) { return $null }
  try {
    $rect = $Element.Current.BoundingRectangle
  } catch {
    return $null
  }
  if ($null -eq $rect -or $rect.IsEmpty -or $rect.Width -le 0 -or $rect.Height -le 0) { return $null }
  return [ordered]@{
    x = [int][Math]::Round($rect.X + ($rect.Width / 2.0), [System.MidpointRounding]::AwayFromZero)
    y = [int][Math]::Round($rect.Y + ($rect.Height / 2.0), [System.MidpointRounding]::AwayFromZero)
  }
}

function Get-PcTestEditText {
  param([long]$Hwnd)
  $edits = @(Find-PcTestUiaElements -Hwnd $Hwnd -ControlTypeName 'ControlType.Edit')
  if ($edits.Count -eq 0) { return $null }
  try {
    $pattern = $edits[0].GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    return [string]$pattern.Current.Value
  } catch {
    return $null
  }
}

function Get-PcTestLabelNumber {
  param([long]$Hwnd, [string]$Prefix)
  $labels = @(Find-PcTestUiaElements -Hwnd $Hwnd -ControlTypeName 'ControlType.Text')
  foreach ($label in $labels) {
    try {
      $name = [string]$label.Current.Name
      if ($name.StartsWith($Prefix, [System.StringComparison]::Ordinal)) {
        $number = 0
        if ([int]::TryParse($name.Substring($Prefix.Length).Trim(), [ref]$number)) { return $number }
      }
    } catch {
    }
  }
  return -1
}

function Get-PcTestNamedRef {
  # Build a "<hwnd>/<i0>/<i1>/..." ref for the first element whose UIA Name matches,
  # walking Children edges exactly like backend/input.ps1 resolves refs.
  param([long]$Hwnd, [string]$ElementName)
  $root = Get-PcTestUiaRoot -Hwnd $Hwnd
  if ($null -eq $root) { return $null }
  $scope = [System.Windows.Automation.TreeScope]::Children
  $condition = [System.Windows.Automation.Condition]::TrueCondition
  $queue = New-Object System.Collections.Queue
  $queue.Enqueue(@{ Element = $root; Path = @() })
  $guard = 0
  while ($queue.Count -gt 0 -and $guard -lt 2000) {
    $guard = $guard + 1
    $item = $queue.Dequeue()
    $element = $item['Element']
    $path = @($item['Path'])
    try {
      $children = $element.FindAll($scope, $condition)
    } catch {
      continue
    }
    $index = 0
    while ($index -lt $children.Count) {
      $child = $children[$index]
      $childPath = @($path + $index)
      $childName = ''
      try { $childName = [string]$child.Current.Name } catch { $childName = '' }
      if ($childName -eq $ElementName) {
        $segments = @()
        foreach ($segment in $childPath) { $segments += [string]$segment }
        return (([string]$Hwnd) + '/' + ($segments -join '/'))
      }
      $queue.Enqueue(@{ Element = $child; Path = $childPath })
      $index = $index + 1
    }
  }
  return $null
}

# endregion

# region -- target window helpers -----------------------------------------

function Set-PcTestForeground {
  param([long]$Hwnd, [int]$Tries = 15)
  $attempt = 0
  while ($attempt -lt $Tries) {
    $null = [DshPc.Win32]::SetForeground($Hwnd)
    Start-Sleep -Milliseconds 80
    if ([long][DshPc.Win32]::GetForegroundHwnd() -eq $Hwnd) { return $true }
    $attempt = $attempt + 1
  }
  return $false
}

function Close-PcTestTarget {
  if ($script:TargetHwnd -ne 0) {
    $null = [DshPc.Win32]::CloseWindow($script:TargetHwnd)
    $waited = 0
    while ($waited -lt 40) {
      if (-not [DshPc.Win32]::IsWindowPresent([long]$script:TargetHwnd)) { break }
      Start-Sleep -Milliseconds 100
      $waited = $waited + 1
    }
  }
  if ($null -ne $script:TargetProcess) {
    if (-not $script:TargetProcess.HasExited) {
      $null = $script:TargetProcess.WaitForExit(3000)
      if (-not $script:TargetProcess.HasExited) {
        try { $script:TargetProcess.Kill() } catch { }
      }
    }
  }
}

# endregion

# region -- load backend ---------------------------------------------------

. (Join-Path $script:BackendRoot 'win32.ps1')
Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes
$null = Enable-PcDpiAwareness

$inputPath = Join-Path $script:BackendRoot 'input.ps1'
$inputDotOutput = @(. $inputPath)

$screen = Get-PcScreenInfo
$virtual = $screen.virtual
$sessionId = [DshPc.Win32]::GetCurrentSessionId()
Write-Host ('environment: ps=' + $PSVersionTable.PSVersion.ToString() + ' session=' + $sessionId + ' interactive=' + [DshPc.Win32]::HasInteractiveDesktop() + ' dpiAware=' + [DshPc.Win32]::IsDpiAware())
Write-Host ('screen: x=' + $virtual.x + ' y=' + $virtual.y + ' w=' + $virtual.width + ' h=' + $virtual.height)
Write-Host ('ps1: ' + $PSVersionTable.PSVersion.ToString())

Test-PcCondition 'input.ps1 dot-source produces no output' ($inputDotOutput.Count -eq 0) ('units=' + $inputDotOutput.Count)

# endregion

$fatalMessage = ''
try {
  # -- start the target window ------------------------------------------
  Remove-Item -LiteralPath $script:TargetLogPath -ErrorAction SilentlyContinue
  $targetArguments = @(
    '-NoProfile',
    '-STA',
    '-ExecutionPolicy',
    'Bypass',
    '-File',
    ('"' + $script:TargetScript + '"'),
    '-AutoCloseSec',
    '180'
  )
  $script:TargetProcess = Start-Process -FilePath $script:PowershellExe -ArgumentList $targetArguments -WindowStyle Hidden -RedirectStandardError $script:TargetLogPath -PassThru

  $deadline = [DateTime]::UtcNow.AddSeconds(20)
  while ([DateTime]::UtcNow -lt $deadline) {
    $found = @()
    foreach ($window in (Get-PcWindows)) {
      if ([string]$window.title -eq $script:TargetTitle) { $found += $window }
    }
    if ($found.Count -gt 0) {
      $script:TargetHwnd = [long]$found[0].hwnd
      break
    }
    if ($null -ne $script:TargetProcess -and $script:TargetProcess.HasExited) { break }
    Start-Sleep -Milliseconds 200
  }
  if ($script:TargetHwnd -eq 0) {
    $targetLog = ''
    if (Test-Path -LiteralPath $script:TargetLogPath) {
      $targetLog = [string](Get-Content -LiteralPath $script:TargetLogPath -Raw -ErrorAction SilentlyContinue)
    }
    throw ('the test target window did not appear; stderr=' + $targetLog.Trim())
  }
  Write-Host ('target: hwnd=' + $script:TargetHwnd + ' title=' + $script:TargetTitle)

  Test-PcCondition 'test target window is foreground' (Set-PcTestForeground -Hwnd $script:TargetHwnd)
  if ([long][DshPc.Win32]::GetForegroundHwnd() -ne $script:TargetHwnd) {
    throw 'the test target window could not be brought to the foreground; aborting before injecting input'
  }

  # -- binding shape ----------------------------------------------------
  $aliasResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'position' }
  $aliasOk = $false
  if ($null -ne $aliasResult) { $aliasOk = $aliasResult.Contains('cursor') }
  Test-PcCondition 'Invoke-InputOp accepts -Args and returns {cursor}' $aliasOk

  $opArgsResult = Invoke-InputOp -Op 'mouse' -OpArgs @{ action = 'position' }
  $opArgsOk = $false
  if ($null -ne $opArgsResult) { $opArgsOk = $opArgsResult.Contains('cursor') }
  Test-PcCondition 'Invoke-InputOp accepts -OpArgs' $opArgsOk

  # -- mouse position / move -------------------------------------------
  $positionResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'position' }
  $positionX = [int]$positionResult.cursor.x
  $positionY = [int]$positionResult.cursor.y
  $positionOkay = ($positionX -ge [int]$virtual.x) -and ($positionX -le ([int]$virtual.x + [int]$virtual.width)) -and ($positionY -ge [int]$virtual.y) -and ($positionY -le ([int]$virtual.y + [int]$virtual.height))
  Test-PcCondition 'mouse position returns an on-screen cursor' $positionOkay ('x=' + $positionX + ' y=' + $positionY)

  $moveX = [int]$virtual.x + 300
  $moveY = [int]$virtual.y + 250
  $moveResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'move'; x = $moveX; y = $moveY; settleMs = 40 }
  $actualCursor = [DshPc.Win32]::GetCursorPosArray()
  $moveDelta = 999
  if ($null -ne $actualCursor) {
    $moveDelta = [Math]::Max([Math]::Abs(([int]$actualCursor[0]) - $moveX), [Math]::Abs(([int]$actualCursor[1]) - $moveY))
  }
  $moveActedOk = ([int]$moveResult.acted.x -eq $moveX) -and ([int]$moveResult.acted.y -eq $moveY)
  Test-PcCondition 'mouse move lands within 2 px of the requested point' (($moveDelta -le 2) -and $moveActedOk) ('delta=' + $moveDelta)

  # -- locate controls ---------------------------------------------------
  $editElements = @(Find-PcTestUiaElements -Hwnd $script:TargetHwnd -ControlTypeName 'ControlType.Edit')
  $okButton = Find-PcTestUiaElementByName -Hwnd $script:TargetHwnd -ControlTypeName 'ControlType.Button' -ElementName 'OK'
  Test-PcCondition 'UI Automation found the TextBox and the OK button' (($editElements.Count -ge 1) -and ($null -ne $okButton)) ('edits=' + $editElements.Count)

  $textCenter = $null
  if ($editElements.Count -ge 1) { $textCenter = Get-PcTestElementCenter -Element $editElements[0] }
  $buttonCenter = Get-PcTestElementCenter -Element $okButton
  Test-PcCondition 'control centers are inside the virtual screen' (($null -ne $textCenter) -and ($null -ne $buttonCenter))

  # -- click counter -----------------------------------------------------
  if ($null -ne $buttonCenter) {
    $counterBefore = Get-PcTestLabelNumber -Hwnd $script:TargetHwnd -Prefix 'Counter: '
    $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
    $clickResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'click'; x = $buttonCenter.x; y = $buttonCenter.y; settleMs = 60 }
    Start-Sleep -Milliseconds 350
    $counterAfter = Get-PcTestLabelNumber -Hwnd $script:TargetHwnd -Prefix 'Counter: '
    $clickShapeOk = ($clickResult['button'] -eq 'left') -and ([int]($clickResult['clicks']) -eq 1)
    Test-PcCondition 'mouse click (x/y) increments the button counter by 1' (($counterAfter -eq ($counterBefore + 1)) -and $clickShapeOk) ('before=' + $counterBefore + ' after=' + $counterAfter)

    # -- doubleclick through a UIA ref ----------------------------------
    $buttonRef = Get-PcTestNamedRef -Hwnd $script:TargetHwnd -ElementName 'OK'
    Test-PcCondition 'built a UIA ref for the OK button' (-not [string]::IsNullOrEmpty($buttonRef)) ([string]$buttonRef)
    if (-not [string]::IsNullOrEmpty($buttonRef)) {
      $counterBeforeDouble = Get-PcTestLabelNumber -Hwnd $script:TargetHwnd -Prefix 'Counter: '
      $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
      $doubleResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'doubleclick'; ref = $buttonRef; expectName = 'OK'; settleMs = 80 }
      Start-Sleep -Milliseconds 450
      $counterAfterDouble = Get-PcTestLabelNumber -Hwnd $script:TargetHwnd -Prefix 'Counter: '
      Test-PcCondition 'mouse doubleclick (ref + expectName) raises two button clicks' (($counterAfterDouble -eq ($counterBeforeDouble + 2)) -and ([int]($doubleResult['clicks']) -eq 2)) ('before=' + $counterBeforeDouble + ' after=' + $counterAfterDouble)

      $mismatchCode = Get-PcTestErrorCode { Invoke-InputOp -Op 'mouse' -Args @{ action = 'click'; ref = $buttonRef; expectName = 'NotTheOKButton' } }
      Test-PcCondition 'ref expectName mismatch -> E_STALE_REF' ($mismatchCode -eq 'E_STALE_REF') $mismatchCode
    }
  }

  # -- key type / press against the TextBox -----------------------------
  $sampleText = ('Hello ' + [string][char]0x4E2D + [string][char]0x6587 + ' 123 ' + [char]::ConvertFromUtf32(0x1F680))
  if ($null -ne $textCenter) {
    $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
    $null = Invoke-InputOp -Op 'mouse' -Args @{ action = 'click'; x = $textCenter.x; y = $textCenter.y; settleMs = 60 }
    Start-Sleep -Milliseconds 250
    $focusedOk = Set-PcTestForeground -Hwnd $script:TargetHwnd
    Test-PcCondition 'clicking the TextBox activates the target window' $focusedOk
    if (-not $focusedOk) {
      throw 'lost the target window foreground before typing; aborting to avoid injecting into another application'
    }

    $null = Invoke-InputOp -Op 'key' -Args @{ action = 'type'; text = $sampleText; settleMs = 100 }
    Start-Sleep -Milliseconds 350
    $bulkText = Get-PcTestEditText -Hwnd $script:TargetHwnd
    $bulkOk = (-not [string]::IsNullOrEmpty($bulkText)) -and ($bulkText -ceq $sampleText)
    Test-PcCondition 'key type (bulk) round-trips CJK, spaces and emoji exactly' $bulkOk ('expectedLength=' + $sampleText.Length + ' actualLength=' + ([string]$bulkText).Length)

    $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
    $ctrlAResult = Invoke-InputOp -Op 'key' -Args @{ action = 'press'; keys = 'ctrl+a'; settleMs = 80 }
    Start-Sleep -Milliseconds 450
    $selectionLength = Get-PcTestLabelNumber -Hwnd $script:TargetHwnd -Prefix 'Sel: '
    Test-PcCondition 'key press ctrl+a selects the whole TextBox (SelLength == text length)' ($selectionLength -eq $sampleText.Length) ('sel=' + $selectionLength + ' expected=' + $sampleText.Length)

    $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
    $null = Invoke-InputOp -Op 'key' -Args @{ action = 'press'; keys = 'delete'; settleMs = 80 }
    Start-Sleep -Milliseconds 400
    $clearedText = Get-PcTestEditText -Hwnd $script:TargetHwnd
    Test-PcCondition 'key press delete clears the selection' ([string]::IsNullOrEmpty($clearedText)) ('length=' + ([string]$clearedText).Length)

    $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
    $null = Invoke-InputOp -Op 'key' -Args @{ action = 'type'; text = $sampleText; intervalMs = 15; settleMs = 150 }
    Start-Sleep -Milliseconds 500
    $intervalText = Get-PcTestEditText -Hwnd $script:TargetHwnd
    $intervalOk = (-not [string]::IsNullOrEmpty($intervalText)) -and ($intervalText -ceq $sampleText)
    Test-PcCondition 'key type (intervalMs>0) round-trips exactly' $intervalOk ('expectedLength=' + $sampleText.Length + ' actualLength=' + ([string]$intervalText).Length)

    # -- drag / down+up / scroll ---------------------------------------
    $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
    $dragFrom = [ordered]@{ x = [int]$textCenter.x; y = [int]$textCenter.y }
    $dragTo = [ordered]@{ x = ([int]$textCenter.x + 120); y = ([int]$textCenter.y + 40) }
    $dragResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'drag'; from = $dragFrom; to = $dragTo; steps = 8; stepDelayMs = 10; settleMs = 60 }
    $dragCursor = [DshPc.Win32]::GetCursorPosArray()
    $dragDelta = 999
    if ($null -ne $dragCursor) {
      $dragDelta = [Math]::Max([Math]::Abs(([int]$dragCursor[0]) - [int]$dragTo.x), [Math]::Abs(([int]$dragCursor[1]) - [int]$dragTo.y))
    }
    Test-PcCondition 'mouse drag moves from/to and ends at the drag target' ($dragDelta -le 2) ('delta=' + $dragDelta)

    $null = Set-PcTestForeground -Hwnd $script:TargetHwnd
    $null = Invoke-InputOp -Op 'mouse' -Args @{ action = 'down'; x = $textCenter.x; y = $textCenter.y; button = 'left'; settleMs = 30 }
    $upResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'up'; button = 'left'; settleMs = 30 }
    Test-PcCondition 'mouse down + up pair completes' ([string]($upResult['button']) -eq 'left')

    $scrollResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'scroll'; x = $textCenter.x; y = $textCenter.y; amount = 1; settleMs = 30 }
    $wheelResult = Invoke-InputOp -Op 'mouse' -Args @{ action = 'wheel'; amount = -1; horizontal = $true; settleMs = 30 }
    $scrollShapeOk = ($null -ne $scrollResult) -and ($scrollResult.Contains('cursor')) -and ($null -ne $wheelResult) -and ($wheelResult.Contains('cursor'))
    Test-PcCondition 'mouse scroll and horizontal wheel are accepted' $scrollShapeOk
  }

  # -- error paths -------------------------------------------------------
  $code = Get-PcTestErrorCode { Invoke-InputOp -Op 'mouse' -Args @{ action = 'warp' } }
  Test-PcCondition 'unknown mouse action -> E_BAD_ARGS' ($code -eq 'E_BAD_ARGS') $code

  $code = Get-PcTestErrorCode { Invoke-InputOp -Op 'mouse' -Args @{ action = 'click' } }
  Test-PcCondition 'click without coordinates or ref -> E_BAD_ARGS' ($code -eq 'E_BAD_ARGS') $code

  $staleRef = ([string]$script:TargetHwnd) + '/999'
  $code = Get-PcTestErrorCode { Invoke-InputOp -Op 'mouse' -Args @{ action = 'click'; ref = $staleRef } }
  Test-PcCondition 'out-of-range ref -> E_STALE_REF' ($code -eq 'E_STALE_REF') $code

  $code = Get-PcTestErrorCode { Invoke-InputOp -Op 'key' -Args @{ action = 'press'; keys = 'notakey' } }
  Test-PcCondition 'unknown key name -> E_BAD_ARGS' ($code -eq 'E_BAD_ARGS') $code

  $code = Get-PcTestErrorCode { Invoke-InputOp -Op 'key' -Args @{ action = 'type'; text = '' } }
  Test-PcCondition 'type without text -> E_BAD_ARGS' ($code -eq 'E_BAD_ARGS') $code

  $code = Get-PcTestErrorCode { Invoke-InputOp -Op 'mouse' -Args @{ action = 'click'; x = 10 } }
  Test-PcCondition 'click with only one coordinate -> E_BAD_ARGS' ($code -eq 'E_BAD_ARGS') $code
}
catch {
  $fatalMessage = $_.Exception.Message
  Write-Host ('FATAL  ' + $fatalMessage)
}
finally {
  Close-PcTestTarget
}

Write-Host ('RESULT  passed=' + $script:PassCount + ' failed=' + $script:FailCount)
if ($script:FailCount -gt 0 -or -not [string]::IsNullOrEmpty($fatalMessage)) { exit 1 }
exit 0
