# dsh-pc-control / input.ps1
# Mouse and keyboard injection module for the resident agent.
# Public entry point: Invoke-InputOp -Op <mouse|key> -Args <hashtable>. See PROTOCOL.md.
#
# Shared rules (same as win32.ps1):
#   1. ASCII only. Windows PowerShell 5.1 parses BOM-less scripts with the active
#      ANSI code page, so a non-ASCII literal would be mangled or break parsing.
#   2. Zero output when dot-sourced. No Write-Output / Write-Host at file scope;
#      every helper only emits through its return value.
#   3. Success returns [ordered]@{}; every failure throws a PcOpException carrying
#      an E_* code so agent.ps1 never reports a raw exception as E_INTERNAL.
#   4. The op argument table is always named $OpArgs in this module. `$Args` is an
#      automatic variable in simple functions and cannot be bound as a hashtable,
#      so the public entry point is an advanced function with [Alias('Args')].
#
# mouse actions: position | move | click | doubleclick | rightclick | middleclick |
#                down | up | drag | scroll | wheel
#   point source  : args.x + args.y, or args.ref (UIA element -> rect center).
#   click series  : position, button down, 20-40 ms, button up; repeat gap 60-120 ms.
#   drag          : from (default: current cursor) to to, interpolated in steps.
#   scroll/wheel  : args.amount cells (default 3), 120 units per cell, horizontal
#                   switches to HWHEEL. Optional point is positioned before the wheel.
# key actions  : type | press | down | up
#   type  : args.text through KEYEVENTF_UNICODE (CJK + emoji work); intervalMs > 0
#           submits one code point at a time with a sleep in between.
#   NOTE  : some fast app-side input paths (for example the Windows 11 Notepad)
#           drop characters when a long KEYEVENTF_UNICODE burst is delivered with
#           intervalMs = 0. Callers typing into an editor should pass intervalMs
#           (about 15-30 ms); this was verified in the real DSH runtime.
#   press : args.keys, e.g. "ctrl+shift+s" or "ctrl+c,ctrl+v"; repeat and
#           intervalMs are honoured.
#   down/up : args.keys may contain several comma separated key names.

Set-StrictMode -Version 2.0

$script:PcInputUiaLoaded = $false
$script:PcInputKeyTable = $null

# region -- argument helpers ----------------------------------------------

function Get-PcInputArg {
  param([hashtable]$OpArgs, [string]$Name, $Default = $null)
  if ($null -eq $OpArgs) { return $Default }
  if (-not $OpArgs.ContainsKey($Name)) { return $Default }
  $value = $OpArgs[$Name]
  if ($null -eq $value) { return $Default }
  if ($value -is [string] -and [string]::IsNullOrEmpty([string]$value)) { return $Default }
  return $value
}

function Test-PcInputArgPresent {
  param([hashtable]$OpArgs, [string]$Name)
  if ($null -eq $OpArgs) { return $false }
  if (-not $OpArgs.ContainsKey($Name)) { return $false }
  $value = $OpArgs[$Name]
  if ($null -eq $value) { return $false }
  if ($value -is [string] -and [string]::IsNullOrWhiteSpace([string]$value)) { return $false }
  return $true
}

function ConvertTo-PcInputInt {
  param($Value, [string]$Name)
  try {
    return [int]$Value
  } catch {
    throw [PcOpException]::new('E_BAD_ARGS', ("argument '{0}' must be an integer" -f $Name), @{ argument = $Name })
  }
}

function Get-PcInputInt {
  param([hashtable]$OpArgs, [string]$Name, [int]$Default = 0)
  $value = Get-PcInputArg -OpArgs $OpArgs -Name $Name -Default $null
  if ($null -eq $value) { return $Default }
  return (ConvertTo-PcInputInt -Value $value -Name $Name)
}

function ConvertTo-PcInputBool {
  param($Value)
  if ($null -eq $Value) { return $false }
  if ($Value -is [bool]) { return [bool]$Value }
  if ($Value -is [string]) {
    $text = $Value.Trim().ToLowerInvariant()
    if ($text -eq 'true' -or $text -eq '1' -or $text -eq 'yes' -or $text -eq 'on') { return $true }
    if ($text -eq 'false' -or $text -eq '0' -or $text -eq 'no' -or $text -eq 'off') { return $false }
    return $false
  }
  return [bool]$Value
}

function Wait-PcInputSettle {
  param([int]$Ms)
  if ($Ms -gt 0) { Start-Sleep -Milliseconds $Ms }
}

# endregion

# region -- coordinate sources --------------------------------------------

function Initialize-PcInputUia {
  if ($script:PcInputUiaLoaded) { return }
  try {
    $null = Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
    $null = Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
  } catch {
    throw [PcOpException]::new('E_INTERNAL', ('UI Automation assemblies are not available: ' + $_.Exception.Message))
  }
  $script:PcInputUiaLoaded = $true
}

function Resolve-PcInputRefPoint {
  # ref = "<hwnd>/<i0>/<i1>/..." (hwnd 0 = desktop root). Walk UIA children by index
  # and return the center of the element bounding rectangle in physical pixels.
  param([string]$Ref, [string]$ExpectName = '')
  if ([string]::IsNullOrWhiteSpace($Ref)) {
    throw [PcOpException]::new('E_STALE_REF', 'ref is empty')
  }
  Initialize-PcInputUia
  $parts = @($Ref.Split('/'))
  if ($parts.Count -lt 1 -or [string]::IsNullOrWhiteSpace([string]$parts[0])) {
    throw [PcOpException]::new('E_STALE_REF', ("cannot parse ref '{0}': the first segment must be a window handle" -f $Ref), @{ ref = $Ref })
  }
  $hwndValue = [long]0
  if (-not [long]::TryParse([string]$parts[0], [ref]$hwndValue) -or $hwndValue -lt 0) {
    throw [PcOpException]::new('E_STALE_REF', ("cannot parse ref '{0}': '{1}' is not a window handle" -f $Ref, $parts[0]), @{ ref = $Ref })
  }
  $element = $null
  if ($hwndValue -eq 0) {
    $element = [System.Windows.Automation.AutomationElement]::RootElement
  } else {
    if (-not [DshPc.Win32]::IsWindowPresent($hwndValue)) {
      throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': window handle {1} no longer exists" -f $Ref, $hwndValue), @{ ref = $Ref; hwnd = [long]$hwndValue })
    }
    try {
      $element = [System.Windows.Automation.AutomationElement]::FromHandle([System.IntPtr]$hwndValue)
    } catch {
      throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': UI Automation cannot attach to window {1}: {2}" -f $Ref, $hwndValue, $_.Exception.Message), @{ ref = $Ref; hwnd = [long]$hwndValue })
    }
  }
  if ($null -eq $element) {
    throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': the root element is not available" -f $Ref), @{ ref = $Ref })
  }
  $scope = [System.Windows.Automation.TreeScope]::Children
  $condition = [System.Windows.Automation.Condition]::TrueCondition
  $segment = 1
  while ($segment -lt $parts.Count) {
    $indexText = [string]$parts[$segment]
    $indexValue = [int](-1)
    if (-not [int]::TryParse($indexText, [ref]$indexValue) -or $indexValue -lt 0) {
      throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': '{1}' is not a valid child index" -f $Ref, $indexText), @{ ref = $Ref; segment = $segment })
    }
    $children = $element.FindAll($scope, $condition)
    if ($indexValue -ge $children.Count) {
      throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': child index {1} is out of range at depth {2} (element has {3} children)" -f $Ref, $indexValue, $segment, $children.Count), @{ ref = $Ref; depth = $segment; index = $indexValue; available = $children.Count })
    }
    $element = $children[$indexValue]
    if ($null -eq $element) {
      throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': child element at depth {1} is gone" -f $Ref, $segment), @{ ref = $Ref; depth = $segment })
    }
    $segment = $segment + 1
  }
  $actualName = ''
  $rect = $null
  try {
    $actualName = [string]$element.Current.Name
    $rect = $element.Current.BoundingRectangle
  } catch {
    throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': the element is no longer readable: {1}" -f $Ref, $_.Exception.Message), @{ ref = $Ref })
  }
  if (-not [string]::IsNullOrEmpty($ExpectName)) {
    if ($actualName -ne $ExpectName) {
      throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': expected element name '{1}' but found '{2}'" -f $Ref, $ExpectName, $actualName), @{ ref = $Ref; expected = $ExpectName; actual = $actualName })
    }
  }
  if ($null -eq $rect -or $rect.IsEmpty -or $rect.Width -le 0 -or $rect.Height -le 0) {
    throw [PcOpException]::new('E_STALE_REF', ("ref '{0}': element '{1}' has an empty bounding rectangle" -f $Ref, $actualName), @{ ref = $Ref; name = $actualName })
  }
  $centerX = [int][Math]::Round($rect.X + ($rect.Width / 2.0), [System.MidpointRounding]::AwayFromZero)
  $centerY = [int][Math]::Round($rect.Y + ($rect.Height / 2.0), [System.MidpointRounding]::AwayFromZero)
  return [ordered]@{ x = $centerX; y = $centerY }
}

function ConvertTo-PcInputPointObject {
  param($Value, [string]$Name)
  if ($null -eq $Value) { return $null }
  if ($Value -is [System.Collections.IDictionary]) {
    if (-not ($Value.Contains('x') -and $Value.Contains('y'))) {
      throw [PcOpException]::new('E_BAD_ARGS', ("{0} must be an object with numeric x and y" -f $Name), @{ argument = $Name })
    }
    return [ordered]@{
      x = (ConvertTo-PcInputInt -Value $Value['x'] -Name ($Name + '.x'))
      y = (ConvertTo-PcInputInt -Value $Value['y'] -Name ($Name + '.y'))
    }
  }
  if ($Value -is [System.Array] -and $Value.Count -ge 2) {
    return [ordered]@{
      x = (ConvertTo-PcInputInt -Value $Value[0] -Name ($Name + '[0]'))
      y = (ConvertTo-PcInputInt -Value $Value[1] -Name ($Name + '[1]'))
    }
  }
  throw [PcOpException]::new('E_BAD_ARGS', ("{0} must be an object with numeric x and y" -f $Name), @{ argument = $Name })
}

function Resolve-PcInputPoint {
  param([hashtable]$OpArgs, [switch]$Required, [string]$Label = 'target')
  if (Test-PcInputArgPresent -OpArgs $OpArgs -Name 'ref') {
    $refText = [string]$OpArgs['ref']
    $expectName = ''
    if (Test-PcInputArgPresent -OpArgs $OpArgs -Name 'expectName') { $expectName = [string]$OpArgs['expectName'] }
    return (Resolve-PcInputRefPoint -Ref $refText -ExpectName $expectName)
  }
  $hasX = Test-PcInputArgPresent -OpArgs $OpArgs -Name 'x'
  $hasY = Test-PcInputArgPresent -OpArgs $OpArgs -Name 'y'
  if ($hasX -and $hasY) {
    return [ordered]@{
      x = (ConvertTo-PcInputInt -Value $OpArgs['x'] -Name 'x')
      y = (ConvertTo-PcInputInt -Value $OpArgs['y'] -Name 'y')
    }
  }
  if ($hasX -or $hasY) {
    throw [PcOpException]::new('E_BAD_ARGS', ("{0}: x and y must be provided together" -f $Label))
  }
  if ($Required) {
    throw [PcOpException]::new('E_BAD_ARGS', ("{0} needs x/y coordinates or a ref" -f $Label))
  }
  return $null
}

# endregion

# region -- mouse primitives ----------------------------------------------

function Wait-PcInputCursorAt {
  param([int]$X, [int]$Y, [int]$Tries = 5)
  $attempt = 0
  while ($attempt -lt $Tries) {
    $position = [DshPc.Win32]::GetCursorPosArray()
    if ($null -ne $position) {
      $deltaX = [Math]::Abs(([int]$position[0]) - $X)
      $deltaY = [Math]::Abs(([int]$position[1]) - $Y)
      if ($deltaX -le 2 -and $deltaY -le 2) { return $true }
    }
    Start-Sleep -Milliseconds 10
    $attempt = $attempt + 1
  }
  return $false
}

function Wait-PcInputCursorExact {
  param([int]$X, [int]$Y, [int]$Tries = 5)
  $attempt = 0
  while ($attempt -lt $Tries) {
    $position = [DshPc.Win32]::GetCursorPosArray()
    if ($null -ne $position) {
      if ((([int]$position[0]) -eq $X) -and (([int]$position[1]) -eq $Y)) { return $true }
    }
    Start-Sleep -Milliseconds 10
    $attempt = $attempt + 1
  }
  return $false
}

function Set-PcInputCursor {
  # SendInput absolute positioning plus verification. If the injected move is not
  # exact, SetCursorPos corrects it; if the system ignores the injected move
  # (UIPI / restricted desktop), SetCursorPos is tried as a full fallback.
  param([int]$X, [int]$Y, [string]$Context = 'move')
  $accepted = [bool][DshPc.Win32]::SendMouseAbsolute($X, $Y, [uint32]0, 0)
  if (Wait-PcInputCursorExact -X $X -Y $Y) { return $true }
  $null = [DshPc.Win32]::MoveCursor($X, $Y)
  if (Wait-PcInputCursorExact -X $X -Y $Y) { return $true }
  if (Wait-PcInputCursorAt -X $X -Y $Y) { return $true }
  if (-not $accepted) {
    throw [PcOpException]::new('E_INTERNAL', ("the cursor could not be moved to {0},{1} for {2}: SendInput was rejected and SetCursorPos failed" -f $X, $Y, $Context), @{ x = $X; y = $Y })
  }
  $position = [DshPc.Win32]::GetCursorPosArray()
  $actualX = -1
  $actualY = -1
  if ($null -ne $position) {
    $actualX = [int]$position[0]
    $actualY = [int]$position[1]
  }
  throw [PcOpException]::new('E_INTERNAL', ("the cursor stopped at {0},{1} instead of {2},{3} for {4}" -f $actualX, $actualY, $X, $Y, $Context), @{ x = $X; y = $Y; actualX = $actualX; actualY = $actualY })
}

function Get-PcInputButton {
  param([hashtable]$OpArgs, [string]$Default = 'left')
  $button = [string](Get-PcInputArg -OpArgs $OpArgs -Name 'button' -Default $Default)
  $button = $button.Trim().ToLowerInvariant()
  if ($button -eq 'left' -or $button -eq 'primary') { return 'left' }
  if ($button -eq 'right' -or $button -eq 'secondary') { return 'right' }
  if ($button -eq 'middle') { return 'middle' }
  throw [PcOpException]::new('E_BAD_ARGS', ("invalid mouse button '{0}' (expected left, right or middle)" -f $button), @{ button = $button })
}

function Invoke-PcInputClickSeries {
  param([hashtable]$OpArgs, [string]$Button, [int]$Clicks, [int]$SettleMs, [string]$ActionName = 'click')
  if ($Clicks -lt 1 -or $Clicks -gt 20) {
    throw [PcOpException]::new('E_BAD_ARGS', ("clicks must be between 1 and 20, got {0}" -f $Clicks), @{ clicks = $Clicks })
  }
  $point = Resolve-PcInputPoint -OpArgs $OpArgs -Required -Label ($Button + ' click')
  $null = Set-PcInputCursor -X ([int]$point.x) -Y ([int]$point.y) -Context ($Button + ' click')
  Start-Sleep -Milliseconds (Get-Random -Minimum 10 -Maximum 26)
  $index = 0
  while ($index -lt $Clicks) {
    if ($index -gt 0) {
      Start-Sleep -Milliseconds (Get-Random -Minimum 60 -Maximum 121)
    }
    if (-not ([DshPc.Win32]::SendMouseButton($Button, $true))) {
      throw [PcOpException]::new('E_INTERNAL', ("SendInput rejected the {0} button down" -f $Button), @{ button = $Button })
    }
    Start-Sleep -Milliseconds (Get-Random -Minimum 20 -Maximum 41)
    if (-not ([DshPc.Win32]::SendMouseButton($Button, $false))) {
      throw [PcOpException]::new('E_INTERNAL', ("SendInput rejected the {0} button up" -f $Button), @{ button = $Button })
    }
    $index = $index + 1
  }
  Wait-PcInputSettle -Ms $SettleMs
  return [ordered]@{
    action = $ActionName
    cursor = (Get-PcCursorPosition)
    acted  = [ordered]@{ x = [int]$point.x; y = [int]$point.y }
    button = $Button
    clicks = [int]$Clicks
  }
}

function Invoke-PcInputDrag {
  param([hashtable]$OpArgs, [string]$Button, [int]$SettleMs)
  $toPoint = ConvertTo-PcInputPointObject -Value (Get-PcInputArg -OpArgs $OpArgs -Name 'to' -Default $null) -Name 'to'
  if ($null -eq $toPoint) {
    $toPoint = Resolve-PcInputPoint -OpArgs $OpArgs -Required -Label 'drag target'
  }
  $fromValue = Get-PcInputArg -OpArgs $OpArgs -Name 'from' -Default $null
  if ($null -ne $fromValue) {
    $fromPoint = ConvertTo-PcInputPointObject -Value $fromValue -Name 'from'
  } else {
    $fromPoint = Get-PcCursorPosition
  }
  $steps = Get-PcInputInt -OpArgs $OpArgs -Name 'steps' -Default 12
  if ($steps -lt 1 -or $steps -gt 200) {
    throw [PcOpException]::new('E_BAD_ARGS', ("steps must be between 1 and 200, got {0}" -f $steps), @{ steps = $steps })
  }
  $durationMs = Get-PcInputInt -OpArgs $OpArgs -Name 'durationMs' -Default 0
  if ($durationMs -lt 0 -or $durationMs -gt 60000) {
    throw [PcOpException]::new('E_BAD_ARGS', ("durationMs must be between 0 and 60000, got {0}" -f $durationMs), @{ durationMs = $durationMs })
  }
  $stepDelayMs = Get-PcInputInt -OpArgs $OpArgs -Name 'stepDelayMs' -Default -1
  if ($stepDelayMs -gt 5000) {
    throw [PcOpException]::new('E_BAD_ARGS', ("stepDelayMs must be at most 5000, got {0}" -f $stepDelayMs), @{ stepDelayMs = $stepDelayMs })
  }
  if ($durationMs -gt 0) {
    $perStep = [Math]::Floor([double]$durationMs / [double]$steps)
    $stepDelayMs = [int][Math]::Max(1.0, $perStep)
  }
  $null = Set-PcInputCursor -X ([int]$fromPoint.x) -Y ([int]$fromPoint.y) -Context 'drag start'
  Start-Sleep -Milliseconds 40
  if (-not ([DshPc.Win32]::SendMouseButton($Button, $true))) {
    throw [PcOpException]::new('E_INTERNAL', ("SendInput rejected the {0} button down for drag" -f $Button), @{ button = $Button })
  }
  $releaseOk = $true
  $index = 1
  try {
    while ($index -le $steps) {
      $ratio = [double]$index / [double]$steps
      $currentX = [int][Math]::Round(([double]$fromPoint.x) + (([double]$toPoint.x - [double]$fromPoint.x) * $ratio))
      $currentY = [int][Math]::Round(([double]$fromPoint.y) + (([double]$toPoint.y - [double]$fromPoint.y) * $ratio))
      $null = Set-PcInputCursor -X $currentX -Y $currentY -Context 'drag'
      if ($stepDelayMs -ge 0) {
        if ($stepDelayMs -gt 0) { Start-Sleep -Milliseconds $stepDelayMs }
      } else {
        Start-Sleep -Milliseconds (Get-Random -Minimum 8 -Maximum 16)
      }
      $index = $index + 1
    }
  } finally {
    $releaseOk = [bool][DshPc.Win32]::SendMouseButton($Button, $false)
  }
  if (-not $releaseOk) {
    throw [PcOpException]::new('E_INTERNAL', ("SendInput rejected the {0} button up after drag" -f $Button), @{ button = $Button })
  }
  Wait-PcInputSettle -Ms $SettleMs
  return [ordered]@{
    action = 'drag'
    cursor = (Get-PcCursorPosition)
    from   = [ordered]@{ x = [int]$fromPoint.x; y = [int]$fromPoint.y }
    acted  = [ordered]@{ x = [int]$toPoint.x; y = [int]$toPoint.y }
    button = $Button
  }
}

function Invoke-PcInputScroll {
  param([hashtable]$OpArgs, [bool]$Horizontal, [int]$SettleMs, [string]$ActionName = 'scroll')
  $amount = Get-PcInputInt -OpArgs $OpArgs -Name 'amount' -Default 3
  if ($amount -lt -1000 -or $amount -gt 1000) {
    throw [PcOpException]::new('E_BAD_ARGS', ("amount must be between -1000 and 1000, got {0}" -f $amount), @{ amount = $amount })
  }
  $delta = $amount * 120
  $point = Resolve-PcInputPoint -OpArgs $OpArgs -Label 'scroll'
  if ($null -ne $point) {
    $null = Set-PcInputCursor -X ([int]$point.x) -Y ([int]$point.y) -Context 'scroll'
    Start-Sleep -Milliseconds 30
  }
  if (-not ([DshPc.Win32]::SendWheel([int]$delta, $Horizontal))) {
    throw [PcOpException]::new('E_INTERNAL', ('SendInput rejected the wheel event (delta ' + $delta + ', horizontal ' + $Horizontal + ')'), @{ delta = [int]$delta; horizontal = [bool]$Horizontal })
  }
  Wait-PcInputSettle -Ms $SettleMs
  $result = [ordered]@{
    action     = $ActionName
    cursor     = (Get-PcCursorPosition)
    amount     = [int]$amount
    horizontal = [bool]$Horizontal
  }
  if ($null -ne $point) {
    $result['acted'] = [ordered]@{ x = [int]$point.x; y = [int]$point.y }
  }
  return $result
}

function Invoke-PcInputButtonState {
  param([hashtable]$OpArgs, [bool]$Down, [int]$SettleMs)
  $button = Get-PcInputButton -OpArgs $OpArgs -Default 'left'
  $point = Resolve-PcInputPoint -OpArgs $OpArgs -Label 'mouse button'
  if ($null -ne $point) {
    $null = Set-PcInputCursor -X ([int]$point.x) -Y ([int]$point.y) -Context 'mouse button'
    Start-Sleep -Milliseconds 20
  }
  $verb = 'up'
  if ($Down) { $verb = 'down' }
  if (-not ([DshPc.Win32]::SendMouseButton($button, $Down))) {
    throw [PcOpException]::new('E_INTERNAL', ("SendInput rejected the {0} button {1}" -f $button, $verb), @{ button = $button })
  }
  Wait-PcInputSettle -Ms $SettleMs
  $actionName = 'up'
  if ($Down) { $actionName = 'down' }
  $result = [ordered]@{
    action = $actionName
    cursor = (Get-PcCursorPosition)
    button = $button
  }
  if ($null -ne $point) {
    $result['acted'] = [ordered]@{ x = [int]$point.x; y = [int]$point.y }
  }
  return $result
}

function Invoke-PcInputMouse {
  param([hashtable]$OpArgs)
  $action = [string](Get-PcInputArg -OpArgs $OpArgs -Name 'action' -Default '')
  $action = $action.Trim().ToLowerInvariant()
  $settleMs = Get-PcInputInt -OpArgs $OpArgs -Name 'settleMs' -Default 0
  if ($settleMs -lt 0 -or $settleMs -gt 60000) {
    throw [PcOpException]::new('E_BAD_ARGS', ("settleMs must be between 0 and 60000, got {0}" -f $settleMs), @{ settleMs = $settleMs })
  }
  switch ($action) {
    'position' {
      Wait-PcInputSettle -Ms $settleMs
      return [ordered]@{
        action = 'position'
        cursor = (Get-PcCursorPosition)
      }
    }
    'move' {
      $point = Resolve-PcInputPoint -OpArgs $OpArgs -Required -Label 'move'
      $null = Set-PcInputCursor -X ([int]$point.x) -Y ([int]$point.y) -Context 'move'
      Wait-PcInputSettle -Ms $settleMs
      return [ordered]@{
        action = 'move'
        cursor = (Get-PcCursorPosition)
        acted  = [ordered]@{ x = [int]$point.x; y = [int]$point.y }
      }
    }
    'click' {
      $button = Get-PcInputButton -OpArgs $OpArgs -Default 'left'
      $clicks = Get-PcInputInt -OpArgs $OpArgs -Name 'clicks' -Default 1
      return (Invoke-PcInputClickSeries -OpArgs $OpArgs -Button $button -Clicks $clicks -SettleMs $settleMs -ActionName 'click')
    }
    'doubleclick' {
      $button = Get-PcInputButton -OpArgs $OpArgs -Default 'left'
      return (Invoke-PcInputClickSeries -OpArgs $OpArgs -Button $button -Clicks 2 -SettleMs $settleMs -ActionName 'doubleclick')
    }
    'rightclick' {
      $clicks = Get-PcInputInt -OpArgs $OpArgs -Name 'clicks' -Default 1
      return (Invoke-PcInputClickSeries -OpArgs $OpArgs -Button 'right' -Clicks $clicks -SettleMs $settleMs -ActionName 'rightclick')
    }
    'middleclick' {
      $clicks = Get-PcInputInt -OpArgs $OpArgs -Name 'clicks' -Default 1
      return (Invoke-PcInputClickSeries -OpArgs $OpArgs -Button 'middle' -Clicks $clicks -SettleMs $settleMs -ActionName 'middleclick')
    }
    'down' { return (Invoke-PcInputButtonState -OpArgs $OpArgs -Down $true -SettleMs $settleMs) }
    'up' { return (Invoke-PcInputButtonState -OpArgs $OpArgs -Down $false -SettleMs $settleMs) }
    'drag' {
      $button = Get-PcInputButton -OpArgs $OpArgs -Default 'left'
      return (Invoke-PcInputDrag -OpArgs $OpArgs -Button $button -SettleMs $settleMs)
    }
    'scroll' {
      $horizontal = ConvertTo-PcInputBool -Value (Get-PcInputArg -OpArgs $OpArgs -Name 'horizontal' -Default $false)
      return (Invoke-PcInputScroll -OpArgs $OpArgs -Horizontal $horizontal -SettleMs $settleMs -ActionName 'scroll')
    }
    'wheel' {
      $horizontal = ConvertTo-PcInputBool -Value (Get-PcInputArg -OpArgs $OpArgs -Name 'horizontal' -Default $false)
      return (Invoke-PcInputScroll -OpArgs $OpArgs -Horizontal $horizontal -SettleMs $settleMs -ActionName 'wheel')
    }
    default {
      throw [PcOpException]::new('E_BAD_ARGS', ("unsupported mouse action '{0}' (expected position, move, click, doubleclick, rightclick, middleclick, down, up, drag, scroll or wheel)" -f $action))
    }
  }
}

# endregion

# region -- keyboard primitives -------------------------------------------

function Get-PcInputKeyTable {
  if ($null -ne $script:PcInputKeyTable) { return $script:PcInputKeyTable }
  $table = @{}
  $letterIndex = 0
  while ($letterIndex -lt 26) {
    $letter = [string][char]([int][char]'a' + $letterIndex)
    $table[$letter] = @{ vk = [int](0x41 + $letterIndex); extended = $false; modifier = $false }
    $letterIndex = $letterIndex + 1
  }
  $digitIndex = 0
  while ($digitIndex -le 9) {
    $table[([string]$digitIndex)] = @{ vk = [int](0x30 + $digitIndex); extended = $false; modifier = $false }
    $digitIndex = $digitIndex + 1
  }
  $functionIndex = 1
  while ($functionIndex -le 24) {
    $table[('f' + $functionIndex)] = @{ vk = [int](0x6F + $functionIndex); extended = $false; modifier = $false }
    $functionIndex = $functionIndex + 1
  }
  $numpadIndex = 0
  while ($numpadIndex -le 9) {
    $table[('numpad' + $numpadIndex)] = @{ vk = [int](0x60 + $numpadIndex); extended = $false; modifier = $false }
    $numpadIndex = $numpadIndex + 1
  }
  # Name, virtual-key code, has KEYEVENTF_EXTENDEDKEY, is a modifier key.
  $specs = @(
    @('enter', 0x0D, $false, $false),
    @('return', 0x0D, $false, $false),
    @('tab', 0x09, $false, $false),
    @('esc', 0x1B, $false, $false),
    @('escape', 0x1B, $false, $false),
    @('space', 0x20, $false, $false),
    @('backspace', 0x08, $false, $false),
    @('back', 0x08, $false, $false),
    @('delete', 0x2E, $true, $false),
    @('del', 0x2E, $true, $false),
    @('insert', 0x2D, $true, $false),
    @('ins', 0x2D, $true, $false),
    @('home', 0x24, $true, $false),
    @('end', 0x23, $true, $false),
    @('pageup', 0x21, $true, $false),
    @('pgup', 0x21, $true, $false),
    @('prior', 0x21, $true, $false),
    @('pagedown', 0x22, $true, $false),
    @('pgdn', 0x22, $true, $false),
    @('next', 0x22, $true, $false),
    @('up', 0x26, $true, $false),
    @('arrowup', 0x26, $true, $false),
    @('down', 0x28, $true, $false),
    @('arrowdown', 0x28, $true, $false),
    @('left', 0x25, $true, $false),
    @('arrowleft', 0x25, $true, $false),
    @('right', 0x27, $true, $false),
    @('arrowright', 0x27, $true, $false),
    @('shift', 0x10, $false, $true),
    @('ctrl', 0x11, $false, $true),
    @('control', 0x11, $false, $true),
    @('alt', 0x12, $false, $true),
    @('menu', 0x12, $false, $true),
    @('win', 0x5B, $true, $true),
    @('cmd', 0x5B, $true, $true),
    @('command', 0x5B, $true, $true),
    @('lwin', 0x5B, $true, $true),
    @('leftwin', 0x5B, $true, $true),
    @('rwin', 0x5C, $true, $true),
    @('rightwin', 0x5C, $true, $true),
    @('capslock', 0x14, $false, $false),
    @('printscreen', 0x2C, $true, $false),
    @('printscr', 0x2C, $true, $false),
    @('prtsc', 0x2C, $true, $false),
    @('snapshot', 0x2C, $true, $false),
    @('apps', 0x5D, $true, $false),
    @('lctrl', 0xA2, $false, $true),
    @('leftctrl', 0xA2, $false, $true),
    @('rctrl', 0xA3, $true, $true),
    @('rightctrl', 0xA3, $true, $true),
    @('lshift', 0xA0, $false, $true),
    @('leftshift', 0xA0, $false, $true),
    @('rshift', 0xA1, $false, $true),
    @('rightshift', 0xA1, $false, $true),
    @('lalt', 0xA4, $false, $true),
    @('leftalt', 0xA4, $false, $true),
    @('ralt', 0xA5, $true, $true),
    @('rightalt', 0xA5, $true, $true),
    @('numpadmultiply', 0x6A, $false, $false),
    @('numpadadd', 0x6B, $false, $false),
    @('numpadsubtract', 0x6D, $false, $false),
    @('numpaddecimal', 0x6E, $false, $false),
    @('numpaddivide', 0x6F, $true, $false),
    @('numpadenter', 0x0D, $true, $false),
    @('numlock', 0x90, $false, $false),
    @('scrolllock', 0x91, $false, $false),
    @('pause', 0x13, $false, $false)
  )
  foreach ($spec in $specs) {
    $table[([string]$spec[0])] = @{
      vk       = [int]$spec[1]
      extended = [bool]$spec[2]
      modifier = [bool]$spec[3]
    }
  }
  $script:PcInputKeyTable = $table
  return $script:PcInputKeyTable
}

function Resolve-PcInputKey {
  param([string]$Name)
  if ([string]::IsNullOrWhiteSpace($Name)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'key name is empty')
  }
  $keyName = $Name.Trim().ToLowerInvariant()
  $table = Get-PcInputKeyTable
  $entry = $table[$keyName]
  if ($null -eq $entry) {
    throw [PcOpException]::new('E_BAD_ARGS', ("unknown key name '{0}'" -f $Name), @{ key = $Name })
  }
  return $entry
}

function Send-PcInputVirtualKey {
  param([int]$Vk, [bool]$Up, [bool]$Extended)
  if (-not ([DshPc.Win32]::SendVirtualKey([uint16]$Vk, $Up, $Extended))) {
    throw [PcOpException]::new('E_INTERNAL', ("SendInput rejected virtual key 0x{0:X2}" -f $Vk), @{ vk = $Vk; up = [bool]$Up })
  }
}

function Get-PcInputKeyNames {
  param([string]$Keys)
  $names = @()
  if (-not [string]::IsNullOrWhiteSpace($Keys)) {
    foreach ($chunk in $Keys.Split(',')) {
      $name = $chunk.Trim()
      if ($name.Length -gt 0) { $names += $name }
    }
  }
  return @($names)
}

function Invoke-PcInputCombo {
  param([string]$Combo)
  $trimmed = $Combo.Trim()
  if ($trimmed.Length -eq 0) {
    throw [PcOpException]::new('E_BAD_ARGS', 'key combo is empty')
  }
  $entries = @()
  foreach ($token in $trimmed.Split('+')) {
    $tokenName = $token.Trim()
    if ($tokenName.Length -eq 0) { continue }
    $entries += (Resolve-PcInputKey -Name $tokenName)
  }
  if ($entries.Count -eq 0) {
    throw [PcOpException]::new('E_BAD_ARGS', ("key combo '{0}' does not contain any key name" -f $trimmed), @{ combo = $trimmed })
  }
  $modifiers = @()
  $mainKey = $null
  foreach ($entry in $entries) {
    if ([bool]$entry.modifier) {
      $modifiers += $entry
    } else {
      if ($null -ne $mainKey) {
        throw [PcOpException]::new('E_BAD_ARGS', ("key combo '{0}' has more than one non-modifier key" -f $trimmed), @{ combo = $trimmed })
      }
      $mainKey = $entry
    }
  }
  foreach ($modifier in $modifiers) {
    Send-PcInputVirtualKey -Vk ([int]$modifier.vk) -Up $false -Extended ([bool]$modifier.extended)
    Start-Sleep -Milliseconds 10
  }
  if ($null -ne $mainKey) {
    Send-PcInputVirtualKey -Vk ([int]$mainKey.vk) -Up $false -Extended ([bool]$mainKey.extended)
    Start-Sleep -Milliseconds 10
    Send-PcInputVirtualKey -Vk ([int]$mainKey.vk) -Up $true -Extended ([bool]$mainKey.extended)
    Start-Sleep -Milliseconds 5
  }
  $index = $modifiers.Count - 1
  while ($index -ge 0) {
    Send-PcInputVirtualKey -Vk ([int]$modifiers[$index].vk) -Up $true -Extended ([bool]$modifiers[$index].extended)
    if ($index -gt 0) { Start-Sleep -Milliseconds 10 }
    $index = $index - 1
  }
  return $trimmed
}

function Invoke-PcInputType {
  param([hashtable]$OpArgs, [int]$SettleMs)
  $text = [string](Get-PcInputArg -OpArgs $OpArgs -Name 'text' -Default '')
  if ($text.Length -eq 0) {
    throw [PcOpException]::new('E_BAD_ARGS', "key type requires a non-empty 'text'")
  }
  $intervalMs = Get-PcInputInt -OpArgs $OpArgs -Name 'intervalMs' -Default 0
  if ($intervalMs -lt 0 -or $intervalMs -gt 60000) {
    throw [PcOpException]::new('E_BAD_ARGS', ("intervalMs must be between 0 and 60000, got {0}" -f $intervalMs), @{ intervalMs = $intervalMs })
  }
  $sent = 0
  if ($intervalMs -le 0) {
    $sent = [int][DshPc.Win32]::SendUnicodeText($text)
  } else {
    $offset = 0
    while ($offset -lt $text.Length) {
      $length = 1
      if ([char]::IsHighSurrogate($text[$offset]) -and (($offset + 1) -lt $text.Length) -and [char]::IsLowSurrogate($text[$offset + 1])) {
        $length = 2
      }
      $chunk = $text.Substring($offset, $length)
      if ($chunk -ne "`r") {
        $sent = $sent + [int][DshPc.Win32]::SendUnicodeText($chunk)
      }
      $offset = $offset + $length
      if ($offset -lt $text.Length) {
        Start-Sleep -Milliseconds $intervalMs
      }
    }
  }
  if ($sent -le 0) {
    throw [PcOpException]::new('E_INTERNAL', 'SendInput rejected every character of the text', @{ length = [int]$text.Length })
  }
  Wait-PcInputSettle -Ms $SettleMs
  return [ordered]@{
    action = 'type'
    units  = [int]$text.Length
  }
}

function Invoke-PcInputPress {
  param([hashtable]$OpArgs, [int]$SettleMs)
  $keysText = [string](Get-PcInputArg -OpArgs $OpArgs -Name 'keys' -Default '')
  $combos = @(Get-PcInputKeyNames -Keys $keysText)
  if ($combos.Count -eq 0) {
    throw [PcOpException]::new('E_BAD_ARGS', "key press requires 'keys' such as 'ctrl+a' or 'ctrl+c,ctrl+v'")
  }
  $repeat = Get-PcInputInt -OpArgs $OpArgs -Name 'repeat' -Default 1
  if ($repeat -lt 1 -or $repeat -gt 100) {
    throw [PcOpException]::new('E_BAD_ARGS', ("repeat must be between 1 and 100, got {0}" -f $repeat), @{ repeat = $repeat })
  }
  $intervalMs = Get-PcInputInt -OpArgs $OpArgs -Name 'intervalMs' -Default 0
  if ($intervalMs -lt 0 -or $intervalMs -gt 60000) {
    throw [PcOpException]::new('E_BAD_ARGS', ("intervalMs must be between 0 and 60000, got {0}" -f $intervalMs), @{ intervalMs = $intervalMs })
  }
  $executed = @()
  $round = 0
  while ($round -lt $repeat) {
    foreach ($combo in $combos) {
      $executed += (Invoke-PcInputCombo -Combo $combo)
      if ($intervalMs -gt 0) { Start-Sleep -Milliseconds $intervalMs }
    }
    $round = $round + 1
  }
  Wait-PcInputSettle -Ms $SettleMs
  return [ordered]@{
    action = 'press'
    units  = [int]$executed.Count
    combos = @($combos)
  }
}

function Invoke-PcInputKeyHold {
  param([hashtable]$OpArgs, [bool]$Release, [int]$SettleMs)
  $keysText = [string](Get-PcInputArg -OpArgs $OpArgs -Name 'keys' -Default '')
  $names = @(Get-PcInputKeyNames -Keys $keysText)
  $actionName = 'down'
  if ($Release) { $actionName = 'up' }
  if ($names.Count -eq 0) {
    throw [PcOpException]::new('E_BAD_ARGS', ("key {0} requires at least one key name in 'keys'" -f $actionName))
  }
  $resolved = @()
  foreach ($name in $names) {
    $resolved += (Resolve-PcInputKey -Name $name)
  }
  if ($Release) {
    $index = $resolved.Count - 1
    while ($index -ge 0) {
      Send-PcInputVirtualKey -Vk ([int]$resolved[$index].vk) -Up $true -Extended ([bool]$resolved[$index].extended)
      $index = $index - 1
    }
  } else {
    foreach ($entry in $resolved) {
      Send-PcInputVirtualKey -Vk ([int]$entry.vk) -Up $false -Extended ([bool]$entry.extended)
    }
  }
  Wait-PcInputSettle -Ms $SettleMs
  return [ordered]@{
    action = $actionName
    units  = [int]$names.Count
    combos = @($names)
  }
}

function Invoke-PcInputKey {
  param([hashtable]$OpArgs)
  $action = [string](Get-PcInputArg -OpArgs $OpArgs -Name 'action' -Default '')
  $action = $action.Trim().ToLowerInvariant()
  $settleMs = Get-PcInputInt -OpArgs $OpArgs -Name 'settleMs' -Default 0
  if ($settleMs -lt 0 -or $settleMs -gt 60000) {
    throw [PcOpException]::new('E_BAD_ARGS', ("settleMs must be between 0 and 60000, got {0}" -f $settleMs), @{ settleMs = $settleMs })
  }
  switch ($action) {
    'type' { return (Invoke-PcInputType -OpArgs $OpArgs -SettleMs $settleMs) }
    'press' { return (Invoke-PcInputPress -OpArgs $OpArgs -SettleMs $settleMs) }
    'down' { return (Invoke-PcInputKeyHold -OpArgs $OpArgs -Release $false -SettleMs $settleMs) }
    'up' { return (Invoke-PcInputKeyHold -OpArgs $OpArgs -Release $true -SettleMs $settleMs) }
    default {
      throw [PcOpException]::new('E_BAD_ARGS', ("unsupported key action '{0}' (expected type, press, down or up)" -f $action))
    }
  }
}

# endregion

# region -- entry point ---------------------------------------------------

function Invoke-InputOp {
  [CmdletBinding()]
  param(
    [string]$Op,
    [Alias('Args')][hashtable]$OpArgs
  )
  if ($null -eq $OpArgs) { $OpArgs = @{} }
  $operation = [string]$Op
  if ([string]::IsNullOrWhiteSpace($operation)) {
    throw [PcOpException]::new('E_UNKNOWN_OP', 'the input op name is empty')
  }
  $operation = $operation.ToLowerInvariant()
  switch ($operation) {
    'mouse' { return (Invoke-PcInputMouse -OpArgs $OpArgs) }
    'key' { return (Invoke-PcInputKey -OpArgs $OpArgs) }
    default {
      throw [PcOpException]::new('E_UNKNOWN_OP', ("unknown input op '{0}'" -f $operation))
    }
  }
}

# endregion
