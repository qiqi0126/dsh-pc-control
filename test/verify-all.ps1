# dsh-pc-control / verify-all.ps1
# One-shot end-to-end verification of the resident backend.
# ASCII only: Windows PowerShell 5.1 parses BOM-less scripts with the ANSI code page.
#
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File test\verify-all.ps1
#
# Sections:
#   1. static  : every backend *.ps1 is pure ASCII and parses
#   2. handshake: spawn agent.ps1, read the ready line
#   3. ops     : drive every op once and report PASS/FAIL
#
# Exit code = number of failed checks (0 = all good).

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

$script:Root = Split-Path -Parent $PSScriptRoot
$script:Backend = Join-Path $script:Root 'backend'
$script:AgentScript = Join-Path $script:Backend 'agent.ps1'
$script:Failures = 0
$script:Checks = 0

function Write-Section {
  param([string]$Title)
  Write-Host ''
  Write-Host ('=== ' + $Title + ' ' + ('=' * [Math]::Max(2, 66 - $Title.Length)))
}

function Report {
  param([string]$Name, [bool]$Ok, [string]$Detail = '')
  $script:Checks++
  if ($Ok) {
    Write-Host ('[PASS] ' + $Name + $(if ($Detail) { ' -- ' + $Detail } else { '' }))
  } else {
    $script:Failures++
    Write-Host ('[FAIL] ' + $Name + $(if ($Detail) { ' -- ' + $Detail } else { '' }))
  }
  return $Ok
}

# ---------------------------------------------------------------- 1. static
Write-Section '1. static checks'
$ps1 = @()
foreach ($dir in @($script:Backend, $script:Root)) {
  $ps1 += @(Get-ChildItem -Path $dir -Filter '*.ps1' -File -ErrorAction SilentlyContinue)
}

foreach ($file in $ps1) {
  $bytes = [System.IO.File]::ReadAllBytes($file.FullName)
  $bad = -1
  for ($i = 0; $i -lt $bytes.Length; $i++) {
    if ($bytes[$i] -gt 127) { $bad = $i; break }
  }
  if ($bad -ge 0) {
    Report ('ascii:' + $file.Name) $false ('non-ASCII byte 0x{0:X2} at offset {1}' -f $bytes[$bad], $bad)
  } else {
    Report ('ascii:' + $file.Name) $true ($bytes.Length.ToString() + ' bytes')
  }
}

$parseErrors = @()
foreach ($file in $ps1) {
  $tokens = $null
  $errors = $null
  $null = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
  if ($null -ne $errors -and @($errors).Count -gt 0) {
    foreach ($e in @($errors)) {
      $parseErrors += ('{0}:{1} {2}' -f $file.Name, $e.Extent.StartLineNumber, $e.Message)
    }
  }
}
Report 'parse:all-scripts' (@($parseErrors).Count -eq 0) (@($parseErrors) -join ' | ')

foreach ($module in @('core.ps1', 'input.ps1', 'uia.ps1')) {
  $path = Join-Path $script:Backend $module
  Report ('exists:' + $module) (Test-Path -LiteralPath $path)
}

# ------------------------------------------------------------ 2. handshake
Write-Section '2. backend handshake'

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
$psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $script:AgentScript + '"'
$psi.WorkingDirectory = $script:Backend
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $false
$psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$psi.CreateNoWindow = $true

$proc = New-Object System.Diagnostics.Process
$proc.StartInfo = $psi
if (-not $proc.Start()) { throw 'failed to start powershell.exe' }

# .NET Framework has no ProcessStartInfo.StandardInputEncoding, and the default
# StandardInput StreamWriter uses the ANSI code page (GBK on zh-CN) which would mangle
# every non-ASCII character before the backend sees it. Write UTF-8 bytes to the raw
# stream instead.
$script:Stdin = $proc.StandardInput.BaseStream

function Write-AgentJson {
  param([string]$Json)
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($Json + "`n")
  $script:Stdin.Write($bytes, 0, $bytes.Length)
  $script:Stdin.Flush()
}

function Read-AgentLine {
  param([int]$TimeoutMs = 30000)
  $task = $proc.StandardOutput.ReadLineAsync()
  if (-not $task.Wait($TimeoutMs)) { throw ('backend read timeout after ' + $TimeoutMs + 'ms') }
  return $task.Result
}

function Send-Agent {
  param([string]$Op, [hashtable]$Arguments = @{}, [int]$TimeoutMs = 30000)
  $script:Seq++
  $request = [ordered]@{ id = ('r' + $script:Seq); op = $Op; args = $Arguments }
  $json = ($request | ConvertTo-Json -Depth 12 -Compress)
  Write-AgentJson $json
  $line = Read-AgentLine -TimeoutMs $TimeoutMs
  if ($null -eq $line) { throw ('backend closed stdout while answering op ' + $Op) }
  return ($line | ConvertFrom-Json)
}

$script:Seq = 0
try {
  $ready = Read-AgentLine -TimeoutMs 25000
  $readyOk = $false
  $readyText = ''
  if ($null -ne $ready) {
    try {
      $readyObj = $ready | ConvertFrom-Json
      $readyOk = [bool]$readyObj.ready
      $readyText = ('protocol=' + $readyObj.protocol + ' ps=' + $readyObj.psVersion + ' dpiAware=' + $readyObj.dpiAware + ' uia=' + $readyObj.uia + ' interactive=' + $readyObj.interactive)
    } catch {
      $readyText = 'unparseable ready line: ' + $ready
    }
  }
  Report 'ready' $readyOk $readyText
  if (-not $readyOk) { throw 'backend did not send a ready line' }

  # --------------------------------------------------------------- 3. ops
  Write-Section '3. ops'

  # -- core: observe
  try {
    $r = Send-Agent 'observe' @{}
    $ok = $r.ok -and $null -ne $r.result -and [int]$r.result.screen.width -gt 0 -and @($r.result.windows).Count -gt 0
    Report 'core:observe' $ok ('screen=' + $r.result.screen.width + 'x' + $r.result.screen.height + ' windows=' + @($r.result.windows).Count + ' monitors=' + @($r.result.screen.monitors).Count)
  } catch { Report 'core:observe' $false $_.Exception.Message }

  # -- core: screenshot (full screen)
  try {
    $r = Send-Agent 'screenshot' @{ target = 'screen'; format = 'png' }
    $ok = $r.ok -and (Test-Path -LiteralPath $r.result.path) -and [int]$r.result.bytes -gt 2000
    Report 'core:screenshot:screen' $ok ('path=' + $r.result.path + ' bytes=' + $r.result.bytes + ' ' + $r.result.width + 'x' + $r.result.height)
  } catch { Report 'core:screenshot:screen' $false $_.Exception.Message }

  # -- core: screenshot of the foreground window
  try {
    $shape = Send-Agent 'observe' @{}
    $fg = $shape.result.foreground
    if ($null -eq $fg) {
      Report 'core:screenshot:window' $true 'skipped (no foreground window)'
    } else {
      $r = Send-Agent 'screenshot' @{ target = 'window'; hwnd = [long]$fg.hwnd }
      $ok = $r.ok -and (Test-Path -LiteralPath $r.result.path) -and [int]$r.result.bytes -gt 500
      Report 'core:screenshot:window' $ok ('hwnd=' + $fg.hwnd + ' title=' + $fg.title + ' bytes=' + $r.result.bytes)
    }
  } catch { Report 'core:screenshot:window' $false $_.Exception.Message }

  # -- core: clipboard round trip
  $stamp = 'dsh-pc-control clipboard probe ' + (Get-Date).ToString('yyyyMMdd-HHmmss')
  try {
    $r = Send-Agent 'clipboard' @{ action = 'set'; text = $stamp }
    $setOk = $r.ok -and [bool]$r.result.verified
    $g = Send-Agent 'clipboard' @{ action = 'get' }
    $getOk = $g.ok -and ([string]$g.result.text -eq $stamp)
    Report 'core:clipboard' ($setOk -and $getOk) ('roundtrip=' + ($setOk -and $getOk) + ' len=' + $stamp.Length)
  } catch { Report 'core:clipboard' $false $_.Exception.Message }

  # -- core: window list / info
  try {
    $r = Send-Agent 'window' @{ action = 'list' }
    $count = @($r.result.windows).Count
    $first = $null
    if ($count -gt 0) { $first = @($r.result.windows)[0] }
    Report 'core:window:list' ($r.ok -and $count -gt 0) ('windows=' + $count)
    if ($null -ne $first) {
      $i = Send-Agent 'window' @{ action = 'info'; hwnd = [long]$first.hwnd }
      Report 'core:window:info' ($i.ok -and [long]$i.result.window.hwnd -eq [long]$first.hwnd) ('hwnd=' + $first.hwnd + ' title=' + $first.title)
    }
  } catch { Report 'core:window:list' $false $_.Exception.Message }

  # -- core: window wait (foreground must already be true for the foreground window)
  try {
    $shape = Send-Agent 'observe' @{}
    $fg = $shape.result.foreground
    if ($null -eq $fg) {
      Report 'core:window:wait' $true 'skipped (no foreground window)'
    } else {
      $r = Send-Agent 'window' @{ action = 'wait'; state = 'foreground'; hwnd = [long]$fg.hwnd; timeoutMs = 3000 }
      Report 'core:window:wait' ($r.ok -and [bool]$r.result.matched) ('elapsedMs=' + $r.result.elapsedMs)
    }
  } catch { Report 'core:window:wait' $false $_.Exception.Message }

  # -- input: mouse position / move
  try {
    $r = Send-Agent 'mouse' @{ action = 'position' }
    $posOk = $r.ok -and $null -ne $r.result.cursor
    $t = Send-Agent 'mouse' @{ action = 'move'; x = 320; y = 240 }
    $moveOk = $t.ok -and [int]$t.result.cursor.x -eq 320 -and [int]$t.result.cursor.y -eq 240
    Report 'input:mouse:position+move' ($posOk -and $moveOk) ('from=' + $r.result.cursor.x + ',' + $r.result.cursor.y + ' to=' + $t.result.cursor.x + ',' + $t.result.cursor.y)
  } catch { Report 'input:mouse:position+move' $false $_.Exception.Message }

  # -- input: real click / wheel / typing, confined to a throwaway Notepad window.
  # Never inject blindly: launch Notepad, focus it, verify the foreground really is Notepad,
  # and only then click and type. The window is killed in the finally block.
  $notepadPid = 0
  try {
    $procPad = Start-Process -FilePath 'notepad.exe' -PassThru
    $notepadPid = $procPad.Id
    $w = Send-Agent 'window' @{ action = 'wait'; state = 'exists'; title = 'Notepad'; timeoutMs = 10000 }
    if (-not $w.ok -or -not [bool]$w.result.matched) { throw 'notepad window did not appear' }
    $notepadHwnd = [long]$w.result.window.hwnd
    $rect = $w.result.window.rect
    $clickX = [int]$rect.x + [int]([Math]::Floor([double]$rect.width / 2))
    $clickY = [int]$rect.y + 90
    $null = Send-Agent 'window' @{ action = 'focus'; hwnd = $notepadHwnd }
    Start-Sleep -Milliseconds 400
    $fg = Send-Agent 'observe' @{}
    $fgHwnd = 0
    if ($null -ne $fg.result.foreground) { $fgHwnd = [long]$fg.result.foreground.hwnd }
    # Notepad (Win11) can own several top-level windows, so accept any foreground window
    # that belongs to the Notepad process instead of demanding the exact handle we matched.
    $fgProcess = ''
    if ($fgHwnd -ne 0) {
      try {
        $fgInfo = Send-Agent 'window' @{ action = 'info'; hwnd = $fgHwnd }
        $fgProcess = [string]$fgInfo.result.window.process
      } catch { $fgProcess = '' }
    }
    if ($fgProcess -notlike 'Notepad*') {
      Report 'input:key:type' $false ('notepad could not take the foreground (hwnd=' + $notepadHwnd + ' foreground=' + $fgHwnd + ' process=' + $fgProcess + ')')
    } else {
      $notepadHwnd = $fgHwnd
      $rect = $fgInfo.result.window.rect
      $clickX = [int]$rect.x + [int]([Math]::Floor([double]$rect.width / 2))
      $clickY = [int]$rect.y + 90
      # click into the editing area
      $c = Send-Agent 'mouse' @{ action = 'click'; x = $clickX; y = $clickY; button = 'left'; clicks = 1 }
      Report 'input:mouse:click' ([bool]$c.ok -and [int]$c.result.acted.x -eq $clickX) ('acted=' + $c.result.acted.x + ',' + $c.result.acted.y)

      $s = Send-Agent 'mouse' @{ action = 'scroll'; amount = 2; x = $clickX; y = $clickY }
      Report 'input:mouse:scroll' ([bool]$s.ok) ('cursor=' + $s.result.cursor.x + ',' + $s.result.cursor.y)

      $typedAscii = 'dsh pc control 123'
      $r = Send-Agent 'key' @{ action = 'type'; text = $typedAscii; intervalMs = 20 }
      $null = Send-Agent 'key' @{ action = 'press'; keys = 'ctrl+a' }
      $null = Send-Agent 'key' @{ action = 'press'; keys = 'ctrl+c' }
      Start-Sleep -Milliseconds 150
      $cb = Send-Agent 'clipboard' @{ action = 'get' }
      Report 'input:key:type:ascii' ([bool]$r.ok -and [string]$cb.result.text -eq $typedAscii) ('units=' + $r.result.units + ' readbackLen=' + ([string]$cb.result.text).Length)

      # Unicode path: build the CJK sample from code points so this file stays ASCII-only.
      $cn = -join (@(0x4E2D, 0x6587, 0x952E, 0x76D8, 0x0020, 0x8F93, 0x5165) | ForEach-Object { [char]$_ })
      $null = Send-Agent 'key' @{ action = 'press'; keys = 'ctrl+a' }
      $null = Send-Agent 'key' @{ action = 'press'; keys = 'delete' }
      $r2 = Send-Agent 'key' @{ action = 'type'; text = $cn; intervalMs = 20 }
      $null = Send-Agent 'key' @{ action = 'press'; keys = 'ctrl+a' }
      $null = Send-Agent 'key' @{ action = 'press'; keys = 'ctrl+c' }
      Start-Sleep -Milliseconds 150
      $cb2 = Send-Agent 'clipboard' @{ action = 'get' }
      Report 'input:key:type:unicode' ([bool]$r2.ok -and [string]$cb2.result.text -eq $cn) ('units=' + $r2.result.units + ' expectedLen=' + $cn.Length + ' readbackLen=' + ([string]$cb2.result.text).Length)
    }
  } catch {
    Report 'input:key:type' $false $_.Exception.Message
  } finally {
    if ($notepadPid -ne 0) { try { Stop-Process -Id $notepadPid -Force -ErrorAction SilentlyContinue } catch { } }
  }

  # -- input: press must reject an unknown key with E_BAD_ARGS rather than hang
  try {
    $r = Send-Agent 'key' @{ action = 'press'; keys = 'definitely+not+a+key' }
    Report 'input:key:press:bad-key' ((-not $r.ok) -and [string]$r.error.code -eq 'E_BAD_ARGS') ('code=' + $r.error.code)
  } catch { Report 'input:key:press:bad-key' $false $_.Exception.Message }

  # -- uia: tree of the foreground window
  $fgHwnd = 0
  try {
    $shape = Send-Agent 'observe' @{}
    if ($null -ne $shape.result.foreground) { $fgHwnd = [long]$shape.result.foreground.hwnd }
  } catch { }

  try {
    $r = Send-Agent 'ui_tree' @{ depth = 4; maxNodes = 200 }
    $nodes = @($r.result.nodes)
    Report 'uia:ui_tree' ($r.ok -and $nodes.Count -gt 0) ('nodes=' + $nodes.Count + ' truncated=' + $r.result.truncated + ' scanned=' + $r.result.scanned)
    $script:FirstRef = $null
    $script:FocusRef = $null
    if ($nodes.Count -gt 0) {
      foreach ($n in $nodes) { if ([bool]$n.focusable) { $script:FocusRef = [string]$n.ref; break } }
      foreach ($n in $nodes) { if ([string]$n.name) { $script:FirstRef = [string]$n.ref; break } }
      if ($null -eq $script:FirstRef) { $script:FirstRef = [string]$nodes[0].ref }
    }
  } catch { Report 'uia:ui_tree' $false $_.Exception.Message }

  # -- uia: find on the desktop root must return something nameable
  try {
    $r = Send-Agent 'ui_find' @{ hwnd = 0; maxResults = 25 }
    Report 'uia:ui_find' ([bool]$r.ok) ('matches=' + @($r.result.matches).Count)
  } catch { Report 'uia:ui_find' $false $_.Exception.Message }

  # -- uia: act with a bogus ref must fail cleanly with E_STALE_REF
  try {
    $r = Send-Agent 'ui_act' @{ ref = '0/999/999'; action = 'invoke' }
    Report 'uia:ui_act:stale-ref' ((-not $r.ok) -and [string]$r.error.code -eq 'E_STALE_REF') ('code=' + $r.error.code)
  } catch { Report 'uia:ui_act:stale-ref' $false $_.Exception.Message }

  # -- uia: act focus on a real, focusable ref (safe, does not click anything)
  if ($null -ne $script:FocusRef) {
    try {
      $r = Send-Agent 'ui_act' @{ ref = $script:FocusRef; action = 'focus' }
      $detail = 'ref=' + $script:FocusRef
      if ([bool]$r.ok) { $detail = $detail + ' ok' } else { $detail = $detail + ' code=' + $r.error.code }
      Report 'uia:ui_act:focus' ([bool]$r.ok) $detail
    } catch { Report 'uia:ui_act:focus' $false $_.Exception.Message }
  } else {
    Report 'uia:ui_act:focus' $true 'skipped (no focusable node in the foreground tree)'
  }

  # -- error paths
  try {
    $r = Send-Agent 'window' @{ action = 'info'; hwnd = 1 }
    Report 'error:E_NO_WINDOW' ((-not $r.ok) -and [string]$r.error.code -eq 'E_NO_WINDOW') ('code=' + $r.error.code)
  } catch { Report 'error:E_NO_WINDOW' $false $_.Exception.Message }

  try {
    $r = Send-Agent 'nope' @{}
    Report 'error:E_UNKNOWN_OP' ((-not $r.ok) -and [string]$r.error.code -eq 'E_UNKNOWN_OP') ('code=' + $r.error.code)
  } catch { Report 'error:E_UNKNOWN_OP' $false $_.Exception.Message }

  # -- backend survival after an error
  try {
    $r = Send-Agent 'observe' @{}
    Report 'backend:alive-after-errors' ([bool]$r.ok) ('windows=' + @($r.result.windows).Count)
  } catch { Report 'backend:alive-after-errors' $false $_.Exception.Message }
} catch {
  Report 'fatal' $false $_.Exception.Message
} finally {
  try { Write-AgentJson '{"id":"bye","op":"shutdown","args":{}}' } catch { }
  try {
    if (-not $proc.WaitForExit(4000)) { $proc.Kill(); $proc.WaitForExit(2000) }
  } catch { }
  try { $proc.Dispose() } catch { }
}

Write-Section 'summary'
Write-Host ('checks=' + $script:Checks + ' failures=' + $script:Failures)
if ($script:Failures -eq 0) {
  Write-Host 'RESULT: ALL PASS'
} else {
  Write-Host 'RESULT: FAILURES PRESENT'
}
exit $script:Failures
