# dsh-pc-control / uia.ps1
# UI Automation backend module: ui_tree / ui_find / ui_act.
#
# Implements the three ui_* ops that agent.ps1 routes to Invoke-UiaOp. The wire
# contract lives in PROTOCOL.md and is frozen; node field names match it exactly.
#
# Rules that hold for every file in backend/:
#   1. ASCII ONLY. Windows PowerShell 5.1 parses BOM-less scripts with the active
#      ANSI code page, so a non-ASCII literal gets mangled or breaks parsing.
#   2. Target runtime is Windows PowerShell 5.1 (.NET Framework 4.x).
#   3. Dot-sourcing this file must emit ZERO output: stdout is the JSON channel.
#      Only function/variable definitions are allowed at file scope.
#   4. Failures throw [PcOpException]::new('<CODE>', '<english detail>'[, details]).
#      agent.ps1 turns that into the JSON error envelope.
#
# Dependency: win32.ps1 (PcOpException, [DshPc.Win32]) must be dot-sourced first.
# This file loads the UI Automation client assemblies itself, because win32.ps1
# does not: a load failure is reported as E_NO_UIA on the first ui_* op instead
# of killing the resident agent while dot-sourcing.
#
# PS 5.1 landmine (documented for the whole backend):
#   A plain function cannot declare a parameter named -Args. $Args is the
#   automatic argument array, so binding "-Args <hashtable>" fails with
#   "Cannot convert System.Object[] to Hashtable". Every public entry point is
#   therefore an advanced function ([CmdletBinding()]) and exposes the argument
#   table as [Alias('Args')][hashtable]$OpArgs, so both "-Args $t" (the frozen
#   call shape used by agent.ps1) and "-OpArgs $t" bind. Internal helpers use
#   the plain -OpArgs name.
#
# Tree view consistency:
#   ui_tree enumeration, ui_act ref resolution and ui_find ref derivation all use
#   FindAll(TreeScope.Children, TrueCondition) (the raw view) and
#   TreeWalker.RawViewWalker, so every child index means the same thing in all
#   three code paths. ui_find additionally re-resolves each derived ref through
#   the same walk and compares element identity before returning it, so a ref
#   that would not resolve is dropped instead of being handed to the caller.

Set-StrictMode -Version 2.0

# region -- assembly bootstrap --------------------------------------------

$script:PcUiaLoaded = $false
$script:PcUiaLoadError = ''

try {
  Add-Type -AssemblyName UIAutomationClient -ErrorAction Stop
  Add-Type -AssemblyName UIAutomationTypes -ErrorAction Stop
  if ('System.Windows.Automation.AutomationElement' -as [type]) {
    $script:PcUiaLoaded = $true
  }
} catch {
  $script:PcUiaLoaded = $false
  $script:PcUiaLoadError = [string]$_.Exception.Message
}

# endregion

# region -- constants ------------------------------------------------------

# Short names of the patterns this module reports and acts on. The list is a
# whitelist so provider specific patterns never leak into the JSON contract.
$script:PcUiaAllowedPatterns = @(
  'Invoke',
  'Value',
  'Toggle',
  'SelectionItem',
  'ExpandCollapse',
  'Scroll',
  'ScrollItem',
  'Text',
  'Window',
  'RangeValue',
  'Selection',
  'Grid',
  'Transform'
)

# Control types treated as interactive when interactiveOnly is requested.
$script:PcUiaInteractiveTypes = @(
  'Button',
  'CheckBox',
  'ComboBox',
  'DataItem',
  'Document',
  'Edit',
  'Hyperlink',
  'ListItem',
  'MenuItem',
  'RadioButton',
  'ScrollBar',
  'Slider',
  'Spinner',
  'SplitButton',
  'TabItem',
  'Thumb',
  'TreeItem'
)

# Patterns that also make an element interactive, independent of control type.
$script:PcUiaInteractivePatterns = @(
  'Invoke',
  'Value',
  'Toggle',
  'SelectionItem',
  'ExpandCollapse',
  'ScrollItem',
  'Selection',
  'RangeValue'
)

# Actions accepted by ui_act.
$script:PcUiaKnownActions = @(
  'invoke',
  'click',
  'setvalue',
  'toggle',
  'expand',
  'collapse',
  'focus',
  'scrollintoview'
)

# endregion

# region -- module bootstrap ----------------------------------------------

function Initialize-PcUia {
  # Raise E_NO_UIA once if the automation client assemblies could not be loaded.
  if ($script:PcUiaLoaded) { return }
  $detail = 'UI Automation client assemblies are not available'
  if (-not [string]::IsNullOrEmpty($script:PcUiaLoadError)) {
    $detail = ($detail + ': ' + $script:PcUiaLoadError)
  }
  throw [PcOpException]::new('E_NO_UIA', $detail)
}

# endregion

# region -- argument helpers ----------------------------------------------

function Get-PcUiaArg {
  param(
    [hashtable]$OpArgs,
    [string]$Name,
    $Default = $null
  )
  if ($null -eq $OpArgs) { return $Default }
  if (-not $OpArgs.ContainsKey($Name)) { return $Default }
  $value = $OpArgs[$Name]
  if ($null -eq $value) { return $Default }
  if ($value -is [string] -and [string]::IsNullOrWhiteSpace([string]$value)) { return $Default }
  return $value
}

function Get-PcUiaIntArg {
  param(
    [hashtable]$OpArgs,
    [string]$Name,
    [int]$Default
  )
  $value = Get-PcUiaArg -OpArgs $OpArgs -Name $Name -Default $null
  if ($null -eq $value) { return $Default }
  try { return [int]$value } catch { return $Default }
}

function Get-PcUiaBoolArg {
  param(
    [hashtable]$OpArgs,
    [string]$Name,
    [bool]$Default
  )
  $value = Get-PcUiaArg -OpArgs $OpArgs -Name $Name -Default $null
  if ($null -eq $value) { return $Default }
  if ($value -is [bool]) { return [bool]$value }
  $text = [string]$value
  if ([string]::IsNullOrWhiteSpace($text)) { return $Default }
  $text = $text.Trim().ToLowerInvariant()
  if ($text -eq 'true' -or $text -eq '1' -or $text -eq 'yes') { return $true }
  if ($text -eq 'false' -or $text -eq '0' -or $text -eq 'no') { return $false }
  return $Default
}

# endregion

# region -- error constructors -------------------------------------------

function New-PcUiaStaleRefError {
  param(
    [long]$Hwnd,
    [string]$Ref,
    [string]$Reason = '',
    $Expected = $null,
    $Actual = $null
  )
  $message = 'element reference is stale or can not be resolved'
  if (-not [string]::IsNullOrEmpty($Reason)) { $message = ($message + ': ' + $Reason) }
  $details = @{}
  $details['hwnd'] = [long]$Hwnd
  $details['ref'] = [string]$Ref
  if ($null -ne $Expected) { $details['expected'] = [string]$Expected }
  if ($null -ne $Actual) { $details['actual'] = [string]$Actual }
  return [PcOpException]::new('E_STALE_REF', $message, $details)
}

function New-PcUiaPatternError {
  param(
    [string]$Ref,
    [string]$Action,
    $Element,
    [string]$Reason = ''
  )
  $patterns = @()
  try { $patterns = @(Get-PcUiaPatternNames -Element $Element) } catch { $patterns = @() }
  $message = ('element does not support the pattern required by action ' + $Action)
  if (-not [string]::IsNullOrEmpty($Reason)) { $message = ($message + ': ' + $Reason) }
  return [PcOpException]::new('E_NO_PATTERN', $message, @{ ref = [string]$Ref; action = [string]$Action; patterns = $patterns })
}

function New-PcUiaActionError {
  param(
    [string]$Ref,
    [string]$Action,
    [string]$Message
  )
  $detail = ('action ' + $Action + ' failed: ' + $Message)
  return [PcOpException]::new('E_ACTION_FAILED', $detail, @{ ref = [string]$Ref; action = [string]$Action })
}

# endregion

# region -- element inspection -------------------------------------------

function ConvertTo-PcUiaTypeName {
  # "ControlType.Button" -> "Button".
  param($ControlType)
  if ($null -eq $ControlType) { return '' }
  try {
    $label = [string]$ControlType.ProgrammaticName
    if ($label.StartsWith('ControlType.')) { return $label.Substring(12) }
    return $label
  } catch {
    return ''
  }
}

function Get-PcUiaPatternNames {
  # Short names of the patterns the provider reports for this element.
  param($Element)
  $names = @()
  if ($null -eq $Element) { return $names }
  $supported = $null
  try { $supported = $Element.GetSupportedPatterns() } catch { return $names }
  if ($null -eq $supported) { return $names }
  foreach ($pattern in $supported) {
    try {
      $label = [string]$pattern.ProgrammaticName
      $dot = $label.IndexOf('.')
      if ($dot -gt 0) { $label = $label.Substring(0, $dot) }
      if ($label.EndsWith('PatternIdentifiers')) { $label = $label.Substring(0, ($label.Length - 18)) }
      if ($script:PcUiaAllowedPatterns -contains $label) {
        if (-not ($names -contains $label)) { $names = $names + $label }
      }
    } catch {
    }
  }
  return $names
}

function Get-PcUiaPattern {
  # Return the pattern object when the element currently supports it, else $null.
  param(
    $Element,
    $Pattern
  )
  if ($null -eq $Element -or $null -eq $Pattern) { return $null }
  $current = $null
  try {
    $supported = [bool]$Element.TryGetCurrentPattern($Pattern, [ref]$current)
    if ($supported -and $null -ne $current) { return $current }
  } catch {
    return $null
  }
  return $null
}

function Get-PcUiaRectInfo {
  # BoundingRectangle as plain integers. Offscreen / empty rectangles become zeros.
  param($Element)
  $empty = [ordered]@{
    x = 0
    y = 0
    width = 0
    height = 0
  }
  if ($null -eq $Element) { return $empty }
  $bounds = $null
  try { $bounds = $Element.Current.BoundingRectangle } catch { return $empty }
  if ($null -eq $bounds) { return $empty }
  try {
    if ([bool]$bounds.IsEmpty) { return $empty }
    $left = [double]$bounds.X
    $top = [double]$bounds.Y
    $width = [double]$bounds.Width
    $height = [double]$bounds.Height
    if ([double]::IsNaN($left) -or [double]::IsInfinity($left)) { return $empty }
    if ([double]::IsNaN($top) -or [double]::IsInfinity($top)) { return $empty }
    if ([double]::IsNaN($width) -or [double]::IsInfinity($width)) { return $empty }
    if ([double]::IsNaN($height) -or [double]::IsInfinity($height)) { return $empty }
    $rect = [ordered]@{
      x = [int][Math]::Round($left)
      y = [int][Math]::Round($top)
      width = [int][Math]::Round($width)
      height = [int][Math]::Round($height)
    }
    return $rect
  } catch {
    return $empty
  }
}

function ConvertTo-PcUiaNode {
  # Serialize one automation element into the <node> shape from PROTOCOL.md.
  # Every property read is guarded: one broken element must not abort the walk.
  param(
    $Element,
    [string]$Ref,
    [int]$Depth = 0
  )
  if ($null -eq $Element) { return $null }

  $current = $null
  try { $current = $Element.Current } catch { return $null }

  $name = ''
  try { $name = [string]$current.Name } catch { $name = '' }
  $type = ''
  try { $type = ConvertTo-PcUiaTypeName -ControlType $current.ControlType } catch { $type = '' }
  $automationId = ''
  try { $automationId = [string]$current.AutomationId } catch { $automationId = '' }
  $className = ''
  try { $className = [string]$current.ClassName } catch { $className = '' }
  $enabled = $false
  try { $enabled = [bool]$current.IsEnabled } catch { $enabled = $false }
  $focusable = $false
  try { $focusable = [bool]$current.IsKeyboardFocusable } catch { $focusable = $false }
  $offscreen = $true
  try { $offscreen = [bool]$current.IsOffscreen } catch { $offscreen = $true }

  $patterns = @()
  try { $patterns = @(Get-PcUiaPatternNames -Element $Element) } catch { $patterns = @() }

  $value = $null
  if ($patterns -contains 'Value') {
    $valuePattern = Get-PcUiaPattern -Element $Element -Pattern ([System.Windows.Automation.ValuePattern]::Pattern)
    if ($null -ne $valuePattern) {
      try { $value = [string]$valuePattern.Current.Value } catch { $value = $null }
    }
  }

  $node = [ordered]@{
    ref = [string]$Ref
    depth = [int]$Depth
    name = [string]$name
    type = [string]$type
    automationId = [string]$automationId
    className = [string]$className
    rect = (Get-PcUiaRectInfo -Element $Element)
    enabled = [bool]$enabled
    focusable = [bool]$focusable
    offscreen = [bool]$offscreen
  }
  if ($null -ne $value) { $node['value'] = [string]$value }
  $node['patterns'] = @($patterns)
  return $node
}

function Test-PcUiaNodeInteractive {
  param($Node)
  if ($null -eq $Node) { return $false }
  $type = ''
  if ($Node.Contains('type')) { $type = [string]$Node['type'] }
  if ($script:PcUiaInteractiveTypes -contains $type) { return $true }
  $patterns = @()
  if ($Node.Contains('patterns')) { $patterns = @($Node['patterns']) }
  foreach ($entry in $patterns) {
    if ($script:PcUiaInteractivePatterns -contains [string]$entry) { return $true }
  }
  return $false
}

# endregion

# region -- tree navigation ------------------------------------------------

function Get-PcUiaChildAt {
  # Index into an AutomationElementCollection with a fallback for hosts where the
  # default indexer is not projected to PowerShell.
  param(
    $Children,
    [int]$Index
  )
  if ($null -eq $Children -or $Index -lt 0) { return $null }
  try {
    $item = $Children[$Index]
    if ($null -ne $item) { return $item }
  } catch {
  }
  $position = 0
  foreach ($candidate in $Children) {
    if ($position -eq $Index) { return $candidate }
    $position = $position + 1
  }
  return $null
}

function Get-PcUiaChildIndex {
  # Position of Child inside Parent, using the same raw child view as FindAll.
  param($Parent, $Child)
  if ($null -eq $Parent -or $null -eq $Child) { return -1 }
  $children = $null
  try { $children = $Parent.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) } catch { return -1 }
  if ($null -eq $children) { return -1 }
  $index = 0
  foreach ($candidate in $children) {
    $same = $false
    try { $same = [bool][System.Windows.Automation.Automation]::Compare($candidate, $Child) } catch { $same = $false }
    if ($same) { return $index }
    $index = $index + 1
  }
  return -1
}

function Get-PcUiaAncestorHwnd {
  # First window handle on the raw parent chain, used to bring a tree to front.
  param($Element)
  $current = $Element
  $guard = 0
  while ($null -ne $current -and $guard -lt 64) {
    $guard = $guard + 1
    $hwnd = [long]0
    try { $hwnd = [long]$current.Current.NativeWindowHandle } catch { $hwnd = [long]0 }
    if ($hwnd -gt 0) { return $hwnd }
    $parent = $null
    try { $parent = [System.Windows.Automation.TreeWalker]::RawViewWalker.GetParent($current) } catch { $parent = $null }
    $current = $parent
  }
  return [long]0
}

function Get-PcUiaElementRef {
  # Derive "<hwnd>/<i>/<j>/..." for an element found via FindAll(Descendants).
  # Returns an empty string when no consistent ref can be produced.
  param($Element)
  if ($null -eq $Element) { return '' }

  $desktop = $null
  try { $desktop = [System.Windows.Automation.AutomationElement]::RootElement } catch { $desktop = $null }

  if ($null -ne $desktop) {
    $isDesktop = $false
    try { $isDesktop = [bool][System.Windows.Automation.Automation]::Compare($Element, $desktop) } catch { $isDesktop = $false }
    if ($isDesktop) { return '0' }
  }

  $indices = New-Object System.Collections.ArrayList
  $current = $Element
  $guard = 0

  while ($guard -lt 64) {
    $guard = $guard + 1
    $parent = $null
    try { $parent = [System.Windows.Automation.TreeWalker]::RawViewWalker.GetParent($current) } catch { return '' }
    if ($null -eq $parent) { return '' }

    $parentIsDesktop = $false
    if ($null -ne $desktop) {
      try { $parentIsDesktop = [bool][System.Windows.Automation.Automation]::Compare($parent, $desktop) } catch { $parentIsDesktop = $false }
    }
    if ($parentIsDesktop) { break }

    $childIndex = Get-PcUiaChildIndex -Parent $parent -Child $current
    if ($childIndex -lt 0) { return '' }
    $null = $indices.Insert(0, $childIndex)
    $current = $parent
  }

  if ($guard -ge 64) { return '' }

  $hwnd = [long]0
  try { $hwnd = [long]$current.Current.NativeWindowHandle } catch { $hwnd = [long]0 }
  if ($hwnd -le 0) { return '' }

  $text = [string]$hwnd
  foreach ($entry in $indices) { $text = ($text + '/' + [string]$entry) }
  return $text
}

function Resolve-PcUiaRoot {
  # Resolve the root element for ui_tree / ui_find.
  #   args.hwnd present  -> that window (0 means the desktop root)
  #   args.hwnd absent   -> foreground window when -PreferForeground, else desktop
  param(
    [hashtable]$OpArgs,
    [switch]$PreferForeground
  )

  $hwnd = [long]0
  $explicitHwnd = $false

  if ($null -ne $OpArgs -and $OpArgs.ContainsKey('hwnd') -and $null -ne $OpArgs['hwnd']) {
    $explicitHwnd = $true
    $raw = $OpArgs['hwnd']
    try { $hwnd = [long]$raw } catch { $hwnd = [long]-1 }
    if ($hwnd -lt 0) {
      throw [PcOpException]::new('E_BAD_REQUEST', 'hwnd must be a non-negative number', @{ hwnd = [string]$raw })
    }
  }

  # title / pid are advertised by the Node tool schema, so they must actually be honoured:
  # silently ignoring them would operate on the foreground window instead of the requested
  # one, which is exactly the kind of "clicked the wrong app" failure we must avoid.
  if (-not $explicitHwnd -and $null -ne $OpArgs) {
    $hasTitle = ($OpArgs.ContainsKey('title') -and -not [string]::IsNullOrWhiteSpace([string]$OpArgs['title']))
    $hasPid = ($OpArgs.ContainsKey('pid') -and $null -ne $OpArgs['pid'])
    if ($hasTitle -or $hasPid) {
      $selectorFn = Get-Command -Name 'Select-PcWindow' -ErrorAction SilentlyContinue
      if ($null -eq $selectorFn) {
        throw [PcOpException]::new('E_INTERNAL', 'win32 layer does not expose Select-PcWindow')
      }
      $hwnd = [long](Select-PcWindow -Args $OpArgs -Required)
      $explicitHwnd = $true
    }
  }

  if (-not $explicitHwnd -and $PreferForeground) {
    $foreground = [long]0
    if ('DshPc.Win32' -as [type]) {
      try { $foreground = [long][DshPc.Win32]::GetForegroundHwnd() } catch { $foreground = [long]0 }
    }
    if ($foreground -gt 0) { $hwnd = $foreground }
  }

  if ($hwnd -le 0) {
    $root = $null
    try { $root = [System.Windows.Automation.AutomationElement]::RootElement } catch { $root = $null }
    if ($null -eq $root) {
      throw [PcOpException]::new('E_NO_UIA', 'desktop root automation element is not available')
    }
    return @{ hwnd = [long]0; element = $root; ref = '0'; source = 'desktop' }
  }

  if (-not ('DshPc.Win32' -as [type])) {
    throw [PcOpException]::new('E_INTERNAL', 'win32 layer is not loaded (dot-source win32.ps1 first)')
  }
  if (-not [DshPc.Win32]::IsWindowPresent($hwnd)) {
    throw [PcOpException]::new('E_NO_WINDOW', ('window handle ' + [string]$hwnd + ' no longer exists'), @{ hwnd = [long]$hwnd })
  }

  $element = $null
  try { $element = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$hwnd) } catch { $element = $null }
  if ($null -eq $element) {
    throw [PcOpException]::new('E_NO_UIA_ELEMENT', ('UI Automation could not attach to window ' + [string]$hwnd), @{ hwnd = [long]$hwnd })
  }

  return @{ hwnd = [long]$hwnd; element = $element; ref = [string]$hwnd; source = 'window' }
}

function Resolve-PcUiaRefCore {
  # Walk an "<hwnd>/<i>/<j>" ref through FindAll(TreeScope.Children) without
  # throwing, so ui_find can validate derived refs cheaply.
  param(
    [string]$Ref,
    [string]$ExpectName
  )

  $result = @{
    ok = $false
    element = $null
    hwnd = [long]0
    name = ''
    reason = ''
    expected = $null
    actual = $null
  }

  if ([string]::IsNullOrWhiteSpace($Ref)) {
    $result['reason'] = 'ref is empty'
    return $result
  }

  $parts = @($Ref.Trim().Split('/'))
  $count = $parts.Count
  if ($count -lt 1) {
    $result['reason'] = 'ref has no segments'
    return $result
  }

  $hwnd = [long]0
  try { $hwnd = [long]([string]$parts[0].Trim()) } catch { $hwnd = [long]-1 }
  $result['hwnd'] = [long]$hwnd
  if ($hwnd -lt 0) {
    $result['reason'] = 'ref hwnd is not a non-negative number'
    return $result
  }

  $element = $null
  if ($hwnd -eq 0) {
    try { $element = [System.Windows.Automation.AutomationElement]::RootElement } catch { $element = $null }
    if ($null -eq $element) {
      $result['reason'] = 'desktop root automation element is not available'
      return $result
    }
  } else {
    if (-not ('DshPc.Win32' -as [type])) {
      $result['reason'] = 'win32 layer is not loaded'
      return $result
    }
    if (-not [DshPc.Win32]::IsWindowPresent($hwnd)) {
      $result['reason'] = ('window ' + [string]$hwnd + ' no longer exists')
      return $result
    }
    try { $element = [System.Windows.Automation.AutomationElement]::FromHandle([IntPtr]$hwnd) } catch { $element = $null }
    if ($null -eq $element) {
      $result['reason'] = 'UI Automation could not attach to the ref window'
      return $result
    }
  }

  $position = 1
  while ($position -lt $count) {
    $token = [string]$parts[$position]
    $token = $token.Trim()
    if ([string]::IsNullOrEmpty($token)) {
      $position = $position + 1
      continue
    }
    $segment = -1
    if (-not [int]::TryParse($token, [ref]$segment)) {
      $result['reason'] = ('ref segment ' + [string]$position + ' is not a number')
      return $result
    }
    if ($segment -lt 0) {
      $result['reason'] = ('ref segment ' + [string]$position + ' is negative')
      return $result
    }
    $children = $null
    try { $children = $element.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) } catch { $children = $null }
    if ($null -eq $children) {
      $result['reason'] = 'automation tree became unavailable while resolving the ref'
      return $result
    }
    $childCount = 0
    try { $childCount = [int]$children.Count } catch { $childCount = 0 }
    if ($segment -ge $childCount) {
      $result['reason'] = ('index ' + [string]$segment + ' is out of range (0..' + [string]($childCount - 1) + ')')
      return $result
    }
    $child = Get-PcUiaChildAt -Children $children -Index $segment
    if ($null -eq $child) {
      $result['reason'] = ('could not fetch child index ' + [string]$segment)
      return $result
    }
    $element = $child
    $position = $position + 1
  }

  $actual = ''
  try { $actual = [string]$element.Current.Name } catch { $actual = $null }
  if ($null -eq $actual) {
    $result['reason'] = 'element is no longer available'
    return $result
  }

  $result['element'] = $element
  $result['name'] = [string]$actual
  $result['actual'] = [string]$actual
  $result['ok'] = $true

  if (-not [string]::IsNullOrEmpty($ExpectName)) {
    $result['expected'] = [string]$ExpectName
    if (-not [string]::Equals([string]$actual, $ExpectName, [System.StringComparison]::Ordinal)) {
      $result['ok'] = $false
      $result['reason'] = 'element name does not match expectName'
    }
  }

  return $result
}

function Resolve-PcUiaRef {
  # Throwing wrapper used by ui_act. Any resolution problem becomes E_STALE_REF.
  param(
    [string]$Ref,
    [string]$ExpectName
  )
  $core = Resolve-PcUiaRefCore -Ref $Ref -ExpectName $ExpectName
  if (-not [bool]$core['ok']) {
    throw (New-PcUiaStaleRefError -Hwnd ([long]$core['hwnd']) -Ref $Ref -Reason ([string]$core['reason']) -Expected $core['expected'] -Actual $core['actual'])
  }
  return $core
}

function Add-PcUiaSubtree {
  # Depth first walk of the raw children of Element. $Depth is the depth of the
  # children being processed (root itself is depth 0).
  param(
    $Element,
    [string]$Ref,
    [int]$Depth,
    [hashtable]$State
  )
  if ($null -eq $Element -or $null -eq $State) { return }
  if ([bool]$State['truncated']) { return }

  $children = $null
  try { $children = $Element.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) } catch { return }
  if ($null -eq $children) { return }

  $index = 0
  foreach ($child in $children) {
    if ([bool]$State['truncated']) { return }
    if ([int]$State['count'] -ge [int]$State['maxNodes']) {
      $State['truncated'] = $true
      return
    }

    $childRef = ($Ref + '/' + [string]$index)
    $index = $index + 1
    $State['scanned'] = [int]$State['scanned'] + 1

    $node = ConvertTo-PcUiaNode -Element $child -Ref $childRef -Depth $Depth
    if ($null -ne $node) {
      $keep = $true
      if (-not [bool]$State['includeOffscreen']) {
        if ([bool]$node['offscreen']) { $keep = $false }
      }
      if ($keep -and [bool]$State['interactiveOnly']) {
        if (-not (Test-PcUiaNodeInteractive -Node $node)) { $keep = $false }
      }
      if ($keep) {
        $null = $State['nodes'].Add($node)
        $State['count'] = [int]$State['count'] + 1
      }
      if ($Depth -lt [int]$State['maxDepth']) {
        Add-PcUiaSubtree -Element $child -Ref $childRef -Depth ($Depth + 1) -State $State
      }
    }
  }
}

# endregion

# region -- actions --------------------------------------------------------

function Invoke-PcUiaMouseClick {
  # Last resort for ui_act click: raise the target window, then click the center
  # of the element rectangle with real mouse input.
  param(
    [string]$Ref,
    [long]$Hwnd,
    $Element
  )
  if (-not ('DshPc.Win32' -as [type])) {
    throw [PcOpException]::new('E_INTERNAL', 'win32 layer is not loaded (dot-source win32.ps1 first)', @{ ref = [string]$Ref })
  }

  $targetHwnd = [long]$Hwnd
  if ($targetHwnd -le 0) { $targetHwnd = Get-PcUiaAncestorHwnd -Element $Element }
  if ($targetHwnd -gt 0) {
    $foreground = [long]0
    try { $foreground = [long][DshPc.Win32]::GetForegroundHwnd() } catch { $foreground = [long]0 }
    if ($foreground -ne $targetHwnd) {
      try { $null = [DshPc.Win32]::SetForeground($targetHwnd) } catch { }
      Start-Sleep -Milliseconds 80
    }
  }

  $rect = Get-PcUiaRectInfo -Element $Element
  $width = [int]$rect['width']
  $height = [int]$rect['height']
  if ($width -le 0 -or $height -le 0) {
    $patterns = @()
    try { $patterns = @(Get-PcUiaPatternNames -Element $Element) } catch { $patterns = @() }
    throw [PcOpException]::new('E_NO_PATTERN', 'element supports no action pattern and has no clickable rectangle', @{ ref = [string]$Ref; action = 'click'; patterns = $patterns })
  }

  $centerX = [int]$rect['x'] + [int][Math]::Floor($width / 2.0)
  $centerY = [int]$rect['y'] + [int][Math]::Floor($height / 2.0)

  $null = [DshPc.Win32]::SendMouseAbsolute([int]$centerX, [int]$centerY, [uint32]0, [int]0)
  Start-Sleep -Milliseconds 40
  $null = [DshPc.Win32]::SendMouseButton('left', $true)
  Start-Sleep -Milliseconds 40
  $null = [DshPc.Win32]::SendMouseButton('left', $false)
  Start-Sleep -Milliseconds 60
}

function Invoke-PcUiaExpandCollapse {
  param(
    [string]$Ref,
    $Element,
    [string]$Action
  )
  $pattern = Get-PcUiaPattern -Element $Element -Pattern ([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
  if ($null -eq $pattern) {
    throw (New-PcUiaPatternError -Ref $Ref -Action $Action -Element $Element)
  }
  $expected = 'Collapsed'
  if ($Action -eq 'expand') { $expected = 'Expanded' }
  try {
    if ($Action -eq 'expand') {
      $pattern.Expand()
    } else {
      $pattern.Collapse()
    }
  } catch {
    throw (New-PcUiaActionError -Ref $Ref -Action $Action -Message $_.Exception.Message)
  }
  $state = ''
  $attempt = 0
  while ($attempt -lt 10) {
    $attempt = $attempt + 1
    Start-Sleep -Milliseconds 40
    try { $state = [string]$pattern.Current.ExpandCollapseState } catch { $state = '' }
    if ($state -eq $expected) { break }
  }
  return [ordered]@{
    ref = [string]$Ref
    action = [string]$Action
    verified = [bool]($state -eq $expected)
    value = [string]$state
  }
}

# endregion

# region -- ops ------------------------------------------------------------

function Invoke-PcUiaTree {
  param([hashtable]$OpArgs)

  $depth = Get-PcUiaIntArg -OpArgs $OpArgs -Name 'depth' -Default 6
  if ($depth -lt 0) { $depth = 0 }
  if ($depth -gt 32) { $depth = 32 }

  $maxNodes = Get-PcUiaIntArg -OpArgs $OpArgs -Name 'maxNodes' -Default 400
  if ($maxNodes -lt 1) { $maxNodes = 1 }
  if ($maxNodes -gt 5000) { $maxNodes = 5000 }

  $interactiveOnly = Get-PcUiaBoolArg -OpArgs $OpArgs -Name 'interactiveOnly' -Default $false
  $includeOffscreen = Get-PcUiaBoolArg -OpArgs $OpArgs -Name 'includeOffscreen' -Default $false

  $rootInfo = Resolve-PcUiaRoot -OpArgs $OpArgs -PreferForeground
  $rootElement = $rootInfo['element']
  $rootRef = [string]$rootInfo['ref']

  $nodes = New-Object System.Collections.ArrayList
  $state = @{
    nodes = $nodes
    count = 0
    scanned = 0
    truncated = $false
    maxNodes = $maxNodes
    maxDepth = $depth
    interactiveOnly = $interactiveOnly
    includeOffscreen = $includeOffscreen
  }

  $rootNode = $null
  if ($null -ne $rootElement) {
    $rootNode = ConvertTo-PcUiaNode -Element $rootElement -Ref $rootRef -Depth 0
    if ($null -ne $rootNode) {
      $null = $nodes.Add($rootNode)
      $state['count'] = 1
      $state['scanned'] = 1
      if ($depth -ge 1) {
        Add-PcUiaSubtree -Element $rootElement -Ref $rootRef -Depth 1 -State $state
      }
    }
  }

  return [ordered]@{
    root = $rootNode
    nodes = @($nodes)
    truncated = [bool]$state['truncated']
    scanned = [int]$state['scanned']
  }
}

function Invoke-PcUiaFind {
  param([hashtable]$OpArgs)

  $nameFilter = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'name' -Default '')
  $idFilter = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'automationId' -Default '')
  $typeFilter = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'type' -Default '')
  $classFilter = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'className' -Default '')
  $regexFilter = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'regex' -Default '')

  $maxResults = Get-PcUiaIntArg -OpArgs $OpArgs -Name 'maxResults' -Default 25
  if ($maxResults -lt 1) { $maxResults = 1 }
  if ($maxResults -gt 1000) { $maxResults = 1000 }

  $interactiveOnly = Get-PcUiaBoolArg -OpArgs $OpArgs -Name 'interactiveOnly' -Default $true

  $regex = $null
  if (-not [string]::IsNullOrEmpty($regexFilter)) {
    try {
      $regex = New-Object System.Text.RegularExpressions.Regex($regexFilter, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
    } catch {
      throw [PcOpException]::new('E_BAD_REQUEST', ('invalid regex: ' + $_.Exception.Message), @{ regex = $regexFilter })
    }
  }

  $rootInfo = Resolve-PcUiaRoot -OpArgs $OpArgs -PreferForeground
  $rootElement = $rootInfo['element']
  $rootRef = [string]$rootInfo['ref']

  $descendants = $null
  try { $descendants = $rootElement.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) } catch { $descendants = $null }
  if ($null -eq $descendants) {
    throw [PcOpException]::new('E_UIA_FAILED', 'could not enumerate descendants of the target element', @{ ref = $rootRef })
  }

  $total = 0
  try { $total = [int]$descendants.Count } catch { $total = 0 }

  $matches = New-Object System.Collections.ArrayList
  $truncated = $false
  $examined = 0
  $scanLimit = 5000

  foreach ($element in $descendants) {
    $examined = $examined + 1
    if ($examined -gt $scanLimit) {
      $truncated = $true
      break
    }

    $nameValue = ''
    try { $nameValue = [string]$element.Current.Name } catch { continue }

    if (-not [string]::IsNullOrEmpty($nameFilter)) {
      if ($nameValue.IndexOf($nameFilter, [System.StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
    }
    if ($null -ne $regex) {
      $isMatch = $false
      try { $isMatch = [bool]$regex.IsMatch($nameValue) } catch { $isMatch = $false }
      if (-not $isMatch) { continue }
    }
    if (-not [string]::IsNullOrEmpty($idFilter)) {
      $idValue = ''
      try { $idValue = [string]$element.Current.AutomationId } catch { continue }
      if (-not [string]::Equals($idValue, $idFilter, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
    }
    if (-not [string]::IsNullOrEmpty($classFilter)) {
      $classValue = ''
      try { $classValue = [string]$element.Current.ClassName } catch { continue }
      if (-not [string]::Equals($classValue, $classFilter, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
    }
    if (-not [string]::IsNullOrEmpty($typeFilter)) {
      $typeValue = ''
      try { $typeValue = ConvertTo-PcUiaTypeName -ControlType $element.Current.ControlType } catch { continue }
      if (-not [string]::Equals($typeValue, $typeFilter, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
    }

    $ref = Get-PcUiaElementRef -Element $element
    if ([string]::IsNullOrEmpty($ref)) { continue }

    # Keep the returned ref usable: re-resolve it through the ui_act walk and
    # require that it lands on the same element.
    $check = Resolve-PcUiaRefCore -Ref $ref -ExpectName ''
    if (-not [bool]$check['ok']) { continue }
    $same = $false
    try { $same = [bool][System.Windows.Automation.Automation]::Compare($check['element'], $element) } catch { $same = $false }
    if (-not $same) { continue }

    $nodeDepth = @($ref.Split('/')).Count - 1
    $node = ConvertTo-PcUiaNode -Element $element -Ref $ref -Depth $nodeDepth
    if ($null -eq $node) { continue }
    if ($interactiveOnly) {
      if (-not (Test-PcUiaNodeInteractive -Node $node)) { continue }
    }

    $null = $matches.Add($node)
    if ($matches.Count -ge $maxResults) {
      if ($examined -lt $total) { $truncated = $true }
      break
    }
  }

  return [ordered]@{
    matches = @($matches)
    truncated = [bool]$truncated
  }
}

function Invoke-PcUiaAct {
  param([hashtable]$OpArgs)

  $ref = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'ref' -Default '')
  $action = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'action' -Default '')
  $expectName = [string](Get-PcUiaArg -OpArgs $OpArgs -Name 'expectName' -Default '')

  if ([string]::IsNullOrWhiteSpace($ref)) {
    throw [PcOpException]::new('E_BAD_REQUEST', 'ref is required for ui_act')
  }
  if ([string]::IsNullOrWhiteSpace($action)) {
    throw [PcOpException]::new('E_BAD_REQUEST', 'action is required for ui_act', @{ ref = $ref })
  }

  $action = $action.Trim().ToLowerInvariant()
  if ($script:PcUiaKnownActions -notcontains $action) {
    throw [PcOpException]::new('E_BAD_REQUEST', ('unknown ui_act action: ' + $action), @{ ref = $ref; action = $action })
  }

  $hasValue = $false
  $value = ''
  if ($null -ne $OpArgs -and $OpArgs.ContainsKey('value') -and $null -ne $OpArgs['value']) {
    $hasValue = $true
    $value = [string]$OpArgs['value']
  }

  $resolved = Resolve-PcUiaRef -Ref $ref -ExpectName $expectName
  $element = $resolved['element']
  $hwnd = [long]$resolved['hwnd']

  switch ($action) {

    'invoke' {
      $pattern = Get-PcUiaPattern -Element $element -Pattern ([System.Windows.Automation.InvokePattern]::Pattern)
      if ($null -eq $pattern) {
        throw (New-PcUiaPatternError -Ref $ref -Action $action -Element $element)
      }
      try {
        $pattern.Invoke()
      } catch {
        throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
      }
      return [ordered]@{
        ref = $ref
        action = $action
      }
    }

    'click' {
      $handled = $false
      $invokePattern = Get-PcUiaPattern -Element $element -Pattern ([System.Windows.Automation.InvokePattern]::Pattern)
      if ($null -ne $invokePattern) {
        try {
          $invokePattern.Invoke()
        } catch {
          throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
        }
        $handled = $true
      }
      if (-not $handled) {
        $togglePattern = Get-PcUiaPattern -Element $element -Pattern ([System.Windows.Automation.TogglePattern]::Pattern)
        if ($null -ne $togglePattern) {
          try {
            $togglePattern.Toggle()
          } catch {
            throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
          }
          $handled = $true
        }
      }
      if (-not $handled) {
        $selectionPattern = Get-PcUiaPattern -Element $element -Pattern ([System.Windows.Automation.SelectionItemPattern]::Pattern)
        if ($null -ne $selectionPattern) {
          try {
            $selectionPattern.Select()
          } catch {
            throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
          }
          $handled = $true
        }
      }
      if (-not $handled) {
        Invoke-PcUiaMouseClick -Ref $ref -Hwnd $hwnd -Element $element
      }
      return [ordered]@{
        ref = $ref
        action = $action
      }
    }

    'setvalue' {
      if (-not $hasValue) {
        throw [PcOpException]::new('E_BAD_REQUEST', 'value is required for action setvalue', @{ ref = $ref; action = $action })
      }
      $valuePattern = Get-PcUiaPattern -Element $element -Pattern ([System.Windows.Automation.ValuePattern]::Pattern)
      if ($null -eq $valuePattern) {
        throw (New-PcUiaPatternError -Ref $ref -Action $action -Element $element)
      }
      $readOnly = $false
      try { $readOnly = [bool]$valuePattern.Current.IsReadOnly } catch { $readOnly = $false }
      if ($readOnly) {
        throw [PcOpException]::new('E_READONLY', 'element value is read only', @{ ref = $ref; action = $action })
      }
      $applied = $false
      try {
        $valuePattern.SetValue($value)
        $applied = $true
      } catch {
        $applied = $false
      }
      if (-not $applied) {
        try { $element.SetFocus() } catch { }
        Start-Sleep -Milliseconds 50
        try {
          $valuePattern.SetValue($value)
        } catch {
          throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
        }
      }
      $readBack = ''
      $verified = $false
      $attempt = 0
      while ($attempt -lt 10) {
        $attempt = $attempt + 1
        try { $readBack = [string]$valuePattern.Current.Value } catch { $readBack = '' }
        if ([string]::Equals($readBack, $value, [System.StringComparison]::Ordinal)) {
          $verified = $true
          break
        }
        Start-Sleep -Milliseconds 40
      }
      return [ordered]@{
        ref = $ref
        action = $action
        verified = [bool]$verified
        value = [string]$readBack
      }
    }

    'toggle' {
      $togglePattern = Get-PcUiaPattern -Element $element -Pattern ([System.Windows.Automation.TogglePattern]::Pattern)
      if ($null -eq $togglePattern) {
        throw (New-PcUiaPatternError -Ref $ref -Action $action -Element $element)
      }
      $before = ''
      try { $before = [string]$togglePattern.Current.ToggleState } catch { $before = '' }
      try {
        $togglePattern.Toggle()
      } catch {
        throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
      }
      $after = $before
      $attempt = 0
      while ($attempt -lt 10) {
        $attempt = $attempt + 1
        Start-Sleep -Milliseconds 40
        try { $after = [string]$togglePattern.Current.ToggleState } catch { $after = $before }
        if ($after -ne $before) { break }
      }
      return [ordered]@{
        ref = $ref
        action = $action
        verified = [bool]($after -ne $before)
        value = [string]$after
      }
    }

    'expand' {
      return (Invoke-PcUiaExpandCollapse -Ref $ref -Element $element -Action $action)
    }

    'collapse' {
      return (Invoke-PcUiaExpandCollapse -Ref $ref -Element $element -Action $action)
    }

    'focus' {
      try {
        $element.SetFocus()
      } catch {
        throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
      }
      Start-Sleep -Milliseconds 60
      $verified = $false
      try { $verified = [bool]$element.Current.HasKeyboardFocus } catch { $verified = $false }
      return [ordered]@{
        ref = $ref
        action = $action
        verified = [bool]$verified
      }
    }

    'scrollintoview' {
      $scrollPattern = Get-PcUiaPattern -Element $element -Pattern ([System.Windows.Automation.ScrollItemPattern]::Pattern)
      if ($null -eq $scrollPattern) {
        throw (New-PcUiaPatternError -Ref $ref -Action $action -Element $element)
      }
      try {
        $scrollPattern.ScrollIntoView()
      } catch {
        throw (New-PcUiaActionError -Ref $ref -Action $action -Message $_.Exception.Message)
      }
      $verified = $false
      $attempt = 0
      while ($attempt -lt 10) {
        $attempt = $attempt + 1
        Start-Sleep -Milliseconds 40
        $offscreen = $true
        try { $offscreen = [bool]$element.Current.IsOffscreen } catch { $offscreen = $true }
        if (-not $offscreen) {
          $verified = $true
          break
        }
      }
      return [ordered]@{
        ref = $ref
        action = $action
        verified = [bool]$verified
      }
    }
  }

  throw [PcOpException]::new('E_BAD_REQUEST', ('unhandled ui_act action: ' + $action), @{ ref = $ref; action = $action })
}

# endregion

# region -- public entry point -------------------------------------------

function Invoke-UiaOp {
  # Dispatcher for the ui_* ops. Called by agent.ps1 as:
  #   Invoke-UiaOp -Op <name> -Args <hashtable>
  # Must stay an advanced function: a plain function can not bind -Args on
  # Windows PowerShell 5.1 (see the header note).
  [CmdletBinding()]
  param(
    [string]$Op,
    [Alias('Args')]
    [hashtable]$OpArgs
  )

  Initialize-PcUia

  $table = $OpArgs
  if ($null -eq $table) { $table = @{} }

  $name = [string]$Op
  if ([string]::IsNullOrWhiteSpace($name)) {
    throw [PcOpException]::new('E_BAD_REQUEST', 'op is required')
  }
  $name = $name.Trim().ToLowerInvariant()

  switch ($name) {
    'ui_tree' { return (Invoke-PcUiaTree -OpArgs $table) }
    'ui_find' { return (Invoke-PcUiaFind -OpArgs $table) }
    'ui_act' { return (Invoke-PcUiaAct -OpArgs $table) }
    default {
      throw [PcOpException]::new('E_UNKNOWN_OP', ('unknown uia op: ' + $name), @{ op = $name })
    }
  }
}

# endregion
