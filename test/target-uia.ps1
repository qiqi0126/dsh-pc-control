# dsh-pc-control / target-uia.ps1
# WPF fixture window for test/check-uia.ps1.
#
# Why WPF and not WinForms:
#   WinForms controls created inside powershell.exe never get a usable identity on
#   the cross process UI Automation tree: every child shows up as
#   ControlType.Pane with an empty rectangle and no patterns, so invoke /
#   setvalue / toggle can not be exercised. WPF ships native UI Automation
#   providers (AutomationPeer + HwndSource), and it keeps working when the host
#   process is powershell.exe: Button -> ControlType.Button + InvokePattern,
#   TextBox -> ControlType.Edit + ValuePattern, CheckBox -> ControlType.CheckBox
#   + TogglePattern and a real BoundingRectangle. The window must run a real
#   dispatcher loop (Application.Run below); otherwise the provider can not
#   answer cross process UIA requests.
#
# Window title: "DSH PC Control Test - UIA"
# Controls:
#   TextBlock  lblCaption Text="Text input"
#   TextBox    txtInput   (empty, 320 x 24)
#   Button     btnOk      Content="OK"     -> increments the click counter
#   Button     btnReset   Content="Reset"  -> resets every control
#   CheckBox   chkEnable  Content="Enable"
#   ComboBox   cmbChoice  items Alpha/Beta/Gamma
#   TextBlock  lblCount   Text="Clicks: N"  (the value the self test verifies)
#   TextBlock  lblState   Text="Enabled: False"
#
# ASCII only, for the same reason as the backend files: Windows PowerShell 5.1
# parses BOM-less scripts with the active ANSI code page.
#
# Usage:
#   powershell.exe -NoProfile -STA -File target-uia.ps1 [-AutoCloseMs 60000]
#   AutoCloseMs = 0 (default) keeps the window open until it is closed.

param(
  [int]$AutoCloseMs = 0,
  [int]$Left = 160,
  [int]$Top = 120
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName PresentationFramework

$script:ClickCount = 0

$script:app = New-Object System.Windows.Application
$script:app.ShutdownMode = [System.Windows.ShutdownMode]::OnMainWindowClose

$script:window = New-Object System.Windows.Window
$script:window.Title = 'DSH PC Control Test - UIA'
$script:window.Width = 520.0
$script:window.Height = 380.0
$script:window.WindowStartupLocation = [System.Windows.WindowStartupLocation]::Manual
$script:window.Left = [double]$Left
$script:window.Top = [double]$Top
$script:window.ResizeMode = [System.Windows.ResizeMode]::CanMinimize
$script:window.ShowInTaskbar = $true

$script:canvas = New-Object System.Windows.Controls.Canvas
$script:canvas.Width = 520.0
$script:canvas.Height = 380.0
$script:window.Content = $script:canvas

function Add-PcFixtureChild {
  param(
    $Child,
    [double]$LeftValue,
    [double]$TopValue
  )
  [System.Windows.Controls.Canvas]::SetLeft($Child, $LeftValue)
  [System.Windows.Controls.Canvas]::SetTop($Child, $TopValue)
  $null = $script:canvas.Children.Add($Child)
}

$script:lblCaption = New-Object System.Windows.Controls.TextBlock
$script:lblCaption.Name = 'lblCaption'
$script:lblCaption.Text = 'Text input'
$script:lblCaption.FontSize = 12.0
Add-PcFixtureChild -Child $script:lblCaption -LeftValue 20.0 -TopValue 16.0

$script:textBox = New-Object System.Windows.Controls.TextBox
$script:textBox.Name = 'txtInput'
$script:textBox.Width = 320.0
$script:textBox.Height = 24.0
Add-PcFixtureChild -Child $script:textBox -LeftValue 20.0 -TopValue 40.0

$script:buttonOk = New-Object System.Windows.Controls.Button
$script:buttonOk.Name = 'btnOk'
$script:buttonOk.Content = 'OK'
$script:buttonOk.Width = 100.0
$script:buttonOk.Height = 28.0
Add-PcFixtureChild -Child $script:buttonOk -LeftValue 20.0 -TopValue 80.0

$script:buttonReset = New-Object System.Windows.Controls.Button
$script:buttonReset.Name = 'btnReset'
$script:buttonReset.Content = 'Reset'
$script:buttonReset.Width = 100.0
$script:buttonReset.Height = 28.0
Add-PcFixtureChild -Child $script:buttonReset -LeftValue 140.0 -TopValue 80.0

$script:checkBox = New-Object System.Windows.Controls.CheckBox
$script:checkBox.Name = 'chkEnable'
$script:checkBox.Content = 'Enable'
$script:checkBox.Width = 140.0
$script:checkBox.Height = 24.0
Add-PcFixtureChild -Child $script:checkBox -LeftValue 20.0 -TopValue 128.0

$script:comboBox = New-Object System.Windows.Controls.ComboBox
$script:comboBox.Name = 'cmbChoice'
$script:comboBox.Width = 200.0
$script:comboBox.Height = 26.0
$null = $script:comboBox.Items.Add('Alpha')
$null = $script:comboBox.Items.Add('Beta')
$null = $script:comboBox.Items.Add('Gamma')
$script:comboBox.SelectedIndex = 0
Add-PcFixtureChild -Child $script:comboBox -LeftValue 20.0 -TopValue 164.0

$script:lblCount = New-Object System.Windows.Controls.TextBlock
$script:lblCount.Name = 'lblCount'
$script:lblCount.Text = 'Clicks: 0'
$script:lblCount.FontSize = 14.0
Add-PcFixtureChild -Child $script:lblCount -LeftValue 20.0 -TopValue 212.0

$script:lblState = New-Object System.Windows.Controls.TextBlock
$script:lblState.Name = 'lblState'
$script:lblState.Text = 'Enabled: False'
$script:lblState.FontSize = 14.0
Add-PcFixtureChild -Child $script:lblState -LeftValue 20.0 -TopValue 240.0

$script:buttonOk.Add_Click({
  $script:ClickCount = [int]$script:ClickCount + 1
  $script:lblCount.Text = 'Clicks: ' + [string]$script:ClickCount
})

$script:buttonReset.Add_Click({
  $script:ClickCount = 0
  $script:lblCount.Text = 'Clicks: 0'
  $script:textBox.Text = ''
  $script:checkBox.IsChecked = $false
  $script:lblState.Text = 'Enabled: False'
  $script:comboBox.SelectedIndex = 0
})

$script:checkBox.Add_Click({
  if ([bool]$script:checkBox.IsChecked) {
    $script:lblState.Text = 'Enabled: True'
  } else {
    $script:lblState.Text = 'Enabled: False'
  }
})

$script:timer = $null
if ($AutoCloseMs -gt 0) {
  $script:timer = New-Object System.Windows.Threading.DispatcherTimer
  $script:timer.Interval = [System.TimeSpan]::FromMilliseconds([double]$AutoCloseMs)
  $script:timer.Add_Tick({
    $script:timer.Stop()
    $script:window.Close()
  })
  $script:timer.Start()
}

[void]$script:app.Run($script:window)
