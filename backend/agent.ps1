# dsh-pc-control / agent.ps1
# Resident helper process: newline-delimited JSON on stdin/stdout, one response per request.
# See PROTOCOL.md for the frozen wire contract. ASCII only (see win32.ps1 rules).

param(
  [switch]$NoReady
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'

try {
  [Console]::InputEncoding = New-Object System.Text.UTF8Encoding($false)
  [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

$script:PcAsciiOnly = $true

. (Join-Path $PSScriptRoot 'win32.ps1')
. (Join-Path $PSScriptRoot 'core.ps1')
. (Join-Path $PSScriptRoot 'input.ps1')
. (Join-Path $PSScriptRoot 'uia.ps1')
. (Join-Path $PSScriptRoot 'system.ps1')

$script:PcProtocolVersion = 1

function ConvertTo-PcHashtable {
  # PowerShell 5.1 ConvertFrom-Json yields PSCustomObject; modules expect hashtables.
  param($InputObject)
  if ($null -eq $InputObject) { return $null }
  if ($InputObject -is [System.Collections.IDictionary]) {
    $table = @{}
    foreach ($key in $InputObject.Keys) { $table[[string]$key] = ConvertTo-PcHashtable $InputObject[$key] }
    return $table
  }
  if ($InputObject -is [System.Management.Automation.PSCustomObject]) {
    $table = @{}
    foreach ($prop in $InputObject.PSObject.Properties) { $table[$prop.Name] = ConvertTo-PcHashtable $prop.Value }
    return $table
  }
  if ($InputObject -is [System.Collections.IEnumerable] -and -not ($InputObject -is [string])) {
    $list = @()
    foreach ($item in $InputObject) { $list += ConvertTo-PcHashtable $item }
    return $list
  }
  return $InputObject
}

function ConvertTo-PcJson {
  param($Value)
  return (ConvertTo-Json -InputObject $Value -Depth 24 -Compress)
}

function Write-PcLine {
  param([string]$Line)
  [Console]::Out.WriteLine($Line)
  [Console]::Out.Flush()
}

function Write-PcDiagnostic {
  param([string]$Message)
  try { [Console]::Error.WriteLine(('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message)) } catch { }
}

function Resolve-PcErrorInfo {
  # Walk the exception chain looking for our typed error; anything else is an internal fault.
  param($ErrorRecord)
  $ex = $ErrorRecord.Exception
  $guard = 0
  while ($null -ne $ex -and $guard -lt 8) {
    if ($ex -is [PcOpException]) {
      $details = $ex.Details
      if ($null -eq $details) { $details = @{} }
      return @{ code = $ex.Code; message = $ex.Message; details = $details }
    }
    $ex = $ex.InnerException
    $guard++
  }
  $message = ''
  if ($null -ne $ErrorRecord.Exception) { $message = $ErrorRecord.Exception.Message }
  if ([string]::IsNullOrWhiteSpace($message)) { $message = [string]$ErrorRecord }
  $position = ''
  try {
    if ($null -ne $ErrorRecord.InvocationInfo) {
      $position = (' at {0}:{1}' -f $ErrorRecord.InvocationInfo.ScriptName, $ErrorRecord.InvocationInfo.ScriptLineNumber)
    }
  } catch { }
  return @{ code = 'E_INTERNAL'; message = ($message + $position); details = @{ } }
}

function Invoke-PcDispatch {
  # Advanced function: see the note in win32.ps1 about the automatic $Args variable.
  [CmdletBinding()]
  param([string]$Op, [hashtable]$Args)
  switch ($Op) {
    'ping' {
      return [ordered]@{
        pong       = $true
        protocol   = $script:PcProtocolVersion
        psVersion  = $PSVersionTable.PSVersion.ToString()
        pid        = $PID
        dpiAware   = [bool][DshPc.Win32]::IsDpiAware()
        uia        = [bool]('System.Windows.Automation.AutomationElement' -as [type])
      }
    }
    'shutdown' { return [ordered]@{ shutdown = $true } }
    'observe' { return (Invoke-CoreOp -Op 'observe' -Args $Args) }
    'screenshot' { return (Invoke-CoreOp -Op 'screenshot' -Args $Args) }
    'clipboard' { return (Invoke-CoreOp -Op 'clipboard' -Args $Args) }
    'window' { return (Invoke-CoreOp -Op 'window' -Args $Args) }
    'mouse' { return (Invoke-InputOp -Op 'mouse' -Args $Args) }
    'key' { return (Invoke-InputOp -Op 'key' -Args $Args) }
    'ui_tree' { return (Invoke-UiaOp -Op 'ui_tree' -Args $Args) }
    'ui_find' { return (Invoke-UiaOp -Op 'ui_find' -Args $Args) }
    'ui_act' { return (Invoke-UiaOp -Op 'ui_act' -Args $Args) }
    'system' { return (Invoke-SystemOp -Args $Args) }
    default {
      throw [PcOpException]::new('E_UNKNOWN_OP', "unknown op '$Op'")
    }
  }
}

function Send-PcReady {
  $env = [ordered]@{}
  try { $env = Test-PcInteractive } catch { $env = [ordered]@{ interactive = $false; sessionId = -1 } }
  $payload = [ordered]@{
    ready          = $true
    protocol       = $script:PcProtocolVersion
    psVersion      = $PSVersionTable.PSVersion.ToString()
    pid            = $PID
    dpiAware       = [bool][DshPc.Win32]::IsDpiAware()
    dpi            = [int][DshPc.Win32]::GetDpi()
    uia            = [bool]('System.Windows.Automation.AutomationElement' -as [type])
    interactive    = [bool]$env.interactive
    sessionId      = [int]$env.sessionId
    user           = [string]$env:USERNAME
    scriptRoot     = $PSScriptRoot
  }
  Write-PcLine (ConvertTo-PcJson $payload)
}

# -- boot ---------------------------------------------------------------
try {
  $null = Enable-PcDpiAwareness
} catch {
  Write-PcDiagnostic ('dpi awareness failed: ' + $_.Exception.Message)
}

if (-not $NoReady) {
  Send-PcReady
}

$stdin = [Console]::In
while ($true) {
  $line = $stdin.ReadLine()
  if ($null -eq $line) { break }
  $line = $line.Trim()
  if ($line.Length -eq 0) { continue }

  $requestId = ''
  $shouldExit = $false
  try {
    $request = ConvertFrom-Json -InputObject $line
    $requestId = [string]$request.id
    $op = [string]$request.op
    if ([string]::IsNullOrWhiteSpace($op)) {
      throw [PcOpException]::new('E_BAD_REQUEST', 'missing op')
    }
    $argsTable = @{}
    if ($null -ne $request.PSObject.Properties['args'] -and $null -ne $request.args) {
      $converted = ConvertTo-PcHashtable $request.args
      if ($converted -is [System.Collections.IDictionary]) { $argsTable = $converted }
    }
    $result = Invoke-PcDispatch -Op $op -Args $argsTable
    $response = [ordered]@{ id = $requestId; ok = $true; result = $result }
    if ($op -eq 'shutdown') { $shouldExit = $true }
  }
  catch {
    $info = Resolve-PcErrorInfo $_
    Write-PcDiagnostic ("op failed: " + $info.code + ': ' + $info.message)
    $response = [ordered]@{
      id    = $requestId
      ok    = $false
      error = [ordered]@{
        code    = [string]$info.code
        message = [string]$info.message
        details = $info.details
      }
    }
  }

  try {
    Write-PcLine (ConvertTo-PcJson $response)
  }
  catch {
    $fallback = [ordered]@{
      id    = $requestId
      ok    = $false
      error = [ordered]@{ code = 'E_SERIALIZE'; message = 'failed to serialize response'; details = @{ } }
    }
    Write-PcLine (ConvertTo-PcJson $fallback)
  }

  if ($shouldExit) { break }
}

exit 0
