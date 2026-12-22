$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName PresentationFramework,PresentationCore,WindowsBase,System.Xaml

if (-not ('BcUiSmokeNative' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BcUiSmokeNative
{
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    [DllImport("user32.dll", SetLastError = true, EntryPoint = "AdjustWindowRectExForDpi")]
    private static extern bool AdjustWindowRectExForDpi(ref RECT rect, uint style, bool menu, uint exStyle, uint dpi);
    [DllImport("user32.dll", SetLastError = true, EntryPoint = "AdjustWindowRectEx")]
    private static extern bool AdjustWindowRectEx(ref RECT rect, uint style, bool menu, uint exStyle);
    [DllImport("user32.dll")]
    private static extern uint GetDpiForSystem();
    public static int GetSystemDpi()
    {
        try
        {
            uint dpi = GetDpiForSystem();
            if (dpi >= 48 && dpi <= 960) { return (int)dpi; }
        }
        catch (EntryPointNotFoundException) { }
        return 96;
    }
    public static int[] GetNonClientSize(int dpi)
    {
        RECT rect;
        rect.Left = 0; rect.Top = 0; rect.Right = 0; rect.Bottom = 0;
        uint style = 0x00CF0000;
        uint exStyle = 0;
        bool ok = false;
        try { ok = AdjustWindowRectExForDpi(ref rect, style, false, exStyle, (uint)dpi); }
        catch (EntryPointNotFoundException) { ok = false; }
        if (!ok) { ok = AdjustWindowRectEx(ref rect, style, false, exStyle); }
        if (!ok) { throw new InvalidOperationException("AdjustWindowRectEx failed: " + Marshal.GetLastWin32Error()); }
        return new int[] { rect.Right - rect.Left, rect.Bottom - rect.Top };
    }
}
'@ -ErrorAction Stop
}

. (Join-Path $root 'product\app\lib\common.ps1')
. (Join-Path $root 'product\app\lib\ui-model.ps1')
. (Join-Path $root 'product\app\lib\ui-xaml.ps1')
foreach ($task3Module in @('ui-charts.ps1','ui-sampler.ps1','ui-app.ps1','ui-wizard.ps1','ui-options.ps1')) {
    $task3Path = Join-Path $root ('product\app\lib\' + $task3Module)
    if (Test-Path -LiteralPath $task3Path) { . $task3Path }
}

$script:UiWindows = @()
$script:UiApp = $null
$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('bc-ui-smoke-' + [guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempDir -Force)

function Assert-UiSmoke([bool]$Condition, [string]$Message) {
    if (-not $Condition) { throw $Message }
}

function Find-UiNamedControl($Window, [string]$Name) {
    $control = $Window.FindName($Name)
    Assert-UiSmoke ($null -ne $control) ("FindName 未找到命名控件：" + $Name)
    return $control
}

function Get-UiDescendants($Node) {
    $result = New-Object System.Collections.ArrayList
    foreach ($child in [System.Windows.LogicalTreeHelper]::GetChildren([System.Windows.DependencyObject]$Node)) {
        if ($child -isnot [System.Windows.DependencyObject]) { continue }
        [void]$result.Add($child)
        foreach ($sub in @(Get-UiDescendants -Node $child)) { [void]$result.Add($sub) }
    }
    if ($Node -is [System.Windows.Controls.ItemsControl]) {
        foreach ($item in $Node.Items) {
            if ($item -isnot [System.Windows.DependencyObject]) { continue }
            if (-not $result.Contains($item)) {
                [void]$result.Add($item)
                foreach ($sub in @(Get-UiDescendants -Node $item)) {
                    if (-not $result.Contains($sub)) { [void]$result.Add($sub) }
                }
            }
        }
    }
    return $result.ToArray()
}

function Test-UiInteractiveAccessibility($Window, [string]$WindowName) {
    foreach ($node in @(Get-UiDescendants -Node $Window)) {
        $isInteractive = (
            ($node -is [System.Windows.Controls.Primitives.ButtonBase]) -or
            ($node -is [System.Windows.Controls.TextBox]) -or
            ($node -is [System.Windows.Controls.ComboBox]) -or
            ($node -is [System.Windows.Controls.Slider]) -or
            ($node -is [System.Windows.Controls.ListBox]) -or
            ($node -is [System.Windows.Controls.ComboBoxItem]) -or
            ($node -is [System.Windows.Controls.ListBoxItem])
        )
        if (-not $isInteractive) { continue }
        $typeName = $node.GetType().Name
        $autoName = [System.Windows.Automation.AutomationProperties]::GetName($node)
        Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$autoName)) ("{0} 的交互控件 {1} 缺少 AutomationProperties.Name" -f $WindowName, $typeName)
        Assert-UiSmoke ($null -ne $node.ToolTip -and -not [string]::IsNullOrWhiteSpace([string]$node.ToolTip)) ("{0} 的交互控件 {1} 缺少 ToolTip" -f $WindowName, $typeName)
        if ($node -is [System.Windows.Controls.Control]) {
            Assert-UiSmoke ($node.TabIndex -ge 0) ("{0} 的交互控件 {1} TabIndex 无效" -f $WindowName, $typeName)
        }
        if ($node -is [System.Windows.Controls.Button]) {
            Assert-UiSmoke ($node.IsEnabled -eq $false) ("{0} 的按钮初始必须禁用：{1}" -f $WindowName, $node.Name)
        }
    }
}

function Assert-UiThrows($Action, [string]$Label, [string]$MessagePattern = '') {
    $caught = $null
    try {
        [void](& $Action)
    } catch {
        $caught = $_
    }
    Assert-UiSmoke ($null -ne $caught) ("预期抛出异常但调用成功：" + $Label)
    if ($MessagePattern) {
        $allMessages = @($caught.Exception.Message)
        if ($null -ne $caught.Exception.InnerException) {
            $allMessages += $caught.Exception.InnerException.Message
        }
        $joined = $allMessages -join ' | '
        Assert-UiSmoke ($joined -match $MessagePattern) ("异常消息不符合预期：{0}，实际：{1}" -f $Label, $joined)
    }
}

function Get-UiClientDipForOuter([int]$OuterWidth, [int]$OuterHeight) {
    $dpi = [BcUiSmokeNative]::GetSystemDpi()
    $nonClient = @([BcUiSmokeNative]::GetNonClientSize($dpi))
    Assert-UiSmoke ($nonClient.Count -eq 2 -and $nonClient[0] -gt 0 -and $nonClient[1] -gt 0) ("系统非客户区尺寸异常：" + ($nonClient -join 'x'))
    $outerPxW = [int][math]::Round($OuterWidth * $dpi / 96.0)
    $outerPxH = [int][math]::Round($OuterHeight * $dpi / 96.0)
    $clientW = ($outerPxW - $nonClient[0]) * 96.0 / $dpi
    $clientH = ($outerPxH - $nonClient[1]) * 96.0 / $dpi
    return [pscustomobject]@{
        Width = [double]$clientW
        Height = [double]$clientH
        Dpi = [int]$dpi
        NonClientWidth = [int]$nonClient[0]
        NonClientHeight = [int]$nonClient[1]
    }
}

function Find-UiKpiLabel($KpiGrid, [string]$ValueName) {
    foreach ($child in @($KpiGrid.Children)) {
        if ($child -isnot [System.Windows.Controls.StackPanel]) { continue }
        if ($child.Children.Count -ge 2 -and $child.Children[0] -is [System.Windows.Controls.TextBlock] -and $child.Children[0].Name -eq $ValueName) {
            return $child.Children[1]
        }
    }
    throw ("KpiGrid 中未找到值控件对应标签：" + $ValueName)
}

function Assert-UiNamedTabOrder($Window, [string[]]$Entries, [string]$Label) {
    $expectedNames = New-Object System.Collections.ArrayList
    $lastIndex = -1
    foreach ($entry in $Entries) {
        $parts = $entry -split '='
        $name = $parts[0]
        $expectedIndex = [int]$parts[1]
        $control = $Window.FindName($name)
        Assert-UiSmoke ($null -ne $control) ("{0} 缺少 Tab 顺序控件：{1}" -f $Label, $name)
        Assert-UiSmoke ([bool]$control.IsTabStop) ("{0} 控件应可通过 Tab 到达：{1}" -f $Label, $name)
        Assert-UiSmoke ([int]$control.TabIndex -eq $expectedIndex) ("{0} {1}.TabIndex 应为 {2}，实际 {3}" -f $Label, $name, $expectedIndex, $control.TabIndex)
        Assert-UiSmoke ($expectedIndex -gt $lastIndex) ("{0} 预期 TabIndex 未严格递增：{1}" -f $Label, $name)
        $lastIndex = $expectedIndex
        [void]$expectedNames.Add($name)
    }
    $actual = @(Get-UiDescendants -Node $Window |
        Where-Object { $_ -is [System.Windows.Controls.Control] -and $_.IsTabStop -eq $true -and -not [string]::IsNullOrWhiteSpace($_.Name) } |
        Sort-Object TabIndex, Name |
        ForEach-Object { $_.Name })
    $expectedText = @($expectedNames) -join ','
    $actualText = @($actual) -join ','
    Assert-UiSmoke ($actualText -ceq $expectedText) ("{0} 命名 Tab 停靠顺序或集合不符。期望：{1}；实际：{2}" -f $Label, $expectedText, $actualText)
}

function Invoke-UiLayout($Window, [double]$Width, [double]$Height) {
    $content = $Window.Content
    Assert-UiSmoke ($content -is [System.Windows.FrameworkElement]) ("窗口缺少 FrameworkElement 内容：" + $Window.Name)
    $size = New-Object System.Windows.Size -ArgumentList $Width, $Height
    $rect = New-Object System.Windows.Rect -ArgumentList 0.0, 0.0, $Width, $Height
    $content.Measure($size)
    $content.Arrange($rect)
    $content.UpdateLayout()
    return $content
}

function Get-UiBounds($Element, $Ancestor) {
    $point = New-Object System.Windows.Point -ArgumentList 0.0, 0.0
    $origin = $Element.TransformToAncestor($Ancestor).Transform($point)
    return [pscustomobject]@{
        Left = [double]$origin.X
        Top = [double]$origin.Y
        Right = [double]($origin.X + $Element.ActualWidth)
        Bottom = [double]($origin.Y + $Element.ActualHeight)
        Width = [double]$Element.ActualWidth
        Height = [double]$Element.ActualHeight
    }
}

function Assert-UiInside($Element, $Ancestor, [string]$Label, [double]$Tolerance = 1.0) {
    $bounds = Get-UiBounds -Element $Element -Ancestor $Ancestor
    Assert-UiSmoke ($bounds.Width -gt 0 -and $bounds.Height -gt 0) ("布局尺寸为零：" + $Label)
    Assert-UiSmoke ($bounds.Left -ge -$Tolerance -and $bounds.Top -ge -$Tolerance) ("布局越出左上边界：{0} ({1:N1},{2:N1})" -f $Label, $bounds.Left, $bounds.Top)
    Assert-UiSmoke ($bounds.Right -le ($Ancestor.ActualWidth + $Tolerance)) ("布局越出右边界：{0} right={1:N1} ancestor={2:N1}" -f $Label, $bounds.Right, $Ancestor.ActualWidth)
    Assert-UiSmoke ($bounds.Bottom -le ($Ancestor.ActualHeight + $Tolerance)) ("布局越出下边界：{0} bottom={1:N1} ancestor={2:N1}" -f $Label, $bounds.Bottom, $Ancestor.ActualHeight)
    return $bounds
}

try {
    $stylesPath = Join-Path $root 'product\app\ui\styles.xaml'
    $mainPath = Join-Path $root 'product\app\ui\main.xaml'
    $wizardPath = Join-Path $root 'product\app\ui\wizard.xaml'
    $optionsPath = Join-Path $root 'product\app\ui\options.xaml'

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $fixtures = @{
        malformed = '<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"><SolidColorBrush x:Key="BrushAccent" Color="#2563EB"/>'
        wrongRoot = '<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"></Grid>'
        missingMarker = '<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"><SolidColorBrush x:Key="BrushAccent" Color="#2563EB"/></ResourceDictionary>'
        missingRequired = '<ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml" xmlns:sys="clr-namespace:System;assembly=mscorlib"><sys:String x:Key="BcStylesResourceKey">styles.xaml</sys:String><SolidColorBrush x:Key="BrushAccent" Color="#2563EB"/></ResourceDictionary>'
        dtd = '<!DOCTYPE ResourceDictionary [<!ENTITY xxe "blocked">]><ResourceDictionary xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">&xxe;</ResourceDictionary>'
    }
    $fixturePaths = @{}
    foreach ($key in $fixtures.Keys) {
        $fixturePath = Join-Path $tempDir ($key + '-styles.xaml')
        [System.IO.File]::WriteAllText($fixturePath, $fixtures[$key], $utf8NoBom)
        $fixturePaths[$key] = $fixturePath
    }
    $missingStylesPath = Join-Path $tempDir 'missing-styles.xaml'

    # 负例必须发生在 Application 创建之前：加载器应先解析并校验候选资源，再提交到 WPF。
    Assert-UiThrows { Read-BcXamlFile -Path $fixturePaths.dtd } 'Read-BcXamlFile 必须拒绝 DTD/DOCTYPE' 'DTD|DOCTYPE|禁止'
    $directStyles = Read-BcXamlFile -Path $stylesPath
    Assert-UiSmoke ($directStyles -is [System.Windows.ResourceDictionary]) 'Read-BcXamlFile 应返回 ResourceDictionary'
    Assert-UiSmoke ($directStyles.Contains('BcStylesResourceKey')) 'Read-BcXamlFile 未读到 BcStylesResourceKey'
    $directWrongRoot = Read-BcXamlFile -Path $fixturePaths.wrongRoot
    Assert-UiSmoke ($directWrongRoot -is [System.Windows.Controls.Grid]) 'Read-BcXamlFile 应返回 XAML 根对象'

    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $missingStylesPath } '缺失 styles.xaml 必须抛出' 'styles'
    Assert-UiSmoke ($null -eq [System.Windows.Application]::Current) '加载失败时不应创建 Application.Current（缺失文件）'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.malformed } '损坏的 styles.xaml 必须抛出' '格式错误|XML'
    Assert-UiSmoke ($null -eq [System.Windows.Application]::Current) '加载失败时不应创建 Application.Current（XML 损坏）'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.dtd } '含 DTD 的 styles.xaml 必须抛出' 'DTD|DOCTYPE|禁止'
    Assert-UiSmoke ($null -eq [System.Windows.Application]::Current) '加载失败时不应创建 Application.Current（DTD）'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.wrongRoot } '根对象错误的 styles.xaml 必须抛出' 'ResourceDictionary'
    Assert-UiSmoke ($null -eq [System.Windows.Application]::Current) '加载失败时不应创建 Application.Current（根对象错误）'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.missingMarker } '缺少 BcStylesResourceKey 必须抛出' 'BcStylesResourceKey|缺少必需样式资源'
    Assert-UiSmoke ($null -eq [System.Windows.Application]::Current) '加载失败时不应创建 Application.Current（缺少标记）'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.missingRequired } '缺少必需样式键必须抛出' 'BcButtonTemplate|缺少必需样式资源'
    Assert-UiSmoke ($null -eq [System.Windows.Application]::Current) '加载失败时不应创建 Application.Current（缺少必需样式键）'

    $app = Initialize-BcWpfApplication -StylesPath $stylesPath
    Assert-UiSmoke ($null -ne $app) 'Initialize-BcWpfApplication 未返回 Application'
    Assert-UiSmoke ([object]::ReferenceEquals($app, [System.Windows.Application]::Current)) 'Initialize-BcWpfApplication 未使用 Application.Current'
    Assert-UiSmoke ($app.ShutdownMode -eq [System.Windows.ShutdownMode]::OnExplicitShutdown) 'Application.ShutdownMode 应为 OnExplicitShutdown'
    $script:UiApp = $app
    $firstDictCount = $app.Resources.MergedDictionaries.Count
    Assert-UiSmoke ($firstDictCount -ge 1) 'styles.xaml 未合并到 Application.Resources.MergedDictionaries'
    $appAgain = Initialize-BcWpfApplication -StylesPath $stylesPath
    Assert-UiSmoke ([object]::ReferenceEquals($app, $appAgain)) '重复初始化应复用同一 Application'
    Assert-UiSmoke ($app.Resources.MergedDictionaries.Count -eq $firstDictCount) '重复初始化重复合并了 styles.xaml'

    # 已初始化后，错误候选仍必须被拒绝，且不得污染现有 Application 资源。
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.wrongRoot } '已初始化后根对象错误仍必须抛出' 'ResourceDictionary'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.missingMarker } '已初始化后缺少标记仍必须抛出' 'BcStylesResourceKey|缺少必需样式资源'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.missingRequired } '已初始化后缺少必需键仍必须抛出' 'BcButtonTemplate|缺少必需样式资源'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.malformed } '已初始化后损坏 XML 仍必须抛出' '格式错误|XML'
    Assert-UiThrows { Initialize-BcWpfApplication -StylesPath $fixturePaths.dtd } '已初始化后 DTD 仍必须抛出' 'DTD|DOCTYPE|禁止'
    Assert-UiSmoke ([object]::ReferenceEquals($app, [System.Windows.Application]::Current)) '拒绝错误候选后必须保留原 Application'
    Assert-UiSmoke ($app.Resources.MergedDictionaries.Count -eq $firstDictCount) '拒绝错误候选后不得改变已合并字典数量'
    Assert-UiSmoke ($null -ne $app.TryFindResource('BrushAccent')) '拒绝错误候选后 styles 资源应保持可用'
    $appThird = Initialize-BcWpfApplication -StylesPath $stylesPath
    Assert-UiSmoke ([object]::ReferenceEquals($app, $appThird)) '拒绝错误候选后仍应可复用原 Application'
    Assert-UiSmoke ($app.Resources.MergedDictionaries.Count -eq $firstDictCount) '拒绝错误候选后重复初始化仍不得重复合并'

    $requiredResourceKeys = @(
        'BrushBg','BrushCard','BrushBorder','BrushText','BrushMuted','BrushAccent','BrushSuccess','BrushWarning','BrushDanger',
        'CardBorder','PrimaryButton','SecondaryButton','DangerButton','IconButton'
    )
    foreach ($key in $requiredResourceKeys) {
        $resource = $app.TryFindResource($key)
        Assert-UiSmoke ($null -ne $resource) ("Application 资源缺少键：" + $key)
    }

    $expectedColors = @{
        BrushBg = '#FFF4F6F9'; BrushCard = '#FFFFFFFF'; BrushBorder = '#FFE2E8F0'; BrushText = '#FF1F2937'; BrushMuted = '#FF64748B';
        BrushAccent = '#FF2563EB'; BrushSuccess = '#FF15803D'; BrushWarning = '#FFB45309'; BrushDanger = '#FFB91C1C'
    }
    foreach ($key in $expectedColors.Keys) {
        $brush = $app.TryFindResource($key)
        Assert-UiSmoke ($brush -is [System.Windows.Media.SolidColorBrush]) ("{0} 必须是 SolidColorBrush" -f $key)
        Assert-UiSmoke (([string]$brush.Color).ToUpperInvariant() -eq $expectedColors[$key]) ("{0} 颜色应为 {1}，实际 {2}" -f $key, $expectedColors[$key], $brush.Color)
    }

    foreach ($buttonStyleKey in @('PrimaryButton','SecondaryButton','DangerButton','IconButton')) {
        $buttonStyle = $app.TryFindResource($buttonStyleKey)
        Assert-UiSmoke ($buttonStyle -is [System.Windows.Style]) ("{0} 必须是 Style" -f $buttonStyleKey)
        $probeButton = New-Object System.Windows.Controls.Button
        $probeButton.Style = $buttonStyle
        [void]$probeButton.ApplyTemplate()
        Assert-UiSmoke ($null -ne $probeButton.Template) ("{0} 缺少 ControlTemplate" -f $buttonStyleKey)
        Assert-UiSmoke ([double]$probeButton.Height -eq 32.0) ("{0} 按钮高度应为 32" -f $buttonStyleKey)
    }
    $inputStyle = $app.TryFindResource('InputTextBox')
    Assert-UiSmoke ($inputStyle -is [System.Windows.Style]) '缺少 InputTextBox 样式'
    $probeTextBox = New-Object System.Windows.Controls.TextBox
    $probeTextBox.Style = $inputStyle
    [void]$probeTextBox.ApplyTemplate()
    Assert-UiSmoke ($null -ne $probeTextBox.Template) 'InputTextBox 缺少 ControlTemplate'
    Assert-UiSmoke ([double]$probeTextBox.Height -eq 32.0) 'InputTextBox 高度应为 32'

    $main = Read-BcXamlFile -Path $mainPath
    $script:UiWindows += $main
    $wizard = Read-BcXamlFile -Path $wizardPath
    $script:UiWindows += $wizard
    $options = Read-BcXamlFile -Path $optionsPath
    $script:UiWindows += $options

    Assert-UiSmoke ($main -is [System.Windows.Window] -and $main.Name -eq 'MainWindow') 'main.xaml 根对象必须是 MainWindow'
    Assert-UiSmoke ($wizard -is [System.Windows.Window] -and $wizard.Name -eq 'WizardWindow') 'wizard.xaml 根对象必须是 WizardWindow'
    Assert-UiSmoke ($options -is [System.Windows.Window] -and $options.Name -eq 'OptionsWindow') 'options.xaml 根对象必须是 OptionsWindow'

    $mainNames = @(
        'MainWindow','Toolbar','BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnRefresh','BtnOptions','BtnLogs','BtnAbout',
        'TaskListPanel','EmptyStatePanel','TaskItems','ConfigCard','TxtTaskTitle','TxtTargetSummary','TxtCacheSummary','TxtStatusBadge','TxtCachePath',
        'CapacityEditPanel','TxtCapacityInput','SliderCapacity','BtnCapacityMax','BtnCapacityApply','BtnCapacityCancel','TxtCapacityRange','TxtCapacityDetail','TxtCapacityHint','TxtCapacityError',
        'StatsCard','TxtHitRate','TxtReadHits','TxtL2ReadRate','TxtL2WriteRate','TxtCacheUsage','TxtCacheCapacity','CanvasHitChart','CanvasThroughputChart','CmbTimeWindow','BtnResetStats',
        'MemoryCard','TxtMemory','TxtIndexEstimate','TxtDriverVersion','TxtTestSigning','BtnOpenCacheFolder','BtnOpenLogs',
        'StatusBar','TxtAdminStatus','TxtLastRefresh','TxtTaskSummary',
        'BannerPendingReboot','BtnRebootNow','BtnRebootLater','BannerOldDriver','BtnUpdateDriver','BannerResizeJournal','BtnRecoverResize','BusyPanel','TxtJobStep','TxtJobLog'
    )
    $wizardNames = @(
        'WizardWindow','LstWizardSteps','WizardContent','WizardPageTarget','WizardPageCache','WizardPageConfirm','WizardPageProgress',
        'CmbWizardTarget','LstWizardCacheDisks','TxtWizardCapacity','SliderWizardCapacity','BtnWizardMax','TxtWizardRange','TxtWizardDetail','TxtWizardError','TxtWizardSummary','ChkWipeConsent',
        'BtnWizardCancel','BtnWizardBack','BtnWizardNext','BtnWizardSubmit','TxtWizardLog'
    )
    $optionsNames = @(
        'OptionsWindow','OptionsNav','OptionsContent','PnlOptionGeneral','PnlOptionMonitor','PnlOptionLogs','PnlOptionAbout',
        'CmbDefaultCapacity','ChkRememberWindow','BtnResetOptions','CmbSampleInterval','CmbChartWindow','TxtLogDir','BtnCopyLogDir','BtnOpenLogDir','BtnOpenLatestLog','TxtAbout',
        'BtnOptionsOk','BtnOptionsCancel','BtnOptionsApply'
    )
    foreach ($name in $mainNames) { [void](Find-UiNamedControl -Window $main -Name $name) }
    foreach ($name in $wizardNames) { [void](Find-UiNamedControl -Window $wizard -Name $name) }
    foreach ($name in $optionsNames) { [void](Find-UiNamedControl -Window $options -Name $name) }

    Assert-UiSmoke ([double]$main.Width -eq 1200.0 -and [double]$main.Height -eq 760.0) '主窗尺寸应为 1200×760'
    Assert-UiSmoke ([double]$main.MinWidth -eq 1024.0 -and [double]$main.MinHeight -eq 680.0) '主窗最小尺寸应为 1024×680'
    Assert-UiSmoke ($main.ResizeMode -eq [System.Windows.ResizeMode]::CanResize) '主窗 ResizeMode 必须为 CanResize'
    Assert-UiSmoke ([double]$wizard.Width -eq 780.0 -and [double]$wizard.Height -eq 620.0) '向导窗口尺寸应为 780×620'
    Assert-UiSmoke ([double]$options.Width -eq 640.0 -and [double]$options.Height -eq 520.0) '选项窗口尺寸应为 640×520'
    Assert-UiSmoke ($wizard.ResizeMode -eq [System.Windows.ResizeMode]::NoResize -and -not $wizard.ShowInTaskbar -and $wizard.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::CenterOwner) '向导应为无调整大小、不占任务栏的 CenterOwner 模态对话框'
    Assert-UiSmoke ($options.ResizeMode -eq [System.Windows.ResizeMode]::NoResize -and -not $options.ShowInTaskbar -and $options.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::CenterOwner) '选项应为无调整大小、不占任务栏的 CenterOwner 模态对话框'

    Test-UiInteractiveAccessibility -Window $main -WindowName 'MainWindow'
    Test-UiInteractiveAccessibility -Window $wizard -WindowName 'WizardWindow'
    Test-UiInteractiveAccessibility -Window $options -WindowName 'OptionsWindow'

    foreach ($logSpec in @(
        [pscustomobject]@{ Window = $main; Name = 'TxtJobLog'; Label = '主窗任务日志' },
        [pscustomobject]@{ Window = $wizard; Name = 'TxtWizardLog'; Label = '向导进度日志' },
        [pscustomobject]@{ Window = $options; Name = 'TxtLogDir'; Label = '日志目录' }
    )) {
        $logControl = $logSpec.Window.FindName($logSpec.Name)
        Assert-UiSmoke ($logControl -is [System.Windows.Controls.TextBox]) ("{0} 必须是 TextBox" -f $logSpec.Label)
        Assert-UiSmoke ($logControl.IsReadOnly -eq $true) ("{0} 必须只读" -f $logSpec.Label)
        if ($logSpec.Name -eq 'TxtJobLog') {
            Assert-UiSmoke ($logControl.IsTabStop -eq $false) ("{0} 只读日志不应停在 Tab 序列中" -f $logSpec.Label)
        }
    }
    Assert-UiSmoke ($main.FindName('TaskItems').IsTabStop -eq $true) 'TaskItems 必须显式支持键盘焦点（IsTabStop=True）'
    Assert-UiSmoke ($wizard.FindName('LstWizardCacheDisks').IsTabStop -eq $true) 'LstWizardCacheDisks 必须显式支持键盘焦点（IsTabStop=True）'
    Assert-UiSmoke ($options.FindName('OptionsNav').IsTabStop -eq $true) 'OptionsNav 必须显式支持键盘焦点（IsTabStop=True）'

    $mainTabOrder = @(
        'BtnNewTask=1','BtnEditCapacity=2','BtnDeleteTask=3','BtnStartResume=4','BtnStop=5','BtnClearCache=6','BtnRefresh=7','BtnOptions=8','BtnLogs=9','BtnAbout=10',
        'TaskItems=11','TxtCapacityInput=12','SliderCapacity=13','BtnCapacityMax=14','BtnCapacityApply=15','BtnCapacityCancel=16',
        'CmbTimeWindow=17','BtnResetStats=18','BtnOpenCacheFolder=19','BtnOpenLogs=20',
        'BtnRebootNow=21','BtnRebootLater=22','BtnUpdateDriver=23','BtnRecoverResize=24'
    )
    $wizardTabOrder = @(
        'CmbWizardTarget=31','LstWizardCacheDisks=32','TxtWizardCapacity=33','SliderWizardCapacity=34','BtnWizardMax=35','ChkWipeConsent=36','TxtWizardLog=37',
        'BtnWizardCancel=40','BtnWizardBack=41','BtnWizardNext=42','BtnWizardSubmit=43'
    )
    $optionsTabOrder = @(
        'OptionsNav=40','CmbDefaultCapacity=45','ChkRememberWindow=46','BtnResetOptions=47','CmbSampleInterval=50','CmbChartWindow=51',
        'TxtLogDir=55','BtnCopyLogDir=56','BtnOpenLogDir=57','BtnOpenLatestLog=58','BtnOptionsCancel=60','BtnOptionsApply=61','BtnOptionsOk=62'
    )
    Assert-UiNamedTabOrder -Window $main -Entries $mainTabOrder -Label '主窗'
    Assert-UiNamedTabOrder -Window $wizard -Entries $wizardTabOrder -Label '向导'
    Assert-UiNamedTabOrder -Window $options -Entries $optionsTabOrder -Label '选项'

    $toolbarButtonNames = @('BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnRefresh','BtnOptions','BtnLogs','BtnAbout')
    $lastTab = -1
    foreach ($name in $toolbarButtonNames) {
        $btn = $main.FindName($name)
        $autoName = [System.Windows.Automation.AutomationProperties]::GetName($btn)
        Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$autoName)) ("工具条按钮缺少 AutomationProperties.Name：" + $name)
        Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$btn.ToolTip)) ("工具条按钮缺少 ToolTip：" + $name)
        Assert-UiSmoke ($btn.TabIndex -gt $lastTab) ("工具条按钮 TabIndex 顺序错误：" + $name)
        $lastTab = $btn.TabIndex
    }

    $rootGrid = $main.FindName('RootGrid')
    Assert-UiSmoke ($rootGrid -is [System.Windows.Controls.Grid]) '缺少根布局 RootGrid'
    Assert-UiSmoke ($rootGrid.RowDefinitions.Count -eq 3) '主 Grid 应为三行（工具条/主体/状态栏）'
    $bodyGrid = $main.FindName('BodyGrid')
    Assert-UiSmoke ($bodyGrid -is [System.Windows.Controls.Grid]) '缺少主体 Grid BodyGrid'
    Assert-UiSmoke ($bodyGrid.ColumnDefinitions.Count -eq 2) '主体 Grid 应为两列'
    $leftWidth = [double]$bodyGrid.ColumnDefinitions[0].Width.Value
    Assert-UiSmoke ($bodyGrid.ColumnDefinitions[0].Width.GridUnitType -eq [System.Windows.GridUnitType]::Pixel -and $leftWidth -ge 300.0 -and $leftWidth -le 320.0) ("左侧任务列表列宽应在 300–320，实际 {0}" -f $leftWidth)
    Assert-UiSmoke ($bodyGrid.ColumnDefinitions[1].Width.GridUnitType -eq [System.Windows.GridUnitType]::Star) '右侧列应为弹性 *'
    $rightCards = $main.FindName('RightCardsGrid')
    Assert-UiSmoke ($rightCards -is [System.Windows.Controls.Grid]) '缺少右侧三行 Grid RightCardsGrid'
    Assert-UiSmoke ($rightCards.RowDefinitions.Count -eq 3) '右侧卡片应为三行'
    $rightRows = @($rightCards.RowDefinitions)
    foreach ($index in 0..2) {
        Assert-UiSmoke ($rightRows[$index].Height.GridUnitType -eq [System.Windows.GridUnitType]::Star) ("右侧卡片第 {0} 行应为自适应 *" -f ($index + 1))
    }
    $configRow = $rightRows[0]
    $statsRow = $rightRows[1]
    $memoryRow = $rightRows[2]
    Assert-UiSmoke ($configRow.MinHeight -ge 240.0 -and $configRow.MinHeight -le 250.0) ("配置卡片行 MinHeight 应在 240–250，实际 {0}" -f $configRow.MinHeight)
    Assert-UiSmoke ($configRow.MaxHeight -ge 250.0 -and $configRow.MaxHeight -le 260.0) ("配置卡片行 MaxHeight 应在 250–260，实际 {0}" -f $configRow.MaxHeight)
    Assert-UiSmoke ($statsRow.MinHeight -ge 200.0 -and $statsRow.MinHeight -le 230.0) ("统计卡片行 MinHeight 应在 200–230，实际 {0}" -f $statsRow.MinHeight)
    Assert-UiSmoke ($memoryRow.MinHeight -ge 70.0 -and $memoryRow.MinHeight -le 80.0) ("内存卡片行 MinHeight 应在 70–80，实际 {0}" -f $memoryRow.MinHeight)
    Assert-UiSmoke ($memoryRow.MaxHeight -ge 100.0 -and $memoryRow.MaxHeight -le 115.0) ("内存卡片行 MaxHeight 应在 100–115，实际 {0}" -f $memoryRow.MaxHeight)
    Assert-UiSmoke ([double]$configRow.Height.Value -gt [double]$statsRow.Height.Value -and [double]$statsRow.Height.Value -gt [double]$memoryRow.Height.Value) '右侧三行应保持 config > stats > memory 的自适应权重'
    $configMinHeight = [double]$main.FindName('ConfigCard').MinHeight
    Assert-UiSmoke ($configMinHeight -ge 230.0 -and $configMinHeight -le 240.0 -and $configMinHeight -le $configRow.MinHeight) ("配置卡片应保留常规高度并允许在低高度压缩，实际 MinHeight={0}" -f $configMinHeight)
    $statusGrid = $main.FindName('StatusGrid')
    Assert-UiSmoke ($statusGrid -is [System.Windows.Controls.Grid] -and $statusGrid.ColumnDefinitions.Count -eq 3) '状态栏应有三列'
    $kpiGrid = $main.FindName('KpiGrid')
    Assert-UiSmoke ($kpiGrid -is [System.Windows.Controls.Grid] -and $kpiGrid.ColumnDefinitions.Count -eq 6) 'KPI 应为六等分 Grid'
    $chartsGrid = $main.FindName('ChartsGrid')
    Assert-UiSmoke ($chartsGrid -is [System.Windows.Controls.Grid] -and $chartsGrid.ColumnDefinitions.Count -eq 2) '两张图表应并排两列'
    Assert-UiSmoke ($chartsGrid.ColumnDefinitions[0].Width.GridUnitType -eq [System.Windows.GridUnitType]::Star -and $chartsGrid.ColumnDefinitions[1].Width.GridUnitType -eq [System.Windows.GridUnitType]::Star) '两张图表列应 1:1 等宽'

    foreach ($hiddenName in @('BannerPendingReboot','BannerOldDriver','BannerResizeJournal','CapacityEditPanel','BusyPanel')) {
        $hidden = $main.FindName($hiddenName)
        Assert-UiSmoke ($hidden.Visibility -eq [System.Windows.Visibility]::Collapsed) ("{0} 默认应隐藏（Collapsed）" -f $hiddenName)
    }
    Assert-UiSmoke ($main.FindName('EmptyStatePanel').Visibility -eq [System.Windows.Visibility]::Visible) 'EmptyStatePanel 默认应可见'
    Assert-UiSmoke ($main.FindName('TaskItems').Visibility -eq [System.Windows.Visibility]::Collapsed) 'TaskItems 默认应隐藏'
    foreach ($pageName in @('WizardPageTarget')) {
        Assert-UiSmoke ($wizard.FindName($pageName).Visibility -eq [System.Windows.Visibility]::Visible) ("{0} 默认应可见" -f $pageName)
    }
    foreach ($pageName in @('WizardPageCache','WizardPageConfirm','WizardPageProgress')) {
        Assert-UiSmoke ($wizard.FindName($pageName).Visibility -eq [System.Windows.Visibility]::Collapsed) ("{0} 默认应隐藏" -f $pageName)
    }
    foreach ($panelName in @('PnlOptionMonitor','PnlOptionLogs','PnlOptionAbout')) {
        Assert-UiSmoke ($options.FindName($panelName).Visibility -eq [System.Windows.Visibility]::Collapsed) ("{0} 默认应隐藏" -f $panelName)
    }
    Assert-UiSmoke ($options.FindName('PnlOptionGeneral').Visibility -eq [System.Windows.Visibility]::Visible) 'PnlOptionGeneral 默认应可见'
    Assert-UiSmoke ($wizard.FindName('ChkWipeConsent').IsChecked -eq $false) 'ChkWipeConsent 默认不应勾选'

    # 固定监控语义，防止再次把吞吐瞬时值标成命中率或把 120 秒时间窗换成分钟选项（审查 I-02）。
    $kpiLabelExpectations = @(
        [pscustomobject]@{ Value = 'TxtHitRate'; Label = '缓存命中率' },
        [pscustomobject]@{ Value = 'TxtReadHits'; Label = '读取命中' },
        [pscustomobject]@{ Value = 'TxtL2ReadRate'; Label = 'L2 读取（瞬时）' },
        [pscustomobject]@{ Value = 'TxtL2WriteRate'; Label = 'L2 写入（瞬时）' },
        [pscustomobject]@{ Value = 'TxtCacheUsage'; Label = '缓存占用（%）' },
        [pscustomobject]@{ Value = 'TxtCacheCapacity'; Label = '缓存容量' }
    )
    foreach ($expectation in $kpiLabelExpectations) {
        $kpiLabel = Find-UiKpiLabel -KpiGrid $kpiGrid -ValueName $expectation.Value
        Assert-UiSmoke ($kpiLabel.Text -ceq $expectation.Label) ("KPI 标签语义错误：{0} 应为「{1}」，实际「{2}」" -f $expectation.Value, $expectation.Label, $kpiLabel.Text)
    }
    foreach ($throughputMetric in @(
        [pscustomobject]@{ Name = 'TxtL2ReadRate'; Direction = '读取' },
        [pscustomobject]@{ Name = 'TxtL2WriteRate'; Direction = '写入' }
    )) {
        $metricControl = $main.FindName($throughputMetric.Name)
        Assert-UiSmoke ($metricControl -is [System.Windows.Controls.TextBlock]) ("吞吐量 KPI 必须是 TextBlock：" + $throughputMetric.Name)
        $metricTip = [string]$metricControl.ToolTip
        Assert-UiSmoke ($metricTip -match 'MiB/s') ("{0} 的 ToolTip 必须明确主值单位 MiB/s，实际：{1}" -f $throughputMetric.Name, $metricTip)
        Assert-UiSmoke ($metricTip -match '瞬时') ("{0} 的 ToolTip 必须说明这是瞬时吞吐，而不是命中率" -f $throughputMetric.Name)
        $metricHelp = [System.Windows.Automation.AutomationProperties]::GetHelpText($metricControl)
        Assert-UiSmoke ([string]$metricHelp -match 'MiB/s') ("{0} 的 AutomationProperties.HelpText 必须包含 MiB/s" -f $throughputMetric.Name)
        Assert-UiSmoke ([string]$metricControl.Text -match 'MiB/s') ("{0} 的初始主值应显式带 MiB/s 单位，实际「{1}」" -f $throughputMetric.Name, $metricControl.Text)
    }
    $timeWindowCombo = $main.FindName('CmbTimeWindow')
    Assert-UiSmoke ($timeWindowCombo -is [System.Windows.Controls.ComboBox]) 'CmbTimeWindow 必须是 ComboBox'
    Assert-UiSmoke ($timeWindowCombo.Items.Count -eq 3) 'CmbTimeWindow 必须恰有三项：60/120/300 秒'
    $expectedWindowSeconds = @(60, 120, 300)
    $expectedWindowTexts = @('60 秒', '120 秒（默认）', '300 秒')
    for ($i = 0; $i -lt 3; $i++) {
        $windowItem = $timeWindowCombo.Items[$i]
        Assert-UiSmoke ($windowItem -is [System.Windows.Controls.ComboBoxItem]) ("CmbTimeWindow 第 {0} 项必须是 ComboBoxItem" -f ($i + 1))
        Assert-UiSmoke ([string]$windowItem.Content -ceq $expectedWindowTexts[$i]) ("CmbTimeWindow 第 {0} 项文本应为「{1}」，实际「{2}」" -f ($i + 1), $expectedWindowTexts[$i], $windowItem.Content)
        $seconds = $expectedWindowSeconds[$i]
        Assert-UiSmoke ([string]$windowItem.ToolTip -match ("最近\s*{0}\s*秒" -f $seconds)) ("时间窗 {0} 秒的 ToolTip 语义错误：{1}" -f $seconds, $windowItem.ToolTip)
        Assert-UiSmoke ([string][System.Windows.Automation.AutomationProperties]::GetName($windowItem) -match ("{0}\s*秒" -f $seconds)) ("时间窗 {0} 秒的 AutomationProperties.Name 语义错误" -f $seconds)
    }
    Assert-UiSmoke ($timeWindowCombo.SelectedIndex -eq 1) ("CmbTimeWindow 默认应选择 120 秒（索引 1），实际 {0}" -f $timeWindowCombo.SelectedIndex)
    Assert-UiSmoke ([string]$timeWindowCombo.SelectedItem.Content -ceq '120 秒（默认）') 'CmbTimeWindow 默认可见文本不是 120 秒'
    $defaultUiSettings = Get-BcDefaultUiSettings
    Assert-UiSmoke ([int]$defaultUiSettings.ChartWindowSeconds -eq $expectedWindowSeconds[$timeWindowCombo.SelectedIndex]) 'CmbTimeWindow 默认选项必须与冻结 ui-model 的 ChartWindowSeconds=120 一致'

    # WPF 的 Width/MinWidth 是外窗尺寸；布局必须按 Win32 非客户区扣减后的真实客户区验收（审查 I-01）。
    $normalClient = Get-UiClientDipForOuter -OuterWidth 1200 -OuterHeight 760
    $minClient = Get-UiClientDipForOuter -OuterWidth 1024 -OuterHeight 680
    Assert-UiSmoke ($normalClient.Width -lt 1200.0 -and $normalClient.Height -lt 760.0) '计算默认窗口非客户区失败'
    Assert-UiSmoke ($minClient.Width -lt 1024.0 -and $minClient.Height -lt 680.0) '计算最小窗口非客户区失败'
    Write-Host ("UI smoke geometry: DPI={0}, nonclient={1}x{2}px; outer 1200x760 -> client {3:N2}x{4:N2} DIP; outer 1024x680 -> client {5:N2}x{6:N2} DIP" -f $normalClient.Dpi, $normalClient.NonClientWidth, $normalClient.NonClientHeight, $normalClient.Width, $normalClient.Height, $minClient.Width, $minClient.Height)

    $content = Invoke-UiLayout -Window $main -Width $normalClient.Width -Height $normalClient.Height
    Assert-UiSmoke ([math]::Abs($content.ActualWidth - $normalClient.Width) -lt 0.5 -and [math]::Abs($content.ActualHeight - $normalClient.Height) -lt 0.5) ("主窗默认外窗客户区布局尺寸不符：期望 {0:N2}×{1:N2}，实际 {2:N2}×{3:N2}" -f $normalClient.Width, $normalClient.Height, $content.ActualWidth, $content.ActualHeight)
    foreach ($name in @('BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnRefresh','BtnOptions','BtnLogs','BtnAbout')) {
        [void](Assert-UiInside -Element $main.FindName($name) -Ancestor $rootGrid -Label ("默认窗口工具条按钮 " + $name))
    }
    $configCard = $main.FindName('ConfigCard')
    $statsCard = $main.FindName('StatsCard')
    $memoryCard = $main.FindName('MemoryCard')
    [void](Assert-UiInside -Element $configCard -Ancestor $rootGrid -Label '默认窗口 ConfigCard')
    [void](Assert-UiInside -Element $statsCard -Ancestor $rootGrid -Label '默认窗口 StatsCard')
    [void](Assert-UiInside -Element $memoryCard -Ancestor $rootGrid -Label '默认窗口 MemoryCard')
    $normalConfigBounds = Get-UiBounds -Element $configCard -Ancestor $rootGrid
    $normalStatsBounds = Get-UiBounds -Element $statsCard -Ancestor $rootGrid
    $normalMemoryBounds = Get-UiBounds -Element $memoryCard -Ancestor $rootGrid
    Assert-UiSmoke ($normalConfigBounds.Height -ge 246.0 -and $normalConfigBounds.Height -le 258.0) ("默认窗口配置卡应维持约 250 DIP，实际 {0:N1}" -f $normalConfigBounds.Height)
    Assert-UiSmoke ($normalMemoryBounds.Height -ge 100.0 -and $normalMemoryBounds.Height -le 112.0) ("默认窗口内存卡应维持约 110 DIP，实际 {0:N1}" -f $normalMemoryBounds.Height)
    Assert-UiSmoke ($normalStatsBounds.Height -ge 240.0) ("默认窗口统计卡高度过低：{0:N1}" -f $normalStatsBounds.Height)

    $chartHit = $main.FindName('CanvasHitChart')
    $chartThroughput = $main.FindName('CanvasThroughputChart')
    $chartsGrid = $main.FindName('ChartsGrid')
    $hitParent = [System.Windows.Media.VisualTreeHelper]::GetParent($chartHit)
    $throughputParent = [System.Windows.Media.VisualTreeHelper]::GetParent($chartThroughput)
    Assert-UiSmoke ($hitParent -is [System.Windows.Controls.Border]) 'CanvasHitChart 的直接可视父级必须是 Border'
    Assert-UiSmoke ($throughputParent -is [System.Windows.Controls.Border]) 'CanvasThroughputChart 的直接可视父级必须是 Border'
    Assert-UiSmoke (-not [object]::ReferenceEquals($hitParent, $throughputParent)) '两张图表必须各自位于独立的父 Border 中'
    $statsInnerGrid = [System.Windows.Media.VisualTreeHelper]::GetParent($chartsGrid)
    Assert-UiSmoke ($statsInnerGrid -is [System.Windows.Controls.Grid]) 'ChartsGrid 的直接可视父级必须是 StatsCard 内部 Grid'
    [void](Assert-UiInside -Element $statsInnerGrid -Ancestor $statsCard -Label 'StatsCard 内部 Grid' -Tolerance 1.0)
    [void](Assert-UiInside -Element $chartsGrid -Ancestor $statsInnerGrid -Label 'ChartsGrid 位于 StatsCard 内部 Grid' -Tolerance 1.0)
    [void](Assert-UiInside -Element $chartsGrid -Ancestor $statsCard -Label 'ChartsGrid 位于 StatsCard 内容区' -Tolerance 1.0)
    foreach ($chartSpec in @(
        [pscustomobject]@{ Name = 'CanvasHitChart'; Canvas = $chartHit; Parent = $hitParent; Label = '命中率图' },
        [pscustomobject]@{ Name = 'CanvasThroughputChart'; Canvas = $chartThroughput; Parent = $throughputParent; Label = '吞吐量图' }
    )) {
        [void](Assert-UiInside -Element $chartSpec.Canvas -Ancestor $chartSpec.Parent -Label ("{0} Canvas 位于直接父 Border" -f $chartSpec.Label) -Tolerance 1.0)
        [void](Assert-UiInside -Element $chartSpec.Parent -Ancestor $chartsGrid -Label ("{0} 父 Border 位于 ChartsGrid 内" -f $chartSpec.Label) -Tolerance 1.0)
        [void](Assert-UiInside -Element $chartSpec.Canvas -Ancestor $chartsGrid -Label ("{0} Canvas 位于 ChartsGrid 内" -f $chartSpec.Label) -Tolerance 1.0)
    }
    $normalHitBounds = Get-UiBounds -Element $chartHit -Ancestor $statsCard
    $normalThroughputBounds = Get-UiBounds -Element $chartThroughput -Ancestor $statsCard
    Assert-UiSmoke ($normalHitBounds.Height -ge 110.0 -and $normalThroughputBounds.Height -ge 110.0) ("默认窗口绘图高度不足：hit={0:N1}, throughput={1:N1}" -f $normalHitBounds.Height, $normalThroughputBounds.Height)

    # 真实最小外窗（本机 96 DPI 为 1008×641 客户区）必须显示两张可用图表且不越出任何父容器。
    $content = Invoke-UiLayout -Window $main -Width $minClient.Width -Height $minClient.Height
    Assert-UiSmoke ([math]::Abs($content.ActualWidth - $minClient.Width) -lt 0.5 -and [math]::Abs($content.ActualHeight - $minClient.Height) -lt 0.5) ("主窗真实最小客户区布局尺寸不符：期望 {0:N2}×{1:N2}，实际 {2:N2}×{3:N2}" -f $minClient.Width, $minClient.Height, $content.ActualWidth, $content.ActualHeight)
    foreach ($name in @('BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnRefresh','BtnOptions','BtnLogs','BtnAbout')) {
        [void](Assert-UiInside -Element $main.FindName($name) -Ancestor $rootGrid -Label ("真实最小窗口工具条按钮 " + $name) -Tolerance 1.0)
    }
    [void](Assert-UiInside -Element $configCard -Ancestor $rootGrid -Label '真实最小窗口 ConfigCard')
    [void](Assert-UiInside -Element $statsCard -Ancestor $rootGrid -Label '真实最小窗口 StatsCard')
    [void](Assert-UiInside -Element $memoryCard -Ancestor $rootGrid -Label '真实最小窗口 MemoryCard')
    [void](Assert-UiInside -Element $statsInnerGrid -Ancestor $statsCard -Label '真实最小窗口 StatsCard 内部 Grid' -Tolerance 1.0)
    [void](Assert-UiInside -Element $chartsGrid -Ancestor $statsInnerGrid -Label '真实最小窗口 ChartsGrid 位于 StatsCard 内部 Grid' -Tolerance 1.0)
    [void](Assert-UiInside -Element $chartsGrid -Ancestor $statsCard -Label '真实最小窗口 ChartsGrid 位于 StatsCard 内容区' -Tolerance 1.0)
    foreach ($chartSpec in @(
        [pscustomobject]@{ Name = 'CanvasHitChart'; Canvas = $chartHit; Parent = $hitParent; Label = '真实最小窗口命中率图' },
        [pscustomobject]@{ Name = 'CanvasThroughputChart'; Canvas = $chartThroughput; Parent = $throughputParent; Label = '真实最小窗口吞吐量图' }
    )) {
        [void](Assert-UiInside -Element $chartSpec.Canvas -Ancestor $chartSpec.Parent -Label ("{0} Canvas 位于直接父 Border" -f $chartSpec.Label) -Tolerance 1.0)
        [void](Assert-UiInside -Element $chartSpec.Parent -Ancestor $chartsGrid -Label ("{0} 父 Border 位于 ChartsGrid 内" -f $chartSpec.Label) -Tolerance 1.0)
        [void](Assert-UiInside -Element $chartSpec.Canvas -Ancestor $chartsGrid -Label ("{0} Canvas 位于 ChartsGrid 内" -f $chartSpec.Label) -Tolerance 1.0)
    }
    $minConfigBounds = Get-UiBounds -Element $configCard -Ancestor $rootGrid
    $minStatsBounds = Get-UiBounds -Element $statsCard -Ancestor $rootGrid
    $minMemoryBounds = Get-UiBounds -Element $memoryCard -Ancestor $rootGrid
    $chartsBoundsInStats = Get-UiBounds -Element $chartsGrid -Ancestor $statsCard
    $hitBounds = Get-UiBounds -Element $chartHit -Ancestor $statsCard
    $thrBounds = Get-UiBounds -Element $chartThroughput -Ancestor $statsCard
    $hitParentBoundsInRoot = Get-UiBounds -Element $hitParent -Ancestor $rootGrid
    $throughputParentBoundsInRoot = Get-UiBounds -Element $throughputParent -Ancestor $rootGrid
    Write-Host ("UI smoke min layout: ChartsGrid top={0:N1} bottom={1:N1} height={2:N1}; CanvasHitChart({3:N1}×{4:N1}) [top={5:N1}, bottom={6:N1}]; CanvasThroughputChart({7:N1}×{8:N1}) [top={9:N1}, bottom={10:N1}]; hitParentBorder root top={11:N1} bottom={12:N1}; StatsCard top={13:N1} bottom={14:N1}; MemoryCard top={15:N1} bottom={16:N1}; ConfigCard height={17:N1}" -f $chartsBoundsInStats.Top, $chartsBoundsInStats.Bottom, $chartsBoundsInStats.Height, $hitBounds.Width, $hitBounds.Height, $hitBounds.Top, $hitBounds.Bottom, $thrBounds.Width, $thrBounds.Height, $thrBounds.Top, $thrBounds.Bottom, $hitParentBoundsInRoot.Top, $hitParentBoundsInRoot.Bottom, $minStatsBounds.Top, $minStatsBounds.Bottom, $minMemoryBounds.Top, $minMemoryBounds.Bottom, $minConfigBounds.Height)

    Assert-UiSmoke ($minConfigBounds.Height -ge 230.0 -and $minConfigBounds.Height -le 250.0) ("真实最小窗口配置卡高度异常：{0:N1}" -f $minConfigBounds.Height)
    Assert-UiSmoke ($minConfigBounds.Height -lt ($normalConfigBounds.Height - 1.0)) ("真实最小窗口应压缩配置卡：normal={0:N1} min={1:N1}" -f $normalConfigBounds.Height, $minConfigBounds.Height)
    Assert-UiSmoke ($minMemoryBounds.Height -ge 70.0 -and $minMemoryBounds.Height -le 90.0) ("真实最小窗口内存卡应压缩但保持可读：{0:N1}" -f $minMemoryBounds.Height)
    Assert-UiSmoke ($minMemoryBounds.Height -lt ($normalMemoryBounds.Height - 10.0)) ("真实最小窗口应压缩内存卡：normal={0:N1} min={1:N1}" -f $normalMemoryBounds.Height, $minMemoryBounds.Height)
    Assert-UiSmoke ($minStatsBounds.Height -ge 200.0) ("真实最小窗口统计卡高度异常：{0:N1}" -f $minStatsBounds.Height)
    Assert-UiSmoke ($minStatsBounds.Height -lt $normalStatsBounds.Height) ("真实最小窗口应把高度让给统计/图表而非压缩过甚：normal={0:N1} min={1:N1}" -f $normalStatsBounds.Height, $minStatsBounds.Height)
    Assert-UiSmoke ($minStatsBounds.Top -ge ($minConfigBounds.Bottom - 0.5)) ("真实最小窗口配置卡与统计卡重叠：config bottom={0:N1} stats top={1:N1}" -f $minConfigBounds.Bottom, $minStatsBounds.Top)
    Assert-UiSmoke ($minMemoryBounds.Top -ge ($minStatsBounds.Bottom - 0.5)) ("真实最小窗口统计卡与内存卡重叠：stats bottom={0:N1} memory top={1:N1}" -f $minStatsBounds.Bottom, $minMemoryBounds.Top)
    Assert-UiSmoke ($minMemoryBounds.Bottom -le ($minClient.Height + 1.0)) ("真实最小窗口内存卡超出客户区：memory bottom={0:N1} client height={1:N1}" -f $minMemoryBounds.Bottom, $minClient.Height)
    Assert-UiSmoke ($chartsBoundsInStats.Height -ge 100.0) ("真实最小窗口 ChartsGrid 高度不足：{0:N1}" -f $chartsBoundsInStats.Height)
    Assert-UiSmoke ($hitBounds.Width -ge 180.0 -and $thrBounds.Width -ge 180.0) ("真实最小窗口图表可用宽度不足：hit={0:N1} throughput={1:N1}" -f $hitBounds.Width, $thrBounds.Width)
    Assert-UiSmoke ($hitBounds.Height -ge 80.0 -and $thrBounds.Height -ge 80.0) ("真实最小窗口图表可用高度不足（至少 80 DIP）：hit={0:N1} throughput={1:N1}" -f $hitBounds.Height, $thrBounds.Height)
    Assert-UiSmoke ($hitBounds.Height -lt ($normalHitBounds.Height - 20.0)) ("真实最小外窗绘图高度应随窗口收缩：normal={0:N1} min={1:N1}" -f $normalHitBounds.Height, $hitBounds.Height)
    Assert-UiSmoke ([math]::Abs($hitBounds.Width - $thrBounds.Width) -le 1.5 -and [math]::Abs($hitBounds.Height - $thrBounds.Height) -le 1.5) ("两张图表绘图区应等大：hit={0:N1}×{1:N1} throughput={2:N1}×{3:N1}" -f $hitBounds.Width, $hitBounds.Height, $thrBounds.Width, $thrBounds.Height)
    Assert-UiSmoke ($hitBounds.Right -le ($thrBounds.Left + 1.0)) ("真实最小窗口图表发生重叠：hit right={0:N1} throughput left={1:N1}" -f $hitBounds.Right, $thrBounds.Left)
    Assert-UiSmoke ($hitBounds.Top -ge ($chartsBoundsInStats.Top - 1.0) -and $hitBounds.Bottom -le ($chartsBoundsInStats.Bottom + 1.0)) ("CanvasHitChart 越出 ChartsGrid 纵向范围：canvas={0:N1}..{1:N1} grid={2:N1}..{3:N1}" -f $hitBounds.Top, $hitBounds.Bottom, $chartsBoundsInStats.Top, $chartsBoundsInStats.Bottom)
    Assert-UiSmoke ($hitParentBoundsInRoot.Bottom -le ($minStatsBounds.Top + $chartsBoundsInStats.Bottom + 1.0)) ("CanvasHitChart 直接父 Border 越出 ChartsGrid：parent bottom={0:N1} charts bottom(root)={1:N1}" -f $hitParentBoundsInRoot.Bottom, ($minStatsBounds.Top + $chartsBoundsInStats.Bottom))

    foreach ($name in @('CmbTimeWindow','BtnResetStats')) {
        [void](Assert-UiInside -Element $main.FindName($name) -Ancestor $statsCard -Label ("真实最小窗口统计卡控件 " + $name) -Tolerance 2.0)
    }
    foreach ($name in @('TxtMemory','TxtIndexEstimate','TxtDriverVersion','TxtTestSigning','BtnOpenCacheFolder')) {
        [void](Assert-UiInside -Element $main.FindName($name) -Ancestor $memoryCard -Label ("真实最小窗口内存卡控件 " + $name) -Tolerance 1.5)
    }
    foreach ($name in @('TxtAdminStatus','TxtLastRefresh','TxtTaskSummary','BtnOpenLogs')) {
        [void](Assert-UiInside -Element $main.FindName($name) -Ancestor $rootGrid -Label ("真实最小窗口状态栏控件 " + $name))
    }

    # C-1: 容量编辑态的最小窗口布局必须在 Task 5 通过真实按钮打开面板后验证（不得直接设 Visibility）。
    Assert-UiSmoke ($main.FindName('CapacityEditPanel').Visibility -eq [System.Windows.Visibility]::Collapsed) '初始容量编辑面板必须保持 Collapsed'

    [void](Invoke-UiLayout -Window $wizard -Width 780 -Height 620)
    [void](Invoke-UiLayout -Window $options -Width 640 -Height 520)
    # ---------------- Task 3: 自绘图表（WPF Canvas，独立画布） ----------------
    foreach ($modName in @('ui-charts.ps1','ui-sampler.ps1')) {
        Assert-UiSmoke (Test-Path -LiteralPath (Join-Path $root ('product\app\lib\' + $modName))) ("缺少 Task 3 模块：" + $modName)
    }
    Assert-UiSmoke ($null -ne (Get-Command Update-BcHitChart -ErrorAction SilentlyContinue)) 'Update-BcHitChart 未加载'
    Assert-UiSmoke ($null -ne (Get-Command Update-BcThroughputChart -ErrorAction SilentlyContinue)) 'Update-BcThroughputChart 未加载'

    $hitCanvas = New-Object System.Windows.Controls.Canvas
    $hitCanvas.Width = 400.0
    $hitCanvas.Height = 200.0
    Update-BcHitChart -Canvas $hitCanvas -Points @($null, 50.0, 75.0, 100.0) -WindowSeconds 60 -YMax 100.0
    $hitLines = @($hitCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Line] })
    $hitPolys = @($hitCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    $hitTexts = @($hitCanvas.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    Assert-UiSmoke ($hitLines.Count -ge 5) ("命中率图网格线不足：{0}" -f $hitLines.Count)
    Assert-UiSmoke ($hitPolys.Count -eq 1) ("命中率图应生成 1 段折线：{0}" -f $hitPolys.Count)
    Assert-UiSmoke ($hitPolys[0].Stroke -is [System.Windows.Media.SolidColorBrush] -and $hitPolys[0].Stroke.Color.ToString() -eq '#FF2563EB') ("命中率折线应优先使用 BrushAccent：#" + $hitPolys[0].Stroke.Color)
    Assert-UiSmoke ($hitPolys[0].Points.Count -eq 3) ("命中率折线应跳过前导空点并包含 3 个有效点：{0}" -f $hitPolys[0].Points.Count)
    $gridLines = @($hitLines | Where-Object { $_.Stroke -is [System.Windows.Media.SolidColorBrush] -and $_.Stroke.Color.ToString() -eq '#FFE2E8F0' })
    Assert-UiSmoke ($gridLines.Count -ge 5) ("命中率图网格应使用 BrushChartGrid 资源：{0}" -f $gridLines.Count)
    Assert-UiSmoke (@($hitTexts | Where-Object { $_.Text -eq '100' }).Count -ge 1 -and @($hitTexts | Where-Object { $_.Text -eq '0' }).Count -ge 1) '命中率图缺少 0/100 纵轴刻度'
    Assert-UiSmoke (@($hitTexts | Where-Object { $_.Text -eq '75' }).Count -ge 1 -and @($hitTexts | Where-Object { $_.Text -eq '25' }).Count -ge 1) '命中率图缺少 25/75 纵轴刻度'
    $hp = $hitPolys[0].Points
    Assert-UiSmoke ($hp[0].Y -gt $hp[1].Y -and $hp[1].Y -gt $hp[2].Y) '命中率折线应随数值升高而向上'
    Assert-UiSmoke ([Math]::Abs(($hp[2].X - $hp[1].X) - ($hp[1].X - $hp[0].X)) -lt 0.01) '命中率折线相邻采样点 X 间距应一致'
    Assert-UiSmoke ($hp[2].X -gt 350.0 -and $hp[2].X -le 390.5) ("最新命中率点应贴近右边界：{0:N1}" -f $hp[2].X)
    Assert-UiSmoke ($hitCanvas.SnapsToDevicePixels -eq $true) '命中率画布应启用 SnapsToDevicePixels'

    Update-BcHitChart -Canvas $hitCanvas -Points @(10.0, $null, 30.0, 40.0, $null) -WindowSeconds 60 -YMax 100.0
    $gapPolys = @($hitCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    $gapEllipses = @($hitCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Ellipse] })
    $gapPointCount = 0
    if ($gapPolys.Count -gt 0) { $gapPointCount = $gapPolys[0].Points.Count }
    Assert-UiSmoke ($gapPolys.Count -eq 1 -and $gapPointCount -eq 2) ("Gap 断线错误：polys={0} pts={1}" -f $gapPolys.Count, $gapPointCount)
    Assert-UiSmoke ($gapEllipses.Count -eq 1) ("孤立单点应绘制为 1 个标记：{0}" -f $gapEllipses.Count)

    $emptyHit = New-Object System.Windows.Controls.Canvas
    $emptyHit.Width = 320.0
    $emptyHit.Height = 160.0
    Update-BcHitChart -Canvas $emptyHit -Points @() -WindowSeconds 60 -YMax 100.0
    $emptyHitTexts = @($emptyHit.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    $emptyHitPolys = @($emptyHit.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    Assert-UiSmoke ($emptyHitTexts.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($emptyHitTexts[0].Text)) '空命中率数据应显示占位文字'
    Assert-UiSmoke ($emptyHitPolys.Count -eq 0) '空命中率数据不应绘制折线'
    Update-BcHitChart -Canvas $emptyHit -Points @($null, [double]::NaN, [double]::PositiveInfinity) -WindowSeconds 60 -YMax 100.0
    $nanHitTexts = @($emptyHit.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    $nanHitPolys = @($emptyHit.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    Assert-UiSmoke ($nanHitTexts.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($nanHitTexts[0].Text)) '全空/NaN 命中率数据应显示占位文字'
    Assert-UiSmoke ($nanHitPolys.Count -eq 0) '全空/NaN 命中率数据不应绘制折线'

    $badCanvas = New-Object System.Windows.Controls.Canvas
    $badCanvas.Width = 0.0
    $badCanvas.Height = 200.0
    Update-BcHitChart -Canvas $badCanvas -Points @(50.0) -WindowSeconds 60 -YMax 100.0
    Update-BcThroughputChart -Canvas $badCanvas -ReadPoints @(1.0) -WritePoints @(0.5) -WindowSeconds 60
    Assert-UiSmoke ($badCanvas.Children.Count -eq 0) 'Width=0 的画布应安全返回且不绘制'
    $badCanvas.Width = [double]::NaN
    $badCanvas.Height = [double]::NaN
    Update-BcHitChart -Canvas $badCanvas -Points @(50.0) -WindowSeconds 60 -YMax 100.0
    Update-BcThroughputChart -Canvas $badCanvas -ReadPoints @(1.0) -WritePoints @(0.5) -WindowSeconds 60
    Assert-UiSmoke ($badCanvas.Children.Count -eq 0) 'NaN 尺寸的画布应安全返回'
    $badCanvas.Width = 39.0
    $badCanvas.Height = 200.0
    Update-BcHitChart -Canvas $badCanvas -Points @(50.0) -WindowSeconds 60 -YMax 100.0
    Update-BcThroughputChart -Canvas $badCanvas -ReadPoints @(1.0) -WritePoints @(0.5) -WindowSeconds 60
    Assert-UiSmoke ($badCanvas.Children.Count -eq 0) '宽度 <40 的画布应安全返回'
    Update-BcHitChart -Canvas $null -Points @(50.0) -WindowSeconds 60 -YMax 100.0
    Update-BcThroughputChart -Canvas $null -ReadPoints @(1.0) -WritePoints @(0.5) -WindowSeconds 60

    $thrCanvas = New-Object System.Windows.Controls.Canvas
    $thrCanvas.Width = 420.0
    $thrCanvas.Height = 200.0
    Update-BcThroughputChart -Canvas $thrCanvas -ReadPoints @(0.5, 1.5, 3.0, 4.2) -WritePoints @(0.2, $null, 0.8, 1.0) -WindowSeconds 60 -YMax 0
    $thrPolys = @($thrCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    $thrLines = @($thrCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Line] })
    $thrTexts = @($thrCanvas.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    $readPolys = @($thrPolys | Where-Object { $_.Stroke -is [System.Windows.Media.SolidColorBrush] -and $_.Stroke.Color.ToString() -eq '#FF2563EB' })
    $writePolys = @($thrPolys | Where-Object { $_.Stroke -is [System.Windows.Media.SolidColorBrush] -and $_.Stroke.Color.ToString() -eq '#FF15803D' })
    $thrEllipses = @($thrCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Ellipse] })
    Assert-UiSmoke ($readPolys.Count -eq 1 -and $readPolys[0].Points.Count -eq 4) ("读取吞吐折线错误：count={0}" -f $readPolys.Count)
    Assert-UiSmoke ($writePolys.Count -eq 1 -and $writePolys[0].Points.Count -eq 2) ("写入吞吐折线应因 Gap 断线为 1 段 2 点：count={0}" -f $writePolys.Count)
    Assert-UiSmoke ($thrEllipses.Count -eq 1) ("写入首点后接 Gap，应绘制 1 个孤立点标记：{0}" -f $thrEllipses.Count)
    Assert-UiSmoke ($thrLines.Count -ge 6) ("吞吐图网格线不足：{0}" -f $thrLines.Count)
    Assert-UiSmoke (@($thrTexts | Where-Object { $_.Text -eq '读取' }).Count -ge 1 -and @($thrTexts | Where-Object { $_.Text -eq '写入' }).Count -ge 1) '吞吐图缺少读取/写入图例文本'
    Assert-UiSmoke (@($thrTexts | Where-Object { $_.Text -eq '5' }).Count -ge 1 -and @($thrTexts | Where-Object { $_.Text -eq '0' }).Count -ge 1) '吞吐图自动 Y 轴刻度应包含 0 与 5（4.2 → nice max 5）'
    Assert-UiSmoke (@($thrTexts | Where-Object { $_.Text -eq '1' }).Count -ge 1 -and @($thrTexts | Where-Object { $_.Text -eq '4' }).Count -ge 1) '吞吐图自动 Y 轴应包含 1..4 刻度'
    Assert-UiSmoke ($readPolys[0].Points[3].Y -lt $readPolys[0].Points[0].Y) '吞吐折线应随数值升高而向上'
    Assert-UiSmoke ($thrCanvas.SnapsToDevicePixels -eq $true) '吞吐画布应启用 SnapsToDevicePixels'

    Update-BcThroughputChart -Canvas $thrCanvas -ReadPoints @(2.0, 2.5) -WritePoints @() -WindowSeconds 60 -YMax 10.0
    $thrTexts2 = @($thrCanvas.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    $thrPolys2 = @($thrCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    Assert-UiSmoke (@($thrTexts2 | Where-Object { $_.Text -eq '10' }).Count -ge 1 -and @($thrTexts2 | Where-Object { $_.Text -eq '2' }).Count -ge 1) '显式 YMax=10 时应按 0..10 绘制刻度（步长 2）'
    Assert-UiSmoke ($thrPolys2.Count -eq 1) '仅读取序列时应只绘制 1 条折线'

    $actualCanvas = New-Object System.Windows.Controls.Canvas
    $actualCanvas.Measure([System.Windows.Size]::new(320.0, 160.0))
    $actualCanvas.Arrange([System.Windows.Rect]::new(0.0, 0.0, 320.0, 160.0))
    Assert-UiSmoke ([Math]::Abs($actualCanvas.ActualWidth - 320.0) -lt 0.5 -and [Math]::Abs($actualCanvas.ActualHeight - 160.0) -lt 0.5) ("独立 Canvas Arrange 后尺寸异常：{0}x{1}" -f $actualCanvas.ActualWidth, $actualCanvas.ActualHeight)
    Update-BcHitChart -Canvas $actualCanvas -Points @(10.0, 20.0, 30.0, 40.0, 50.0, 60.0) -WindowSeconds 2 -YMax 100.0
    $actualPolys = @($actualCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    Assert-UiSmoke ($actualPolys.Count -eq 1 -and $actualPolys[0].Points.Count -eq 3) ("命中率图应截断为最近 WindowSeconds+1=3 点：count={0}" -f $actualPolys.Count)
    Assert-UiSmoke ($actualPolys[0].Points[0].X -ge 28.0 -and $actualPolys[0].Points[2].X -le 320.0) '按 ActualWidth 绘制时点应位于画布内'

    # Task 3 修复 M1：已布局 Canvas 的 ActualWidth/ActualHeight 应优先于显式 Width/Height（显式仅作 fallback）
    $actualFirstCanvas = New-Object System.Windows.Controls.Canvas
    $actualFirstCanvas.Width = 500.0
    $actualFirstCanvas.Height = 200.0
    $actualFirstCanvas.MaxWidth = 320.0
    $actualFirstCanvas.MaxHeight = 160.0
    $actualFirstCanvas.Measure([System.Windows.Size]::new(320.0, 160.0))
    $actualFirstCanvas.Arrange([System.Windows.Rect]::new(0.0, 0.0, 320.0, 160.0))
    Assert-UiSmoke ([Math]::Abs($actualFirstCanvas.ActualWidth - 320.0) -lt 0.5 -and [Math]::Abs($actualFirstCanvas.ActualHeight - 160.0) -lt 0.5 -and [double]$actualFirstCanvas.Width -eq 500.0 -and [double]$actualFirstCanvas.Height -eq 200.0) ("Actual 优先布局夹具异常：actual={0}x{1} width={2} height={3}" -f $actualFirstCanvas.ActualWidth, $actualFirstCanvas.ActualHeight, $actualFirstCanvas.Width, $actualFirstCanvas.Height)
    Update-BcHitChart -Canvas $actualFirstCanvas -Points @(10.0, 50.0) -WindowSeconds 60 -YMax 100.0
    $actualFirstHitPolys = @($actualFirstCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    Assert-UiSmoke ($actualFirstHitPolys.Count -eq 1 -and $actualFirstHitPolys[0].Points.Count -eq 2) 'Actual 优先夹具命中折线数量错误'
    Assert-UiSmoke ($actualFirstHitPolys[0].Points[0].X -ge 28.0 -and $actualFirstHitPolys[0].Points[1].X -le 320.0 -and $actualFirstHitPolys[0].Points[0].Y -ge 0.0 -and $actualFirstHitPolys[0].Points[0].Y -le 160.0) ("命中率图应优先按 Actual 320×160 绘制而非显式 500×200：x={0}..{1}, y={2}" -f $actualFirstHitPolys[0].Points[0].X, $actualFirstHitPolys[0].Points[1].X, $actualFirstHitPolys[0].Points[0].Y)
    $actualFirstThrCanvas = New-Object System.Windows.Controls.Canvas
    $actualFirstThrCanvas.Width = 500.0
    $actualFirstThrCanvas.Height = 200.0
    $actualFirstThrCanvas.MaxWidth = 320.0
    $actualFirstThrCanvas.MaxHeight = 160.0
    $actualFirstThrCanvas.Measure([System.Windows.Size]::new(320.0, 160.0))
    $actualFirstThrCanvas.Arrange([System.Windows.Rect]::new(0.0, 0.0, 320.0, 160.0))
    Update-BcThroughputChart -Canvas $actualFirstThrCanvas -ReadPoints @(1.0, 5.0) -WritePoints @() -WindowSeconds 60 -YMax 0
    $actualFirstThrPolys = @($actualFirstThrCanvas.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    Assert-UiSmoke ($actualFirstThrPolys.Count -eq 1 -and $actualFirstThrPolys[0].Points.Count -eq 2) 'Actual 优先夹具吞吐折线数量错误'
    Assert-UiSmoke ($actualFirstThrPolys[0].Points[0].X -ge 28.0 -and $actualFirstThrPolys[0].Points[1].X -le 320.0 -and $actualFirstThrPolys[0].Points[0].Y -ge 0.0 -and $actualFirstThrPolys[0].Points[0].Y -le 160.0) ("吞吐图应优先按 Actual 320×160 绘制而非显式 500×200：x={0}..{1}, y={2}" -f $actualFirstThrPolys[0].Points[0].X, $actualFirstThrPolys[0].Points[1].X, $actualFirstThrPolys[0].Points[0].Y)

    $emptyThr = New-Object System.Windows.Controls.Canvas
    $emptyThr.Width = 320.0
    $emptyThr.Height = 160.0
    Update-BcThroughputChart -Canvas $emptyThr -ReadPoints @() -WritePoints @() -WindowSeconds 60 -YMax 0
    $emptyThrTexts = @($emptyThr.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    $emptyThrPolys = @($emptyThr.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    Assert-UiSmoke ($emptyThrTexts.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($emptyThrTexts[0].Text)) '空吞吐数据应显示占位文字'
    Assert-UiSmoke ($emptyThrPolys.Count -eq 0) '空吞吐数据不应绘制折线'
    Update-BcThroughputChart -Canvas $emptyThr -ReadPoints @($null, $null) -WritePoints @($null) -WindowSeconds 60 -YMax 0
    $nullThrTexts = @($emptyThr.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    Assert-UiSmoke ($nullThrTexts.Count -eq 1 -and -not [string]::IsNullOrWhiteSpace($nullThrTexts[0].Text)) '全空吞吐数据应显示占位文字'
    Update-BcThroughputChart -Canvas $emptyThr -ReadPoints @($null, 0.25, 0.5) -WritePoints @(0.1, 0.2) -WindowSeconds 60 -YMax 0
    $mixPolys = @($emptyThr.Children | Where-Object { $_ -is [System.Windows.Shapes.Polyline] })
    $mixTexts = @($emptyThr.Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] })
    Assert-UiSmoke ($mixPolys.Count -eq 2) ("不同长度双序列应各绘制一段：{0}" -f $mixPolys.Count)
    Assert-UiSmoke (@($mixTexts | Where-Object { $_.Text -eq '0.2' }).Count -ge 1 -and @($mixTexts | Where-Object { $_.Text -eq '1' }).Count -ge 1) '自动 YMax=1、步长 0.2 时应有 1 与 0.2 刻度'

    # ---------------- Task 3: 后台监视器（fake LibDir，无真实驱动/服务/IOCTL/WMI） ----------------
    $fakeLib = Join-Path $tempDir 'fake-lib'
    [void](New-Item -ItemType Directory -Path $fakeLib -Force)
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    [IO.File]::WriteAllText((Join-Path $fakeLib 'common.ps1'), "# fake common`n", $utf8Bom)
    [IO.File]::WriteAllText((Join-Path $fakeLib 'disks.ps1'), "# fake disks`n", $utf8Bom)
    [IO.File]::WriteAllText((Join-Path $fakeLib 'resize.ps1'), "# fake resize`n", $utf8Bom)
    $fakeDriver = @'
function Find-BcReadyL2Volume {
    return [pscustomobject]@{ VolumeId = 3; TotalBytes = [uint64]536870912; UsedBytes = [uint64]268435456; TotalBlocks = [uint32]131072; BlockSize = [uint32]4096; Ready = [uint32]1 }
}
function Get-BcL2State {
    param([int]$VolumeId = 0)
    return [pscustomobject]@{ VolumeId = $VolumeId; TotalBytes = [uint64]536870912; UsedBytes = [uint64]268435456; TotalBlocks = [uint32]131072; BlockSize = [uint32]4096; Ready = [uint32]1 }
}
function Get-BcVolumeStats {
    param([int]$VolumeId = 0)
    return [pscustomobject]@{ VolumeId = $VolumeId; ReadCount = [uint64]100; ReadHitCount = [uint64]80; ReadMissCount = [uint64]20; ReadBytes = [uint64]409600; ReadHitBytes = [uint64]327680; WriteCount = [uint64]0; WriteBytes = [uint64]0; FlushCount = [uint64]0; InvalidatedBlocks = [uint64]0; L2Errors = [uint64]0; BypassCount = [uint64]0; L2ReadCount = [uint64]10; L2WriteCount = [uint64]5; L2PopulateCount = [uint64]5 }
}
'@
    [IO.File]::WriteAllText((Join-Path $fakeLib 'driverctl.ps1'), $fakeDriver, $utf8Bom)
    $fakeUiState = @'
function Get-BcUiSnapshot { return [pscustomobject]@{ Key = 'running'; Title = 'fake'; Admin = $true } }
'@
    [IO.File]::WriteAllText((Join-Path $fakeLib 'ui-state.ps1'), $fakeUiState, $utf8Bom)
    $monitor = $null
    try {
        $monitor = Start-BcUiMonitor -LibDir $fakeLib -IntervalMs 200 -SnapshotTicks 0
        Assert-UiSmoke ($null -ne $monitor) 'Start-BcUiMonitor 返回空值'
        Assert-UiSmoke ($null -ne $monitor.Sync) '监视器 Sync 为空'
        foreach ($syncKey in @('Stop','LatestSample','LatestSnapshot','SampleTime','SnapshotTime','LastError','LastErrorTime','RefreshRequested')) {
            Assert-UiSmoke ($monitor.Sync.ContainsKey($syncKey)) ("监视器 Sync 缺少键：" + $syncKey)
        }
        $monWait = [System.Diagnostics.Stopwatch]::StartNew()
        while ($monWait.ElapsedMilliseconds -lt 4000 -and ($null -eq $monitor.Sync.LatestSample -or $null -eq $monitor.Sync.LatestSnapshot)) {
            Start-Sleep -Milliseconds 40
        }
        Assert-UiSmoke ($null -ne $monitor.Sync.LatestSample) ("后台监视器未在 4 秒内产出采样；LastError=" + [string]$monitor.Sync.LastError)
        Assert-UiSmoke ($null -ne $monitor.Sync.LatestSnapshot) ("后台监视器未在 4 秒内产出快照；LastError=" + [string]$monitor.Sync.LastError)
        $latest = Get-BcSampleFromMonitor -Sync $monitor.Sync
        Assert-UiSmoke ($null -ne $latest -and $latest.Ready -eq $true -and $latest.VolumeId -eq 3) 'Get-BcSampleFromMonitor 返回了无效样本'
        Assert-UiSmoke ($latest.ReadCount -eq [uint64]100 -and $latest.L2ReadCount -eq [uint64]10) '样本缺少扁平统计字段'
        Assert-UiSmoke ($monitor.Sync.LatestSnapshot.Key -eq 'running' -and $monitor.Sync.LatestSnapshot.Admin -eq $true) '后台快照内容错误'
        $monStop = [System.Diagnostics.Stopwatch]::StartNew()
        $monitor.Stop()
        $monStop.Stop()
        Assert-UiSmoke ($monStop.ElapsedMilliseconds -lt 2000) ("监视器 Stop 超过 2 秒：{0} ms" -f $monStop.ElapsedMilliseconds)
        Assert-UiSmoke ($monitor.Sync.Stop -eq $true) 'Stop 后 Sync.Stop 应为 true'
        $monitor.Stop()
        $monitor = $null
    } finally {
        if ($null -ne $monitor) {
            try { $monitor.Stop() } catch { }
        }
    }

    # ---------------- Task 3 回归：快照持续失败/空结果期间错误保持，恢复后清除 ----------------
    $fakeSnapLib = Join-Path $tempDir 'fake-lib-snapshot'
    [void](New-Item -ItemType Directory -Path $fakeSnapLib -Force)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText((Join-Path $fakeSnapLib 'common.ps1'), "# fake common`n", $utf8Bom)
    [IO.File]::WriteAllText((Join-Path $fakeSnapLib 'disks.ps1'), "# fake disks`n", $utf8Bom)
    [IO.File]::WriteAllText((Join-Path $fakeSnapLib 'resize.ps1'), "# fake resize`n", $utf8Bom)
    [IO.File]::WriteAllText((Join-Path $fakeSnapLib 'driverctl.ps1'), $fakeDriver, $utf8Bom)
    $snapDirLiteral = $fakeSnapLib.Replace("'", "''")
    $fakeSnapUiState = @'
function Get-BcUiSnapshot {
    if (Test-Path -LiteralPath (Join-Path '__SNAP_DIR__' 'snap-fail.flag')) { throw 'probe-snap-fail' }
    if (Test-Path -LiteralPath (Join-Path '__SNAP_DIR__' 'snap-null.flag')) { return $null }
    return [pscustomobject]@{ Key = 'running'; Title = 'snapshot-recovered'; Admin = $true }
}
'@
    $fakeSnapUiState = $fakeSnapUiState.Replace('__SNAP_DIR__', $snapDirLiteral)
    [IO.File]::WriteAllText((Join-Path $fakeSnapLib 'ui-state.ps1'), $fakeSnapUiState, $utf8Bom)
    $snapFailFlag = Join-Path $fakeSnapLib 'snap-fail.flag'
    $snapNullFlag = Join-Path $fakeSnapLib 'snap-null.flag'
    [IO.File]::WriteAllText($snapFailFlag, 'fail', $utf8NoBom)
    $snapMonitor = $null
    try {
        $snapMonitor = Start-BcUiMonitor -LibDir $fakeSnapLib -IntervalMs 80 -SnapshotTicks 3
        $snapWait = [System.Diagnostics.Stopwatch]::StartNew()
        while ($snapWait.ElapsedMilliseconds -lt 4000 -and ([string]::IsNullOrEmpty([string]$snapMonitor.Sync.LastError) -or $null -eq $snapMonitor.Sync.LatestSample)) {
            Start-Sleep -Milliseconds 10
        }
        Assert-UiSmoke ($null -ne $snapMonitor.Sync.LatestSample -and $snapMonitor.Sync.LatestSample.Ready -eq $true) '快照失败回归：采样应保持成功（Ready）'
        Assert-UiSmoke (-not [string]::IsNullOrEmpty([string]$snapMonitor.Sync.LastError)) '快照失败回归：首次快照失败应写入 LastError'
        Assert-UiSmoke (([string]$snapMonitor.Sync.LastError) -like '*刷新快照失败*probe-snap-fail*') ('快照失败回归：错误文本不符：' + [string]$snapMonitor.Sync.LastError)
        Assert-UiSmoke ($null -ne $snapMonitor.Sync.LastErrorTime -and $null -eq $snapMonitor.Sync.LatestSnapshot) '快照失败回归：首错应带时间且不发布快照'
        $firstSnapErrTime = [datetime]$snapMonitor.Sync.LastErrorTime
        $advancedSnapTime = $null
        $snapEmptySeen = $false
        $snapSampleLost = $false
        $snapPoll = [System.Diagnostics.Stopwatch]::StartNew()
        while ($snapPoll.ElapsedMilliseconds -lt 1800 -and $null -eq $advancedSnapTime) {
            if ([string]::IsNullOrEmpty([string]$snapMonitor.Sync.LastError)) { $snapEmptySeen = $true }
            $pollSample = Get-BcSampleFromMonitor -Sync $snapMonitor.Sync
            if ($null -eq $pollSample -or $pollSample.Ready -ne $true) { $snapSampleLost = $true }
            $pollTime = $snapMonitor.Sync.LastErrorTime
            if ($null -ne $pollTime -and ([datetime]$pollTime) -gt $firstSnapErrTime) { $advancedSnapTime = [datetime]$pollTime }
            Start-Sleep -Milliseconds 10
        }
        Assert-UiSmoke (-not $snapEmptySeen) '快照失败回归：采样成功的 tick 不应清空持久快照错误'
        Assert-UiSmoke (-not $snapSampleLost) '快照失败回归：采样应持续 Ready'
        Assert-UiSmoke ($null -ne $advancedSnapTime) '快照失败回归：持续失败应推进 LastErrorTime'
        Assert-UiSmoke (-not [string]::IsNullOrEmpty([string]$snapMonitor.Sync.LastError) -and $null -eq $snapMonitor.Sync.LatestSnapshot) '快照失败回归：持续失败期间应保持错误且不发布快照'

        # 快照返回 $null（无异常）也按失败记录并跨 tick 保持
        [IO.File]::WriteAllText($snapNullFlag, 'null', $utf8NoBom)
        Remove-Item -LiteralPath $snapFailFlag -Force
        $nullWait = [System.Diagnostics.Stopwatch]::StartNew()
        while ($nullWait.ElapsedMilliseconds -lt 2500 -and ([string]$snapMonitor.Sync.LastError) -notlike '*返回空*') { Start-Sleep -Milliseconds 10 }
        Assert-UiSmoke (([string]$snapMonitor.Sync.LastError) -like '*返回空*' -and $null -ne $snapMonitor.Sync.LastErrorTime) ('快照返回空也应记失败：' + [string]$snapMonitor.Sync.LastError)
        $nullErrTime = [datetime]$snapMonitor.Sync.LastErrorTime
        $nullEmptySeen = $false
        $nullAdvanced = $false
        $nullPoll = [System.Diagnostics.Stopwatch]::StartNew()
        while ($nullPoll.ElapsedMilliseconds -lt 900) {
            if ([string]::IsNullOrEmpty([string]$snapMonitor.Sync.LastError)) { $nullEmptySeen = $true }
            $pollTime2 = $snapMonitor.Sync.LastErrorTime
            if ($null -ne $pollTime2 -and ([datetime]$pollTime2) -gt $nullErrTime) { $nullAdvanced = $true }
            Start-Sleep -Milliseconds 10
        }
        Assert-UiSmoke (-not $nullEmptySeen) '空快照回归：错误不应在后续成功采样 tick 被清空'
        Assert-UiSmoke $nullAdvanced '空快照回归：持续返回空时 LastErrorTime 应推进'
        Assert-UiSmoke ($null -eq $snapMonitor.Sync.LatestSnapshot) '空快照回归：返回空不应发布快照'

        # 恢复成功快照 → 发布最新对象并清空错误与时间
        Remove-Item -LiteralPath $snapNullFlag -Force
        $recSnapWait = [System.Diagnostics.Stopwatch]::StartNew()
        while ($recSnapWait.ElapsedMilliseconds -lt 3000 -and ($null -eq $snapMonitor.Sync.LatestSnapshot -or -not [string]::IsNullOrEmpty([string]$snapMonitor.Sync.LastError))) { Start-Sleep -Milliseconds 10 }
        Assert-UiSmoke ($null -ne $snapMonitor.Sync.LatestSnapshot -and $snapMonitor.Sync.LatestSnapshot.Title -eq 'snapshot-recovered') ('快照恢复回归：未发布恢复后的快照；LastError=' + [string]$snapMonitor.Sync.LastError)
        Assert-UiSmoke ([string]::IsNullOrEmpty([string]$snapMonitor.Sync.LastError) -and $null -eq $snapMonitor.Sync.LastErrorTime) ('快照恢复回归：错误应清空；LastError=' + [string]$snapMonitor.Sync.LastError)
        Assert-UiSmoke ($null -ne $snapMonitor.Sync.SampleTime -and $null -ne $snapMonitor.Sync.SnapshotTime) '快照恢复回归：SampleTime/SnapshotTime 应有效'
        $recSnapSample = Get-BcSampleFromMonitor -Sync $snapMonitor.Sync
        Assert-UiSmoke ($null -ne $recSnapSample -and $recSnapSample.Ready -eq $true) '快照恢复回归：采样应仍为 Ready'
        $snapStop = [System.Diagnostics.Stopwatch]::StartNew()
        $snapMonitor.Stop()
        $snapStop.Stop()
        Assert-UiSmoke ($snapStop.ElapsedMilliseconds -lt 2000) ("快照回归监视器 Stop 超过 2 秒：{0} ms" -f $snapStop.ElapsedMilliseconds)
        $snapMonitor = $null
    } finally {
        if ($null -ne $snapMonitor) { try { $snapMonitor.Stop() } catch { } }
    }

    # ===== Task 4: UI application layer (presenter, action matrix, jobs, async stop) =====
    Assert-UiSmoke ($null -ne (Get-Command -Name 'Update-BcMainUi' -CommandType Function -ErrorAction SilentlyContinue)) 'Task4: ui-app.ps1 Update-BcMainUi 未加载'
    Assert-UiSmoke ($null -ne (Get-Command -Name 'Start-BcUiApp' -CommandType Function -ErrorAction SilentlyContinue)) 'Task4: ui-app.ps1 Start-BcUiApp 未加载'

    function script:T4NewSample {
        param([datetime]$Time, [int64]$ReadCount, [int64]$ReadHit, [int64]$L2Read, [int64]$L2Write, [bool]$Ready = $true, [int]$VolumeId = 3, [int64]$TotalBlocks = 1048576, [int64]$UsedBytes = 1073741824)
        return [pscustomobject]@{
            Ready = $Ready; VolumeId = $VolumeId; TotalBlocks = $TotalBlocks; BlockSize = 4096
            TotalBytes = [int64]($TotalBlocks * 4096); UsedBytes = [int64]$UsedBytes
            ReadCount = $ReadCount; ReadHitCount = $ReadHit; ReadMissCount = ($ReadCount - $ReadHit)
            L2ReadCount = $L2Read; L2WriteCount = $L2Write; Time = $Time; Error = ''
        }
    }
    function script:T4NewSnap {
        param([string]$Key, $State = $null, [hashtable]$Extra = @{})
        $snap = [pscustomobject]@{
            Key = $Key; Title = ''; Detail = ''; Stats = ''; Message = ''; IsError = $false
            State = $State; Ready = $null; BusyTitle = ''; BusyLog = ''
            DriverVersion = [uint32]0x00030000; DriverSupportsV3 = $true; TestSigning = $null
            TotalRamBytes = [int64]0; FreeRamBytes = [int64]0; UsedRamBytes = [int64]0
            Disks = @(); CacheCandidates = @(); TargetCandidates = @()
            ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null; Admin = $true; AuxErrors = @()
        }
        foreach ($k in @($Extra.Keys)) { $snap | Add-Member -NotePropertyName $k -NotePropertyValue $Extra[$k] -Force }
        return $snap
    }
    function script:T4Text([string]$Name) {
        $ctl = $main.FindName($Name)
        if ($null -eq $ctl) { throw "Task4: 找不到控件 $Name" }
        return [string]$ctl.Text
    }
    function script:T4AssertAllToolTips([string]$Label) {
        foreach ($n in @('BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnRefresh','BtnOptions','BtnLogs','BtnAbout','BtnRebootNow','BtnRebootLater','BtnUpdateDriver','BtnRecoverResize','BtnResetStats','BtnOpenCacheFolder','BtnOpenLogs')) {
            $b = $main.FindName($n)
            Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$b.ToolTip)) ("Task4[$Label]: {0} ToolTip 为空" -f $n)
        }
    }

    $t4T0 = ([datetime]::Parse('2026-12-20T00:00:00Z')).ToUniversalTime()
    $script:ActiveJob = $null
    $t4State = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000

    # --- pure helper mapping ---
    Assert-UiSmoke ((Get-BcUiStatusKey -Snapshot $null) -eq 'unconfigured') 'Task4: null 快照状态应为 unconfigured'
    Assert-UiSmoke ((Get-BcUiStatusKey -Snapshot ([pscustomobject]@{ Key = 'partial_failed' })) -eq 'failed') 'Task4: partial_failed 必须归一化为 failed'
    Assert-UiSmoke ((Get-BcUiStatusKey -Snapshot ([pscustomobject]@{ Key = 'Running' })) -eq 'running') 'Task4: 状态 key 应小写归一化'
    Assert-UiSmoke ((Get-BcUiJobTitle -Kind 'resize') -like '*调整缓存容量*') 'Task4: resize 作业标题缺失'
    Assert-UiSmoke ((Get-BcUiJobTitle -Kind 'stop') -like '*停止*') 'Task4: stop 作业标题缺失'
    Assert-UiSmoke ((Get-BcUiShortcutAction -Key 'F5' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'Refresh') 'Task4: F5 应映射 Refresh'
    Assert-UiSmoke ((Get-BcUiShortcutAction -Key 'N' -Modifiers 'Control' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'New') 'Task4: Ctrl+N 应映射 New'
    Assert-UiSmoke ((Get-BcUiShortcutAction -Key 'N' -Modifiers 'Control' -NewEnabled $false -DeleteEnabled $true -CapacityApplyEnabled $false) -eq '') 'Task4: 禁用的 Ctrl+N 不应触发动作'
    Assert-UiSmoke ((Get-BcUiShortcutAction -Key 'Delete' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'Delete') 'Task4: Delete 应映射 Delete'
    Assert-UiSmoke ((Get-BcUiShortcutAction -Key 'Enter' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $false -CapacityApplyEnabled $true) -eq 'ApplyCapacity') 'Task4: Enter 在容量编辑启用时应映射 ApplyCapacity'
    Assert-UiSmoke ((Get-BcUiShortcutAction -Key 'Enter' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $false -CapacityApplyEnabled $false) -eq '') 'Task4: Enter 在容量编辑未启用时不应触发'

    # --- running: KPI, charts, card, memory, status ---
    $t4RunState = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]4294967296; cacheFilePath = 'G:\blockcache.bin'; cacheFileBytes = [int64]4294967296 }
    $t4Ready = [pscustomobject]@{ TotalBlocks = [int64]1048576; TotalBytes = [int64]4294967296; UsedBytes = [int64]1073741824; Ready = $true }
    $t4RunSnap = T4NewSnap 'running' $t4RunState @{
        Title = '加速运行中'; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true; TestSigning = $true
        TotalRamBytes = [int64]17179869184; UsedRamBytes = [int64]8589934592; FreeRamBytes = [int64]8589934592
        L2 = $t4Ready; Ready = $t4Ready
    }
    $t4S0 = T4NewSample $t4T0 100 90 100 50
    $t4S1 = T4NewSample ($t4T0.AddSeconds(2)) 200 180 356 562
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4S0 -Prev $null -State $t4State
    Assert-UiSmoke ((T4Text 'TxtHitRate') -eq '90.0%') ('Task4 running: TxtHitRate=' + (T4Text 'TxtHitRate'))
    Assert-UiSmoke ((T4Text 'TxtReadHits') -eq '90') ('Task4 running: 首次 TxtReadHits=' + (T4Text 'TxtReadHits'))
    Assert-UiSmoke ((T4Text 'TxtL2ReadRate') -eq '— MiB/s') ('Task4 running: 首采样无前值吞吐应为占位=' + (T4Text 'TxtL2ReadRate'))
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4S1 -Prev $t4S0 -State $t4State
    Assert-UiSmoke ((T4Text 'TxtHitRate') -eq '90.0%') ('Task4 running: TxtHitRate=' + (T4Text 'TxtHitRate'))
    Assert-UiSmoke ((T4Text 'TxtReadHits') -eq '180') ('Task4 running: TxtReadHits=' + (T4Text 'TxtReadHits'))
    Assert-UiSmoke ((T4Text 'TxtL2ReadRate') -eq '0.5 MiB/s') ('Task4 running: TxtL2ReadRate=' + (T4Text 'TxtL2ReadRate'))
    Assert-UiSmoke ((T4Text 'TxtL2WriteRate') -eq '1.0 MiB/s') ('Task4 running: TxtL2WriteRate=' + (T4Text 'TxtL2WriteRate'))
    Assert-UiSmoke ((T4Text 'TxtCacheUsage') -eq '25.0%') ('Task4 running: TxtCacheUsage=' + (T4Text 'TxtCacheUsage'))
    Assert-UiSmoke ((T4Text 'TxtCacheCapacity') -eq '4.00 GiB') ('Task4 running: TxtCacheCapacity=' + (T4Text 'TxtCacheCapacity'))
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '加速运行中') ('Task4 running: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ((T4Text 'TxtTargetSummary') -like '*F:*' -and (T4Text 'TxtTargetSummary') -like '*G:*') ('Task4 running: TxtTargetSummary=' + (T4Text 'TxtTargetSummary'))
    Assert-UiSmoke ((T4Text 'TxtCacheSummary') -like '*4.00 GiB*' -and (T4Text 'TxtCacheSummary') -like '*25.0%*' -and (T4Text 'TxtCacheSummary') -like '*1.00 GiB*') ('Task4 running: TxtCacheSummary=' + (T4Text 'TxtCacheSummary'))
    Assert-UiSmoke ((T4Text 'TxtCachePath') -like '*G:\blockcache.bin*') ('Task4 running: TxtCachePath=' + (T4Text 'TxtCachePath'))
    Assert-UiSmoke ((T4Text 'TxtMemory') -eq '内存占用：8.00 / 16.00 GiB') ('Task4 running: TxtMemory=' + (T4Text 'TxtMemory'))
    Assert-UiSmoke ((T4Text 'TxtIndexEstimate') -eq '索引预估：16.0 MiB') ('Task4 running: TxtIndexEstimate=' + (T4Text 'TxtIndexEstimate'))
    Assert-UiSmoke ((T4Text 'TxtDriverVersion') -eq '驱动：3.2.0') ('Task4 running: TxtDriverVersion=' + (T4Text 'TxtDriverVersion'))
    Assert-UiSmoke ((T4Text 'TxtTestSigning') -eq '测试签名：已启用') ('Task4 running: TxtTestSigning=' + (T4Text 'TxtTestSigning'))
    Assert-UiSmoke ((T4Text 'TxtAdminStatus') -like '*已提升*') ('Task4 running: TxtAdminStatus=' + (T4Text 'TxtAdminStatus'))
    Assert-UiSmoke ((T4Text 'TxtLastRefresh') -match '^上次刷新：\d{2}:\d{2}:\d{2}$') ('Task4 running: TxtLastRefresh=' + (T4Text 'TxtLastRefresh'))
    Assert-UiSmoke ((T4Text 'TxtTaskSummary') -like '*运行中*F:*G:*') ('Task4 running: TxtTaskSummary=' + (T4Text 'TxtTaskSummary'))

    $t4Badge = $main.FindName('TxtStatusBadge')
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushSuccess')).Color.ToString()) 'Task4 running: 徽标前景应为 BrushSuccess'
    Assert-UiSmoke ($t4Badge.Parent.Background.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushSuccessSoft')).Color.ToString()) 'Task4 running: 徽标底色应为 BrushSuccessSoft'

    $t4EnableNames = @('BtnEditCapacity','BtnDeleteTask','BtnStop','BtnClearCache','BtnResetStats','BtnRefresh','BtnLogs','BtnOptions','BtnAbout','BtnOpenCacheFolder','BtnOpenLogs')
    foreach ($n in $t4EnableNames) { Assert-UiSmoke ($main.FindName($n).IsEnabled -eq $true) "Task4 running: $n 应启用" }
    foreach ($n in @('BtnNewTask','BtnStartResume','BtnRebootNow','BtnRebootLater','BtnUpdateDriver','BtnRecoverResize')) { Assert-UiSmoke ($main.FindName($n).IsEnabled -eq $false) "Task4 running: $n 应禁用" }
    Assert-UiSmoke ([string]$main.FindName('BtnDeleteTask').Content -eq '删除任务') ('Task4 running: BtnDeleteTask.Content=' + [string]$main.FindName('BtnDeleteTask').Content)
    Assert-UiSmoke ([string]$main.FindName('BtnNewTask').ToolTip -eq (Get-BcActionDisabledReason -Status 'running' -Action 'New')) 'Task4 running: BtnNewTask 禁用提示应来自动作矩阵'
    Assert-UiSmoke ([string]$main.FindName('BtnStartResume').ToolTip -eq (Get-BcActionDisabledReason -Status 'running' -Action 'StartResume')) 'Task4 running: BtnStartResume 禁用提示应来自动作矩阵'
    Assert-UiSmoke ($main.FindName('BusyPanel').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 running: BusyPanel 应折叠'
    Assert-UiSmoke ($main.FindName('EmptyStatePanel').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 running: EmptyStatePanel 应折叠'
    Assert-UiSmoke ($main.FindName('TaskListPanel').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 running: TaskListPanel 应显示'
    Assert-UiSmoke ($main.FindName('TaskItems').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 running: TaskItems 应显示'
    Assert-UiSmoke ($main.FindName('BannerPendingReboot').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 running: 待重启横幅应折叠'
    Assert-UiSmoke ($main.FindName('BannerOldDriver').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 running: 旧驱动横幅应折叠'
    Assert-UiSmoke ($main.FindName('BannerResizeJournal').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 running: 扩容恢复横幅应折叠'
    Assert-UiSmoke ($null -ne $main.FindName('TaskItems').ItemTemplate) 'Task4 running: TaskItems.ItemTemplate 应已设置'
    $t4Items = @($main.FindName('TaskItems').ItemsSource)
    Assert-UiSmoke ($t4Items.Count -eq 1) ('Task4 running: TaskItems 应有 1 个任务项，实际 ' + $t4Items.Count)
    Assert-UiSmoke ([string]$t4Items[0].Title -eq 'F: 数据盘') ('Task4 running: TaskVm.Title=' + [string]$t4Items[0].Title)
    Assert-UiSmoke ([string]$t4Items[0].StatusText -eq '加速运行中') 'Task4 running: TaskVm.StatusText 不正确'
    Assert-UiSmoke ([string]$t4Items[0].HitRateText -like '*90.0%*') ('Task4 running: TaskVm.HitRateText=' + [string]$t4Items[0].HitRateText)
    Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$t4Items[0].CacheSummary) -and -not [string]::IsNullOrWhiteSpace([string]$t4Items[0].Tone)) 'Task4 running: TaskVm.CacheSummary/Tone 不应为空'

    $t4HitPts = @($t4State.HitPoints)
    Assert-UiSmoke ($t4HitPts.Count -eq 2) ('Task4 running: HitPoints 应有 2 个点，实际 ' + $t4HitPts.Count)
    Assert-UiSmoke ($null -eq $t4HitPts[0]) 'Task4 running: 首个无前值采样应写入间隔点（空）'
    Assert-UiSmoke ([Math]::Abs([double]$t4HitPts[1] - 90.0) -lt 0.01) ('Task4 running: 第二个命中率点=' + [string]$t4HitPts[1])
    Assert-UiSmoke ([Math]::Abs([double]$t4State.ReadPoints[1] - 0.5) -lt 0.001) 'Task4 running: ReadPoints 第二点应为 0.5'
    Assert-UiSmoke ([Math]::Abs([double]$t4State.WritePoints[1] - 1.0) -lt 0.001) 'Task4 running: WritePoints 第二点应为 1.0'
    Assert-UiSmoke ($main.FindName('CanvasHitChart').Children.Count -gt 0) 'Task4 running: CanvasHitChart 应已重绘'
    Assert-UiSmoke ($main.FindName('CanvasThroughputChart').Children.Count -gt 0) 'Task4 running: CanvasThroughputChart 应已重绘'
    T4AssertAllToolTips 'running'

    # 重复采样对象不应重复追加点
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4S1 -Prev $t4S1 -State $t4State
    Assert-UiSmoke (@($t4State.HitPoints).Count -eq 2) 'Task4: 同一采样对象重复刷新不应追加图表点'

    # 间隙采样：占位、图表空点
    $t4GapSample = T4NewSample ($t4T0.AddSeconds(4)) 200 180 356 562 -Ready $false -VolumeId 0 -TotalBlocks 0 -UsedBytes 0
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4GapSample -Prev $t4S1 -State $t4State
    Assert-UiSmoke ((T4Text 'TxtHitRate') -eq '—') ('Task4 gap: TxtHitRate=' + (T4Text 'TxtHitRate'))
    Assert-UiSmoke ((T4Text 'TxtReadHits') -eq '—') ('Task4 gap: TxtReadHits=' + (T4Text 'TxtReadHits'))
    Assert-UiSmoke ((T4Text 'TxtL2ReadRate') -eq '— MiB/s') ('Task4 gap: TxtL2ReadRate=' + (T4Text 'TxtL2ReadRate'))
    Assert-UiSmoke ((T4Text 'TxtL2WriteRate') -eq '— MiB/s') ('Task4 gap: TxtL2WriteRate=' + (T4Text 'TxtL2WriteRate'))
    Assert-UiSmoke ((T4Text 'TxtCacheUsage') -eq '—') ('Task4 gap: TxtCacheUsage=' + (T4Text 'TxtCacheUsage'))
    Assert-UiSmoke ((T4Text 'TxtCacheCapacity') -eq '—') ('Task4 gap: TxtCacheCapacity=' + (T4Text 'TxtCacheCapacity'))
    Assert-UiSmoke (@($t4State.HitPoints).Count -eq 3 -and $null -eq @($t4State.HitPoints)[2]) 'Task4 gap: HitPoints 应追加空点'
    Assert-UiSmoke ($null -eq @($t4State.ReadPoints)[2] -and $null -eq @($t4State.WritePoints)[2]) 'Task4 gap: 吞吐序列应追加空点'

    # 时间窗裁剪与采样节流
    $t4TrimState = New-BcUiAppState -ChartWindowSeconds 2 -SampleIntervalMs 1000
    $t4Prev = $null
    for ($i = 0; $i -lt 4; $i++) {
        $t4Cur = T4NewSample ($t4T0.AddSeconds($i)) (100 + 100 * $i) (90 + 90 * $i) (100 + 256 * $i) (50 + 512 * $i)
        Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4Cur -Prev $t4Prev -State $t4TrimState
        $t4Prev = $t4Cur
    }
    Assert-UiSmoke (@($t4TrimState.HitPoints).Count -eq 2) ('Task4 trim: HitPoints 应裁剪到时间窗 2，实际 ' + @($t4TrimState.HitPoints).Count)
    Assert-UiSmoke (@($t4TrimState.ReadPoints).Count -eq 2 -and @($t4TrimState.WritePoints).Count -eq 2) 'Task4 trim: 吞吐序列应同步裁剪'
    $t4ThrottleState = New-BcUiAppState -ChartWindowSeconds 60 -SampleIntervalMs 1000
    $t4A = T4NewSample $t4T0 100 90 100 50
    $t4B = T4NewSample ($t4T0.AddMilliseconds(200)) 200 180 356 562
    $t4C = T4NewSample ($t4T0.AddSeconds(1)) 300 270 612 1074
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4A -Prev $null -State $t4ThrottleState
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4B -Prev $t4A -State $t4ThrottleState
    Assert-UiSmoke (@($t4ThrottleState.HitPoints).Count -eq 1) 'Task4 throttle: 小于采样间隔的更新不应追加图表点'
    Assert-UiSmoke ((T4Text 'TxtReadHits') -eq '180') ('Task4 throttle: KPI 仍应即时更新，TxtReadHits=' + (T4Text 'TxtReadHits'))
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $t4C -Prev $t4B -State $t4ThrottleState
    Assert-UiSmoke (@($t4ThrottleState.HitPoints).Count -eq 2) 'Task4 throttle: 达到采样间隔后应追加图表点'

    # --- unconfigured ---
    $t4UnconfSnap = T4NewSnap 'unconfigured' $null
    Update-BcMainUi -Window $main -Snapshot $t4UnconfSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '未配置') ('Task4 unconfigured: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ($main.FindName('BtnNewTask').IsEnabled -eq $true) 'Task4 unconfigured: BtnNewTask 应启用'
    foreach ($n in @('BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnResetStats','BtnRebootNow','BtnRebootLater')) { Assert-UiSmoke ($main.FindName($n).IsEnabled -eq $false) "Task4 unconfigured: $n 应禁用" }
    foreach ($n in @('BtnRefresh','BtnLogs','BtnOptions','BtnAbout')) { Assert-UiSmoke ($main.FindName($n).IsEnabled -eq $true) "Task4 unconfigured: $n 应启用" }
    Assert-UiSmoke ($main.FindName('EmptyStatePanel').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 unconfigured: EmptyStatePanel 应显示'
    Assert-UiSmoke ($main.FindName('TaskListPanel').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 unconfigured: TaskListPanel 应保持可见（空态由子项切换）'
    Assert-UiSmoke ($main.FindName('TaskItems').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 unconfigured: TaskItems 应折叠'
    Assert-UiSmoke ((T4Text 'TxtTaskSummary') -eq '未配置') ('Task4 unconfigured: TxtTaskSummary=' + (T4Text 'TxtTaskSummary'))
    Assert-UiSmoke ((T4Text 'TxtHitRate') -eq '—' -and (T4Text 'TxtReadHits') -eq '—' -and (T4Text 'TxtL2ReadRate') -eq '— MiB/s' -and (T4Text 'TxtCacheUsage') -eq '—') 'Task4 unconfigured: KPI 应显示占位'
    Assert-UiSmoke ($t4State.HitPoints.Count -eq 0 -and $t4State.ReadPoints.Count -eq 0 -and $t4State.WritePoints.Count -eq 0) 'Task4 unconfigured: 无样本时应清空旧图表序列'
    $t4HitPlaceholder = @($main.FindName('CanvasHitChart').Children | Where-Object { $_ -is [System.Windows.Controls.TextBlock] -and ([string]$_.Text) -like '*等待命中率采样*' })
    Assert-UiSmoke ($t4HitPlaceholder.Count -ge 1) 'Task4 unconfigured: 命中率图应显示占位'
    $t4Badge = $main.FindName('TxtStatusBadge')
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushMuted')).Color.ToString()) 'Task4 unconfigured: 徽标前景应为 BrushMuted'
    Assert-UiSmoke ([string]$main.FindName('BtnEditCapacity').ToolTip -eq (Get-BcActionDisabledReason -Status 'unconfigured' -Action 'EditCapacity')) 'Task4 unconfigured: 禁用提示应来自动作矩阵'
    T4AssertAllToolTips 'unconfigured'

    # --- stopped ---
    $t4StopState = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]4294967296; cacheFilePath = 'G:\blockcache.bin' }
    $t4StoppedSnap = T4NewSnap 'stopped' $t4StopState
    Update-BcMainUi -Window $main -Snapshot $t4StoppedSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BtnStartResume').IsEnabled -eq $true) 'Task4 stopped: BtnStartResume 应启用'
    Assert-UiSmoke ([string]$main.FindName('BtnStartResume').Content -eq '启动/恢复加速') ('Task4 stopped: BtnStartResume.Content=' + [string]$main.FindName('BtnStartResume').Content)
    Assert-UiSmoke ($main.FindName('BtnEditCapacity').IsEnabled -eq $true) 'Task4 stopped: BtnEditCapacity 应启用'
    Assert-UiSmoke ($main.FindName('BtnDeleteTask').IsEnabled -eq $true -and [string]$main.FindName('BtnDeleteTask').Content -eq '删除任务') 'Task4 stopped: BtnDeleteTask 应启用且为删除任务'
    Assert-UiSmoke ($main.FindName('BtnStop').IsEnabled -eq $false) 'Task4 stopped: BtnStop 应禁用'
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '已停止') ('Task4 stopped: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ((T4Text 'TxtTaskSummary') -like '*已停止*F:*') ('Task4 stopped: TxtTaskSummary=' + (T4Text 'TxtTaskSummary'))
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushMuted')).Color.ToString()) 'Task4 stopped: 徽标前景应为 BrushMuted'
    Assert-UiSmoke ($main.FindName('TaskListPanel').Visibility -eq [System.Windows.Visibility]::Visible -and $main.FindName('EmptyStatePanel').Visibility -eq [System.Windows.Visibility]::Collapsed -and $main.FindName('TaskItems').Visibility -eq [System.Windows.Visibility]::Visible -and @($main.FindName('TaskItems').ItemsSource).Count -eq 1) 'Task4 stopped: 应显示单个任务卡'
    T4AssertAllToolTips 'stopped'

    # --- residual ---
    $t4ResidualSnap = T4NewSnap 'residual' $null
    Update-BcMainUi -Window $main -Snapshot $t4ResidualSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BtnDeleteTask').IsEnabled -eq $true) 'Task4 residual: BtnDeleteTask 应启用'
    Assert-UiSmoke ([string]$main.FindName('BtnDeleteTask').Content -eq '清理并卸载') ('Task4 residual: BtnDeleteTask.Content=' + [string]$main.FindName('BtnDeleteTask').Content)
    Assert-UiSmoke ($main.FindName('BtnNewTask').IsEnabled -eq $false -and $main.FindName('BtnStartResume').IsEnabled -eq $false -and $main.FindName('BtnEditCapacity').IsEnabled -eq $false) 'Task4 residual: 其余写操作应禁用'
    Assert-UiSmoke ($main.FindName('EmptyStatePanel').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 residual: EmptyStatePanel 应显示'
    Assert-UiSmoke ($main.FindName('TaskListPanel').Visibility -eq [System.Windows.Visibility]::Visible -and $main.FindName('TaskItems').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 residual: TaskListPanel 应可见且 TaskItems 折叠'
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '检测到残留驱动') ('Task4 residual: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushDanger')).Color.ToString()) 'Task4 residual: 徽标前景应为 BrushDanger'
    Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$main.FindName('BtnDeleteTask').ToolTip)) 'Task4 residual: BtnDeleteTask 启用时应给出有效提示'
    T4AssertAllToolTips 'residual'

    # --- partial_failed -> failed ---
    $t4FailedSnap = T4NewSnap 'partial_failed' $t4StopState
    Update-BcMainUi -Window $main -Snapshot $t4FailedSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '部分安装失败') ('Task4 failed: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ($main.FindName('BtnStartResume').IsEnabled -eq $true -and [string]$main.FindName('BtnStartResume').Content -eq '重试安装') ('Task4 failed: BtnStartResume 应为重试安装，实际 ' + [string]$main.FindName('BtnStartResume').Content)
    Assert-UiSmoke ($main.FindName('BtnDeleteTask').IsEnabled -eq $true -and [string]$main.FindName('BtnDeleteTask').Content -eq '清理并卸载') 'Task4 failed: BtnDeleteTask 应为清理并卸载'
    Assert-UiSmoke ($main.FindName('BtnStop').IsEnabled -eq $false -and $main.FindName('BtnClearCache').IsEnabled -eq $false) 'Task4 failed: 停止/清缓存应禁用'
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushDanger')).Color.ToString()) 'Task4 failed: 徽标前景应为 BrushDanger'
    T4AssertAllToolTips 'failed'

    # --- abnormal ---
    $t4AbnormalSnap = T4NewSnap 'abnormal' $t4StopState
    Update-BcMainUi -Window $main -Snapshot $t4AbnormalSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BtnStartResume').IsEnabled -eq $true -and [string]$main.FindName('BtnStartResume').Content -eq '重试启动缓存') ('Task4 abnormal: BtnStartResume=' + [string]$main.FindName('BtnStartResume').Content)
    Assert-UiSmoke ($main.FindName('BtnDeleteTask').IsEnabled -eq $true -and [string]$main.FindName('BtnDeleteTask').Content -eq '删除任务') 'Task4 abnormal: BtnDeleteTask 应为删除任务'
    Assert-UiSmoke ($main.FindName('BtnStop').IsEnabled -eq $false -and $main.FindName('BtnEditCapacity').IsEnabled -eq $false) 'Task4 abnormal: 停止/编辑容量应禁用'
    T4AssertAllToolTips 'abnormal'

    # --- busy: installing / initializing / active job ---
    $t4BusySnap = T4NewSnap 'installing' $t4StopState @{ BusyTitle = '正在格式化缓存盘…'; BusyLog = "第一行日志`n第二行日志" }
    Update-BcMainUi -Window $main -Snapshot $t4BusySnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BusyPanel').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 installing: BusyPanel 应显示'
    Assert-UiSmoke ((T4Text 'TxtJobStep') -eq '正在格式化缓存盘…') ('Task4 installing: TxtJobStep=' + (T4Text 'TxtJobStep'))
    Assert-UiSmoke ((T4Text 'TxtJobLog') -like '*第一行日志*' -and (T4Text 'TxtJobLog') -like '*第二行日志*') ('Task4 installing: TxtJobLog=' + (T4Text 'TxtJobLog'))
    foreach ($n in @('BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnResetStats')) { Assert-UiSmoke ($main.FindName($n).IsEnabled -eq $false) "Task4 installing: $n 应禁用" }
    foreach ($n in @('BtnRefresh','BtnLogs','BtnOptions','BtnAbout')) { Assert-UiSmoke ($main.FindName($n).IsEnabled -eq $true) "Task4 installing: $n 应保持启用" }
    Assert-UiSmoke ([string]$main.FindName('BtnStop').ToolTip -eq '后台任务正在运行，请等待完成后再操作。') ('Task4 installing: 忙碌提示不符=' + [string]$main.FindName('BtnStop').ToolTip)
    T4AssertAllToolTips 'installing'

    $t4InitSnap = T4NewSnap 'initializing' $t4StopState
    Update-BcMainUi -Window $main -Snapshot $t4InitSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BusyPanel').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 initializing: BusyPanel 应显示'
    Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace((T4Text 'TxtJobStep'))) ('Task4 initializing: TxtJobStep 不应为空')
    Assert-UiSmoke ($main.FindName('BtnRefresh').IsEnabled -eq $true -and $main.FindName('BtnOptions').IsEnabled -eq $true -and $main.FindName('BtnNewTask').IsEnabled -eq $false) 'Task4 initializing: 按钮矩阵不符'
    T4AssertAllToolTips 'initializing'

    $script:ActiveJob = [pscustomobject]@{ Id = 'fake-job'; Kind = 'resize'; Title = '正在调整缓存容量…'; TailText = '正在扩容缓存文件…' }
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BusyPanel').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 activejob: 有后台作业时 BusyPanel 应显示'
    Assert-UiSmoke ((T4Text 'TxtJobStep') -eq '正在调整缓存容量…') ('Task4 activejob: TxtJobStep=' + (T4Text 'TxtJobStep'))
    Assert-UiSmoke ((T4Text 'TxtJobLog') -eq '正在扩容缓存文件…') ('Task4 activejob: TxtJobLog=' + (T4Text 'TxtJobLog'))
    Assert-UiSmoke ($main.FindName('BtnStop').IsEnabled -eq $false -and $main.FindName('BtnEditCapacity').IsEnabled -eq $false -and $main.FindName('BtnClearCache').IsEnabled -eq $false) 'Task4 activejob: 冲突写操作应禁用'
    Assert-UiSmoke ($main.FindName('BtnRefresh').IsEnabled -eq $true -and $main.FindName('BtnOptions').IsEnabled -eq $true -and $main.FindName('BtnAbout').IsEnabled -eq $true) 'Task4 activejob: 只读操作应保持启用'
    Assert-UiSmoke ([string]$main.FindName('BtnEditCapacity').ToolTip -eq '后台任务正在运行，请等待完成后再操作。') 'Task4 activejob: 忙碌禁用提示不符'
    $script:ActiveJob = $null
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BusyPanel').Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task4 activejob: 作业结束后 BusyPanel 应折叠'
    Assert-UiSmoke ($main.FindName('BtnStop').IsEnabled -eq $true) 'Task4 activejob: 作业结束后 BtnStop 应恢复启用'

    # --- pending_reboot / stopped_pending_reboot ---
    $t4PendingSnap = T4NewSnap 'pending_reboot' $t4StopState
    Update-BcMainUi -Window $main -Snapshot $t4PendingSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BannerPendingReboot').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 pending_reboot: 待重启横幅应显示'
    Assert-UiSmoke ($main.FindName('BtnRebootNow').IsEnabled -eq $true -and $main.FindName('BtnRebootLater').IsEnabled -eq $true) 'Task4 pending_reboot: 重启按钮应启用'
    Assert-UiSmoke ($main.FindName('BtnStartResume').IsEnabled -eq $false -and $main.FindName('BtnStop').IsEnabled -eq $false -and $main.FindName('BtnDeleteTask').IsEnabled -eq $true) 'Task4 pending_reboot: 按钮矩阵不符'
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '等待重启') ('Task4 pending_reboot: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushWarning')).Color.ToString()) 'Task4 pending_reboot: 徽标前景应为 BrushWarning'
    T4AssertAllToolTips 'pending_reboot'

    $t4StoppedPendingSnap = T4NewSnap 'stopped_pending_reboot' $t4StopState
    Update-BcMainUi -Window $main -Snapshot $t4StoppedPendingSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BannerPendingReboot').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 stopped_pending_reboot: 待重启横幅应显示'
    Assert-UiSmoke ($main.FindName('BtnRebootNow').IsEnabled -eq $true -and $main.FindName('BtnRebootLater').IsEnabled -eq $true) 'Task4 stopped_pending_reboot: 重启按钮应启用'
    Assert-UiSmoke ($main.FindName('BtnStartResume').IsEnabled -eq $false -and $main.FindName('BtnDeleteTask').IsEnabled -eq $true) 'Task4 stopped_pending_reboot: 按钮矩阵不符'
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '已停止，待重启') ('Task4 stopped_pending_reboot: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    T4AssertAllToolTips 'stopped_pending_reboot'

    # --- old driver / resize journal / memory/unknown defaults ---
    $t4OldSnap = T4NewSnap 'running' $t4RunState @{
        Title = '加速运行中'; DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $false; TestSigning = $false
        TotalRamBytes = [int64]0; UsedRamBytes = [int64]0; FreeRamBytes = [int64]0; L2 = $t4Ready; Ready = $t4Ready; ResizeJournalInterrupted = $true
    }
    Update-BcMainUi -Window $main -Snapshot $t4OldSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ($main.FindName('BannerOldDriver').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 olddriver: 旧驱动横幅应显示'
    Assert-UiSmoke ($main.FindName('BtnUpdateDriver').IsEnabled -eq $true) 'Task4 olddriver: BtnUpdateDriver 应启用'
    Assert-UiSmoke ($main.FindName('BannerResizeJournal').Visibility -eq [System.Windows.Visibility]::Visible) 'Task4 olddriver: 中断扩容横幅应显示'
    Assert-UiSmoke ($main.FindName('BtnRecoverResize').IsEnabled -eq $true) 'Task4 olddriver: BtnRecoverResize 应启用'
    Assert-UiSmoke ((T4Text 'TxtDriverVersion') -eq '驱动：2.0.0') ('Task4 olddriver: TxtDriverVersion=' + (T4Text 'TxtDriverVersion'))
    Assert-UiSmoke ((T4Text 'TxtTestSigning') -eq '测试签名：未启用') ('Task4 olddriver: TxtTestSigning=' + (T4Text 'TxtTestSigning'))
    Assert-UiSmoke ((T4Text 'TxtMemory') -eq '内存占用：—') ('Task4 olddriver: TxtMemory=' + (T4Text 'TxtMemory'))
    T4AssertAllToolTips 'olddriver'
    $t4UnknownSnap = T4NewSnap 'stopped' $t4StopState @{ DriverVersion = [uint32]0; DriverSupportsV3 = $true; TestSigning = $null }
    Update-BcMainUi -Window $main -Snapshot $t4UnknownSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ((T4Text 'TxtDriverVersion') -eq '驱动：—' -and (T4Text 'TxtTestSigning') -eq '测试签名：未知') ('Task4 unknown: ' + (T4Text 'TxtDriverVersion') + ' / ' + (T4Text 'TxtTestSigning'))
    Assert-UiSmoke ((T4Text 'TxtIndexEstimate') -eq '索引预估：—') ('Task4 unknown: TxtIndexEstimate=' + (T4Text 'TxtIndexEstimate'))
    Assert-UiSmoke ($main.FindName('BannerOldDriver').Visibility -eq [System.Windows.Visibility]::Collapsed -and $main.FindName('BtnUpdateDriver').IsEnabled -eq $false) 'Task4 unknown: 无版本时不应显示旧驱动横幅'
    Assert-UiSmoke ($main.FindName('BannerResizeJournal').Visibility -eq [System.Windows.Visibility]::Collapsed -and $main.FindName('BtnRecoverResize').IsEnabled -eq $false) 'Task4 unknown: 无中断扩容时不应显示恢复横幅'
    T4AssertAllToolTips 'unknown'

    # --- snapshot error passthrough ---
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $null -Prev $null -State $t4State -SnapshotError 'WMI 查询超时'
    Assert-UiSmoke ((T4Text 'TxtTaskSummary') -like '*读取状态失败*WMI 查询超时*') ('Task4 error: TxtTaskSummary=' + (T4Text 'TxtTaskSummary'))
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '读取状态失败') ('Task4 error: TxtStatusBadge=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushDanger')).Color.ToString()) 'Task4 error: 徽标前景应为 BrushDanger'
    Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $null -Prev $null -State $t4State
    Assert-UiSmoke ((T4Text 'TxtTaskSummary') -like '*运行中*') 'Task4 error: 后续成功刷新应清除错误提示'
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '加速运行中') 'Task4 error: 后续成功刷新应恢复状态徽标'

    # --- Review I2: monitor LastError must be surfaced even when a good snapshot exists, then clear on recovery ---
    $t4TickState = New-BcUiAppState
    $null = Update-BcMainUi -Window $main -Snapshot $t4RunSnap -Sample $null -Prev $null -State $t4TickState
    $t4Sync = [hashtable]::Synchronized(@{ LatestSnapshot = $t4RunSnap; LatestSample = $null; LastError = '刷新快照失败：probe 超时' })
    $t4TickState.Monitor = [pscustomobject]@{ Sync = $t4Sync }
    Invoke-BcUiTimerTick -Window $main -State $t4TickState
    Assert-UiSmoke ((T4Text 'TxtTaskSummary') -like '*读取状态失败*probe 超时*') ('Task4 I2: LastError 未显示，TxtTaskSummary=' + (T4Text 'TxtTaskSummary'))
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '读取状态失败') ('Task4 I2: 错误徽标=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ($t4Badge.Foreground.Color.ToString() -eq ([System.Windows.Media.SolidColorBrush]$app.TryFindResource('BrushDanger')).Color.ToString()) 'Task4 I2: 错误徽标应为 BrushDanger'
    $t4Sync['LastError'] = ''
    $t4Sync['LatestSnapshot'] = $t4RunSnap
    Invoke-BcUiTimerTick -Window $main -State $t4TickState
    Assert-UiSmoke ((T4Text 'TxtTaskSummary') -like '*运行中*F:*G:*') ('Task4 I2: 清除 LastError 后应恢复摘要，实际=' + (T4Text 'TxtTaskSummary'))
    Assert-UiSmoke ((T4Text 'TxtStatusBadge') -eq '加速运行中') ('Task4 I2: 恢复后徽标=' + (T4Text 'TxtStatusBadge'))
    Assert-UiSmoke ([string]::IsNullOrEmpty([string]$t4TickState.SnapshotError)) 'Task4 I2: 恢复后 State.SnapshotError 应清空'

    # --- Review I3 / C1: monitor stop on exit is background-only; UI dispatcher stays responsive ---
    $t4ExitState = New-BcUiAppState
    # C-2: production monitors carry Sync + PowerShell/Handle (never a session-bound ScriptMethod call from
    # another runspace). Use the same shape here so the test exercises the real background stop worker.
    $t4SlowSync = [hashtable]::Synchronized(@{ Stop = $false })
    $t4SlowPs = [System.Management.Automation.PowerShell]::Create()
    [void]$t4SlowPs.AddScript('param($Sync) [System.Threading.Thread]::Sleep(1400)').AddArgument($t4SlowSync)
    $t4SlowHandle = $t4SlowPs.BeginInvoke()
    $t4SlowMon = [pscustomobject]@{ Sync = $t4SlowSync; PowerShell = $t4SlowPs; Handle = $t4SlowHandle; Runspace = $null; Stopped = $false }
    $t4ExitState.Monitor = $t4SlowMon
    $t4ExitSw = [System.Diagnostics.Stopwatch]::StartNew()
    $t4ExitTask = Stop-BcUiMonitorOnExit -State $t4ExitState
    $t4ExitStartMs = $t4ExitSw.ElapsedMilliseconds
    Assert-UiSmoke ($null -ne $t4ExitTask) 'Task4 M4: Stop-BcUiMonitorOnExit 应返回后台任务'
    Assert-UiSmoke ($t4ExitStartMs -lt 150) ('Task4 M4: Stop-BcUiMonitorOnExit 阻塞 UI 线程 ' + $t4ExitStartMs + 'ms')
    Assert-UiSmoke ((Stop-BcUiMonitorOnExit -State $t4ExitState) -eq $t4ExitTask -and [object]::ReferenceEquals($t4ExitState.StopTask, $t4ExitTask)) 'Task4 M4: 退出清理不得重复启动 Stop'
    $t4ProbeSw = [System.Diagnostics.Stopwatch]::StartNew()
    $t4EarlyDone = Complete-BcMonitorStopTask -StopTask $t4ExitTask
    Assert-UiSmoke ($t4EarlyDone -eq $false -and $t4ProbeSw.ElapsedMilliseconds -lt 80) 'Task4 M4: 未完成时应立即返回，不得同步等待'
    $t4PumpState = @{ Ticks = 0 }
    $t4Pump = New-Object System.Windows.Threading.DispatcherTimer
    $t4Pump.Interval = [TimeSpan]::FromMilliseconds(40)
    $t4Pump.Add_Tick({ param($s, $e) $t4PumpState.Ticks = [int]$t4PumpState.Ticks + 1 }.GetNewClosure())
    $t4Pump.Start()
    $t4Frame = New-Object System.Windows.Threading.DispatcherFrame
    $t4FrameTimer = New-Object System.Windows.Threading.DispatcherTimer
    $t4FrameTimer.Interval = [TimeSpan]::FromMilliseconds(320)
    $t4FrameTimer.Add_Tick({ param($s, $e) $s.Stop(); $t4Frame.Continue = $false }.GetNewClosure())
    $t4FrameTimer.Start()
    [System.Windows.Threading.Dispatcher]::PushFrame($t4Frame)
    $t4Pump.Stop()
    Assert-UiSmoke ($t4PumpState.Ticks -ge 3) ('Task4 M4: 后台 Stop 期间 UI 定时器应保持响应，ticks=' + $t4PumpState.Ticks)
    Assert-UiSmoke ($t4ExitTask.Completed -eq $false) 'Task4 M4: 320ms 时 1400ms 的后台 Stop 仍应进行中'
    [void](Complete-BcMonitorStopTask -StopTask $t4ExitTask)
    $t4ExitFinal = Wait-BcMonitorStopAsync -StopTask $t4ExitTask -TimeoutMs 5000
    Assert-UiSmoke ($t4ExitFinal -eq $true -and $t4ExitTask.Completed -eq $true) 'Task4 M4: 后台 Stop 最终应完成'
    Assert-UiSmoke ($t4SlowMon.Stopped -eq $true) 'Task4 M4: 慢 Monitor.Stop 应最终执行'


    # ===== Task 5: capacity editing / resize jobs / journal recovery / reconfigure (offscreen WPF) =====
    $t5OrigMonitor = (Get-Command Start-BcJobMonitorAsync -CommandType Function).ScriptBlock
    $t5OrigLog = (Get-Command Write-BcLog -CommandType Function).ScriptBlock
    $t5OrigResultPath = (Get-Command Get-BcJobResultPath -CommandType Function).ScriptBlock
    $t5OrigLogPath = (Get-Command Get-BcJobLogPath -CommandType Function).ScriptBlock
    $t5OrigJobUi = (Get-Command Update-BcJobUi -CommandType Function).ScriptBlock
    $t5OrigConfirm = $script:BcResizeConfirmHandler; $t5OrigRecoverConfirm = $script:BcResizeRecoverConfirmHandler; $t5OrigWizard = $script:BcTaskWizardHandler
    $t5OrigState = $script:UiState; $t5OrigWindow = $script:UiWindow; $t5OrigActive = $script:ActiveJob; $t5OrigPhysical = $script:PhysicalTestMode
    $t5StartCalls = New-Object System.Collections.ArrayList
    $script:T5LaunchLines = New-Object System.Collections.ArrayList
    try {
        function Start-Process { [CmdletBinding()] param([string]$FilePath,[string]$ArgumentList,[string]$WindowStyle,[switch]$PassThru) [void]$script:T5LaunchLines.Add([string]$ArgumentList); return [pscustomobject]@{ Id=7373; HasExited=$false } }
        function Start-BcJobMonitorAsync { param($Job) [void]$t5StartCalls.Add($Job); return $null }
        function Write-BcLog { param([string]$Message) }
        function Get-BcJobResultPath { param([string]$JobId) return ('C:\fake\' + $JobId + '.result.json') }
        function Get-BcJobLogPath { param([string]$JobId) return ('C:\fake\' + ($JobId -replace '^job-','') + '.log') }
        function Update-BcJobUi { param($Job = $null) return '' }
        $script:ActiveJob = $null
        $t5Ui = New-BcUiAppState -ChartWindowSeconds 300 -SampleIntervalMs 1000
        $t5Ui.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
        $script:UiState = $t5Ui; $script:UiWindow = $main
        $t5StateObj = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin'; cacheFileBytes = [int64]34366152704 }
        $t5RunSnap = T4NewSnap 'running' $t5StateObj @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736 }
        $t5Input = Find-UiNamedControl $main 'TxtCapacityInput'
        $t5Slider = Find-UiNamedControl $main 'SliderCapacity'
        $t5BtnApply = Find-UiNamedControl $main 'BtnCapacityApply'
        $t5BtnCancel = Find-UiNamedControl $main 'BtnCapacityCancel'
        $t5BtnMax = Find-UiNamedControl $main 'BtnCapacityMax'
        $t5BtnEdit = Find-UiNamedControl $main 'BtnEditCapacity'
        $t5BtnRecover = Find-UiNamedControl $main 'BtnRecoverResize'
        $t5Range = Find-UiNamedControl $main 'TxtCapacityRange'
        $t5Detail = Find-UiNamedControl $main 'TxtCapacityDetail'
        $t5Error = Find-UiNamedControl $main 'TxtCapacityError'
        $t5BannerJournal = Find-UiNamedControl $main 'BannerResizeJournal'
        $t5BannerReboot = Find-UiNamedControl $main 'BannerPendingReboot'
        $t5TimeWindow = Find-UiNamedControl $main 'CmbTimeWindow'
        function script:T5Click($Button) { $Button.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) }

        # running: initial sync + controls
        Update-BcMainUi -Window $main -Snapshot $t5RunSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5Input.Text -eq '32.00' -and [math]::Abs($t5Slider.Value - 32.0) -lt 0.001) ('Task5: 初始容量未同步: input=' + $t5Input.Text + ' slider=' + $t5Slider.Value)
        Assert-UiSmoke ([math]::Abs($t5Slider.Minimum - 0.25) -lt 0.001 -and [math]::Abs($t5Slider.Maximum - 64.0) -lt 0.001) ('Task5: Slider 范围错误: ' + $t5Slider.Minimum + '..' + $t5Slider.Maximum)
        Assert-UiSmoke ($t5Range.Text -like '*0.25*64.00*' -and $t5Detail.Text -like '*当前：32.00 GiB*' -and $t5Detail.Text -like '*索引常驻*') ('Task5: 范围/详情未更新: ' + $t5Range.Text + ' / ' + $t5Detail.Text)
        Assert-UiSmoke (-not $t5BtnApply.IsEnabled -and -not $t5BtnCancel.IsEnabled -and $t5BtnMax.IsEnabled -and $t5Input.IsEnabled -and $t5Slider.IsEnabled) 'Task5: 初始按钮/输入状态错误'
        Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$t5BtnApply.ToolTip) -and -not [string]::IsNullOrWhiteSpace([string]$t5Input.ToolTip)) 'Task5: 容量控件缺少提示'
        $t5Panel = Find-UiNamedControl $main 'CapacityEditPanel'
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen) 'T5 C-1: 初始容量编辑面板应隐藏'
        T5Click $t5BtnEdit
        $t5LogicalFocus = [System.Windows.Input.FocusManager]::GetFocusedElement($main)
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible -and [bool]$script:CapacityEditOpen -and $t5Input.IsEnabled -and $t5Input.Visibility -eq [System.Windows.Visibility]::Visible -and [object]::ReferenceEquals($t5LogicalFocus, $t5Input) -and $t5Input.CaretIndex -eq $t5Input.Text.Length) ('T5 C-1: 真实点击“修改任务缓存容量”必须打开面板并聚焦输入框: panel=' + $t5Panel.Visibility + ' open=' + $script:CapacityEditOpen + ' focus=' + ($null -ne $t5LogicalFocus) + ' caret=' + $t5Input.CaretIndex + '/' + $t5Input.Text.Length)

        # input -> slider + dirty preservation on repeated presenter update
        $t5Input.Text = '64.00'
        Assert-UiSmoke ($script:CapacityDirty -eq $true -and $script:CapacityEditText -eq '64.00' -and [math]::Abs($t5Slider.Value - 64.0) -lt 0.001) ('Task5: 输入未同步 Slider: ' + $t5Slider.Value)
        Assert-UiSmoke ($t5BtnApply.IsEnabled -and $t5BtnCancel.IsEnabled -and [string]::IsNullOrEmpty($t5Error.Text)) 'Task5: 合法 dirty 未启用应用/取消'
        Update-BcMainUi -Window $main -Snapshot $t5RunSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5Input.Text -eq '64.00' -and $script:CapacityDirty -eq $true -and $t5BtnApply.IsEnabled) 'Task5: 快照刷新覆盖了 Dirty 编辑'
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible -and [bool]$script:CapacityEditOpen) 'T5 C-1: 同任务快照刷新不应关闭已打开的容量面板或丢失编辑态'

        # invalid input
        $t5Input.Text = '0.10'
        Assert-UiSmoke (-not $t5BtnApply.IsEnabled -and $t5Error.Text -like '*0.25*') ('Task5: 非法输入未禁用/提示: ' + $t5Error.Text)
        $t5Input.Text = 'abc'
        Assert-UiSmoke (-not $t5BtnApply.IsEnabled -and -not [string]::IsNullOrWhiteSpace($t5Error.Text)) 'Task5: 非数字未禁用'

        # slider -> input two decimals
        $t5Slider.Value = 16.0
        Assert-UiSmoke ($t5Input.Text -eq '16.00' -and $script:CapacityEditText -eq '16.00' -and $t5BtnApply.IsEnabled) ('Task5: Slider 未同步输入: ' + $t5Input.Text)
        $t5Input.Text = '32.00'
        Assert-UiSmoke (-not $script:CapacityDirty -and -not $t5BtnApply.IsEnabled -and -not $t5BtnCancel.IsEnabled) 'Task5: 回到当前容量应为干净状态'

        # cancel button and max button
        $t5Input.Text = '48.50'
        T5Click $t5BtnCancel
        Assert-UiSmoke ($t5Input.Text -eq '32.00' -and -not $script:CapacityDirty -and $t5StartCalls.Count -eq 0) 'Task5: 取消按钮未恢复基线或有副作用'
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen) 'T5 C-1: 取消按钮必须收起容量编辑面板'
        T5Click $t5BtnEdit
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible -and [bool]$script:CapacityEditOpen) 'T5 C-1: 取消后再次点击编辑应重新打开面板'
        T5Click $t5BtnMax
        Assert-UiSmoke ($t5Input.Text -eq '64.00' -and [math]::Abs($t5Slider.Value - 64.0) -lt 0.001 -and $t5BtnApply.IsEnabled) 'Task5: 最大按钮未填入最大值'

        # confirm cancel: no job, dirty preserved; confirm yes: args captured
        $script:T5OffCtx = $null
        $script:BcResizeConfirmHandler = { param($ctx) $script:T5OffCtx = $ctx; return $false }
        T5Click $t5BtnApply
        Assert-UiSmoke ($null -ne $script:T5OffCtx -and $t5StartCalls.Count -eq 0 -and $t5Input.Text -eq '64.00' -and $script:CapacityDirty -eq $true) 'Task5: 确认取消有副作用或未保留编辑'
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible -and [bool]$script:CapacityEditOpen) 'T5 C-1: 应用确认取消后面板应保持打开'
        Assert-UiSmoke ($script:T5OffCtx.Message -like '*32.00*64.00*会清空缓存内容并重新预热*不影响 F: 数据*无需重启（运行中）*索引常驻*') ('Task5: 确认框文案缺失: ' + $script:T5OffCtx.Message)
        $script:BcResizeConfirmHandler = { param($ctx) return $true }
        T5Click $t5BtnApply
        $t5ApplyJob = $t5StartCalls[0]
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen) 'T5 C-1: 应用成功启动后应收起容量面板'
        Assert-UiSmoke ($t5StartCalls.Count -eq 1 -and $t5ApplyJob.Kind -eq 'resize' -and $t5ApplyJob.Script -eq 'resize.ps1' -and $t5ApplyJob.Operation -eq 'resize' -and @($t5ApplyJob.Arguments).Count -eq 2 -and $t5ApplyJob.Arguments[0] -eq '-CacheBytes' -and $t5ApplyJob.Arguments[1] -eq '68719476736' -and [string]$t5ApplyJob.Id -match '^[0-9a-f]{32}$') ('Task5: 应用按钮未以正确参数启动作业: ' + (@($t5ApplyJob.Arguments) -join ' ') + ' op=' + $t5ApplyJob.Operation)
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq 1 -and ([string]$script:T5LaunchLines[0]) -like ('*-File "' + (Join-Path (Get-BcUiAppRoot) 'resize.ps1') + '" -CacheBytes 68719476736 -JobId "' + [string]$t5ApplyJob.Id + '"') -and ([regex]::Matches([string]$script:T5LaunchLines[0], '-JobId').Count -eq 1)) ('Task5: 真实作业进程参数错误: ' + [string]$script:T5LaunchLines[0])

        # running job disables all capacity editing
        $script:ActiveJob = $t5ApplyJob
        Update-BcMainUi -Window $main -Snapshot $t5RunSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke (-not $t5Input.IsEnabled -and -not $t5Slider.IsEnabled -and -not $t5BtnMax.IsEnabled -and -not $t5BtnApply.IsEnabled -and -not $t5BtnCancel.IsEnabled -and -not $t5BtnEdit.IsEnabled) 'Task5: 运行中作业未禁用全部容量编辑入口'
        Assert-UiSmoke ($t5Error.Text -like '*等待*') ('Task5: 运行中作业禁用原因未提示: ' + $t5Error.Text)

        # complete success: chart baseline reset, time window preserved, refresh requested, message exact
        [void]$t5Ui.HitPoints.Add(90.0); [void]$t5Ui.HitPoints.Add(80.0); [void]$t5Ui.ReadPoints.Add(1.0); [void]$t5Ui.WritePoints.Add(2.0)
        $t5Ui.LastProcessedSample = [pscustomobject]@{ Time = [datetime]::UtcNow; ReadCount = [int64]10 }
        $script:HitPoints = New-Object System.Collections.ArrayList; [void]$script:HitPoints.Add(1.0)
        $script:ReadPoints = New-Object System.Collections.ArrayList; [void]$script:ReadPoints.Add(1.0)
        $script:WritePoints = New-Object System.Collections.ArrayList; [void]$script:WritePoints.Add(1.0)
        $script:PrevSample = [pscustomobject]@{ ReadCount = [int64]10 }
        $t5TimeWindow.SelectedIndex = 2
        $t5SavedWindow = $t5TimeWindow.SelectedIndex
        $t5SuccessJob = $t5ApplyJob
        Complete-BcUiJob -Job $t5SuccessJob -Result ([pscustomobject]@{ ok = $true; type = 'resize'; capacity = [int64]68719476736; blocks = [int64]16777216; message = 'resize rebuilt' }) -NoMessageBox
        $t5Done = $script:BcUiLastCompletion
        Assert-UiSmoke ($t5Done.Ok -eq $true -and $t5Done.Kind -eq 'resize' -and $t5Done.Message -eq '缓存已按新容量重建，正在重新预热；F: 数据不受影响') ('Task5: 成功提示不符: ' + $t5Done.Message)
        Assert-UiSmoke ($t5Done.Capacity -eq [int64]68719476736 -and $t5Done.Blocks -eq [int64]16777216) 'Task5: 成功事件未记录 capacity/blocks'
        Assert-UiSmoke ($t5Ui.HitPoints.Count -eq 0 -and $t5Ui.ReadPoints.Count -eq 0 -and $t5Ui.WritePoints.Count -eq 0 -and $null -eq $t5Ui.LastProcessedSample) 'Task5: 成功未清空应用状态图表基线'
        Assert-UiSmoke ($script:HitPoints.Count -eq 0 -and $script:ReadPoints.Count -eq 0 -and $script:WritePoints.Count -eq 0 -and $null -eq $script:PrevSample) 'Task5: 成功未清空脚本图表基线/PrevSample'
        Assert-UiSmoke ($t5TimeWindow.SelectedIndex -eq $t5SavedWindow -and $t5Ui.ChartWindowSeconds -eq 300) 'Task5: 成功改变了时间窗口选择'
        Assert-UiSmoke ([bool]$t5Ui.Monitor.Sync['RefreshRequested'] -eq $true) 'Task5: 成功未请求刷新快照'
        Assert-UiSmoke ($t5Input.Text -eq '32.00' -and $t5Input.IsEnabled -and $t5BtnEdit.IsEnabled -and -not $t5BtnApply.IsEnabled) ('Task5: 完成后未重置编辑/恢复可编辑: ' + $t5Input.Text)

        # complete failure: charts remain, error+log shown, not success
        [void]$t5Ui.HitPoints.Add(90.0); [void]$t5Ui.HitPoints.Add(80.0)
        [void]$t5Ui.ReadPoints.Add(1.0); [void]$t5Ui.WritePoints.Add(2.0)
        $t5Ui.LastProcessedSample = [pscustomobject]@{ Time = [datetime]::UtcNow; ReadCount = [int64]10 }
        $script:HitPoints = New-Object System.Collections.ArrayList; [void]$script:HitPoints.Add(1.0)
        $script:ReadPoints = New-Object System.Collections.ArrayList; [void]$script:ReadPoints.Add(1.0)
        $script:WritePoints = New-Object System.Collections.ArrayList; [void]$script:WritePoints.Add(1.0)
        $script:PrevSample = [pscustomobject]@{ ReadCount = [int64]10 }
        $t5Input.Text = '64.00'
        $t5FailJob = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments @('-CacheBytes','68719476736','-JobId','ui-resize-fail')
        Assert-UiSmoke ($null -ne $t5FailJob -and $t5FailJob.Operation -eq 'resize' -and $t5FailJob.LogPath -eq 'C:\fake\ui-resize-fail.log') 'Task5: 真实 resize 失败作业元数据错误'
        $t5Ui.Monitor.Sync['RefreshRequested'] = $false
        Complete-BcUiJob -Job $t5FailJob -Result ([pscustomobject]@{ ok = $false; type = 'resize'; message = '新容量建文件失败，已回滚到旧容量' }) -NoMessageBox
        $t5Bad = $script:BcUiLastCompletion
        Assert-UiSmoke ($t5Bad.Ok -eq $false -and $t5Bad.Kind -eq 'resize' -and $t5Bad.Recover -eq $false -and $t5Bad.Message -like '*新容量建文件失败，已回滚到旧容量*' -and $t5Bad.Message -like '*ui-resize-fail.log*') ('Task5: 失败提示不符: ' + $t5Bad.Message)
        Assert-UiSmoke ($t5Bad.Message -notlike '*正在重新预热*') 'Task5: 失败误显示成功提示'
        Assert-UiSmoke ($t5Ui.HitPoints.Count -eq 2 -and $t5Ui.ReadPoints.Count -eq 1 -and $t5Ui.WritePoints.Count -eq 1 -and $script:HitPoints.Count -eq 1 -and $script:ReadPoints.Count -eq 1 -and $script:WritePoints.Count -eq 1 -and $null -ne $t5Ui.LastProcessedSample -and $null -ne $script:PrevSample) 'Task5: 失败不应清空图表基线'
        Assert-UiSmoke ([bool]$t5Ui.Monitor.Sync['RefreshRequested'] -eq $true -and $t5Input.Text -eq '32.00' -and $t5Input.IsEnabled) 'Task5: 失败未刷新/恢复基线或编辑状态'

        # journal interrupted: banner + recover enabled + edit disabled; recovery confirm/cancel, completion
        $t5JournalSnap = T4NewSnap 'running' $t5StateObj @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $true; ResizeJournal = [pscustomobject]@{ jobId = 'interrupted-9'; phase = 'opening'; targetCapacityBytes = [int64]68719476736 } }
        $t5Ui.LastSnapshot = $t5JournalSnap
        Update-BcMainUi -Window $main -Snapshot $t5JournalSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5BannerJournal.Visibility -eq [System.Windows.Visibility]::Visible -and $t5BtnRecover.IsEnabled) 'Task5: 未完成 journal 未显示横幅或恢复按钮未启用'
        Assert-UiSmoke (-not $t5Input.IsEnabled -and -not $t5Slider.IsEnabled -and -not $t5BtnApply.IsEnabled -and -not $t5BtnCancel.IsEnabled -and -not $t5BtnMax.IsEnabled -and -not $t5BtnEdit.IsEnabled) 'Task5: journal 未完成时编辑入口应全禁用'
        Assert-UiSmoke ($t5Error.Text -like '*恢复*') ('Task5: journal 禁用原因未提示恢复: ' + $t5Error.Text)
        $t5Before = $t5StartCalls.Count
        $script:T5OffRecoverCtx = $null
        $script:BcResizeRecoverConfirmHandler = { param($ctx) $script:T5OffRecoverCtx = $ctx; return $false }
        T5Click $t5BtnRecover
        Assert-UiSmoke ($null -ne $script:T5OffRecoverCtx -and $t5StartCalls.Count -eq $t5Before -and $t5BannerJournal.Visibility -eq [System.Windows.Visibility]::Visible) 'Task5: 恢复确认取消有副作用或未显示确认'
        Assert-UiSmoke ($script:T5OffRecoverCtx.Message -like '*上次容量调整未完成*') ('Task5: 恢复确认文案: ' + $script:T5OffRecoverCtx.Message)
        $script:BcResizeRecoverConfirmHandler = { param($ctx) return $true }
        T5Click $t5BtnRecover
        Assert-UiSmoke ($t5StartCalls.Count -eq ($t5Before + 1)) 'Task5: 恢复按钮未启动作业'
        $t5RecoverCall = $t5StartCalls[$t5StartCalls.Count - 1]
        Assert-UiSmoke ($t5RecoverCall.Kind -eq 'resize' -and $t5RecoverCall.Script -eq 'resize.ps1' -and $t5RecoverCall.Operation -eq 'recover' -and @($t5RecoverCall.Arguments).Count -eq 1 -and $t5RecoverCall.Arguments[0] -eq '-Recover' -and [string]$t5RecoverCall.Id -match '^[0-9a-f]{32}$') ('Task5: 真实恢复作业元数据错误: ' + (@($t5RecoverCall.Arguments) -join ' ') + ' op=' + $t5RecoverCall.Operation)
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq 3 -and ([string]$script:T5LaunchLines[2]) -like ('*-File "' + (Join-Path (Get-BcUiAppRoot) 'resize.ps1') + '" -Recover -JobId "' + [string]$t5RecoverCall.Id + '"') -and ([regex]::Matches([string]$script:T5LaunchLines[2], '-JobId').Count -eq 1)) ('Task5: 真实恢复进程参数错误: ' + [string]$script:T5LaunchLines[2])
        [void]$t5Ui.HitPoints.Add(55.0)
        Complete-BcUiJob -Job $t5RecoverCall -Result ([pscustomobject]@{ ok = $true; type = 'resize'; capacity = [int64]34359738368; blocks = [int64]8388608 }) -NoMessageBox
        $t5RecDone = $script:BcUiLastCompletion
        Assert-UiSmoke ($t5RecDone.Ok -eq $true -and $t5RecDone.Recover -eq $true -and $t5RecDone.Message -like '*恢复*正在重新预热*F: 数据不受影响*') ('Task5: 恢复成功提示: ' + $t5RecDone.Message)
        Assert-UiSmoke ($t5Ui.HitPoints.Count -eq 0 -and $t5Ui.LastSnapshot.ResizeJournalInterrupted -eq $true -and $t5BannerJournal.Visibility -eq [System.Windows.Visibility]::Visible) 'Task5: 恢复成功不应提前清 journal，且应清图表基线/保持横幅待刷新'
        $t5Ui.Monitor.Sync['RefreshRequested'] = $false
        $t5RecFailJob = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments @('-Recover','-JobId','job-rec-fail')
        Assert-UiSmoke ($null -ne $t5RecFailJob -and $t5RecFailJob.Operation -eq 'recover' -and $t5RecFailJob.LogPath -eq 'C:\fake\rec-fail.log') 'Task5: 真实恢复失败作业元数据错误'
        Complete-BcUiJob -Job $t5RecFailJob -Result ([pscustomobject]@{ ok = $false; type = 'resize'; message = '恢复失败，已回滚' }) -NoMessageBox
        $t5RecBad = $script:BcUiLastCompletion
        Assert-UiSmoke ($t5RecBad.Ok -eq $false -and $t5RecBad.Recover -eq $true -and $t5RecBad.Message -like '*恢复失败，已回滚*rec-fail.log*' -and $t5BannerJournal.Visibility -eq [System.Windows.Visibility]::Visible -and $t5BtnRecover.IsEnabled) 'Task5: 恢复失败提示/状态错误'

        # stopped: reconfigure via wizard interface + context menu? action route; args & pending_reboot success/failure
        $t5StopState = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
        $t5StopSnap = T4NewSnap 'stopped' $t5StopState @{ Title = '已停止'; CapacityMaxBytes = [int64]68719476736 }
        $t5Ui.LastSnapshot = $t5StopSnap
        Update-BcMainUi -Window $main -Snapshot $t5StopSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5Input.IsEnabled -and $t5Input.Text -eq '32.00' -and -not $t5BtnApply.IsEnabled) 'Task5: stopped 容量应可编辑'
        $t5BeforeStop = $t5StartCalls.Count
        $script:T5OffStoppedCtx = $null
        $script:BcResizeConfirmHandler = { param($ctx) $script:T5OffStoppedCtx = $ctx; return $false }
        $t5Input.Text = '64.00'
        T5Click $t5BtnApply
        Assert-UiSmoke ($null -ne $script:T5OffStoppedCtx -and $t5StartCalls.Count -eq $t5BeforeStop -and $t5Input.Text -eq '64.00' -and $script:CapacityDirty -eq $true) 'Task5: stopped 确认取消不应启动作业或丢失编辑'
        Assert-UiSmoke ($script:T5OffStoppedCtx.Message -like '*仅重建缓存文件*保持停止*恢复加速后生效*不影响 F: 数据*') ('Task5: stopped 确认文案缺失: ' + $script:T5OffStoppedCtx.Message)
        Assert-UiSmoke ($script:T5OffStoppedCtx.Message -notlike '*无需重启（运行中）*' -and $script:T5OffStoppedCtx.Message -notlike '*会清空缓存内容并重新预热*' -and $script:T5OffStoppedCtx.Message -notlike '*重新预热*') ('Task5: stopped 确认文案不应宣称运行中热生效: ' + $script:T5OffStoppedCtx.Message)
        T5Click $t5BtnCancel
        Assert-UiSmoke ($t5Input.Text -eq '32.00' -and -not $script:CapacityDirty) 'Task5: stopped 取消未恢复基线'
        $t5MenuItems = @()
        $t5TaskItems = $main.FindName('TaskItems')
        if ($null -ne $t5TaskItems -and $null -ne $t5TaskItems.ContextMenu) { $t5MenuItems = @($t5TaskItems.ContextMenu.Items) }
        $t5ReconfMenu = $t5MenuItems | Where-Object { [string]$_.Tag -eq 'Reconfigure' } | Select-Object -First 1
        Assert-UiSmoke ($null -ne $t5ReconfMenu -and $t5ReconfMenu.IsEnabled) 'Task5: 任务右键菜单缺少可用的重新配置入口'
        $script:T5OffWizard = $null
        $script:BcTaskWizardHandler = { param($ctx) $script:T5OffWizard = $ctx; return [pscustomobject]@{ Mode='reconfigure'; TargetDriveLetter='F'; CacheDiskNumber=1; CacheBytes=[int64]51539607552; Submitted=$false } }
        $t5Before2 = $t5StartCalls.Count
        $t5ReconfMenu.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.MenuItem]::ClickEvent)))
        Assert-UiSmoke ($null -ne $script:T5OffWizard -and $script:T5OffWizard.Mode -eq 'reconfigure' -and [object]::ReferenceEquals($script:T5OffWizard.Prefill, $t5StopState) -and [object]::ReferenceEquals($script:T5OffWizard.Snapshot, $t5StopSnap) -and $t5StartCalls.Count -eq ($t5Before2 + 1)) 'Task5: 右键重新配置未通过向导接口启动作业'
        $t5RcCall = $t5StartCalls[$t5StartCalls.Count - 1]
        Assert-UiSmoke ($t5RcCall.Kind -eq 'reconfigure' -and $t5RcCall.Script -eq 'install.ps1' -and $t5RcCall.Operation -eq 'reconfigure' -and [string]$t5RcCall.Id -match '^[0-9a-f]{32}$' -and (@($t5RcCall.Arguments) -join '|') -eq '-Reconfigure|-CacheDiskNumber|1|-TargetDriveLetter|F|-CacheBytes|51539607552') ('Task5: 真实重新配置作业元数据错误: ' + (@($t5RcCall.Arguments) -join ' ') + ' op=' + $t5RcCall.Operation)
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq 5 -and ([string]$script:T5LaunchLines[4]) -like ('*-File "' + (Join-Path (Get-BcUiAppRoot) 'install.ps1') + '" -Reconfigure -CacheDiskNumber 1 -TargetDriveLetter F -CacheBytes 51539607552 -JobId "' + [string]$t5RcCall.Id + '"') -and ([regex]::Matches([string]$script:T5LaunchLines[4], '-JobId').Count -eq 1)) ('Task5: 真实重新配置进程参数错误: ' + [string]$script:T5LaunchLines[4])
        $script:ActiveJob = $t5RcCall
        [void]$t5Ui.HitPoints.Add(70.0); [void]$t5Ui.HitPoints.Add(60.0)
        [void]$t5Ui.ReadPoints.Add(3.0); [void]$t5Ui.WritePoints.Add(4.0)
        $t5Ui.LastProcessedSample = [pscustomobject]@{ Time = [datetime]::UtcNow; ReadCount = [int64]20 }
        $script:HitPoints = New-Object System.Collections.ArrayList; [void]$script:HitPoints.Add(1.0)
        $script:ReadPoints = New-Object System.Collections.ArrayList; [void]$script:ReadPoints.Add(1.0)
        $script:WritePoints = New-Object System.Collections.ArrayList; [void]$script:WritePoints.Add(1.0)
        $script:PrevSample = [pscustomobject]@{ ReadCount = [int64]20 }
        $t5Ui.Monitor.Sync['RefreshRequested'] = $false
        Complete-BcUiJob -Job $t5RcCall -Result ([pscustomobject]@{ ok=$true; type='reconfigure'; rebootRequired=$true; capacity=[int64]51539607552; blocks=[int64]12582912; message='重新配置完成' }) -NoMessageBox
        Assert-UiSmoke ($script:BcUiLastCompletion.Ok -eq $true -and $script:BcUiLastCompletion.RebootRequired -eq $true -and $script:BcUiLastCompletion.Message -like '*重启*' -and $t5BannerReboot.Visibility -eq [System.Windows.Visibility]::Visible -and $t5Ui.LastSnapshot.Key -eq 'pending_reboot') 'Task5: 重新配置成功未进入待重启横幅'
        Assert-UiSmoke ($t5Ui.HitPoints.Count -eq 0 -and $t5Ui.ReadPoints.Count -eq 0 -and $t5Ui.WritePoints.Count -eq 0 -and $null -eq $t5Ui.LastProcessedSample -and $script:HitPoints.Count -eq 0 -and $script:ReadPoints.Count -eq 0 -and $script:WritePoints.Count -eq 0 -and $null -eq $script:PrevSample) 'Task5: 重新配置成功必须清空图表基线'
        Assert-UiSmoke ($t5TimeWindow.SelectedIndex -eq $t5SavedWindow -and $t5Ui.ChartWindowSeconds -eq 300 -and [bool]$t5Ui.Monitor.Sync['RefreshRequested'] -eq $true) 'Task5: 重新配置成功必须保留时间窗口并请求刷新'
        Assert-UiSmoke (-not $t5Input.IsEnabled -and -not $t5BtnApply.IsEnabled -and -not $t5BtnMax.IsEnabled -and $t5Range.Text -like '*0.25*64.00*' -and -not [string]::IsNullOrWhiteSpace([string]$t5Error.Text)) ('Task5: pending_reboot 应禁用容量编辑并说明原因: ' + $t5Range.Text + ' / ' + $t5Error.Text)
        $t5StopStateF = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
        $t5StopSnapF = T4NewSnap 'stopped' $t5StopStateF @{ Title = '已停止'; CapacityMaxBytes = [int64]68719476736 }
        $t5Ui.LastSnapshot = $t5StopSnapF
        Update-BcMainUi -Window $main -Snapshot $t5StopSnapF -Sample $null -Prev $null -State $t5Ui
        [void]$t5Ui.HitPoints.Add(50.0)
        $t5Ui.LastProcessedSample = [pscustomobject]@{ Time = [datetime]::UtcNow; ReadCount = [int64]30 }
        $script:HitPoints = New-Object System.Collections.ArrayList; [void]$script:HitPoints.Add(1.0)
        $script:PrevSample = [pscustomobject]@{ ReadCount = [int64]30 }
        $t5RcFailJob = Start-BcUiJob -Kind 'reconfigure' -ScriptName 'install.ps1' -Arguments @('-Reconfigure','-CacheDiskNumber','1','-TargetDriveLetter','F','-CacheBytes','34359738368','-JobId','job-reconf-fail')
        Assert-UiSmoke ($null -ne $t5RcFailJob -and $t5RcFailJob.Operation -eq 'reconfigure' -and $t5RcFailJob.LogPath -eq 'C:\fake\reconf-fail.log') 'Task5: 真实重新配置失败作业元数据错误'
        $t5Ui.Monitor.Sync['RefreshRequested'] = $false
        Complete-BcUiJob -Job $t5RcFailJob -Result ([pscustomobject]@{ ok=$false; type='reconfigure'; message='格式化失败，未修改配置' }) -NoMessageBox
        Assert-UiSmoke ($script:BcUiLastCompletion.Ok -eq $false -and $script:BcUiLastCompletion.Message -like '*格式化失败*reconf-fail.log*' -and $t5BannerReboot.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t5Ui.LastSnapshot.Key -eq 'stopped') 'Task5: 重新配置失败误报成功或横幅未恢复'
        Assert-UiSmoke ($t5Ui.HitPoints.Count -eq 1 -and $null -ne $t5Ui.LastProcessedSample -and $script:HitPoints.Count -eq 1 -and $null -ne $script:PrevSample -and [bool]$t5Ui.Monitor.Sync['RefreshRequested'] -eq $true) 'Task5: 重新配置失败必须保留图表基线并请求刷新'
        Assert-UiSmoke ($null -ne (Get-Command Show-BcTaskWizard -CommandType Function -ErrorAction SilentlyContinue)) 'Task5: 向导回退接口缺失'

        # ===== T7 fix2 C-1: real edit open/close paths, Esc, validation, state switch, edit-state min layout =====
        $t5Panel = Find-UiNamedControl $main 'CapacityEditPanel'
        $script:ActiveJob = $null
        $t5Ui.LastSnapshot = $t5RunSnap
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t5RunSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t5BtnEdit.IsEnabled) 'T7 fix2 C-1: 复位后编辑面板应隐藏且编辑按钮可用'

        # Esc closes while the TextBox is the event source; it shares Cancel's baseline restore.
        T5Click $t5BtnEdit
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible -and [bool]$script:CapacityEditOpen) 'T7 fix2 C-1: 真实点击未打开容量编辑面板'
        $t5Input.Text = '48.50'
        Assert-UiSmoke ($script:CapacityDirty -eq $true -and $t5Input.Text -eq '48.50') 'T7 fix2 C-1: 编辑态输入未生效'
        Register-BcUiWindowKeyDown -Window $main
        $t5KeyParams = New-Object System.Windows.Interop.HwndSourceParameters('BcUiSmokeKeySource')
        $t5KeyParams.Width = 1
        $t5KeyParams.Height = 1
        $t5KeySource = New-Object System.Windows.Interop.HwndSource($t5KeyParams)
        try {
            $t5KeyEvent = New-Object System.Windows.Input.KeyEventArgs([System.Windows.Input.Keyboard]::PrimaryDevice, $t5KeySource, 0, [System.Windows.Input.Key]::Escape)
            $t5KeyEvent.RoutedEvent = [System.Windows.Input.Keyboard]::KeyDownEvent
            $t5Input.RaiseEvent($t5KeyEvent)
            Assert-UiSmoke ($t5KeyEvent.Handled -eq $true -and $t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen -and -not $script:CapacityDirty -and $t5Input.Text -eq '32.00') ('T7 fix2 C-1: Esc 未收起面板/恢复基线: panel=' + $t5Panel.Visibility + ' open=' + $script:CapacityEditOpen + ' dirty=' + $script:CapacityDirty + ' text=' + $t5Input.Text)
        } finally {
            try { $t5KeySource.Dispose() } catch { }
        }

        # Validation failure keeps the panel visible and shows the validation message.
        T5Click $t5BtnEdit
        $t5Input.Text = '0.10'
        $t5BeforeInvalid = $t5StartCalls.Count
        [void](Invoke-BcUiResizeApply)
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible -and [bool]$script:CapacityEditOpen -and $t5Error.Text -like '*0.25*' -and $t5StartCalls.Count -eq $t5BeforeInvalid) ('T7 fix2 C-1: 校验失败必须保持面板可见并提示: panel=' + $t5Panel.Visibility + ' error=' + $t5Error.Text)
        T5Click $t5BtnCancel
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen) 'T7 fix2 C-1: 校验失败后取消应能收起面板'

        # Hidden panel must not consume actions; switching to a non-editable state closes it, refresh alone does not.
        T5Click $t5BtnEdit
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible -and [bool]$script:CapacityEditOpen) 'T7 fix2 C-1: 状态切换前应能再次打开面板'
        $t5Ui.LastSnapshot = $t5JournalSnap
        Update-BcMainUi -Window $main -Snapshot $t5JournalSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen -and -not $t5BtnEdit.IsEnabled) 'T7 fix2 C-1: 切换为 journal 不可编辑状态必须收起并禁用编辑'
        $t5Ui.LastSnapshot = $t5RunSnap
        Update-BcMainUi -Window $main -Snapshot $t5RunSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen -and $t5BtnEdit.IsEnabled) 'T7 fix2 C-1: 回到 running 后不应自动弹回旧面板'

        # Busy state closes an already-open editor and disables edit.
        T5Click $t5BtnEdit
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible) 'T7 fix2 C-1: 忙碌测试前应打开面板'
        $script:ActiveJob = [pscustomobject]@{ Id = 'smoke-busy-panel'; Kind = 'resize'; Operation = 'resize'; Arguments = @(); Script = 'resize.ps1' }
        Update-BcMainUi -Window $main -Snapshot $t5RunSnap -Sample $null -Prev $null -State $t5Ui
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen -and -not $t5BtnEdit.IsEnabled) 'T7 fix2 C-1: ActiveJob 忙碌状态必须收起并禁用编辑'
        $script:ActiveJob = $null
        Update-BcMainUi -Window $main -Snapshot $t5RunSnap -Sample $null -Prev $null -State $t5Ui

        # Real button path + 1024x768 min client layout: panel/controls remain inside ConfigCard and charts stay >=80 DIP.
        T5Click $t5BtnEdit
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Visible) 'T7 fix2 C-1: 最小布局前应通过真实按钮打开面板'
        $content = Invoke-UiLayout -Window $main -Width $minClient.Width -Height $minClient.Height
        Assert-UiSmoke ([math]::Abs($content.ActualWidth - $minClient.Width) -lt 0.5 -and [math]::Abs($content.ActualHeight - $minClient.Height) -lt 0.5) '主窗真实最小客户区在切到容量编辑态后布局尺寸不符'
        foreach ($name in @('TxtCapacityInput','SliderCapacity','BtnCapacityMax','BtnCapacityApply','BtnCapacityCancel','TxtCapacityRange','TxtCapacityDetail','TxtCapacityHint','TxtCapacityError')) {
            [void](Assert-UiInside -Element $main.FindName($name) -Ancestor $configCard -Label ("真实最小窗口配置卡控件 " + $name) -Tolerance 1.5)
        }
        foreach ($name in @('TxtTaskTitle','TxtTargetSummary','TxtCacheSummary','TxtStatusBadge','TxtCachePath')) {
            [void](Assert-UiInside -Element $main.FindName($name) -Ancestor $configCard -Label ("真实最小窗口配置卡文本 " + $name) -Tolerance 1.0)
        }
        $editConfigBounds = Get-UiBounds -Element $configCard -Ancestor $rootGrid
        $editStatsBounds = Get-UiBounds -Element $statsCard -Ancestor $rootGrid
        $editMemoryBounds = Get-UiBounds -Element $memoryCard -Ancestor $rootGrid
        Assert-UiSmoke ($editStatsBounds.Top -ge ($editConfigBounds.Bottom - 0.5)) ("容量编辑态配置卡与统计卡重叠：config bottom={0:N1} stats top={1:N1}" -f $editConfigBounds.Bottom, $editStatsBounds.Top)
        Assert-UiSmoke ($editMemoryBounds.Top -ge ($editStatsBounds.Bottom - 0.5)) ("容量编辑态统计卡与内存卡重叠：stats bottom={0:N1} memory top={1:N1}" -f $editStatsBounds.Bottom, $editMemoryBounds.Top)
        Assert-UiSmoke ($editMemoryBounds.Bottom -le ($minClient.Height + 1.0)) ("容量编辑态内存卡超出客户区：bottom={0:N1}" -f $editMemoryBounds.Bottom)
        $editHitBounds = Get-UiBounds -Element $chartHit -Ancestor $statsCard
        $editThrBounds = Get-UiBounds -Element $chartThroughput -Ancestor $statsCard
        Assert-UiSmoke ($editHitBounds.Height -ge 80.0 -and $editThrBounds.Height -ge 80.0) ("容量编辑态挤压了图表：hit={0:N1} throughput={1:N1}" -f $editHitBounds.Height, $editThrBounds.Height)
        T5Click $t5BtnCancel
        Assert-UiSmoke ($t5Panel.Visibility -eq [System.Windows.Visibility]::Collapsed -and -not [bool]$script:CapacityEditOpen) 'T7 fix2 C-1: 最小布局验证后取消应关闭面板'

    # ===== Task 6: real wizard/options models and WPF wiring (offscreen, no real install/window) =====
    foreach ($t6HookName in @('BcWizardJobStarter','BcWizardJobCompleter','BcWizardFinalConfirmHandler','BcWizardConsentHandler','BcWizardRetryConfirmHandler','BcWizardCleanupHandler','BcWizardRebootHandler','BcWizardNotifyHandler','BcWizardPersistHandler','BcOptionsPersistHandler','BcOptionsRuntimeApplyHandler','BcOptionsNotifyHandler','BcOptionsClipboardHandler','BcOptionsProcessStartHandler','BcUiSaveSettingsHandler','BcUiMonitorStopStarter','BcUiMonitorRestartStarter','BcUiWorkAreasProvider')) { if ($null -eq (Get-Variable -Name $t6HookName -Scope Script -ErrorAction SilentlyContinue)) { Set-Variable -Name $t6HookName -Value $null -Scope Script }; if ($null -eq (Get-Variable -Name 'BcUiWizardOwnedJobId' -Scope Script -ErrorAction SilentlyContinue)) { Set-Variable -Name 'BcUiWizardOwnedJobId' -Value '' -Scope Script } }
    $t6OrigWizardStarter = $script:BcWizardJobStarter
    $t6OrigWizardCompleter = $script:BcWizardJobCompleter
    $t6OrigFinal = $script:BcWizardFinalConfirmHandler
    $t6OrigConsent = $script:BcWizardConsentHandler
    $t6OrigRetry = $script:BcWizardRetryConfirmHandler
    $t6OrigCleanup = $script:BcWizardCleanupHandler
    $t6OrigReboot = $script:BcWizardRebootHandler
    $t6OrigNotify = $script:BcWizardNotifyHandler
    $t6OrigWizardPersist = $script:BcWizardPersistHandler
    $t6OrigPersist = $script:BcOptionsPersistHandler
    $t6OrigRuntime = $script:BcOptionsRuntimeApplyHandler
    $t6OrigOptNotify = $script:BcOptionsNotifyHandler
    $t6OrigClipboard = $script:BcOptionsClipboardHandler
    $t6OrigProcStart = $script:BcOptionsProcessStartHandler
    $t6OrigSaveSettings = $script:BcUiSaveSettingsHandler
    $t6OrigStopStarter = $script:BcUiMonitorStopStarter
    $t6OrigRestartStarter = $script:BcUiMonitorRestartStarter
    $t6OrigWorkAreas = $script:BcUiWorkAreasProvider
    $t6OrigUiState = $script:UiState
    $t6OrigUiWindow = $script:UiWindow
    $t6OrigActive = $script:ActiveJob
    $t6OrigWizardOwned = $script:BcUiWizardOwnedJobId
    $t6Click = { param($b) $b.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Button]::ClickEvent))) }
    $t6DynamicButtons = {
        param($Page)
        $found = @()
        foreach ($d in @(Get-UiDescendants -Node $Page)) {
            if ($d -is [System.Windows.Controls.Button]) { $found += $d }
        }
        return $found
    }
    try {
        $t6WizardWin = Read-BcXamlFile -Path (Join-Path $root 'product\app\ui\wizard.xaml')
        $t6OptionsWin = Read-BcXamlFile -Path (Join-Path $root 'product\app\ui\options.xaml')
        $script:UiWindows += $t6WizardWin
        $script:UiWindows += $t6OptionsWin
        $t6Snap = [pscustomobject]@{
            Key = 'stopped'; Title = '已停止'; State = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDiskNumber = 2; cacheDataBytes = [int64]34359738368 }
            TotalRamBytes = [int64](512GB); FreeRamBytes = [int64](256GB); UsedRamBytes = [int64](256GB)
            DriverVersion = '1.2.3-smoke'; TestSigning = $true; ResizeJournalInterrupted = $false
            Disks = @(
                [pscustomobject]@{ Number = 0; FriendlyName = 'SystemDisk'; BusType = 'NVMe'; Size = [int64](500GB); IsSystem = $true; IsBoot = $true; IsOffline = $false; IsReadOnly = $false; Volumes = @([pscustomobject]@{ DriveLetter = 'C'; Label = 'System'; Size = [int64](500GB) }) }
                [pscustomobject]@{ Number = 1; FriendlyName = 'DataHDD'; BusType = 'SATA'; Size = [int64](4TB); IsSystem = $false; IsBoot = $false; IsOffline = $false; IsReadOnly = $false; Volumes = @([pscustomobject]@{ DriveLetter = 'F'; Label = 'Data'; Size = [int64](4TB) }) }
                [pscustomobject]@{ Number = 2; FriendlyName = 'CacheSSD'; BusType = 'SATA'; Size = [int64](512GB); IsSystem = $false; IsBoot = $false; IsOffline = $false; IsReadOnly = $false; Volumes = @([pscustomobject]@{ DriveLetter = 'G'; Label = 'Cache'; Size = [int64](512GB) }) }
                [pscustomobject]@{ Number = 3; FriendlyName = 'OfflineSSD'; BusType = 'SATA'; Size = [int64](256GB); IsSystem = $false; IsBoot = $false; IsOffline = $true; IsReadOnly = $false; Volumes = @() }
                [pscustomobject]@{ Number = 4; FriendlyName = 'ReadOnlySSD'; BusType = 'SATA'; Size = [int64](256GB); IsSystem = $false; IsBoot = $false; IsOffline = $false; IsReadOnly = $true; Volumes = @() }
            )
            TargetCandidates = $null; CacheCandidates = $null
        }
        $t6Settings = Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'max'; SampleIntervalMs = 1000; ChartWindowSeconds = 120; RememberWindow = $true; Window = [pscustomobject]@{ Left = 120; Top = 90; Width = 1200; Height = 760 } })
        $script:T6SmokeJobs = New-Object System.Collections.ArrayList
        $script:T6SmokeComplete = 0; $script:T6SmokeFinal = 0; $script:T6SmokeConsent = 0
        $script:T6SmokeFinalAnswer = $false; $script:T6SmokeConsentAnswer = $true
        $script:T6SmokeNotices = New-Object System.Collections.ArrayList
        $script:T6SmokePersist = New-Object System.Collections.ArrayList
        $script:T6SmokeWizardPersist = New-Object System.Collections.ArrayList
        $script:T6SmokeApplied = New-Object System.Collections.ArrayList
        $script:T6SmokeLaunch = New-Object System.Collections.ArrayList
        $script:T6SmokeClip = ''
        $script:BcWizardJobStarter = { param($Kind, $Arguments) $j = [pscustomobject]@{ Id = ('job-smoke-' + $script:T6SmokeJobs.Count); Kind = $Kind; Type = $Kind; Operation = $Kind; Script = 'install.ps1'; Arguments = @($Arguments); LogPath = 'C:\fake\smoke.log'; TailText = ''; AsyncState = [hashtable]::Synchronized(@{ Done = $false; Tail = ''; Result = $null; Error = '' }) }; [void]$script:T6SmokeJobs.Add($j); return $j }
        $script:BcWizardJobCompleter = { param($Job, $Result) $script:T6SmokeComplete = [int]$script:T6SmokeComplete + 1 }
        $script:BcWizardFinalConfirmHandler = { param($w) $script:T6SmokeFinal = [int]$script:T6SmokeFinal + 1; return [bool]$script:T6SmokeFinalAnswer }
        $script:BcWizardConsentHandler = { param($w, $ActionText) $script:T6SmokeConsent = [int]$script:T6SmokeConsent + 1; return [bool]$script:T6SmokeConsentAnswer }
        $script:BcWizardRetryConfirmHandler = { param($w) return $true }
        $script:BcWizardCleanupHandler = { param($w) }
        $script:BcWizardRebootHandler = { param($w) }
        $script:BcWizardNotifyHandler = { param($Message) [void]$script:T6SmokeNotices.Add([string]$Message) }
        $script:BcWizardPersistHandler = { param($Settings) [void]$script:T6SmokeWizardPersist.Add($Settings) }
        $script:BcOptionsPersistHandler = { param($Settings) [void]$script:T6SmokePersist.Add($Settings) }
        $script:BcOptionsRuntimeApplyHandler = { param($Settings) [void]$script:T6SmokeApplied.Add($Settings) }
        $script:BcOptionsNotifyHandler = { param($Message) [void]$script:T6SmokeNotices.Add([string]$Message) }
        $script:BcOptionsClipboardHandler = { param($Text) $script:T6SmokeClip = [string]$Text }
        $script:BcOptionsProcessStartHandler = { param($FilePath, $ArgumentList) [void]$script:T6SmokeLaunch.Add([pscustomobject]@{ FilePath = [string]$FilePath; ArgumentList = [string]$ArgumentList }) }

        # --- Wizard UI flow: real controls, event wiring, dynamic progress controls ---
        $wm = Initialize-BcWizardModel -Mode 'install' -Window $t6WizardWin -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
        Assert-UiSmoke ($null -ne $wm -and $wm.Step -eq 1 -and $wm.Status -eq 'editing') 'Task6 smoke: wizard model not initialized'
        Attach-BcWizardWindow -Wizard $wm -Window $t6WizardWin
        $t6CmbTarget = Find-UiNamedControl $t6WizardWin 'CmbWizardTarget'
        $t6LstCache = Find-UiNamedControl $t6WizardWin 'LstWizardCacheDisks'
        $t6LstSteps = Find-UiNamedControl $t6WizardWin 'LstWizardSteps'
        $t6TxtCap = Find-UiNamedControl $t6WizardWin 'TxtWizardCapacity'
        $t6Slider = Find-UiNamedControl $t6WizardWin 'SliderWizardCapacity'
        $t6BtnMax = Find-UiNamedControl $t6WizardWin 'BtnWizardMax'
        $t6BtnNext = Find-UiNamedControl $t6WizardWin 'BtnWizardNext'
        $t6BtnBack = Find-UiNamedControl $t6WizardWin 'BtnWizardBack'
        $t6BtnSubmit = Find-UiNamedControl $t6WizardWin 'BtnWizardSubmit'
        $t6BtnCancel = Find-UiNamedControl $t6WizardWin 'BtnWizardCancel'
        $t6ChkWipe = Find-UiNamedControl $t6WizardWin 'ChkWipeConsent'
        $t6Summary = Find-UiNamedControl $t6WizardWin 'TxtWizardSummary'
        $t6TxtError = Find-UiNamedControl $t6WizardWin 'TxtWizardError'
        $t6TxtNote = Find-UiNamedControl $t6WizardWin 'TxtWizardTargetNote'
        $t6TxtRange = Find-UiNamedControl $t6WizardWin 'TxtWizardRange'
        $t6TxtDetail = Find-UiNamedControl $t6WizardWin 'TxtWizardDetail'
        $t6TxtLog = Find-UiNamedControl $t6WizardWin 'TxtWizardLog'
        $t6PageTarget = Find-UiNamedControl $t6WizardWin 'WizardPageTarget'
        $t6PageCache = Find-UiNamedControl $t6WizardWin 'WizardPageCache'
        $t6PageConfirm = Find-UiNamedControl $t6WizardWin 'WizardPageConfirm'
        $t6PageProgress = Find-UiNamedControl $t6WizardWin 'WizardPageProgress'
        Assert-UiSmoke ($t6WizardWin.Title -like '*创建*' -and $t6PageTarget.Visibility -eq [System.Windows.Visibility]::Visible -and $t6PageCache.Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task6 smoke: wizard initial title/pages wrong'
        Assert-UiSmoke ($t6CmbTarget.Items.Count -eq 1 -and $t6CmbTarget.SelectedIndex -eq -1 -and $t6LstSteps.SelectedIndex -eq 0 -and -not $t6BtnNext.IsEnabled -and -not $t6BtnSubmit.IsEnabled) ('Task6 smoke: initial target/step/button state wrong: cmb=' + $t6CmbTarget.Items.Count + '/' + $t6CmbTarget.SelectedIndex + ' next=' + $t6BtnNext.IsEnabled)
        $t6CmbTarget.SelectedIndex = 0
        Assert-UiSmoke ($wm.SelectedTargetLetter -eq 'F' -and $t6BtnNext.IsEnabled -and $t6LstCache.Items.Count -eq 3 -and $t6TxtNote.Text -like '*F:*' -and $t6TxtNote.Text -like '*4.00 TB*') ('Task6 smoke: target selection event/note wrong: ' + $wm.SelectedTargetLetter + ' items=' + $t6LstCache.Items.Count + ' next=' + $t6BtnNext.IsEnabled + ' note=' + $t6TxtNote.Text)
        & $t6Click $t6BtnNext
        Assert-UiSmoke ($wm.Step -eq 2 -and $t6PageCache.Visibility -eq [System.Windows.Visibility]::Visible -and $t6PageTarget.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t6LstSteps.SelectedIndex -eq 1 -and $t6LstCache.SelectedIndex -eq -1) 'Task6 smoke: Next click did not enter cache page cleanly'
        $t6LstCache.SelectedIndex = 1
        Assert-UiSmoke ($null -eq $wm.SelectedCache -and $t6TxtError.Text -like '*离线*' -and -not $t6BtnNext.IsEnabled) ('Task6 smoke: offline cache selection not rejected in UI: ' + $t6TxtError.Text)
        $t6LstCache.SelectedIndex = 0
        Assert-UiSmoke ($wm.SelectedCacheDisk -eq 2 -and $t6BtnNext.IsEnabled -and $t6BtnMax.IsEnabled -and [math]::Abs($t6Slider.Minimum - 0.25) -lt 0.001 -and $t6Slider.Maximum -gt 32.0 -and $t6TxtRange.Text -like '*0.25*' -and $t6TxtDetail.Text -like '*索引常驻*') ('Task6 smoke: valid cache selection did not sync capacity UI: ' + $t6Slider.Minimum + '..' + $t6Slider.Maximum + ' / ' + $t6TxtRange.Text)
        $t6TxtCap.Text = '16'
        Assert-UiSmoke ($wm.CapacityState.Valid -and [int64]$wm.CapacityState.DataBytes -eq [int64](16GB) -and [math]::Abs($t6Slider.Value - 16.0) -lt 0.01) ('Task6 smoke: capacity text event not wired: ' + $t6TxtCap.Text + ' slider=' + $t6Slider.Value)
        $t6TxtCap.Text = '0.1'
        Assert-UiSmoke (-not $wm.CapacityState.Valid -and -not $t6BtnNext.IsEnabled -and $t6TxtDetail.Text -like '*0.25*') ('Task6 smoke: invalid capacity UI not blocked: ' + $t6TxtDetail.Text)
        & $t6Click $t6BtnMax
        Assert-UiSmoke ($wm.CapacityState.Valid -and $wm.CapacityState.IsMax -and $t6BtnNext.IsEnabled) 'Task6 smoke: Max button click failed'
        $t6Slider.Value = 24.0
        Assert-UiSmoke ($t6TxtCap.Text -eq '24.00' -and $wm.CapacityText -eq '24.00' -and [int64]$wm.CapacityState.DataBytes -eq [int64](24GB)) ('Task6 smoke: slider event not wired: ' + $t6TxtCap.Text)
        & $t6Click $t6BtnNext
        Assert-UiSmoke ($wm.Step -eq 3 -and $t6PageConfirm.Visibility -eq [System.Windows.Visibility]::Visible -and $t6LstSteps.SelectedIndex -eq 2 -and $t6Summary.Text -like '*F:*' -and $t6Summary.Text -like '*磁盘 2*' -and $t6Summary.Text -like '*24.00 GiB*' -and -not $t6ChkWipe.IsChecked -and -not $t6BtnSubmit.IsEnabled) ('Task6 smoke: confirm page state/summary wrong: ' + $t6Summary.Text)
        $t6ChkWipe.IsChecked = $true
        Assert-UiSmoke ($wm.WipeConsent -and $t6BtnSubmit.IsEnabled) 'Task6 smoke: wipe consent checked event not wired'
        $t6ChkWipe.IsChecked = $false
        Assert-UiSmoke (-not $wm.WipeConsent -and -not $t6BtnSubmit.IsEnabled) 'Task6 smoke: wipe consent unchecked event not wired'
        & $t6Click $t6BtnBack
        Assert-UiSmoke ($wm.Step -eq 2 -and $t6PageCache.Visibility -eq [System.Windows.Visibility]::Visible -and $t6BtnNext.IsEnabled -and $t6BtnSubmit.IsEnabled -eq $false) 'Task6 smoke: Back click failed'
        & $t6Click $t6BtnNext
        $t6ChkWipe.IsChecked = $true
        Assert-UiSmoke ($t6BtnSubmit.IsEnabled) 'Task6 smoke: submit should be enabled with consent'
        $script:T6SmokeFinalAnswer = $false; $t6BeforeJobs = $script:T6SmokeJobs.Count
        & $t6Click $t6BtnSubmit
        Assert-UiSmoke ($script:T6SmokeJobs.Count -eq $t6BeforeJobs -and $wm.FinalConfirmDeclined -and $wm.Step -eq 3 -and $script:T6SmokeFinal -ge 1) 'Task6 smoke: final confirm cancel must create zero jobs and stay'
        $script:T6SmokeFinalAnswer = $true; $script:T6SmokeConsentAnswer = $false
        & $t6Click $t6BtnSubmit
        Assert-UiSmoke ($script:T6SmokeJobs.Count -eq $t6BeforeJobs -and $wm.ConsentDeclined -and $wm.Step -eq 3) 'Task6 smoke: consent decline must create zero jobs'
        $script:T6SmokeConsentAnswer = $true
        & $t6Click $t6BtnSubmit
        Assert-UiSmoke ($script:T6SmokeJobs.Count -eq ($t6BeforeJobs + 1) -and $wm.Status -eq 'running' -and $wm.Step -eq 4 -and $t6PageProgress.Visibility -eq [System.Windows.Visibility]::Visible -and $t6LstSteps.SelectedIndex -eq 3) 'Task6 smoke: submit click did not enter progress page'
        Assert-UiSmoke ($script:T6SmokeWizardPersist.Count -eq 1 -and [int64]$t6Settings.LastCapacityBytes -eq [int64](24GB) -and [int64]$wm.Settings.LastCapacityBytes -eq [int64](24GB)) ('Task6 smoke: wizard submit must persist chosen last capacity: calls=' + $script:T6SmokeWizardPersist.Count + ' original=' + [int64]$t6Settings.LastCapacityBytes)
        $t6Job1 = $script:T6SmokeJobs[$t6BeforeJobs]
        Assert-UiSmoke ($t6Job1.Kind -eq 'install' -and (@($t6Job1.Arguments) -join '|') -eq '-CacheDiskNumber|2|-TargetDriveLetter|F|-CacheBytes|25769803776' -and [string]$script:BcUiWizardOwnedJobId -eq [string]$t6Job1.Id -and $script:ActiveJob -eq $t6Job1) ('Task6 smoke: submitted args/ownership mismatch: ' + (@($t6Job1.Arguments) -join '|') + ' owned=' + $script:BcUiWizardOwnedJobId)
        $t6ProgressTitle = $null; $t6ProgressState = $null; $t6Dyn = @{}
        foreach ($d in @(Get-UiDescendants -Node $t6PageProgress)) {
            if ($d -is [System.Windows.Controls.TextBlock] -and $d.Name -eq 'TxtWizardProgressHeading') { $t6ProgressTitle = $d }
            if ($d -is [System.Windows.Controls.TextBlock] -and $d.Name -eq 'TxtWizardProgressState') { $t6ProgressState = $d }
            if ($d -is [System.Windows.Controls.Button]) { $t6Dyn[[string]$d.Name] = $d }
        }
        Assert-UiSmoke ($null -ne $t6ProgressTitle -and $null -ne $t6ProgressState -and $t6Dyn.ContainsKey('BtnWizardRetry') -and $t6Dyn.ContainsKey('BtnWizardCleanup') -and $t6Dyn.ContainsKey('BtnWizardRebootNow') -and $t6Dyn.ContainsKey('BtnWizardFinish') -and $t6Dyn.ContainsKey('BtnWizardLogs')) ('Task6 smoke: dynamic progress controls missing: ' + (@($t6Dyn.Keys) -join ','))
        foreach ($k in @('BtnWizardRetry','BtnWizardCleanup','BtnWizardRebootNow','BtnWizardFinish','BtnWizardLogs')) {
            $b = $t6Dyn[$k]
            Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([System.Windows.Automation.AutomationProperties]::GetName($b)) -and $null -ne $b.ToolTip -and -not [string]::IsNullOrWhiteSpace([string]$b.ToolTip) -and $b.TabIndex -ge 0) ("Task6 smoke: dynamic button accessibility missing: $k")
            Assert-UiSmoke (-not $b.IsEnabled) ("Task6 smoke: running-state button should be disabled: $k")
        }
        Assert-UiSmoke ($t6TxtLog.IsReadOnly -and $t6TxtLog.Text -like '*正在启动*') ('Task6 smoke: progress log initial state wrong: ' + $t6TxtLog.Text)
        $t6Job1.AsyncState['Tail'] = "[1/4] 准备缓存盘`n[2/4] 写入缓存文件`n[3/4] 格式化 37%"
        [void](Invoke-BcWizardProgressTick -Wizard $wm)
        Assert-UiSmoke ($t6TxtLog.Text -like '*格式化 37%*' -and $t6TxtLog.Text -like '*准备缓存盘*' -and $t6ProgressState.Text -like '*进行中*') ('Task6 smoke: progress tail not presented: ' + $t6TxtLog.Text + ' / ' + $t6ProgressState.Text)
        $t6Job1.AsyncState['Done'] = $true
        $t6Job1.AsyncState['Result'] = [pscustomobject]@{ ok = $true; type = 'install'; rebootRequired = $true; message = '安装完成，请重启电脑' }
        [void](Invoke-BcWizardProgressTick -Wizard $wm)
        Assert-UiSmoke ($wm.Status -eq 'pending_reboot' -and $script:T6SmokeComplete -eq 1 -and $t6Dyn['BtnWizardRebootNow'].IsEnabled -and $t6Dyn['BtnWizardFinish'].IsEnabled -and -not $t6Dyn['BtnWizardRetry'].IsEnabled -and -not $t6Dyn['BtnWizardCleanup'].IsEnabled -and $t6Dyn['BtnWizardLogs'].IsEnabled -and $t6ProgressState.Text -like '*重启*' -and $t6BtnCancel.IsEnabled) ('Task6 smoke: pending_reboot controls wrong: state=' + $t6ProgressState.Text + ' finish=' + $t6Dyn['BtnWizardFinish'].IsEnabled + ' cancel=' + $t6BtnCancel.IsEnabled)
        $t6BtnCancelBefore = $t6BtnCancel.IsEnabled
        & $t6Click $t6Dyn['BtnWizardRebootNow']
        Assert-UiSmoke ($wm.RebootRequested -eq $true) 'Task6 smoke: reboot button not wired'
        & $t6Click $t6Dyn['BtnWizardLogs']
        Assert-UiSmoke ($script:T6SmokeLaunch.Count -ge 1 -and $script:T6SmokeLaunch[0].FilePath -like '*explorer.exe*') ('Task6 smoke: progress logs button not wired: ' + ($script:T6SmokeLaunch | ConvertTo-Json -Compress -Depth 3))
        & $t6Click $t6Dyn['BtnWizardFinish']
        Assert-UiSmoke ($wm.Status -eq 'closed' -and $wm.CloseRequested -eq $true) 'Task6 smoke: finish button not wired'

        # cancel path from a fresh wizard creates zero jobs
        $wmCancel = Initialize-BcWizardModel -Mode 'install' -Window $t6WizardWin -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot)
        Attach-BcWizardWindow -Wizard $wmCancel -Window $t6WizardWin
        $t6JobsBeforeCancel = $script:T6SmokeJobs.Count
        & $t6Click $t6BtnCancel
        Assert-UiSmoke ($wmCancel.Status -eq 'closed' -and $wmCancel.CloseRequested -eq $true -and $wmCancel.CancelRequested -eq $true -and $script:T6SmokeJobs.Count -eq $t6JobsBeforeCancel) 'Task6 smoke: cancel not wired or created a job'

        # reconfigure wizard presents edited wording and prefilled selection
        $wmRc = Initialize-BcWizardModel -Mode 'reconfigure' -Window $t6WizardWin -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot) -Prefill ([pscustomobject]@{ targetDriveLetter = 'F'; cacheDiskNumber = 2; cacheDataBytes = [int64]34359738368 })
        Attach-BcWizardWindow -Wizard $wmRc -Window $t6WizardWin
        Assert-UiSmoke ($t6WizardWin.Title -like '*重新配置*' -and $wmRc.SelectedTargetLetter -eq 'F' -and $wmRc.SelectedCacheDisk -eq 2 -and $t6CmbTarget.SelectedIndex -eq 0 -and $t6LstCache.SelectedIndex -eq 0 -and $t6TxtCap.Text -in @('32.00','32') -and $t6BtnNext.IsEnabled) ('Task6 smoke: reconfigure prefill UI wrong: title=' + $t6WizardWin.Title + ' cap=' + $t6TxtCap.Text)

        # persistence failure after submit must be visible in the real progress page while the accepted job continues
        $t6PrevWizardPersistHook = $script:BcWizardPersistHandler
        $script:BcWizardPersistHandler = { param($Settings) throw 'simulated disk-full persistence failure' }
        $wmPf = Initialize-BcWizardModel -Mode 'install' -Window $t6WizardWin -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot)
        Attach-BcWizardWindow -Wizard $wmPf -Window $t6WizardWin
        $t6CmbTarget.SelectedIndex = 0
        & $t6Click $t6BtnNext
        $t6LstCache.SelectedIndex = 0
        & $t6Click $t6BtnMax
        & $t6Click $t6BtnNext
        $t6ChkWipe.IsChecked = $true
        $t6JobsBeforePf = $script:T6SmokeJobs.Count
        $script:T6SmokeFinalAnswer = $true; $script:T6SmokeConsentAnswer = $true
        & $t6Click $t6BtnSubmit
        $t6PfJob = $wmPf.Job
        $t6PfState = $wmPf.UiControls['TxtWizardProgressState']
        $t6PfInTree = $false
        if ($null -ne $t6PfState) { foreach ($d in @(Get-UiDescendants -Node $t6PageProgress)) { if ([object]::ReferenceEquals($d, $t6PfState)) { $t6PfInTree = $true } } }
        Assert-UiSmoke ($script:T6SmokeJobs.Count -eq ($t6JobsBeforePf + 1) -and $wmPf.Status -eq 'running' -and -not $wmPf.CancelRequested -and -not $wmPf.CloseRequested -and [string]$wmPf.PersistError -like '*simulated disk-full*' -and $t6PfInTree -and $t6PfState.Text -like '*容量偏好未能保存*' -and $t6PfState.Text -like '*simulated disk-full*' -and $t6PfState.Text -like '*本次任务继续*') ('Task6 smoke: persistence failure warning not visible while running: status=' + $wmPf.Status + ' err=' + $wmPf.PersistError + ' inTree=' + $t6PfInTree + ' text=[' + $(if ($null -ne $t6PfState) { $t6PfState.Text } else { '<null>' }) + ']')
        $t6PfJob.AsyncState['Done'] = $true
        $t6PfJob.AsyncState['Result'] = [pscustomobject]@{ ok = $true; type = 'install'; rebootRequired = $true; message = '模拟持久化任务完成' }
        [void](Invoke-BcWizardProgressTick -Wizard $wmPf)
        Assert-UiSmoke ($wmPf.Status -eq 'pending_reboot' -and $t6PfState.Text -like '*容量偏好未能保存*' -and $t6PfState.Text -like '*模拟持久化任务完成*') ('Task6 smoke: persistence warning lost after completion: ' + $t6PfState.Text)
        $script:BcWizardPersistHandler = $t6PrevWizardPersistHook
        $t6Settings.LastCapacityBytes = [int64](24GB)

        # --- Options UI flow: tabs, working copy, apply/cancel/reset, metadata actions ---
        $t6Meta = [pscustomobject]@{ Done = $true; Error = ''; LogDir = 'C:\fake\logs'; LatestLog = 'C:\fake\logs\latest.log'; ProductVersion = '1.0.2-smoke'; DocsPath = 'C:\fake\README.txt' }
        $om = Initialize-BcOptionsModel -Window $t6OptionsWin -Settings $t6Settings -Snapshot $t6Snap -AppRoot (Get-BcUiAppRoot) -Metadata $t6Meta
        Attach-BcOptionsWindow -Options $om -Window $t6OptionsWin
        $t6Nav = Find-UiNamedControl $t6OptionsWin 'OptionsNav'
        $t6PnlGen = Find-UiNamedControl $t6OptionsWin 'PnlOptionGeneral'
        $t6PnlMon = Find-UiNamedControl $t6OptionsWin 'PnlOptionMonitor'
        $t6PnlLog = Find-UiNamedControl $t6OptionsWin 'PnlOptionLogs'
        $t6PnlAbt = Find-UiNamedControl $t6OptionsWin 'PnlOptionAbout'
        $t6CmbCapMode = Find-UiNamedControl $t6OptionsWin 'CmbDefaultCapacity'
        $t6CmbSample = Find-UiNamedControl $t6OptionsWin 'CmbSampleInterval'
        $t6CmbChart = Find-UiNamedControl $t6OptionsWin 'CmbChartWindow'
        $t6ChkRemember = Find-UiNamedControl $t6OptionsWin 'ChkRememberWindow'
        $t6BtnReset = Find-UiNamedControl $t6OptionsWin 'BtnResetOptions'
        $t6TxtLogDir = Find-UiNamedControl $t6OptionsWin 'TxtLogDir'
        $t6TxtAbout = Find-UiNamedControl $t6OptionsWin 'TxtAbout'
        $t6BtnCopy = Find-UiNamedControl $t6OptionsWin 'BtnCopyLogDir'
        $t6BtnOpenDir = Find-UiNamedControl $t6OptionsWin 'BtnOpenLogDir'
        $t6BtnOpenLatest = Find-UiNamedControl $t6OptionsWin 'BtnOpenLatestLog'
        $t6BtnOptApply = Find-UiNamedControl $t6OptionsWin 'BtnOptionsApply'
        $t6BtnOptCancel = Find-UiNamedControl $t6OptionsWin 'BtnOptionsCancel'
        $t6BtnOptOk = Find-UiNamedControl $t6OptionsWin 'BtnOptionsOk'
        Assert-UiSmoke ($t6PnlGen.Visibility -eq [System.Windows.Visibility]::Visible -and $t6PnlMon.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t6PnlLog.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t6PnlAbt.Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task6 smoke: options initial panels wrong'
        Assert-UiSmoke ($t6CmbCapMode.SelectedIndex -eq 0 -and $t6CmbSample.SelectedIndex -eq 0 -and $t6CmbChart.SelectedIndex -eq 1 -and $t6ChkRemember.IsChecked -eq $true) ('Task6 smoke: options initial control values wrong: ' + $t6CmbCapMode.SelectedIndex + '/' + $t6CmbSample.SelectedIndex + '/' + $t6CmbChart.SelectedIndex)
        Assert-UiSmoke ($t6BtnOptApply.IsEnabled -and $t6BtnOptOk.IsEnabled -and $t6BtnOptCancel.IsEnabled -and $t6BtnReset.IsEnabled -and $t6TxtLogDir.IsReadOnly -and $t6TxtLogDir.Text -eq 'C:\fake\logs' -and $t6BtnCopy.IsEnabled -and $t6BtnOpenDir.IsEnabled -and $t6BtnOpenLatest.IsEnabled) 'Task6 smoke: options button/read-only/log states wrong'
        Assert-UiSmoke ($t6TxtAbout.Text -like '*1.0.2-smoke*' -and $t6TxtAbout.Text -like '*1.2.3-smoke*' -and $t6TxtAbout.Text -like '*测试签名*' -and $t6TxtAbout.Text -like '*已开启*') ('Task6 smoke: about text missing metadata: ' + $t6TxtAbout.Text)
        $t6DocsBtn = $null
        foreach ($d in @(Get-UiDescendants -Node $t6PnlAbt)) { if ($d -is [System.Windows.Controls.Button] -and $d.Name -eq 'BtnOpenDocs') { $t6DocsBtn = $d } }
        Assert-UiSmoke ($null -ne $t6DocsBtn -and $t6DocsBtn.IsEnabled -and -not [string]::IsNullOrWhiteSpace([System.Windows.Automation.AutomationProperties]::GetName($t6DocsBtn)) -and -not [string]::IsNullOrWhiteSpace([string]$t6DocsBtn.ToolTip) -and $t6DocsBtn.TabIndex -ge 0) 'Task6 smoke: docs button missing/inaccessible/disabled'
        $t6Nav.SelectedIndex = 1
        Assert-UiSmoke ($t6PnlMon.Visibility -eq [System.Windows.Visibility]::Visible -and $t6PnlGen.Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task6 smoke: options nav to monitor failed'
        $t6CmbSample.SelectedIndex = 2
        $t6CmbChart.SelectedIndex = 2
        Assert-UiSmoke ($om.Settings.SampleIntervalMs -eq 5000 -and $om.Settings.ChartWindowSeconds -eq 300 -and $t6Settings.SampleIntervalMs -eq 1000 -and $script:T6SmokePersist.Count -eq 0) ('Task6 smoke: monitor combos must edit working copy only: ' + $om.Settings.SampleIntervalMs + '/' + $om.Settings.ChartWindowSeconds)
        $t6Nav.SelectedIndex = 0
        $t6CmbCapMode.SelectedIndex = 1
        $t6ChkRemember.IsChecked = $false
        Assert-UiSmoke ($om.Settings.DefaultCapacityMode -eq '32gib' -and $om.Settings.RememberWindow -eq $false -and $script:T6SmokePersist.Count -eq 0) 'Task6 smoke: general controls edit failed or persisted early'
        & $t6Click $t6BtnOptApply
        Assert-UiSmoke ($script:T6SmokePersist.Count -eq 1 -and $script:T6SmokeApplied.Count -eq 1 -and $om.AppliedCount -eq 1 -and $om.Result -eq $script:T6SmokePersist[0] -and $om.Original.SampleIntervalMs -eq 5000 -and $om.Original.ChartWindowSeconds -eq 300 -and $om.Original.DefaultCapacityMode -eq '32gib' -and $om.Original.RememberWindow -eq $false -and [int64]$script:T6SmokePersist[0].LastCapacityBytes -eq [int64](24GB) -and [int64]$t6Settings.LastCapacityBytes -eq [int64](24GB) -and -not $om.CloseRequested) ('Task6 smoke: Apply button wiring wrong: persists=' + $script:T6SmokePersist.Count + ' applied=' + $script:T6SmokeApplied.Count + ' appliedCount=' + $om.AppliedCount + ' last=' + [int64]$script:T6SmokePersist[0].LastCapacityBytes + ' sourceLast=' + [int64]$t6Settings.LastCapacityBytes)
        $t6CmbSample.SelectedIndex = 0
        & $t6Click $t6BtnOptApply
        Assert-UiSmoke ($script:T6SmokePersist.Count -eq 2 -and $om.Original.SampleIntervalMs -eq 1000 -and $om.Settings.SampleIntervalMs -eq 1000) 'Task6 smoke: second Apply failed'
        & $t6Click $t6BtnReset
        Assert-UiSmoke ($om.Settings.SampleIntervalMs -eq 1000 -and $om.Settings.ChartWindowSeconds -eq 120 -and $om.Settings.DefaultCapacityMode -eq 'max' -and $om.Settings.RememberWindow -eq $true -and $t6CmbSample.SelectedIndex -eq 0 -and $t6CmbChart.SelectedIndex -eq 1 -and $t6CmbCapMode.SelectedIndex -eq 0 -and $t6ChkRemember.IsChecked -eq $true -and $script:T6SmokePersist.Count -eq 2) 'Task6 smoke: Reset button/defaults UI wrong'
        & $t6Click $t6BtnCopy
        Assert-UiSmoke ($script:T6SmokeClip -eq 'C:\fake\logs') 'Task6 smoke: copy log dir button failed: ' + $script:T6SmokeClip
        $t6LaunchesBefore = $script:T6SmokeLaunch.Count
        & $t6Click $t6BtnOpenDir
        & $t6Click $t6BtnOpenLatest
        & $t6Click $t6DocsBtn
        Assert-UiSmoke ($script:T6SmokeLaunch.Count -eq ($t6LaunchesBefore + 3) -and $script:T6SmokeLaunch[$t6LaunchesBefore].FilePath -like '*explorer.exe*' -and $script:T6SmokeLaunch[$t6LaunchesBefore].ArgumentList -eq 'C:\fake\logs' -and $script:T6SmokeLaunch[$t6LaunchesBefore + 1].FilePath -eq 'C:\fake\logs\latest.log' -and $script:T6SmokeLaunch[$t6LaunchesBefore + 2].FilePath -eq 'C:\fake\README.txt') 'Task6 smoke: log/docs launch buttons mismatch'
        $t6Nav.SelectedIndex = 3
        Assert-UiSmoke ($t6PnlAbt.Visibility -eq [System.Windows.Visibility]::Visible) 'Task6 smoke: options nav to about failed'
        $t6Nav.SelectedIndex = 2
        Assert-UiSmoke ($t6PnlLog.Visibility -eq [System.Windows.Visibility]::Visible) 'Task6 smoke: options nav to logs failed'
        & $t6Click $t6BtnOptCancel
        Assert-UiSmoke ($om.Result -eq $null -and $om.CancelRequested -and $om.CloseRequested -and $script:T6SmokePersist.Count -eq 2) 'Task6 smoke: Cancel button wrong or persisted'

        # options OK applies and requests close; runtime hook never invoked on persistence failure
        $om2 = Initialize-BcOptionsModel -Window $t6OptionsWin -Settings $t6Settings -Snapshot $t6Snap -AppRoot (Get-BcUiAppRoot) -Metadata $t6Meta
        Attach-BcOptionsWindow -Options $om2 -Window $t6OptionsWin
        $t6CmbSample.SelectedIndex = 1
        & $t6Click $t6BtnOptOk
        Assert-UiSmoke ($script:T6SmokePersist.Count -eq 3 -and $script:T6SmokeApplied.Count -eq 3 -and $om2.CloseRequested -and $om2.Result.SampleIntervalMs -eq 2000) 'Task6 smoke: OK button should apply+close'
        $om3 = Initialize-BcOptionsModel -Window $t6OptionsWin -Settings $t6Settings -Snapshot $t6Snap -AppRoot (Get-BcUiAppRoot) -Metadata $t6Meta
        Attach-BcOptionsWindow -Options $om3 -Window $t6OptionsWin
        $script:BcOptionsPersistHandler = { param($Settings) throw 'simulated disk full' }
        $t6AppliedBeforeFail = $script:T6SmokeApplied.Count
        $t6CmbSample.SelectedIndex = 2
        & $t6Click $t6BtnOptApply
        Assert-UiSmoke ($script:T6SmokeApplied.Count -eq $t6AppliedBeforeFail -and -not [string]::IsNullOrWhiteSpace([string]$om3.PersistError) -and $om3.CloseRequested -eq $false -and $om3.Original.SampleIntervalMs -eq 1000) ('Task6 smoke: persist failure UI wrong: err=' + $om3.PersistError)

        # --- ui-app integration helpers: runtime options apply + geometry + monitor restart async planning ---
        $t6SampleObj = [pscustomobject]@{ Time = [datetime]::UtcNow; ReadCount = [int64]42 }
        $t6Ui = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
        for ($i = 0; $i -lt 330; $i++) { [void]$t6Ui.HitPoints.Add(1.0); [void]$t6Ui.ReadPoints.Add(2.0); [void]$t6Ui.WritePoints.Add(3.0) }
        $t6Ui.LastSnapshot = $t6Snap; $t6Ui.LastProcessedSample = $t6SampleObj
        $t6OldMon = [pscustomobject]@{ Name = 'old'; Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
        $t6Ui.Monitor = $t6OldMon
        $t6ActiveSentinel = [pscustomobject]@{ Id = 'job-untouched'; Kind = 'resize' }
        $script:UiState = $t6Ui; $script:ActiveJob = $t6ActiveSentinel; $script:UiWindow = $null
        $script:T6SmokeStopCalls = 0; $script:T6SmokeRestartArgs = $null
        $script:BcUiMonitorStopStarter = { param($Monitor) $script:T6SmokeStopCalls = [int]$script:T6SmokeStopCalls + 1; return [pscustomobject]@{ Completed = $true; Handle = $null; PowerShell = $null; Monitor = $Monitor } }
        $script:BcUiMonitorRestartStarter = { param($LibDir, $IntervalMs, $SnapshotTicks) $script:T6SmokeRestartArgs = @($LibDir, $IntervalMs, $SnapshotTicks); return [pscustomobject]@{ Name = 'new'; Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) } }
        $t6NewSettings = Merge-BcUiSettings -Object ([pscustomobject]@{ SampleIntervalMs = 2000; ChartWindowSeconds = 300; DefaultCapacityMode = '32gib'; RememberWindow = $true })
        [void](Invoke-BcUiOptionsApplied -Options $t6NewSettings -Window $null -State $t6Ui)
        Assert-UiSmoke ($t6Ui.ChartWindowSeconds -eq 300 -and $t6Ui.SampleIntervalMs -eq 2000 -and $t6Ui.HitPoints.Count -eq 300 -and $t6Ui.ReadPoints.Count -eq 300 -and $t6Ui.WritePoints.Count -eq 300) ('Task6 smoke: options applied state/chart trimming wrong: ' + $t6Ui.ChartWindowSeconds + '/' + $t6Ui.SampleIntervalMs + '/' + $t6Ui.HitPoints.Count)
        Assert-UiSmoke ([object]::ReferenceEquals($t6Ui.LastProcessedSample, $t6SampleObj) -and [object]::ReferenceEquals($t6Ui.LastSnapshot, $t6Snap) -and [object]::ReferenceEquals($script:ActiveJob, $t6ActiveSentinel)) 'Task6 smoke: options apply must preserve latest sample/task/snapshot'
        Assert-UiSmoke ($script:T6SmokeStopCalls -eq 1 -and $null -ne $t6Ui.PendingMonitorRestart) 'Task6 smoke: sampler stop was not started asynchronously'
        [void](Update-BcUiPendingMonitorRestart -State $t6Ui -Window $null)
        Assert-UiSmoke ($null -ne $script:T6SmokeRestartArgs -and $script:T6SmokeRestartArgs[0] -like '*lib*' -and [int]$script:T6SmokeRestartArgs[1] -eq 2000 -and [string]$t6Ui.Monitor.Name -eq 'new' -and $null -eq $t6Ui.PendingMonitorRestart) ('Task6 smoke: async monitor restart wrong: ' + ($script:T6SmokeRestartArgs -join '|'))
        Assert-UiSmoke ($t6Ui.HitPoints.Count -eq 300 -and [object]::ReferenceEquals($t6Ui.LastProcessedSample, $t6SampleObj) -and [object]::ReferenceEquals($script:ActiveJob, $t6ActiveSentinel)) 'Task6 smoke: monitor restart must not reset task/data/cache or latest sample'
        $t6NewSettings2 = Merge-BcUiSettings -Object ([pscustomobject]@{ SampleIntervalMs = 2000; ChartWindowSeconds = 60; DefaultCapacityMode = '32gib'; RememberWindow = $true })
        [void](Invoke-BcUiOptionsApplied -Options $t6NewSettings2 -Window $null -State $t6Ui)
        Assert-UiSmoke ($t6Ui.ChartWindowSeconds -eq 60 -and $t6Ui.HitPoints.Count -eq 60 -and $script:T6SmokeStopCalls -eq 1 -and $null -eq $t6Ui.PendingMonitorRestart) 'Task6 smoke: same-interval apply should redraw/trim only and not restart sampler'

        $t6GeometrySaved = $null
        $script:BcUiWorkAreasProvider = { return @([pscustomobject]@{ Left = 0; Top = 0; Width = 1920; Height = 1080 }) }
        $script:BcUiSaveSettingsHandler = { param($Settings) $script:T6SmokeSavedGeometry = $Settings.Window }
        $t6WinStub = [pscustomobject]@{ WindowState = [System.Windows.WindowState]::Normal; ActualWidth = [double]1280; ActualHeight = [double]800; Left = [double]150; Top = [double]110; Width = [double]1200; Height = [double]760; MinWidth = [double]1024; MinHeight = [double]680; WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen }
        Assert-UiSmoke ((Restore-BcUiWindowBounds -Window $t6WinStub -Settings $t6Settings) -eq $true -and $t6WinStub.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $t6WinStub.Left -eq 120 -and $t6WinStub.Top -eq 90 -and $t6WinStub.Width -eq 1200 -and $t6WinStub.Height -eq 760) ('Task6 smoke: restore visible geometry wrong: ' + $t6WinStub.Left + ',' + $t6WinStub.Top + ' ' + $t6WinStub.Width + 'x' + $t6WinStub.Height)
        Assert-UiSmoke ((Save-BcUiWindowBounds -Window $t6WinStub -Settings $t6Settings) -eq $true -and $script:T6SmokeSavedGeometry.Left -eq 120 -and $script:T6SmokeSavedGeometry.Top -eq 90 -and $script:T6SmokeSavedGeometry.Width -eq 1280 -and $script:T6SmokeSavedGeometry.Height -eq 800) 'Task6 smoke: save geometry with provider wrong'
        # R2 I-1: 1024x768 screen with taskbar (work area 1024x728) must fit the complete window; -88,-16 is the old broken overhang.
        $t6Wa1024 = @([pscustomobject]@{ Left = 0; Top = 0; Width = 1024; Height = 728 })
        $t6C1024 = Get-BcUiClampedWindowRect -RequestedRect $null -WorkAreas $t6Wa1024
        Assert-UiSmoke ($null -ne $t6C1024 -and $t6C1024.Left -eq 0 -and $t6C1024.Top -eq 0 -and $t6C1024.Width -eq 1024 -and $t6C1024.Height -eq 728 -and (Test-BcRectVisible -Rect $t6C1024 -WorkAreas $t6Wa1024)) ('Task6 I-1: 1024x768 default placement not clamped: ' + (($t6C1024 | Out-String).Trim()))
        $t6CStale = Get-BcUiClampedWindowRect -RequestedRect ([pscustomobject]@{ Left = -88; Top = -16; Width = 1200; Height = 760 }) -WorkAreas $t6Wa1024
        Assert-UiSmoke ($null -ne $t6CStale -and $t6CStale.Left -eq 0 -and $t6CStale.Top -eq 0 -and $t6CStale.Width -eq 1024 -and $t6CStale.Height -eq 728 -and $t6CStale.Left -ne -88 -and $t6CStale.Top -ne -16 -and (Test-BcRectVisible -Rect $t6CStale -WorkAreas $t6Wa1024)) ('Task6 I-1: stale -88,-16 rect not clamped: ' + (($t6CStale | Out-String).Trim()))
        # Offscreen real WPF window: restore on 1024x768 must yield an actual rect wholly inside the work area.
        $t6RealWin = New-Object System.Windows.Window
        $t6RealWin.Width = 1200; $t6RealWin.Height = 760; $t6RealWin.MinWidth = 1024; $t6RealWin.MinHeight = 680
        $t6RealWin.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
        try {
            $t6StaleSettings = [pscustomobject]@{ RememberWindow = $true; Window = [pscustomobject]@{ Left = -88; Top = -16; Width = 1200; Height = 760 } }
            $t6RealApplied = Restore-BcUiWindowBounds -Window $t6RealWin -Settings $t6StaleSettings -WorkAreas $t6Wa1024
            $t6RealRect = [pscustomobject]@{ Left = $t6RealWin.Left; Top = $t6RealWin.Top; Width = $t6RealWin.Width; Height = $t6RealWin.Height }
            Assert-UiSmoke ($t6RealApplied -eq $true -and $t6RealWin.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $t6RealWin.Left -eq 0 -and $t6RealWin.Top -eq 0 -and $t6RealWin.Width -eq 1024 -and $t6RealWin.Height -eq 728 -and (Test-BcRectVisible -Rect $t6RealRect -WorkAreas $t6Wa1024)) ('Task6 I-1: real WPF window not clamped on 1024x768: ' + (($t6RealRect | Out-String).Trim()))
            # 1280x800 screen with taskbar (work area 1280x760): default 1200x760 centers at 40,0 and fits.
            $t6Wa1280 = @([pscustomobject]@{ Left = 0; Top = 0; Width = 1280; Height = 760 })
            $t6NoRemember = [pscustomobject]@{ RememberWindow = $false; Window = [pscustomobject]@{ Left = -88; Top = -16; Width = 1200; Height = 760 } }
            $t6RealApplied2 = Restore-BcUiWindowBounds -Window $t6RealWin -Settings $t6NoRemember -WorkAreas $t6Wa1280
            $t6RealRect2 = [pscustomobject]@{ Left = $t6RealWin.Left; Top = $t6RealWin.Top; Width = $t6RealWin.Width; Height = $t6RealWin.Height }
            Assert-UiSmoke ($t6RealApplied2 -eq $true -and $t6RealWin.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $t6RealWin.Left -eq 40 -and $t6RealWin.Top -eq 0 -and $t6RealWin.Width -eq 1200 -and $t6RealWin.Height -eq 760 -and (Test-BcRectVisible -Rect $t6RealRect2 -WorkAreas $t6Wa1280)) ('Task6 I-1: real WPF window not centered/clamped on 1280x800: ' + (($t6RealRect2 | Out-String).Trim()))
            $t6C1280 = Get-BcUiClampedWindowRect -RequestedRect ([pscustomobject]@{ Left = 1260; Top = 20; Width = 1200; Height = 760 }) -WorkAreas $t6Wa1280
            Assert-UiSmoke ($null -ne $t6C1280 -and $t6C1280.Left -eq 80 -and $t6C1280.Top -eq 0 -and $t6C1280.Width -eq 1200 -and $t6C1280.Height -eq 760 -and (Test-BcRectVisible -Rect $t6C1280 -WorkAreas $t6Wa1280)) ('Task6 I-1: 1280x800 overhanging saved rect not clamped: ' + (($t6C1280 | Out-String).Trim()))
        } finally { try { $t6RealWin.Close() } catch { } }
        $t6Settings.RememberWindow = $false; $script:T6SmokeSavedGeometry = $null
        Assert-UiSmoke ((Save-BcUiWindowBounds -Window $t6WinStub -Settings $t6Settings) -eq $false -and $null -eq $script:T6SmokeSavedGeometry) 'Task6 smoke: RememberWindow=false saved geometry'
        $t6WinStub.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterScreen
        Assert-UiSmoke ((Restore-BcUiWindowBounds -Window $t6WinStub -Settings $t6Settings) -eq $true -and $t6WinStub.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $t6WinStub.Left -eq 360 -and $t6WinStub.Top -eq 160 -and $t6WinStub.Width -eq 1200 -and $t6WinStub.Height -eq 760) ('Task6 I-1: RememberWindow=false must still center inside work area: ' + $t6WinStub.Left + ',' + $t6WinStub.Top)
        Assert-UiSmoke ($null -ne (Get-Command Invoke-BcUiNewTask -ErrorAction SilentlyContinue) -and $null -ne (Get-Command Invoke-BcUiOptions -ErrorAction SilentlyContinue) -and $null -ne (Get-Command Register-BcTaskWizardDialog -ErrorAction SilentlyContinue)) 'Task6 smoke: ui-app integration functions missing'
    } finally {
        $script:BcWizardJobStarter = $t6OrigWizardStarter; $script:BcWizardJobCompleter = $t6OrigWizardCompleter
        $script:BcWizardFinalConfirmHandler = $t6OrigFinal; $script:BcWizardConsentHandler = $t6OrigConsent
        $script:BcWizardRetryConfirmHandler = $t6OrigRetry; $script:BcWizardCleanupHandler = $t6OrigCleanup
        $script:BcWizardRebootHandler = $t6OrigReboot; $script:BcWizardNotifyHandler = $t6OrigNotify
        $script:BcWizardPersistHandler = $t6OrigWizardPersist
        $script:BcOptionsPersistHandler = $t6OrigPersist; $script:BcOptionsRuntimeApplyHandler = $t6OrigRuntime
        $script:BcOptionsNotifyHandler = $t6OrigOptNotify; $script:BcOptionsClipboardHandler = $t6OrigClipboard
        $script:BcOptionsProcessStartHandler = $t6OrigProcStart
        $script:BcUiSaveSettingsHandler = $t6OrigSaveSettings; $script:BcUiMonitorStopStarter = $t6OrigStopStarter; $script:BcUiMonitorRestartStarter = $t6OrigRestartStarter; $script:BcUiWorkAreasProvider = $t6OrigWorkAreas
        $script:UiState = $t6OrigUiState; $script:UiWindow = $t6OrigUiWindow; $script:ActiveJob = $t6OrigActive; $script:BcUiWizardOwnedJobId = $t6OrigWizardOwned
        Remove-Variable -Name T6SmokeJobs,T6SmokeComplete,T6SmokeFinal,T6SmokeConsent,T6SmokeFinalAnswer,T6SmokeConsentAnswer,T6SmokeNotices,T6SmokePersist,T6SmokeWizardPersist,T6SmokeApplied,T6SmokeLaunch,T6SmokeClip,T6SmokeStopCalls,T6SmokeRestartArgs,T6SmokeSavedGeometry -Scope Script -ErrorAction SilentlyContinue
    }

    # ===== Task 7: old-driver banner, update_driver job lifecycle and reboot-required UI (offscreen WPF) =====
    $t7OrigMsgBox = (Get-Command Show-BcMessageBox -CommandType Function).ScriptBlock
    $t7OrigRebootNow = (Get-Command Invoke-BcRebootNow -CommandType Function).ScriptBlock
    $t7OrigUiState = $script:UiState; $t7OrigUiWindow = $script:UiWindow; $t7OrigActiveJob = $script:ActiveJob; $t7OrigCompletion = $script:BcUiLastCompletion
    $script:T7Boxes = New-Object System.Collections.ArrayList
    $script:T7Answers = New-Object System.Collections.Queue
    $script:T7RebootCalls = 0
    try {
        function Show-BcMessageBox {
            param([string]$Message, [string]$Title = '机械盘加速', [string]$Buttons = 'OK', [string]$Icon = 'Information')
            [void]$script:T7Boxes.Add([pscustomobject]@{ Message = $Message; Title = $Title; Buttons = $Buttons; Icon = $Icon })
            if ($script:T7Answers.Count -gt 0) { return [System.Windows.MessageBoxResult]$script:T7Answers.Dequeue() }
            if ($Buttons -eq 'YesNo') { return [System.Windows.MessageBoxResult]::Yes }
            return [System.Windows.MessageBoxResult]::OK
        }
        function Invoke-BcRebootNow { $script:T7RebootCalls = [int]$script:T7RebootCalls + 1 }

        $t7Ui = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
        $t7Ui.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
        $script:UiState = $t7Ui; $script:UiWindow = $main; $script:ActiveJob = $null; $script:BcUiLastCompletion = $null
        Reset-BcCapacityEditState
        $t7BannerOld = Find-UiNamedControl $main 'BannerOldDriver'
        $t7BannerPending = Find-UiNamedControl $main 'BannerPendingReboot'
        $t7BtnUpdate = Find-UiNamedControl $main 'BtnUpdateDriver'
        $t7Input = Find-UiNamedControl $main 'TxtCapacityInput'
        $t7Slider = Find-UiNamedControl $main 'SliderCapacity'
        $t7BtnMax = Find-UiNamedControl $main 'BtnCapacityMax'
        $t7BtnApply = Find-UiNamedControl $main 'BtnCapacityApply'
        $t7BtnCancel = Find-UiNamedControl $main 'BtnCapacityCancel'
        $t7BtnEdit = Find-UiNamedControl $main 'BtnEditCapacity'
        $t7Error = Find-UiNamedControl $main 'TxtCapacityError'
        $t7BtnNew = Find-UiNamedControl $main 'BtnNewTask'
        $t7BtnDelete = Find-UiNamedControl $main 'BtnDeleteTask'
        $t7BtnStartResume = Find-UiNamedControl $main 'BtnStartResume'
        $t7BtnStop = Find-UiNamedControl $main 'BtnStop'
        $t7BtnClearCache = Find-UiNamedControl $main 'BtnClearCache'
        $t7BtnResetStats = Find-UiNamedControl $main 'BtnResetStats'
        $t7BtnRefresh = Find-UiNamedControl $main 'BtnRefresh'
        $t7BtnOptions = Find-UiNamedControl $main 'BtnOptions'
        $t7BtnRebootNow = Find-UiNamedControl $main 'BtnRebootNow'
        $t7BtnRebootLater = Find-UiNamedControl $main 'BtnRebootLater'
        $t7JobStep = Find-UiNamedControl $main 'TxtJobStep'
        $t7BusyPanel = Find-UiNamedControl $main 'BusyPanel'

        $t7RunState = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin'; cacheFileBytes = [int64]34366152704 }
        $t7OldSnap = T4NewSnap 'running' $t7RunState @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $false; TestSigning = $true }
        $t7V3Snap = T4NewSnap 'running' $t7RunState @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true; TestSigning = $true }
        $t7ExactV3Snap = T4NewSnap 'running' $t7RunState @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00030000; DriverSupportsV3 = $true; TestSigning = $true }
        $t7V3FalseSnap = T4NewSnap 'running' $t7RunState @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00030000; DriverSupportsV3 = $false; TestSigning = $true }
        $t7ZeroSnap = T4NewSnap 'unconfigured' $null @{ DriverVersion = [uint32]0; DriverSupportsV3 = $false }

        # old driver (v0.2): banner visible + update enabled; every capacity edit entry is disabled with the same reason.
        Update-BcMainUi -Window $main -Snapshot $t7OldSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BannerOld.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BtnUpdate.IsEnabled -eq $true) 'Task7 old: 旧驱动横幅应显示且更新按钮应启用'
        Assert-UiSmoke (-not [string]::IsNullOrWhiteSpace([string]$t7BtnUpdate.ToolTip)) 'Task7 old: 更新驱动按钮缺少提示'
        Assert-UiSmoke ($t7Input.IsEnabled -eq $false -and $t7Slider.IsEnabled -eq $false -and $t7BtnMax.IsEnabled -eq $false -and $t7BtnApply.IsEnabled -eq $false -and $t7BtnCancel.IsEnabled -eq $false -and $t7BtnEdit.IsEnabled -eq $false) 'Task7 old: 旧驱动下所有容量编辑入口必须禁用'
        $t7OldReason = [string]$t7Error.Text
        Assert-UiSmoke ($t7OldReason -like '*旧版*' -and $t7OldReason -like '*容量自定义不可用*' -and $t7OldReason -like '*更新驱动*' -and $t7OldReason -like '*重启*') ('Task7 old: 容量禁用原因不符: ' + $t7OldReason)
        Assert-UiSmoke ([string]$t7Input.ToolTip -like '*容量自定义不可用*' -and [string]$t7BtnApply.ToolTip -like '*容量自定义不可用*' -and [string]$t7BtnEdit.ToolTip -like '*更新驱动*') ('Task7 old: 容量控件 tooltip 未说明旧驱动原因: input=' + [string]$t7Input.ToolTip + ' edit=' + [string]$t7BtnEdit.ToolTip)

        # v3 driver: old-driver banner hidden and capacity editing enabled/clean.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7V3Snap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 v3: 旧驱动横幅应隐藏且更新按钮禁用'
        Assert-UiSmoke ($t7Input.IsEnabled -eq $true -and $t7Slider.IsEnabled -eq $true -and $t7BtnMax.IsEnabled -eq $true -and $t7BtnEdit.IsEnabled -eq $true -and $t7BtnApply.IsEnabled -eq $false -and $t7BtnCancel.IsEnabled -eq $false) 'Task7 v3: v3 驱动容量编辑应可用且初始为干净状态'
        Assert-UiSmoke ([string]::IsNullOrEmpty([string]$t7Error.Text)) ('Task7 v3: 容量错误提示应为空: ' + [string]$t7Error.Text)

        # exact boundary v0x00030000 is not old, and version 0 (not installed) is not old either.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7ExactV3Snap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 boundary: DriverVersion=0x00030000 不应显示旧驱动横幅'
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7ZeroSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false -and $t7BannerPending.Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task7 zero: DriverVersion=0 未安装不应显示旧驱动横幅或更新按钮'

        # explicit unsupported driver even with v3+ version number: no old-driver banner, capacity still conservatively blocked.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7V3FalseSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false -and $t7Input.IsEnabled -eq $false -and [string]$t7Error.Text -like '*容量自定义不可用*') 'Task7 explicit-unsupported: 显式不支持 v3 时不应显示旧驱动横幅且容量必须禁用'

        # confirmation cancelled: no job, no launch, no state change.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7OldSnap -Sample $null -Prev $null -State $t7Ui
        $t7LaunchBefore = $script:T5LaunchLines.Count
        $t7StartBefore = $t5StartCalls.Count
        $t7BoxBefore = $script:T7Boxes.Count
        $script:T7Answers.Enqueue([System.Windows.MessageBoxResult]::No)
        Invoke-BcUiAction -Action 'UpdateDriver'
        Assert-UiSmoke ($script:T7Boxes.Count -eq ($t7BoxBefore + 1)) ('Task7 cancel: 应弹出一次确认框: count=' + $script:T7Boxes.Count)
        $t7ConfirmBox = $script:T7Boxes[$t7BoxBefore]
        Assert-UiSmoke ($t7ConfirmBox.Message -like '*重启*' -and $t7ConfirmBox.Message -like '*不会删除缓存文件*' -and $t7ConfirmBox.Message -like '*F: 数据*' -and $t7ConfirmBox.Buttons -eq 'YesNo') ('Task7 cancel: 确认文案必须说明重启与数据安全: ' + $t7ConfirmBox.Message)
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq $t7LaunchBefore -and $t5StartCalls.Count -eq $t7StartBefore -and $null -eq $script:ActiveJob -and $null -eq $script:BcUiLastCompletion -and $script:T7RebootCalls -eq 0) 'Task7 cancel: 取消确认不得启动任务或重启'

        # confirmed: async update-driver.ps1 job with unique JobId passed exactly once, UI thread returns immediately.
        $t7BoxBefore = $script:T7Boxes.Count
        $script:T7Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'UpdateDriver'
        $t7UpdateJob = $script:ActiveJob
        Assert-UiSmoke ($null -ne $t7UpdateJob -and $script:T7Boxes.Count -eq ($t7BoxBefore + 1)) 'Task7 confirm: 确认后应启动作业'
        Assert-UiSmoke ($t7UpdateJob.Kind -eq 'update_driver' -and $t7UpdateJob.Script -eq 'update-driver.ps1' -and [string]$t7UpdateJob.Title -like '*更新驱动*' -and [string]$t7UpdateJob.Id -match '^[0-9a-f]{32}$') ('Task7 confirm: 作业元数据不符: ' + [string]$t7UpdateJob.Kind + '/' + [string]$t7UpdateJob.Script + '/' + [string]$t7UpdateJob.Id)
        Assert-UiSmoke (@($t7UpdateJob.Arguments).Count -eq 0) 'Task7 confirm: JobId 应由 launch plan 归一化，不作为重复 Arguments 保留'
        $t7LaunchLine = [string]$script:T5LaunchLines[$script:T5LaunchLines.Count - 1]
        $t7ExpectedLaunch = '*-File "' + (Join-Path (Get-BcUiAppRoot) 'update-driver.ps1') + '" -JobId "' + [string]$t7UpdateJob.Id + '"'
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq ($t7LaunchBefore + 1) -and $t7LaunchLine -like $t7ExpectedLaunch -and [regex]::Matches($t7LaunchLine, '-JobId').Count -eq 1) ('Task7 confirm: update-driver 启动参数错误: ' + $t7LaunchLine + ' expected=' + $t7ExpectedLaunch)
        Assert-UiSmoke ($t5StartCalls.Count -eq ($t7StartBefore + 1) -and $t5StartCalls[$t5StartCalls.Count - 1].Kind -eq 'update_driver') 'Task7 confirm: 后台异步监控器未收到 update_driver 作业'
        Assert-UiSmoke ($script:T7RebootCalls -eq 0 -and $null -eq $script:BcUiLastCompletion) 'Task7 confirm: 启动更新不得自动重启或提前标记完成'

        # while updating: all write actions + capacity controls + update button disabled; read-only actions remain; direct action calls rejected.
        Update-BcMainUi -Window $main -Snapshot $t7OldSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BtnNew.IsEnabled -eq $false -and $t7BtnEdit.IsEnabled -eq $false -and $t7BtnDelete.IsEnabled -eq $false -and $t7BtnStartResume.IsEnabled -eq $false -and $t7BtnStop.IsEnabled -eq $false -and $t7BtnClearCache.IsEnabled -eq $false -and $t7BtnResetStats.IsEnabled -eq $false -and $t7BtnRebootNow.IsEnabled -eq $false -and $t7BtnRebootLater.IsEnabled -eq $false -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 busy: 更新期间必须禁用全部写操作按钮/BtnUpdateDriver'
        Assert-UiSmoke ($t7Input.IsEnabled -eq $false -and $t7Slider.IsEnabled -eq $false -and $t7BtnMax.IsEnabled -eq $false -and $t7BtnApply.IsEnabled -eq $false -and $t7BtnCancel.IsEnabled -eq $false -and $t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed) 'Task7 busy: 更新期间容量控件必须禁用且旧驱动横幅隐藏'
        Assert-UiSmoke ($t7BtnRefresh.IsEnabled -eq $true -and $t7BtnOptions.IsEnabled -eq $true -and $t7BusyPanel.Visibility -eq [System.Windows.Visibility]::Visible -and [string]$t7JobStep.Text -like '*更新驱动*') ('Task7 busy: 只读操作/忙碌面板/步骤提示不符: step=' + [string]$t7JobStep.Text)
        $t7LaunchMid = $script:T5LaunchLines.Count
        Invoke-BcUiAction -Action 'Stop'
        Invoke-BcUiAction -Action 'Delete'
        Invoke-BcUiAction -Action 'EditCapacity'
        Invoke-BcUiAction -Action 'UpdateDriver'
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq $t7LaunchMid -and [object]::ReferenceEquals($script:ActiveJob, $t7UpdateJob)) 'Task7 busy: 更新期间其他动作不得派发新作业'

        # completion with rebootRequired=true: success + pending reboot banner/actions; NEVER auto reboot.
        $t7BoxBefore = $script:T7Boxes.Count
        $t7RebootBefore = $script:T7RebootCalls
        Complete-BcUiJob -Job $t7UpdateJob -Result ([pscustomobject]@{ ok = $true; message = '驱动已更新，需要重启电脑。'; rebootRequired = $true; version = 0x00030000 })
        $t7Done = $script:BcUiLastCompletion
        Assert-UiSmoke ($null -ne $t7Done -and $t7Done.Ok -eq $true -and $t7Done.Kind -eq 'update_driver' -and $t7Done.RebootRequired -eq $true -and [string]$t7Done.Message -like '*重启*' -and [string]$t7Done.Message -like '*立即重启*' -and [string]$t7Done.Message -like '*稍后*' -and [string]$t7Done.Message -notlike '*失败*') ('Task7 rebootRequired: 完成结果/提示不符: ' + (($t7Done | Out-String).Trim()))
        Assert-UiSmoke ([string]$t7Done.LogPath -eq 'C:\fake\' + ($t7UpdateJob.Id -replace '^job-', '') + '.log' -and [string]$t7Done.JobId -eq [string]$t7UpdateJob.Id -and $null -eq $script:ActiveJob) 'Task7 rebootRequired: 完成记录 LogPath/JobId/ActiveJob 不符'
        Assert-UiSmoke ($script:T7Boxes.Count -eq ($t7BoxBefore + 1)) 'Task7 rebootRequired: 应显示一次完成提示'
        $t7DoneBox = $script:T7Boxes[$t7BoxBefore]
        Assert-UiSmoke ([string]$t7DoneBox.Title -notlike '*失败*' -and $t7DoneBox.Icon -eq 'Information' -and $t7DoneBox.Message -like '*重启*' -and $t7DoneBox.Message -like '*立即重启*') ('Task7 rebootRequired: 完成提示不应标记失败: ' + $t7DoneBox.Title + ' / ' + $t7DoneBox.Message)
        Assert-UiSmoke ($script:T7RebootCalls -eq $t7RebootBefore) 'Task7 rebootRequired: 完成作业时绝不能自动调用重启'
        Assert-UiSmoke ([object]::ReferenceEquals($script:UiState, $t7Ui) -and [bool]$t7Ui.PendingDriverUpdate -eq $true) 'Task7 rebootRequired: 必须记录 PendingDriverUpdate'
        Assert-UiSmoke ($t7BannerPending.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 rebootRequired: 应显示等待重启横幅并隐藏旧驱动横幅'
        Assert-UiSmoke ($t7BtnRebootNow.IsEnabled -eq $true -and $t7BtnRebootLater.IsEnabled -eq $true -and $t7BtnNew.IsEnabled -eq $false -and $t7BtnStop.IsEnabled -eq $false -and $t7BtnStartResume.IsEnabled -eq $false) 'Task7 rebootRequired: 等待重启按钮矩阵不符'
        Assert-UiSmoke ($t7Input.IsEnabled -eq $false -and $t7BtnEdit.IsEnabled -eq $false -and [string]$t7Error.Text -like '*等待重启*') ('Task7 rebootRequired: 容量编辑应提示等待重启: ' + [string]$t7Error.Text)

        # pending-reboot state remains functional through the action router: explicit reboot action works, later only reminds; no auto reboot.
        Invoke-BcUiAction -Action 'RebootNow'
        Assert-UiSmoke ($script:T7RebootCalls -eq ($t7RebootBefore + 1)) ('Task7 pending: 显式 RebootNow 动作应调用重启流程: calls=' + $script:T7RebootCalls)
        $t7BoxBefore = $script:T7Boxes.Count
        Invoke-BcUiAction -Action 'RebootLater'
        Assert-UiSmoke ($script:T7Boxes.Count -eq ($t7BoxBefore + 1) -and $script:T7Boxes[$t7BoxBefore].Message -like '*稍后*' -and $script:T7Boxes[$t7BoxBefore].Message -like '*重启*' -and $script:T7RebootCalls -eq ($t7RebootBefore + 1)) 'Task7 pending: RebootLater 应仅提示稍后手动重启'

        # after reboot the refreshed v3 snapshot clears pending override and old-driver banner; capacity becomes editable again.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7V3Snap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ([bool]$t7Ui.PendingDriverUpdate -eq $false -and $t7BannerPending.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false -and $t7Input.IsEnabled -eq $true -and $t7BtnEdit.IsEnabled -eq $true) 'Task7 post-reboot: v3 快照应清除 pending 并恢复容量编辑'

        # R2 M-1: failed/abnormal keep only retry/cleanup. The old-driver banner may still
        # be informative, but UpdateDriver must be disabled with a reason and rejected by the router.
        $t7FailedStatusSnap = T4NewSnap 'partial_failed' $t7RunState @{ Title = '安装失败'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $false; TestSigning = $true }
        $t7AbnormalStatusSnap = T4NewSnap 'abnormal' $t7RunState @{ Title = '缓存异常'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $false; TestSigning = $true }
        Reset-BcCapacityEditState
        $script:BcUiLastCompletion = $null
        Update-BcMainUi -Window $main -Snapshot $t7FailedStatusSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BannerOld.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 M-1 failed: 旧驱动横幅可见但更新按钮必须禁用'
        Assert-UiSmoke ([string]$t7BtnUpdate.ToolTip -like '*安装失败*' -and [string]$t7BtnUpdate.ToolTip -like '*重试安装*' -and [string]$t7BtnUpdate.ToolTip -like '*清理*') ('Task7 M-1 failed: 更新按钮禁用原因不明确: ' + [string]$t7BtnUpdate.ToolTip)
        $t7M1BoxBefore = $script:T7Boxes.Count; $t7M1LaunchBefore = $script:T5LaunchLines.Count
        Invoke-BcUiAction -Action 'UpdateDriver'
        Assert-UiSmoke ($script:T7Boxes.Count -eq $t7M1BoxBefore -and $script:T5LaunchLines.Count -eq $t7M1LaunchBefore -and $null -eq $script:ActiveJob -and $null -eq $script:BcUiLastCompletion) 'Task7 M-1 failed: UpdateDriver 不得弹确认或启动作业'
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7AbnormalStatusSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BannerOld.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 M-1 abnormal: 旧驱动横幅可见但更新按钮必须禁用'
        Assert-UiSmoke ([string]$t7BtnUpdate.ToolTip -like '*异常*' -and [string]$t7BtnUpdate.ToolTip -like '*重试启动*' -and [string]$t7BtnUpdate.ToolTip -like '*清理*') ('Task7 M-1 abnormal: 更新按钮禁用原因不明确: ' + [string]$t7BtnUpdate.ToolTip)
        $t7M1BoxBefore = $script:T7Boxes.Count; $t7M1LaunchBefore = $script:T5LaunchLines.Count
        Invoke-BcUiAction -Action 'UpdateDriver'
        Assert-UiSmoke ($script:T7Boxes.Count -eq $t7M1BoxBefore -and $script:T5LaunchLines.Count -eq $t7M1LaunchBefore -and $null -eq $script:ActiveJob -and $null -eq $script:BcUiLastCompletion) 'Task7 M-1 abnormal: UpdateDriver 不得弹确认或启动作业'

        # R2 I-3: failure with rebootRequired=true (driver rollback failed). It must stay
        # failed (Ok=false) while keeping RebootRequired/PendingDriverUpdate, the pending
        # reboot banner and reboot buttons; error+log remain visible and no auto reboot.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7OldSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ($t7BtnUpdate.IsEnabled -eq $true) 'Task7 failure setup: 旧驱动 running 状态更新按钮应恢复启用'
        $script:BcUiLastCompletion = $null
        $t7LaunchBefore = $script:T5LaunchLines.Count
        $script:T7Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'UpdateDriver'
        $t7FailJob = $script:ActiveJob
        Assert-UiSmoke ($null -ne $t7FailJob -and $t7FailJob.Kind -eq 'update_driver' -and $script:T5LaunchLines.Count -eq ($t7LaunchBefore + 1)) 'Task7 failure: 未启动第二个更新驱动作业'
        $t7BoxBefore = $script:T7Boxes.Count
        $t7RebootBefore = $script:T7RebootCalls
        Complete-BcUiJob -Job $t7FailJob -Result ([pscustomobject]@{ ok = $false; message = '模拟驱动更新失败，旧驱动回滚失败'; rebootRequired = $true })
        $t7Failed = $script:BcUiLastCompletion
        Assert-UiSmoke ($null -ne $t7Failed -and $t7Failed.Ok -eq $false -and $t7Failed.Kind -eq 'update_driver' -and $t7Failed.RebootRequired -eq $true -and [bool]$t7Ui.PendingDriverUpdate -eq $true) ('Task7 failure+rebootRequired: 失败必须保留 rebootRequired/PendingDriverUpdate (I-3): ' + (($t7Failed | Out-String).Trim()))
        Assert-UiSmoke ([string]$t7Failed.Message -like '*模拟驱动更新失败*' -and [string]$t7Failed.Message -like ('*日志：' + [string]$t7FailJob.LogPath + '*') -and ([regex]::Matches([string]$t7Failed.Message, '日志：')).Count -eq 1 -and [string]$t7Failed.LogPath -eq [string]$t7FailJob.LogPath) ('Task7 failure: 失败信息必须含错误与单一日志路径: ' + [string]$t7Failed.Message)
        Assert-UiSmoke ([string]$t7Failed.Message -like '*重启*' -and [string]$t7Failed.Message -like '*立即重启*' -and [string]$t7Failed.Message -like '*稍后*' -and [string]$t7Failed.Message -like '*清理*' -and [string]$t7Failed.Message -notlike '*更新完成*') ('Task7 failure+rebootRequired: 文案必须说明先重启或清理且不称更新成功: ' + [string]$t7Failed.Message)
        Assert-UiSmoke ($script:T7Boxes.Count -eq ($t7BoxBefore + 1)) 'Task7 failure: 应显示一次失败提示'
        $t7FailBox = $script:T7Boxes[$t7BoxBefore]
        Assert-UiSmoke ([string]$t7FailBox.Title -like '*失败*' -and $t7FailBox.Icon -eq 'Warning' -and $t7FailBox.Message -like '*模拟驱动更新失败*' -and $t7FailBox.Message -like ('*' + [string]$t7FailJob.LogPath + '*')) ('Task7 failure: 失败弹框内容不符: ' + $t7FailBox.Title + ' / ' + $t7FailBox.Message)
        Assert-UiSmoke ($script:T7RebootCalls -eq $t7RebootBefore -and $null -eq $script:ActiveJob) 'Task7 failure+rebootRequired: 失败后不得自动重启且应清除 ActiveJob'
        Assert-UiSmoke ($t7BannerPending.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 failure+rebootRequired: 应显示待重启横幅并隐藏旧驱动横幅/禁用更新'
        Assert-UiSmoke ($t7BtnRebootNow.IsEnabled -eq $true -and $t7BtnRebootLater.IsEnabled -eq $true -and $t7BtnNew.IsEnabled -eq $false -and $t7BtnStop.IsEnabled -eq $false) 'Task7 failure+rebootRequired: 重启入口/写操作矩阵不符'
        Assert-UiSmoke ($t7Input.IsEnabled -eq $false -and $t7BtnEdit.IsEnabled -eq $false -and [string]$t7Error.Text -like '*等待重启*') ('Task7 failure+rebootRequired: 容量编辑应提示等待重启: ' + [string]$t7Error.Text)
        Assert-UiSmoke ([string]$t7BtnUpdate.ToolTip -like '*重启*') ('Task7 failure+rebootRequired: 更新按钮提示应要求先重启: ' + [string]$t7BtnUpdate.ToolTip)
        $t7M1BoxBefore = $script:T7Boxes.Count; $t7M1LaunchBefore = $script:T5LaunchLines.Count
        Invoke-BcUiAction -Action 'UpdateDriver'
        Assert-UiSmoke ($script:T7Boxes.Count -eq $t7M1BoxBefore -and $script:T5LaunchLines.Count -eq $t7M1LaunchBefore -and $null -eq $script:ActiveJob -and $script:T7RebootCalls -eq $t7RebootBefore) 'Task7 failure+rebootRequired: 待重启期间不得再次更新或自动重启'

        # R2 Important-1: a refresh whose driver version cannot be read (version=0 + explicit
        # SupportsV3=false, exactly what ui-state produces when Get-BcCtrlVersion fails) must
        # NOT clear PendingDriverUpdate or hide the only reboot entry.
        $t7V0FailedSnap = T4NewSnap 'partial_failed' $t7RunState @{ Title = '安装失败'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0; DriverSupportsV3 = $false; TestSigning = $true }
        $t7V0StoppedSnap = T4NewSnap 'stopped' $t7RunState @{ Title = '加速已停止'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0; DriverSupportsV3 = $false; TestSigning = $true }
        Update-BcMainUi -Window $main -Snapshot $t7V0FailedSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ([bool]$t7Ui.PendingDriverUpdate -eq $true -and $t7BannerPending.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnRebootNow.IsEnabled -eq $true -and $t7BtnRebootLater.IsEnabled -eq $true -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 failure+rebootRequired: version=0 的 partial_failed 刷新不得清除待重启状态/重启入口 (R2 Important-1)'
        Update-BcMainUi -Window $main -Snapshot $t7V0StoppedSnap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ([bool]$t7Ui.PendingDriverUpdate -eq $true -and $t7BannerPending.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BtnRebootNow.IsEnabled -eq $true -and $t7BtnRebootLater.IsEnabled -eq $true -and $t7BtnUpdate.IsEnabled -eq $false) 'Task7 failure+rebootRequired: version=0 的 stopped 刷新不得清除待重启状态/重启入口 (R2 Important-1)'

        # Simulate the reboot: a refreshed v3 snapshot clears pending state and restores capacity editing.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7V3Snap -Sample $null -Prev $null -State $t7Ui
        Assert-UiSmoke ([bool]$t7Ui.PendingDriverUpdate -eq $false -and $t7BannerPending.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BannerOld.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BtnUpdate.IsEnabled -eq $false -and $t7Input.IsEnabled -eq $true -and $t7BtnEdit.IsEnabled -eq $true) 'Task7 failure+rebootRequired: 重启后的 v3 快照应清除 pending 并恢复容量编辑'

        # failure without rebootRequired: clears pending state, returns to old-driver running UI and never reboots.
        Reset-BcCapacityEditState
        Update-BcMainUi -Window $main -Snapshot $t7OldSnap -Sample $null -Prev $null -State $t7Ui
        $script:BcUiLastCompletion = $null
        $t7LaunchBefore = $script:T5LaunchLines.Count
        $script:T7Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'UpdateDriver'
        $t7FailJob2 = $script:ActiveJob
        Assert-UiSmoke ($null -ne $t7FailJob2 -and $t7FailJob2.Kind -eq 'update_driver' -and $script:T5LaunchLines.Count -eq ($t7LaunchBefore + 1)) 'Task7 failure2: 未启动无重启要求的失败测试作业'
        $t7BoxBefore = $script:T7Boxes.Count
        $t7RebootBefore = $script:T7RebootCalls
        Complete-BcUiJob -Job $t7FailJob2 -Result ([pscustomobject]@{ ok = $false; message = '模拟驱动签名校验失败'; rebootRequired = $false })
        $t7Failed2 = $script:BcUiLastCompletion
        Assert-UiSmoke ($null -ne $t7Failed2 -and $t7Failed2.Ok -eq $false -and $t7Failed2.Kind -eq 'update_driver' -and $t7Failed2.RebootRequired -eq $false -and [bool]$t7Ui.PendingDriverUpdate -eq $false) 'Task7 failure2: 无重启要求的失败不应进入 pending_reboot'
        Assert-UiSmoke ([string]$t7Failed2.Message -like '*模拟驱动签名校验失败*' -and [string]$t7Failed2.Message -like ('*日志：' + [string]$t7FailJob2.LogPath + '*') -and [string]$t7Failed2.Message -notlike '*更新完成*') ('Task7 failure2: 失败信息必须含错误与日志路径: ' + [string]$t7Failed2.Message)
        Assert-UiSmoke ($script:T7Boxes.Count -eq ($t7BoxBefore + 1) -and [string]$script:T7Boxes[$t7BoxBefore].Title -like '*失败*' -and [string]$script:T7Boxes[$t7BoxBefore].Icon -eq 'Warning') 'Task7 failure2: 应显示一次失败警告'
        Assert-UiSmoke ($script:T7RebootCalls -eq $t7RebootBefore -and $null -eq $script:ActiveJob) 'Task7 failure2: 失败后不得自动重启且应清除 ActiveJob'
        Assert-UiSmoke ($t7BannerPending.Visibility -eq [System.Windows.Visibility]::Collapsed -and $t7BannerOld.Visibility -eq [System.Windows.Visibility]::Visible -and $t7BtnUpdate.IsEnabled -eq $true) 'Task7 failure2: 无需重启的失败后旧驱动横幅/更新按钮应恢复'

        # success without rebootRequired (already up to date): informational success, no pending banner.
        $script:BcUiLastCompletion = $null
        $script:T7Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'UpdateDriver'
        $t7LatestJob = $script:ActiveJob
        Assert-UiSmoke ($null -ne $t7LatestJob -and $t7LatestJob.Kind -eq 'update_driver') 'Task7 latest: 未启动第三个更新驱动作业'
        $t7BoxBefore = $script:T7Boxes.Count
        Complete-BcUiJob -Job $t7LatestJob -Result ([pscustomobject]@{ ok = $true; message = '驱动已是最新，无需更新。'; rebootRequired = $false })
        $t7LatestDone = $script:BcUiLastCompletion
        Assert-UiSmoke ($null -ne $t7LatestDone -and $t7LatestDone.Ok -eq $true -and $t7LatestDone.Kind -eq 'update_driver' -and $t7LatestDone.RebootRequired -eq $false -and [bool]$t7Ui.PendingDriverUpdate -eq $false) 'Task7 latest: 无需重启的成功不应进入 pending_reboot'
        Assert-UiSmoke ([string]$t7LatestDone.Message -like '*已是最新*' -and $t7BannerPending.Visibility -eq [System.Windows.Visibility]::Collapsed) ('Task7 latest: 提示/横幅不符: ' + [string]$t7LatestDone.Message)
        Assert-UiSmoke ($script:T7Boxes.Count -eq ($t7BoxBefore + 1) -and [string]$script:T7Boxes[$t7BoxBefore].Title -notlike '*失败*' -and $script:T7Boxes[$t7BoxBefore].Icon -eq 'Information') 'Task7 latest: 应显示非失败的信息提示'
    } finally {
        Set-Item -Path Function:\Show-BcMessageBox -Value $t7OrigMsgBox
        Set-Item -Path Function:\Invoke-BcRebootNow -Value $t7OrigRebootNow
        $script:UiState = $t7OrigUiState; $script:UiWindow = $t7OrigUiWindow; $script:ActiveJob = $t7OrigActiveJob; $script:BcUiLastCompletion = $t7OrigCompletion
        Reset-BcCapacityEditState
        Remove-Variable -Name T7Boxes,T7Answers,T7RebootCalls -Scope Script -ErrorAction SilentlyContinue
    }

    # ===== Task 7 follow-up: real ClearCache / ResetStats background jobs, confirmations and chart semantics =====
    $t8OrigMsgBox = (Get-Command Show-BcMessageBox -CommandType Function).ScriptBlock
    $t8OrigRebootNow = (Get-Command Invoke-BcRebootNow -CommandType Function).ScriptBlock
    $t8OrigUiState = $script:UiState; $t8OrigUiWindow = $script:UiWindow; $t8OrigActiveJob = $script:ActiveJob; $t8OrigCompletion = $script:BcUiLastCompletion
    $script:T8Boxes = New-Object System.Collections.ArrayList
    $script:T8Answers = New-Object System.Collections.Queue
    $script:T8RebootCalls = 0
    try {
        function Show-BcMessageBox {
            param([string]$Message, [string]$Title = '机械盘加速', [string]$Buttons = 'OK', [string]$Icon = 'Information')
            [void]$script:T8Boxes.Add([pscustomobject]@{ Message = $Message; Title = $Title; Buttons = $Buttons; Icon = $Icon })
            if ($script:T8Answers.Count -gt 0) { return [System.Windows.MessageBoxResult]$script:T8Answers.Dequeue() }
            if ($Buttons -eq 'YesNo') { return [System.Windows.MessageBoxResult]::Yes }
            return [System.Windows.MessageBoxResult]::OK
        }
        function Invoke-BcRebootNow { $script:T8RebootCalls = [int]$script:T8RebootCalls + 1 }

        $t8T0 = ([datetime]::Parse('2026-12-20T01:00:00Z')).ToUniversalTime()
        $t8OldSample = T4NewSample $t8T0 100 90 100 50
        $t8FreshSample = T4NewSample ($t8T0.AddSeconds(1)) 200 180 356 562
        $t8RunState = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin'; cacheFileBytes = [int64]34366152704 }
        $t8ReadySnap = T4NewSnap 'running' $t8RunState @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true; TestSigning = $true; TargetDrive = 'F'; L2 = [pscustomobject]@{ Ready = $true; VolumeId = 7 } }
        $t8NotReadySnap = T4NewSnap 'running' $t8RunState @{ Title = '加速运行中'; CapacityMaxBytes = [int64]68719476736; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true; TestSigning = $true; TargetDrive = 'F'; L2 = [pscustomobject]@{ Ready = $false; VolumeId = 7 } }

        $t8Ui = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
        $t8Ui.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
        $script:UiState = $t8Ui; $script:UiWindow = $main; $script:ActiveJob = $null; $script:BcUiLastCompletion = $null
        Reset-BcCapacityEditState

        $t8BtnClear = Find-UiNamedControl $main 'BtnClearCache'
        $t8BtnStats = Find-UiNamedControl $main 'BtnResetStats'
        $t8BtnRefresh = Find-UiNamedControl $main 'BtnRefresh'
        $t8BtnOptions = Find-UiNamedControl $main 'BtnOptions'
        $t8Input = Find-UiNamedControl $main 'TxtCapacityInput'
        $t8Slider = Find-UiNamedControl $main 'SliderCapacity'
        $t8BtnMax = Find-UiNamedControl $main 'BtnCapacityMax'
        $t8BtnApply = Find-UiNamedControl $main 'BtnCapacityApply'
        $t8BtnCancel = Find-UiNamedControl $main 'BtnCapacityCancel'
        $t8JobStep = Find-UiNamedControl $main 'TxtJobStep'
        $t8BusyPanel = Find-UiNamedControl $main 'BusyPanel'
        $t8WriteNames = @('BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnResetStats','BtnRebootNow','BtnRebootLater','BtnUpdateDriver')

        # L2 readiness gates the cache action buttons and their tooltips.
        Update-BcMainUi -Window $main -Snapshot $t8ReadySnap -Sample $null -Prev $null -State $t8Ui
        Assert-UiSmoke ($t8BtnClear.IsEnabled -eq $true -and $t8BtnStats.IsEnabled -eq $true) 'Task8 ready: L2 就绪时清空与重置按钮应启用'
        Update-BcMainUi -Window $main -Snapshot $t8NotReadySnap -Sample $null -Prev $null -State $t8Ui
        Assert-UiSmoke ($t8BtnClear.IsEnabled -eq $false -and $t8BtnStats.IsEnabled -eq $false) 'Task8 not-ready: L2 未就绪时清空与重置按钮必须禁用'
        Assert-UiSmoke ([string]$t8BtnClear.ToolTip -like '*未就绪*' -and [string]$t8BtnClear.ToolTip -like '*清空缓存*' -and [string]$t8BtnStats.ToolTip -like '*未就绪*' -and [string]$t8BtnStats.ToolTip -like '*重置性能统计*') ('Task8 not-ready: 禁用提示未说明 L2 未就绪原因: ' + [string]$t8BtnClear.ToolTip + ' / ' + [string]$t8BtnStats.ToolTip)

        # Forced action path still refuses not-ready L2 with a warning and zero jobs.
        $t8LaunchBefore = $script:T5LaunchLines.Count
        $t8StartBefore = $t5StartCalls.Count
        $t8BoxBefore = $script:T8Boxes.Count
        Invoke-BcUiAction -Action 'ClearCache'
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1)) 'Task8 not-ready clear: 应弹出一次未就绪警告'
        $t8WarnBox = $script:T8Boxes[$t8BoxBefore]
        Assert-UiSmoke ([string]$t8WarnBox.Icon -eq 'Warning' -and [string]$t8WarnBox.Message -like '*未就绪*' -and [string]$t8WarnBox.Message -like '*L2 缓存卷*' -and [string]$t8WarnBox.Message -like '*清空缓存*') ('Task8 not-ready clear: 警告内容不符: ' + [string]$t8WarnBox.Message)
        $t8BoxBefore = $script:T8Boxes.Count
        Invoke-BcUiAction -Action 'ResetStats'
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1) -and [string]$script:T8Boxes[$t8BoxBefore].Icon -eq 'Warning' -and [string]$script:T8Boxes[$t8BoxBefore].Message -like '*未就绪*' -and [string]$script:T8Boxes[$t8BoxBefore].Message -like '*重置性能统计*') 'Task8 not-ready reset: 应显示未就绪警告'
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq $t8LaunchBefore -and $t5StartCalls.Count -eq $t8StartBefore -and $null -eq $script:ActiveJob -and $null -eq $script:BcUiLastCompletion -and $script:T8RebootCalls -eq 0) 'Task8 not-ready: 不得启动任何作业或重启'

        # Ready: cancel both confirmations -> zero jobs, zero launch lines, no state change.
        Update-BcMainUi -Window $main -Snapshot $t8ReadySnap -Sample $null -Prev $null -State $t8Ui
        $t8LaunchBefore = $script:T5LaunchLines.Count
        $t8StartBefore = $t5StartCalls.Count
        $t8BoxBefore = $script:T8Boxes.Count
        $script:T8Answers.Enqueue([System.Windows.MessageBoxResult]::No)
        Invoke-BcUiAction -Action 'ClearCache'
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1)) ('Task8 cancel clear: 应有确认框: boxes=' + $script:T8Boxes.Count)
        $t8CancelClearBox = $script:T8Boxes[$script:T8Boxes.Count - 1]
        Assert-UiSmoke ([string]$t8CancelClearBox.Title -eq '清空缓存' -and [string]$t8CancelClearBox.Buttons -eq 'YesNo' -and [string]$t8CancelClearBox.Icon -eq 'Question' -and [string]$t8CancelClearBox.Message -like '*只清空缓存内容与索引*不影响 F: 数据*命中率*下降*逐步回升*无需重启*') ('Task8 cancel clear: 确认文案不符: ' + [string]$t8CancelClearBox.Message)
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq $t8LaunchBefore -and $t5StartCalls.Count -eq $t8StartBefore -and $null -eq $script:ActiveJob -and $null -eq $script:BcUiLastCompletion -and $script:T8RebootCalls -eq 0) 'Task8 cancel clear: 取消不得启动作业或重启'
        $t8BoxBefore = $script:T8Boxes.Count
        $script:T8Answers.Enqueue([System.Windows.MessageBoxResult]::No)
        Invoke-BcUiAction -Action 'ResetStats'
        $t8CancelResetBox = $script:T8Boxes[$script:T8Boxes.Count - 1]
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1) -and [string]$t8CancelResetBox.Title -eq '重置统计' -and [string]$t8CancelResetBox.Buttons -eq 'YesNo' -and [string]$t8CancelResetBox.Icon -eq 'Question' -and [string]$t8CancelResetBox.Message -like '*重置*统计*不会清空缓存内容*不影响 F: 数据*曲线*重新开始*') ('Task8 cancel reset: 确认文案不符: ' + [string]$t8CancelResetBox.Message)
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq $t8LaunchBefore -and $t5StartCalls.Count -eq $t8StartBefore -and $null -eq $script:ActiveJob -and $null -eq $script:BcUiLastCompletion -and $script:T8RebootCalls -eq 0) 'Task8 cancel reset: 取消不得启动作业或重启'

        # Confirmed ClearCache: launches cache-ops.ps1 -Action Invalidate -VolumeId 7 as an async job.
        $t8Ui.HitPoints.Clear(); $t8Ui.ReadPoints.Clear(); $t8Ui.WritePoints.Clear()
        [void]$t8Ui.HitPoints.Add(1.0); [void]$t8Ui.HitPoints.Add(2.0); [void]$t8Ui.HitPoints.Add(3.0)
        [void]$t8Ui.ReadPoints.Add(4.0); [void]$t8Ui.ReadPoints.Add(5.0); [void]$t8Ui.ReadPoints.Add(6.0)
        [void]$t8Ui.WritePoints.Add(7.0); [void]$t8Ui.WritePoints.Add(8.0); [void]$t8Ui.WritePoints.Add(9.0)
        $t8Ui.LastProcessedSample = $t8OldSample; $t8Ui.LastDerived = $null; $t8Ui.LastChartSampleTime = $t8T0
        $t8Ui.Monitor.Sync['LatestSample'] = $t8FreshSample
        $t8BoxBefore = $script:T8Boxes.Count
        $script:T8Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'ClearCache'
        $t8ClearJob = $script:ActiveJob
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1) -and $null -ne $t8ClearJob) 'Task8 clear: 确认后应启动清空缓存作业'
        Assert-UiSmoke ([string]$t8ClearJob.Kind -eq 'clear_cache' -and [string]$t8ClearJob.Operation -eq 'clear_cache' -and [string]$t8ClearJob.Script -eq 'cache-ops.ps1' -and [string]$t8ClearJob.Title -like '*清空缓存*' -and [string]$t8ClearJob.Id -match '^[0-9a-f]{32}$') ('Task8 clear: 作业元数据不符: ' + [string]$t8ClearJob.Kind + '/' + [string]$t8ClearJob.Operation + '/' + [string]$t8ClearJob.Script + '/' + [string]$t8ClearJob.Title)
        Assert-UiSmoke (@($t8ClearJob.Arguments).Count -eq 4 -and [string]$t8ClearJob.Arguments[0] -eq '-Action' -and [string]$t8ClearJob.Arguments[1] -eq 'Invalidate' -and [string]$t8ClearJob.Arguments[2] -eq '-VolumeId' -and [string]$t8ClearJob.Arguments[3] -eq '7') ('Task8 clear: 作业参数不符: ' + (@($t8ClearJob.Arguments) -join ' '))
        $t8ClearLaunchLine = [string]$script:T5LaunchLines[$script:T5LaunchLines.Count - 1]
        $t8ExpectedClearLaunch = '*-File "' + (Join-Path (Get-BcUiAppRoot) 'cache-ops.ps1') + '" -Action Invalidate -VolumeId 7 -JobId "' + [string]$t8ClearJob.Id + '"'
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq ($t8LaunchBefore + 1) -and $t8ClearLaunchLine -like $t8ExpectedClearLaunch -and [regex]::Matches($t8ClearLaunchLine, '-JobId').Count -eq 1) ('Task8 clear: 启动参数错误: ' + $t8ClearLaunchLine + ' expected=' + $t8ExpectedClearLaunch)
        Assert-UiSmoke ($t5StartCalls.Count -eq ($t8StartBefore + 1) -and [string]$t5StartCalls[$t5StartCalls.Count - 1].Kind -eq 'clear_cache') 'Task8 clear: 后台异步监控器未收到 clear_cache 作业'
        Assert-UiSmoke ($script:T8RebootCalls -eq 0 -and $null -eq $script:BcUiLastCompletion) 'Task8 clear: 启动清空不得自动重启或提前完成'

        # Busy: every write action/capacity control disabled; read-only controls stay enabled; direct actions rejected.
        $t8BoxesBusyBefore = $script:T8Boxes.Count
        Update-BcMainUi -Window $main -Snapshot $t8ReadySnap -Sample $null -Prev $null -State $t8Ui
        $t8AllWriteDisabled = $true
        foreach ($t8Name in $t8WriteNames) {
            $t8Control = $main.FindName($t8Name)
            if ($null -eq $t8Control -or $t8Control.IsEnabled -eq $true) { $t8AllWriteDisabled = $false }
        }
        Assert-UiSmoke $t8AllWriteDisabled 'Task8 busy clear: 清空期间必须禁用全部写操作按钮'
        Assert-UiSmoke ($t8Input.IsEnabled -eq $false -and $t8Slider.IsEnabled -eq $false -and $t8BtnMax.IsEnabled -eq $false -and $t8BtnApply.IsEnabled -eq $false -and $t8BtnCancel.IsEnabled -eq $false) 'Task8 busy clear: 清空期间容量控件必须禁用'
        Assert-UiSmoke ($t8BtnRefresh.IsEnabled -eq $true -and $t8BtnOptions.IsEnabled -eq $true -and $t8BusyPanel.Visibility -eq [System.Windows.Visibility]::Visible -and [string]$t8JobStep.Text -like '*清空缓存*') ('Task8 busy clear: 只读操作/忙碌面板/步骤提示不符: ' + [string]$t8JobStep.Text)
        $t8LaunchMid = $script:T5LaunchLines.Count; $t8StartMid = $t5StartCalls.Count
        foreach ($t8BlockedAction in @('Stop', 'Delete', 'EditCapacity', 'UpdateDriver', 'ClearCache', 'ResetStats')) { Invoke-BcUiAction -Action $t8BlockedAction }
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq $t8LaunchMid -and $t5StartCalls.Count -eq $t8StartMid -and [object]::ReferenceEquals($script:ActiveJob, $t8ClearJob) -and $script:T8Boxes.Count -eq $t8BoxesBusyBefore) 'Task8 busy clear: 清空期间其他动作不得派发新作业或弹确认框'

        # Clear success: informational completion, charts retained for re-warmup, no reboot.
        # Re-seed chart series after the busy-state refresh above (which used a null sample to test placeholder clearing).
        $t8Ui.HitPoints.Clear(); $t8Ui.ReadPoints.Clear(); $t8Ui.WritePoints.Clear()
        [void]$t8Ui.HitPoints.Add(1.0); [void]$t8Ui.HitPoints.Add(2.0); [void]$t8Ui.HitPoints.Add(3.0)
        [void]$t8Ui.ReadPoints.Add(4.0); [void]$t8Ui.ReadPoints.Add(5.0); [void]$t8Ui.ReadPoints.Add(6.0)
        [void]$t8Ui.WritePoints.Add(7.0); [void]$t8Ui.WritePoints.Add(8.0); [void]$t8Ui.WritePoints.Add(9.0)
        $t8Ui.LastProcessedSample = $t8OldSample; $t8Ui.LastDerived = $null; $t8Ui.LastChartSampleTime = $t8T0
        $t8Ui.Monitor.Sync['LatestSample'] = $t8FreshSample
        $t8BoxBefore = $script:T8Boxes.Count
        $t8RebootBefore = $script:T8RebootCalls
        Complete-BcUiJob -Job $t8ClearJob -Result ([pscustomobject]@{ ok = $true; message = 'job-result-message'; action = 'Invalidate'; volumeId = 7; rebootRequired = $false })
        $t8ClearDone = $script:BcUiLastCompletion
        Assert-UiSmoke ($null -ne $t8ClearDone -and $t8ClearDone.Ok -eq $true -and [string]$t8ClearDone.Kind -eq 'clear_cache' -and $t8ClearDone.Recover -eq $false -and $t8ClearDone.RebootRequired -eq $false -and [int64]$t8ClearDone.Capacity -eq 0 -and [int64]$t8ClearDone.Blocks -eq 0 -and [string]$t8ClearDone.Message -like '*清空*重新预热*命中率*下降*逐步回升*F: 数据不受影响*') ('Task8 clear success: 完成记录不符: ' + (($t8ClearDone | Out-String).Trim()))
        $t8ClearLog = [string]$t8ClearJob.LogPath
        Assert-UiSmoke ([string]$t8ClearDone.LogPath -eq $t8ClearLog -and [string]$t8ClearDone.JobId -eq [string]$t8ClearJob.Id -and $null -eq $script:ActiveJob) 'Task8 clear success: LogPath/JobId/ActiveJob 不符'
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1)) 'Task8 clear success: 应显示一次完成提示'
        $t8ClearDoneBox = $script:T8Boxes[$t8BoxBefore]
        Assert-UiSmoke ([string]$t8ClearDoneBox.Title -notlike '*失败*' -and [string]$t8ClearDoneBox.Icon -eq 'Information' -and [string]$t8ClearDoneBox.Message -like '*清空*重新预热*命中率*') ('Task8 clear success: 完成提示不符: ' + [string]$t8ClearDoneBox.Title + ' / ' + [string]$t8ClearDoneBox.Message)
        Assert-UiSmoke ($script:T8RebootCalls -eq $t8RebootBefore) 'Task8 clear success: 清空完成不得自动重启'
        Assert-UiSmoke ($t8Ui.HitPoints.Count -eq 3 -and $t8Ui.ReadPoints.Count -eq 3 -and $t8Ui.WritePoints.Count -eq 3 -and [object]::ReferenceEquals($t8Ui.LastProcessedSample, $t8OldSample)) ('Task8 clear success: 清空成功后曲线应保留供重新预热观察: ' + $t8Ui.HitPoints.Count + '/' + $t8Ui.ReadPoints.Count + '/' + $t8Ui.WritePoints.Count)

        # Confirmed ResetStats: launches cache-ops.ps1 -Action ResetStats -VolumeId 7; busy gating applies; success clears charts.
        $t8Ui.HitPoints.Clear(); $t8Ui.ReadPoints.Clear(); $t8Ui.WritePoints.Clear()
        [void]$t8Ui.HitPoints.Add(10.0); [void]$t8Ui.HitPoints.Add(20.0); [void]$t8Ui.HitPoints.Add(30.0)
        [void]$t8Ui.ReadPoints.Add(11.0); [void]$t8Ui.ReadPoints.Add(21.0); [void]$t8Ui.ReadPoints.Add(31.0)
        [void]$t8Ui.WritePoints.Add(12.0); [void]$t8Ui.WritePoints.Add(22.0); [void]$t8Ui.WritePoints.Add(32.0)
        $t8Ui.LastProcessedSample = $t8OldSample; $t8Ui.LastDerived = $null; $t8Ui.LastChartSampleTime = $t8T0
        $t8Ui.Monitor.Sync['LatestSample'] = $t8FreshSample
        $script:BcUiLastCompletion = $null
        $t8LaunchBefore = $script:T5LaunchLines.Count; $t8StartBefore = $t5StartCalls.Count; $t8BoxBefore = $script:T8Boxes.Count
        $script:T8Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'ResetStats'
        $t8ResetJob = $script:ActiveJob
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1) -and $null -ne $t8ResetJob) 'Task8 reset: 确认后应启动重置统计作业'
        Assert-UiSmoke ([string]$t8ResetJob.Kind -eq 'reset_stats' -and [string]$t8ResetJob.Operation -eq 'reset_stats' -and [string]$t8ResetJob.Script -eq 'cache-ops.ps1' -and [string]$t8ResetJob.Title -like '*重置性能统计*' -and [string]$t8ResetJob.Id -match '^[0-9a-f]{32}$') ('Task8 reset: 作业元数据不符: ' + [string]$t8ResetJob.Kind + '/' + [string]$t8ResetJob.Operation + '/' + [string]$t8ResetJob.Script + '/' + [string]$t8ResetJob.Title)
        Assert-UiSmoke (@($t8ResetJob.Arguments).Count -eq 4 -and [string]$t8ResetJob.Arguments[0] -eq '-Action' -and [string]$t8ResetJob.Arguments[1] -eq 'ResetStats' -and [string]$t8ResetJob.Arguments[2] -eq '-VolumeId' -and [string]$t8ResetJob.Arguments[3] -eq '7') ('Task8 reset: 作业参数不符: ' + (@($t8ResetJob.Arguments) -join ' '))
        $t8ResetLaunchLine = [string]$script:T5LaunchLines[$script:T5LaunchLines.Count - 1]
        $t8ExpectedResetLaunch = '*-File "' + (Join-Path (Get-BcUiAppRoot) 'cache-ops.ps1') + '" -Action ResetStats -VolumeId 7 -JobId "' + [string]$t8ResetJob.Id + '"'
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq ($t8LaunchBefore + 1) -and $t8ResetLaunchLine -like $t8ExpectedResetLaunch -and [regex]::Matches($t8ResetLaunchLine, '-JobId').Count -eq 1) ('Task8 reset: 启动参数错误: ' + $t8ResetLaunchLine + ' expected=' + $t8ExpectedResetLaunch)
        Assert-UiSmoke ($t5StartCalls.Count -eq ($t8StartBefore + 1) -and [string]$t5StartCalls[$t5StartCalls.Count - 1].Kind -eq 'reset_stats') 'Task8 reset: 后台异步监控器未收到 reset_stats 作业'
        Assert-UiSmoke ($script:T8RebootCalls -eq 0 -and $null -eq $script:BcUiLastCompletion) 'Task8 reset: 启动重置统计不得自动重启或提前完成'

        $t8BoxesBusyBefore = $script:T8Boxes.Count
        Update-BcMainUi -Window $main -Snapshot $t8ReadySnap -Sample $null -Prev $null -State $t8Ui
        $t8AllWriteDisabled = $true
        foreach ($t8Name in $t8WriteNames) {
            $t8Control = $main.FindName($t8Name)
            if ($null -eq $t8Control -or $t8Control.IsEnabled -eq $true) { $t8AllWriteDisabled = $false }
        }
        Assert-UiSmoke $t8AllWriteDisabled 'Task8 busy reset: 重置统计期间必须禁用全部写操作按钮'
        Assert-UiSmoke ($t8BtnClear.IsEnabled -eq $false -and $t8BtnStats.IsEnabled -eq $false -and $t8BusyPanel.Visibility -eq [System.Windows.Visibility]::Visible -and [string]$t8JobStep.Text -like '*重置性能统计*' -and $t8BtnRefresh.IsEnabled -eq $true) ('Task8 busy reset: 忙碌状态/步骤提示不符: ' + [string]$t8JobStep.Text)
        $t8LaunchMid = $script:T5LaunchLines.Count; $t8StartMid = $t5StartCalls.Count
        foreach ($t8BlockedAction in @('Stop', 'Delete', 'EditCapacity', 'UpdateDriver', 'ClearCache', 'ResetStats')) { Invoke-BcUiAction -Action $t8BlockedAction }
        Assert-UiSmoke ($script:T5LaunchLines.Count -eq $t8LaunchMid -and $t5StartCalls.Count -eq $t8StartMid -and [object]::ReferenceEquals($script:ActiveJob, $t8ResetJob) -and $script:T8Boxes.Count -eq $t8BoxesBusyBefore) 'Task8 busy reset: 重置统计期间其他动作不得派发新作业或弹确认框'

        # Re-seed chart series before completion so the reset-success assertion proves baseline clearing plus suppression of the stale refreshed sample.
        $t8Ui.HitPoints.Clear(); $t8Ui.ReadPoints.Clear(); $t8Ui.WritePoints.Clear()
        [void]$t8Ui.HitPoints.Add(10.0); [void]$t8Ui.HitPoints.Add(20.0); [void]$t8Ui.HitPoints.Add(30.0)
        [void]$t8Ui.ReadPoints.Add(11.0); [void]$t8Ui.ReadPoints.Add(21.0); [void]$t8Ui.ReadPoints.Add(31.0)
        [void]$t8Ui.WritePoints.Add(12.0); [void]$t8Ui.WritePoints.Add(22.0); [void]$t8Ui.WritePoints.Add(32.0)
        $t8Ui.LastProcessedSample = $t8OldSample; $t8Ui.LastDerived = $null; $t8Ui.LastChartSampleTime = $t8T0
        $t8Ui.Monitor.Sync['LatestSample'] = $t8FreshSample
        $t8BoxBefore = $script:T8Boxes.Count
        $t8RebootBefore = $script:T8RebootCalls
        Complete-BcUiJob -Job $t8ResetJob -Result ([pscustomobject]@{ ok = $true; message = 'job-result-message'; action = 'ResetStats'; volumeId = 7; rebootRequired = $false })
        $t8ResetDone = $script:BcUiLastCompletion
        Assert-UiSmoke ($null -ne $t8ResetDone -and $t8ResetDone.Ok -eq $true -and [string]$t8ResetDone.Kind -eq 'reset_stats' -and $t8ResetDone.Recover -eq $false -and $t8ResetDone.RebootRequired -eq $false -and [string]$t8ResetDone.Message -like '*性能统计已重置*曲线*重新开始采样*') ('Task8 reset success: 完成记录不符: ' + (($t8ResetDone | Out-String).Trim()))
        Assert-UiSmoke ([string]$t8ResetDone.LogPath -eq [string]$t8ResetJob.LogPath -and [string]$t8ResetDone.JobId -eq [string]$t8ResetJob.Id -and $null -eq $script:ActiveJob) 'Task8 reset success: LogPath/JobId/ActiveJob 不符'
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1) -and [string]$script:T8Boxes[$t8BoxBefore].Icon -eq 'Information' -and [string]$script:T8Boxes[$t8BoxBefore].Title -notlike '*失败*' -and [string]$script:T8Boxes[$t8BoxBefore].Message -like '*统计已重置*曲线*') ('Task8 reset success: 完成提示不符: ' + [string]$script:T8Boxes[$t8BoxBefore].Message)
        Assert-UiSmoke ($script:T8RebootCalls -eq $t8RebootBefore) 'Task8 reset success: 重置统计完成不得自动重启'
        Assert-UiSmoke ($t8Ui.HitPoints.Count -eq 0 -and $t8Ui.ReadPoints.Count -eq 0 -and $t8Ui.WritePoints.Count -eq 0 -and $null -eq $t8Ui.LastProcessedSample -and $null -eq $t8Ui.LastDerived -and $null -eq $t8Ui.LastChartSampleTime) ('Task8 reset success: 成功后曲线/基线必须清空并忽略刷新时旧采样: ' + $t8Ui.HitPoints.Count + '/' + $t8Ui.ReadPoints.Count + '/' + $t8Ui.WritePoints.Count)

        # Clear failure: error + log path in dialog/completion, charts kept, no auto reboot.
        $t8Ui.Monitor.Sync['LatestSample'] = $t8FreshSample
        $t8Ui.HitPoints.Clear(); $t8Ui.ReadPoints.Clear(); $t8Ui.WritePoints.Clear()
        [void]$t8Ui.HitPoints.Add(1.5); [void]$t8Ui.HitPoints.Add(2.5); [void]$t8Ui.HitPoints.Add(3.5)
        [void]$t8Ui.ReadPoints.Add(4.5); [void]$t8Ui.ReadPoints.Add(5.5); [void]$t8Ui.ReadPoints.Add(6.5)
        [void]$t8Ui.WritePoints.Add(7.5); [void]$t8Ui.WritePoints.Add(8.5); [void]$t8Ui.WritePoints.Add(9.5)
        $t8Ui.LastProcessedSample = $t8OldSample; $t8Ui.LastDerived = $null; $t8Ui.LastChartSampleTime = $t8T0
        $script:BcUiLastCompletion = $null
        $t8LaunchBefore = $script:T5LaunchLines.Count
        $script:T8Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'ClearCache'
        $t8FailClearJob = $script:ActiveJob
        Assert-UiSmoke ($null -ne $t8FailClearJob -and [string]$t8FailClearJob.Kind -eq 'clear_cache' -and $script:T5LaunchLines.Count -eq ($t8LaunchBefore + 1)) 'Task8 clear failure: 未启动清空失败测试作业'
        $t8BoxBefore = $script:T8Boxes.Count; $t8RebootBefore = $script:T8RebootCalls
        Complete-BcUiJob -Job $t8FailClearJob -Result ([pscustomobject]@{ ok = $false; message = '模拟清空失败'; action = 'Invalidate'; volumeId = 7; rebootRequired = $false })
        $t8ClearFailed = $script:BcUiLastCompletion
        $t8FailClearLog = [string]$t8FailClearJob.LogPath
        Assert-UiSmoke ($null -ne $t8ClearFailed -and $t8ClearFailed.Ok -eq $false -and [string]$t8ClearFailed.Kind -eq 'clear_cache' -and $t8ClearFailed.RebootRequired -eq $false -and [string]$t8ClearFailed.Message -like '*清空缓存失败*模拟清空失败*日志：*' -and [string]$t8ClearFailed.LogPath -eq $t8FailClearLog -and [string]$t8ClearFailed.JobId -eq [string]$t8FailClearJob.Id) ('Task8 clear failure: 完成记录不符: ' + (($t8ClearFailed | Out-String).Trim()))
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1) -and [string]$script:T8Boxes[$t8BoxBefore].Title -like '*失败*' -and [string]$script:T8Boxes[$t8BoxBefore].Icon -eq 'Warning' -and [string]$script:T8Boxes[$t8BoxBefore].Message -like '*模拟清空失败*' -and [string]$script:T8Boxes[$t8BoxBefore].Message -like ('*' + $t8FailClearLog + '*')) ('Task8 clear failure: 失败弹框内容不符: ' + [string]$script:T8Boxes[$t8BoxBefore].Title + ' / ' + [string]$script:T8Boxes[$t8BoxBefore].Message)
        Assert-UiSmoke ($script:T8RebootCalls -eq $t8RebootBefore -and $null -eq $script:ActiveJob -and $t8Ui.HitPoints.Count -eq 3 -and $t8Ui.ReadPoints.Count -eq 3 -and $t8Ui.WritePoints.Count -eq 3 -and [object]::ReferenceEquals($t8Ui.LastProcessedSample, $t8OldSample)) 'Task8 clear failure: 失败后不得自动重启且应保留曲线/清除忙碌状态'

        # Reset stats failure: same error/log contract, charts kept.
        $script:BcUiLastCompletion = $null
        $t8Ui.Monitor.Sync['LatestSample'] = $t8FreshSample
        $t8Ui.HitPoints.Clear(); $t8Ui.ReadPoints.Clear(); $t8Ui.WritePoints.Clear()
        [void]$t8Ui.HitPoints.Add(1.1); [void]$t8Ui.HitPoints.Add(2.1); [void]$t8Ui.HitPoints.Add(3.1)
        [void]$t8Ui.ReadPoints.Add(4.1); [void]$t8Ui.ReadPoints.Add(5.1); [void]$t8Ui.ReadPoints.Add(6.1)
        [void]$t8Ui.WritePoints.Add(7.1); [void]$t8Ui.WritePoints.Add(8.1); [void]$t8Ui.WritePoints.Add(9.1)
        $t8Ui.LastProcessedSample = $t8OldSample; $t8Ui.LastDerived = $null; $t8Ui.LastChartSampleTime = $t8T0
        $t8LaunchBefore = $script:T5LaunchLines.Count
        $script:T8Answers.Enqueue([System.Windows.MessageBoxResult]::Yes)
        Invoke-BcUiAction -Action 'ResetStats'
        $t8FailResetJob = $script:ActiveJob
        Assert-UiSmoke ($null -ne $t8FailResetJob -and [string]$t8FailResetJob.Kind -eq 'reset_stats' -and $script:T5LaunchLines.Count -eq ($t8LaunchBefore + 1)) 'Task8 reset failure: 未启动重置统计失败测试作业'
        $t8BoxBefore = $script:T8Boxes.Count; $t8RebootBefore = $script:T8RebootCalls
        Complete-BcUiJob -Job $t8FailResetJob -Result ([pscustomobject]@{ ok = $false; message = '模拟重置失败'; action = 'ResetStats'; volumeId = 7; rebootRequired = $false })
        $t8ResetFailed = $script:BcUiLastCompletion
        $t8FailResetLog = [string]$t8FailResetJob.LogPath
        Assert-UiSmoke ($null -ne $t8ResetFailed -and $t8ResetFailed.Ok -eq $false -and [string]$t8ResetFailed.Kind -eq 'reset_stats' -and $t8ResetFailed.RebootRequired -eq $false -and [string]$t8ResetFailed.Message -like '*重置统计失败*模拟重置失败*日志：*' -and [string]$t8ResetFailed.LogPath -eq $t8FailResetLog -and [string]$t8ResetFailed.JobId -eq [string]$t8FailResetJob.Id) ('Task8 reset failure: 完成记录不符: ' + (($t8ResetFailed | Out-String).Trim()))
        Assert-UiSmoke ($script:T8Boxes.Count -eq ($t8BoxBefore + 1) -and [string]$script:T8Boxes[$t8BoxBefore].Title -like '*失败*' -and [string]$script:T8Boxes[$t8BoxBefore].Icon -eq 'Warning' -and [string]$script:T8Boxes[$t8BoxBefore].Message -like '*模拟重置失败*' -and [string]$script:T8Boxes[$t8BoxBefore].Message -like ('*' + $t8FailResetLog + '*')) ('Task8 reset failure: 失败弹框内容不符: ' + [string]$script:T8Boxes[$t8BoxBefore].Title + ' / ' + [string]$script:T8Boxes[$t8BoxBefore].Message)
        Assert-UiSmoke ($script:T8RebootCalls -eq $t8RebootBefore -and $null -eq $script:ActiveJob -and $t8Ui.HitPoints.Count -eq 3 -and $t8Ui.ReadPoints.Count -eq 3 -and $t8Ui.WritePoints.Count -eq 3 -and [object]::ReferenceEquals($t8Ui.LastProcessedSample, $t8OldSample)) 'Task8 reset failure: 失败后不得自动重启且应保留曲线/清除忙碌状态'
    } finally {
        Set-Item -Path Function:\Show-BcMessageBox -Value $t8OrigMsgBox
        Set-Item -Path Function:\Invoke-BcRebootNow -Value $t8OrigRebootNow
        $script:UiState = $t8OrigUiState; $script:UiWindow = $t8OrigUiWindow; $script:ActiveJob = $t8OrigActiveJob; $script:BcUiLastCompletion = $t8OrigCompletion
        Reset-BcCapacityEditState
        Remove-Variable -Name T8Boxes,T8Answers,T8RebootCalls -Scope Script -ErrorAction SilentlyContinue
    }
    } finally {
        Set-Item -Path Function:\Start-BcJobMonitorAsync -Value $t5OrigMonitor
        Set-Item -Path Function:\Write-BcLog -Value $t5OrigLog
        Set-Item -Path Function:\Get-BcJobResultPath -Value $t5OrigResultPath
        Set-Item -Path Function:\Get-BcJobLogPath -Value $t5OrigLogPath
        Set-Item -Path Function:\Update-BcJobUi -Value $t5OrigJobUi
        Remove-Item -Path Function:\Start-Process -ErrorAction SilentlyContinue
        $script:BcResizeConfirmHandler = $t5OrigConfirm; $script:BcResizeRecoverConfirmHandler = $t5OrigRecoverConfirm; $script:BcTaskWizardHandler = $t5OrigWizard
        $script:UiState = $t5OrigState; $script:UiWindow = $t5OrigWindow; $script:ActiveJob = $t5OrigActive; $script:PhysicalTestMode = $t5OrigPhysical
        Remove-Variable -Name T5OffCtx,T5OffRecoverCtx,T5OffWizard,T5OffStoppedCtx,T5LaunchLines -Scope Script -ErrorAction SilentlyContinue
    }
} finally {
    foreach ($window in @($script:UiWindows)) {
        try { $window.Close() } catch { }
    }
    if ($null -ne $script:UiApp) {
        try { $script:UiApp.Resources.MergedDictionaries.Clear() } catch { }
        try { $script:UiApp.Resources.Clear() } catch { }
    }
    if (Test-Path -LiteralPath $tempDir) {
        try { Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction Stop } catch { }
    }
}

Write-Host 'PASS ui xaml smoke'
