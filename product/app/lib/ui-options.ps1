#requires -Version 5.1
# Task 6: options dialog (general / monitor / logs / about) model + WPF adapter.
# Every filesystem/version/log lookup for the dialog runs in a background runspace;
# the UI thread only consumes an in-memory synchronized dictionary snapshot.

$script:BcOptionsActiveDialog = $null
$script:BcOptionsPersistHandler = $null
$script:BcOptionsRuntimeApplyHandler = $null
$script:BcOptionsNotifyHandler = $null
$script:BcOptionsClipboardHandler = $null
$script:BcOptionsProcessStartHandler = $null
$script:BcOptionsXamlText = $null
$script:BcOptionsXamlAsync = $null
$script:BcOptionsWiredWindows = @{}

function Get-BcOptionsHook {
    param([string]$Name)
    $v = Get-Variable -Name $Name -Scope Script -ErrorAction SilentlyContinue
    if ($null -eq $v) { return $null }
    return $v.Value
}

function Get-BcOptionsMetaValue {
    param($Object, [string]$Name, $Default = '')
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    try { return (Get-BcUiProp -Object $Object -Name $Name -Default $Default) } catch { return $Default }
}

function Get-BcOptionsResultValue {
    param($Options)
    if ($null -eq $Options) { return $null }
    return $Options.Result
}

function Set-BcOptionsResultValue {
    param($Options, $Value)
    if ($null -eq $Options) { return }
    $Options.Result = $Value
}

function Close-BcOptionsDialogWorker {
    param($Options)
    if ($null -eq $Options) { return }
    try {
        $worker = $Options.MetadataWorker
        if ($null -ne $worker) {
            if ($worker.Async.IsCompleted) { try { [void]$worker.PowerShell.EndInvoke($worker.Async) } catch { }; try { $worker.PowerShell.Dispose() } catch { } }
        }
    } catch { }
}

function Get-BcOptionsAboutText {
    param($Options)
    if ($null -eq $Options) { return '' }
    $product = [string]$Options.ProductVersion
    if ([string]::IsNullOrWhiteSpace($product)) { $product = '未知' }
    $driver = [string]$Options.DriverVersion
    if ([string]::IsNullOrWhiteSpace($driver)) { $driver = '未知' }
    $signText = '测试签名状态：未知（尚未取得状态快照）'
    if ($null -ne $Options.TestSigning) {
        if ([bool]$Options.TestSigning) { $signText = '测试签名状态：已开启（当前以测试签名模式运行）' }
        else { $signText = '测试签名状态：未开启（仅正式签名驱动可加载）' }
    }
    $docs = '产品文档：未找到（请检查安装目录中的 README.txt）'
    if (-not [string]::IsNullOrWhiteSpace([string]$Options.DocsPath)) { $docs = '产品文档：' + [string]$Options.DocsPath }
    $lines = @(
        '机械盘加速（BlockCache）整盘缓存管理界面',
        ('产品版本：' + $product),
        ('驱动版本：' + $driver),
        $signText,
        $docs,
        '本地离线帮助：本页只显示本机版本与文档入口，不联网检查更新。',
        '文档入口可在后台读取完成后点击“打开产品文档”查看。'
    )
    return ($lines -join "`r`n")
}

function Initialize-BcOptionsModel {
    param(
        $Window = $null,
        $Settings = $null,
        $Snapshot = $null,
        [string]$AppRoot = '',
        [string]$LogsDir = '',
        $Metadata = $null
    )
    if ([string]::IsNullOrWhiteSpace($AppRoot)) {
        try { if (Get-Command Get-BcUiAppRoot -ErrorAction SilentlyContinue) { $AppRoot = [string](Get-BcUiAppRoot) } } catch { $AppRoot = '' }
    }
    $base = $null
    if ($null -ne $Settings) { $base = Merge-BcUiSettings -Object $Settings } else { $base = Get-BcDefaultUiSettings }
    $working = Merge-BcUiSettings -Object $base
    $original = Merge-BcUiSettings -Object $base
    $driver = ''
    $testSigning = $null
    if ($null -ne $Snapshot) {
        $driver = [string](Get-BcUiProp -Object $Snapshot -Name 'DriverVersion' -Default '')
        $ts = Get-BcUiProp -Object $Snapshot -Name 'TestSigning' -Default $null
        if ($null -ne $ts) { $testSigning = [bool]$ts }
    }
    $logDir = ''
    $latest = ''
    $product = ''
    $docs = ''
    $done = $false
    $err = ''
    if ($null -ne $Metadata) {
        $done = [bool](Get-BcOptionsMetaValue -Object $Metadata -Name 'Done' -Default $false)
        $err = [string](Get-BcOptionsMetaValue -Object $Metadata -Name 'Error' -Default '')
        $logDir = [string](Get-BcOptionsMetaValue -Object $Metadata -Name 'LogDir' -Default '')
        $latest = [string](Get-BcOptionsMetaValue -Object $Metadata -Name 'LatestLog' -Default '')
        $product = [string](Get-BcOptionsMetaValue -Object $Metadata -Name 'ProductVersion' -Default '')
        $docs = [string](Get-BcOptionsMetaValue -Object $Metadata -Name 'DocsPath' -Default '')
    }
    if ([string]::IsNullOrWhiteSpace($logDir) -and -not [string]::IsNullOrWhiteSpace($LogsDir)) { $logDir = $LogsDir }
    $options = [pscustomobject]@{
        Window = $Window
        Owner = $null
        Settings = $working
        Original = $original
        Snapshot = $Snapshot
        AppRoot = $AppRoot
        LogDir = $logDir
        LatestLog = $latest
        ProductVersion = $product
        DriverVersion = $driver
        TestSigning = $testSigning
        DocsPath = $docs
        Metadata = $Metadata
        MetadataDone = $done
        MetadataError = $err
        MetadataWorker = $null
        Syncing = $false
        AppliedCount = 0
        Result = $null
        CloseRequested = $false
        CancelRequested = $false
        PersistError = ''
        StatusMessage = ''
        UiControls = @{}
    }
    return $options
}

function Sync-BcOptionsMetadata {
    param($Options)
    if ($null -eq $Options) { return $false }
    $meta = $Options.Metadata
    if ($null -eq $meta) { return $false }
    $wasDone = [bool]$Options.MetadataDone
    $wasLog = [string]$Options.LogDir
    $wasLatest = [string]$Options.LatestLog
    $wasProduct = [string]$Options.ProductVersion
    $wasDocs = [string]$Options.DocsPath
    $done = [bool](Get-BcOptionsMetaValue -Object $meta -Name 'Done' -Default $false)
    $err = [string](Get-BcOptionsMetaValue -Object $meta -Name 'Error' -Default '')
    $logDir = [string](Get-BcOptionsMetaValue -Object $meta -Name 'LogDir' -Default '')
    $latest = [string](Get-BcOptionsMetaValue -Object $meta -Name 'LatestLog' -Default '')
    $product = [string](Get-BcOptionsMetaValue -Object $meta -Name 'ProductVersion' -Default '')
    $docs = [string](Get-BcOptionsMetaValue -Object $meta -Name 'DocsPath' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($logDir)) { $Options.LogDir = $logDir }
    if (-not [string]::IsNullOrWhiteSpace($latest)) { $Options.LatestLog = $latest }
    if (-not [string]::IsNullOrWhiteSpace($product)) { $Options.ProductVersion = $product }
    if (-not [string]::IsNullOrWhiteSpace($docs)) { $Options.DocsPath = $docs }
    if ($done) { $Options.MetadataDone = $true }
    if (-not [string]::IsNullOrWhiteSpace($err)) { $Options.MetadataError = $err }
    $changed = ($wasDone -ne [bool]$Options.MetadataDone) -or ($wasLog -ne [string]$Options.LogDir) -or ($wasLatest -ne [string]$Options.LatestLog) -or ($wasProduct -ne [string]$Options.ProductVersion) -or ($wasDocs -ne [string]$Options.DocsPath)
    if ($changed -and $null -ne $Options.Window) { Update-BcOptionsUi -Options $Options }
    return $changed
}

function Initialize-BcOptionsDynamicControls {
    param($Window)
    $map = @{}
    if ($null -eq $Window) { return $map }
    $about = $Window.FindName('PnlOptionAbout')
    if ($null -eq $about) { return $map }
    $existing = $null
    foreach ($ch in @($about.Children)) { if ($ch -is [System.Windows.Controls.Button] -and $ch.Name -eq 'BtnOpenDocs') { $existing = $ch; break } }
    if ($null -eq $existing) {
        $btn = New-Object System.Windows.Controls.Button
        $btn.Name = 'BtnOpenDocs'
        $btn.Content = '打开产品文档'
        [System.Windows.Automation.AutomationProperties]::SetName($btn, '打开产品文档入口')
        $btn.ToolTip = '在本地打开产品 README 文档（不联网）'
        $btn.TabIndex = 8
        $btn.Margin = New-Object System.Windows.Thickness(0, 10, 0, 0)
        $btn.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
        $btn.MinWidth = 120
        $btn.Padding = New-Object System.Windows.Thickness(12, 5, 12, 5)
        [void]$about.Children.Add($btn)
        $existing = $btn
    }
    $map['BtnOpenDocs'] = $existing
    return $map
}

function Update-BcOptionsUi {
    param($Options)
    if ($null -eq $Options) { return }
    $win = $Options.Window
    if ($null -eq $win) { return }
    if ([bool]$Options.Syncing) { return }
    $Options.Syncing = $true
    try {
        $c = $Options.UiControls
        $find = { param($n) if ($c.ContainsKey($n) -and $null -ne $c[$n]) { return $c[$n] }; return $win.FindName($n) }
        $w = $Options.Settings
        $nav = & $find 'OptionsNav'
        $navIndex = 0
        if ($null -ne $nav -and $nav.SelectedIndex -ge 0) { $navIndex = [int]$nav.SelectedIndex }
        $panels = @((& $find 'PnlOptionGeneral'), (& $find 'PnlOptionMonitor'), (& $find 'PnlOptionLogs'), (& $find 'PnlOptionAbout'))
        for ($i = 0; $i -lt 4; $i++) {
            $p = $panels[$i]
            if ($null -ne $p) {
                $vis = [System.Windows.Visibility]::Collapsed
                if ($i -eq $navIndex) { $vis = [System.Windows.Visibility]::Visible }
                $p.Visibility = $vis
            }
        }
        $cmbCap = & $find 'CmbDefaultCapacity'
        if ($null -ne $cmbCap) {
            $capIdx = 0
            $mode = [string](Get-BcUiProp -Object $w -Name 'DefaultCapacityMode' -Default 'max')
            if ($mode -eq '32gib') { $capIdx = 1 } elseif ($mode -eq 'last') { $capIdx = 2 }
            if ($cmbCap.Items.Count -ge 3) { if ($cmbCap.SelectedIndex -ne $capIdx) { $cmbCap.SelectedIndex = $capIdx } }
        }
        $cmbSample = & $find 'CmbSampleInterval'
        if ($null -ne $cmbSample) {
            $ms = [int](Get-BcUiProp -Object $w -Name 'SampleIntervalMs' -Default 1000)
            $sampleIdx = 0
            if ($ms -eq 2000) { $sampleIdx = 1 } elseif ($ms -eq 5000) { $sampleIdx = 2 }
            if ($cmbSample.Items.Count -ge 3) { if ($cmbSample.SelectedIndex -ne $sampleIdx) { $cmbSample.SelectedIndex = $sampleIdx } }
        }
        $cmbChart = & $find 'CmbChartWindow'
        if ($null -ne $cmbChart) {
            $sec = [int](Get-BcUiProp -Object $w -Name 'ChartWindowSeconds' -Default 120)
            $chartIdx = 1
            if ($sec -eq 60) { $chartIdx = 0 } elseif ($sec -eq 300) { $chartIdx = 2 }
            if ($cmbChart.Items.Count -ge 3) { if ($cmbChart.SelectedIndex -ne $chartIdx) { $cmbChart.SelectedIndex = $chartIdx } }
        }
        $chkRemember = & $find 'ChkRememberWindow'
        if ($null -ne $chkRemember) {
            $desired = [bool](Get-BcUiProp -Object $w -Name 'RememberWindow' -Default $true)
            if ([bool]$chkRemember.IsChecked -ne $desired) { $chkRemember.IsChecked = $desired }
        }
        foreach ($n in @('BtnResetOptions', 'BtnOptionsApply', 'BtnOptionsCancel', 'BtnOptionsOk')) {
            $b = & $find $n
            if ($null -ne $b) { $b.IsEnabled = $true }
        }
        $txtLog = & $find 'TxtLogDir'
        if ($null -ne $txtLog) {
            $txtLog.IsReadOnly = $true
            if (-not [string]::IsNullOrWhiteSpace([string]$Options.LogDir)) { $txtLog.Text = [string]$Options.LogDir }
            else { $txtLog.Text = '日志目录暂不可用（后台正在查询）' }
        }
        $hasDir = (-not [string]::IsNullOrWhiteSpace([string]$Options.LogDir))
        $hasLatest = (-not [string]::IsNullOrWhiteSpace([string]$Options.LatestLog))
        $hasDocs = (-not [string]::IsNullOrWhiteSpace([string]$Options.DocsPath))
        $btnCopy = & $find 'BtnCopyLogDir'; if ($null -ne $btnCopy) { $btnCopy.IsEnabled = $hasDir }
        $btnOpen = & $find 'BtnOpenLogDir'; if ($null -ne $btnOpen) { $btnOpen.IsEnabled = $hasDir }
        $btnLatest = & $find 'BtnOpenLatestLog'; if ($null -ne $btnLatest) { $btnLatest.IsEnabled = $hasLatest }
        $docsBtn = $c['BtnOpenDocs']; if ($null -eq $docsBtn) { $docsBtn = & $find 'BtnOpenDocs' }
        if ($null -ne $docsBtn) { $docsBtn.IsEnabled = $hasDocs }
        $txtAbout = & $find 'TxtAbout'
        if ($null -ne $txtAbout) { $txtAbout.Text = Get-BcOptionsAboutText -Options $Options }
    } finally {
        $Options.Syncing = $false
    }
}

function Attach-BcOptionsWindow {
    param($Options, $Window)
    if ($null -eq $Options -or $null -eq $Window) { return }
    $script:BcOptionsActiveDialog = $Options
    $Options.Window = $Window
    $Options.UiControls = Initialize-BcOptionsDynamicControls -Window $Window
    $windowKey = [string]$Window.GetHashCode()
    if ($script:BcOptionsWiredWindows.ContainsKey($windowKey)) {
        Update-BcOptionsUi -Options $Options
        return
    }
    $script:BcOptionsWiredWindows[$windowKey] = $true
    $c = $Options.UiControls
    $find = { param($n) if ($c.ContainsKey($n) -and $null -ne $c[$n]) { return $c[$n] }; return $Window.FindName($n) }
    $nav = & $find 'OptionsNav'
    if ($null -ne $nav) {
        $nav.Add_SelectionChanged({
            $o = $script:BcOptionsActiveDialog
            if ($null -eq $o -or [bool]$o.Syncing) { return }
            Update-BcOptionsUi -Options $o
        })
    }
    $cmbCap = & $find 'CmbDefaultCapacity'
    if ($null -ne $cmbCap) {
        $cmbCap.Add_SelectionChanged({
            $o = $script:BcOptionsActiveDialog
            if ($null -eq $o -or [bool]$o.Syncing) { return }
            $cmb = $script:BcOptionsActiveDialog.Window.FindName('CmbDefaultCapacity')
            if ($null -eq $cmb -or $cmb.SelectedIndex -lt 0) { return }
            $mode = 'max'
            if ($cmb.SelectedIndex -eq 1) { $mode = '32gib' } elseif ($cmb.SelectedIndex -eq 2) { $mode = 'last' }
            $o.Settings.DefaultCapacityMode = $mode
            $o.PersistError = ''; $o.StatusMessage = ''
            Update-BcOptionsUi -Options $o
        })
    }
    $cmbSample = & $find 'CmbSampleInterval'
    if ($null -ne $cmbSample) {
        $cmbSample.Add_SelectionChanged({
            $o = $script:BcOptionsActiveDialog
            if ($null -eq $o -or [bool]$o.Syncing) { return }
            $cmb = $script:BcOptionsActiveDialog.Window.FindName('CmbSampleInterval')
            if ($null -eq $cmb -or $cmb.SelectedIndex -lt 0) { return }
            $ms = 1000
            if ($cmb.SelectedIndex -eq 1) { $ms = 2000 } elseif ($cmb.SelectedIndex -eq 2) { $ms = 5000 }
            $o.Settings.SampleIntervalMs = $ms
            $o.PersistError = ''; $o.StatusMessage = ''
            Update-BcOptionsUi -Options $o
        })
    }
    $cmbChart = & $find 'CmbChartWindow'
    if ($null -ne $cmbChart) {
        $cmbChart.Add_SelectionChanged({
            $o = $script:BcOptionsActiveDialog
            if ($null -eq $o -or [bool]$o.Syncing) { return }
            $cmb = $script:BcOptionsActiveDialog.Window.FindName('CmbChartWindow')
            if ($null -eq $cmb -or $cmb.SelectedIndex -lt 0) { return }
            $sec = 120
            if ($cmb.SelectedIndex -eq 0) { $sec = 60 } elseif ($cmb.SelectedIndex -eq 2) { $sec = 300 }
            $o.Settings.ChartWindowSeconds = $sec
            $o.PersistError = ''; $o.StatusMessage = ''
            Update-BcOptionsUi -Options $o
        })
    }
    $chkRemember = & $find 'ChkRememberWindow'
    if ($null -ne $chkRemember) {
        $handler = {
            $o = $script:BcOptionsActiveDialog
            if ($null -eq $o -or [bool]$o.Syncing) { return }
            $chk = $script:BcOptionsActiveDialog.Window.FindName('ChkRememberWindow')
            if ($null -eq $chk) { return }
            $o.Settings.RememberWindow = [bool]$chk.IsChecked
            $o.PersistError = ''; $o.StatusMessage = ''
        }
        $chkRemember.Add_Checked($handler); $chkRemember.Add_Unchecked($handler)
    }
    $btnReset = & $find 'BtnResetOptions'; if ($null -ne $btnReset) { $btnReset.Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsReset -Options $o) } }) }
    $btnApply = & $find 'BtnOptionsApply'; if ($null -ne $btnApply) { $btnApply.Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsApply -Options $o) } }) }
    $btnOk = & $find 'BtnOptionsOk'; if ($null -ne $btnOk) { $btnOk.Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsApply -Options $o -Close) } }) }
    $btnCancel = & $find 'BtnOptionsCancel'; if ($null -ne $btnCancel) { $btnCancel.Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsCancel -Options $o) } }) }
    $btnCopy = & $find 'BtnCopyLogDir'; if ($null -ne $btnCopy) { $btnCopy.Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsCopyLog -Options $o) } }) }
    $btnOpen = & $find 'BtnOpenLogDir'; if ($null -ne $btnOpen) { $btnOpen.Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsOpenLogDir -Options $o) } }) }
    $btnLatest = & $find 'BtnOpenLatestLog'; if ($null -ne $btnLatest) { $btnLatest.Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsOpenLatestLog -Options $o) } }) }
    if ($null -ne $c['BtnOpenDocs']) { $c['BtnOpenDocs'].Add_Click({ $o = $script:BcOptionsActiveDialog; if ($null -ne $o) { [void](Invoke-BcOptionsOpenDocs -Options $o) } }) }
    $Window.Add_Closing({
        param($s, $e)
        try {
            $o = $script:BcOptionsActiveDialog
            if ($null -eq $o) { return }
            if (-not [bool]$o.CloseRequested) {
                # User closed the dialog via title-bar X / Alt+F4: discard edits and
                # let WPF finish the close. Never call Close() from inside Closing
                # (a re-entrant Close throws InvalidOperationException, which kills
                # the whole PowerShell process with no log line).
                [void](Invoke-BcOptionsCancel -Options $o)
            }
        } catch {
            try { Write-BcLog ("options closing error: " + $_.Exception.Message) } catch { }
        }
    })
    Update-BcOptionsUi -Options $Options
}

function Invoke-BcOptionsReset {
    param($Options)
    if ($null -eq $Options) { return $false }
    $Options.Settings = Merge-BcUiSettings -Object (Get-BcDefaultUiSettings)
    $Options.PersistError = ''
    $Options.StatusMessage = '已恢复默认选项（尚未保存，点击“应用”或“确定”后生效）。'
    Update-BcOptionsUi -Options $Options
    return $true
}

function Invoke-BcOptionsApply {
    param($Options, [switch]$Close)
    if ($null -eq $Options) { return $false }
    $candidate = $null
    try { $candidate = Merge-BcUiSettings -Object $Options.Settings } catch { $Options.PersistError = ('设置校验失败：' + [string]$_.Exception.Message); Update-BcOptionsUi -Options $Options; return $false }
    # Keep the most recent cache allocation visible to the wizard's "last capacity"
    # preference. A saved non-zero user choice is newer than the last successful
    # snapshot (for example after a failed install), so only backfill from the
    # snapshot when no saved choice exists. Never mutate the caller seed.
    try {
        $savedLast = [int64]0
        if ($null -ne $candidate.LastCapacityBytes) { $savedLast = [int64]$candidate.LastCapacityBytes }
        if ($savedLast -le 0) {
            $snapState = Get-BcUiProp -Object $Options.Snapshot -Name 'State' -Default $null
            if ($null -ne $snapState) {
                $lastRaw = Get-BcUiProp -Object $snapState -Name 'cacheDataBytes' -Default $null
                $lastVal = [int64]0
                if ($null -ne $lastRaw -and [int64]::TryParse([string]$lastRaw, [ref]$lastVal) -and $lastVal -gt 0 -and $lastVal -le [int64]1099511627776) {
                    $candidate.LastCapacityBytes = [int64]$lastVal
                }
            }
        }
    } catch { }
    $Options.PersistError = ''
    $persist = Get-BcOptionsHook -Name 'BcOptionsPersistHandler'
    try {
        if ($null -ne $persist) { & $persist $candidate }
        else { if (Get-Command Save-BcUiSettings -ErrorAction SilentlyContinue) { Save-BcUiSettings -Settings $candidate } }
    } catch {
        $Options.PersistError = ('保存设置失败：' + [string]$_.Exception.Message)
        $Options.StatusMessage = ''
        Update-BcOptionsUi -Options $Options
        return $false
    }
    $Options.Settings = $candidate
    $Options.Original = Merge-BcUiSettings -Object $candidate
    Set-BcOptionsResultValue -Options $Options -Value $candidate
    $Options.AppliedCount = [int]$Options.AppliedCount + 1
    $Options.StatusMessage = '设置已保存并应用。'
    $runtime = Get-BcOptionsHook -Name 'BcOptionsRuntimeApplyHandler'
    if ($null -ne $runtime) {
        try { & $runtime $candidate } catch { $Options.StatusMessage = '设置已保存，但实时刷新部分失败；将在下次刷新时生效。' }
    }
    if ($Close) {
        $Options.CloseRequested = $true
        try { if ($null -ne $Options.Window -and $Options.Window -is [System.Windows.Window]) { $Options.Window.Close() } } catch { }
    }
    Update-BcOptionsUi -Options $Options
    return $true
}

function Invoke-BcOptionsCancel {
    param($Options)
    if ($null -eq $Options) { return $false }
    $Options.Result = $null
    $Options.CancelRequested = $true
    $Options.CloseRequested = $true
    $Options.PersistError = ''
    $Options.StatusMessage = ''
    Update-BcOptionsUi -Options $Options
    return $true
}

function Send-BcOptionsNotice {
    param($Options, [string]$Message)
    if ($null -ne $Options) { $Options.StatusMessage = $Message }
    $hook = Get-BcOptionsHook -Name 'BcOptionsNotifyHandler'
    if ($null -ne $hook) { & $hook $Message; return }
    try { if (Get-Command Show-BcMessageBox -ErrorAction SilentlyContinue) { [void](Show-BcMessageBox -Message $Message -Title '机械盘加速') } } catch { }
}

function Invoke-BcOptionsCopyLog {
    param($Options)
    if ($null -eq $Options) { return $false }
    $dir = [string]$Options.LogDir
    if ([string]::IsNullOrWhiteSpace($dir)) { Send-BcOptionsNotice -Options $Options -Message '日志目录暂不可用。'; return $false }
    try {
        $clip = Get-BcOptionsHook -Name 'BcOptionsClipboardHandler'
        if ($null -ne $clip) { & $clip $dir } else { Set-Clipboard -Value $dir }
        Send-BcOptionsNotice -Options $Options -Message ('已复制日志目录：' + $dir)
        return $true
    } catch { Send-BcOptionsNotice -Options $Options -Message ('复制日志目录失败：' + [string]$_.Exception.Message); return $false }
}

function Start-BcOptionsProcess {
    param($Options, [string]$FilePath, [string]$ArgumentList)
    $hook = Get-BcOptionsHook -Name 'BcOptionsProcessStartHandler'
    try {
        if ($null -ne $hook) { & $hook $FilePath $ArgumentList; return $true }
        if ([string]::IsNullOrWhiteSpace($ArgumentList)) { Start-Process -FilePath $FilePath | Out-Null }
        else { Start-Process -FilePath $FilePath -ArgumentList $ArgumentList | Out-Null }
        return $true
    } catch { Send-BcOptionsNotice -Options $Options -Message ('无法打开：' + [string]$_.Exception.Message); return $false }
}

function Invoke-BcOptionsOpenLogDir {
    param($Options)
    if ($null -eq $Options) { return $false }
    $dir = [string]$Options.LogDir
    if ([string]::IsNullOrWhiteSpace($dir)) { Send-BcOptionsNotice -Options $Options -Message '日志目录暂不可用。'; return $false }
    return (Start-BcOptionsProcess -Options $Options -FilePath 'explorer.exe' -ArgumentList $dir)
}

function Invoke-BcOptionsOpenLatestLog {
    param($Options)
    if ($null -eq $Options) { return $false }
    $latest = [string]$Options.LatestLog
    if ([string]::IsNullOrWhiteSpace($latest)) { Send-BcOptionsNotice -Options $Options -Message '还没有可打开的日志文件。'; return $false }
    return (Start-BcOptionsProcess -Options $Options -FilePath $latest -ArgumentList '')
}

function Invoke-BcOptionsOpenDocs {
    param($Options)
    if ($null -eq $Options) { return $false }
    $docs = [string]$Options.DocsPath
    if ([string]::IsNullOrWhiteSpace($docs)) { Send-BcOptionsNotice -Options $Options -Message '未找到产品文档。'; return $false }
    return (Start-BcOptionsProcess -Options $Options -FilePath $docs -ArgumentList '')
}

function Start-BcOptionsXamlPreload {
    if ($null -ne $script:BcOptionsXamlAsync) { return }
    $path = ''
    try { $path = Join-Path (Get-BcUiAppRoot) 'ui\options.xaml' } catch { $path = '' }
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    try {
        $ps = [powershell]::Create()
        [void]$ps.AddScript('param($p) [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)').AddArgument($path)
        $script:BcOptionsXamlAsync = [pscustomobject]@{ PowerShell = $ps; Async = $ps.BeginInvoke(); Text = $null }
    } catch { $script:BcOptionsXamlAsync = $null }
}

function Get-BcOptionsXamlText {
    $cached = $script:BcOptionsXamlText
    if (-not [string]::IsNullOrWhiteSpace([string]$cached)) { return [string]$cached }
    $a = $script:BcOptionsXamlAsync
    if ($null -eq $a) { Start-BcOptionsXamlPreload; return $null }
    try {
        if (-not $a.Async.IsCompleted) { return $null }
        $text = [string]($a.PowerShell.EndInvoke($a.Async) | Select-Object -First 1)
        $script:BcOptionsXamlText = $text
        return $text
    } catch { $script:BcOptionsXamlAsync = $null; return $null }
}

function Start-BcOptionsMetadataWorker {
    param($Options)
    if ($null -eq $Options -or $null -ne $Options.MetadataWorker) { return }
    if ($null -ne $Options.Metadata -and [bool]$Options.MetadataDone) { return }
    $sync = $Options.Metadata
    if ($null -eq $sync -or -not ($sync -is [System.Collections.IDictionary])) {
        $sync = [hashtable]::Synchronized(@{ Done = $false; Error = ''; LogDir = ''; LatestLog = ''; ProductVersion = ''; DocsPath = '' })
        $Options.Metadata = $sync
    }
    $logsDir = [string]$Options.LogDir
    if ([string]::IsNullOrWhiteSpace($logsDir)) {
        try { if (Get-Command Get-BcLogsDir -ErrorAction SilentlyContinue) { $logsDir = [string](Get-BcLogsDir) } } catch { $logsDir = '' }
    }
    $appRoot = [string]$Options.AppRoot
    $worker = @'
param($logDir, $appRoot, $state)
try {
    if ([string]::IsNullOrWhiteSpace($logDir) -and $env:ProgramData) { $logDir = Join-Path $env:ProgramData 'BlockCache\logs' }
    $latest = ''
    if (-not [string]::IsNullOrWhiteSpace($logDir) -and [System.IO.Directory]::Exists($logDir)) {
        try {
            $bestTime = [datetime]::MinValue
            foreach ($f in [System.IO.Directory]::GetFiles($logDir, '*.log')) {
                $t = [System.IO.File]::GetLastWriteTimeUtc($f)
                if ($t -gt $bestTime) { $bestTime = $t; $latest = $f }
            }
        } catch { }
    }
    $product = ''
    $driver = ''
    if (-not [string]::IsNullOrWhiteSpace($appRoot)) {
        foreach ($p in @((Join-Path $appRoot 'VERSION.txt'), (Join-Path $appRoot 'driver\VERSION.txt'), (Join-Path $appRoot 'VERSION'))) {
            try {
                if ([System.IO.File]::Exists($p)) {
                    $rawVersion = [System.IO.File]::ReadAllText($p)
                    $vm = [regex]::Match([string]$rawVersion, '(?im)^\s*version\s*=\s*([^\r\n]+?)\s*$')
                    if ($vm.Success) { $product = $vm.Groups[1].Value.Trim() }
                    elseif (-not [string]::IsNullOrWhiteSpace($rawVersion)) { $product = (($rawVersion.Trim() -split "`r?`n")[0]).Trim() }
                    if (-not [string]::IsNullOrWhiteSpace($product)) { break }
                }
            } catch { }
        }
    }
    $docs = ''
    if (-not [string]::IsNullOrWhiteSpace($appRoot)) {
        $candidates = @((Join-Path $appRoot 'README.txt'), (Join-Path $appRoot 'docs\2026-12-18-整盘缓存与界面改版.md'), (Join-Path (Split-Path $appRoot -Parent) 'docs\2026-12-18-整盘缓存与界面改版.md'), (Join-Path (Split-Path (Split-Path $appRoot -Parent) -Parent) 'docs\2026-12-18-整盘缓存与界面改版.md'))
        foreach ($p in $candidates) { try { if ([System.IO.File]::Exists($p)) { $docs = $p; break } } catch { } }
    }
    $state['LogDir'] = [string]$logDir
    $state['LatestLog'] = [string]$latest
    $state['ProductVersion'] = [string]$product
    $state['DocsPath'] = [string]$docs
    $state['Error'] = ''
    $state['Done'] = $true
} catch {
    $state['Error'] = [string]$_.Exception.Message
    $state['Done'] = $true
}
'@
    try {
        $ps = [powershell]::Create()
        [void]$ps.AddScript($worker).AddArgument($logsDir).AddArgument($appRoot).AddArgument($sync)
        $async = $ps.BeginInvoke()
        $Options.MetadataWorker = [pscustomobject]@{ PowerShell = $ps; Async = $async; Sync = $sync }
    } catch { $Options.MetadataWorker = $null }
}

function Show-BcOptionsDialog {
    param(
        $OwnerWindow = $null,
        $Settings = $null,
        $Snapshot = $null,
        [string]$AppRoot = '',
        [string]$LogsDir = ''
    )
    if ($null -ne $script:BcOptionsActiveDialog -and $null -ne $script:BcOptionsActiveDialog.Window) { return $null }
    $text = Get-BcOptionsXamlText
    if ([string]::IsNullOrWhiteSpace([string]$text)) {
        $n = Get-BcOptionsHook -Name 'BcOptionsNotifyHandler'
        if ($null -ne $n) { & $n '选项界面资源正在加载，请稍后重试。' } else { try { [void](Show-BcMessageBox -Message '选项界面资源正在加载，请稍后重试。' -Title '机械盘加速') } catch { } }
        return $null
    }
    $win = $null
    try {
        Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
        Add-Type -AssemblyName PresentationCore -ErrorAction SilentlyContinue
        Add-Type -AssemblyName WindowsBase -ErrorAction SilentlyContinue
        $win = [System.Windows.Markup.XamlReader]::Parse([string]$text)
    } catch { $win = $null }
    if ($null -eq $win) { return $null }
    if ([string]::IsNullOrWhiteSpace($AppRoot)) {
        try { if (Get-Command Get-BcUiAppRoot -ErrorAction SilentlyContinue) { $AppRoot = [string](Get-BcUiAppRoot) } } catch { $AppRoot = '' }
    }
    $sync = [hashtable]::Synchronized(@{ Done = $false; Error = ''; LogDir = ''; LatestLog = ''; ProductVersion = ''; DocsPath = '' })
    $options = Initialize-BcOptionsModel -Window $win -Settings $Settings -Snapshot $Snapshot -AppRoot $AppRoot -LogsDir $LogsDir -Metadata $sync
    Start-BcOptionsMetadataWorker -Options $options
    Attach-BcOptionsWindow -Options $options -Window $win
    if ($null -ne $OwnerWindow) { try { if ($OwnerWindow -is [System.Windows.Window]) { $win.Owner = $OwnerWindow } } catch { } }
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(150)
    $timer.Add_Tick({
        $o = $script:BcOptionsActiveDialog
        if ($null -eq $o) { return }
        try { [void](Sync-BcOptionsMetadata -Options $o) } catch { }
        if ([bool]$o.CloseRequested -and $null -ne $o.Window) { try { $o.Window.Close() } catch { } }
    })
    $win.Tag = $timer
    $win.Add_Loaded({ param($s, $e) $oo = $script:BcOptionsActiveDialog; if ($null -ne $oo -and $null -ne $oo.Window -and $null -ne $oo.Window.Tag) { $oo.Window.Tag.Start() } })
    try { [void]$win.ShowDialog() } catch { }
    try { $timer.Stop() } catch { }
    Close-BcOptionsDialogWorker -Options $options
    $res = Get-BcOptionsResultValue -Options $options
    $options.Window = $null
    $script:BcOptionsActiveDialog = $null
    if ($null -eq $res) { return $null }
    return $res
}
