# dsh-pc-control / core.ps1
# Core module for the resident agent: observe / screenshot / clipboard / window.
# Public entry point: Invoke-CoreOp -Op <name> -Args <hashtable>. See PROTOCOL.md.
#
# Shared rules (same as win32.ps1):
#   1. ASCII only. Windows PowerShell 5.1 parses BOM-less scripts with the active
#      ANSI code page, so a non-ASCII literal would be mangled or break parsing.
#   2. Zero output when dot-sourced. No Write-Output / Write-Host anywhere at file
#      scope; every helper only emits through its return value.
#   3. Success returns [ordered]@{}; every failure throws a PcOpException carrying
#      an E_* code, so agent.ps1 never reports a raw exception as E_INTERNAL.

Set-StrictMode -Version 2.0

# region -- argument and filesystem helpers --------------------------------

function Get-PcCoreArgInt {
  [CmdletBinding()]
  param(
    [hashtable]$Args,
    [string]$Name,
    $Default = $null,
    [switch]$Required
  )
  $value = Get-PcArg -Args $Args -Name $Name -Default $null
  if ($null -eq $value) {
    if ($Required) {
      throw [PcOpException]::new('E_BAD_ARGS', ("missing required argument '{0}'" -f $Name))
    }
    return $Default
  }
  try {
    return [int]$value
  } catch {
    throw [PcOpException]::new('E_BAD_ARGS', ("argument '{0}' must be an integer" -f $Name))
  }
}

function Test-PcCoreHasWindowArg {
  [CmdletBinding()]
  param([hashtable]$Args)
  if ($null -eq $Args) { return $false }
  if ($Args.ContainsKey('hwnd') -and $null -ne $Args['hwnd']) { return $true }
  if ($Args.ContainsKey('title') -and -not [string]::IsNullOrWhiteSpace([string]$Args['title'])) { return $true }
  if ($Args.ContainsKey('pid') -and $null -ne $Args['pid']) { return $true }
  return $false
}

function New-PcCoreDirectory {
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) { return }
  if (Test-Path -LiteralPath $Path) { return }
  $null = New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop
}

function Get-PcCoreTimestamp {
  return (Get-Date).ToString('yyyyMMdd-HHmmss-fff', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-PcCoreScreenshotPath {
  [CmdletBinding()]
  param([hashtable]$Args, [string]$Format)
  $requested = [string](Get-PcArg -Args $Args -Name 'path' -Default '')
  try {
    if ([string]::IsNullOrWhiteSpace($requested)) {
      $directory = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'dsh-pc-control'
      New-PcCoreDirectory -Path $directory
      $fileName = 'shot-' + (Get-PcCoreTimestamp) + '.' + $Format
      return (Join-Path -Path $directory -ChildPath $fileName)
    }
    $full = $requested
    if (-not [System.IO.Path]::IsPathRooted($requested)) {
      $full = Join-Path -Path (Get-Location).Path -ChildPath $requested
    }
    $parent = [System.IO.Path]::GetDirectoryName($full)
    if (-not [string]::IsNullOrWhiteSpace($parent)) {
      New-PcCoreDirectory -Path $parent
    }
    return $full
  } catch {
    if ($_.Exception -is [PcOpException]) { throw }
    throw [PcOpException]::new('E_BAD_ARGS', ('cannot prepare the screenshot path: ' + $_.Exception.Message), @{ path = $requested })
  }
}

# endregion

# region -- window helpers ------------------------------------------------

function Get-PcCoreOrderedWindows {
  # Visible windows in z order with the foreground window moved to the front.
  param([int]$Limit = 0)
  $all = @()
  foreach ($window in (Get-PcWindows)) { $all += $window }
  $foregroundHwnd = [long][DshPc.Win32]::GetForegroundHwnd()
  $ordered = @()
  if ($foregroundHwnd -ne 0) {
    foreach ($window in $all) {
      if ([long]$window.hwnd -eq $foregroundHwnd) { $ordered += $window }
    }
  }
  foreach ($window in $all) {
    if ([long]$window.hwnd -ne $foregroundHwnd) { $ordered += $window }
  }
  if ($Limit -gt 0 -and $ordered.Count -gt $Limit) {
    $ordered = @($ordered[0..($Limit - 1)])
  }
  return @($ordered)
}

function Get-PcCoreWindowSnapshot {
  param([long]$Hwnd, [string]$Context = 'window')
  $window = Get-PcWindowInfo -Hwnd $Hwnd
  if ($null -eq $window) {
    throw [PcOpException]::new('E_NO_WINDOW', ("{0}: window handle {1} does not exist" -f $Context, $Hwnd), @{ hwnd = [long]$Hwnd })
  }
  return $window
}

function Find-PcCoreWindowLoose {
  # Best-effort window lookup used by the wait loop: a missing window is $null,
  # never an exception. Selectors are the same hwnd / title / pid triple as elsewhere.
  [CmdletBinding()]
  param([hashtable]$Args)
  if ($null -eq $Args) { return $null }
  if ($Args.ContainsKey('hwnd') -and $null -ne $Args['hwnd']) {
    $hwnd = [long]0
    try { $hwnd = [long]$Args['hwnd'] } catch { return $null }
    if ($hwnd -eq 0) { return $null }
    return (Get-PcWindowInfo -Hwnd $hwnd)
  }
  if ($Args.ContainsKey('title') -and -not [string]::IsNullOrWhiteSpace([string]$Args['title'])) {
    $needle = [string]$Args['title']
    $fallback = $null
    $foregroundHwnd = [long][DshPc.Win32]::GetForegroundHwnd()
    foreach ($window in (Get-PcWindows)) {
      if ([string]$window.title -like ('*' + $needle + '*')) {
        if ($null -eq $fallback) { $fallback = $window }
        if ([long]$window.hwnd -eq $foregroundHwnd) { return $window }
      }
    }
    return $fallback
  }
  if ($Args.ContainsKey('pid') -and $null -ne $Args['pid']) {
    $targetPid = 0
    try { $targetPid = [int]$Args['pid'] } catch { return $null }
    foreach ($window in (Get-PcWindows)) {
      if ([int]$window.pid -eq $targetPid) { return $window }
    }
    return $null
  }
  return (Get-PcForegroundWindow)
}

function Resolve-PcCoreTargetWindow {
  # Strict resolution for one-shot window actions: explicit selector first, then the
  # foreground window. A title selector that matches nothing is an error, never a
  # silent fallback to whichever window happens to be in front.
  [CmdletBinding()]
  param([hashtable]$Args, [string]$Context = 'window')
  $hwnd = Select-PcWindow -Args $Args -AllowForeground -Required
  if ($null -eq $hwnd) {
    throw [PcOpException]::new('E_NO_WINDOW', ("{0}: no window matched the given selector" -f $Context))
  }
  return [long]$hwnd
}

# endregion

# region -- observe -------------------------------------------------------

function Invoke-PcCoreObserve {
  [CmdletBinding()]
  param([hashtable]$Args)
  $screen = Get-PcScreenInfo
  $cursor = Get-PcCursorPosition
  $foreground = Get-PcForegroundWindow
  $windows = @(Get-PcCoreOrderedWindows -Limit 40)
  $interactive = Test-PcInteractive
  $uiaLoaded = $false
  try { $uiaLoaded = [bool]('System.Windows.Automation.AutomationElement' -as [type]) } catch { $uiaLoaded = $false }
  $userName = ''
  try { $userName = [string][System.Environment]::UserName } catch { $userName = '' }
  return [ordered]@{
    screen     = $screen
    cursor     = $cursor
    foreground = $foreground
    windows    = $windows
    env        = [ordered]@{
      psVersion   = [string]$PSVersionTable.PSVersion.ToString()
      pid         = [int]$PID
      interactive = [bool]$interactive.interactive
      uia         = [bool]$uiaLoaded
      sessionId   = [int]$interactive.sessionId
      user        = $userName
    }
  }
}

# endregion

# region -- screenshot ----------------------------------------------------

function Save-PcCoreBitmapFile {
  param(
    [System.Drawing.Bitmap]$Bitmap,
    [string]$Path,
    [string]$Format,
    [int]$Quality
  )
  try {
    if ($Format -eq 'jpg') {
      $encoder = $null
      foreach ($candidate in [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders()) {
        if ([string]$candidate.MimeType -eq 'image/jpeg') {
          $encoder = $candidate
          break
        }
      }
      if ($null -eq $encoder) {
        throw [PcOpException]::new('E_SCREENSHOT', 'no JPEG encoder is available on this system')
      }
      $parameters = [System.Drawing.Imaging.EncoderParameters]::new(1)
      try {
        $parameters.Param[0] = [System.Drawing.Imaging.EncoderParameter]::new([System.Drawing.Imaging.Encoder]::Quality, [long]$Quality)
        $Bitmap.Save($Path, $encoder, $parameters)
      } finally {
        $parameters.Dispose()
      }
    } else {
      $Bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    }
  } catch {
    if ($_.Exception -is [PcOpException]) { throw }
    throw [PcOpException]::new('E_SCREENSHOT', ('failed to write the screenshot file: ' + $_.Exception.Message), @{ path = $Path })
  }
}

function Invoke-PcCoreScreenshot {
  [CmdletBinding()]
  param([hashtable]$Args)
  $target = [string](Get-PcArg -Args $Args -Name 'target' -Default 'screen')
  $target = $target.ToLowerInvariant()
  if ($target -ne 'screen' -and $target -ne 'window' -and $target -ne 'region') {
    throw [PcOpException]::new('E_BAD_ARGS', ("unsupported screenshot target '{0}' (expected screen, window or region)" -f $target))
  }
  $format = [string](Get-PcArg -Args $Args -Name 'format' -Default 'png')
  $format = $format.ToLowerInvariant()
  if ($format -eq 'jpeg') { $format = 'jpg' }
  if ($format -ne 'png' -and $format -ne 'jpg') {
    throw [PcOpException]::new('E_BAD_ARGS', ("unsupported screenshot format '{0}' (expected png or jpg)" -f $format))
  }
  $quality = Get-PcCoreArgInt -Args $Args -Name 'quality' -Default 80
  if ($quality -lt 1 -or $quality -gt 100) {
    throw [PcOpException]::new('E_BAD_ARGS', 'quality must be between 1 and 100')
  }
  $maxWidth = Get-PcCoreArgInt -Args $Args -Name 'maxWidth' -Default 0
  if ($maxWidth -lt 0) {
    throw [PcOpException]::new('E_BAD_ARGS', 'maxWidth must not be negative')
  }

  $source = $null
  if ($target -eq 'screen') {
    $screen = Get-PcScreenInfo
    $virtual = $screen.virtual
    $source = @{
      x      = [int]$virtual.x
      y      = [int]$virtual.y
      width  = [int]$virtual.width
      height = [int]$virtual.height
    }
  } elseif ($target -eq 'window') {
    if (-not (Test-PcCoreHasWindowArg -Args $Args)) {
      throw [PcOpException]::new('E_BAD_ARGS', "screenshot target 'window' requires hwnd, title or pid")
    }
    $hwnd = Select-PcWindow -Args $Args -Required
    if ($null -eq $hwnd) {
      throw [PcOpException]::new('E_NO_WINDOW', 'no window matched the given selector')
    }
    $hwnd = [long]$hwnd
    $window = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context 'screenshot'
    if ([bool]$window.minimized) {
      throw [PcOpException]::new('E_WINDOW_MINIMIZED', ("window {0} is minimized; restore it before taking a screenshot" -f $hwnd), @{ hwnd = $hwnd })
    }
    $bounds = [DshPc.Win32]::GetAccurateWindowBounds($hwnd)
    if ($null -eq $bounds -or $bounds.Length -lt 4) {
      throw [PcOpException]::new('E_NO_WINDOW', ("could not read the bounds of window {0}" -f $hwnd), @{ hwnd = $hwnd })
    }
    $source = @{
      x      = [int]$bounds[0]
      y      = [int]$bounds[1]
      width  = [int]$bounds[2]
      height = [int]$bounds[3]
    }
  } else {
    $regionX = Get-PcCoreArgInt -Args $Args -Name 'x' -Required
    $regionY = Get-PcCoreArgInt -Args $Args -Name 'y' -Required
    $regionWidth = Get-PcCoreArgInt -Args $Args -Name 'width' -Required
    $regionHeight = Get-PcCoreArgInt -Args $Args -Name 'height' -Required
    if ($regionWidth -le 0 -or $regionHeight -le 0) {
      throw [PcOpException]::new('E_BAD_ARGS', 'region width and height must be positive integers')
    }
    $source = @{
      x      = $regionX
      y      = $regionY
      width  = $regionWidth
      height = $regionHeight
    }
  }

  $sourceX = [int]$source['x']
  $sourceY = [int]$source['y']
  $sourceWidth = [int]$source['width']
  $sourceHeight = [int]$source['height']
  if ($sourceWidth -le 0 -or $sourceHeight -le 0) {
    throw [PcOpException]::new('E_SCREENSHOT', ("the screenshot source rectangle is empty ({0}x{1})" -f $sourceWidth, $sourceHeight))
  }
  $pixelCount = ([double]$sourceWidth) * ([double]$sourceHeight)
  if ($pixelCount -gt 120000000.0) {
    throw [PcOpException]::new('E_SCREENSHOT', ("the screenshot source is too large ({0}x{1})" -f $sourceWidth, $sourceHeight))
  }

  $path = Get-PcCoreScreenshotPath -Args $Args -Format $format
  $bitmap = $null
  $graphics = $null
  $scaledBitmap = $null
  $scaledGraphics = $null
  $output = $null
  $finalWidth = $sourceWidth
  $finalHeight = $sourceHeight
  $scaled = $false
  try {
    $bitmap = [System.Drawing.Bitmap]::new($sourceWidth, $sourceHeight)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $graphics.CopyFromScreen($sourceX, $sourceY, 0, 0, [System.Drawing.Size]::new($sourceWidth, $sourceHeight))

    if ($maxWidth -gt 0 -and $maxWidth -lt $sourceWidth) {
      $finalWidth = $maxWidth
      $finalHeight = [int][Math]::Round((([double]$sourceHeight) * ([double]$maxWidth)) / ([double]$sourceWidth))
      if ($finalHeight -lt 1) { $finalHeight = 1 }
      $scaledBitmap = [System.Drawing.Bitmap]::new($finalWidth, $finalHeight)
      $scaledGraphics = [System.Drawing.Graphics]::FromImage($scaledBitmap)
      $scaledGraphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
      $scaledGraphics.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
      $scaledGraphics.DrawImage($bitmap, 0, 0, $finalWidth, $finalHeight)
      $scaled = $true
    }

    $output = $bitmap
    if ($null -ne $scaledBitmap) { $output = $scaledBitmap }
    Save-PcCoreBitmapFile -Bitmap $output -Path $path -Format $format -Quality $quality
  } catch {
    if ($_.Exception -is [PcOpException]) { throw }
    throw [PcOpException]::new('E_SCREENSHOT', ('screen capture failed: ' + $_.Exception.Message), @{ target = $target })
  } finally {
    if ($null -ne $scaledGraphics) { $scaledGraphics.Dispose() }
    if ($null -ne $graphics) { $graphics.Dispose() }
    if ($null -ne $scaledBitmap) { $scaledBitmap.Dispose() }
    if ($null -ne $bitmap) { $bitmap.Dispose() }
  }

  $item = $null
  try {
    $item = Get-Item -LiteralPath $path -ErrorAction Stop
  } catch {
    throw [PcOpException]::new('E_SCREENSHOT', ('the screenshot file cannot be read back: ' + $path), @{ path = $path })
  }
  return [ordered]@{
    path   = [string]$path
    width  = [int]$finalWidth
    height = [int]$finalHeight
    bytes  = [long]$item.Length
    source = [ordered]@{
      x      = $sourceX
      y      = $sourceY
      width  = $sourceWidth
      height = $sourceHeight
    }
    scaled = [bool]$scaled
  }
}

# endregion

# region -- clipboard -----------------------------------------------------

function Get-PcCoreClipboardText {
  $value = Get-Clipboard -Raw -ErrorAction Stop
  if ($null -eq $value) { return '' }
  if ($value -is [System.Array]) {
    return [string]($value -join "`r`n")
  }
  return [string]$value
}

function Invoke-PcCoreClipboard {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -Args $Args -Name 'action' -Default '')
  $action = $action.ToLowerInvariant()
  if ($action -eq 'get') {
    $text = ''
    try {
      $text = [string](Get-PcCoreClipboardText)
    } catch {
      throw [PcOpException]::new('E_CLIPBOARD', ('clipboard read failed: ' + $_.Exception.Message))
    }
    return [ordered]@{
      action = 'get'
      text   = [string]$text
      length = [int]$text.Length
    }
  }
  if ($action -eq 'set') {
    if (-not $Args.ContainsKey('text') -or $null -eq $Args['text']) {
      throw [PcOpException]::new('E_BAD_ARGS', "clipboard action 'set' requires a text argument")
    }
    $text = [string]$Args['text']
    try {
      Set-Clipboard -Value $text -ErrorAction Stop
    } catch {
      throw [PcOpException]::new('E_CLIPBOARD', ('clipboard write failed: ' + $_.Exception.Message))
    }
    Start-Sleep -Milliseconds 30
    $readBack = ''
    try {
      $readBack = [string](Get-PcCoreClipboardText)
    } catch {
      throw [PcOpException]::new('E_CLIPBOARD', ('clipboard verification read failed: ' + $_.Exception.Message))
    }
    if ($readBack -ne $text) {
      throw [PcOpException]::new('E_CLIPBOARD', 'clipboard verification failed after set', @{ expectedLength = [int]$text.Length; actualLength = [int]$readBack.Length })
    }
    return [ordered]@{
      action   = 'set'
      text     = [string]$text
      length   = [int]$text.Length
      verified = $true
    }
  }
  if ($action -eq 'clear') {
    $cleared = $false
    try {
      [System.Windows.Forms.Clipboard]::Clear()
      $cleared = $true
    } catch {
      $cleared = $false
    }
    if (-not $cleared) {
      try {
        Set-Clipboard -Value '' -ErrorAction Stop
        $cleared = $true
      } catch {
        throw [PcOpException]::new('E_CLIPBOARD', ('failed to clear the clipboard: ' + $_.Exception.Message))
      }
    }
    Start-Sleep -Milliseconds 20
    $remaining = ''
    try { $remaining = [string](Get-PcCoreClipboardText) } catch { $remaining = '' }
    return [ordered]@{
      action = 'clear'
      text   = ''
      length = [int]$remaining.Length
    }
  }
  throw [PcOpException]::new('E_BAD_ARGS', ("unsupported clipboard action '{0}' (expected get, set or clear)" -f $action))
}

# endregion

# region -- window --------------------------------------------------------

function Invoke-PcCoreWindowState {
  [CmdletBinding()]
  param([hashtable]$Args, [string]$Action)
  $hwnd = Resolve-PcCoreTargetWindow -Args $Args -Context $Action
  $null = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context $Action
  $null = [DshPc.Win32]::ShowWindowState($hwnd, $Action)
  Start-Sleep -Milliseconds 80
  $window = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context $Action
  return [ordered]@{ window = $window }
}

function Invoke-PcCoreWindowClose {
  [CmdletBinding()]
  param([hashtable]$Args)
  $hwnd = Resolve-PcCoreTargetWindow -Args $Args -Context 'close'
  $snapshot = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context 'close'
  $sent = [bool][DshPc.Win32]::CloseWindow($hwnd)
  if (-not $sent) {
    throw [PcOpException]::new('E_NO_WINDOW', ("could not send a close request to window {0}" -f $hwnd), @{ hwnd = $hwnd })
  }
  $closed = $false
  $deadline = [DateTime]::UtcNow.AddMilliseconds(2000)
  while ([DateTime]::UtcNow -lt $deadline) {
    if (-not [DshPc.Win32]::IsWindowPresent($hwnd)) {
      $closed = $true
      break
    }
    Start-Sleep -Milliseconds 40
  }
  return [ordered]@{
    window = $snapshot
    closed = [bool]$closed
  }
}

function Invoke-PcCoreWindowBounds {
  # move / resize / setbounds all end up as one SetWindowPos call: whatever was not
  # supplied is filled in from the current rectangle.
  [CmdletBinding()]
  param([hashtable]$Args, [string]$Action)
  $hwnd = Resolve-PcCoreTargetWindow -Args $Args -Context $Action
  $current = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context $Action
  if ([bool]$current.minimized) {
    $null = [DshPc.Win32]::ShowWindowState($hwnd, 'restore')
    Start-Sleep -Milliseconds 80
    $current = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context $Action
  }
  $rect = $current.rect
  $x = Get-PcCoreArgInt -Args $Args -Name 'x' -Default ([int]$rect.x)
  $y = Get-PcCoreArgInt -Args $Args -Name 'y' -Default ([int]$rect.y)
  $width = Get-PcCoreArgInt -Args $Args -Name 'width' -Default ([int]$rect.width)
  $height = Get-PcCoreArgInt -Args $Args -Name 'height' -Default ([int]$rect.height)
  if ($width -le 0 -or $height -le 0) {
    throw [PcOpException]::new('E_BAD_ARGS', 'window width and height must be positive integers')
  }
  $ok = [bool][DshPc.Win32]::SetWindowBounds($hwnd, $x, $y, $width, $height, $false)
  if (-not $ok) {
    throw [PcOpException]::new('E_NO_WINDOW', ("the window refused the new bounds: {0}" -f $hwnd), @{ hwnd = $hwnd; bounds = @{ x = $x; y = $y; width = $width; height = $height } })
  }
  Start-Sleep -Milliseconds 80
  $window = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context $Action
  return [ordered]@{ window = $window }
}

function Invoke-PcCoreWindowWait {
  [CmdletBinding()]
  param([hashtable]$Args)
  $state = [string](Get-PcArg -Args $Args -Name 'state' -Default 'exists')
  $state = $state.ToLowerInvariant()
  if ($state -ne 'exists' -and $state -ne 'gone' -and $state -ne 'foreground' -and $state -ne 'title') {
    throw [PcOpException]::new('E_BAD_ARGS', ("unsupported wait state '{0}' (expected exists, gone, foreground or title)" -f $state))
  }
  $timeoutMs = Get-PcCoreArgInt -Args $Args -Name 'timeoutMs' -Default 8000
  if ($timeoutMs -lt 0) {
    throw [PcOpException]::new('E_BAD_ARGS', 'timeoutMs must not be negative')
  }
  $intervalMs = Get-PcCoreArgInt -Args $Args -Name 'intervalMs' -Default 120
  if ($intervalMs -lt 10) { $intervalMs = 10 }
  $titleNeedle = [string](Get-PcArg -Args $Args -Name 'title' -Default '')
  if ($state -eq 'title' -and [string]::IsNullOrWhiteSpace($titleNeedle)) {
    throw [PcOpException]::new('E_BAD_ARGS', "wait state 'title' requires a title argument")
  }
  if ($state -eq 'foreground' -and -not (Test-PcCoreHasWindowArg -Args $Args)) {
    throw [PcOpException]::new('E_BAD_ARGS', "wait state 'foreground' requires hwnd, title or pid")
  }

  # The wait loop reuses the ordinary selectors. Two adjustments:
  #  - state=title treats title as the expected value, not as a selector, so the
  #    window itself is located by hwnd/pid (or the foreground anchor below).
  #  - with no selector at all the current foreground window is pinned up front.
  $query = @{}
  $useForegroundAnchor = $false
  if (Test-PcCoreHasWindowArg -Args $Args) {
    foreach ($key in @('hwnd', 'title', 'pid')) {
      if ($Args.ContainsKey($key) -and $null -ne $Args[$key]) { $query[$key] = $Args[$key] }
    }
    if ($state -eq 'title') {
      $query.Remove('title')
      if (-not $query.ContainsKey('hwnd') -and -not $query.ContainsKey('pid')) {
        $useForegroundAnchor = $true
      }
    }
  } else {
    $useForegroundAnchor = $true
  }
  if ($useForegroundAnchor) {
    $anchorHwnd = [long][DshPc.Win32]::GetForegroundHwnd()
    if ($anchorHwnd -eq 0) {
      return [ordered]@{
        matched   = [bool]($state -eq 'gone')
        elapsedMs = [long]0
        window    = $null
      }
    }
    $query = @{ hwnd = $anchorHwnd }
  }

  $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
  $matched = $false
  $lastWindow = $null
  try {
    while ($true) {
      $candidate = Find-PcCoreWindowLoose -Args $query
      $lastWindow = $candidate
      if ($state -eq 'exists') {
        $matched = ($null -ne $candidate)
      } elseif ($state -eq 'gone') {
        $matched = ($null -eq $candidate)
      } elseif ($state -eq 'foreground') {
        $matched = $false
        if ($null -ne $candidate) {
          $matched = ([long][DshPc.Win32]::GetForegroundHwnd() -eq [long]$candidate.hwnd)
        }
      } else {
        $matched = $false
        if ($null -ne $candidate) {
          $matched = ([string]$candidate.title -like ('*' + $titleNeedle + '*'))
        }
      }
      if ($matched) { break }
      if ($stopwatch.ElapsedMilliseconds -ge $timeoutMs) { break }
      $remaining = $timeoutMs - [int]$stopwatch.ElapsedMilliseconds
      $sleepMs = $intervalMs
      if ($sleepMs -gt $remaining) { $sleepMs = $remaining }
      if ($sleepMs -lt 10) { $sleepMs = 10 }
      Start-Sleep -Milliseconds $sleepMs
    }
  } finally {
    $stopwatch.Stop()
  }
  return [ordered]@{
    matched   = [bool]$matched
    elapsedMs = [long]$stopwatch.ElapsedMilliseconds
    window    = $lastWindow
  }
}

function Invoke-PcCoreWindow {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -Args $Args -Name 'action' -Default '')
  $action = $action.ToLowerInvariant()
  switch ($action) {
    'list' {
      return [ordered]@{ windows = @(Get-PcCoreOrderedWindows -Limit 0) }
    }
    'info' {
      $hwnd = Resolve-PcCoreTargetWindow -Args $Args -Context 'info'
      return [ordered]@{ window = (Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context 'info') }
    }
    'focus' {
      $hwnd = Resolve-PcCoreTargetWindow -Args $Args -Context 'focus'
      $null = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context 'focus'
      $activated = [bool][DshPc.Win32]::SetForeground($hwnd)
      Start-Sleep -Milliseconds 40
      $window = Get-PcCoreWindowSnapshot -Hwnd $hwnd -Context 'focus'
      return [ordered]@{
        window    = $window
        activated = [bool]$activated
      }
    }
    'minimize' { return (Invoke-PcCoreWindowState -Args $Args -Action 'minimize') }
    'maximize' { return (Invoke-PcCoreWindowState -Args $Args -Action 'maximize') }
    'restore' { return (Invoke-PcCoreWindowState -Args $Args -Action 'restore') }
    'close' { return (Invoke-PcCoreWindowClose -Args $Args) }
    'move' { return (Invoke-PcCoreWindowBounds -Args $Args -Action 'move') }
    'resize' { return (Invoke-PcCoreWindowBounds -Args $Args -Action 'resize') }
    'setbounds' { return (Invoke-PcCoreWindowBounds -Args $Args -Action 'setbounds') }
    'wait' { return (Invoke-PcCoreWindowWait -Args $Args) }
    default {
      throw [PcOpException]::new('E_BAD_ARGS', ("unsupported window action '{0}' (expected list, info, focus, minimize, maximize, restore, close, move, resize, setbounds or wait)" -f $action))
    }
  }
}

# endregion

# region -- entry point ---------------------------------------------------

function Invoke-CoreOp {
  [CmdletBinding()]
  param(
    [string]$Op,
    [hashtable]$Args
  )
  if ($null -eq $Args) { $Args = @{} }
  $operation = [string]$Op
  if ([string]::IsNullOrWhiteSpace($operation)) {
    throw [PcOpException]::new('E_UNKNOWN_OP', 'the core op name is empty')
  }
  $operation = $operation.ToLowerInvariant()
  switch ($operation) {
    'observe' { return (Invoke-PcCoreObserve -Args $Args) }
    'screenshot' { return (Invoke-PcCoreScreenshot -Args $Args) }
    'clipboard' { return (Invoke-PcCoreClipboard -Args $Args) }
    'window' { return (Invoke-PcCoreWindow -Args $Args) }
    default {
      throw [PcOpException]::new('E_UNKNOWN_OP', ("unknown core op '{0}'" -f $operation))
    }
  }
}

# endregion
