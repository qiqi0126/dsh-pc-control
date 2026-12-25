# dsh-pc-control / system.ps1
# System-level operations that the desktop tools (screen/window/mouse/key/uia)
# do not cover: processes, power state, audio, brightness, services, scheduled
# tasks, registry, environment variables, network, installed software, startup
# entries, file operations, and one bounded shell escape hatch.
#
# CONTRIBUTION RULES (identical to win32.ps1):
#   1. ASCII ONLY. Windows PowerShell 5.1 parses BOM-less scripts with the active
#      ANSI code page; non-ASCII literals get mangled. Localized text is built on
#      the Node side.
#   2. Windows PowerShell 5.1 / .NET Framework 4.x / C# 5 only.
#   3. Errors throw [PcOpException]::new('<CODE>', '<english detail>'[, details]).
#
# Every mutating action appends one line to an append-only audit ledger so the
# user can reconstruct what the agent did after the fact. The ledger never
# blocks an action and never throws.

Set-StrictMode -Version 2.0

# -- native surface -------------------------------------------------------
# Two independent Add-Type payloads: if the COM audio interop fails to compile on
# an unusual host, only volume control degrades instead of the whole plugin.
$script:PcSysDisplaySource = @'
using System;
using System.Runtime.InteropServices;

namespace DshPcSys
{
    public static class Display
    {
        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        private static extern IntPtr SendMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

        // Broadcast WM_SYSCOMMAND / SC_MONITORPOWER to every top-level window.
        public static void SetMonitorPower(int state)
        {
            SendMessage(new IntPtr(0xFFFF), 0x0112, new IntPtr(0xF170), new IntPtr(state));
        }
    }
}
'@

$script:PcSysAudioSource = @'
using System;
using System.Runtime.InteropServices;

namespace DshPcSys
{
    [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    internal class MMDeviceEnumerator { }

    [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceEnumerator
    {
        int EnumAudioEndpoints(int dataFlow, int dwStateMask, out IntPtr ppDevices);
        int GetDefaultAudioEndpoint(int dataFlow, int role, [MarshalAs(UnmanagedType.Interface)] out IMMDevice ppDevice);
        int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, [MarshalAs(UnmanagedType.Interface)] out IMMDevice ppDevice);
    }

    [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDevice
    {
        int Activate(ref Guid iid, int dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
        int OpenPropertyStore(int stgmAccess, out IntPtr ppProperties);
        int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
        int GetState(out int pdwState);
    }

    [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IAudioEndpointVolume
    {
        int RegisterControlChangeNotify(IntPtr pNotify);
        int UnregisterControlChangeNotify(IntPtr pNotify);
        int GetChannelCount(out uint pnChannelCount);
        int SetMasterVolumeLevel(float fLevelDB, ref Guid pguidEventContext);
        int SetMasterVolumeLevelScalar(float fLevel, ref Guid pguidEventContext);
        int GetMasterVolumeLevel(out float pfLevelDB);
        int GetMasterVolumeLevelScalar(out float pfLevel);
        int SetChannelVolumeLevel(uint nChannel, float fLevelDB, ref Guid pguidEventContext);
        int SetChannelVolumeLevelScalar(uint nChannel, float fLevel, ref Guid pguidEventContext);
        int GetChannelVolumeLevel(uint nChannel, out float pfLevelDB);
        int GetChannelVolumeLevelScalar(uint nChannel, out float pfLevel);
        int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, ref Guid pguidEventContext);
        int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
    }

    public static class Audio
    {
        private static IAudioEndpointVolume Endpoint()
        {
            IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)(new MMDeviceEnumerator());
            IMMDevice device;
            // dataFlow eRender = 0, role eMultimedia = 1
            int hr = enumerator.GetDefaultAudioEndpoint(0, 1, out device);
            if (hr != 0) throw new COMException("GetDefaultAudioEndpoint failed", hr);
            Guid iid = typeof(IAudioEndpointVolume).GUID;
            object raw;
            hr = device.Activate(ref iid, 1, IntPtr.Zero, out raw);
            if (hr != 0) throw new COMException("Activate failed", hr);
            return (IAudioEndpointVolume)raw;
        }

        public static int GetVolume()
        {
            float level;
            int hr = Endpoint().GetMasterVolumeLevelScalar(out level);
            if (hr != 0) throw new COMException("GetMasterVolumeLevelScalar failed", hr);
            return (int)Math.Round(level * 100f);
        }

        public static void SetVolume(int percent)
        {
            if (percent < 0) percent = 0;
            if (percent > 100) percent = 100;
            Guid context = Guid.Empty;
            int hr = Endpoint().SetMasterVolumeLevelScalar(percent / 100f, ref context);
            if (hr != 0) throw new COMException("SetMasterVolumeLevelScalar failed", hr);
        }

        public static bool GetMuted()
        {
            bool muted;
            int hr = Endpoint().GetMute(out muted);
            if (hr != 0) throw new COMException("GetMute failed", hr);
            return muted;
        }

        public static void SetMuted(bool muted)
        {
            Guid context = Guid.Empty;
            int hr = Endpoint().SetMute(muted, ref context);
            if (hr != 0) throw new COMException("SetMute failed", hr);
        }
    }
}
'@

if (-not ('DshPcSys.Display' -as [type])) {
  try {
    Add-Type -TypeDefinition $script:PcSysDisplaySource -Language CSharp -ErrorAction Stop
  } catch {
    [Console]::Error.WriteLine('[system] display interop failed: ' + $_.Exception.Message)
  }
}

$script:PcSysAudioReady = $false
if (-not ('DshPcSys.Audio' -as [type])) {
  try {
    Add-Type -TypeDefinition $script:PcSysAudioSource -Language CSharp -ErrorAction Stop
    $script:PcSysAudioReady = $true
  } catch {
    [Console]::Error.WriteLine('[system] audio interop failed: ' + $_.Exception.Message)
  }
} else {
  $script:PcSysAudioReady = $true
}

# -- shared helpers -------------------------------------------------------

function Test-PcSysAdmin {
  try {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
  } catch {
    return $false
  }
}

function Get-PcSysAuditPath {
  $base = $env:LOCALAPPDATA
  if ([string]::IsNullOrWhiteSpace($base)) { $base = $env:TEMP }
  return (Join-Path $base 'dsh-pc-control\audit.jsonl')
}

function Write-PcSysAudit {
  # Append-only ledger. Never throws: an audit failure must not fail the action.
  param([string]$Action, $Detail, [string]$Outcome)
  try {
    $path = Get-PcSysAuditPath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) {
      New-Item -ItemType Directory -Path $dir -Force -ErrorAction Stop | Out-Null
    }
    $entry = [ordered]@{
      ts      = (Get-Date).ToString('o')
      action  = $Action
      detail  = $Detail
      outcome = $Outcome
      user    = [string]$env:USERNAME
      pid     = $PID
    }
    $line = ConvertTo-Json -InputObject $entry -Depth 8 -Compress
    Add-Content -LiteralPath $path -Value $line -Encoding UTF8 -ErrorAction Stop
  } catch {
    # Best-effort only: a ledger failure must never fail the user's action.
  }
}

function Resolve-PcSysPath {
  # Expand %VARS%, ~ and relative paths, then return an absolute path.
  param([string]$Path, [switch]$AllowMissing)
  if ([string]::IsNullOrWhiteSpace($Path)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'path is required')
  }
  $expanded = [Environment]::ExpandEnvironmentVariables($Path)
  if ($expanded -eq '~') {
    $expanded = [Environment]::GetFolderPath('UserProfile')
  } elseif ($expanded.StartsWith('~/') -or $expanded.StartsWith('~\')) {
    $expanded = Join-Path ([Environment]::GetFolderPath('UserProfile')) $expanded.Substring(2)
  }
  try {
    if ($AllowMissing -and -not (Test-Path -LiteralPath $expanded)) {
      return [System.IO.Path]::GetFullPath($expanded)
    }
    $item = Get-Item -LiteralPath $expanded -Force -ErrorAction Stop
    return $item.FullName
  } catch {
    if ($AllowMissing) { return [System.IO.Path]::GetFullPath($expanded) }
    throw [PcOpException]::new('E_NOT_FOUND', "path not found: $expanded", @{ path = $Path })
  }
}

function ConvertTo-PcSysFileSize {
  param([double]$Bytes)
  if ($Bytes -ge 1073741824) { return ('{0:N2} GB' -f ($Bytes / 1073741824)) }
  if ($Bytes -ge 1048576) { return ('{0:N2} MB' -f ($Bytes / 1048576)) }
  if ($Bytes -ge 1024) { return ('{0:N1} KB' -f ($Bytes / 1024)) }
  return ('{0:N0} B' -f $Bytes)
}

function ConvertTo-PcSysRegistryPath {
  # Accept HKCU/HKLM/HKCR/HKU/HKCC shorthands as well as the legacy full names.
  param([string]$Path)
  if ([string]::IsNullOrWhiteSpace($Path)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'registry path is required')
  }
  $p = $Path.Trim()
  $map = [ordered]@{
    'HKCU'                                     = 'HKCU:'
    'HKEY_CURRENT_USER'                        = 'HKCU:'
    'HKLM'                                     = 'HKLM:'
    'HKEY_LOCAL_MACHINE'                       = 'HKLM:'
    'HKCR'                                     = 'Registry::HKEY_CLASSES_ROOT'
    'HKEY_CLASSES_ROOT'                        = 'Registry::HKEY_CLASSES_ROOT'
    'HKU'                                      = 'Registry::HKEY_USERS'
    'HKEY_USERS'                               = 'Registry::HKEY_USERS'
    'HKCC'                                     = 'Registry::HKEY_CURRENT_CONFIG'
    'HKEY_CURRENT_CONFIG'                      = 'Registry::HKEY_CURRENT_CONFIG'
  }
  foreach ($key in $map.Keys) {
    if ($p -eq $key) { return $map[$key] }
    if ($p.StartsWith($key + '\')) {
      $rest = $p.Substring($key.Length + 1)
      if ($map[$key].EndsWith(':')) { return ($map[$key] + '\' + $rest) }
      return ($map[$key] + '\' + $rest)
    }
  }
  throw [PcOpException]::new('E_BAD_ARGS', "registry path must start with HKCU/HKLM/HKCR/HKU/HKCC: $Path")
}

# -- action implementations ----------------------------------------------

function Invoke-PcSysInfo {
  $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
  $cpu = Get-CimInstance -ClassName Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
  $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction SilentlyContinue
  $volumes = @()
  foreach ($disk in (Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue)) {
    $volumes += [ordered]@{
      drive      = [string]$disk.DeviceID
      label      = [string]$disk.VolumeName
      totalBytes = [long]$disk.Size
      freeBytes  = [long]$disk.FreeSpace
      totalText  = (ConvertTo-PcSysFileSize ([double]$disk.Size))
      freeText   = (ConvertTo-PcSysFileSize ([double]$disk.FreeSpace))
    }
  }
  $boot = $null
  try { $boot = $os.LastBootUpTime } catch { $boot = $null }
  $uptimeMinutes = 0
  if ($null -ne $boot) {
    $uptimeMinutes = [int][Math]::Floor(((Get-Date) - $boot).TotalMinutes)
  }
  $cpuName = ''
  $cpuCores = 0
  $cpuLogical = 0
  if ($null -ne $cpu) {
    $cpuName = [string]$cpu.Name
    try { $cpuCores = [int]$cpu.NumberOfCores } catch { $cpuCores = 0 }
    try { $cpuLogical = [int]$cpu.NumberOfLogicalProcessors } catch { $cpuLogical = 0 }
  }
  $lastBootText = ''
  if ($null -ne $boot) { $lastBootText = [string]$boot.ToString('o') }
  $totalMem = [double]$os.TotalVisibleMemorySize
  $freeMem = [double]$os.FreePhysicalMemory
  $usedPct = 0
  if ($totalMem -gt 0) { $usedPct = [int][Math]::Round((1 - ($freeMem / $totalMem)) * 100) }
  return [ordered]@{
    hostname       = [string]$env:COMPUTERNAME
    user           = [string]$env:USERNAME
    domain         = [string]$env:USERDOMAIN
    isAdmin        = (Test-PcSysAdmin)
    osCaption      = [string]$os.Caption
    osVersion      = [string]$os.Version
    osBuild        = [string]$os.BuildNumber
    architecture   = [string]$os.OSArchitecture
    psVersion      = $PSVersionTable.PSVersion.ToString()
    cpuName        = $cpuName
    cpuCores       = $cpuCores
    cpuLogical     = $cpuLogical
    memoryTotalGb  = [Math]::Round([double]$os.TotalVisibleMemorySize / 1048576, 2)
    memoryFreeGb   = [Math]::Round([double]$os.FreePhysicalMemory / 1048576, 2)
    memoryUsedPct  = $usedPct
    uptimeMinutes  = $uptimeMinutes
    lastBoot       = $lastBootText
    volumes        = $volumes
    displays       = @(Get-PcMonitorList)
    screen         = (Get-PcScreenInfo)
  }
}

function Invoke-PcSysProcesses {
  [CmdletBinding()]
  param([hashtable]$Args)
  $filter = [string](Get-PcArg -OpArgs $Args -Name 'name' -Default '')
  $limit = [int](Get-PcArg -OpArgs $Args -Name 'limit' -Default 60)
  if ($limit -lt 1) { $limit = 1 }
  if ($limit -gt 500) { $limit = 500 }
  $sortBy = [string](Get-PcArg -OpArgs $Args -Name 'sortBy' -Default 'memory')
  $items = @()
  $procs = @()
  try {
    if ([string]::IsNullOrWhiteSpace($filter)) {
      $procs = Get-Process -ErrorAction SilentlyContinue
    } else {
      $procs = Get-Process -Name $filter -ErrorAction SilentlyContinue
    }
  } catch {
    $procs = @()
  }
  $total = 0
  foreach ($p in $procs) {
    $total += 1
    $path = ''
    try { $path = [string]$p.Path } catch { $path = '' }
    $title = ''
    try { $title = [string]$p.MainWindowTitle } catch { $title = '' }
    $startedAt = ''
    try { $startedAt = [string]$p.StartTime.ToString('o') } catch { $startedAt = '' }
    $threadCount = 0
    try { $threadCount = [int]$p.Threads.Count } catch { $threadCount = 0 }
    $handleCount = 0
    try { $handleCount = [int]$p.HandleCount } catch { $handleCount = 0 }
    $items += [ordered]@{
      pid           = [int]$p.Id
      name          = [string]$p.ProcessName
      memoryBytes   = [long]$p.WorkingSet64
      memoryText    = (ConvertTo-PcSysFileSize ([double]$p.WorkingSet64))
      threads       = $threadCount
      handles       = $handleCount
      startTime     = $startedAt
      path          = $path
      windowTitle   = $title
    }
  }
  if ($sortBy -eq 'name') {
    $items = @($items | Sort-Object { $_['name'] })
  } elseif ($sortBy -eq 'pid') {
    $items = @($items | Sort-Object { $_['pid'] })
  } else {
    $items = @($items | Sort-Object { $_['memoryBytes'] } -Descending)
  }
  $truncated = $false
  if ($items.Count -gt $limit) {
    $items = @($items[0..($limit - 1)])
    $truncated = $true
  }
  return [ordered]@{
    total     = $total
    returned  = $items.Count
    truncated = $truncated
    filter    = $filter
    sortBy    = $sortBy
    processes = $items
  }
}

function Invoke-PcSysProcessDetail {
  [CmdletBinding()]
  param([hashtable]$Args)
  $targetPid = Get-PcArg -OpArgs $Args -Name 'pid'
  $targetName = [string](Get-PcArg -OpArgs $Args -Name 'name' -Default '')
  $proc = $null
  if ($null -ne $targetPid) {
    $proc = Get-Process -Id ([int]$targetPid) -ErrorAction SilentlyContinue
  } elseif (-not [string]::IsNullOrWhiteSpace($targetName)) {
    $proc = Get-Process -Name $targetName -ErrorAction SilentlyContinue | Select-Object -First 1
  }
  if ($null -eq $proc) {
    throw [PcOpException]::new('E_NO_PROCESS', 'process not found', @{ pid = $targetPid; name = $targetName })
  }
  $path = ''
  try { $path = [string]$proc.Path } catch { $path = '' }
  $cmdline = ''
  try {
    $cim = Get-CimInstance -ClassName Win32_Process -Filter ("ProcessId=" + [int]$proc.Id) -ErrorAction Stop
    $cmdline = [string]$cim.CommandLine
  } catch { $cmdline = '' }
  $modules = @()
  try {
    foreach ($m in $proc.Modules) { $modules += [string]$m.ModuleName }
    if ($modules.Count -gt 80) { $modules = @($modules[0..79]) }
  } catch { $modules = @() }
  $startedAt = ''
  try { $startedAt = [string]$proc.StartTime.ToString('o') } catch { $startedAt = '' }
  $responding = $true
  try { $responding = [bool]$proc.Responding } catch { $responding = $true }
  $threadCount = 0
  try { $threadCount = [int]$proc.Threads.Count } catch { $threadCount = 0 }
  $handleCount = 0
  try { $handleCount = [int]$proc.HandleCount } catch { $handleCount = 0 }
  return [ordered]@{
    pid         = [int]$proc.Id
    name        = [string]$proc.ProcessName
    path        = $path
    commandLine = $cmdline
    memoryText  = (ConvertTo-PcSysFileSize ([double]$proc.WorkingSet64))
    peakText    = (ConvertTo-PcSysFileSize ([double]$proc.PeakWorkingSet64))
    threads     = $threadCount
    handles     = $handleCount
    startTime   = $startedAt
    responding  = $responding
    modules     = $modules
  }
}

function Invoke-PcSysRun {
  [CmdletBinding()]
  param([hashtable]$Args)
  $program = [string](Get-PcArg -OpArgs $Args -Name 'program' -Default '')
  if ([string]::IsNullOrWhiteSpace($program)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'program is required')
  }
  $target = $program
  # Bare executable names and URLs both go through Start-Process untouched; only
  # environment variables and ~ need expanding.
  $target = [Environment]::ExpandEnvironmentVariables($target)
  if ($target -eq '~') { $target = [Environment]::GetFolderPath('UserProfile') }

  $argLine = [string](Get-PcArg -OpArgs $Args -Name 'arguments' -Default '')
  $workdir = [string](Get-PcArg -OpArgs $Args -Name 'workDir' -Default '')
  $wait = [bool](Get-PcArg -OpArgs $Args -Name 'wait' -Default $false)
  $elevated = [bool](Get-PcArg -OpArgs $Args -Name 'elevated' -Default $false)
  $waitMs = [int](Get-PcArg -OpArgs $Args -Name 'timeoutMs' -Default 20000)
  $hide = [bool](Get-PcArg -OpArgs $Args -Name 'hidden' -Default $false)

  $startArgs = @{ FilePath = $target; PassThru = $true }
  if (-not [string]::IsNullOrWhiteSpace($argLine)) {
    $startArgs['ArgumentList'] = $argLine
  }
  if (-not [string]::IsNullOrWhiteSpace($workdir)) {
    $startArgs['WorkingDirectory'] = [Environment]::ExpandEnvironmentVariables($workdir)
  }
  if ($elevated) { $startArgs['Verb'] = 'RunAs' }
  if ($hide) { $startArgs['WindowStyle'] = 'Hidden' }

  Write-PcSysAudit -Action 'run' -Detail @{ program = $target; arguments = $argLine; elevated = $elevated } -Outcome 'attempt'
  try {
    $proc = Start-Process @startArgs -ErrorAction Stop
  } catch {
    Write-PcSysAudit -Action 'run' -Detail @{ program = $target } -Outcome 'failed'
    throw [PcOpException]::new('E_RUN_FAILED', ("failed to start '" + $target + "': " + $_.Exception.Message), @{ program = $target })
  }

  if ($wait) {
    $exited = $false
    try {
      $exited = $proc.WaitForExit($waitMs)
    } catch {
      $exited = $false
    }
    if (-not $exited) {
      Write-PcSysAudit -Action 'run' -Detail @{ program = $target } -Outcome 'timeout'
      return [ordered]@{
        program  = $target
        pid      = [int]$proc.Id
        waited   = $true
        exited   = $false
        timedOut = $true
        timeoutMs = $waitMs
      }
    }
    $exitCode = $null
    try { $exitCode = [int]$proc.ExitCode } catch { $exitCode = $null }
    Write-PcSysAudit -Action 'run' -Detail @{ program = $target; exitCode = $exitCode } -Outcome 'ok'
    return [ordered]@{
      program  = $target
      pid      = [int]$proc.Id
      waited   = $true
      exited   = $true
      exitCode = $exitCode
    }
  }

  Write-PcSysAudit -Action 'run' -Detail @{ program = $target; pid = [int]$proc.Id } -Outcome 'ok'
  return [ordered]@{
    program = $target
    pid     = [int]$proc.Id
    waited  = $false
  }
}

function Invoke-PcSysKill {
  [CmdletBinding()]
  param([hashtable]$Args)
  $targetPid = Get-PcArg -OpArgs $Args -Name 'pid'
  $targetName = [string](Get-PcArg -OpArgs $Args -Name 'name' -Default '')
  $force = [bool](Get-PcArg -OpArgs $Args -Name 'force' -Default $true)

  if ($null -eq $targetPid -and [string]::IsNullOrWhiteSpace($targetName)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'kill needs either pid or name')
  }

  $victims = @()
  if ($null -ne $targetPid) {
    $one = Get-Process -Id ([int]$targetPid) -ErrorAction SilentlyContinue
    if ($null -eq $one) {
      throw [PcOpException]::new('E_NO_PROCESS', ("no process with pid " + [int]$targetPid), @{ pid = [int]$targetPid })
    }
    $victims = @($one)
  } else {
    $victims = @(Get-Process -Name $targetName -ErrorAction SilentlyContinue)
    if ($victims.Count -eq 0) {
      throw [PcOpException]::new('E_NO_PROCESS', ("no process named '" + $targetName + "'"), @{ name = $targetName })
    }
  }

  $killed = @()
  $failed = @()
  foreach ($v in $victims) {
    $entry = [ordered]@{ pid = [int]$v.Id; name = [string]$v.ProcessName }
    try {
      Stop-Process -Id $v.Id -Force:$force -ErrorAction Stop
      $killed += $entry
    } catch {
      $entry['error'] = [string]$_.Exception.Message
      $failed += $entry
    }
  }
  Write-PcSysAudit -Action 'kill' -Detail @{ killed = $killed; failed = $failed; force = $force } -Outcome 'done'
  return [ordered]@{
    killed  = $killed
    failed  = $failed
    total   = $victims.Count
    force   = $force
  }
}

function Invoke-PcSysPower {
  [CmdletBinding()]
  param([hashtable]$Args)
  $mode = [string](Get-PcArg -OpArgs $Args -Name 'mode' -Default '')
  $delay = [int](Get-PcArg -OpArgs $Args -Name 'delaySeconds' -Default 10)
  if ($delay -lt 0) { $delay = 0 }
  if ($delay -gt 600) { $delay = 600 }

  switch ($mode) {
    'shutdown' {
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'shutdown'; delaySeconds = $delay } -Outcome 'attempt'
      Start-Process -FilePath 'shutdown.exe' -ArgumentList '/s', '/t', [string]$delay -WindowStyle Hidden -ErrorAction Stop
      return [ordered]@{ mode = 'shutdown'; delaySeconds = $delay; cancellable = $true; note = 'use power mode=cancel to abort' }
    }
    'restart' {
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'restart'; delaySeconds = $delay } -Outcome 'attempt'
      Start-Process -FilePath 'shutdown.exe' -ArgumentList '/r', '/t', [string]$delay -WindowStyle Hidden -ErrorAction Stop
      return [ordered]@{ mode = 'restart'; delaySeconds = $delay; cancellable = $true; note = 'use power mode=cancel to abort' }
    }
    'cancel' {
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'cancel' } -Outcome 'attempt'
      Start-Process -FilePath 'shutdown.exe' -ArgumentList '/a' -WindowStyle Hidden -Wait -ErrorAction Stop
      return [ordered]@{ mode = 'cancel'; cancelled = $true }
    }
    'logoff' {
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'logoff' } -Outcome 'attempt'
      Start-Process -FilePath 'shutdown.exe' -ArgumentList '/l' -WindowStyle Hidden -ErrorAction Stop
      return [ordered]@{ mode = 'logoff'; cancelled = $false }
    }
    'sleep' {
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'sleep' } -Outcome 'attempt'
      Start-Process -FilePath 'rundll32.exe' -ArgumentList 'powrprof.dll,SetSuspendState', '0,1,0' -WindowStyle Hidden -ErrorAction Stop
      return [ordered]@{ mode = 'sleep'; note = 'system suspends; if hibernate is enabled this hibernates instead' }
    }
    'hibernate' {
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'hibernate' } -Outcome 'attempt'
      Start-Process -FilePath 'shutdown.exe' -ArgumentList '/h' -WindowStyle Hidden -ErrorAction Stop
      return [ordered]@{ mode = 'hibernate' }
    }
    'lock' {
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'lock' } -Outcome 'attempt'
      Start-Process -FilePath 'rundll32.exe' -ArgumentList 'user32.dll,LockWorkStation' -WindowStyle Hidden -ErrorAction Stop
      return [ordered]@{ mode = 'lock'; locked = $true }
    }
    'screenoff' {
      if (-not ('DshPcSys.Display' -as [type])) {
        throw [PcOpException]::new('E_NO_DISPLAY_API', 'display interop unavailable on this host')
      }
      [DshPcSys.Display]::SetMonitorPower(2)
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'screenoff' } -Outcome 'ok'
      return [ordered]@{ mode = 'screenoff' }
    }
    'screenon' {
      if (-not ('DshPcSys.Display' -as [type])) {
        throw [PcOpException]::new('E_NO_DISPLAY_API', 'display interop unavailable on this host')
      }
      [DshPcSys.Display]::SetMonitorPower(-1)
      Write-PcSysAudit -Action 'power' -Detail @{ mode = 'screenon' } -Outcome 'ok'
      return [ordered]@{ mode = 'screenon' }
    }
    default {
      throw [PcOpException]::new('E_BAD_ARGS', "unknown power mode '" + $mode + "'")
    }
  }
}

function Invoke-PcSysVolume {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -OpArgs $Args -Name 'op' -Default 'get')
  if (-not $script:PcSysAudioReady) {
    throw [PcOpException]::new('E_NO_AUDIO_API', 'audio interop unavailable on this host')
  }
  $before = $null
  try { $before = [DshPcSys.Audio]::GetVolume() } catch { $before = $null }

  switch ($action) {
    'get' {
      $level = [DshPcSys.Audio]::GetVolume()
      $muted = [DshPcSys.Audio]::GetMuted()
      return [ordered]@{ level = [int]$level; muted = [bool]$muted }
    }
    'set' {
      $level = Get-PcArg -OpArgs $Args -Name 'level'
      if ($null -eq $level) {
        throw [PcOpException]::new('E_BAD_ARGS', 'volume action=set needs level (0-100)')
      }
      $value = [int]$level
      if ($value -lt 0) { $value = 0 }
      if ($value -gt 100) { $value = 100 }
      [DshPcSys.Audio]::SetVolume($value)
      Write-PcSysAudit -Action 'volume' -Detail @{ action = 'set'; from = $before; to = $value } -Outcome 'ok'
      return [ordered]@{ level = [int][DshPcSys.Audio]::GetVolume(); previous = $before; muted = [bool][DshPcSys.Audio]::GetMuted() }
    }
    'up' {
      $step = [int](Get-PcArg -OpArgs $Args -Name 'step' -Default 10)
      $target = [Math]::Min(100, ([int][DshPcSys.Audio]::GetVolume()) + $step)
      [DshPcSys.Audio]::SetVolume($target)
      Write-PcSysAudit -Action 'volume' -Detail @{ action = 'up'; to = $target } -Outcome 'ok'
      return [ordered]@{ level = [int][DshPcSys.Audio]::GetVolume(); previous = $before; step = $step }
    }
    'down' {
      $step = [int](Get-PcArg -OpArgs $Args -Name 'step' -Default 10)
      $target = [Math]::Max(0, ([int][DshPcSys.Audio]::GetVolume()) - $step)
      [DshPcSys.Audio]::SetVolume($target)
      Write-PcSysAudit -Action 'volume' -Detail @{ action = 'down'; to = $target } -Outcome 'ok'
      return [ordered]@{ level = [int][DshPcSys.Audio]::GetVolume(); previous = $before; step = $step }
    }
    'mute' {
      [DshPcSys.Audio]::SetMuted($true)
      Write-PcSysAudit -Action 'volume' -Detail @{ action = 'mute' } -Outcome 'ok'
      return [ordered]@{ muted = $true; level = [int][DshPcSys.Audio]::GetVolume() }
    }
    'unmute' {
      [DshPcSys.Audio]::SetMuted($false)
      Write-PcSysAudit -Action 'volume' -Detail @{ action = 'unmute' } -Outcome 'ok'
      return [ordered]@{ muted = $false; level = [int][DshPcSys.Audio]::GetVolume() }
    }
    'toggle' {
      $muted = [DshPcSys.Audio]::GetMuted()
      [DshPcSys.Audio]::SetMuted(-not $muted)
      Write-PcSysAudit -Action 'volume' -Detail @{ action = 'toggle'; to = (-not $muted) } -Outcome 'ok'
      return [ordered]@{ muted = (-not $muted); level = [int][DshPcSys.Audio]::GetVolume() }
    }
    default {
      throw [PcOpException]::new('E_BAD_ARGS', "unknown volume action '" + $action + "'")
    }
  }
}

function Invoke-PcSysBrightness {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -OpArgs $Args -Name 'op' -Default 'get')
  $methods = @()
  try {
    $methods = @(Get-CimInstance -Namespace 'root/WMI' -ClassName 'WmiMonitorBrightnessMethods' -ErrorAction Stop)
  } catch {
    throw [PcOpException]::new('E_NO_BRIGHTNESS', 'this display does not expose WMI brightness control (external monitors usually do not)')
  }
  if ($methods.Count -eq 0) {
    throw [PcOpException]::new('E_NO_BRIGHTNESS', 'no brightness-capable display found')
  }
  if ($action -eq 'get') {
    $current = @()
    try {
      $current = @(Get-CimInstance -Namespace 'root/WMI' -ClassName 'WmiMonitorBrightness' -ErrorAction Stop)
    } catch { $current = @() }
    $level = 0
    if ($current.Count -gt 0) { $level = [int]$current[0].CurrentBrightness }
    return [ordered]@{ level = $level; displays = $methods.Count }
  }
  if ($action -eq 'set') {
    $level = Get-PcArg -OpArgs $Args -Name 'level'
    if ($null -eq $level) {
      throw [PcOpException]::new('E_BAD_ARGS', 'brightness action=set needs level (0-100)')
    }
    $value = [int]$level
    if ($value -lt 0) { $value = 0 }
    if ($value -gt 100) { $value = 100 }
    foreach ($m in $methods) { [void]$m.WmiSetBrightness(1, $value) }
    Write-PcSysAudit -Action 'brightness' -Detail @{ level = $value } -Outcome 'ok'
    return [ordered]@{ level = $value; applied = $methods.Count }
  }
  throw [PcOpException]::new('E_BAD_ARGS', "unknown brightness action '" + $action + "'")
}

function Invoke-PcSysNotify {
  [CmdletBinding()]
  param([hashtable]$Args)
  $title = [string](Get-PcArg -OpArgs $Args -Name 'title' -Default 'DeepSeek Harness')
  $message = [string](Get-PcArg -OpArgs $Args -Name 'message' -Default '')
  if ([string]::IsNullOrWhiteSpace($message)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'notify needs message')
  }
  # WinRT toast on Windows 10/11 through Windows PowerShell 5.1.
  $delivered = 'toast'
  try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom, ContentType = WindowsRuntime]
    $template = [Windows.UI.Notifications.ToastTemplateType]::ToastText02
    $xml = [Windows.UI.Notifications.ToastNotificationManager]::GetTemplateContent($template)
    $texts = $xml.GetElementsByTagName('text')
    $texts.Item(0).AppendChild($xml.CreateTextNode($title)) | Out-Null
    $texts.Item(1).AppendChild($xml.CreateTextNode($message)) | Out-Null
    $toast = [Windows.UI.Notifications.ToastNotification]::new($xml)
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show($toast)
  } catch {
    $delivered = 'msg'
    try {
      $args2 = @($title + ': ' + $message)
      Start-Process -FilePath 'msg.exe' -ArgumentList ('* /TIME:15 ' + $title + ': ' + $message) -WindowStyle Hidden -ErrorAction Stop | Out-Null
    } catch {
      throw [PcOpException]::new('E_NOTIFY_FAILED', ("could not deliver notification: " + $_.Exception.Message))
    }
  }
  Write-PcSysAudit -Action 'notify' -Detail @{ title = $title; channel = $delivered } -Outcome 'ok'
  return [ordered]@{ delivered = $true; channel = $delivered; title = $title }
}

function Invoke-PcSysService {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -OpArgs $Args -Name 'op' -Default 'list')
  $name = [string](Get-PcArg -OpArgs $Args -Name 'name' -Default '')
  $filter = [string](Get-PcArg -OpArgs $Args -Name 'filter' -Default '')

  if ($action -eq 'list') {
    $rows = @()
    $services = @()
    if (-not [string]::IsNullOrWhiteSpace($filter)) {
      $services = @(Get-Service -Name ('*' + $filter + '*') -ErrorAction SilentlyContinue)
    } else {
      $services = @(Get-Service -ErrorAction SilentlyContinue)
    }
    foreach ($s in $services) {
      $startType = ''
      try {
        $cim = Get-CimInstance -ClassName Win32_Service -Filter ("Name='" + $s.Name + "'") -ErrorAction Stop
        $startType = [string]$cim.StartMode
      } catch { $startType = '' }
      $rows += [ordered]@{
        name        = [string]$s.Name
        displayName = [string]$s.DisplayName
        status      = [string]$s.Status
        startType   = $startType
      }
    }
    $rows = @($rows | Sort-Object { $_['name'] })
    $total = $rows.Count
    if ($rows.Count -gt 200) { $rows = @($rows[0..199]) }
    return [ordered]@{ total = $total; returned = $rows.Count; services = $rows }
  }

  if ([string]::IsNullOrWhiteSpace($name)) {
    throw [PcOpException]::new('E_BAD_ARGS', ("service action=" + $action + " needs name"))
  }
  $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
  if ($null -eq $svc) {
    throw [PcOpException]::new('E_NO_SERVICE', ("no service named '" + $name + "'"), @{ name = $name })
  }
  Write-PcSysAudit -Action 'service' -Detail @{ action = $action; name = $name } -Outcome 'attempt'
  try {
    if ($action -eq 'start') { Start-Service -Name $name -ErrorAction Stop }
    elseif ($action -eq 'stop') { Stop-Service -Name $name -Force -ErrorAction Stop }
    elseif ($action -eq 'restart') { Restart-Service -Name $name -Force -ErrorAction Stop }
    else { throw [PcOpException]::new('E_BAD_ARGS', "unknown service action '" + $action + "'") }
  } catch {
    if ($_ -is [PcOpException]) { throw }
    Write-PcSysAudit -Action 'service' -Detail @{ action = $action; name = $name } -Outcome 'failed'
    throw [PcOpException]::new('E_SERVICE_FAILED', ("service '" + $name + "' " + $action + " failed: " + $_.Exception.Message), @{ name = $name; hint = 'requires elevation' })
  }
  $after = Get-Service -Name $name -ErrorAction SilentlyContinue
  $status = ''
  if ($null -ne $after) { $status = [string]$after.Status }
  Write-PcSysAudit -Action 'service' -Detail @{ action = $action; name = $name; status = $status } -Outcome 'ok'
  return [ordered]@{ name = $name; action = $action; status = $status }
}

function Invoke-PcSysTask {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -OpArgs $Args -Name 'op' -Default 'list')
  $name = [string](Get-PcArg -OpArgs $Args -Name 'name' -Default '')
  $filter = [string](Get-PcArg -OpArgs $Args -Name 'filter' -Default '')

  if ($action -eq 'list') {
    $rows = @()
    $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue)
    foreach ($t in $tasks) {
      if (-not [string]::IsNullOrWhiteSpace($filter)) {
        if (-not ([string]$t.TaskName -like ('*' + $filter + '*')) -and -not ([string]$t.TaskPath -like ('*' + $filter + '*'))) { continue }
      }
      $state = ''
      try { $state = [string]$t.State } catch { $state = '' }
      $rows += [ordered]@{
        name = [string]$t.TaskName
        path = [string]$t.TaskPath
        state = $state
      }
    }
    $total = $rows.Count
    if ($rows.Count -gt 150) { $rows = @($rows[0..149]) }
    return [ordered]@{ total = $total; returned = $rows.Count; tasks = $rows }
  }

  if ([string]::IsNullOrWhiteSpace($name)) {
    throw [PcOpException]::new('E_BAD_ARGS', ("task action=" + $action + " needs name"))
  }
  Write-PcSysAudit -Action 'task' -Detail @{ action = $action; name = $name } -Outcome 'attempt'
  try {
    if ($action -eq 'run') {
      Start-ScheduledTask -TaskName $name -ErrorAction Stop
      return [ordered]@{ name = $name; action = 'run'; started = $true }
    }
    if ($action -eq 'end') {
      Stop-ScheduledTask -TaskName $name -ErrorAction Stop
      return [ordered]@{ name = $name; action = 'end'; stopped = $true }
    }
    if ($action -eq 'delete') {
      Unregister-ScheduledTask -TaskName $name -Confirm:$false -ErrorAction Stop
      return [ordered]@{ name = $name; action = 'delete'; deleted = $true }
    }
    if ($action -eq 'disable') {
      Disable-ScheduledTask -TaskName $name -ErrorAction Stop | Out-Null
      return [ordered]@{ name = $name; action = 'disable'; disabled = $true }
    }
    if ($action -eq 'enable') {
      Enable-ScheduledTask -TaskName $name -ErrorAction Stop | Out-Null
      return [ordered]@{ name = $name; action = 'enable'; enabled = $true }
    }
    throw [PcOpException]::new('E_BAD_ARGS', "unknown task action '" + $action + "'")
  } catch {
    if ($_ -is [PcOpException]) { throw }
    Write-PcSysAudit -Action 'task' -Detail @{ action = $action; name = $name } -Outcome 'failed'
    throw [PcOpException]::new('E_TASK_FAILED', ("scheduled task '" + $name + "' " + $action + " failed: " + $_.Exception.Message), @{ name = $name })
  }
}

function Invoke-PcSysRegistry {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -OpArgs $Args -Name 'op' -Default 'get')
  $rawPath = [string](Get-PcArg -OpArgs $Args -Name 'path' -Default '')
  $path = ConvertTo-PcSysRegistryPath $rawPath
  $name = [string](Get-PcArg -OpArgs $Args -Name 'name' -Default '')
  $value = Get-PcArg -OpArgs $Args -Name 'value'
  $type = [string](Get-PcArg -OpArgs $Args -Name 'type' -Default 'String')

  if ($action -eq 'get') {
    if (-not (Test-Path -LiteralPath $path)) {
      throw [PcOpException]::new('E_NO_REGISTRY', ("registry key not found: " + $rawPath), @{ path = $rawPath })
    }
    if ([string]::IsNullOrWhiteSpace($name)) {
      $prop = Get-ItemProperty -LiteralPath $path -ErrorAction Stop
      $entries = @()
      foreach ($p in $prop.PSObject.Properties) {
        if ($p.Name -like 'PS*') { continue }
        $entries += [ordered]@{ name = [string]$p.Name; value = $p.Value; kind = [string]$p.MemberType }
      }
      return [ordered]@{ path = $rawPath; kind = 'key'; count = $entries.Count; values = $entries }
    }
    $one = Get-ItemProperty -LiteralPath $path -Name $name -ErrorAction SilentlyContinue
    if ($null -eq $one) {
      return [ordered]@{ path = $rawPath; name = $name; exists = $false }
    }
    return [ordered]@{ path = $rawPath; name = $name; exists = $true; value = $one.$name }
  }

  if ($action -eq 'set') {
    if ([string]::IsNullOrWhiteSpace($name)) {
      throw [PcOpException]::new('E_BAD_ARGS', 'registry action=set needs name')
    }
    Write-PcSysAudit -Action 'registry' -Detail @{ action = 'set'; path = $rawPath; name = $name; value = $value; type = $type } -Outcome 'attempt'
    try {
      if (-not (Test-Path -LiteralPath $path)) {
        New-Item -Path $path -Force -ErrorAction Stop | Out-Null
      }
      $resolved = $value
      if ($type -eq 'DWord') { $resolved = [int]$value }
      elseif ($type -eq 'QWord') { $resolved = [long]$value }
      elseif ($type -eq 'MultiString') {
        if ($value -is [System.Array]) { $resolved = [string[]]$value }
        else { $resolved = [string[]]([string]$value).Split([char]"`n") }
      }
      New-ItemProperty -LiteralPath $path -Name $name -Value $resolved -PropertyType $type -Force -ErrorAction Stop | Out-Null
    } catch {
      Write-PcSysAudit -Action 'registry' -Detail @{ action = 'set'; path = $rawPath; name = $name } -Outcome 'failed'
      throw [PcOpException]::new('E_REGISTRY_FAILED', ("registry write failed: " + $_.Exception.Message), @{ path = $rawPath; hint = 'HKLM needs elevation' })
    }
    Write-PcSysAudit -Action 'registry' -Detail @{ action = 'set'; path = $rawPath; name = $name } -Outcome 'ok'
    return [ordered]@{ path = $rawPath; name = $name; written = $true; type = $type }
  }

  if ($action -eq 'delete') {
    Write-PcSysAudit -Action 'registry' -Detail @{ action = 'delete'; path = $rawPath; name = $name } -Outcome 'attempt'
    try {
      if ([string]::IsNullOrWhiteSpace($name)) {
        if (-not (Test-Path -LiteralPath $path)) { return [ordered]@{ path = $rawPath; deleted = $false; reason = 'not found' } }
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction Stop
        Write-PcSysAudit -Action 'registry' -Detail @{ action = 'delete-key'; path = $rawPath } -Outcome 'ok'
        return [ordered]@{ path = $rawPath; deleted = $true; kind = 'key' }
      }
      Remove-ItemProperty -LiteralPath $path -Name $name -Force -ErrorAction Stop
      Write-PcSysAudit -Action 'registry' -Detail @{ action = 'delete'; path = $rawPath; name = $name } -Outcome 'ok'
      return [ordered]@{ path = $rawPath; name = $name; deleted = $true; kind = 'value' }
    } catch {
      Write-PcSysAudit -Action 'registry' -Detail @{ action = 'delete'; path = $rawPath; name = $name } -Outcome 'failed'
      throw [PcOpException]::new('E_REGISTRY_FAILED', ("registry delete failed: " + $_.Exception.Message), @{ path = $rawPath })
    }
  }

  throw [PcOpException]::new('E_BAD_ARGS', "unknown registry action '" + $action + "'")
}

function Invoke-PcSysEnv {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -OpArgs $Args -Name 'op' -Default 'get')
  $name = [string](Get-PcArg -OpArgs $Args -Name 'name' -Default '')
  $scope = [string](Get-PcArg -OpArgs $Args -Name 'scope' -Default 'User')
  $value = Get-PcArg -OpArgs $Args -Name 'value'

  if ($action -eq 'list') {
    $rows = @()
    foreach ($key in [Environment]::GetEnvironmentVariables($scope).Keys) {
      $rows += [ordered]@{ name = [string]$key; value = [string][Environment]::GetEnvironmentVariable([string]$key, $scope) }
    }
    return [ordered]@{ scope = $scope; count = $rows.Count; variables = $rows }
  }
  if ([string]::IsNullOrWhiteSpace($name)) {
    throw [PcOpException]::new('E_BAD_ARGS', ("env action=" + $action + " needs name"))
  }
  if ($action -eq 'get') {
    $current = [Environment]::GetEnvironmentVariable($name, $scope)
    if ($null -eq $current) { return [ordered]@{ name = $name; scope = $scope; exists = $false } }
    return [ordered]@{ name = $name; scope = $scope; exists = $true; value = $current }
  }
  if ($action -eq 'set') {
    Write-PcSysAudit -Action 'env' -Detail @{ action = 'set'; name = $name; scope = $scope } -Outcome 'attempt'
    [Environment]::SetEnvironmentVariable($name, [string]$value, $scope)
    Write-PcSysAudit -Action 'env' -Detail @{ action = 'set'; name = $name; scope = $scope } -Outcome 'ok'
    return [ordered]@{ name = $name; scope = $scope; written = $true }
  }
  if ($action -eq 'delete') {
    Write-PcSysAudit -Action 'env' -Detail @{ action = 'delete'; name = $name; scope = $scope } -Outcome 'attempt'
    [Environment]::SetEnvironmentVariable($name, $null, $scope)
    Write-PcSysAudit -Action 'env' -Detail @{ action = 'delete'; name = $name; scope = $scope } -Outcome 'ok'
    return [ordered]@{ name = $name; scope = $scope; deleted = $true }
  }
  throw [PcOpException]::new('E_BAD_ARGS', "unknown env action '" + $action + "'")
}

function Invoke-PcSysNetwork {
  $adapters = @()
  try {
    foreach ($a in (Get-NetAdapter -ErrorAction Stop)) {
      $addresses = @()
      try {
        foreach ($ip in (Get-NetIPAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue)) {
          $addresses += [ordered]@{ address = [string]$ip.IPAddress; family = [string]$ip.AddressFamily; prefix = [int]$ip.PrefixLength }
        }
      } catch { $addresses = @() }
      $gateways = @()
      try {
        foreach ($g in (Get-NetRoute -InterfaceIndex $a.ifIndex -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)) {
          $gateways += [string]$g.NextHop
        }
      } catch { $gateways = @() }
      $dns = @()
      try {
        foreach ($d in (Get-DnsClientServerAddress -InterfaceIndex $a.ifIndex -ErrorAction SilentlyContinue)) {
          foreach ($s in $d.ServerAddresses) { $dns += [string]$s }
        }
      } catch { $dns = @() }
      $adapters += [ordered]@{
        name        = [string]$a.Name
        description = [string]$a.InterfaceDescription
        status      = [string]$a.Status
        linkSpeed   = [string]$a.LinkSpeed
        mac         = [string]$a.MacAddress
        addresses   = $addresses
        gateways    = $gateways
        dns         = $dns
      }
    }
  } catch {
    throw [PcOpException]::new('E_NETWORK', ("enumerating adapters failed: " + $_.Exception.Message))
  }
  $connections = @()
  try {
    foreach ($c in (Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Select-Object -First 40)) {
      $procName = ''
      try { $procName = (Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue).ProcessName } catch { $procName = '' }
      $connections += [ordered]@{
        local   = ([string]$c.LocalAddress + ':' + [string]$c.LocalPort)
        remote  = ([string]$c.RemoteAddress + ':' + [string]$c.RemotePort)
        pid     = [int]$c.OwningProcess
        process = $procName
      }
    }
  } catch { $connections = @() }
  return [ordered]@{
    hostname    = [string]$env:COMPUTERNAME
    adapters    = $adapters
    connections = $connections
  }
}

function Get-PcSysProp {
  # StrictMode 2.0 throws on missing properties, and registry records are sparse.
  param($Object, [string]$Name, $Default = '')
  if ($null -eq $Object) { return $Default }
  $prop = $Object.PSObject.Properties[$Name]
  if ($null -eq $prop) { return $Default }
  if ($null -eq $prop.Value) { return $Default }
  return $prop.Value
}

function Invoke-PcSysInstalled {
  [CmdletBinding()]
  param([hashtable]$Args)
  $filter = [string](Get-PcArg -OpArgs $Args -Name 'filter' -Default '')
  $roots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
  )
  $seen = @{}
  $apps = @()
  foreach ($root in $roots) {
    foreach ($item in (Get-ItemProperty -Path $root -ErrorAction SilentlyContinue)) {
      $displayName = [string](Get-PcSysProp -Object $item -Name 'DisplayName')
      if ([string]::IsNullOrWhiteSpace($displayName)) { continue }
      if (-not [string]::IsNullOrWhiteSpace($filter)) {
        if ($displayName -notlike ('*' + $filter + '*')) { continue }
      }
      $key = $displayName.ToLowerInvariant()
      if ($seen.ContainsKey($key)) { continue }
      $seen[$key] = $true
      $estimated = Get-PcSysProp -Object $item -Name 'EstimatedSize' -Default $null
      $sizeMb = 0
      if ($null -ne $estimated) { $sizeMb = [double][Math]::Round([double]$estimated / 1024, 1) }
      $apps += [ordered]@{
        name        = $displayName
        version     = [string](Get-PcSysProp -Object $item -Name 'DisplayVersion')
        publisher   = [string](Get-PcSysProp -Object $item -Name 'Publisher')
        installDate = [string](Get-PcSysProp -Object $item -Name 'InstallDate')
        location    = [string](Get-PcSysProp -Object $item -Name 'InstallLocation')
        sizeMb      = $sizeMb
      }
    }
  }
  $apps = @($apps | Sort-Object { $_['name'] })
  $total = $apps.Count
  if ($apps.Count -gt 300) { $apps = @($apps[0..299]) }
  return [ordered]@{ total = $total; returned = $apps.Count; filter = $filter; applications = $apps }
}

function Invoke-PcSysStartup {
  $entries = @()
  $runKeys = @(
    @{ hive = 'HKCU'; path = 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' },
    @{ hive = 'HKLM'; path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' },
    @{ hive = 'HKLM'; path = 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run' }
  )
  foreach ($rk in $runKeys) {
    if (-not (Test-Path -LiteralPath $rk.path)) { continue }
    $props = Get-ItemProperty -LiteralPath $rk.path -ErrorAction SilentlyContinue
    foreach ($p in $props.PSObject.Properties) {
      if ($p.Name -like 'PS*') { continue }
      $entries += [ordered]@{ source = $rk.path; hive = $rk.hive; name = [string]$p.Name; command = [string]$p.Value }
    }
  }
  $folders = @(
    (Join-Path ([Environment]::GetFolderPath('Startup')) ''),
    (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\StartUp')
  )
  foreach ($folder in $folders) {
    try {
      if (-not (Test-Path -LiteralPath $folder)) { continue }
      foreach ($f in (Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue)) {
        $entries += [ordered]@{ source = $folder; hive = 'folder'; name = [string]$f.Name; command = [string]$f.FullName }
      }
    } catch { }
  }
  return [ordered]@{ count = $entries.Count; entries = $entries }
}

function Invoke-PcSysFileOp {
  [CmdletBinding()]
  param([hashtable]$Args)
  $action = [string](Get-PcArg -OpArgs $Args -Name 'op' -Default 'list')
  $rawPath = [string](Get-PcArg -OpArgs $Args -Name 'path' -Default '')

  if ($action -eq 'search') {
    $pattern = [string](Get-PcArg -OpArgs $Args -Name 'pattern' -Default '*')
    $root = ''
    if ([string]::IsNullOrWhiteSpace($rawPath)) {
      $root = [Environment]::GetFolderPath('UserProfile')
    } else {
      $root = Resolve-PcSysPath -Path $rawPath
    }
    $max = [int](Get-PcArg -OpArgs $Args -Name 'maxResults' -Default 80)
    if ($max -lt 1) { $max = 1 }
    if ($max -gt 500) { $max = 500 }
    $found = @()
    try {
      foreach ($f in (Get-ChildItem -LiteralPath $root -Filter $pattern -Recurse -ErrorAction SilentlyContinue -Force | Select-Object -First $max)) {
        $found += [ordered]@{
          path     = [string]$f.FullName
          isFolder = [bool]$f.PSIsContainer
          sizeText = if ($f.PSIsContainer) { '' } else { ConvertTo-PcSysFileSize ([double]$f.Length) }
          modified = [string]($f.LastWriteTime.ToString('o'))
        }
      }
    } catch {
      throw [PcOpException]::new('E_FILEOP', ("search failed: " + $_.Exception.Message))
    }
    return [ordered]@{ action = 'search'; root = $root; pattern = $pattern; count = $found.Count; results = $found }
  }

  $target = Resolve-PcSysPath -Path $rawPath -AllowMissing:($action -in @('mkdir', 'copy', 'move', 'delete'))

  switch ($action) {
    'list' {
      $items = @()
      foreach ($f in (Get-ChildItem -LiteralPath $target -Force -ErrorAction SilentlyContinue)) {
        $items += [ordered]@{
          name      = [string]$f.Name
          path      = [string]$f.FullName
          isFolder  = [bool]$f.PSIsContainer
          sizeText  = if ($f.PSIsContainer) { '' } else { ConvertTo-PcSysFileSize ([double]$f.Length) }
          modified  = [string]($f.LastWriteTime.ToString('o'))
        }
      }
      return [ordered]@{ action = 'list'; path = $target; count = $items.Count; items = $items }
    }
    'props' {
      $item = Get-Item -LiteralPath $target -Force -ErrorAction Stop
      return [ordered]@{
        action    = 'props'
        path      = [string]$item.FullName
        isFolder  = [bool]$item.PSIsContainer
        sizeBytes = if ($item.PSIsContainer) { 0 } else { [long]$item.Length }
        sizeText  = if ($item.PSIsContainer) { '' } else { ConvertTo-PcSysFileSize ([double]$item.Length) }
        created   = [string]($item.CreationTime.ToString('o'))
        modified  = [string]($item.LastWriteTime.ToString('o'))
        accessed  = [string]($item.LastAccessTime.ToString('o'))
        attributes = [string]$item.Attributes
        readOnly  = [bool]$item.IsReadOnly
      }
    }
    'mkdir' {
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'mkdir'; path = $target } -Outcome 'attempt'
      if (Test-Path -LiteralPath $target) {
        return [ordered]@{ action = 'mkdir'; path = $target; created = $false; reason = 'already exists' }
      }
      New-Item -ItemType Directory -Path $target -Force -ErrorAction Stop | Out-Null
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'mkdir'; path = $target } -Outcome 'ok'
      return [ordered]@{ action = 'mkdir'; path = $target; created = $true }
    }
    'copy' {
      $dest = [string](Get-PcArg -OpArgs $Args -Name 'destination' -Default '')
      if ([string]::IsNullOrWhiteSpace($dest)) {
        throw [PcOpException]::new('E_BAD_ARGS', 'fileop copy needs destination')
      }
      $destPath = Resolve-PcSysPath -Path $dest -AllowMissing
      $overwrite = [bool](Get-PcArg -OpArgs $Args -Name 'overwrite' -Default $false)
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'copy'; from = $target; to = $destPath; overwrite = $overwrite } -Outcome 'attempt'
      if ((Test-Path -LiteralPath $destPath) -and -not $overwrite) {
        throw [PcOpException]::new('E_EXISTS', ("destination already exists: " + $destPath), @{ path = $destPath })
      }
      Copy-Item -LiteralPath $target -Destination $destPath -Recurse -Force:$overwrite -ErrorAction Stop
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'copy'; from = $target; to = $destPath } -Outcome 'ok'
      return [ordered]@{ action = 'copy'; from = $target; to = $destPath; copied = $true }
    }
    'move' {
      $dest = [string](Get-PcArg -OpArgs $Args -Name 'destination' -Default '')
      if ([string]::IsNullOrWhiteSpace($dest)) {
        throw [PcOpException]::new('E_BAD_ARGS', 'fileop move needs destination')
      }
      $destPath = Resolve-PcSysPath -Path $dest -AllowMissing
      $overwrite = [bool](Get-PcArg -OpArgs $Args -Name 'overwrite' -Default $false)
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'move'; from = $target; to = $destPath } -Outcome 'attempt'
      if ((Test-Path -LiteralPath $destPath) -and -not $overwrite) {
        throw [PcOpException]::new('E_EXISTS', ("destination already exists: " + $destPath), @{ path = $destPath })
      }
      Move-Item -LiteralPath $target -Destination $destPath -Force:$overwrite -ErrorAction Stop
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'move'; from = $target; to = $destPath } -Outcome 'ok'
      return [ordered]@{ action = 'move'; from = $target; to = $destPath; moved = $true }
    }
    'rename' {
      $newName = [string](Get-PcArg -OpArgs $Args -Name 'newName' -Default '')
      if ([string]::IsNullOrWhiteSpace($newName)) {
        throw [PcOpException]::new('E_BAD_ARGS', 'fileop rename needs newName')
      }
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'rename'; path = $target; newName = $newName } -Outcome 'attempt'
      Rename-Item -LiteralPath $target -NewName $newName -ErrorAction Stop
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'rename'; path = $target; newName = $newName } -Outcome 'ok'
      return [ordered]@{ action = 'rename'; path = $target; newName = $newName; renamed = $true }
    }
    'delete' {
      $permanent = [bool](Get-PcArg -OpArgs $Args -Name 'permanent' -Default $false)
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'delete'; path = $target; permanent = $permanent } -Outcome 'attempt'
      if (-not (Test-Path -LiteralPath $target)) {
        return [ordered]@{ action = 'delete'; path = $target; deleted = $false; reason = 'not found' }
      }
      if ($permanent) {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
      } else {
        # Recycle bin by default: recoverable, and it keeps a destructive tool honest.
        Add-Type -AssemblyName Microsoft.VisualBasic -ErrorAction Stop
        $isFolder = (Get-Item -LiteralPath $target -Force).PSIsContainer
        if ($isFolder) {
          [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory(
            $target,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
        } else {
          [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
            $target,
            [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
            [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
        }
      }
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'delete'; path = $target; permanent = $permanent } -Outcome 'ok'
      return [ordered]@{ action = 'delete'; path = $target; deleted = $true; permanent = $permanent }
    }
    'open' {
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'open'; path = $target } -Outcome 'attempt'
      Start-Process -FilePath $target -ErrorAction Stop | Out-Null
      Write-PcSysAudit -Action 'fileop' -Detail @{ action = 'open'; path = $target } -Outcome 'ok'
      return [ordered]@{ action = 'open'; path = $target; opened = $true }
    }
    default {
      throw [PcOpException]::new('E_BAD_ARGS', "unknown fileop action '" + $action + "'")
    }
  }
}

function Invoke-PcSysShell {
  [CmdletBinding()]
  param([hashtable]$Args)
  $code = [string](Get-PcArg -OpArgs $Args -Name 'command' -Default '')
  if ([string]::IsNullOrWhiteSpace($code)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'shell needs command')
  }
  $timeoutMs = [int](Get-PcArg -OpArgs $Args -Name 'timeoutMs' -Default 30000)
  if ($timeoutMs -lt 1000) { $timeoutMs = 1000 }
  if ($timeoutMs -gt 600000) { $timeoutMs = 600000 }
  $workDir = [string](Get-PcArg -OpArgs $Args -Name 'workDir' -Default '')
  if ([string]::IsNullOrWhiteSpace($workDir)) {
    $workDir = [Environment]::GetFolderPath('UserProfile')
  } else {
    $workDir = Resolve-PcSysPath -Path $workDir
  }

  # The child writes CLIXML progress records to stderr when its streams are
  # redirected, and its native output is ANSI unless told otherwise. Both are
  # neutralised in the wrapper so `stderr` only ever carries real errors.
  $wrapped = '[Console]::OutputEncoding=[System.Text.Encoding]::UTF8; $ProgressPreference="SilentlyContinue"; $WarningPreference="SilentlyContinue"; ' + $code
  $bytes = [System.Text.Encoding]::Unicode.GetBytes($wrapped)
  $encoded = [Convert]::ToBase64String($bytes)
  $shellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  if (-not (Test-Path -LiteralPath $shellExe)) { $shellExe = 'powershell.exe' }

  Write-PcSysAudit -Action 'shell' -Detail @{ command = $code } -Outcome 'attempt'

  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $shellExe
  $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand ' + $encoded
  $psi.WorkingDirectory = $workDir
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
  $psi.CreateNoWindow = $true

  $proc = $null
  try {
    $proc = [System.Diagnostics.Process]::Start($psi)
  } catch {
    Write-PcSysAudit -Action 'shell' -Detail @{ command = $code } -Outcome 'failed'
    throw [PcOpException]::new('E_SHELL', ("could not start shell: " + $_.Exception.Message))
  }

  $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
  $stderrTask = $proc.StandardError.ReadToEndAsync()
  $exited = $proc.WaitForExit($timeoutMs)
  if (-not $exited) {
    try { $proc.Kill() } catch { }
    Write-PcSysAudit -Action 'shell' -Detail @{ command = $code } -Outcome 'timeout'
    throw [PcOpException]::new('E_TIMEOUT', ("shell command did not finish within " + $timeoutMs + "ms"), @{ timeoutMs = $timeoutMs })
  }
  $stdout = ''
  $stderr = ''
  try { $stdout = $stdoutTask.GetAwaiter().GetResult() } catch { $stdout = '' }
  try { $stderr = $stderrTask.GetAwaiter().GetResult() } catch { $stderr = '' }
  $exitCode = 0
  try { $exitCode = [int]$proc.ExitCode } catch { $exitCode = -1 }

  $limit = 100000
  $truncated = $false
  if ($stdout.Length -gt $limit) { $stdout = $stdout.Substring(0, $limit); $truncated = $true }
  if ($stderr.Length -gt $limit) { $stderr = $stderr.Substring(0, $limit); $truncated = $true }

  Write-PcSysAudit -Action 'shell' -Detail @{ command = $code; exitCode = $exitCode } -Outcome 'ok'
  return [ordered]@{
    command   = $code
    workDir   = $workDir
    exitCode  = $exitCode
    stdout    = $stdout
    stderr    = $stderr
    truncated = $truncated
  }
}

function Invoke-PcSysAudit {
  [CmdletBinding()]
  param([hashtable]$Args)
  $limit = [int](Get-PcArg -OpArgs $Args -Name 'limit' -Default 50)
  if ($limit -lt 1) { $limit = 1 }
  if ($limit -gt 500) { $limit = 500 }
  $path = Get-PcSysAuditPath
  $entries = @()
  $total = 0
  if (Test-Path -LiteralPath $path) {
    $lines = @(Get-Content -LiteralPath $path -ErrorAction SilentlyContinue)
    $total = $lines.Count
    $start = [Math]::Max(0, $lines.Count - $limit)
    for ($i = $start; $i -lt $lines.Count; $i++) {
      $raw = [string]$lines[$i]
      if ([string]::IsNullOrWhiteSpace($raw)) { continue }
      try {
        $entries += (ConvertFrom-Json -InputObject $raw)
      } catch {
        $entries += [ordered]@{ raw = $raw }
      }
    }
  }
  return [ordered]@{ path = $path; total = $total; returned = $entries.Count; entries = $entries }
}

# -- dispatcher -----------------------------------------------------------

function Invoke-SystemOp {
  [CmdletBinding()]
  param([Alias('Args')][hashtable]$OpArgs)

  $action = [string](Get-PcArg -OpArgs $OpArgs -Name 'action' -Default '')
  if ([string]::IsNullOrWhiteSpace($action)) {
    throw [PcOpException]::new('E_BAD_ARGS', 'system op needs action')
  }
  switch ($action) {
    'info'       { return (Invoke-PcSysInfo) }
    'processes'  { return (Invoke-PcSysProcesses -Args $OpArgs) }
    'process'    { return (Invoke-PcSysProcessDetail -Args $OpArgs) }
    'run'        { return (Invoke-PcSysRun -Args $OpArgs) }
    'kill'       { return (Invoke-PcSysKill -Args $OpArgs) }
    'power'      { return (Invoke-PcSysPower -Args $OpArgs) }
    'volume'     { return (Invoke-PcSysVolume -Args $OpArgs) }
    'brightness' { return (Invoke-PcSysBrightness -Args $OpArgs) }
    'notify'     { return (Invoke-PcSysNotify -Args $OpArgs) }
    'service'    { return (Invoke-PcSysService -Args $OpArgs) }
    'task'       { return (Invoke-PcSysTask -Args $OpArgs) }
    'registry'   { return (Invoke-PcSysRegistry -Args $OpArgs) }
    'env'        { return (Invoke-PcSysEnv -Args $OpArgs) }
    'network'    { return (Invoke-PcSysNetwork) }
    'installed'  { return (Invoke-PcSysInstalled -Args $OpArgs) }
    'startup'    { return (Invoke-PcSysStartup) }
    'fileop'     { return (Invoke-PcSysFileOp -Args $OpArgs) }
    'shell'      { return (Invoke-PcSysShell -Args $OpArgs) }
    'audit'      { return (Invoke-PcSysAudit -Args $OpArgs) }
    default {
      throw [PcOpException]::new('E_BAD_ARGS', ("unknown system action '" + $action + "'"))
    }
  }
}
