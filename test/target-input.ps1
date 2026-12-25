# dsh-pc-control / test\target-input.ps1
# WinForms target window for the input.ps1 self-tests. ASCII only.
#
# Window title: DSH PC Control Test - Input
# Controls:
#   - multiline TextBox with Name/AccessibleName "textInput"
#   - Button with Text "OK" that increments a click counter
#   - CheckBox "Enable option"
#   - label "Counter: N" showing the click counter
#   - label "Sel: N" showing TextBox.SelectionLength (refreshed by a timer)
#
# The window also publishes its live state to -StatePath as UTF-8 JSON every
# 100 ms (counter, selection length, text, focused flag and the screen rect of
# every control). Cross-process UI Automation of PowerShell-hosted WinForms is
# unreliable on some machines, so the self-tests assert through this state file
# instead of through UIA.
#
# Parameters:
#   -AutoCloseSec <int>  close automatically after N seconds (0 = manual close)
#   -Left / -Top <int>   window position in physical pixels
#   -StatePath <path>    state JSON path (default: %TEMP%\dsh-pc-control-input-state.json)

param(
  [int]$AutoCloseSec = 0,
  [int]$Left = 120,
  [int]$Top = 110,
  [string]$StatePath = (Join-Path ([System.IO.Path]::GetTempPath()) 'dsh-pc-control-input-state.json')
)

$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

[System.Windows.Forms.Application]::EnableVisualStyles()

$script:ClickCount = 0
$script:StateTimer = $null
$script:AutoCloseTimer = $null
$script:StatePath = $StatePath
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

try {
  $stateDir = [System.IO.Path]::GetDirectoryName($script:StatePath)
  if (-not [string]::IsNullOrEmpty($stateDir) -and -not (Test-Path -LiteralPath $stateDir)) {
    $null = New-Item -ItemType Directory -Path $stateDir -Force
  }
  if (Test-Path -LiteralPath $script:StatePath) { Remove-Item -LiteralPath $script:StatePath -Force }
} catch {
}

function Get-PcTargetControlRect {
  param([System.Windows.Forms.Control]$Control)
  $origin = $Control.PointToScreen([System.Drawing.Point]::new(0, 0))
  return [ordered]@{
    x      = [int]$origin.X
    y      = [int]$origin.Y
    width  = [int]$Control.Width
    height = [int]$Control.Height
  }
}

function Write-PcTargetState {
  if ($null -eq $script:Form) { return }
  if (-not $script:Form.IsHandleCreated) { return }
  try {
    $state = [ordered]@{
      pid       = [int]$PID
      hwnd      = [long]$script:Form.Handle.ToInt64()
      title     = [string]$script:Form.Text
      visible   = [bool]$script:Form.Visible
      counter   = [int]$script:ClickCount
      selLength = [int]$script:TextInput.SelectionLength
      selStart  = [int]$script:TextInput.SelectionStart
      text      = [string]$script:TextInput.Text
      focused   = [bool]$script:TextInput.Focused
      textBox   = (Get-PcTargetControlRect -Control $script:TextInput)
      okButton  = (Get-PcTargetControlRect -Control $script:OkButton)
      checkBox  = (Get-PcTargetControlRect -Control $script:CheckBox)
    }
    $json = ConvertTo-Json -InputObject $state -Depth 4 -Compress
    [System.IO.File]::WriteAllText($script:StatePath, $json, $script:Utf8NoBom)
  } catch {
  }
}

$script:Form = New-Object System.Windows.Forms.Form
$script:Form.Text = 'DSH PC Control Test - Input'
$script:Form.StartPosition = 'Manual'
$script:Form.Location = New-Object System.Drawing.Point($Left, $Top)
$script:Form.Size = New-Object System.Drawing.Size(640, 470)
$script:Form.TopMost = $true
$script:Form.MaximizeBox = $false
$script:Form.ShowInTaskbar = $true

$header = New-Object System.Windows.Forms.Label
$header.Text = 'dsh-pc-control input self-test target'
$header.Location = New-Object System.Drawing.Point(20, 12)
$header.Size = New-Object System.Drawing.Size(560, 22)
$script:Form.Controls.Add($header)

$script:TextInput = New-Object System.Windows.Forms.TextBox
$script:TextInput.Name = 'textInput'
$script:TextInput.AccessibleName = 'textInput'
$script:TextInput.Multiline = $true
$script:TextInput.ScrollBars = 'Vertical'
$script:TextInput.Location = New-Object System.Drawing.Point(20, 42)
$script:TextInput.Size = New-Object System.Drawing.Size(580, 220)
$script:TextInput.Text = ''
$script:Form.Controls.Add($script:TextInput)

$script:OkButton = New-Object System.Windows.Forms.Button
$script:OkButton.Name = 'okButton'
$script:OkButton.Text = 'OK'
$script:OkButton.Location = New-Object System.Drawing.Point(20, 286)
$script:OkButton.Size = New-Object System.Drawing.Size(120, 40)
$script:Form.Controls.Add($script:OkButton)

$script:CounterLabel = New-Object System.Windows.Forms.Label
$script:CounterLabel.Name = 'counterLabel'
$script:CounterLabel.Text = 'Counter: 0'
$script:CounterLabel.Location = New-Object System.Drawing.Point(160, 296)
$script:CounterLabel.Size = New-Object System.Drawing.Size(200, 22)
$script:Form.Controls.Add($script:CounterLabel)

$script:CheckBox = New-Object System.Windows.Forms.CheckBox
$script:CheckBox.Name = 'optionCheckBox'
$script:CheckBox.Text = 'Enable option'
$script:CheckBox.Location = New-Object System.Drawing.Point(20, 348)
$script:CheckBox.Size = New-Object System.Drawing.Size(180, 24)
$script:Form.Controls.Add($script:CheckBox)

$script:SelectionLabel = New-Object System.Windows.Forms.Label
$script:SelectionLabel.Name = 'selectionLabel'
$script:SelectionLabel.Text = 'Sel: 0'
$script:SelectionLabel.Location = New-Object System.Drawing.Point(160, 348)
$script:SelectionLabel.Size = New-Object System.Drawing.Size(200, 22)
$script:Form.Controls.Add($script:SelectionLabel)

$hint = New-Object System.Windows.Forms.Label
$hint.Text = 'Click counter and selection length are reported above.'
$hint.Location = New-Object System.Drawing.Point(20, 388)
$hint.Size = New-Object System.Drawing.Size(580, 22)
$script:Form.Controls.Add($hint)

$script:OkButton.Add_Click({
  $script:ClickCount = $script:ClickCount + 1
  $script:CounterLabel.Text = 'Counter: ' + $script:ClickCount
  Write-PcTargetState
})

$script:StateTimer = New-Object System.Windows.Forms.Timer
$script:StateTimer.Interval = 100
$script:StateTimer.Add_Tick({
  $script:SelectionLabel.Text = 'Sel: ' + $script:TextInput.SelectionLength
  Write-PcTargetState
})
$script:StateTimer.Start()

$script:Form.Add_Shown({
  $script:Form.Activate()
})

if ($AutoCloseSec -gt 0) {
  $script:AutoCloseTimer = New-Object System.Windows.Forms.Timer
  $script:AutoCloseTimer.Interval = $AutoCloseSec * 1000
  $script:AutoCloseTimer.Add_Tick({
    $script:AutoCloseTimer.Stop()
    $script:Form.Close()
  })
  $script:AutoCloseTimer.Start()
}

$script:Form.Show()
$script:Form.Activate()
[System.Windows.Forms.Application]::DoEvents()
Write-PcTargetState

while (-not $script:Form.IsDisposed) {
  [System.Windows.Forms.Application]::DoEvents()
  Start-Sleep -Milliseconds 20
}

if ($null -ne $script:StateTimer) {
  $script:StateTimer.Stop()
  $script:StateTimer.Dispose()
}
if ($null -ne $script:AutoCloseTimer) {
  $script:AutoCloseTimer.Stop()
  $script:AutoCloseTimer.Dispose()
}
