#requires -Version 5.1
Set-StrictMode -Version 2.0

function Import-BcWpfAssemblies {
    [CmdletBinding()]
    param()

    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml -ErrorAction Stop
}

function Assert-BcWpfStaThread {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Operation)

    if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
        throw "$Operation 必须在 STA 线程运行。请使用 powershell.exe -STA 或在 WPF Dispatcher 线程调用。"
    }
}

function Get-BcXamlFailureInfo {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][System.Exception]$Exception)

    $messages = New-Object System.Collections.Generic.List[string]
    $isXmlFailure = $false
    $current = $Exception
    $depth = 0
    while ($null -ne $current -and $depth -lt 16) {
        if (-not [string]::IsNullOrWhiteSpace($current.Message)) {
            $messages.Add([string]$current.Message)
        }
        if (($current -is [System.Xml.XmlException]) -or ($current -is [System.Windows.Markup.XamlParseException])) {
            $isXmlFailure = $true
        }
        $current = $current.InnerException
        $depth++
    }
    $text = $messages -join ' | '
    return [pscustomobject]@{
        Text = $text
        IsDtd = [bool]($text -match '(?i)DTD|DOCTYPE|Prohibit|禁止')
        IsXml = ($isXmlFailure -or [bool]($text -match '(?i)XML|undeclared prefix|root element is missing|unexpected end|格式错误'))
    }
}

function Read-BcXamlFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    Assert-BcWpfStaThread -Operation 'Read-BcXamlFile'
    Import-BcWpfAssemblies

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "XAML 样式文件不存在或不是普通文件：$Path"
    }
    $fullPath = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $settings = New-Object System.Xml.XmlReaderSettings
    $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.IgnoreComments = $true
    $settings.IgnoreProcessingInstructions = $true
    $settings.CloseInput = $false

    $stream = $null
    $reader = $null
    try {
        try {
            $stream = [System.IO.File]::Open($fullPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        }
        catch {
            throw "无法打开 XAML 样式文件：$fullPath。$($_.Exception.Message)"
        }
        $reader = [System.Xml.XmlReader]::Create($stream, $settings)
        try {
            $result = [System.Windows.Markup.XamlReader]::Load($reader)
        }
        catch {
            $failure = Get-BcXamlFailureInfo -Exception $_.Exception
            if ($failure.IsDtd) {
                throw "禁止在 XAML 中使用 DTD/DOCTYPE：$fullPath"
            }
            if ($failure.IsXml) {
                throw "XML 格式错误，无法加载 XAML：$fullPath。$($failure.Text)"
            }
            throw "XAML 无法加载：$fullPath。$($failure.Text)"
        }
        if ($null -eq $result) {
            throw "XAML 文件没有产生根对象：$fullPath"
        }
        return $result
    }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $stream) { $stream.Dispose() }
    }
}

function Initialize-BcWpfApplication {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateNotNullOrEmpty()]
        [string]$StylesPath
    )

    Assert-BcWpfStaThread -Operation 'Initialize-BcWpfApplication'
    Import-BcWpfAssemblies

    # 每次调用都先读取并校验候选资源，再决定是否创建或修改 Application。
    # 这样即使已有活动 Application，也不会因为缺少标记或样式键而只复用旧资源、静默忽略错误文件。
    $loaded = Read-BcXamlFile -Path $StylesPath
    $markerKey = 'BcStylesResourceKey'
    if (-not ($loaded -is [System.Windows.ResourceDictionary])) {
        throw "样式文件根节点必须是 ResourceDictionary：$StylesPath"
    }
    if (-not $loaded.Contains($markerKey)) {
        throw "样式文件缺少资源标记 $markerKey：$StylesPath"
    }
    $requiredKeys = @(
        'BrushBg','BrushCard','BrushBorder','BrushText','BrushMuted','BrushAccent','BrushSuccess','BrushWarning','BrushDanger',
        'BrushAccentSoft','BrushSuccessSoft','BrushWarningSoft','BrushDangerSoft','BrushNeutralSoft','BrushFocus','BrushChartGrid','BrushChartSecondary',
        'CardBorder','PrimaryButton','SecondaryButton','DangerButton','IconButton','InputTextBox','LogTextBox','OptionsNavItem',
        'TitleText','CaptionText','CardTitleText','SectionTitleText','BodyText','MutedText','KpiLabelText','KpiValueText','BadgeText','LogText',
        'BcButtonTemplate','BcTextBoxTemplate','BcMultilineTextBoxTemplate','AppFontFamily','CodeFontFamily'
    )
    $missingKeys = New-Object System.Collections.Generic.List[string]
    foreach ($key in $requiredKeys) {
        if (-not $loaded.Contains($key)) { $missingKeys.Add($key) }
    }
    if ($missingKeys.Count -gt 0) {
        throw "样式文件缺少必需的资源键：$($missingKeys -join ', ')（$StylesPath）"
    }

    $app = [System.Windows.Application]::Current
    if ($null -eq $app) {
        $app = New-Object System.Windows.Application
        $app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown
    }

    # 无窗口调用时也保持进程存活，由调用方决定何时 Shutdown。
    $app.ShutdownMode = [System.Windows.ShutdownMode]::OnExplicitShutdown

    $existing = $null
    foreach ($dictionary in @($app.Resources.MergedDictionaries)) {
        if ($null -ne $dictionary -and $dictionary.Contains($markerKey)) {
            $existing = $dictionary
            break
        }
    }

    if ($null -eq $existing) {
        $app.Resources.MergedDictionaries.Add($loaded)
    }

    return $app
}
