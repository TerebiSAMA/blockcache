#requires -Version 5.1
# BlockCache UI application layer (Task 4): presenter, action routing, job bridge, dialogs.
# View-only: all telemetry and disk facts come from the snapshot/sample produced by ui-state/ui-sampler.
# This file is dot-sourced by ui.ps1 after ui-model/ui-state/ui-xaml/ui-charts/ui-sampler.

$script:BcUiAppLibDir = $PSScriptRoot
# Pure capacity/layout helpers live in disks.ps1; ui.ps1 loads it first, and the smoke/unit harness may not.
# Load it on demand so presenter math works in both entry points without duplicating formulas.
if ($null -eq (Get-Command -Name 'Get-BcLayoutForDataBytes' -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $script:BcUiAppLibDir 'disks.ps1')
}
$script:BcUiAppRoot = $null
$script:ActiveJob = $null
$script:UiWindow = $null
$script:UiState = $null
$script:Window = $null
$script:UiLogPath = ''
$script:Monitor = $null
$script:PhysicalTestMode = $false
$script:BcUiRetiredMonitorTasks = New-Object System.Collections.ArrayList
$script:BcResizeConfirmHandler = $null
$script:BcResizeRecoverConfirmHandler = $null
$script:BcTaskWizardHandler = $null
$script:BcUiWizardOwnedJobId = ''
$script:BcUiSettings = $null
$script:BcUiApplyingOptions = $false
$script:BcUiSaveSettingsHandler = $null
$script:BcUiMonitorStopStarter = $null
$script:BcUiMonitorRestartStarter = $null
$script:BcUiWorkAreasProvider = $null
$script:BcUiLastCompletion = $null
$script:BcUiCapacityWiredWindows = $null
$script:BcUiExitConfirmHandler = $null
$script:CapacityEditText = ''
$script:CapacityDirty = $false
$script:CapacityBaselineText = ''
$script:CapacityOriginalBytes = [int64]0
$script:CapacitySyncing = $false
$script:CapacityLastSnapshot = $null
$script:CapacityLastWindow = $null
$script:CapacityLastState = $null
$script:CapacityLastStatusKey = ''
$script:CapacityEditOpen = $false

# C-2 fix: stopping the background UI monitor must never invoke a main-session
# ScriptMethod (e.g. Monitor.Stop) from a private runspace. This pure .NET
# worker only touches thread-safe state (Sync['Stop']) and CLR members of the
# PowerShell/AsyncResult objects owned by the monitor; it never blocks a UI thread.
if (-not ('BcUiMonitorStopWork' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Threading;

public sealed class BcUiMonitorStopWork
{
    private readonly object _gate = new object();
    private readonly ManualResetEventSlim _done = new ManualResetEventSlim(false);
    private volatile bool _completed;
    private string _error = "";
    public int StopFlagWaitMs = 1200;
    public int HardStopWaitMs = 800;
    public object Monitor { get; private set; }
    public DateTime Started { get; private set; }
    public bool Completed { get { return _completed; } }
    public bool TimedOut { get; set; }
    public string Error
    {
        get { lock (_gate) { return _error; } }
        set { lock (_gate) { _error = value ?? ""; } }
    }

    private BcUiMonitorStopWork(object monitor)
    {
        Monitor = monitor;
        Started = DateTime.UtcNow;
    }

    public static BcUiMonitorStopWork Start(object monitor)
    {
        if (monitor == null) { return null; }
        BcUiMonitorStopWork work = new BcUiMonitorStopWork(monitor);
        Thread thread = new Thread(work.Run);
        thread.IsBackground = true;
        thread.Name = "BcUiMonitorStopWorker";
        thread.Start();
        return work;
    }

    public bool WaitCompleted(int timeoutMs)
    {
        if (_completed) { return true; }
        int ms = timeoutMs < 0 ? 0 : timeoutMs;
        return _done.Wait(ms);
    }

    private void AppendError(string message)
    {
        if (string.IsNullOrEmpty(message)) { return; }
        lock (_gate)
        {
            if (_error.Length == 0) { _error = message; }
            else if (_error.IndexOf(message, StringComparison.Ordinal) < 0) { _error = _error + "; " + message; }
        }
    }

    private static object GetMemberValue(object target, string name)
    {
        if (target == null) { return null; }
        try
        {
            PSObject wrapped = target as PSObject;
            if (wrapped == null) { wrapped = PSObject.AsPSObject(target); }
            PSPropertyInfo prop = wrapped.Properties[name];
            if (prop != null) { return prop.Value; }
        }
        catch { }
        try
        {
            Type type = target.GetType();
            System.Reflection.PropertyInfo pi = type.GetProperty(name);
            if (pi != null) { return pi.GetValue(target, null); }
            System.Reflection.FieldInfo fi = type.GetField(name);
            if (fi != null) { return fi.GetValue(target); }
        }
        catch { }
        return null;
    }

    private static void SetMemberValue(object target, string name, object value)
    {
        if (target == null) { return; }
        try
        {
            PSObject wrapped = target as PSObject;
            if (wrapped == null) { wrapped = PSObject.AsPSObject(target); }
            PSPropertyInfo prop = wrapped.Properties[name];
            if (prop != null && prop.IsSettable) { prop.Value = value; return; }
        }
        catch { }
        try
        {
            Type type = target.GetType();
            System.Reflection.PropertyInfo pi = type.GetProperty(name);
            if (pi != null && pi.CanWrite) { pi.SetValue(target, value, null); return; }
            System.Reflection.FieldInfo fi = type.GetField(name);
            if (fi != null) { fi.SetValue(target, value); }
        }
        catch { }
    }

    private void Run()
    {
        try
        {
            object syncObj = GetMemberValue(Monitor, "Sync");
            IDictionary sync = syncObj as IDictionary;
            if (sync != null)
            {
                try { sync["Stop"] = true; } catch (Exception ex) { AppendError("设置停止标志失败：" + ex.Message); }
            }
            PowerShell ps = GetMemberValue(Monitor, "PowerShell") as PowerShell;
            IAsyncResult handle = GetMemberValue(Monitor, "Handle") as IAsyncResult;
            if (handle != null)
            {
                bool finished = false;
                try { finished = handle.AsyncWaitHandle.WaitOne(StopFlagWaitMs); } catch { finished = false; }
                if (!finished && ps != null)
                {
                    try { ps.Stop(); } catch (Exception ex) { AppendError("请求停止后台监控失败：" + ex.Message); }
                    try { finished = handle.AsyncWaitHandle.WaitOne(HardStopWaitMs); } catch { finished = false; }
                }
                if (finished)
                {
                    if (ps != null)
                    {
                        try { ps.EndInvoke(handle); } catch (Exception ex) { AppendError(ex.Message); }
                        try
                        {
                            if (ps.HadErrors && ps.Streams != null && ps.Streams.Error != null)
                            {
                                foreach (ErrorRecord record in ps.Streams.Error) { AppendError(record.ToString()); }
                            }
                        }
                        catch { }
                    }
                }
                else
                {
                    AppendError("后台监控停止超时：已发送停止请求，但后台任务未在限定时间内退出。");
                }
            }
            else if (sync == null && ps == null)
            {
                AppendError("监控对象缺少可停止的后台任务句柄。");
            }
            SetMemberValue(Monitor, "Stopped", true);
            if (ps != null) { try { ps.Dispose(); } catch { } }
            Runspace rs = GetMemberValue(Monitor, "Runspace") as Runspace;
            if (rs != null)
            {
                try { rs.Close(); } catch { }
                try { rs.Dispose(); } catch { }
            }
            SetMemberValue(Monitor, "PowerShell", null);
            SetMemberValue(Monitor, "Runspace", null);
            SetMemberValue(Monitor, "Handle", null);
        }
        catch (Exception ex)
        {
            AppendError("后台停止监控异常：" + ex.Message);
        }
        finally
        {
            _completed = true;
            try { _done.Set(); } catch { }
        }
    }
}
'@ -ErrorAction Stop
}

function Get-BcUiAppRoot {
    param([string]$LibDir = '')
    $dir = $LibDir
    if ([string]::IsNullOrWhiteSpace($dir)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$script:BcUiAppRoot)) { return [string]$script:BcUiAppRoot }
        $dir = $script:BcUiAppLibDir
    }
    if ([string]::IsNullOrWhiteSpace($dir)) { $dir = $PSScriptRoot }
    $parent = Split-Path -Parent $dir
    if ([string]::IsNullOrWhiteSpace($parent)) { return $dir }
    return $parent
}

function Get-BcUiStatusKey {
    param($Snapshot)
    $key = ''
    if ($null -ne $Snapshot) {
        $key = [string](Get-BcUiProp -Object $Snapshot -Name 'Key' -Default '')
        if ([string]::IsNullOrWhiteSpace($key)) {
            $state = Get-BcUiProp -Object $Snapshot -Name 'State' -Default $null
            if ($null -ne $state) { $key = [string](Get-BcUiProp -Object $state -Name 'status' -Default '') }
        }
    }
    $key = $key.Trim().ToLowerInvariant()
    if ($key -eq 'partial_failed') { return 'failed' }
    if ([string]::IsNullOrEmpty($key)) { return 'unconfigured' }
    return $key
}

function Get-BcUiDriverCompat {
    param($Snapshot)
    # Only an explicit boolean from the snapshot counts as a known answer. Older
    # snapshots did not carry DriverSupportsV3; the backend resize guard remains
    # authoritative, and the UI must neither claim support nor show an old-driver
    # banner for an unknown value.
    $raw = Get-BcUiProp -Object $Snapshot -Name 'DriverSupportsV3' -Default $null
    $known = ($raw -is [bool])
    $supports = $false
    if ($known) { $supports = [bool]$raw }
    $version = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Snapshot -Name 'DriverVersion' -Default 0) -Default 0)
    if ($version -lt 0) { $version = 0 }
    $threshold = [int64]0x00030000
    $unsupported = ($known -and (-not $supports))
    $updateAvailable = ($unsupported -and ($version -gt 0) -and ($version -lt $threshold))
    $capacityBlocked = ($unsupported -and ($version -gt 0))
    $message = ''
    if ($capacityBlocked) {
        if ($version -lt $threshold) {
            $message = '当前驱动为旧版，容量自定义不可用；请更新驱动（需重启）。'
        } else {
            $message = '当前驱动不支持 v3 缓存布局，容量自定义不可用；请更新或检查驱动后重试。'
        }
    }
    return [pscustomobject]@{
        Known = $known
        SupportsV3 = $supports
        Version = $version
        UpdateAvailable = $updateAvailable
        CapacityBlocked = $capacityBlocked
        Message = $message
    }
}

function Set-BcUiPendingDriverUpdate {
    param($State, [bool]$Pending = $true)
    if ($null -eq $State) { return }
    try {
        $State | Add-Member -MemberType NoteProperty -Name 'PendingDriverUpdate' -Value $Pending -Force -ErrorAction Stop
    } catch {
        try { $State.PendingDriverUpdate = $Pending } catch { }
    }
}

function Get-BcUiJobTitle {
    param([string]$Kind)
    switch ([string]$Kind) {
        'install' { return '正在安装并配置缓存…' }
        'reconfigure' { return '正在重新配置缓存…' }
        'retry_install' { return '正在重试安装…' }
        'resize' { return '正在调整缓存容量…' }
        'stop' { return '正在停止缓存…' }
        'uninstall' { return '正在卸载驱动并清理配置…' }
        'resume' { return '正在恢复缓存加速…' }
        'repair' { return '正在重试启动缓存…' }
        'update_driver' { return '正在更新驱动…' }
        'clear_cache' { return '正在清空缓存内容…' }
        'reset_stats' { return '正在重置性能统计…' }
    }
    return '正在执行后台任务…'
}

function Get-BcUiBusyReason {
    return '后台任务正在运行，请等待完成后再操作。'
}

function Get-BcUiMemoryModel {
    param($Snapshot)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $memoryText = '内存占用：—'
    $indexText = '索引预估：—'
    $driverText = '驱动：—'
    $signingText = '测试签名：未知'
    if ($null -ne $Snapshot) {
        $total = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Snapshot -Name 'TotalRamBytes' -Default 0) -Default 0)
        $used = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Snapshot -Name 'UsedRamBytes' -Default 0) -Default 0)
        if ($total -gt 0) {
            $memoryText = '内存占用：' + ([double]$used / 1073741824.0).ToString('F2', $inv) + ' / ' + ([double]$total / 1073741824.0).ToString('F2', $inv) + ' GiB'
        }
        [int64]$blocks = 0
        $l2 = Get-BcUiProp -Object $Snapshot -Name 'L2' -Default $null
        if ($null -ne $l2) {
            $blocks = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $l2 -Name 'TotalBlocks' -Default 0) -Default 0)
        }
        if ($blocks -le 0) {
            $ready = Get-BcUiProp -Object $Snapshot -Name 'Ready' -Default $null
            if ($null -ne $ready) {
                $blocks = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $ready -Name 'TotalBlocks' -Default 0) -Default 0)
            }
        }
        if ($blocks -gt 0) {
            $indexMiB = ([double]$blocks * 16.0) / 1048576.0
            $indexText = '索引预估：' + $indexMiB.ToString('F1', $inv) + ' MiB'
        }
        $ver = [uint64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Snapshot -Name 'DriverVersion' -Default 0) -Default 0)
        if ($ver -gt 0) {
            $major = [int](($ver -shr 16) -band 0xFFFF)
            $minor = [int](($ver -shr 8) -band 0xFF)
            $patch = [int]($ver -band 0xFF)
            $driverText = '驱动：' + $major + '.' + $minor + '.' + $patch
        }
        $ts = Get-BcUiProp -Object $Snapshot -Name 'TestSigning' -Default $null
        if ($null -ne $ts -and $ts -is [bool]) {
            if ($ts) { $signingText = '测试签名：已启用' } else { $signingText = '测试签名：未启用' }
        }
    }
    return [pscustomobject]@{
        MemoryText = $memoryText
        IndexText = $indexText
        DriverText = $driverText
        TestSigningText = $signingText
    }
}

function Get-BcUiShortcutAction {
    param(
        [string]$Key,
        [string]$Modifiers = 'None',
        [bool]$NewEnabled = $false,
        [bool]$DeleteEnabled = $false,
        [bool]$CapacityApplyEnabled = $false
    )
    if ([string]::IsNullOrWhiteSpace($Key)) { return '' }
    $k = $Key.Trim()
    $mods = @()
    if (-not [string]::IsNullOrWhiteSpace($Modifiers)) {
        foreach ($part in ($Modifiers -split '[,+;\s]+')) {
            $p = $part.Trim().ToLowerInvariant()
            if ($p -and $p -ne 'none') { $mods += $p }
        }
    }
    $hasCtrl = ($mods -contains 'control') -or ($mods -contains 'ctrl')
    $hasAlt = ($mods -contains 'alt')
    $hasWin = $mods -contains 'win'
    if ($k -ieq 'F5') {
        if ($hasCtrl -or $hasAlt) { return '' }
        if ($hasWin) { return '' }
        return 'Refresh'
    }
    if ($k -ieq 'N') {
        if ($hasCtrl -and (-not $hasAlt) -and (-not $hasWin)) {
            if ($NewEnabled) { return 'New' }
        }
        return ''
    }
    if ($mods.Count -gt 0) { return '' }
    if ($k -ieq 'Delete') {
        if ($DeleteEnabled) { return 'Delete' }
        return ''
    }
    if (($k -ieq 'Enter') -or ($k -ieq 'Return')) {
        if ($CapacityApplyEnabled) { return 'ApplyCapacity' }
        return ''
    }
    return ''
}

function Get-BcUiWindowSecondsForIndex {
    param([int]$Index)
    switch ($Index) {
        0 { return 60 }
        1 { return 120 }
        2 { return 300 }
    }
    return 120
}

function New-BcUiAppState {
    param([int]$ChartWindowSeconds = 120, [int]$SampleIntervalMs = 1000)
    return [pscustomobject]@{
        ChartWindowSeconds = $ChartWindowSeconds
        SampleIntervalMs = $SampleIntervalMs
        LastProcessedSample = $null
        LastDerived = $null
        LastSnapshot = $null
        LastRefresh = $null
        LastChartSampleTime = $null
        HitPoints = (New-Object System.Collections.ArrayList)
        ReadPoints = (New-Object System.Collections.ArrayList)
        WritePoints = (New-Object System.Collections.ArrayList)
        Monitor = $null
        Timer = $null
        CloseAfterJob = $false
        StopTask = $null
        SnapshotError = ''
        PendingMonitorRestart = $null
        PendingDriverUpdate = $false
        Tray = $null
        TrayHidden = $false
        TrayHintShown = $false
        ExitRequested = $false
        SessionEnding = $false
        ActivateEvent = $null
    }
}

# ---------------------------------------------------------------------------
# M4/C-2: monitor stop must never run synchronously on the UI thread and must
# never call a main-session ScriptMethod from another runspace. The pure .NET
# BcUiMonitorStopWork thread signals Sync['Stop'], waits boundedly for the
# monitor pipeline handle, falls back to PowerShell.Stop(), then finalizes.
# ---------------------------------------------------------------------------
function Start-BcMonitorStopAsync {
    param($Monitor)
    if ($null -eq $Monitor) { return $null }
    try {
        return [BcUiMonitorStopWork]::Start($Monitor)
    } catch {
        return [pscustomobject]@{
            PowerShell = $null
            Handle = $null
            Monitor = $Monitor
            Started = [datetime]::UtcNow
            Completed = $true
            TimedOut = $false
            Error = '启动后台停止监控失败：' + $_.Exception.Message
        }
    }
}

function Complete-BcMonitorStopTask {
    param($StopTask)
    if ($null -eq $StopTask) { return $true }
    try { return [bool]$StopTask.Completed } catch { return $true }
}

function Wait-BcMonitorStopAsync {
    param($StopTask, [int]$TimeoutMs = 1500)
    if ($null -eq $StopTask) { return $true }
    if ([bool]$StopTask.Completed) { return $true }
    $waitMethod = $null
    try { $waitMethod = $StopTask.PSObject.Methods['WaitCompleted'] } catch { $waitMethod = $null }
    if ($null -ne $waitMethod) {
        $ms = [Math]::Max(0, $TimeoutMs)
        $signaled = $false
        try {
            $signaled = [bool]$StopTask.WaitCompleted($ms)
        } catch {
            $signaled = $true
            $StopTask.Error = '等待后台停止监控失败：' + $_.Exception.Message
        }
        if (-not $signaled) {
            $StopTask.TimedOut = $true
            return $false
        }
        return (Complete-BcMonitorStopTask -StopTask $StopTask)
    }
    $handle = $StopTask.Handle
    if ($null -eq $handle) { return (Complete-BcMonitorStopTask -StopTask $StopTask) }
    $ms = [Math]::Max(0, $TimeoutMs)
    $signaled = $false
    try {
        $signaled = [bool]$handle.AsyncWaitHandle.WaitOne($ms)
    } catch {
        $signaled = $true
        $StopTask.Error = '等待后台停止监控失败：' + $_.Exception.Message
    }
    if (-not $signaled) {
        $StopTask.TimedOut = $true
        return $false
    }
    return (Complete-BcMonitorStopTask -StopTask $StopTask)
}

function Stop-BcUiMonitorOnExit {
    param($State)
    if ($null -eq $State) { return $null }
    try { if ($null -ne $State.Timer) { $State.Timer.Stop() } } catch { }
    if ($null -eq $State.StopTask) {
        try {
            $State.StopTask = Start-BcMonitorStopAsync -Monitor $State.Monitor
        } catch {
            try { Write-BcLog ("monitor stop start failed: " + $_.Exception.Message) } catch { }
        }
    }
    return $State.StopTask
}

# ---------------------------------------------------------------------------
# View helpers (WPF only used when a window is passed; never at dot-source time).
# ---------------------------------------------------------------------------
function Get-BcUiNamedControl {
    param($Window, [string]$Name)
    if ($null -eq $Window) { return $null }
    try { return $Window.FindName($Name) } catch { return $null }
}

function Set-BcUiText {
    param($Window, [string]$Name, [string]$Text = '')
    $ctl = Get-BcUiNamedControl -Window $Window -Name $Name
    if ($null -ne $ctl) {
        try { $ctl.Text = $Text } catch { }
    }
}

function Set-BcUiVisibility {
    param($Window, [string]$Name, [bool]$Visible)
    $ctl = Get-BcUiNamedControl -Window $Window -Name $Name
    if ($null -ne $ctl) {
        try {
            if ($Visible) { $ctl.Visibility = [System.Windows.Visibility]::Visible }
            else { $ctl.Visibility = [System.Windows.Visibility]::Collapsed }
        } catch { }
    }
}

function Get-BcUiBrushByName {
    param($Window, [string]$Key, [string]$Fallback = '#6B7280')
    if (-not [string]::IsNullOrWhiteSpace($Key)) {
        try {
            if ($null -ne $Window) {
                $b = $Window.TryFindResource($Key)
                if ($b -is [System.Windows.Media.Brush]) { return $b }
            }
        } catch { }
        try {
            $app = [System.Windows.Application]::Current
            if ($null -ne $app) {
                $b = $app.TryFindResource($Key)
                if ($b -is [System.Windows.Media.Brush]) { return $b }
            }
        } catch { }
    }
    try {
        $conv = New-Object System.Windows.Media.BrushConverter
        return [System.Windows.Media.Brush]$conv.ConvertFromString($Fallback)
    } catch { return $null }
}

function Set-BcUiButtonState {
    param($Window, [string]$Name, [bool]$Enabled, [string]$ToolTip = '', [string]$Content = '')
    $btn = Get-BcUiNamedControl -Window $Window -Name $Name
    if ($null -eq $btn) { return }
    try { $btn.IsEnabled = $Enabled } catch { }
    if (-not [string]::IsNullOrWhiteSpace($ToolTip)) {
        try { $btn.ToolTip = $ToolTip } catch { }
    }
    if (-not [string]::IsNullOrEmpty($Content)) {
        try { $btn.Content = $Content } catch { }
    }
}

function Get-BcUiTaskItemTemplate {
    $xaml = @'
<DataTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation">
    <Border Background="#FFFFFF" BorderBrush="#E2E8F0" BorderThickness="1" CornerRadius="8" Padding="18,14" Margin="0,0,0,8">
        <StackPanel>
            <TextBlock Text="{Binding Title}" FontSize="17" FontWeight="SemiBold" Foreground="#1F2937"/>
            <TextBlock Text="{Binding StatusText}" FontSize="12" Foreground="#64748B" Margin="0,4,0,0"/>
            <TextBlock Text="{Binding CacheSummary}" FontSize="12" Foreground="#64748B" Margin="0,2,0,0"/>
            <TextBlock Text="{Binding HitRateText}" FontSize="12" Foreground="#64748B" Margin="0,2,0,0"/>
        </StackPanel>
    </Border>
</DataTemplate>
'@
    return [System.Windows.Markup.XamlReader]::Parse($xaml)
}

# ---------------------------------------------------------------------------
# Main presenter: pure projection of Snapshot + Sample + job state onto main.xaml.
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# Task 5: capacity editing, resize confirmation/job launch, journal recovery,
# reconfiguration entry point and completion presentation. All functions below
# are non-blocking; job monitoring and result parsing stay in the worker.
# ---------------------------------------------------------------------------
function Get-BcUiCapacityLiveContext {
    param($Window)
    $win = $Window
    if ($null -eq $win) { $win = $script:UiWindow }
    $st = $script:UiState
    $snap = $null
    if ($null -ne $st) { $snap = $st.LastSnapshot }
    if ($null -eq $snap) { $snap = $script:CapacityLastSnapshot }
    $key = ''
    if ($null -ne $snap) { $key = Get-BcUiStatusKey -Snapshot $snap }
    $busy = ($null -ne $script:ActiveJob)
    if (-not $busy -and $null -ne $snap) {
        try { $meta = Get-BcStatusMeta -Status $key; $busy = [bool]$meta.IsBusy } catch { }
        if ($key -eq 'installing' -or $key -eq 'initializing') { $busy = $true }
    }
    return [pscustomobject]@{
        Window = $win
        State = $st
        Snapshot = $snap
        StatusKey = $key
        Busy = [bool]$busy
    }
}

# Task 5 helpers (kept in ui-app.ps1 so frozen ui-model.ps1 stays unchanged).
function Get-BcUiJobLaunchPlan {
    param([string[]]$Arguments = @(), [string]$DefaultJobId = '')
    $cleaned = New-Object 'System.Collections.Generic.List[string]'
    $foundId = ''
    $list = @($Arguments)
    for ($i = 0; $i -lt $list.Count; $i++) {
        $token = [string]$list[$i]
        if ($token -ieq '-JobId') {
            if (($i + 1) -lt $list.Count) {
                $candidate = [string]$list[$i + 1]
                if (-not [string]::IsNullOrWhiteSpace($candidate)) { $foundId = $candidate.Trim() }
                $i++
                continue
            }
            continue
        }
        if ($token -imatch '^-JobId:(.+)$') {
            $candidate = $Matches[1].Trim()
            if (-not [string]::IsNullOrWhiteSpace($candidate)) { $foundId = $candidate }
            continue
        }
        $cleaned.Add($token)
    }
    $jobId = $foundId
    if ([string]::IsNullOrWhiteSpace($jobId)) { $jobId = [string]$DefaultJobId }
    return [pscustomobject]@{
        JobId = $jobId
        Arguments = [string[]]$cleaned.ToArray()
    }
}

function Get-BcCapacityMaxBytes {
    param($Snapshot, [int64]$CurrentBytes = 0)
    $oneTiB = [int64]1099511627776
    $minBytes = [int64]268435456
    $derived = [int64]0
    if ($null -ne $Snapshot) {
        $derived = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Snapshot -Name 'CapacityMaxBytes' -Default 0) -Default 0)
        $stateObj = Get-BcUiProp -Object $Snapshot -Name 'State' -Default $null
        $diskNumber = -1
        $cacheLetter = ''
        if ($null -ne $stateObj) {
            $diskNumber = [int](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $stateObj -Name 'cacheDiskNumber' -Default -1) -Default -1)
            $cacheLetter = ([string](Get-BcUiProp -Object $stateObj -Name 'cacheDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
        }
        if ($derived -le 0 -and ($diskNumber -ge 0 -or $cacheLetter -match '^[A-Z]$')) {
            # The resize backend validates the request against the cache volume
            # size, not the whole physical disk. The physical-disk layout counts
            # partition-table/MSR overhead as usable space, so offering it as
            # "maximum" produces a value resize.ps1 always rejects.
            if ($cacheLetter -match '^[A-Z]$') {
                $curBytes = $CurrentBytes
                if ($curBytes -le 0 -and $null -ne $stateObj) {
                    $curBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $stateObj -Name 'cacheDataBytes' -Default 0) -Default 0)
                }
                $oldFileBytes = [int64]0
                if ($null -ne $stateObj) {
                    $oldFileBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $stateObj -Name 'cacheFileBytes' -Default 0) -Default 0)
                }
                if ($oldFileBytes -le 0 -and $curBytes -gt 0) {
                    try { $oldFileBytes = [int64](Get-BcLayoutForDataBytes -DataBytes $curBytes).FileBytes } catch { $oldFileBytes = [int64]0 }
                }
                foreach ($disk in @(Get-BcUiProp -Object $Snapshot -Name 'Disks' -Default @())) {
                    if ($null -eq $disk) { continue }
                    foreach ($vol in @(Get-BcUiProp -Object $disk -Name 'Volumes' -Default @())) {
                        if ($null -eq $vol) { continue }
                        $volLetter = ([string](Get-BcUiProp -Object $vol -Name 'DriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
                        if ($volLetter -ne $cacheLetter) { continue }
                        $volSize = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $vol -Name 'Size' -Default 0) -Default 0)
                        if ($volSize -gt 0) {
                            $volMax = [int64]0
                            try {
                                $mx = Get-BcMaxDataBytesForDisk -DiskBytes $volSize
                                if ($null -ne $mx -and [int64]$mx -gt 0) { $volMax = [int64]$mx }
                            } catch { }
                            $derived = $volMax
                            $freeRaw = Get-BcUiProp -Object $vol -Name 'SizeRemaining' -Default $null
                            if ($null -ne $freeRaw) {
                                $freeBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value $freeRaw -Default -1)
                                if ($freeBytes -ge 0 -and $oldFileBytes -gt 0) {
                                    # resize.ps1 validates the target layout against remaining free
                                    # space + the old (reclaimed) cache file - 16 MiB reserve.
                                    $budget = [int64](Get-BcResizeSpaceBytes -AvailableBytes $freeBytes -OldFileBytes $oldFileBytes -ReserveBytes ([int64](16MB)))
                                    $spaceMax = [int64]0
                                    if ($budget -gt 0) {
                                        try {
                                            $sm = Get-BcMaxDataBytesForDisk -DiskBytes $budget -ReserveBytes 0
                                            if ($null -ne $sm -and [int64]$sm -gt 0) { $spaceMax = [int64]$sm }
                                        } catch { $spaceMax = [int64]0 }
                                    }
                                    if ($spaceMax -gt 0) {
                                        if ($derived -le 0 -or $spaceMax -lt $derived) { $derived = $spaceMax }
                                    } elseif ($curBytes -gt 0) {
                                        $derived = [int64](Get-BcLayoutForDataBytes -DataBytes $curBytes).DataBytes
                                    }
                                    if ($curBytes -gt 0 -and $derived -gt 0) {
                                        $curAligned = [int64](Get-BcLayoutForDataBytes -DataBytes $curBytes).DataBytes
                                        if ($derived -lt $curAligned) { $derived = $curAligned }
                                    }
                                }
                            }
                        }
                    }
                    if ($derived -gt 0) { break }
                }
            }
            if ($derived -le 0 -and $diskNumber -ge 0) {
                foreach ($cand in @(Get-BcUiProp -Object $Snapshot -Name 'CacheCandidates' -Default @())) {
                    if ($null -eq $cand) { continue }
                    $num = [int](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $cand -Name 'Number' -Default -1) -Default -1)
                    if ($num -ne $diskNumber) { continue }
                    $layout = Get-BcUiProp -Object $cand -Name 'Layout' -Default $null
                    if ($null -ne $layout) {
                        $cap = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $layout -Name 'CapacityBytes' -Default 0) -Default 0)
                        if ($cap -gt 0) { $derived = $cap; break }
                    }
                }
                if ($derived -le 0) {
                    foreach ($disk in @(Get-BcUiProp -Object $Snapshot -Name 'Disks' -Default @())) {
                        if ($null -eq $disk) { continue }
                        $num = [int](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $disk -Name 'Number' -Default -1) -Default -1)
                        if ($num -ne $diskNumber) { continue }
                        $size = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $disk -Name 'Size' -Default 0) -Default 0)
                        if ($size -gt 0) {
                            try {
                                $mx = Get-BcMaxDataBytesForDisk -DiskBytes $size
                                if ($null -ne $mx -and [int64]$mx -gt 0) { $derived = [int64]$mx }
                            } catch { }
                        }
                        break
                    }
                }
            }
        }
        $ram = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Snapshot -Name 'TotalRamBytes' -Default 0) -Default 0)
        if ($ram -gt 0) {
            try {
                $memCap = [int64](Estimate-MaxCacheByMemory -TotalRamBytes $ram)
                # I-2: when RAM is detected but the safety limit is zero, zero is
                # the answer. Falling through to the disk maximum would offer a
                # capacity the backend is guaranteed to reject.
                if ($memCap -le 0) { return [int64]0 }
                if ($derived -le 0 -or $memCap -lt $derived) { $derived = $memCap }
            } catch { }
        }
    }
    if ($derived -le 0) { $derived = $oneTiB }
    if ($derived -gt $oneTiB) { $derived = $oneTiB }
    if ($derived -lt $minBytes) { $derived = $minBytes }
    return [int64]$derived
}

function Reset-BcCapacityEditState {
    $script:CapacityDirty = $false
    $script:CapacityEditText = ''
    $script:CapacityBaselineText = ''
    $script:CapacityOriginalBytes = [int64]0
    # C-1: a completed or superseded resize closes the editor panel.
    $script:CapacityEditOpen = $false
    $win = $script:CapacityLastWindow
    if ($null -eq $win) { $win = $script:UiWindow }
    if ($null -ne $win) {
        try { Set-BcUiVisibility -Window $win -Name 'CapacityEditPanel' -Visible $false } catch { }
    }
}

function Clear-BcUiChartBaseline {
    param($State)
    $st = $State
    if ($null -eq $st) { $st = $script:UiState }
    if ($null -ne $st) {
        try { if ($null -ne $st.HitPoints) { $st.HitPoints.Clear() } } catch { }
        try { if ($null -ne $st.ReadPoints) { $st.ReadPoints.Clear() } } catch { }
        try { if ($null -ne $st.WritePoints) { $st.WritePoints.Clear() } } catch { }
        try { $st.LastProcessedSample = $null } catch { }
        try { $st.LastDerived = $null } catch { }
        try { $st.LastChartSampleTime = $null } catch { }
    }
    $script:PrevSample = $null
    try {
        $vars = @(Get-Variable -Scope Script -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq 'HitPoints' -or $_.Name -eq 'ReadPoints' -or $_.Name -eq 'WritePoints' })
        foreach ($v in $vars) {
            $val = $v.Value
            if ($null -ne $val -and $val -is [System.Collections.IList]) { $val.Clear() }
        }
    } catch { }
}

function Sync-BcCapacityInputChanged {
    param($Window)
    if ([bool]$script:CapacitySyncing) { return }
    $ctx = Get-BcUiCapacityLiveContext -Window $Window
    if ($null -eq $ctx.Window) { return }
    $txt = Get-BcUiNamedControl -Window $ctx.Window -Name 'TxtCapacityInput'
    if ($null -eq $txt) { return }
    $text = [string]$txt.Text
    $oldText = [string]$script:CapacityBaselineText
    if ([string]::IsNullOrEmpty($oldText)) {
        $oldBytes = [int64]$script:CapacityOriginalBytes
        if ($oldBytes -gt 0) { $oldText = ConvertTo-BcGiBText -Bytes $oldBytes }
    }
    $script:CapacityEditText = $text
    $script:CapacityDirty = ([string]$text -ne $oldText)
    [void](Update-BcCapacityPanel -Window $ctx.Window -Snapshot $ctx.Snapshot -Sample $null -State $ctx.State -StatusKey $ctx.StatusKey -Busy $ctx.Busy)
}

function Sync-BcCapacitySliderChanged {
    param($Window)
    if ([bool]$script:CapacitySyncing) { return }
    $ctx = Get-BcUiCapacityLiveContext -Window $Window
    if ($null -eq $ctx.Window) { return }
    $slider = Get-BcUiNamedControl -Window $ctx.Window -Name 'SliderCapacity'
    if ($null -eq $slider) { return }
    $val = [double]$slider.Value
    if ($val -lt 0.25) { $val = 0.25 }
    $val = [math]::Round($val, 2)
    $text = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $val)
    $oldText = [string]$script:CapacityBaselineText
    if ([string]::IsNullOrEmpty($oldText)) {
        $oldBytes = [int64]$script:CapacityOriginalBytes
        if ($oldBytes -gt 0) { $oldText = ConvertTo-BcGiBText -Bytes $oldBytes }
    }
    $script:CapacityEditText = $text
    $script:CapacityDirty = ([string]$text -ne $oldText)
    [void](Update-BcCapacityPanel -Window $ctx.Window -Snapshot $ctx.Snapshot -Sample $null -State $ctx.State -StatusKey $ctx.StatusKey -Busy $ctx.Busy)
}

function Register-BcCapacityUiEvents {
    param($Window)
    if ($null -eq $Window) { return }
    if ($null -eq $script:BcUiCapacityWiredWindows) { $script:BcUiCapacityWiredWindows = New-Object System.Collections.ArrayList }
    foreach ($existing in $script:BcUiCapacityWiredWindows) {
        if ([object]::ReferenceEquals($existing, $Window)) { return }
    }
    [void]$script:BcUiCapacityWiredWindows.Add($Window)
    $win = $Window

    $txt = Get-BcUiNamedControl -Window $win -Name 'TxtCapacityInput'
    if ($null -ne $txt) {
        $txt.Add_TextChanged({ param($sender, $e) try { Sync-BcCapacityInputChanged -Window $win } catch { } }.GetNewClosure())
    }
    $slider = Get-BcUiNamedControl -Window $win -Name 'SliderCapacity'
    if ($null -ne $slider) {
        $slider.Add_ValueChanged({ param($sender, $e) try { Sync-BcCapacitySliderChanged -Window $win } catch { } }.GetNewClosure())
    }
    $btnEdit = Get-BcUiNamedControl -Window $win -Name 'BtnEditCapacity'
    if ($null -ne $btnEdit) {
        # C-1: the real toolbar button opens the capacity editor through the same
        # action gate as every other write action. Start-BcUiApp skips its generic
        # binding for this button so a real click opens the editor exactly once.
        $btnEdit.Add_Click({ param($sender, $e) try { Invoke-BcUiAction -Action 'EditCapacity' } catch { } }.GetNewClosure())
    }
    $btnMax = Get-BcUiNamedControl -Window $win -Name 'BtnCapacityMax'
    if ($null -ne $btnMax) {
        $btnMax.Add_Click({ param($sender, $e) try { Invoke-BcUiCapacityMax } catch { } }.GetNewClosure())
    }
    $btnApply = Get-BcUiNamedControl -Window $win -Name 'BtnCapacityApply'
    if ($null -ne $btnApply) {
        $btnApply.Add_Click({ param($sender, $e) try { [void](Invoke-BcUiResizeApply) } catch { } }.GetNewClosure())
    }
    $btnCancel = Get-BcUiNamedControl -Window $win -Name 'BtnCapacityCancel'
    if ($null -ne $btnCancel) {
        $btnCancel.Add_Click({ param($sender, $e) try { Invoke-BcUiCapacityCancel } catch { } }.GetNewClosure())
    }
    $btnRecover = Get-BcUiNamedControl -Window $win -Name 'BtnRecoverResize'
    if ($null -ne $btnRecover) {
        $btnRecover.Add_Click({ param($sender, $e) try { [void](Invoke-BcUiRecoverResize) } catch { } }.GetNewClosure())
    }
    $list = Get-BcUiNamedControl -Window $win -Name 'TaskItems'
    if ($null -ne $list) {
        $menu = $null
        try { $menu = $list.ContextMenu } catch { $menu = $null }
        if ($null -eq $menu) {
            $menu = New-Object System.Windows.Controls.ContextMenu
            $mi = New-Object System.Windows.Controls.MenuItem
            $mi.Header = '重新配置缓存容量与目标盘…'
            $mi.Tag = 'Reconfigure'
            $mi.Add_Click({ param($sender, $e) try { [void](Invoke-BcUiReconfigure) } catch { } }.GetNewClosure())
            [void]$menu.Items.Add($mi)
            try { $list.ContextMenu = $menu } catch { }
        }
    }
}

function Update-BcCapacityPanel {
    param(
        $Window,
        $Snapshot,
        $Sample,
        $State,
        [string]$StatusKey = '',
        [bool]$Busy = $false
    )
    $script:CapacitySyncing = $true
    try {
        $st = $State
        $snap = $Snapshot
        if ($null -eq $snap -and $null -ne $st) { $snap = $st.LastSnapshot }
        $key = ([string]$StatusKey).Trim().ToLowerInvariant()
        if ([string]::IsNullOrWhiteSpace($key) -and $null -ne $snap) { $key = Get-BcUiStatusKey -Snapshot $snap }
        $isBusy = [bool]$Busy
        if ($null -ne $script:ActiveJob) { $isBusy = $true }
        if (-not $isBusy -and -not [string]::IsNullOrWhiteSpace($key)) {
            try { $meta = Get-BcStatusMeta -Status $key; $isBusy = [bool]$meta.IsBusy } catch { }
            if ($key -eq 'installing' -or $key -eq 'initializing') { $isBusy = $true }
        }

        $stateObj = Get-BcUiProp -Object $snap -Name 'State' -Default $null
        $oldBytes = [int64]0
        if ($null -ne $stateObj) {
            $oldBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $stateObj -Name 'cacheDataBytes' -Default 0) -Default 0)
        }
        $oldText = ''
        if ($oldBytes -gt 0) { $oldText = ConvertTo-BcGiBText -Bytes $oldBytes }
        $targetLetter = 'F'
        if ($null -ne $stateObj) {
            $letter = ([string](Get-BcUiProp -Object $stateObj -Name 'targetDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
            if (-not [string]::IsNullOrWhiteSpace($letter)) { $targetLetter = $letter }
        }
        $journalInterrupted = $false
        if ($null -ne $snap) { $journalInterrupted = [bool](Get-BcUiProp -Object $snap -Name 'ResizeJournalInterrupted' -Default $false) }
        $driverCompat = Get-BcUiDriverCompat -Snapshot $snap
        $driverBlocked = [bool]$driverCompat.CapacityBlocked

        $maxBytes = [int64]0
        try { $maxBytes = [int64](Get-BcCapacityMaxBytes -Snapshot $snap -CurrentBytes $oldBytes) } catch { $maxBytes = [int64]1099511627776 }
        # I-2: a zero memory safety limit is a real "cannot edit" answer, not an
        # unknown disk maximum. Only positive maxima are normalized to 0.25..1TiB.
        $memoryBlocked = [bool]($maxBytes -le 0)
        if (-not $memoryBlocked) {
            if ($maxBytes -lt 268435456) { $maxBytes = [int64]268435456 }
            if ($maxBytes -gt 1099511627776) { $maxBytes = [int64]1099511627776 }
        }
        $memoryReason = '内存安全上限为 0：当前可用内存不足，需要更多内存后才能调整缓存容量。'
        $memoryRangeText = '内存安全上限为 0，暂不可调整缓存容量（需要更多内存）。'

        $enabled = $true
        $reason = ''
        if ($isBusy) {
            $enabled = $false
            $reason = '等待当前后台任务完成后再调整缓存容量。'
        } elseif ($journalInterrupted) {
            $enabled = $false
            $reason = '上次容量调整未完成，请先恢复未完成的容量调整。'
        } elseif ($key -eq 'pending_reboot' -or $key -eq 'stopped_pending_reboot') {
            $enabled = $false
            $reason = '当前任务正在等待重启生效，请完成重启后再调整缓存容量。'
        } elseif ($driverBlocked) {
            $enabled = $false
            $reason = [string]$driverCompat.Message
        } elseif ($memoryBlocked) {
            $enabled = $false
            $reason = $memoryReason
        } elseif ($key -ne 'running' -and $key -ne 'stopped') {
            $enabled = $false
            $reason = '当前状态下不能调整缓存容量。'
        } elseif ($oldBytes -le 0) {
            $enabled = $false
            $reason = '尚未检测到有效的缓存容量配置。'
        }

        if (-not [bool]$script:CapacityDirty) {
            $script:CapacityEditText = $oldText
            $script:CapacityBaselineText = $oldText
            $script:CapacityOriginalBytes = $oldBytes
        } elseif ([string]::IsNullOrEmpty([string]$script:CapacityBaselineText)) {
            $script:CapacityBaselineText = $oldText
            if ([int64]$script:CapacityOriginalBytes -le 0) { $script:CapacityOriginalBytes = $oldBytes }
        }
        $editText = [string]$script:CapacityEditText
        if ($memoryBlocked) {
            # Bypass Get-BcCapacityEditState: it normalizes a zero maximum up to
            # 0.25 GiB and would display an editable range that cannot be honored.
            $model = [pscustomobject]@{
                Valid = $false
                Error = $memoryReason
                DataBytes = [int64]0
                Layout = $null
                Dirty = $false
                MaxGiBText = '0.00'
                ActualGiBText = ''
                RangeText = $memoryRangeText
                DetailText = ''
                IsMax = $false
            }
        } else {
            $model = Get-BcCapacityEditState -Text $editText -MaxDataBytes $maxBytes -CurrentBytes $oldBytes -Enabled $enabled
        }
        $isDirty = [bool]$script:CapacityDirty
        $canApply = [bool]($enabled -and [bool]$model.Valid -and [bool]$model.Dirty -and ($null -ne $model.Layout) -and ([int64]$model.DataBytes -ne $oldBytes))
        $canCancel = [bool]($enabled -and $isDirty)
        $errorText = ''
        if ($memoryBlocked) { $errorText = $memoryReason }
        elseif (-not $enabled) { $errorText = $reason }
        elseif (-not [bool]$model.Valid) { $errorText = [string]$model.Error }
        $rangeText = [string]$model.RangeText
        $detailText = '当前：' + $(if ($oldBytes -gt 0) { $oldText + ' GiB' } else { '—' })
        if ($memoryBlocked) {
            $detailText += ' · ' + $memoryRangeText
        } elseif (-not [string]::IsNullOrWhiteSpace([string]$model.DetailText)) {
            $detailText += ' · ' + [string]$model.DetailText
        } else {
            $detailText += ' · 输入有效容量后显示实际容量、块数与索引内存估算。'
        }
        $hintText = ''
        if ($isBusy) { $hintText = '后台任务运行中，容量编辑暂时不可用。' }
        elseif ($memoryBlocked) { $hintText = $memoryReason }
        elseif ($journalInterrupted) { $hintText = '请先点击“恢复容量调整”，完成后再编辑容量。' }
        elseif (-not $enabled) { $hintText = $reason }
        elseif ($key -eq 'running') { $hintText = '修改后立即生效：将清空缓存内容并重新预热；不影响 ' + $targetLetter + ': 数据；无需重启。' }
        else { $hintText = '仅重建缓存文件；点击恢复加速后生效；不影响 ' + $targetLetter + ': 数据。' }

        $script:CapacityLastSnapshot = $snap
        $script:CapacityLastWindow = $Window
        $script:CapacityLastState = $st
        $script:CapacityLastStatusKey = $key

        # C-1: the panel is visible only while the editor is explicitly open and
        # the current state can still edit capacity. Ordinary refreshes of the
        # same task keep it open; a state that becomes non-editable closes it.
        $showPanel = [bool]$script:CapacityEditOpen
        if ($showPanel -and (-not $enabled)) {
            $script:CapacityEditOpen = $false
            $showPanel = $false
        }
        $win = $Window
        if ($null -ne $win) {
            try { Register-BcCapacityUiEvents -Window $win } catch { }
            try { Set-BcUiVisibility -Window $win -Name 'CapacityEditPanel' -Visible $showPanel } catch { }
            $txt = Get-BcUiNamedControl -Window $win -Name 'TxtCapacityInput'
            if ($null -ne $txt) {
                try { if ([string]$txt.Text -ne $editText) { $txt.Text = $editText } } catch { }
                try { $txt.IsEnabled = $enabled } catch { }
                try {
                    if ($enabled) { $txt.ToolTip = '输入 0.25–' + (ConvertTo-BcGiBText -Bytes $maxBytes) + ' GiB 之间的容量，最多两位小数。' }
                    else { $txt.ToolTip = $reason }
                } catch { }
            }
            $slider = Get-BcUiNamedControl -Window $win -Name 'SliderCapacity'
            if ($null -ne $slider) {
                $maxGiB = [double]$maxBytes / 1073741824.0
                try { $slider.Minimum = 0.25 } catch { }
                if ($memoryBlocked) {
                    # Keep the disabled slider on a valid range; never expose a
                    # bogus 479.05 GiB disk maximum when memory allows zero bytes.
                    $maxGiB = 0.25
                    try { $slider.Maximum = 0.25; $slider.Value = 0.25 } catch { }
                } else {
                    try { $slider.Maximum = $maxGiB } catch { }
                    $gib = ConvertFrom-BcGiBText -Text $editText
                    if ($null -ne $gib) {
                        $val = [double]$gib
                        if ($val -lt 0.25) { $val = 0.25 }
                        if ($val -gt $maxGiB) { $val = $maxGiB }
                        try { $slider.Value = $val } catch { }
                    }
                }
                try { $slider.IsEnabled = $enabled } catch { }
                try { $slider.ToolTip = if ($enabled) { '拖动滑块设置新容量，输入框与滑块双向同步。' } else { $reason } } catch { }
            }
            $btnMax = Get-BcUiNamedControl -Window $win -Name 'BtnCapacityMax'
            if ($null -ne $btnMax) {
                try { $btnMax.IsEnabled = $enabled } catch { }
                try { $btnMax.ToolTip = if ($enabled) { '使用当前允许的最大容量（' + (ConvertTo-BcGiBText -Bytes $maxBytes) + ' GiB）。' } else { $reason } } catch { }
            }
            $btnApply = Get-BcUiNamedControl -Window $win -Name 'BtnCapacityApply'
            if ($null -ne $btnApply) {
                try { $btnApply.IsEnabled = $canApply } catch { }
                try {
                    if ($canApply) { $btnApply.ToolTip = '按新容量重建缓存，并重新开始预热。' }
                    elseif (-not $enabled) { $btnApply.ToolTip = $reason }
                    elseif (-not [string]::IsNullOrWhiteSpace($errorText)) { $btnApply.ToolTip = $errorText }
                    elseif (-not $isDirty) { $btnApply.ToolTip = '修改容量后即可应用新容量。' }
                    else { $btnApply.ToolTip = '新容量与当前容量相同，无需应用。' }
                } catch { }
            }
            $btnCancel = Get-BcUiNamedControl -Window $win -Name 'BtnCapacityCancel'
            if ($null -ne $btnCancel) {
                try { $btnCancel.IsEnabled = $canCancel } catch { }
                try { $btnCancel.ToolTip = '放弃编辑并恢复当前容量。' } catch { }
            }
            Set-BcUiText -Window $win -Name 'TxtCapacityRange' -Text $rangeText
            Set-BcUiText -Window $win -Name 'TxtCapacityDetail' -Text $detailText
            Set-BcUiText -Window $win -Name 'TxtCapacityHint' -Text $hintText
            Set-BcUiText -Window $win -Name 'TxtCapacityError' -Text $errorText
            if (($journalInterrupted -or $driverBlocked -or $memoryBlocked) -and -not $isBusy) {
                $editBlockedTip = $reason
                if ($memoryBlocked) { $editBlockedTip = $memoryReason }
                Set-BcUiButtonState -Window $win -Name 'BtnEditCapacity' -Enabled $false -ToolTip $editBlockedTip
            }
            $items = Get-BcUiNamedControl -Window $win -Name 'TaskItems'
            if ($null -ne $items) {
                try {
                    if ($null -ne $items.ContextMenu) {
                        foreach ($item in $items.ContextMenu.Items) {
                            if ($null -ne $item -and [string]$item.Tag -eq 'Reconfigure') {
                                $reconfEnabled = [bool]($key -eq 'stopped' -and (-not $isBusy) -and (-not $journalInterrupted) -and (-not $driverBlocked))
                                try { $item.IsEnabled = $reconfEnabled } catch { }
                                try {
                                    if ($reconfEnabled) { $item.ToolTip = '重新配置缓存盘、目标盘或缓存容量（将清空缓存并需要重启）。' }
                                    elseif ($isBusy) { $item.ToolTip = Get-BcUiBusyReason }
                                    elseif ($journalInterrupted) { $item.ToolTip = '请先恢复上次未完成的容量调整。' }
                                    elseif ($driverBlocked) { $item.ToolTip = $reason }
                                    else { $item.ToolTip = '仅已停止的缓存任务可以重新配置；请先停止加速并重启。' }
                                } catch { }
                            }
                        }
                    }
                } catch { }
            }
        }

        $sliderMaxGiB = [double]$maxBytes / 1073741824.0
        return [pscustomobject]@{
            Enabled = [bool]$enabled
            OldBytes = [int64]$oldBytes
            MaxBytes = [int64]$maxBytes
            SliderMaxGiB = [double]$sliderMaxGiB
            SliderMinGiB = [double]0.25
            Model = $model
            CanApply = [bool]$canApply
            CanCancel = [bool]$canCancel
            RangeText = [string]$rangeText
            DetailText = [string]$detailText
            ErrorText = [string]$errorText
            Reason = [string]$reason
            JournalInterrupted = [bool]$journalInterrupted
            DriverBlocked = [bool]$driverBlocked
            MemoryBlocked = [bool]$memoryBlocked
            MemoryReason = [string]$memoryReason
            PanelOpen = [bool]$script:CapacityEditOpen
            Dirty = [bool]$isDirty
            Valid = [bool]$model.Valid
            EditText = [string]$editText
            HintText = [string]$hintText
            Busy = [bool]$isBusy
            StatusKey = [string]$key
            TargetLetter = [string]$targetLetter
        }
    } finally {
        $script:CapacitySyncing = $false
    }
}

function Invoke-BcUiCapacityCancel {
    if ($null -ne $script:ActiveJob) { return }
    $oldBytes = [int64]$script:CapacityOriginalBytes
    $oldText = [string]$script:CapacityBaselineText
    if ([string]::IsNullOrEmpty($oldText) -and $oldBytes -gt 0) { $oldText = ConvertTo-BcGiBText -Bytes $oldBytes }
    $script:CapacityDirty = $false
    $script:CapacityEditText = $oldText
    $script:CapacityBaselineText = $oldText
    $script:CapacityEditOpen = $false
    $ctx = Get-BcUiCapacityLiveContext
    if ($null -ne $ctx.Window) {
        [void](Update-BcCapacityPanel -Window $ctx.Window -Snapshot $ctx.Snapshot -Sample $null -State $ctx.State -StatusKey $ctx.StatusKey -Busy $ctx.Busy)
    } else {
        $lastWin = $script:CapacityLastWindow
        if ($null -ne $lastWin) {
            try { Set-BcUiVisibility -Window $lastWin -Name 'CapacityEditPanel' -Visible $false } catch { }
        }
    }
}

function Invoke-BcUiCapacityMax {
    if ($null -ne $script:ActiveJob) { return }
    $ctx = Get-BcUiCapacityLiveContext
    if ($null -eq $ctx.Snapshot -or [bool]$ctx.Busy) { return }
    if ([bool](Get-BcUiProp -Object $ctx.Snapshot -Name 'ResizeJournalInterrupted' -Default $false)) { return }
    if ((Get-BcUiDriverCompat -Snapshot $ctx.Snapshot).CapacityBlocked) { return }
    $key = $ctx.StatusKey
    if ($key -ne 'running' -and $key -ne 'stopped') { return }
    $stateObj = Get-BcUiProp -Object $ctx.Snapshot -Name 'State' -Default $null
    $oldBytes = [int64]$script:CapacityOriginalBytes
    if ($oldBytes -le 0 -and $null -ne $stateObj) {
        $oldBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $stateObj -Name 'cacheDataBytes' -Default 0) -Default 0)
    }
    if ($oldBytes -le 0) { return }
    $maxBytes = [int64](Get-BcCapacityMaxBytes -Snapshot $ctx.Snapshot -CurrentBytes $oldBytes)
    if ($maxBytes -le 0) {
        # I-2: zero memory safety limit disables "maximum" just like the input.
        if ($null -ne $ctx.Window) {
            [void](Update-BcCapacityPanel -Window $ctx.Window -Snapshot $ctx.Snapshot -Sample $null -State $ctx.State -StatusKey $ctx.StatusKey -Busy $ctx.Busy)
        }
        return
    }
    $oldText = [string]$script:CapacityBaselineText
    if ([string]::IsNullOrEmpty($oldText) -and $oldBytes -gt 0) { $oldText = ConvertTo-BcGiBText -Bytes $oldBytes }
    if ([int64]$script:CapacityOriginalBytes -le 0) { $script:CapacityOriginalBytes = $oldBytes }
    $script:CapacityBaselineText = $oldText
    $newText = ConvertTo-BcGiBText -Bytes $maxBytes
    $script:CapacityEditText = $newText
    $script:CapacityDirty = ($newText -ne $oldText)
    if ($null -ne $ctx.Window) {
        [void](Update-BcCapacityPanel -Window $ctx.Window -Snapshot $ctx.Snapshot -Sample $null -State $ctx.State -StatusKey $ctx.StatusKey -Busy $ctx.Busy)
    }
}

function Invoke-BcUiEditCapacity {
    if ($null -ne $script:ActiveJob) { return }
    $ctx = Get-BcUiCapacityLiveContext
    if ($null -eq $ctx.State -or $null -eq $ctx.Snapshot) { return }
    if ([bool](Get-BcUiProp -Object $ctx.Snapshot -Name 'ResizeJournalInterrupted' -Default $false)) { return }
    if ((Get-BcUiDriverCompat -Snapshot $ctx.Snapshot).CapacityBlocked) { return }
    $key = $ctx.StatusKey
    if ($key -ne 'running' -and $key -ne 'stopped') { return }
    $win = $ctx.Window
    if ($null -eq $win) { return }
    # C-1: opening the editor makes CapacityEditPanel visible through the same
    # presenter update that computes enabled/range/error state. If the state is
    # not editable (busy/journal/driver/memory/status), the update closes it again.
    $script:CapacityEditOpen = $true
    $panel = Update-BcCapacityPanel -Window $win -Snapshot $ctx.Snapshot -Sample $null -State $ctx.State -StatusKey $key -Busy $ctx.Busy
    if ($null -eq $panel -or -not [bool]$panel.Enabled) {
        $script:CapacityEditOpen = $false
        return
    }
    try { $win.UpdateLayout() } catch { }
    $txt = Get-BcUiNamedControl -Window $win -Name 'TxtCapacityInput'
    if ($null -ne $txt) {
        try { [void]$txt.Focus() } catch { }
        try { [System.Windows.Input.FocusManager]::SetFocusedElement($win, $txt) } catch { }
        try { $txt.SelectAll() } catch { }
        try { $txt.CaretIndex = $txt.Text.Length } catch { }
    }
    try {
        if ($null -ne $win.Dispatcher) {
            [void]$win.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::Input, [Action]{
                try {
                    if (-not [bool]$script:CapacityEditOpen) { return }
                    $active = $script:UiWindow
                    if ($null -eq $active) { return }
                    $t = Get-BcUiNamedControl -Window $active -Name 'TxtCapacityInput'
                    if ($null -ne $t -and [bool]$t.IsVisible -and [bool]$t.IsEnabled) {
                        try { [System.Windows.Input.FocusManager]::SetFocusedElement($active, $t) } catch { }
                        [void]$t.Focus()
                        $t.SelectAll()
                        try { $t.CaretIndex = $t.Text.Length } catch { }
                    }
                } catch { }
            })
        }
    } catch { }
}

function Confirm-BcResizeDialog {
    param($Context, $ConfirmHandler = $null)
    $handler = $ConfirmHandler
    if ($null -eq $handler) { $handler = $script:BcResizeConfirmHandler }
    if ($null -ne $handler) {
        try { return [bool](& $handler $Context) } catch { return $false }
    }
    $result = Confirm-BcDialog -Title '调整缓存容量' -Message ([string]$Context.Message) -ShowCheck $false -RequireCheck $false -OkText '确认调整' -CancelText '取消'
    return [bool]$result.Ok
}

function Invoke-BcUiResizeApply {
    param([int64]$RequestedBytes = 0)
    if ($null -ne $script:ActiveJob) { return $null }
    $ctx = Get-BcUiCapacityLiveContext
    $snap = $ctx.Snapshot
    if ($null -eq $snap) { return $null }
    if ([bool](Get-BcUiProp -Object $snap -Name 'ResizeJournalInterrupted' -Default $false)) { return $null }
    if ((Get-BcUiDriverCompat -Snapshot $snap).CapacityBlocked) { return $null }
    $key = $ctx.StatusKey
    if ($key -ne 'running' -and $key -ne 'stopped') { return $null }
    $stateObj = Get-BcUiProp -Object $snap -Name 'State' -Default $null
    $oldBytes = [int64]0
    if ($null -ne $stateObj) {
        $oldBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $stateObj -Name 'cacheDataBytes' -Default 0) -Default 0)
    }
    if ($oldBytes -le 0) { return $null }
    $maxBytes = [int64](Get-BcCapacityMaxBytes -Snapshot $snap -CurrentBytes $oldBytes)
    if ($maxBytes -le 0) {
        # I-2: memory safety limit is zero - keep the panel open (if it is open)
        # with the explanatory error instead of silently doing nothing.
        if ($null -ne $ctx.Window) {
            [void](Update-BcCapacityPanel -Window $ctx.Window -Snapshot $snap -Sample $null -State $ctx.State -StatusKey $ctx.StatusKey -Busy $ctx.Busy)
        }
        return $null
    }
    if ($RequestedBytes -gt 0) { $editText = ConvertTo-BcGiBText -Bytes $RequestedBytes }
    else { $editText = [string]$script:CapacityEditText }
    $model = Get-BcCapacityEditState -Text $editText -MaxDataBytes $maxBytes -CurrentBytes $oldBytes -Enabled $true
    if (-not [bool]$model.Valid -or $null -eq $model.Layout) {
        # C-1: validation failure never closes the editor; refresh so the error
        # text is visible and Apply stays disabled.
        if ($null -ne $ctx.Window) {
            [void](Update-BcCapacityPanel -Window $ctx.Window -Snapshot $snap -Sample $null -State $ctx.State -StatusKey $ctx.StatusKey -Busy $ctx.Busy)
        }
        return $null
    }
    if (-not [bool]$model.Dirty) { return $null }
    $layout = $model.Layout
    $newBytes = [int64]$layout.DataBytes
    $oldAlignedBytes = $oldBytes
    try { $oldAlignedBytes = [int64](Get-BcLayoutForDataBytes -DataBytes $oldBytes).DataBytes } catch { $oldAlignedBytes = $oldBytes }
    if ($newBytes -eq $oldBytes -or $newBytes -eq $oldAlignedBytes) { return $null }
    $targetLetter = 'F'
    if ($null -ne $stateObj) {
        $letter = ([string](Get-BcUiProp -Object $stateObj -Name 'targetDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
        if (-not [string]::IsNullOrWhiteSpace($letter)) { $targetLetter = $letter }
    }
    $oldText = ConvertTo-BcGiBText -Bytes $oldBytes
    $newText = ConvertTo-BcGiBText -Bytes $newBytes
    $indexBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $layout -Name 'IndexMemoryBytes' -Default 0) -Default 0)
    $peakBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $layout -Name 'PeakMemoryBytes' -Default 0) -Default 0)
    $blocks = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $layout -Name 'Blocks' -Default 0) -Default 0)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $indexGiBText = [string]::Format($inv, '{0:F2}', ([double]$indexBytes / 1073741824.0))
    $peakGiBText = [string]::Format($inv, '{0:F2}', ([double]$peakBytes / 1073741824.0))
    $blocksText = $blocks.ToString($inv)
    if ($key -eq 'stopped') {
        $lines = @(
            '当前容量：' + $oldText + ' GiB',
            '新容量：' + $newText + ' GiB',
            '',
            '继续将执行以下操作：',
            '· 当前加速已停止，本次仅重建缓存文件，保持停止状态',
            '· 操作完成后仍保持停止，不会开始加速；恢复加速后生效',
            '· 不影响 ' + $targetLetter + ': 数据',
            '',
            '索引常驻内存估算：约 ' + $indexGiBText + ' GiB（峰值约 ' + $peakGiBText + ' GiB）',
            '· 缓存块数：' + $blocksText
        )
    } else {
        $lines = @(
            '当前容量：' + $oldText + ' GiB',
            '新容量：' + $newText + ' GiB',
            '',
            '继续将执行以下操作：',
            '· 会清空缓存内容并重新预热',
            '· 不影响 ' + $targetLetter + ': 数据',
            '· 无需重启（运行中）',
            '',
            '索引常驻内存估算：约 ' + $indexGiBText + ' GiB（峰值约 ' + $peakGiBText + ' GiB）',
            '· 缓存块数：' + $blocksText
        )
    }
    $message = $lines -join "`n"
    $confirmCtx = [pscustomobject]@{
        Kind = 'resize'
        OldGiBText = $oldText
        NewGiBText = $newText
        OldBytes = [int64]$oldBytes
        NewBytes = [int64]$newBytes
        IndexMemoryBytes = [int64]$indexBytes
        PeakMemoryBytes = [int64]$peakBytes
        Blocks = [int64]$blocks
        TargetDriveLetter = $targetLetter
        Layout = $layout
        Message = $message
    }
    if (-not (Confirm-BcResizeDialog -Context $confirmCtx)) { return $null }
    $newJobId = [guid]::NewGuid().ToString('N')
    $jobArguments = @(Get-BcResizeJobArgs -CacheBytes $newBytes -JobId $newJobId)
    $job = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments $jobArguments
    if ($null -ne $job) {
        # C-1: an accepted resize closes the editor; the job panel takes over.
        $script:CapacityEditOpen = $false
        if ($null -ne $ctx.Window) {
            try { Set-BcUiVisibility -Window $ctx.Window -Name 'CapacityEditPanel' -Visible $false } catch { }
        }
    }
    return $job
}

function Start-BcUiResize {
    param([int64]$CacheBytes = 0)
    if ($null -ne $script:ActiveJob) { return $null }
    if ($CacheBytes -le 0) { return $null }
    return (Invoke-BcUiResizeApply -RequestedBytes $CacheBytes)
}

function Invoke-BcUiRecoverResize {
    if ($null -ne $script:ActiveJob) { return $null }
    $state = $script:UiState
    if ($null -eq $state -or $null -eq $state.LastSnapshot) { return $null }
    $snap = $state.LastSnapshot
    if (-not [bool](Get-BcUiProp -Object $snap -Name 'ResizeJournalInterrupted' -Default $false)) { return $null }
    $journal = Get-BcUiProp -Object $snap -Name 'ResizeJournal' -Default $null
    $oldJobId = ''
    if ($null -ne $journal) { $oldJobId = [string](Get-BcUiProp -Object $journal -Name 'JobId' -Default '') }
    if ([string]::IsNullOrWhiteSpace($oldJobId)) { $oldJobId = [string](Get-BcUiProp -Object $snap -Name 'ResizeJournalJobId' -Default '') }
    $ctx = [pscustomobject]@{
        Kind = 'recover'
        Message = '上次容量调整未完成（原任务：' + $oldJobId + '）。是否继续恢复被中断的容量调整流程？恢复过程不会格式化缓存盘或目标盘，也不会影响目标盘数据。'
        JobId = $oldJobId
        Snapshot = $snap
    }
    $handler = $script:BcResizeRecoverConfirmHandler
    $confirmed = $false
    if ($null -ne $handler) {
        try { $confirmed = [bool](& $handler $ctx) } catch { $confirmed = $false }
    } else {
        $result = Confirm-BcDialog -Title '恢复容量调整' -Message ([string]$ctx.Message) -ShowCheck $false -RequireCheck $false -OkText '继续恢复' -CancelText '取消'
        $confirmed = [bool]$result.Ok
    }
    if (-not $confirmed) { return $null }
    $newJobId = [guid]::NewGuid().ToString('N')
    $jobArguments = @('-Recover', '-JobId', $newJobId)
    $job = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments $jobArguments
    return $job
}

function Show-BcTaskWizard {
    param(
        [string]$Mode = 'new',
        $Prefill = $null,
        $PrefillState = $null,
        $Snapshot = $null,
        $State = $null,
        $Settings = $null,
        [string]$AppRoot = ''
    )
    $handler = $script:BcTaskWizardHandler
    if ($null -eq $handler) { return $null }
    $pf = $Prefill
    if ($null -eq $pf) { $pf = $PrefillState }
    if ($null -eq $pf) { $pf = $State }
    $snap = $Snapshot
    if ($null -eq $snap -and $null -ne $pf) { $snap = Get-BcUiProp -Object $pf -Name 'LastSnapshot' -Default $null }
    if ($null -eq $snap -and $null -ne $script:UiState) { $snap = $script:UiState.LastSnapshot }
    $settingsObj = $Settings
    if ($null -eq $settingsObj) {
        try { $settingsObj = Get-BcDefaultUiSettings } catch { $settingsObj = [pscustomobject]@{} }
    }
    $root = $AppRoot
    if ([string]::IsNullOrWhiteSpace($root)) { $root = Get-BcUiAppRoot }
    $ctx = [pscustomobject]@{
        Mode = [string]$Mode
        Prefill = $pf
        PrefillState = $pf
        Snapshot = $snap
        Settings = $settingsObj
        AppRoot = [string]$root
        PhysicalTestMode = [bool]$script:PhysicalTestMode
    }
    try { return (& $handler $ctx) } catch {
        try { Write-BcLog ("task wizard handler failed: " + $_.Exception.Message) } catch { }
        return $null
    }
}

function Start-BcReconfigureJob {
    param($Plan)
    if ($null -ne $script:ActiveJob) { return $null }
    if ($null -eq $Plan) { return $null }
    $mode = ([string](Get-BcUiProp -Object $Plan -Name 'Mode' -Default 'reconfigure')).Trim().ToLowerInvariant()
    if ($mode -ne 'reconfigure') { return $null }
    $letter = ([string](Get-BcUiProp -Object $Plan -Name 'TargetDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
    if ($letter -notmatch '^[A-Z]$') { return $null }
    $disk = [int](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Plan -Name 'CacheDiskNumber' -Default -1) -Default -1)
    if ($disk -lt 0) { return $null }
    $cacheBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Plan -Name 'CacheBytes' -Default 0) -Default 0)
    if ($cacheBytes -lt 268435456 -or $cacheBytes -gt 1099511627776) { return $null }
    $argsList = New-Object 'System.Collections.Generic.List[string]'
    foreach ($a in @(Get-BcWizardInstallArgs -Mode 'reconfigure' -CacheDiskNumber $disk -TargetDriveLetter $letter -CacheBytes $cacheBytes)) {
        $argsList.Add([string]$a)
    }
    if ([bool]$script:PhysicalTestMode) { $argsList.Add('-AllowTestSignedPhysical') }
    Write-BcLog ("reconfigure launch planned target=$letter cacheDisk=$disk bytes=$cacheBytes testSigned=$([bool]$script:PhysicalTestMode)")
    $job = Start-BcUiJob -Kind 'reconfigure' -ScriptName 'install.ps1' -Arguments ([string[]]$argsList.ToArray())
    return $job
}

function Invoke-BcUiReconfigure {
    if ($null -ne $script:ActiveJob) { return $null }
    $state = $script:UiState
    if ($null -eq $state -or $null -eq $state.LastSnapshot) { return $null }
    $snapshot = $state.LastSnapshot
    $statusKey = Get-BcUiStatusKey -Snapshot $snapshot
    if ($statusKey -ne 'stopped') { return $null }
    if ([bool](Get-BcUiProp -Object $snapshot -Name 'ResizeJournalInterrupted' -Default $false)) { return $null }
    if ((Get-BcUiDriverCompat -Snapshot $snapshot).CapacityBlocked) { return $null }
    if (-not (Test-BcUiActionAllowed -Action 'Reconfigure' -Status $statusKey -Snapshot $snapshot)) { return $null }
    if ($null -eq $script:BcTaskWizardHandler) {
        Show-BcUiPlaceholder -Message '重新配置向导将在界面改版的后续步骤接入；当前未修改任何磁盘、配置或缓存数据。'
        return $null
    }
    $prefillState = Get-BcUiProp -Object $snapshot -Name 'State' -Default $null
    $plan = Show-BcTaskWizard -Mode 'reconfigure' -Prefill $prefillState -Snapshot $snapshot -State $state
    if ($null -eq $plan) { return $null }
    if ([bool](Get-BcUiProp -Object $plan -Name 'Submitted' -Default $false)) { return $plan }
    return (Start-BcReconfigureJob -Plan $plan)
}

function Update-BcMainUi {
    param(
        $Window,
        $Snapshot,
        $Sample,
        $Prev,
        $State,
        [double]$ElapsedSeconds = 0,
        [string]$SnapshotError = ''
    )
    if ($null -eq $State) { $State = New-BcUiAppState }
    if ([string]::IsNullOrWhiteSpace($SnapshotError)) { $SnapshotError = '' }
    $State.SnapshotError = [string]$SnapshotError
    if ([string]::IsNullOrEmpty($SnapshotError) -and $null -eq $Snapshot) {
        $Snapshot = [pscustomobject]@{
            Key = 'unconfigured'; State = $null; Ready = $null; L2 = $null
            DriverVersion = [uint32]0; DriverSupportsV3 = $false; TestSigning = $null
            TotalRamBytes = [int64]0; FreeRamBytes = [int64]0; UsedRamBytes = [int64]0
            ResizeJournalInterrupted = $false; Admin = $true
        }
    }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $statusKey = Get-BcUiStatusKey -Snapshot $Snapshot
    $driverCompat = Get-BcUiDriverCompat -Snapshot $Snapshot
    $pendingDriverUpdate = [bool](Get-BcUiProp -Object $State -Name 'PendingDriverUpdate' -Default $false)
    # An explicit PendingDriverUpdate flag covers the short window between the
    # update job succeeding and the refreshed snapshot reporting pending_reboot.
    # Clear it only on positive confirmation of a v3 driver. A version=0 snapshot
    # (e.g. Get-BcCtrlVersion failed) is not confirmation and must keep the reboot
    # banner/actions alive after a rollback failure (R2 Important-1).
    $driverConfirmedV3 = ($driverCompat.Known -and $driverCompat.SupportsV3 -and ($driverCompat.Version -ge [int64]0x00030000))
    if ($pendingDriverUpdate -and $driverConfirmedV3) {
        Set-BcUiPendingDriverUpdate -State $State -Pending $false
        $pendingDriverUpdate = $false
    }
    if ($pendingDriverUpdate -and $statusKey -ne 'pending_reboot' -and $statusKey -ne 'stopped_pending_reboot') {
        if ($statusKey -eq 'stopped') { $statusKey = 'stopped_pending_reboot' }
        else { $statusKey = 'pending_reboot' }
    }
    $meta = Get-BcStatusMeta -Status $statusKey
    $allowed = Get-BcAllowedActions -Status $statusKey
    $stateObj = Get-BcUiProp -Object $Snapshot -Name 'State' -Default $null
    $l2Obj = Get-BcUiProp -Object $Snapshot -Name 'L2' -Default $null
    if ($null -eq $l2Obj) { $l2Obj = Get-BcUiProp -Object $Snapshot -Name 'Ready' -Default $null }

    # --- sample derivation + chart series (throttled by sample interval, trimmed to window) ---
    $derived = $null
    if ($null -eq $Sample) {
        $State.LastProcessedSample = $null
        $State.LastDerived = $null
        $State.LastChartSampleTime = $null
        # No sample at all (not merely a gap): drop stale series so charts show placeholders.
        $State.HitPoints.Clear()
        $State.ReadPoints.Clear()
        $State.WritePoints.Clear()
    } else {
        $sameSample = $false
        if ($null -ne $State.LastProcessedSample) {
            if ([object]::ReferenceEquals($Sample, $State.LastProcessedSample)) { $sameSample = $true }
            elseif ($null -ne $Prev -and [object]::ReferenceEquals($Prev, $Sample)) {
                $ct = Get-BcUiProp -Object $Sample -Name 'Time' -Default $null
                $lt = Get-BcUiProp -Object $State.LastProcessedSample -Name 'Time' -Default $null
                if ($null -ne $ct -and $null -ne $lt) {
                    try { if ([datetime]$ct -eq [datetime]$lt) { $sameSample = $true } } catch { }
                }
            }
        }
        if ($sameSample) {
            $derived = $State.LastDerived
            if ($null -eq $derived) {
                $derived = [pscustomobject]@{
                    Gap = $true; HitRatePct = $null; IntervalHitRatePct = $null
                    L2ReadMiBps = $null; L2WriteMiBps = $null; OccupancyPct = $null
                    CapacityBytes = [int64]0; UsedBytes = [int64]0
                }
            }
        } else {
            $elapsed = [double]$ElapsedSeconds
            if ($elapsed -le 0) {
                $prevT = Get-BcUiProp -Object $Prev -Name 'Time' -Default $null
                $curT0 = Get-BcUiProp -Object $Sample -Name 'Time' -Default $null
                if ($null -ne $prevT -and $null -ne $curT0) {
                    try { $elapsed = ([datetime]$curT0 - [datetime]$prevT).TotalSeconds } catch { $elapsed = 0 }
                }
            }
            $derived = Get-BcSampleDerived -Prev $Prev -Cur $Sample -ElapsedSeconds $elapsed
            $State.LastDerived = $derived
            $State.LastProcessedSample = $Sample
            $curT = Get-BcUiProp -Object $Sample -Name 'Time' -Default $null
            $append = $false
            if ($null -eq $State.LastChartSampleTime) { $append = $true }
            elseif ($null -eq $curT) { $append = $true }
            else {
                $gapSec = 0.0
                try { $gapSec = ([datetime]$curT - [datetime]$State.LastChartSampleTime).TotalSeconds } catch { $gapSec = 0.0 }
                if ($gapSec -lt 0) { $gapSec = 0.0 }
                $minGap = [double]$State.SampleIntervalMs / 1000.0
                if ($gapSec -ge $minGap) { $append = $true }
            }
            if ($append) {
                if ([bool]$derived.Gap) {
                    [void]$State.HitPoints.Add($null)
                    [void]$State.ReadPoints.Add($null)
                    [void]$State.WritePoints.Add($null)
                } else {
                    if ($null -eq $derived.IntervalHitRatePct) { [void]$State.HitPoints.Add($null) } else { [void]$State.HitPoints.Add([double]$derived.IntervalHitRatePct) }
                    if ($null -eq $derived.L2ReadMiBps) { [void]$State.ReadPoints.Add($null) } else { [void]$State.ReadPoints.Add([double]$derived.L2ReadMiBps) }
                    if ($null -eq $derived.L2WriteMiBps) { [void]$State.WritePoints.Add($null) } else { [void]$State.WritePoints.Add([double]$derived.L2WriteMiBps) }
                }
                $State.LastChartSampleTime = $curT
                $win = [int]$State.ChartWindowSeconds
                if ($win -lt 1) { $win = 1 }
                while ($State.HitPoints.Count -gt $win) { $State.HitPoints.RemoveAt(0) }
                while ($State.ReadPoints.Count -gt $win) { $State.ReadPoints.RemoveAt(0) }
                while ($State.WritePoints.Count -gt $win) { $State.WritePoints.RemoveAt(0) }
            }
        }
    }

    # --- KPI text (strictly from derived sample; gaps/absence show placeholders) ---
    $hitRateText = '—'
    $readHitsText = '—'
    $l2ReadText = '— MiB/s'
    $l2WriteText = '— MiB/s'
    $usageText = '—'
    $capacityText = '—'
    if ($null -ne $Sample -and $null -ne $derived) {
        if ($null -ne $derived.HitRatePct) { $hitRateText = ([double]$derived.HitRatePct).ToString('F1', $inv) + '%' }
        $sampleReady = [bool](Get-BcUiProp -Object $Sample -Name 'Ready' -Default $false)
        $readHits = Get-BcUiProp -Object $Sample -Name 'ReadHitCount' -Default $null
        if ($sampleReady -and $null -ne $readHits) { $readHitsText = ([int64]$readHits).ToString('N0', $inv) }
        if ($null -ne $derived.L2ReadMiBps) { $l2ReadText = ([double]$derived.L2ReadMiBps).ToString('F1', $inv) + ' MiB/s' }
        if ($null -ne $derived.L2WriteMiBps) { $l2WriteText = ([double]$derived.L2WriteMiBps).ToString('F1', $inv) + ' MiB/s' }
        if ($null -ne $derived.OccupancyPct) { $usageText = ([double]$derived.OccupancyPct).ToString('F1', $inv) + '%' }
        if ($null -ne $derived.CapacityBytes -and [int64]$derived.CapacityBytes -gt 0) { $capacityText = (ConvertTo-BcGiBText -Bytes ([int64]$derived.CapacityBytes)) + ' GiB' }
    }
    Set-BcUiText -Window $Window -Name 'TxtHitRate' -Text $hitRateText
    Set-BcUiText -Window $Window -Name 'TxtReadHits' -Text $readHitsText
    Set-BcUiText -Window $Window -Name 'TxtL2ReadRate' -Text $l2ReadText
    Set-BcUiText -Window $Window -Name 'TxtL2WriteRate' -Text $l2WriteText
    Set-BcUiText -Window $Window -Name 'TxtCacheUsage' -Text $usageText
    Set-BcUiText -Window $Window -Name 'TxtCacheCapacity' -Text $capacityText

    # --- configuration / task card facts ---
    $targetLetter = ''
    $cacheLetter = ''
    $cacheFilePath = ''
    $stateCapacity = [int64]0
    if ($null -ne $stateObj) {
        $targetLetter = ([string](Get-BcUiProp -Object $stateObj -Name 'targetDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
        $cacheLetter = ([string](Get-BcUiProp -Object $stateObj -Name 'cacheDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
        $cacheFilePath = [string](Get-BcUiProp -Object $stateObj -Name 'cacheFilePath' -Default '')
        $stateCapacity = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $stateObj -Name 'cacheDataBytes' -Default 0) -Default 0)
    }
    if ([string]::IsNullOrWhiteSpace($cacheFilePath) -and -not [string]::IsNullOrWhiteSpace($cacheLetter)) {
        $cacheFilePath = $cacheLetter + ':\blockcache.bin'
    }

    $cardCapacityBytes = [int64]0
    $cardUsedBytes = [int64]0
    $cardReady = $false
    $cardUsageText = '—'
    if ($null -ne $Sample -and $null -ne $derived) {
        $cardCapacityBytes = [int64]$derived.CapacityBytes
        $cardUsedBytes = [int64]$derived.UsedBytes
        $cardReady = [bool](Get-BcUiProp -Object $Sample -Name 'Ready' -Default $false)
        if (-not [bool]$derived.Gap) { $cardUsageText = $usageText }
    } elseif ($null -ne $l2Obj -and [bool](Get-BcUiProp -Object $l2Obj -Name 'Ready' -Default $false)) {
        $cardCapacityBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $l2Obj -Name 'TotalBytes' -Default 0) -Default 0)
        $cardUsedBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $l2Obj -Name 'UsedBytes' -Default 0) -Default 0)
        $cardReady = $true
    }
    if ($cardCapacityBytes -le 0 -and $stateCapacity -gt 0) { $cardCapacityBytes = $stateCapacity }

    $taskTitle = '机械盘加速任务'
    if ($statusKey -eq 'unconfigured') { $taskTitle = '尚未配置加速任务' }
    elseif ($statusKey -eq 'residual') { $taskTitle = '残留驱动清理' }
    elseif (-not [string]::IsNullOrWhiteSpace($targetLetter)) { $taskTitle = $targetLetter + ': 数据盘' }

    $targetSummary = '目标磁盘：未选择磁盘'
    if (-not [string]::IsNullOrWhiteSpace($targetLetter)) {
        $targetSummary = '目标磁盘：' + $targetLetter + ':'
        if (-not [string]::IsNullOrWhiteSpace($cacheLetter)) { $targetSummary += '    缓存磁盘：' + $cacheLetter + ':' }
    }
    $cacheSummary = '缓存容量：尚未配置'
    if ($cardCapacityBytes -gt 0) {
        $cacheSummary = '缓存容量：' + (ConvertTo-BcGiBText -Bytes $cardCapacityBytes) + ' GiB'
        if ($cardReady -and $cardUsageText -ne '—') {
            $cacheSummary += '    已用：' + (ConvertTo-BcGiBText -Bytes $cardUsedBytes) + ' GiB（' + $cardUsageText + '）'
        }
    } elseif ($statusKey -eq 'stopped' -or $statusKey -eq 'running') {
        $cacheSummary = '缓存容量：—'
    }
    $cachePathText = '缓存文件：—'
    if (-not [string]::IsNullOrWhiteSpace($cacheFilePath)) { $cachePathText = '缓存文件：' + $cacheFilePath }

    $mem = Get-BcUiMemoryModel -Snapshot $Snapshot
    Set-BcUiText -Window $Window -Name 'TxtMemory' -Text ([string]$mem.MemoryText)
    Set-BcUiText -Window $Window -Name 'TxtIndexEstimate' -Text ([string]$mem.IndexText)
    Set-BcUiText -Window $Window -Name 'TxtDriverVersion' -Text ([string]$mem.DriverText)
    Set-BcUiText -Window $Window -Name 'TxtTestSigning' -Text ([string]$mem.TestSigningText)

    Set-BcUiText -Window $Window -Name 'TxtTaskTitle' -Text $taskTitle
    Set-BcUiText -Window $Window -Name 'TxtTargetSummary' -Text $targetSummary
    Set-BcUiText -Window $Window -Name 'TxtCacheSummary' -Text $cacheSummary
    Set-BcUiText -Window $Window -Name 'TxtCachePath' -Text $cachePathText

    # --- badge + tone colors ---
    $badge = Get-BcUiNamedControl -Window $Window -Name 'TxtStatusBadge'
    if ($null -ne $badge) {
        $badgeText = [string]$meta.Title
        $tone = ([string]$meta.Tone).Trim().ToLowerInvariant()
        if (-not [string]::IsNullOrEmpty($SnapshotError)) { $badgeText = '读取状态失败'; $tone = 'danger' }
        try { $badge.Text = $badgeText } catch { }
        $fgKey = 'BrushMuted'; $bgKey = 'BrushNeutralSoft'
        $fgFallback = '#64748B'; $bgFallback = '#F1F5F9'
        switch ($tone) {
            'success' { $fgKey = 'BrushSuccess'; $bgKey = 'BrushSuccessSoft'; $fgFallback = '#15803D'; $bgFallback = '#F0FDF4' }
            'danger' { $fgKey = 'BrushDanger'; $bgKey = 'BrushDangerSoft'; $fgFallback = '#B91C1C'; $bgFallback = '#FEF2F2' }
            'accent' { $fgKey = 'BrushAccent'; $bgKey = 'BrushAccentSoft'; $fgFallback = '#2563EB'; $bgFallback = '#EFF6FF' }
            'warning' { $fgKey = 'BrushWarning'; $bgKey = 'BrushWarningSoft'; $fgFallback = '#B45309'; $bgFallback = '#FFFBEB' }
        }
        try {
            $fgBrush = Get-BcUiBrushByName -Window $Window -Key $fgKey -Fallback $fgFallback
            if ($null -ne $fgBrush) { $badge.Foreground = $fgBrush }
        } catch { }
        try {
            $parent = $badge.Parent
            if ($null -ne $parent -and $parent -is [System.Windows.Controls.Border]) {
                $bgBrush = Get-BcUiBrushByName -Window $Window -Key $bgKey -Fallback $bgFallback
                if ($null -ne $bgBrush) { $parent.Background = $bgBrush }
            }
        } catch { }
    }

    # --- banners ---
    $isRebootPending = $false
    try { $isRebootPending = [bool]$meta.IsRebootPending } catch { }
    if ($statusKey -eq 'pending_reboot' -or $statusKey -eq 'stopped_pending_reboot') { $isRebootPending = $true }
    $metaBusy = $false
    try { $metaBusy = [bool]$meta.IsBusy } catch { }
    $driverBannerSuppressed = $isRebootPending -or ($null -ne $script:ActiveJob) -or $metaBusy -or ($statusKey -eq 'installing') -or ($statusKey -eq 'initializing')
    $showOldDriver = [bool]$driverCompat.UpdateAvailable -and (-not $driverBannerSuppressed) -and ($statusKey -ne 'unconfigured') -and ($statusKey -ne 'residual')
    $resizeInterrupted = [bool](Get-BcUiProp -Object $Snapshot -Name 'ResizeJournalInterrupted' -Default $false)
    Set-BcUiVisibility -Window $Window -Name 'BannerPendingReboot' -Visible $isRebootPending
    Set-BcUiVisibility -Window $Window -Name 'BannerOldDriver' -Visible $showOldDriver
    Set-BcUiVisibility -Window $Window -Name 'BannerResizeJournal' -Visible $resizeInterrupted

    # --- task list / empty state ---
    $isEmptyState = ($statusKey -eq 'unconfigured') -or ($statusKey -eq 'residual')
    Set-BcUiVisibility -Window $Window -Name 'EmptyStatePanel' -Visible $isEmptyState
    Set-BcUiVisibility -Window $Window -Name 'TaskListPanel' -Visible $true
    Set-BcUiVisibility -Window $Window -Name 'TaskItems' -Visible (-not $isEmptyState)
    $list = Get-BcUiNamedControl -Window $Window -Name 'TaskItems'
    if ($null -ne $list) {
        try {
            if ($null -eq $list.ItemTemplate) { $list.ItemTemplate = Get-BcUiTaskItemTemplate }
            $cardColl = New-Object 'System.Collections.ObjectModel.ObservableCollection[object]'
            if (-not $isEmptyState) {
                $cardHit = '命中率 —'
                if ($hitRateText -ne '—') { $cardHit = '命中率 ' + $hitRateText }
                $cardCache = '缓存容量 —'
                if ($cardCapacityBytes -gt 0) {
                    $cardCache = '缓存容量 ' + (ConvertTo-BcGiBText -Bytes $cardCapacityBytes) + ' GiB'
                    if ($cardReady -and $cardUsageText -ne '—') { $cardCache += '（已用 ' + $cardUsageText + '）' }
                }
                $vm = [pscustomobject]@{
                    Title = $taskTitle
                    StatusText = [string]$meta.Title
                    Tone = [string]$meta.Tone
                    CacheSummary = $cardCache
                    HitRateText = $cardHit
                }
                [void]$cardColl.Add($vm)
            }
            $list.ItemsSource = $cardColl
            if ($cardColl.Count -gt 0) { try { $list.SelectedIndex = 0 } catch { } }
        } catch { }
    }

    # --- busy panel + button matrix ---
    $hasJob = $null -ne $script:ActiveJob
    $isBusyMeta = $false
    try { $isBusyMeta = [bool]$meta.IsBusy } catch { }
    $isBusyStatus = $isBusyMeta -or ($statusKey -eq 'installing') -or ($statusKey -eq 'initializing')
    $busy = $isBusyStatus -or $hasJob
    if ($busy) {
        $step = ''
        $logText = ''
        if ($hasJob) {
            $aj = $script:ActiveJob
            $step = [string](Get-BcUiProp -Object $aj -Name 'Title' -Default '')
            if ([string]::IsNullOrWhiteSpace($step)) { $step = Get-BcUiJobTitle -Kind ([string](Get-BcUiProp -Object $aj -Name 'Kind' -Default '')) }
            $logText = [string](Get-BcUiProp -Object $aj -Name 'TailText' -Default '')
            if ([string]::IsNullOrWhiteSpace($logText)) { $logText = '正在启动后台任务…' }
        } else {
            $step = [string](Get-BcUiProp -Object $Snapshot -Name 'BusyTitle' -Default '')
            if ([string]::IsNullOrWhiteSpace($step)) { $step = [string]$meta.Title }
            $logText = [string](Get-BcUiProp -Object $Snapshot -Name 'BusyLog' -Default '')
            if ([string]::IsNullOrWhiteSpace($logText)) { $logText = '请稍候，操作在独立后台进程中执行，界面不会冻结。' }
        }
        Set-BcUiText -Window $Window -Name 'TxtJobStep' -Text $step
        Set-BcUiText -Window $Window -Name 'TxtJobLog' -Text $logText
    }
    Set-BcUiVisibility -Window $Window -Name 'BusyPanel' -Visible $busy

    $btnSpecs = @(
        @{ Name = 'BtnNewTask'; Action = 'New'; Base = '打开向导，选择目标磁盘、缓存盘与缓存容量'; Write = $true },
        @{ Name = 'BtnEditCapacity'; Action = 'EditCapacity'; Base = '修改所选任务的缓存容量'; Write = $true },
        @{ Name = 'BtnDeleteTask'; Action = 'Delete'; Base = '删除所选任务（不直接删除磁盘数据）'; Write = $true },
        @{ Name = 'BtnStartResume'; Action = 'StartResume'; Base = '启动或继续所选任务的整盘缓存加速'; Write = $true },
        @{ Name = 'BtnStop'; Action = 'Stop'; Base = '停止所选任务的缓存加速'; Write = $true },
        @{ Name = 'BtnClearCache'; Action = 'ClearCache'; Base = '清空所选任务的 L2 缓存内容（不删除目标磁盘数据）'; Write = $true },
        @{ Name = 'BtnResetStats'; Action = 'ResetStats'; Base = '清空当前任务的命中率与吞吐量采样统计'; Write = $true },
        @{ Name = 'BtnRefresh'; Action = 'Refresh'; Base = '立即刷新任务列表、运行状态和性能统计'; Write = $false },
        @{ Name = 'BtnOptions'; Action = 'Options'; Base = '打开选项，设置默认容量、监控采样和日志目录'; Write = $false },
        @{ Name = 'BtnLogs'; Action = 'Logs'; Base = '打开当前任务的日志目录'; Write = $false },
        @{ Name = 'BtnAbout'; Action = 'About'; Base = '查看版本、驱动版本和产品说明'; Write = $false },
        @{ Name = 'BtnRebootNow'; Action = 'RebootNow'; Base = '立即重启电脑，使驱动或容器变更生效'; Write = $true },
        @{ Name = 'BtnRebootLater'; Action = 'RebootLater'; Base = '暂时关闭重启提示，稍后手动重启电脑'; Write = $true }
    )
    $startAction = 'StartResume'
    $startContent = '开始加速'
    if ([bool]$allowed['RetryInstall']) { $startAction = 'RetryInstall'; $startContent = '重试安装' }
    elseif ([bool]$allowed['RetryStart']) { $startAction = 'RetryStart'; $startContent = '重试启动缓存' }
    elseif ([bool]$allowed['StartResume']) { $startAction = 'StartResume'; $startContent = '启动/恢复加速' }
    $deleteAction = 'Delete'
    if (-not [bool]$allowed['Delete'] -and [bool]$allowed['Cleanup']) { $deleteAction = 'Cleanup' }
    $deleteContent = '删除任务'
    if ($deleteAction -eq 'Cleanup') { $deleteContent = '清理并卸载' }

    $cacheOpsTarget = Get-BcUiCacheOpsTarget -Snapshot $Snapshot
    $cacheOpsExplicitlyNotReady = Test-BcUiCacheOpsExplicitlyNotReady -Snapshot $Snapshot
    foreach ($spec in $btnSpecs) {
        $name = [string]$spec.Name
        $act = [string]$spec.Action
        $tip = [string]$spec.Base
        $content = ''
        if ($name -eq 'BtnStartResume') {
            $act = $startAction
            $content = $startContent
            if ($startAction -eq 'RetryInstall') { $tip = '按上次步骤重试安装' }
            elseif ($startAction -eq 'RetryStart') { $tip = '不格式化缓存盘，重试启动缓存' }
            elseif ($startAction -eq 'StartResume') { $tip = '启动或继续所选任务的整盘缓存加速' }
        } elseif ($name -eq 'BtnDeleteTask') {
            $act = $deleteAction
            $content = $deleteContent
            if ($deleteAction -eq 'Cleanup') { $tip = '清理残留驱动并卸载（不格式化磁盘）' }
        }
        $isEnabled = [bool]$allowed[$act]
        if ($name -eq 'BtnAbout') { $isEnabled = $true }
        if (($act -eq 'ClearCache' -or $act -eq 'ResetStats') -and $isEnabled -and (-not [bool]$cacheOpsTarget.Available) -and [bool]$cacheOpsExplicitlyNotReady) {
            $isEnabled = $false
            if (-not $busy) { $tip = Get-BcUiCacheOpsUnavailableMessage -Action $act }
        }
        if ($name -eq 'BtnEditCapacity' -and [bool]$driverCompat.CapacityBlocked) {
            $isEnabled = $false
            if (-not $busy) { $tip = [string]$driverCompat.Message }
        }
        if ([bool]$spec.Write -and $busy) { $isEnabled = $false; $tip = Get-BcUiBusyReason }
        elseif (-not $isEnabled) {
            $reason = ''
            if ($allowed.ContainsKey($act)) { $reason = [string](Get-BcActionDisabledReason -Status $statusKey -Action $act) }
            if (-not [string]::IsNullOrWhiteSpace($reason)) { $tip = $reason }
            elseif ([string]::IsNullOrWhiteSpace($tip)) { $tip = '当前状态不可用。' }
        }
        Set-BcUiButtonState -Window $Window -Name $name -Enabled $isEnabled -ToolTip $tip -Content $content
    }

    # custom buttons outside the pure status matrix
    $openFolderEnabled = -not [string]::IsNullOrWhiteSpace($cacheFilePath)
    $openFolderTip = if ($openFolderEnabled) { '在文件资源管理器中打开所选任务的缓存文件目录' } else { '尚未配置缓存文件，没有可打开的缓存目录。' }
    Set-BcUiButtonState -Window $Window -Name 'BtnOpenCacheFolder' -Enabled $openFolderEnabled -ToolTip $openFolderTip
    Set-BcUiButtonState -Window $Window -Name 'BtnOpenLogs' -Enabled $true -ToolTip '打开应用日志目录，查看运行记录与诊断信息'

    # M-1: failed/abnormal remain in the backend action matrix only for retry or
    # cleanup; driver update is not a recovery action. Disable it with a reason
    # here and reject it in Test-BcUiActionAllowed below.
    $driverStatusBlocked = ($statusKey -eq 'failed' -or $statusKey -eq 'abnormal')
    $driverEnabled = $showOldDriver -and (-not $busy) -and (-not $driverStatusBlocked)
    $driverTip = '打开驱动更新流程，安装随产品包提供的最新驱动'
    if ($busy) { $driverTip = Get-BcUiBusyReason }
    elseif ($isRebootPending -and [bool]$driverCompat.UpdateAvailable) { $driverTip = '当前有待重启生效的驱动变更，请先重启电脑后再更新驱动。' }
    elseif ($showOldDriver -and $driverStatusBlocked) {
        if ($statusKey -eq 'failed') { $driverTip = '当前处于安装失败状态：请先重试安装或清理后重新安装，不能直接更新驱动。' }
        else { $driverTip = '当前处于异常状态：请先重试启动缓存或清理后重新安装，不能直接更新驱动。' }
    }
    elseif (-not $showOldDriver) { $driverTip = '当前驱动已受支持或未检测到旧版本驱动，无需更新。' }
    elseif ([bool]$driverCompat.UpdateAvailable) { $driverTip = [string]$driverCompat.Message + ' 更新需要重启电脑，不会删除缓存文件或影响 F: 数据。' }
    Set-BcUiButtonState -Window $Window -Name 'BtnUpdateDriver' -Enabled $driverEnabled -ToolTip $driverTip

    $resizeEnabled = $resizeInterrupted -and (-not $busy)
    $resizeTip = '继续上次被中断的扩容流程，恢复缓存状态'
    if (-not $resizeInterrupted) { $resizeTip = '没有检测到被中断的扩容流程。' }
    elseif ($busy) { $resizeTip = Get-BcUiBusyReason }
    Set-BcUiButtonState -Window $Window -Name 'BtnRecoverResize' -Enabled $resizeEnabled -ToolTip $resizeTip
    if ($resizeInterrupted -and -not $busy) {
        Set-BcUiButtonState -Window $Window -Name 'BtnEditCapacity' -Enabled $false -ToolTip '上次容量调整未完成，请先恢复未完成的容量调整。'
    }
    try {
        [void](Update-BcCapacityPanel -Window $Window -Snapshot $Snapshot -Sample $Sample -State $State -StatusKey $statusKey -Busy $busy)
    } catch {
        try { Write-BcLog ("capacity panel update failed: " + $_.Exception.Message) } catch { }
    }

    # --- charts ---
    $chartWindow = [int]$State.ChartWindowSeconds
    $hitCanvas = Get-BcUiNamedControl -Window $Window -Name 'CanvasHitChart'
    if ($null -ne $hitCanvas) {
        # Windows PowerShell 5.1 cannot wrap a generic List in @(); hand the chart a plain object[].
        Update-BcHitChart -Canvas $hitCanvas -Points ($State.HitPoints.ToArray()) -WindowSeconds $chartWindow -YMax 100.0
    }
    $tpCanvas = Get-BcUiNamedControl -Window $Window -Name 'CanvasThroughputChart'
    if ($null -ne $tpCanvas) {
        Update-BcThroughputChart -Canvas $tpCanvas -ReadPoints ($State.ReadPoints.ToArray()) -WritePoints ($State.WritePoints.ToArray()) -WindowSeconds $chartWindow -YMax 0.0
    }

    # --- status bar ---
    $admin = [bool](Get-BcUiProp -Object $Snapshot -Name 'Admin' -Default $false)
    $adminText = '管理员权限：未提升'
    if ($admin) { $adminText = '管理员权限：已提升' }
    $taskSummary = '未配置'
    if (-not [string]::IsNullOrWhiteSpace($SnapshotError)) {
        $taskSummary = '读取状态失败：' + [string]$SnapshotError
    } elseif ($statusKey -eq 'unconfigured') {
        $taskSummary = '未配置'
    } elseif ($statusKey -eq 'running') {
        if (-not [string]::IsNullOrWhiteSpace($targetLetter) -and -not [string]::IsNullOrWhiteSpace($cacheLetter)) {
            $taskSummary = '运行中：' + $targetLetter + ': ← ' + $cacheLetter + ':'
        } elseif (-not [string]::IsNullOrWhiteSpace($targetLetter)) { $taskSummary = '运行中：' + $targetLetter + ':' }
        else { $taskSummary = '运行中' }
    } elseif ($statusKey -eq 'stopped') {
        if (-not [string]::IsNullOrWhiteSpace($targetLetter)) { $taskSummary = '已停止：' + $targetLetter + ':' } else { $taskSummary = '已停止' }
    } elseif ($statusKey -eq 'residual') {
        $taskSummary = '检测到残留驱动'
    } else {
        if (-not [string]::IsNullOrWhiteSpace($targetLetter)) { $taskSummary = [string]$meta.Title + '：' + $targetLetter + ':' }
        else { $taskSummary = [string]$meta.Title }
    }
    Set-BcUiText -Window $Window -Name 'TxtAdminStatus' -Text $adminText
    Set-BcUiText -Window $Window -Name 'TxtTaskSummary' -Text $taskSummary
    try { Set-BcUiText -Window $Window -Name 'TxtLastRefresh' -Text ('上次刷新：' + (Get-Date).ToString('HH:mm:ss')) } catch { $State.LastRefresh = $null }
    $State.LastRefresh = Get-Date
    $State.LastSnapshot = $Snapshot
    return $State
}

# ---------------------------------------------------------------------------
# Dialogs (programmatic WPF; owner is the main window when available).
# ---------------------------------------------------------------------------
function Show-BcMessageBox {
    param([string]$Message, [string]$Title = '机械盘加速', [string]$Buttons = 'OK', [string]$Icon = 'Information')
    $buttonEnum = [System.Windows.MessageBoxButton]$Buttons
    $iconEnum = [System.Windows.MessageBoxImage]$Icon
    $owner = $script:UiWindow
    if ($null -eq $owner) { $owner = $script:Window }
    if ($null -ne $owner -and ($owner -is [System.Windows.Window])) {
        return [System.Windows.MessageBox]::Show($owner, $Message, $Title, $buttonEnum, $iconEnum)
    }
    return [System.Windows.MessageBox]::Show($Message, $Title, $buttonEnum, $iconEnum)
}

function Show-BcUiError {
    param($ErrorObject)
    $msg = ''
    if ($ErrorObject -is [string]) { $msg = $ErrorObject }
    elseif ($null -ne $ErrorObject -and $ErrorObject.Exception) { $msg = [string]$ErrorObject.Exception.Message }
    elseif ($null -ne $ErrorObject) { $msg = [string]$ErrorObject }
    try { Write-BcLog ("UI ERROR: " + $msg) } catch { }
    if ($null -ne $ErrorObject -and $ErrorObject.ScriptStackTrace) {
        try { Write-BcLog ([string]$ErrorObject.ScriptStackTrace) } catch { }
    }
    try { [void](Show-BcMessageBox -Message $msg -Title '机械盘加速 - 错误' -Buttons 'OK' -Icon 'Warning') } catch { }
}

function Confirm-BcDialog {
    param(
        [string]$Title = '机械盘加速',
        [string]$Message = '',
        [string]$CheckText = '',
        [bool]$RequireCheck = $true,
        [bool]$ShowCheck = $true,
        [string]$OkText = '确认',
        [string]$CancelText = '取消'
    )
    $result = [pscustomobject]@{ Ok = $false; Checked = $false }
    $dialog = $null
    try {
        $needCheck = [bool]$RequireCheck
        $hasCheck = ([bool]$ShowCheck) -or (-not [string]::IsNullOrWhiteSpace($CheckText))
        $dialog = New-Object System.Windows.Window
        $dialog.Title = $Title
        $dialog.Width = 520
        $dialog.SizeToContent = [System.Windows.SizeToContent]::Height
        $dialog.WindowStartupLocation = [System.Windows.WindowStartupLocation]::CenterOwner
        $dialog.ResizeMode = [System.Windows.ResizeMode]::NoResize
        $dialog.ShowInTaskbar = $false
        $dialog.Background = [System.Windows.Media.Brushes]::White
        $dialog.FontFamily = New-Object System.Windows.Media.FontFamily('Microsoft YaHei UI')
        $owner = $script:UiWindow
        if ($null -ne $owner -and ($owner -is [System.Windows.Window])) {
            try { $dialog.Owner = $owner } catch { }
        }
        $panel = New-Object System.Windows.Controls.StackPanel
        $panel.Margin = New-Object System.Windows.Thickness(20)
        $txt = New-Object System.Windows.Controls.TextBlock
        $txt.Text = $Message
        $txt.TextWrapping = [System.Windows.TextWrapping]::Wrap
        $txt.FontSize = 14
        $txt.Margin = New-Object System.Windows.Thickness(0, 0, 0, 14)
        [void]$panel.Children.Add($txt)
        $chk = $null
        if ($hasCheck) {
            $chk = New-Object System.Windows.Controls.CheckBox
            $chk.Content = $CheckText
            $chk.IsChecked = $false
            $chk.Margin = New-Object System.Windows.Thickness(0, 0, 0, 14)
            [void]$panel.Children.Add($chk)
        }
        $btnPanel = New-Object System.Windows.Controls.StackPanel
        $btnPanel.Orientation = [System.Windows.Controls.Orientation]::Horizontal
        $btnPanel.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
        $btnOk = New-Object System.Windows.Controls.Button
        $btnOk.Content = $OkText
        $btnOk.MinWidth = 88
        $btnOk.Padding = New-Object System.Windows.Thickness(16, 7, 16, 7)
        $btnOk.Margin = New-Object System.Windows.Thickness(0, 0, 8, 0)
        $btnOk.IsDefault = $true
        if ($hasCheck) { $btnOk.IsEnabled = (-not $needCheck) } else { $btnOk.IsEnabled = $true }
        $btnCancel = New-Object System.Windows.Controls.Button
        $btnCancel.Content = $CancelText
        $btnCancel.MinWidth = 88
        $btnCancel.Padding = New-Object System.Windows.Thickness(16, 7, 16, 7)
        $btnCancel.IsCancel = $true
        [void]$btnPanel.Children.Add($btnOk)
        [void]$btnPanel.Children.Add($btnCancel)
        [void]$panel.Children.Add($btnPanel)
        $dialog.Content = $panel
        $ui = [pscustomobject]@{ Ok = $false; Dialog = $dialog; OkButton = $btnOk; Check = $chk; NeedCheck = $needCheck }
        if ($null -ne $chk) {
            $chk.Add_Checked({ $ui.OkButton.IsEnabled = $true }.GetNewClosure())
            $chk.Add_Unchecked({ $ui.OkButton.IsEnabled = (-not $ui.NeedCheck) }.GetNewClosure())
        }
        $btnOk.Add_Click({ $ui.Ok = $true; $ui.Dialog.Close() }.GetNewClosure())
        $btnCancel.Add_Click({ $ui.Ok = $false; $ui.Dialog.Close() }.GetNewClosure())
        $dialog.Add_Loaded({
            try {
                if ($ui.OkButton.IsEnabled) { [void]$ui.OkButton.Focus() } else { [void]$ui.Check.Focus() }
            } catch { }
        }.GetNewClosure())
        try { [void]$dialog.ShowDialog() } catch { try { Write-BcLog ("confirm dialog error: " + $_.Exception.Message) } catch { } }
        $result.Ok = [bool]$ui.Ok
        if ($null -ne $chk) {
            try { $result.Checked = [bool]$chk.IsChecked } catch { $result.Checked = $false }
        }
        try { $dialog.Close() } catch { }
    } catch {
        try { Write-BcLog ("confirm dialog build error: " + $_.Exception.Message) } catch { }
        try { if ($null -ne $dialog) { $dialog.Close() } } catch { }
        return [pscustomobject]@{ Ok = $false; Checked = $false }
    }
    return $result
}

function Confirm-BcTestSigningConsent {
    param([string]$ActionText)
    if (-not $script:PhysicalTestMode) { return $true }
    $sbOn = $false
    try { $sbOn = [bool](Test-BcSecureBootEnabled) } catch { $sbOn = $false }
    if ($sbOn) {
        [void](Show-BcMessageBox -Message ('检测到 Secure Boot 已开启，无法启用测试签名。' + [Environment]::NewLine + [Environment]::NewLine + '请重启电脑进入 BIOS/UEFI 设置，关闭 Secure Boot（安全启动），保存重启后再运行本工具。') -Title '需要先关闭 Secure Boot' -Buttons 'OK' -Icon 'Warning')
        return $false
    }
    $active = $false; $configured = $false
    try { $active = [bool](Test-BcTestSigningActive) } catch { }
    try { $configured = [bool](Test-BcTestSigningConfigured) } catch { }
    $stateText = '当前未开启测试签名，需要开启并重启。'
    if ($active) { $stateText = '当前已是测试签名模式。' }
    elseif ($configured) { $stateText = '测试签名已配置，但需要重启后才生效。' }
    $msg = @(
        ('继续' + $ActionText + '前，需要启用 Windows 测试签名模式并信任随包附带的测试证书：')
        ''
        '  1. bcdedit /set testsigning on（重启后生效，桌面右下角会显示“测试模式”水印）'
        '  2. 将 BlockCache Test Driver 测试证书导入本机“受信任的根证书颁发机构”和“受信任的发布者”'
        '  3. 重启电脑让测试签名和内核驱动生效'
        ''
        ('状态：' + $stateText)
        ''
        '副作用与风险：'
        '  · 测试模式下 Windows 会允许加载自签名/未正式签名的内核驱动，系统启动完整性保护降低'
        '  · 部分安全软件、反作弊程序可能拒绝在测试模式下运行'
        '  · 本工具不会自动关闭测试签名或删除证书，需要时请按 README 手工清理'
        ''
        '是否继续？'
    ) -join [Environment]::NewLine
    $r = Confirm-BcDialog -Title '启用 Windows 测试签名模式' -Message $msg -CheckText '我已知晓以上风险，同意启用测试签名模式并信任随包测试证书' -RequireCheck:$true -ShowCheck:$true
    return [bool]($r.Ok -and $r.Checked)
}

function Add-BcTestSignedPhysicalArg {
    param([string[]]$Arguments = @())
    if ($script:PhysicalTestMode) { return @($Arguments + '-AllowTestSignedPhysical') }
    return $Arguments
}

# ---------------------------------------------------------------------------
# Background job bridge (hidden PowerShell child processes, JSON result + log tail).
# ---------------------------------------------------------------------------
$script:BcUiJobMonitorScript = @'
param($JobId, $Kind, $ResultPath, $LogPath, $Process, $StartedUtc, $StopTimeoutSeconds, $LibDir, $SyncBag)
$ErrorActionPreference = 'Stop'
function Set-BcMonitorResultType {
    param($ResultObject, [string]$ResultKind)
    if ($null -eq $ResultObject) { return $null }
    $existingType = ''
    try {
        $tp = $ResultObject.PSObject.Properties['type']
        if ($null -ne $tp) { $existingType = [string]$tp.Value }
    } catch { $existingType = '' }
    if ([string]::IsNullOrWhiteSpace($existingType)) {
        try { $ResultObject | Add-Member -NotePropertyName 'type' -NotePropertyValue $ResultKind -Force -ErrorAction Stop } catch { }
    }
    return $ResultObject
}
try {
    if (-not [string]::IsNullOrWhiteSpace([string]$LibDir)) {
        $commonPath = Join-Path ([string]$LibDir) 'common.ps1'
        $appPath = Join-Path ([string]$LibDir) 'ui-app.ps1'
        if (Test-Path -LiteralPath $commonPath) { . $commonPath }
        if (Test-Path -LiteralPath $appPath) { . $appPath }
    }
    $exitSeen = $false
    $exitSeenTick = 0
    $lastTail = ''
    while ($true) {
        $res = $null
        try {
            if (-not [string]::IsNullOrWhiteSpace([string]$ResultPath) -and (Test-Path -LiteralPath ([string]$ResultPath))) {
                $text = [System.IO.File]::ReadAllText([string]$ResultPath, [System.Text.Encoding]::UTF8)
                if (-not [string]::IsNullOrWhiteSpace($text)) {
                    try { $res = $text | ConvertFrom-Json } catch { $res = $null }
                }
            }
        } catch { $res = $null }
        if ($null -ne $res) {
            $res = Set-BcMonitorResultType -ResultObject $res -ResultKind ([string]$Kind)
            $SyncBag['Result'] = $res
            $SyncBag['Done'] = $true
            break
        }
        $nowUtc = [datetime]::UtcNow
        $stopTimeout = 0
        try { $stopTimeout = [int]$StopTimeoutSeconds } catch { $stopTimeout = 0 }
        if ([string]$Kind -eq 'stop' -and $stopTimeout -gt 0) {
            $elapsed = 0.0
            try { $elapsed = ($nowUtc - [datetime]$StartedUtc).TotalSeconds } catch { $elapsed = 0.0 }
            if ($elapsed -ge $stopTimeout) {
                $fallback = $null
                try {
                    if (Get-Command -Name 'Invoke-BcUiStopFallback' -CommandType Function -ErrorAction SilentlyContinue) {
                        $jobInfo = [pscustomobject]@{
                            Id = [string]$JobId
                            Kind = [string]$Kind
                            Process = $Process
                            Started = ([datetime]$StartedUtc).ToLocalTime()
                            ResultPath = [string]$ResultPath
                            LogPath = [string]$LogPath
                        }
                        $fallback = Invoke-BcUiStopFallback -Job $jobInfo
                    }
                } catch { $fallback = $null }
                if ($null -eq $fallback) {
                    $fallback = [pscustomobject]@{ ok = $false; message = '停止超时且兜底处理失败，请查看日志。'; type = [string]$Kind }
                }
                $fallback = Set-BcMonitorResultType -ResultObject $fallback -ResultKind ([string]$Kind)
                $SyncBag['Result'] = $fallback
                $SyncBag['Done'] = $true
                break
            }
        }
        $exited = $false
        $exitCode = $null
        try {
            if ($null -ne $Process -and [bool]$Process.HasExited) {
                $exited = $true
                try { $exitCode = $Process.ExitCode } catch { $exitCode = $null }
            }
        } catch { $exited = $true }
        if ($exited) {
            if (-not $exitSeen) {
                $exitSeen = $true
                $exitSeenTick = [Environment]::TickCount
            } elseif (([Environment]::TickCount - $exitSeenTick) -ge 300) {
                $res2 = $null
                try {
                    if (-not [string]::IsNullOrWhiteSpace([string]$ResultPath) -and (Test-Path -LiteralPath ([string]$ResultPath))) {
                        $t2 = [System.IO.File]::ReadAllText([string]$ResultPath, [System.Text.Encoding]::UTF8)
                        if (-not [string]::IsNullOrWhiteSpace($t2)) { try { $res2 = $t2 | ConvertFrom-Json } catch { $res2 = $null } }
                    }
                } catch { $res2 = $null }
                if ($null -ne $res2) {
                    $res2 = Set-BcMonitorResultType -ResultObject $res2 -ResultKind ([string]$Kind)
                    $SyncBag['Result'] = $res2
                } else {
                    $SyncBag['Result'] = [pscustomobject]@{
                        ok = $false
                        message = ('后台任务意外退出（退出码 {0}）。请查看日志：{1}' -f $exitCode, [string]$LogPath)
                        type = [string]$Kind
                    }
                }
                $SyncBag['Done'] = $true
                break
            }
        } else {
            $exitSeen = $false
        }
        $tail = ''
        try {
            if (-not [string]::IsNullOrWhiteSpace([string]$LogPath) -and (Test-Path -LiteralPath ([string]$LogPath))) {
                $all = @([System.IO.File]::ReadAllLines([string]$LogPath, [System.Text.Encoding]::UTF8))
                if ($all.Count -gt 0) {
                    $from = [Math]::Max(0, $all.Count - 6)
                    $tail = ($all[$from..($all.Count - 1)] -join "`n").Trim()
                }
            }
        } catch { $tail = '' }
        if (-not [string]::IsNullOrWhiteSpace($tail) -and $tail -ne $lastTail) {
            $SyncBag['Tail'] = $tail
            $lastTail = $tail
        }
        [System.Threading.Thread]::Sleep(150)
    }
} catch {
    try { $SyncBag['Error'] = [string]$_.Exception.Message } catch { }
    try {
        if (-not [bool]$SyncBag['Done']) {
            $SyncBag['Result'] = [pscustomobject]@{ ok = $false; message = ('后台任务状态监控失败：' + [string]$_.Exception.Message); type = [string]$Kind }
            $SyncBag['Done'] = $true
        }
    } catch { }
}
'@

function Start-BcJobMonitorAsync {
    param($Job)
    if ($null -eq $Job) { return $null }
    $existingTask = Get-BcUiProp -Object $Job -Name 'AsyncTask' -Default $null
    if ($null -ne $existingTask) { return $existingTask }
    $sync = [hashtable]::Synchronized(@{ Done = $false; Result = $null; Tail = ''; Error = '' })
    $ps = [System.Management.Automation.PowerShell]::Create()
    $startedUtc = [datetime]::UtcNow
    try {
        $st = Get-BcUiProp -Object $Job -Name 'Started' -Default $null
        if ($null -ne $st) { $startedUtc = ([datetime]$st).ToUniversalTime() }
    } catch { }
    $task = [pscustomobject]@{
        PowerShell = $ps
        Handle = $null
        Sync = $sync
        JobId = [string](Get-BcUiProp -Object $Job -Name 'Id' -Default '')
        Started = [datetime]::UtcNow
        Completed = $false
    }
    try {
        [void]$ps.AddScript($script:BcUiJobMonitorScript)
        [void]$ps.AddArgument([string](Get-BcUiProp -Object $Job -Name 'Id' -Default ''))
        [void]$ps.AddArgument([string](Get-BcUiProp -Object $Job -Name 'Kind' -Default ''))
        [void]$ps.AddArgument([string](Get-BcUiProp -Object $Job -Name 'ResultPath' -Default ''))
        [void]$ps.AddArgument([string](Get-BcUiProp -Object $Job -Name 'LogPath' -Default ''))
        [void]$ps.AddArgument((Get-BcUiProp -Object $Job -Name 'Process' -Default $null))
        [void]$ps.AddArgument($startedUtc)
        [void]$ps.AddArgument([int]10)
        [void]$ps.AddArgument([string]$script:BcUiAppLibDir)
        [void]$ps.AddArgument($sync)
        $task.Handle = $ps.BeginInvoke()
    } catch {
        $msg = '启动后台任务监控失败：' + $_.Exception.Message
        $sync['Error'] = $msg
        $sync['Result'] = [pscustomobject]@{ ok = $false; message = $msg; type = [string](Get-BcUiProp -Object $Job -Name 'Kind' -Default '') }
        $sync['Done'] = $true
        $task.Completed = $true
        try { $ps.Dispose() } catch { }
        $task.PowerShell = $null
    }
    try { $Job | Add-Member -NotePropertyName 'AsyncState' -NotePropertyValue $sync -Force -ErrorAction Stop } catch { }
    try { $Job | Add-Member -NotePropertyName 'AsyncTask' -NotePropertyValue $task -Force -ErrorAction Stop } catch { }
    return $task
}

function Start-BcUiJob {
    param([string]$Kind, [string]$ScriptName, [string[]]$Arguments = @())
    if ($null -ne $script:ActiveJob) { return $null }
    try {
        $defaultJobId = [guid]::NewGuid().ToString('N')
        $launchPlan = Get-BcUiJobLaunchPlan -Arguments $Arguments -DefaultJobId $defaultJobId
        $jobId = [string]$launchPlan.JobId
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $appRoot = Get-BcUiAppRoot
        $scriptPath = Join-Path $appRoot $ScriptName
        $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $scriptPath + '"'
        foreach ($a in @($launchPlan.Arguments)) { $argLine += ' ' + $a }
        $argLine += ' -JobId "' + $jobId + '"'
        Write-BcLog ("launch job kind=$Kind script=$ScriptName id=$jobId args=$argLine")
        $proc = Start-Process -FilePath $psExe -ArgumentList $argLine -WindowStyle Hidden -PassThru -ErrorAction Stop
        $normalizedArguments = [string[]]@($launchPlan.Arguments)
        $operation = $Kind
        if ($Kind -eq 'resize') {
            foreach ($launchArg in $normalizedArguments) {
                if (([string]$launchArg).Trim() -ieq '-Recover') { $operation = 'recover'; break }
            }
        }
        $job = [pscustomobject]@{
            Id = $jobId
            Kind = $Kind
            Type = $Kind
            Operation = $operation
            Arguments = $normalizedArguments
            Process = $proc
            Script = $ScriptName
            Started = (Get-Date)
            ResultPath = (Get-BcJobResultPath -JobId $jobId)
            LogPath = (Get-BcJobLogPath -JobId $jobId)
            Title = (Get-BcUiJobTitle -Kind $Kind)
            TailText = '正在启动后台任务…'
        }
        $script:ActiveJob = $job
        $null = Start-BcJobMonitorAsync -Job $job
        $null = Update-BcJobUi -Job $job
        return $job
    } catch {
        try { Write-BcLog ("launch job failed: " + $_.Exception.Message) } catch { }
        Show-BcUiError -ErrorObject $_
        return $null
    }
}

function Update-BcJobUi {
    param($Job = $null)
    if ($null -eq $Job) { $Job = $script:ActiveJob }
    if ($null -eq $Job) { return '' }
    $title = [string](Get-BcUiProp -Object $Job -Name 'Title' -Default '')
    if ([string]::IsNullOrWhiteSpace($title)) { $title = Get-BcUiJobTitle -Kind ([string]$Job.Kind) }
    try { $Job.Title = $title } catch { }
    $tail = ''
    $syncState = Get-BcUiProp -Object $Job -Name 'AsyncState' -Default $null
    if ($null -ne $syncState) {
        try { $tail = [string]$syncState['Tail'] } catch { $tail = '' }
    }
    if (-not [string]::IsNullOrWhiteSpace($tail)) {
        try { $Job.TailText = $tail.Trim() } catch { }
    } else {
        $existing = [string](Get-BcUiProp -Object $Job -Name 'TailText' -Default '')
        if ([string]::IsNullOrWhiteSpace($existing)) { try { $Job.TailText = '正在启动后台任务…' } catch { } }
    }
    $win = $script:UiWindow
    if ($null -ne $win) {
        Set-BcUiVisibility -Window $win -Name 'BusyPanel' -Visible $true
        Set-BcUiText -Window $win -Name 'TxtJobStep' -Text $title
        Set-BcUiText -Window $win -Name 'TxtJobLog' -Text ([string]$Job.TailText)
    }
    return $title
}

function Complete-BcUiJobMonitorCleanup {
    param($Job)
    $monitorTask = Get-BcUiProp -Object $Job -Name 'AsyncTask' -Default $null
    if ($null -ne $monitorTask) {
        try {
            if ($null -ne $monitorTask.Handle -and [bool]$monitorTask.Handle.IsCompleted) {
                if ($null -ne $monitorTask.PowerShell) {
                    try { $null = $monitorTask.PowerShell.EndInvoke($monitorTask.Handle) } catch { }
                    try { $monitorTask.PowerShell.Dispose() } catch { }
                }
                $monitorTask.PowerShell = $null
                $monitorTask.Completed = $true
            } elseif ($null -ne $monitorTask.PowerShell) {
                # Worker published Done just before its runspace fully finished; never block the UI thread.
                Add-BcUiRetiredMonitorTask -Task $monitorTask
            }
        } catch { }
    }
}

function Complete-BcUiJob {
    param($Job, $Result, [switch]$NoMessageBox)
    if ($null -eq $Job) { $Job = $script:ActiveJob }
    $script:ActiveJob = $null
    if ($null -eq $Job) { return }
    # Unfinished monitor tasks are retired non-blockingly via Add-BcUiRetiredMonitorTask inside Complete-BcUiJobMonitorCleanup.
    try { Complete-BcUiJobMonitorCleanup -Job $Job } catch { }
    try { Invoke-BcUiRetiredTaskCleanup } catch { }
    $ok = [bool](Get-BcUiProp -Object $Result -Name 'ok' -Default $false)
    $msg = [string](Get-BcUiProp -Object $Result -Name 'message' -Default '')
    if ([string]::IsNullOrWhiteSpace($msg)) {
        if ($ok) { $msg = '操作完成。' } else { $msg = '操作失败，请查看日志。' }
    }
    $resultType = [string](Get-BcUiProp -Object $Result -Name 'type' -Default '')
    if ([string]::IsNullOrWhiteSpace($resultType)) { $resultType = [string]$Job.Kind }
    if ($null -ne $Result) {
        try {
            if ([string]::IsNullOrWhiteSpace([string](Get-BcUiProp -Object $Result -Name 'type' -Default ''))) {
                # Legacy result file lacks "type": infer for display in memory only; never write the file from the UI thread.
                $Result | Add-Member -NotePropertyName 'type' -NotePropertyValue $resultType -Force -ErrorAction Stop
            }
        } catch { }
    }
    try { Write-BcLog ("job completed id=$($Job.Id) kind=$($Job.Kind) type=$resultType ok=$ok msg=$msg") } catch { }
    $keepT5Charts = $false
    $suppressSampleAfterReset = $false
    $logPath = [string](Get-BcUiProp -Object $Job -Name 'LogPath' -Default '')
    $jobKind = [string](Get-BcUiProp -Object $Job -Name 'Kind' -Default '')
    if ([string]::IsNullOrWhiteSpace($jobKind)) { $jobKind = $resultType }
    $isResizeJob = ($jobKind -eq 'resize') -or ($resultType -eq 'resize')
    $isReconfigJob = ($jobKind -eq 'reconfigure') -or ($resultType -eq 'reconfigure')
    $isRecoverJob = $false
    if ($isResizeJob) {
        $jobOperation = [string](Get-BcUiProp -Object $Job -Name 'Operation' -Default '')
        if (-not [string]::IsNullOrWhiteSpace($jobOperation)) {
            $isRecoverJob = ($jobOperation.Trim() -ieq 'recover')
        } elseif ($jobKind -ieq 'recover' -or $resultType -ieq 'recover') {
            $isRecoverJob = $true
        }
    }
    $displayMessage = $msg
    if ($isResizeJob -or $isReconfigJob) {
        $completionKind = 'resize'
        if ($isReconfigJob) { $completionKind = 'reconfigure' }
        $capBytes = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Result -Name 'capacity' -Default 0) -Default 0)
        $blkCount = [int64](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Result -Name 'blocks' -Default 0) -Default 0)
        $rebootReq = [bool](Get-BcUiProp -Object $Result -Name 'rebootRequired' -Default $false)
        $rawMsg = [string](Get-BcUiProp -Object $Result -Name 'message' -Default '')
        $rawText = $rawMsg.Trim()
        $targetDrive = 'F'
        $stateForMsg = $script:UiState
        if ($null -ne $stateForMsg) {
            $snapForMsg = $stateForMsg.LastSnapshot
            $stateObjForMsg = Get-BcUiProp -Object $snapForMsg -Name 'State' -Default $null
            if ($null -ne $stateObjForMsg) {
                $letterForMsg = ([string](Get-BcUiProp -Object $stateObjForMsg -Name 'targetDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
                if (-not [string]::IsNullOrWhiteSpace($letterForMsg)) { $targetDrive = $letterForMsg }
            }
        }
        $logSuffix = ''
        if (-not [string]::IsNullOrWhiteSpace($logPath)) { $logSuffix = ' 日志：' + $logPath }
        if ($isReconfigJob) {
            if ($ok) {
                $displayMessage = '缓存已重新配置完成，重启电脑后生效。请保存工作后重启。'
                $snapC = $null
                if ($null -ne $script:UiState) { $snapC = $script:UiState.LastSnapshot }
                if ($null -ne $snapC) {
                    try { $snapC | Add-Member -NotePropertyName 'Key' -NotePropertyValue 'pending_reboot' -Force -ErrorAction Stop } catch { try { $snapC.Key = 'pending_reboot' } catch { } }
                    $stateC = Get-BcUiProp -Object $snapC -Name 'State' -Default $null
                    if ($null -ne $stateC) { try { $stateC.status = 'pending_reboot' } catch { } }
                }
            } else {
                if ([string]::IsNullOrWhiteSpace($rawText)) { $rawText = '重新配置缓存失败，原配置未被修改' }
                $displayMessage = '重新配置缓存失败：' + $rawText + '。' + $logSuffix
            }
        } elseif ($isRecoverJob) {
            if ($ok) {
                $displayMessage = '上次未完成的容量调整已恢复，缓存正在重新预热；' + $targetDrive + ': 数据不受影响'
            } else {
                if ([string]::IsNullOrWhiteSpace($rawText)) { $rawText = '恢复未完成的容量调整失败，请查看日志确认缓存状态' }
                $displayMessage = '恢复容量调整失败：' + $rawText + '。' + $logSuffix
            }
        } else {
            if ($ok) {
                $displayMessage = '缓存已按新容量重建，正在重新预热；' + $targetDrive + ': 数据不受影响'
            } else {
                if ([string]::IsNullOrWhiteSpace($rawText)) { $rawText = '调整缓存容量失败，已回滚到原容量' }
                $displayMessage = '调整缓存容量失败：' + $rawText + '。' + $logSuffix
            }
        }
        $script:BcUiLastCompletion = [pscustomobject]@{
            Ok = [bool]$ok
            Kind = [string]$completionKind
            Recover = [bool]$isRecoverJob
            RebootRequired = [bool]$rebootReq
            Capacity = [int64]$capBytes
            Blocks = [int64]$blkCount
            Message = [string]$displayMessage
            LogPath = [string]$logPath
            JobId = [string](Get-BcUiProp -Object $Job -Name 'Id' -Default '')
        }
        Reset-BcCapacityEditState
        if ($ok) {
            Clear-BcUiChartBaseline -State $script:UiState
        } else {
            $keepT5Charts = $true
        }
        $msg = $displayMessage
    }
    $isUpdateDriverJob = ($jobKind -eq 'update_driver') -or ($resultType -eq 'update_driver')
    if ($isUpdateDriverJob) {
        $rawUpdateMsg = ([string](Get-BcUiProp -Object $Result -Name 'message' -Default '')).Trim()
        $updateRebootReq = [bool](Get-BcUiProp -Object $Result -Name 'rebootRequired' -Default $false)
        $updateLogSuffix = ''
        if (-not [string]::IsNullOrWhiteSpace($logPath)) { $updateLogSuffix = ' 日志：' + $logPath }
        # I-3: rebootRequired is independent of ok. A failed update whose driver
        # rollback did not finish still requires a reboot; keep the pending flag,
        # banner and reboot actions alive. Never reboot automatically.
        Set-BcUiPendingDriverUpdate -State $script:UiState -Pending ([bool]$updateRebootReq)
        if ($ok) {
            if ($updateRebootReq) {
                $displayMessage = '驱动更新完成，需要重启电脑后生效。请保存工作，然后选择立即重启或稍后处理。'
            } elseif (-not [string]::IsNullOrWhiteSpace($rawUpdateMsg)) {
                $displayMessage = $rawUpdateMsg
            } else {
                $displayMessage = '驱动更新已完成，无需重启。'
            }
        } else {
            if ([string]::IsNullOrWhiteSpace($rawUpdateMsg)) { $rawUpdateMsg = '请查看日志确认驱动与缓存状态' }
            $displayMessage = '更新驱动失败：' + $rawUpdateMsg
            if ($updateRebootReq) {
                if ($displayMessage -notlike '*驱动回滚未完成*') {
                    $trimmed = ($displayMessage -replace '[。\s]+$', '')
                    $displayMessage = $trimmed + '。驱动回滚未完成，必须重启电脑以恢复稳定状态：请先保存工作，然后选择“立即重启”，或稍后手动重启；若重启后仍无法恢复，请使用“清理并卸载”后重新安装；重启前请不要继续调整容量、清空缓存或再次更新驱动。'
                }
            }
            if ($displayMessage -notlike '*日志：*') { $displayMessage = $displayMessage + $updateLogSuffix }
        }
        $script:BcUiLastCompletion = [pscustomobject]@{
            Ok = [bool]$ok
            Kind = 'update_driver'
            Recover = $false
            RebootRequired = [bool]$updateRebootReq
            Capacity = [int64]0
            Blocks = [int64]0
            Message = [string]$displayMessage
            LogPath = [string]$logPath
            JobId = [string](Get-BcUiProp -Object $Job -Name 'Id' -Default '')
        }
        $msg = $displayMessage
    }
    $isCacheOpsJob = ($jobKind -eq 'clear_cache') -or ($jobKind -eq 'reset_stats') -or ($resultType -eq 'clear_cache') -or ($resultType -eq 'reset_stats') -or ($resultType -eq 'cache-ops')
    if ($isCacheOpsJob) {
        $rawCacheAction = [string](Get-BcUiProp -Object $Result -Name 'action' -Default '')
        $cacheKind = ''
        if ($jobKind -eq 'reset_stats' -or $resultType -eq 'reset_stats' -or $rawCacheAction -ieq 'ResetStats') {
            $cacheKind = 'reset_stats'
        } elseif ($jobKind -eq 'clear_cache' -or $resultType -eq 'clear_cache' -or $rawCacheAction -ieq 'Invalidate') {
            $cacheKind = 'clear_cache'
        }
        if ($cacheKind) {
            $rawCacheMsg = ([string](Get-BcUiProp -Object $Result -Name 'message' -Default '')).Trim()
            $cacheLogSuffix = ''
            if (-not [string]::IsNullOrWhiteSpace($logPath)) { $cacheLogSuffix = ' 日志：' + $logPath }
            if ($ok) {
                if ($cacheKind -eq 'reset_stats') {
                    $displayMessage = '性能统计已重置；命中率与吞吐量曲线将重新开始采样。'
                    Clear-BcUiChartBaseline -State $script:UiState
                    $suppressSampleAfterReset = $true
                } else {
                    $displayMessage = '缓存内容已清空，正在重新预热；命中率会下降并随着新访问逐步回升，F: 数据不受影响。'
                    $keepT5Charts = $true
                }
            } else {
                if ([string]::IsNullOrWhiteSpace($rawCacheMsg)) { $rawCacheMsg = '请查看日志确认缓存状态' }
                # M-2: cache-ops.ps1 already prefixes its failure message; add the
                # Chinese prefix only when the backend text does not carry it.
                $cachePrefix = if ($cacheKind -eq 'reset_stats') { '重置统计失败：' } else { '清空缓存失败：' }
                if ($rawCacheMsg.StartsWith($cachePrefix, [System.StringComparison]::Ordinal)) {
                    $displayMessage = $rawCacheMsg
                } else {
                    $displayMessage = $cachePrefix + $rawCacheMsg
                }
                if ($displayMessage -notlike '*日志：*') { $displayMessage = $displayMessage + $cacheLogSuffix }
                $keepT5Charts = $true
            }
            $script:BcUiLastCompletion = [pscustomobject]@{
                Ok = [bool]$ok
                Kind = [string]$cacheKind
                Recover = $false
                RebootRequired = $false
                Capacity = [int64]0
                Blocks = [int64]0
                Message = [string]$displayMessage
                LogPath = [string]$logPath
                JobId = [string](Get-BcUiProp -Object $Job -Name 'Id' -Default '')
            }
            $msg = $displayMessage
        }
    }
    if (-not $NoMessageBox) {
        try {
            if ($ok) { [void](Show-BcMessageBox -Message $msg -Title '机械盘加速' -Buttons 'OK' -Icon 'Information') }
            else {
                $boxMessage = $msg
                if ($boxMessage -notlike '*日志：*') { $boxMessage = $boxMessage + [Environment]::NewLine + '日志：' + [string]$Job.LogPath }
                [void](Show-BcMessageBox -Message $boxMessage -Title '机械盘加速 - 操作失败' -Buttons 'OK' -Icon 'Warning')
            }
        } catch { }
    }
    Request-BcUiRefresh
    $state = $script:UiState
    if ($null -ne $state) {
        $state.CloseAfterJob = $false
        try {
            $win = $script:UiWindow
            if ($null -ne $win) {
                $snap = $state.LastSnapshot
                $prev = $state.LastProcessedSample
                $sample = $null
                if ($null -ne $state.Monitor -and $null -ne $state.Monitor.Sync) {
                    try { $sample = Get-BcSampleFromMonitor -Sync $state.Monitor.Sync } catch { }
                }
                if ($keepT5Charts) { $sample = $state.LastProcessedSample }
                if ($suppressSampleAfterReset) { $sample = $null }
                Update-BcMainUi -Window $win -Snapshot $snap -Sample $sample -Prev $prev -State $state
            }
        } catch {
            try { Write-BcLog ("refresh after job failed: " + $_.Exception.Message) } catch { }
        }
    }
}

function Add-BcUiRetiredMonitorTask {
    param($Task)
    if ($null -eq $Task) { return }
    if ($null -eq $script:BcUiRetiredMonitorTasks) { $script:BcUiRetiredMonitorTasks = New-Object System.Collections.ArrayList }
    foreach ($existing in $script:BcUiRetiredMonitorTasks) {
        if ([object]::ReferenceEquals($existing, $Task)) { return }
    }
    [void]$script:BcUiRetiredMonitorTasks.Add($Task)
}

function Invoke-BcUiRetiredTaskCleanup {
    $list = $script:BcUiRetiredMonitorTasks
    if ($null -eq $list -or $list.Count -eq 0) { return }
    for ($i = $list.Count - 1; $i -ge 0; $i--) {
        $task = $list[$i]
        $ready = $false
        try {
            if ($null -eq $task) { $ready = $true }
            elseif ($null -eq $task.PowerShell) { $ready = $true }
            elseif ($null -eq $task.Handle) { $ready = $true }
            elseif ([bool]$task.Handle.IsCompleted) { $ready = $true }
        } catch { $ready = $true }
        if (-not $ready) { continue }
        try {
            if ($null -ne $task -and $null -ne $task.PowerShell -and $null -ne $task.Handle) {
                try { $null = $task.PowerShell.EndInvoke($task.Handle) } catch { }
                try { $task.PowerShell.Dispose() } catch { }
            }
        } catch { }
        try { if ($null -ne $task) { $task.PowerShell = $null; $task.Completed = $true } } catch { }
        try { $list.RemoveAt($i) } catch { }
    }
}

function Invoke-BcUiStopFallback {
    param($Job)
    try {
        $state = Get-BcState
        if (Test-BcServiceExists) {
            Write-BcStoppedParameters
            if ($null -ne $state) {
                $state.status = 'stopped_pending_reboot'
                $state.lastError = 'CLOSE_L2 超时，重启后释放缓存文件'
                $state.jobId = $Job.Id
                Set-BcState $state
            }
        }
        try { if (-not $Job.Process.HasExited) { $Job.Process.Kill() } } catch { }
        try { Write-BcLog 'UI stop fallback wrote disabled parameters after 10s timeout' } catch { }
        return [pscustomobject]@{
            ok = $true; rebootRequired = $true; closeOk = $false; closeTimedOut = $true
            message = '停止操作超过 10 秒，已写入禁用配置并请求重启。缓存文件可能仍被占用，请在重启后处理。'
        }
    } catch {
        try { Write-BcLog ("UI stop fallback failed: " + $_.Exception.Message) } catch { }
        return [pscustomobject]@{ ok = $false; message = ('停止超时且写入禁用配置失败：' + $_.Exception.Message) }
    }
}

function Update-BcJobProgress {
    $job = $script:ActiveJob
    if ($null -eq $job) { return }
    $ownedId = [string]$script:BcUiWizardOwnedJobId
    $jobId = [string](Get-BcUiProp -Object $job -Name 'Id' -Default '')
    if (-not [string]::IsNullOrWhiteSpace($ownedId) -and $jobId -eq $ownedId) { return }
    $sync = Get-BcUiProp -Object $job -Name 'AsyncState' -Default $null
    if ($null -eq $sync) {
        # The monitor runs in its own runspace; the UI thread never touches job files or processes.
        [void](Start-BcJobMonitorAsync -Job $job)
        return
    }
    $done = $false
    try { $done = [bool]$sync['Done'] } catch { $done = $false }
    if ($done) {
        $res = $null
        try { $res = $sync['Result'] } catch { $res = $null }
        if ($null -eq $res) {
            $errText = ''
            try { $errText = [string]$sync['Error'] } catch { $errText = '' }
            $res = [pscustomobject]@{ ok = $false; message = ('后台任务状态监控失败：' + $errText); type = [string]$job.Kind }
        }
        Complete-BcUiJob -Job $job -Result $res
        return
    }
    $tail = ''
    try { $tail = [string]$sync['Tail'] } catch { $tail = '' }
    if (-not [string]::IsNullOrWhiteSpace($tail)) { try { $job.TailText = $tail.Trim() } catch { } }
    $monitorTask = Get-BcUiProp -Object $job -Name 'AsyncTask' -Default $null
    if ($null -ne $monitorTask) {
        $workerEnded = $false
        try { $workerEnded = ($null -ne $monitorTask.Handle) -and [bool]$monitorTask.Handle.IsCompleted } catch { $workerEnded = $false }
        if ($workerEnded) {
            $stillDone = $false
            try { $stillDone = [bool]$sync['Done'] } catch { $stillDone = $false }
            if (-not $stillDone) {
                $msg = '后台任务状态监控意外结束，请刷新状态并查看日志：' + [string]$job.LogPath
                Complete-BcUiJob -Job $job -Result ([pscustomobject]@{ ok = $false; message = $msg; type = [string]$job.Kind })
                return
            }
        }
    }
    [void](Update-BcJobUi -Job $job)
}

function Request-BcUiRefresh {
    try { Write-BcLog 'ui refresh requested' } catch { }
    $state = $script:UiState
    if ($null -eq $state) { return }
    $mon = $state.Monitor
    if ($null -eq $mon) { return }
    try {
        $sync = $mon.Sync
        if ($null -ne $sync) { $sync['RefreshRequested'] = $true }
    } catch {
        try { Write-BcLog ("ui refresh request failed: " + $_.Exception.Message) } catch { }
    }
}

# ---------------------------------------------------------------------------
# User-initiated flows reused by the action router (all guarded by confirmations).
# ---------------------------------------------------------------------------
function Invoke-BcUiStop {
    if ($null -ne $script:ActiveJob) { return }
    $ans = Show-BcMessageBox -Message '停止加速会关闭缓存并写入禁用配置，需要重启后完全生效。继续？' -Title '停止加速' -Buttons 'YesNo' -Icon 'Question'
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    [void](Start-BcUiJob -Kind 'stop' -ScriptName 'stop.ps1' -Arguments @())
}

function Invoke-BcUiResume {
    if ($null -ne $script:ActiveJob) { return }
    $ans = Show-BcMessageBox -Message '将沿用上次配置恢复加速（不格式化、不重建缓存文件），重启后生效。继续？' -Title '恢复加速' -Buttons 'YesNo' -Icon 'Question'
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    if (-not (Confirm-BcTestSigningConsent -ActionText '恢复加速')) { return }
    [void](Start-BcUiJob -Kind 'resume' -ScriptName 'install.ps1' -Arguments (Add-BcTestSignedPhysicalArg -Arguments @('-Resume')))
}

function Invoke-BcUiRetryStart {
    if ($null -ne $script:ActiveJob) { return }
    $ans = Show-BcMessageBox -Message '将不格式化缓存盘，尝试重建缺失或长度异常的缓存文件并立即启动缓存。继续？' -Title '重试启动缓存' -Buttons 'YesNo' -Icon 'Question'
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    if (-not (Confirm-BcTestSigningConsent -ActionText '重试启动缓存')) { return }
    [void](Start-BcUiJob -Kind 'repair' -ScriptName 'install.ps1' -Arguments (Add-BcTestSignedPhysicalArg -Arguments @('-Repair')))
}

function Invoke-BcUiRetryInstall {
    if ($null -ne $script:ActiveJob) { return }
    $state = Get-BcState
    $cacheDiskNumber = -1
    $targetLetter = ''
    if ($null -ne $state) {
        $cacheDiskNumber = [int](ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $state -Name 'cacheDiskNumber' -Default -1) -Default -1)
        $targetLetter = ([string](Get-BcUiProp -Object $state -Name 'targetDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
    }
    if ($null -eq $state -or $cacheDiskNumber -lt 0 -or [string]::IsNullOrWhiteSpace($targetLetter)) { throw '找不到可用于重试的安装配置' }
    $ans = Show-BcMessageBox -Message ('将按上次步骤继续安装（缓存盘 ' + [string]$cacheDiskNumber + '，目标盘 ' + $targetLetter + ':）。已格式化的缓存盘不会重复清空。继续？') -Title '重试安装' -Buttons 'YesNo' -Icon 'Question'
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    if (-not (Confirm-BcTestSigningConsent -ActionText '重试安装')) { return }
    [void](Start-BcUiJob -Kind 'retry_install' -ScriptName 'install.ps1' -Arguments (Add-BcTestSignedPhysicalArg -Arguments @('-CacheDiskNumber', [string]$cacheDiskNumber, '-TargetDriveLetter', $targetLetter)))
}

function Invoke-BcUninstallFlow {
    $msg = '将卸载驱动服务与卷过滤器，并删除加速配置。缓存盘和目标盘上的用户数据不会被格式化。' + [Environment]::NewLine + [Environment]::NewLine + '卸载后需要重启电脑使驱动文件删除完全生效。'
    $res = Confirm-BcDialog -Title '卸载驱动' -Message $msg -CheckText '同时删除缓存盘上的 blockcache.bin（仅在 CLOSE_L2 成功时删除）' -RequireCheck:$false -ShowCheck:$true
    if (-not $res.Ok) { return }
    $final = Show-BcMessageBox -Message '确认卸载机械盘加速驱动并清理配置？' -Title '最终确认' -Buttons 'YesNo' -Icon 'Warning'
    if ($final -ne [System.Windows.MessageBoxResult]::Yes) { return }
    $jobArgs = @()
    if ($res.Checked) { $jobArgs += '-DeleteCacheFile' }
    [void](Start-BcUiJob -Kind 'uninstall' -ScriptName 'uninstall.ps1' -Arguments $jobArgs)
}

function Invoke-BcRebootNow {
    try {
        & shutdown.exe /r /t 5 /c "机械盘加速：即将重启以启用缓存" | Out-Null
        if ($LASTEXITCODE -ne 0) { throw '启动重启命令失败' }
        Write-BcLog 'reboot scheduled in 5 seconds'
        [void](Show-BcMessageBox -Message '系统将在 5 秒后重启。如需取消，可立即运行：shutdown /a' -Title '机械盘加速' -Buttons 'OK' -Icon 'Information')
    } catch { Show-BcUiError -ErrorObject $_ }
}

function Invoke-BcUiUpdateDriver {
    if ($null -ne $script:ActiveJob) { return }
    $state = $script:UiState
    $snap = $null
    if ($null -ne $state) { $snap = $state.LastSnapshot }
    if ($null -eq $snap) { return }
    $statusKey = Get-BcUiStatusKey -Snapshot $snap
    if ([bool](Get-BcUiProp -Object $state -Name 'PendingDriverUpdate' -Default $false)) { return }
    $permitted = $false
    try { $permitted = Test-BcUiActionAllowed -Action 'UpdateDriver' -Status $statusKey -Snapshot $snap } catch { $permitted = $false }
    if (-not $permitted) {
        try { Write-BcLog ("ui action blocked by state: action=UpdateDriver status=$statusKey") } catch { }
        return
    }
    $ans = Show-BcMessageBox -Message '更新驱动需要重启电脑后生效；不会删除缓存文件，也不会修改或删除 F: 数据。继续更新驱动吗？' -Title '更新驱动' -Buttons 'YesNo' -Icon 'Question'
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    $newJobId = [guid]::NewGuid().ToString('N')
    [void](Start-BcUiJob -Kind 'update_driver' -ScriptName 'update-driver.ps1' -Arguments @('-JobId', $newJobId))
}

function Test-BcUiCacheOpsExplicitlyNotReady {
    param($Snapshot)
    if ($null -eq $Snapshot) { return $false }
    $candidates = New-Object System.Collections.ArrayList
    $l2 = Get-BcUiProp -Object $Snapshot -Name 'L2' -Default $null
    if ($null -ne $l2) { [void]$candidates.Add($l2) }
    $ready = Get-BcUiProp -Object $Snapshot -Name 'Ready' -Default $null
    if ($null -ne $ready -and -not [object]::ReferenceEquals($ready, $l2)) { [void]$candidates.Add($ready) }
    if ($candidates.Count -eq 0) { return $false }
    $sawReadiness = $false
    foreach ($c in $candidates) {
        if ($null -eq $c) { continue }
        $rawReady = Get-BcUiProp -Object $c -Name 'Ready' -Default $null
        $isReady = $false
        if ($rawReady -is [bool]) {
            $sawReadiness = $true
            $isReady = [bool]$rawReady
        } elseif ($null -ne $rawReady) {
            $sawReadiness = $true
            $readyNum = ConvertTo-BcUiInt64OrDefault -Value $rawReady -Default -1
            if ($readyNum -eq 1) { $isReady = $true }
        }
        if ($isReady) { return $false }
    }
    return $sawReadiness
}

function Get-BcUiCacheOpsTarget {
    param($Snapshot)
    $result = [pscustomobject]@{ Available = $false; VolumeId = -1; TargetDrive = 'F' }
    if ($null -eq $Snapshot) { return $result }
    $targetDrive = ([string](Get-BcUiProp -Object $Snapshot -Name 'TargetDrive' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
    if ([string]::IsNullOrWhiteSpace($targetDrive)) {
        $st = Get-BcUiProp -Object $Snapshot -Name 'State' -Default $null
        if ($null -ne $st) { $targetDrive = ([string](Get-BcUiProp -Object $st -Name 'targetDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant() }
    }
    if ([string]::IsNullOrWhiteSpace($targetDrive)) { $targetDrive = 'F' }
    $result.TargetDrive = $targetDrive
    $candidates = New-Object System.Collections.ArrayList
    $l2 = Get-BcUiProp -Object $Snapshot -Name 'L2' -Default $null
    if ($null -ne $l2) { [void]$candidates.Add($l2) }
    $ready = Get-BcUiProp -Object $Snapshot -Name 'Ready' -Default $null
    if ($null -ne $ready -and -not [object]::ReferenceEquals($ready, $l2)) { [void]$candidates.Add($ready) }
    foreach ($c in $candidates) {
        if ($null -eq $c) { continue }
        $rawReady = Get-BcUiProp -Object $c -Name 'Ready' -Default $null
        $isReady = $false
        if ($rawReady -is [bool]) {
            $isReady = [bool]$rawReady
        } elseif ($null -ne $rawReady) {
            $readyNum = ConvertTo-BcUiInt64OrDefault -Value $rawReady -Default -1
            if ($readyNum -eq 1) { $isReady = $true }
        }
        if (-not $isReady) { continue }
        $rawVol = Get-BcUiProp -Object $c -Name 'VolumeId' -Default $null
        if ($null -eq $rawVol) { continue }
        $vid = ConvertTo-BcUiInt64OrDefault -Value $rawVol -Default -1
        if ($vid -lt 0 -or $vid -gt 31) { continue }
        $result.VolumeId = [int]$vid
        $result.Available = $true
        break
    }
    return $result
}

function Get-BcUiCacheOpsUnavailableMessage {
    param([string]$Action)
    $what = '清空缓存'
    if ($Action -eq 'ResetStats') { $what = '重置性能统计' }
    return ('当前缓存未就绪（未找到可用的 L2 缓存卷），无法' + $what + '。请等待缓存运行就绪后重试。')
}

function Invoke-BcUiClearCache {
    if ($null -ne $script:ActiveJob) { return }
    $state = $script:UiState
    $snap = $null
    if ($null -ne $state) { $snap = $state.LastSnapshot }
    if ($null -eq $snap) { return }
    $statusKey = Get-BcUiStatusKey -Snapshot $snap
    $pendingUpdate = [bool](Get-BcUiProp -Object $state -Name 'PendingDriverUpdate' -Default $false)
    if ($pendingUpdate -and [bool](Get-BcUiDriverCompat -Snapshot $snap).CapacityBlocked -and $statusKey -ne 'pending_reboot' -and $statusKey -ne 'stopped_pending_reboot') {
        if ($statusKey -eq 'stopped') { $statusKey = 'stopped_pending_reboot' } else { $statusKey = 'pending_reboot' }
    }
    $permitted = $false
    try { $permitted = Test-BcUiActionAllowed -Action 'ClearCache' -Status $statusKey -Snapshot $snap } catch { $permitted = $false }
    if (-not $permitted) {
        try { Write-BcLog ("ui action blocked by state: action=ClearCache status=$statusKey") } catch { }
        return
    }
    $target = Get-BcUiCacheOpsTarget -Snapshot $snap
    if (-not [bool]$target.Available) {
        [void](Show-BcMessageBox -Message (Get-BcUiCacheOpsUnavailableMessage -Action 'ClearCache') -Title '机械盘加速' -Buttons 'OK' -Icon 'Warning')
        return
    }
    $targetDrive = [string]$target.TargetDrive
    if ([string]::IsNullOrWhiteSpace($targetDrive)) { $targetDrive = 'F' }
    $confirmText = '只清空缓存内容与索引，不影响 ' + $targetDrive + ': 数据；缓存继续运行。清空后命中率会下降，并随着新访问逐步回升；无需重启。是否继续？'
    $ans = Show-BcMessageBox -Message $confirmText -Title '清空缓存' -Buttons 'YesNo' -Icon 'Question'
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    [void](Start-BcUiJob -Kind 'clear_cache' -ScriptName 'cache-ops.ps1' -Arguments @('-Action', 'Invalidate', '-VolumeId', [string]$target.VolumeId))
}

function Invoke-BcUiResetStats {
    if ($null -ne $script:ActiveJob) { return }
    $state = $script:UiState
    $snap = $null
    if ($null -ne $state) { $snap = $state.LastSnapshot }
    if ($null -eq $snap) { return }
    $statusKey = Get-BcUiStatusKey -Snapshot $snap
    $pendingUpdate = [bool](Get-BcUiProp -Object $state -Name 'PendingDriverUpdate' -Default $false)
    if ($pendingUpdate -and [bool](Get-BcUiDriverCompat -Snapshot $snap).CapacityBlocked -and $statusKey -ne 'pending_reboot' -and $statusKey -ne 'stopped_pending_reboot') {
        if ($statusKey -eq 'stopped') { $statusKey = 'stopped_pending_reboot' } else { $statusKey = 'pending_reboot' }
    }
    $permitted = $false
    try { $permitted = Test-BcUiActionAllowed -Action 'ResetStats' -Status $statusKey -Snapshot $snap } catch { $permitted = $false }
    if (-not $permitted) {
        try { Write-BcLog ("ui action blocked by state: action=ResetStats status=$statusKey") } catch { }
        return
    }
    $target = Get-BcUiCacheOpsTarget -Snapshot $snap
    if (-not [bool]$target.Available) {
        [void](Show-BcMessageBox -Message (Get-BcUiCacheOpsUnavailableMessage -Action 'ResetStats') -Title '机械盘加速' -Buttons 'OK' -Icon 'Warning')
        return
    }
    $targetDrive = [string]$target.TargetDrive
    if ([string]::IsNullOrWhiteSpace($targetDrive)) { $targetDrive = 'F' }
    $confirmText = '将重置当前任务的累计命中率与吞吐量统计；不会清空缓存内容，也不影响 ' + $targetDrive + ': 数据；界面曲线将重新开始采样。是否继续？'
    $ans = Show-BcMessageBox -Message $confirmText -Title '重置统计' -Buttons 'YesNo' -Icon 'Question'
    if ($ans -ne [System.Windows.MessageBoxResult]::Yes) { return }
    [void](Start-BcUiJob -Kind 'reset_stats' -ScriptName 'cache-ops.ps1' -Arguments @('-Action', 'ResetStats', '-VolumeId', [string]$target.VolumeId))
}

function Open-BcUiLogsDir {
    try {
        Write-BcLog ("open logs dir: " + (Get-BcLogsDir))
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + (Get-BcLogsDir) + '"') | Out-Null
    } catch { Show-BcUiError -ErrorObject $_ }
}

function Open-BcUiCacheFolder {
    try {
        $state = $script:UiState
        $snap = $null; if ($null -ne $state) { $snap = $state.LastSnapshot }
        $stateObj = Get-BcUiProp -Object $snap -Name 'State' -Default $null
        $cachePath = ''
        $cacheLetter = ''
        if ($null -ne $stateObj) {
            $cachePath = [string](Get-BcUiProp -Object $stateObj -Name 'cacheFilePath' -Default '')
            $cacheLetter = ([string](Get-BcUiProp -Object $stateObj -Name 'cacheDriveLetter' -Default '')).Trim().TrimEnd(':').ToUpperInvariant()
        }
        $folder = ''
        if (-not [string]::IsNullOrWhiteSpace($cachePath)) { $folder = Split-Path -Parent $cachePath }
        elseif (-not [string]::IsNullOrWhiteSpace($cacheLetter)) { $folder = $cacheLetter + ':\' }
        if ([string]::IsNullOrWhiteSpace($folder)) {
            [void](Show-BcMessageBox -Message '尚未配置缓存文件，没有可打开的缓存目录。' -Title '机械盘加速' -Buttons 'OK' -Icon 'Information')
            return
        }
        Write-BcLog ("open cache dir: " + $folder)
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"' + $folder + '"') | Out-Null
    } catch { Show-BcUiError -ErrorObject $_ }
}

function Show-BcAboutDialog {
    $text = '机械盘加速（BlockCache）' + [Environment]::NewLine + '整盘缓存加速管理界面' + [Environment]::NewLine + [Environment]::NewLine + '用于查看缓存任务状态、命中率与吞吐量，并执行安装、停止、卸载等操作。'
    $snap = $null
    if ($null -ne $script:UiState) { $snap = $script:UiState.LastSnapshot }
    $mem = Get-BcUiMemoryModel -Snapshot $snap
    $text += [Environment]::NewLine + [Environment]::NewLine + [string]$mem.DriverText
    [void](Show-BcMessageBox -Message $text -Title '关于机械盘加速' -Buttons 'OK' -Icon 'Information')
}

function Show-BcUiPlaceholder {
    param([string]$Message)
    [void](Show-BcMessageBox -Message $Message -Title '机械盘加速' -Buttons 'OK' -Icon 'Information')
}

function Test-BcUiActionAllowed {
    param([string]$Action, [string]$Status, $Snapshot = $null)
    if ([string]::IsNullOrWhiteSpace($Action)) { return $false }
    $act = $Action.Trim()
    if (@('Refresh', 'Logs', 'About', 'Options', 'OpenCacheFolder') -contains $act) { return $true }
    $statusKey = ([string]$Status).Trim().ToLowerInvariant()
    if ($statusKey -eq 'partial_failed') { $statusKey = 'failed' }
    if ([string]::IsNullOrEmpty($statusKey)) { $statusKey = 'unconfigured' }
    $allowed = Get-BcAllowedActions -Status $statusKey
    if (@('EditCapacity', 'ApplyCapacity', 'Reconfigure') -contains $act) {
        if ($null -ne $Snapshot -and [bool](Get-BcUiDriverCompat -Snapshot $Snapshot).CapacityBlocked) { return $false }
    }
    if (@('ClearCache', 'ResetStats') -contains $act) {
        if ($null -ne $Snapshot -and -not [bool](Get-BcUiCacheOpsTarget -Snapshot $Snapshot).Available) { return $false }
    }
    switch ($act) {
        'New' { return [bool]$allowed['New'] }
        'EditCapacity' { return [bool]$allowed['EditCapacity'] }
        'ApplyCapacity' { return [bool]$allowed['EditCapacity'] }
        'ClearCache' { return [bool]$allowed['ClearCache'] }
        'ResetStats' { return [bool]$allowed['ResetStats'] }
        'Reconfigure' { return [bool]$allowed['Reconfigure'] }
        'Delete' { return ([bool]$allowed['Delete'] -or [bool]$allowed['Cleanup']) }
        'Cleanup' { return ([bool]$allowed['Delete'] -or [bool]$allowed['Cleanup']) }
        'StartResume' { return ([bool]$allowed['StartResume'] -or [bool]$allowed['RetryInstall'] -or [bool]$allowed['RetryStart']) }
        'RetryInstall' { return [bool]$allowed['RetryInstall'] }
        'RetryStart' { return [bool]$allowed['RetryStart'] }
        'Stop' { return [bool]$allowed['Stop'] }
        'RebootNow' { return [bool]$allowed['RebootNow'] }
        'RebootLater' { return [bool]$allowed['RebootLater'] }
        'UpdateDriver' {
            # M-1: failed/abnormal only permit retry or cleanup; updating the
            # driver while the configuration is broken must be rejected here too.
            if ($statusKey -eq 'failed' -or $statusKey -eq 'abnormal') { return $false }
            $m = Get-BcStatusMeta -Status $statusKey
            if ($null -eq $Snapshot) { return (-not [bool]$m.IsBusy) }
            if ($statusKey -eq 'pending_reboot' -or $statusKey -eq 'stopped_pending_reboot') { return $false }
            return ((-not [bool]$m.IsBusy) -and [bool](Get-BcUiDriverCompat -Snapshot $Snapshot).UpdateAvailable)
        }
        'RecoverResize' { $m = Get-BcStatusMeta -Status $statusKey; return (-not [bool]$m.IsBusy) }
    }
    return $false
}

function Invoke-BcUiAction {
    param([string]$Action)
    try {
        if ([string]::IsNullOrWhiteSpace($Action)) { return }
        $readOnlyActions = @('Refresh', 'Logs', 'About', 'Options', 'OpenCacheFolder')
        if ($null -ne $script:ActiveJob -and ($readOnlyActions -notcontains $Action)) { return }
        $state = $script:UiState
        $statusKey = 'unconfigured'
        $snap = $null
        if ($null -ne $state) {
            $snap = $state.LastSnapshot
            if ($null -ne $snap) {
                $statusKey = Get-BcUiStatusKey -Snapshot $snap
                $pendingUpdate = [bool](Get-BcUiProp -Object $state -Name 'PendingDriverUpdate' -Default $false)
                if ($pendingUpdate -and [bool](Get-BcUiDriverCompat -Snapshot $snap).CapacityBlocked -and $statusKey -ne 'pending_reboot' -and $statusKey -ne 'stopped_pending_reboot') {
                    if ($statusKey -eq 'stopped') { $statusKey = 'stopped_pending_reboot' } else { $statusKey = 'pending_reboot' }
                }
            }
        }
        $allowed = Get-BcAllowedActions -Status $statusKey
        if ($readOnlyActions -notcontains $Action) {
            $permitted = $false
            try { $permitted = Test-BcUiActionAllowed -Action $Action -Status $statusKey -Snapshot $snap } catch { $permitted = $false }
            if (-not $permitted) {
                try { Write-BcLog ("ui action blocked by state: action=$Action status=$statusKey") } catch { }
                if (($Action -eq 'ClearCache' -or $Action -eq 'ResetStats') -and [bool]$allowed[$Action] -and $null -ne $snap) {
                    try {
                        $unavailableMsg = Get-BcUiCacheOpsUnavailableMessage -Action $Action
                        [void](Show-BcMessageBox -Message $unavailableMsg -Title '机械盘加速' -Buttons 'OK' -Icon 'Warning')
                    } catch { }
                }
                return
            }
        }
        switch ($Action) {
            'New' { [void](Invoke-BcUiNewTask) }
            'EditCapacity' { Invoke-BcUiEditCapacity }
            'ApplyCapacity' { [void](Invoke-BcUiResizeApply) }
            'ClearCache' { Invoke-BcUiClearCache }
            'ResetStats' { Invoke-BcUiResetStats }
            'Options' { [void](Invoke-BcUiOptions) }
            'Reconfigure' { [void](Invoke-BcUiReconfigure) }
            'Delete' { Invoke-BcUninstallFlow }
            'Cleanup' { Invoke-BcUninstallFlow }
            'StartResume' {
                if ([bool]$allowed['RetryInstall']) { Invoke-BcUiRetryInstall }
                elseif ([bool]$allowed['RetryStart']) { Invoke-BcUiRetryStart }
                elseif ([bool]$allowed['StartResume']) { Invoke-BcUiResume }
            }
            'RetryInstall' { Invoke-BcUiRetryInstall }
            'RetryStart' { Invoke-BcUiRetryStart }
            'Stop' { Invoke-BcUiStop }
            'RebootNow' { Invoke-BcRebootNow }
            'RebootLater' {
                [void](Show-BcMessageBox -Message '请稍后手动重启电脑；重启后缓存会自动启用，无需再次打开本工具。' -Title '机械盘加速' -Buttons 'OK' -Icon 'Information')
            }
            'Refresh' { Request-BcUiRefresh }
            'Logs' { Open-BcUiLogsDir }
            'About' { Show-BcAboutDialog }
            'OpenCacheFolder' { Open-BcUiCacheFolder }
            'UpdateDriver' { Invoke-BcUiUpdateDriver }
            'RecoverResize' { [void](Invoke-BcUiRecoverResize) }
        }
    } catch { Show-BcUiError -ErrorObject $_ }
}

# ---------------------------------------------------------------------------
# Timer pump + app bootstrap.
# ---------------------------------------------------------------------------
function Invoke-BcUiTimerTick {
    param($Window, $State)
    if ($null -eq $State) { return }
    try {
        try { [void](Invoke-BcUiTrayActivationPoll -State $State) } catch { }
        try { Invoke-BcUiRetiredTaskCleanup } catch { }
        if ($null -ne $script:ActiveJob) { Update-BcJobProgress }
        try { [void](Update-BcUiPendingMonitorRestart -State $State -Window $Window) } catch { }
        $mon = $State.Monitor
        if ($null -eq $mon) {
            $startupErr = [string]$State.SnapshotError
            if (-not [string]::IsNullOrEmpty($startupErr)) {
                [void](Update-BcMainUi -Window $Window -Snapshot $State.LastSnapshot -Sample $null -Prev $State.LastProcessedSample -State $State -SnapshotError $startupErr)
            }
            return
        }
        $sync = $null
        try { $sync = $mon.Sync } catch { $sync = $null }
        if ($null -eq $sync) { return }
        $snap = $null
        try { $snap = $sync['LatestSnapshot'] } catch { $snap = $null }
        $err = ''
        try { $err = [string]$sync['LastError'] } catch { $err = '' }
        $sample = $null
        try { $sample = Get-BcSampleFromMonitor -Sync $sync } catch { $sample = $null }
        if (-not [string]::IsNullOrWhiteSpace($err)) {
            # Always surface the monitor's last error; keep showing the last good snapshot if we have one.
            $snap = $State.LastSnapshot
        } elseif ($null -eq $snap) {
            $snap = $State.LastSnapshot
            if ($null -eq $snap) { $err = [string]$State.SnapshotError }
        }
        $prev = $State.LastProcessedSample
        [void](Update-BcMainUi -Window $Window -Snapshot $snap -Sample $sample -Prev $prev -State $State -SnapshotError $err)
    } catch {
        try { Write-BcLog ("ui tick error: " + $_.Exception.Message) } catch { }
    }
}

function Get-BcUiWorkAreas {
    $provider = $script:BcUiWorkAreasProvider
    if ($null -ne $provider) {
        try { return @(& $provider) } catch { return @() }
    }
    $areas = New-Object System.Collections.ArrayList
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
        foreach ($screen in [System.Windows.Forms.Screen]::AllScreens) {
            $r = $screen.WorkingArea
            [void]$areas.Add([pscustomobject]@{ Left = [double]$r.Left; Top = [double]$r.Top; Width = [double]$r.Width; Height = [double]$r.Height })
        }
    } catch { }
    if ($areas.Count -eq 0) {
        try {
            Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
            $wa = [System.Windows.SystemParameters]::WorkArea
            [void]$areas.Add([pscustomobject]@{ Left = [double]$wa.Left; Top = [double]$wa.Top; Width = [double]$wa.Width; Height = [double]$wa.Height })
        } catch { }
    }
    return @($areas.ToArray())
}

function Get-BcUiClampedWindowRect {
    # I-1: compute a rectangle that fits entirely inside one work area (taskbar
    # excluded). A saved rectangle keeps its position/size when it fits, clamps
    # when only partly visible, and falls back to a centered default-size window
    # when fully offscreen. Without a remembered rectangle the default
    # 1200x760 window is centered and shrunk to the work area when needed
    # (for example 1024x768 with a 40px taskbar yields 1024x728 at 0,0).
    param($RequestedRect, $WorkAreas, [double]$DefaultWidth = 1200, [double]$DefaultHeight = 760, [double]$MinWidth = 1024, [double]$MinHeight = 680)
    $areas = New-Object System.Collections.ArrayList
    foreach ($a in @($WorkAreas)) {
        if ($null -eq $a) { continue }
        try {
            $rawLeft = Get-BcUiProp -Object $a -Name 'Left' -Default $null
            $rawTop = Get-BcUiProp -Object $a -Name 'Top' -Default $null
            $rawWidth = Get-BcUiProp -Object $a -Name 'Width' -Default $null
            $rawHeight = Get-BcUiProp -Object $a -Name 'Height' -Default $null
            if ($null -eq $rawLeft -or $null -eq $rawTop -or $null -eq $rawWidth -or $null -eq $rawHeight) { continue }
            $al = [double]$rawLeft; $at = [double]$rawTop; $aw = [double]$rawWidth; $ah = [double]$rawHeight
        } catch { continue }
        if ([double]::IsNaN($al) -or [double]::IsNaN($at) -or [double]::IsNaN($aw) -or [double]::IsNaN($ah)) { continue }
        if ([double]::IsInfinity($al) -or [double]::IsInfinity($at) -or [double]::IsInfinity($aw) -or [double]::IsInfinity($ah)) { continue }
        if ($aw -le 0 -or $ah -le 0) { continue }
        [void]$areas.Add([pscustomobject]@{ Left = $al; Top = $at; Width = $aw; Height = $ah })
    }
    if ($areas.Count -eq 0) { return $null }
    $req = $null
    if ($null -ne $RequestedRect) {
        try {
            $rl = [double]$RequestedRect.Left; $rt = [double]$RequestedRect.Top
            $rw = [double]$RequestedRect.Width; $rh = [double]$RequestedRect.Height
            if (-not [double]::IsNaN($rl) -and -not [double]::IsNaN($rt) -and -not [double]::IsNaN($rw) -and -not [double]::IsNaN($rh) -and
                -not [double]::IsInfinity($rl) -and -not [double]::IsInfinity($rt) -and -not [double]::IsInfinity($rw) -and -not [double]::IsInfinity($rh) -and
                $rw -gt 0 -and $rh -gt 0) {
                $req = [pscustomobject]@{ Left = $rl; Top = $rt; Width = $rw; Height = $rh }
            }
        } catch { $req = $null }
    }
    $chosen = $areas[0]
    $bestIntersection = -1.0
    if ($null -ne $req) {
        foreach ($a in $areas) {
            $ix = [Math]::Min($req.Left + $req.Width, $a.Left + $a.Width) - [Math]::Max($req.Left, $a.Left)
            $iy = [Math]::Min($req.Top + $req.Height, $a.Top + $a.Height) - [Math]::Max($req.Top, $a.Top)
            $inter = 0.0
            if ($ix -gt 0 -and $iy -gt 0) { $inter = $ix * $iy }
            if ($inter -gt $bestIntersection) { $bestIntersection = $inter; $chosen = $a }
        }
    }
    $desiredWidth = $DefaultWidth
    $desiredHeight = $DefaultHeight
    if ($null -ne $req) { $desiredWidth = $req.Width; $desiredHeight = $req.Height }
    $width = [Math]::Min([Math]::Max($desiredWidth, $MinWidth), $chosen.Width)
    $height = [Math]::Min([Math]::Max($desiredHeight, $MinHeight), $chosen.Height)
    $left = 0.0
    $top = 0.0
    if ($null -ne $req -and $bestIntersection -gt 0) {
        $left = [Math]::Min([Math]::Max($req.Left, $chosen.Left), $chosen.Left + $chosen.Width - $width)
        $top = [Math]::Min([Math]::Max($req.Top, $chosen.Top), $chosen.Top + $chosen.Height - $height)
    } else {
        $left = $chosen.Left + [Math]::Floor(($chosen.Width - $width) / 2.0)
        $top = $chosen.Top + [Math]::Floor(($chosen.Height - $height) / 2.0)
    }
    return [pscustomobject]@{
        Left = [double]$left
        Top = [double]$top
        Width = [double]$width
        Height = [double]$height
        AreaLeft = [double]$chosen.Left
        AreaTop = [double]$chosen.Top
        AreaWidth = [double]$chosen.Width
        AreaHeight = [double]$chosen.Height
        ClampedSize = ($width -lt $desiredWidth -or $height -lt $desiredHeight)
        ClampedPosition = ($null -ne $req -and $bestIntersection -gt 0 -and ($left -ne $req.Left -or $top -ne $req.Top))
        Recentered = ($null -ne $req -and $bestIntersection -le 0)
    }
}

function Restore-BcUiWindowBounds {
    param($Window, $Settings, $WorkAreas = $null)
    if ($null -eq $Window) { return $false }
    try { Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue } catch { }
    $manual = [System.Windows.WindowStartupLocation]::Manual
    $center = [System.Windows.WindowStartupLocation]::CenterScreen
    $remember = $false
    $rect = $null
    try { $remember = [bool]$Settings.RememberWindow; $rect = $Settings.Window } catch { $remember = $false; $rect = $null }
    if ($null -eq $WorkAreas) { $WorkAreas = Get-BcUiWorkAreas }
    $requested = $null
    if ($remember -and $null -ne $rect) { $requested = $rect }
    $placement = $null
    try { $placement = Get-BcUiClampedWindowRect -RequestedRect $requested -WorkAreas @($WorkAreas) } catch { $placement = $null }
    if ($null -eq $placement) {
        # No usable work-area information: keep the WPF-centered fallback.
        try { $Window.WindowStartupLocation = $center } catch { }
        return $false
    }
    $applied = $false
    try {
        # A work area smaller than the XAML minimum must not make WPF grow the
        # window back beyond that area.
        try {
            $winMinW = $Window.MinWidth
            if ($null -ne $winMinW -and [double]$winMinW -gt [double]$placement.Width) { $Window.MinWidth = [double]$placement.Width }
        } catch { }
        try {
            $winMinH = $Window.MinHeight
            if ($null -ne $winMinH -and [double]$winMinH -gt [double]$placement.Height) { $Window.MinHeight = [double]$placement.Height }
        } catch { }
        $Window.WindowStartupLocation = $manual
        $Window.Left = [double]$placement.Left
        $Window.Top = [double]$placement.Top
        $Window.Width = [double]$placement.Width
        $Window.Height = [double]$placement.Height
        $applied = $true
    } catch { $applied = $false }
    if (-not $applied) {
        try { $Window.WindowStartupLocation = $center } catch { }
        return $false
    }
    return $true
}

function Save-BcUiWindowBounds {
    param($Window, $Settings, [switch]$SkipPersist)
    if ($null -eq $Window -or $null -eq $Settings) { return $false }
    try { if (-not [bool]$Settings.RememberWindow) { return $false } } catch { return $false }
    try { if ([string]$Window.WindowState -ne 'Normal') { return $false } } catch { return $false }
    $left = 0.0; $top = 0.0; $w = 0.0; $h = 0.0
    try {
        $w = [double]$Window.ActualWidth
        $h = [double]$Window.ActualHeight
        $left = [double]$Window.Left
        $top = [double]$Window.Top
    } catch { return $false }
    if ([double]::IsNaN($w) -or [double]::IsNaN($h) -or $w -lt 1024 -or $h -lt 680) { return $false }
    $win = $null
    try { $win = $Settings.Window } catch { $win = $null }
    if ($null -eq $win) { return $false }
    try {
        $win.Left = $left
        $win.Top = $top
        $win.Width = $w
        $win.Height = $h
    } catch { return $false }
    if ($SkipPersist) { return $true }
    try {
        $handler = $script:BcUiSaveSettingsHandler
        if ($null -ne $handler) { [void](& $handler $Settings) }
        else { Save-BcUiSettings -Settings $Settings }
        return $true
    } catch { return $false }
}

function Invoke-BcUiOptionsApplied {
    param($Options, $Window = $null, $State = $null)
    if ($null -eq $Options -or $null -eq $State) { return $false }
    $clean = Merge-BcUiSettings -Object $Options
    $oldInterval = [int]$State.SampleIntervalMs
    $newInterval = [int]$clean.SampleIntervalMs
    $newWindow = [int]$clean.ChartWindowSeconds
    $script:BcUiSettings = $clean
    $State.ChartWindowSeconds = $newWindow
    $State.SampleIntervalMs = $newInterval
    foreach ($name in @('HitPoints', 'ReadPoints', 'WritePoints')) {
        try {
            $prop = $State.PSObject.Properties[$name]
            if ($null -ne $prop -and $null -ne $prop.Value -and $prop.Value -is [System.Collections.IList]) {
                $list = $prop.Value
                while ($list.Count -gt $newWindow) { $list.RemoveAt(0) }
            }
        } catch { }
    }
    if ($null -ne $Window) {
        $script:BcUiApplyingOptions = $true
        try {
            $cmb = Get-BcUiNamedControl -Window $Window -Name 'CmbTimeWindow'
            if ($null -ne $cmb) {
                $idx = 1
                if ($newWindow -eq 60) { $idx = 0 } elseif ($newWindow -eq 300) { $idx = 2 }
                try { $cmb.SelectedIndex = $idx } catch { }
            }
            $c1 = Get-BcUiNamedControl -Window $Window -Name 'CanvasHitChart'
            $c2 = Get-BcUiNamedControl -Window $Window -Name 'CanvasThroughputChart'
            if ($null -ne $c1) { Update-BcHitChart -Canvas $c1 -Points ($State.HitPoints.ToArray()) -WindowSeconds $newWindow -YMax 100.0 }
            if ($null -ne $c2) { Update-BcThroughputChart -Canvas $c2 -ReadPoints ($State.ReadPoints.ToArray()) -WritePoints ($State.WritePoints.ToArray()) -WindowSeconds $newWindow -YMax 0.0 }
            if ($null -ne $State.LastProcessedSample) {
                [void](Update-BcMainUi -Window $Window -Snapshot $State.LastSnapshot -Sample $State.LastProcessedSample -Prev $State.LastProcessedSample -State $State)
            }
        } catch {
            try { Write-BcLog ('options apply redraw error: ' + $_.Exception.Message) } catch { }
        } finally {
            $script:BcUiApplyingOptions = $false
        }
    }
    if ($oldInterval -ne $newInterval) {
        $existing = $null
        try { $existing = $State.PendingMonitorRestart } catch { $existing = $null }
        if ($null -ne $existing) {
            try {
                $existing.SamplingIntervalMs = $newInterval
                $existing.StartedTicks = [Environment]::TickCount
            } catch { }
        } else {
            $oldMon = $null
            try { $oldMon = $State.Monitor } catch { $oldMon = $null }
            $stopTask = $null
            if ($null -ne $oldMon) {
                try {
                    $stopStarter = $script:BcUiMonitorStopStarter
                    if ($null -ne $stopStarter) { $stopTask = & $stopStarter $oldMon }
                    else { $stopTask = Start-BcMonitorStopAsync -Monitor $oldMon }
                } catch { $stopTask = $null }
            }
            $State.PendingMonitorRestart = [pscustomobject]@{
                OldMonitor = $oldMon
                StopTask = $stopTask
                SamplingIntervalMs = $newInterval
                StartedTicks = [Environment]::TickCount
            }
            try { $State.Monitor = $null } catch { }
            $script:Monitor = $null
        }
    }
    return $true
}

function Update-BcUiPendingMonitorRestart {
    param($State, $Window = $null)
    if ($null -eq $State) { return $false }
    $pending = $null
    try { $pending = $State.PendingMonitorRestart } catch { $pending = $null }
    if ($null -eq $pending) { return $false }
    $task = $null
    try { $task = $pending.StopTask } catch { $task = $null }
    $done = $true
    if ($null -ne $task) {
        $done = $false
        try { $done = [bool](Complete-BcMonitorStopTask -StopTask $task) } catch { $done = $true }
    }
    if (-not $done) {
        $elapsed = 0
        try { $elapsed = [int]([Environment]::TickCount - [int]$pending.StartedTicks) } catch { $elapsed = 0 }
        if ($elapsed -lt 3000) { return $false }
    }
    $interval = 1000
    try { $interval = [int]$pending.SamplingIntervalMs } catch { $interval = 1000 }
    if (@(1000, 2000, 5000) -notcontains $interval) { $interval = 1000 }
    $newMon = $null
    try {
        $restart = $script:BcUiMonitorRestartStarter
        if ($null -ne $restart) { $newMon = & $restart $script:BcUiAppLibDir $interval 20 }
        else { $newMon = Start-BcUiMonitor -LibDir $script:BcUiAppLibDir -IntervalMs $interval -SnapshotTicks 20 }
    } catch {
        $State.SnapshotError = '重启后台状态监控失败：' + $_.Exception.Message
        $State.PendingMonitorRestart = $null
        return $false
    }
    if ($null -eq $newMon) {
        $State.SnapshotError = '重启后台状态监控失败：后台监控未返回状态。'
        $State.PendingMonitorRestart = $null
        return $false
    }
    $State.Monitor = $newMon
    $script:Monitor = $newMon
    $State.SampleIntervalMs = $interval
    try { if ($null -ne $newMon.Sync) { $newMon.Sync['RefreshRequested'] = $true } } catch { }
    $State.SnapshotError = ''
    $State.PendingMonitorRestart = $null
    if ($null -ne $Window) {
        try { [void](Update-BcMainUi -Window $Window -Snapshot $State.LastSnapshot -Sample $State.LastProcessedSample -Prev $State.LastProcessedSample -State $State -SnapshotError '') } catch { }
    }
    return $true
}

function Invoke-BcUiNewTask {
    if ($null -ne $script:ActiveJob) { return $null }
    $state = $script:UiState
    if ($null -eq $state -or $null -eq $state.LastSnapshot) { return $null }
    $settings = $script:BcUiSettings
    if ($null -eq $settings) { $settings = Get-BcDefaultUiSettings }
    $handler = $script:BcTaskWizardHandler
    if ($null -eq $handler) {
        try { if (Get-Command Register-BcTaskWizardDialog -ErrorAction SilentlyContinue) { Register-BcTaskWizardDialog } } catch { }
    }
    $plan = Show-BcTaskWizard -Mode 'install' -Snapshot $state.LastSnapshot -Settings $settings
    if ($null -eq $plan) { return $null }
    try { Request-BcUiRefresh } catch { }
    return $plan
}

function Invoke-BcUiOptions {
    $state = $script:UiState
    $snapshot = $null
    if ($null -ne $state) { $snapshot = $state.LastSnapshot }
    $settings = $script:BcUiSettings
    if ($null -eq $settings) { $settings = Get-BcDefaultUiSettings }
    if ($null -eq (Get-Command Show-BcOptionsDialog -ErrorAction SilentlyContinue)) { return $null }
    $previous = $script:BcOptionsRuntimeApplyHandler
    $script:BcOptionsRuntimeApplyHandler = {
        param($newSettings)
        [void](Invoke-BcUiOptionsApplied -Options $newSettings -Window $script:UiWindow -State $script:UiState)
    }
    try {
        $result = Show-BcOptionsDialog -OwnerWindow $script:UiWindow -Settings $settings -Snapshot $snapshot -AppRoot (Get-BcUiAppRoot)
        return $result
    } finally {
        $script:BcOptionsRuntimeApplyHandler = $previous
    }
}

function Register-BcUiWindowKeyDown {
    param($Window)
    if ($null -eq $Window) { return }
    # Keyboard shortcuts: F5 refresh, Ctrl+N new, Delete delete/cleanup, Enter apply capacity (when enabled).
    $Window.Add_KeyDown({
        param($sender, $e)
        try {
            $st = $script:UiState
            if ($null -eq $st) { return }
            $newBtn = Get-BcUiNamedControl -Window $script:UiWindow -Name 'BtnNewTask'
            $delBtn = Get-BcUiNamedControl -Window $script:UiWindow -Name 'BtnDeleteTask'
            $capBtn = Get-BcUiNamedControl -Window $script:UiWindow -Name 'BtnCapacityApply'
            $newEnabled = ($null -ne $newBtn -and [bool]$newBtn.IsEnabled)
            $deleteEnabled = ($null -ne $delBtn -and [bool]$delBtn.IsEnabled)
            $applyEnabled = ($null -ne $capBtn -and [bool]$capBtn.IsEnabled -and [bool]$capBtn.IsVisible)
            $src = $e.OriginalSource
            $focused = $null
            try { $focused = [System.Windows.Input.Keyboard]::FocusedElement } catch { $focused = $null }
            $inTextInput = ($src -is [System.Windows.Controls.Primitives.TextBoxBase]) -or ($src -is [System.Windows.Controls.ComboBox]) -or ($focused -is [System.Windows.Controls.Primitives.TextBoxBase]) -or ($focused -is [System.Windows.Controls.ComboBox])
            # Never let Delete trigger a destructive flow while the user is typing in a text field or combo.
            if ($inTextInput) { $deleteEnabled = $false }
            $mods = 'None'
            try {
                $m = [System.Windows.Input.Keyboard]::Modifiers
                $names = @()
                if (($m -band [System.Windows.Input.ModifierKeys]::Control) -ne 0) { $names += 'Control' }
                if (($m -band [System.Windows.Input.ModifierKeys]::Shift) -ne 0) { $names += 'Shift' }
                if (($m -band [System.Windows.Input.ModifierKeys]::Alt) -ne 0) { $names += 'Alt' }
                if ($names.Count -gt 0) { $mods = $names -join ',' }
            } catch { $mods = 'None' }
            # C-1: Esc closes an open capacity editor (same baseline restore as
            # Cancel). A hidden panel never consumes Esc.
            if ([string]$e.Key -eq 'Escape' -and [bool]$script:CapacityEditOpen) {
                if ($null -eq $script:ActiveJob) {
                    $e.Handled = $true
                    Invoke-BcUiCapacityCancel
                }
                return
            }
            $action = Get-BcUiShortcutAction -Key ([string]$e.Key) -Modifiers $mods -NewEnabled $newEnabled -DeleteEnabled $deleteEnabled -CapacityApplyEnabled $applyEnabled
            if ([string]::IsNullOrEmpty($action)) { return }
            $e.Handled = $true
            Invoke-BcUiAction -Action $action
        } catch { Show-BcUiError -ErrorObject $_ }
    })
}

# ---------------------------------------------------------------------------
# Tray persistence: closing the main window hides it to the notification area
# so background jobs and the monitor keep running; double-click restores it,
# and the tray menu is the explicit exit entry.
# ---------------------------------------------------------------------------
function New-BcUiTrayIcon {
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    if (-not ('BcUiTrayNative' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BcUiTrayNative
{
    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool DestroyIcon(IntPtr hIcon);
}
'@
    }
    $bmp = New-Object System.Drawing.Bitmap 32, 32
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $g.Clear([System.Drawing.Color]::Transparent)
        $bg = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 24, 108, 220))
        $white = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::White)
        $shade = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(255, 190, 220, 255))
        try {
            $g.FillEllipse($bg, 1, 1, 30, 30)
            $g.FillRectangle($white, 8, 10, 16, 11)
            $g.FillRectangle($bg, 10, 12, 12, 2)
            $g.FillRectangle($shade, 10, 17, 5, 2)
            $g.FillRectangle($white, 12, 22, 8, 2)
        } finally { $bg.Dispose(); $white.Dispose(); $shade.Dispose() }
    } finally { $g.Dispose() }
    $handle = $bmp.GetHicon()
    $bmp.Dispose()
    $icon = [System.Drawing.Icon]::FromHandle($handle)
    return [pscustomobject]@{ Icon = $icon; Handle = $handle }
}

function New-BcUiTrayController {
    param($Window, $State)
    if ($null -eq $Window -or $null -eq $State) { return $null }
    if ($null -ne $State.Tray) { return $State.Tray }
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
    Add-Type -AssemblyName System.Drawing -ErrorAction Stop
    $iconInfo = New-BcUiTrayIcon
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    $openItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $openItem.Text = '打开主窗口(&O)'
    try { $openItem.Font = New-Object System.Drawing.Font($openItem.Font, [System.Drawing.FontStyle]::Bold) } catch { }
    $openItem.Add_Click({ try { [void](Show-BcUiWindowFromTray -Window $script:UiWindow -State $script:UiState) } catch { try { Write-BcLog ('tray open error: ' + $_.Exception.Message) } catch { } } })
    $exitItem = New-Object System.Windows.Forms.ToolStripMenuItem
    $exitItem.Text = '退出程序(&X)'
    $exitItem.Add_Click({ try { [void](Request-BcUiExit -Window $script:UiWindow -State $script:UiState) } catch { try { Write-BcLog ('tray exit error: ' + $_.Exception.Message) } catch { } } })
    [void]$menu.Items.Add($openItem)
    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    [void]$menu.Items.Add($exitItem)
    $ni = New-Object System.Windows.Forms.NotifyIcon
    $ni.Icon = $iconInfo.Icon
    $ni.Text = '机械盘加速'
    $ni.ContextMenuStrip = $menu
    $ni.Add_DoubleClick({ try { [void](Show-BcUiWindowFromTray -Window $script:UiWindow -State $script:UiState) } catch { try { Write-BcLog ('tray double-click error: ' + $_.Exception.Message) } catch { } } })
    $ni.Visible = $true
    $controller = [pscustomobject]@{
        NotifyIcon = $ni
        Menu = $menu
        OpenItem = $openItem
        ExitItem = $exitItem
        Icon = $iconInfo.Icon
        IconHandle = $iconInfo.Handle
    }
    $State.Tray = $controller
    try { Write-BcLog 'ui tray icon created' } catch { }
    return $controller
}

function Hide-BcUiWindowToTray {
    param($Window, $State)
    if ($null -eq $Window -or $null -eq $State) { return $false }
    if ($null -eq $State.Tray) { return $false }
    try {
        $State.TrayHidden = $true
        try { [void](Save-BcUiWindowBounds -Window $Window -Settings $script:BcUiSettings) } catch { }
        if ($Window.IsVisible) { $Window.Hide() }
        try { Write-BcLog 'ui hidden to tray' } catch { }
        if (-not [bool]$State.TrayHintShown -and $null -ne $State.Tray.NotifyIcon) {
            $State.TrayHintShown = $true
            try { $State.Tray.NotifyIcon.ShowBalloonTip(2500, '机械盘加速', '已最小化到托盘，仍在后台运行；双击托盘图标可再次打开，右键菜单可退出程序。', [System.Windows.Forms.ToolTipIcon]::Info) } catch { }
        }
        return $true
    } catch {
        try { Write-BcLog ('hide to tray error: ' + $_.Exception.Message) } catch { }
        return $false
    }
}

function Show-BcUiWindowFromTray {
    param($Window, $State)
    if ($null -eq $Window -or $null -eq $State) { return $false }
    try {
        if (-not $Window.IsVisible) { $Window.Show() }
        if ($Window.WindowState -eq [System.Windows.WindowState]::Minimized) { $Window.WindowState = [System.Windows.WindowState]::Normal }
        $State.TrayHidden = $false
        try { [void]$Window.Activate() } catch { }
        try { $Window.Topmost = $true; $Window.Topmost = $false } catch { }
        try { [void]$Window.Focus() } catch { }
        try { Write-BcLog 'ui restored from tray' } catch { }
        try { if ($null -ne $State.Monitor -and $null -ne $State.Monitor.Sync) { $State.Monitor.Sync['RefreshRequested'] = $true } } catch { }
        return $true
    } catch {
        try { Write-BcLog ('restore from tray error: ' + $_.Exception.Message) } catch { }
        return $false
    }
}

function Request-BcUiExit {
    param($Window, $State)
    if ($null -eq $Window -or $null -eq $State) { return $false }
    $State.ExitRequested = $true
    try { Write-BcLog 'ui exit requested (tray)' } catch { }
    try { $Window.Close() } catch {
        try { Write-BcLog ('exit close error: ' + $_.Exception.Message) } catch { }
        return $false
    }
    return $true
}

function Remove-BcUiTrayController {
    param($State)
    if ($null -eq $State) { return }
    $tray = $null
    try { $tray = $State.Tray } catch { $tray = $null }
    try { $State.Tray = $null } catch { }
    if ($null -eq $tray) { return }
    try { if ($null -ne $tray.NotifyIcon) { $tray.NotifyIcon.Visible = $false } } catch { }
    try { if ($null -ne $tray.NotifyIcon) { $tray.NotifyIcon.ContextMenuStrip = $null } } catch { }
    try { if ($null -ne $tray.NotifyIcon) { $tray.NotifyIcon.Dispose() } } catch { }
    try { if ($null -ne $tray.Menu) { $tray.Menu.Dispose() } } catch { }
    try { if ($null -ne $tray.Icon) { $tray.Icon.Dispose() } } catch { }
    try {
        if ($null -ne $tray.IconHandle -and [IntPtr]::Zero -ne [IntPtr]$tray.IconHandle) {
            [void][BcUiTrayNative]::DestroyIcon([IntPtr]$tray.IconHandle)
        }
    } catch { }
}

function Invoke-BcUiTrayActivationPoll {
    param($State)
    if ($null -eq $State) { return $false }
    $ev = $null
    try { $ev = $State.ActivateEvent } catch { $ev = $null }
    if ($null -eq $ev) { return $false }
    try {
        if ($ev.WaitOne(0)) {
            try { Write-BcLog 'ui activation requested by second instance' } catch { }
            return (Show-BcUiWindowFromTray -Window $script:UiWindow -State $State)
        }
    } catch { }
    return $false
}

function Invoke-BcUiMainWindowClosing {
    # M4 + tray: closing never stops or kills a running job. With a tray icon the
    # close button / Alt+F4 hides the window instead (background job and monitor
    # keep running); only the tray menu's exit sets ExitRequested and really closes.
    param($Sender, $EventArgs, $State)
    try {
        $st = $State
        if ($null -eq $st) {
            if ($null -ne $EventArgs) { $EventArgs.Cancel = $true }
            return
        }
        $exitNow = [bool]$st.ExitRequested
        $hasTray = ($null -ne $st.Tray)
        if ($exitNow -or -not $hasTray) {
            if ($null -ne $script:ActiveJob -and -not [bool]$st.SessionEnding) {
                $job = $script:ActiveJob
                $msg = '后台任务（' + (Get-BcUiJobTitle -Kind ([string]$job.Kind)) + '）仍在运行。' + [Environment]::NewLine + [Environment]::NewLine + '退出界面不会终止后台任务，任务会继续执行并写入日志。' + [Environment]::NewLine + '确定要退出程序吗？'
                $ans = $null
                $confirm = $null
                try { $confirm = $script:BcUiExitConfirmHandler } catch { $confirm = $null }
                if ($null -ne $confirm) { $ans = & $confirm $msg }
                else { $ans = Show-BcMessageBox -Message $msg -Title '机械盘加速' -Buttons 'YesNo' -Icon 'Question' }
                if ($ans -ne [System.Windows.MessageBoxResult]::Yes) {
                    if ($null -ne $EventArgs) { $EventArgs.Cancel = $true }
                    $st.ExitRequested = $false
                    return
                }
                try { Write-BcLog ("ui closing while job active id=" + [string]$job.Id) } catch { }
            }
            return
        }
        if ($null -ne $EventArgs) { $EventArgs.Cancel = $true }
        try { [void](Hide-BcUiWindowToTray -Window $Sender -State $st) }
        catch { try { Write-BcLog ("hide to tray error: " + $_.Exception.Message) } catch { } }
    } catch {
        try { Write-BcLog ("ui closing error: " + $_.Exception.Message) } catch { }
        if ($null -ne $EventArgs) { $EventArgs.Cancel = $true }
    }
}

function Start-BcUiApp {
    param($Window, [string]$LibDir = '')
    if ($null -eq $Window) { throw 'Start-BcUiApp 需要主窗口实例。' }
    if ([string]::IsNullOrWhiteSpace($LibDir)) { $LibDir = $script:BcUiAppLibDir }
    $script:BcUiAppRoot = Split-Path -Parent $LibDir
    $script:ActiveJob = $null
    $script:UiWindow = $Window
    $script:Window = $Window

    $settings = $null
    try { $settings = Read-BcUiSettings } catch { $settings = $null }
    if ($null -eq $settings) { $settings = Get-BcDefaultUiSettings }
    $script:BcUiSettings = $settings
    try { if (Get-Command Register-BcTaskWizardDialog -ErrorAction SilentlyContinue) { Register-BcTaskWizardDialog } } catch { }
    foreach ($preloadName in @('Start-BcWizardXamlPreload', 'Start-BcOptionsXamlPreload')) {
        try { if (Get-Command $preloadName -ErrorAction SilentlyContinue) { & $preloadName } } catch { }
    }
    $winSec = 120
    try { $cand = [int]$settings.ChartWindowSeconds; if (@(60, 120, 300) -contains $cand) { $winSec = $cand } } catch { }
    $intervalMs = 1000
    try { $cand = [int]$settings.SampleIntervalMs; if ($cand -ge 250 -and $cand -le 10000) { $intervalMs = $cand } } catch { }
    $state = New-BcUiAppState -ChartWindowSeconds $winSec -SampleIntervalMs $intervalMs
    $script:UiState = $state
    # Tray: a second launch signals this named event so the hidden window comes back.
    try { $state.ActivateEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Global\BlockCacheUiActivate') }
    catch { $state.ActivateEvent = $null; try { Write-BcLog ("ui activate event failed: " + $_.Exception.Message) } catch { } }
    try { [void](New-BcUiTrayController -Window $Window -State $state) }
    catch { $state.Tray = $null; try { Write-BcLog ("ui tray init failed: " + $_.Exception.Message) } catch { } }
    # Windows shutdown/logoff must never be blocked by hide-to-tray or the job prompt.
    try {
        $appCur = [System.Windows.Application]::Current
        if ($null -ne $appCur) {
            $appCur.Add_SessionEnding({
                try {
                    $st = $script:UiState
                    if ($null -ne $st) { $st.SessionEnding = $true; $st.ExitRequested = $true }
                } catch { }
            })
        }
    } catch { }
    # C-1: wire the capacity panel handlers early so BtnEditCapacity always has
    # its single click binding (the generic button loop below skips that button).
    try { Register-BcCapacityUiEvents -Window $Window } catch { }

    # Time window selector (XAML order: 60 / 120 / 300 seconds).
    $cmb = Get-BcUiNamedControl -Window $Window -Name 'CmbTimeWindow'
    if ($null -ne $cmb) {
        $idx = 1
        if ($winSec -eq 60) { $idx = 0 } elseif ($winSec -eq 300) { $idx = 2 }
        try { $cmb.SelectedIndex = $idx } catch { }
        $cmb.Add_SelectionChanged({
            try {
                if ([bool]$script:BcUiApplyingOptions) { return }
                $st = $script:UiState
                if ($null -eq $st) { return }
                $c = Get-BcUiNamedControl -Window $script:UiWindow -Name 'CmbTimeWindow'
                if ($null -eq $c) { return }
                $sec = Get-BcUiWindowSecondsForIndex -Index ([int]$c.SelectedIndex)
                $st.ChartWindowSeconds = $sec
                $w = [int]$sec
                while ($st.HitPoints.Count -gt $w) { $st.HitPoints.RemoveAt(0) }
                while ($st.ReadPoints.Count -gt $w) { $st.ReadPoints.RemoveAt(0) }
                while ($st.WritePoints.Count -gt $w) { $st.WritePoints.RemoveAt(0) }
                $c1 = Get-BcUiNamedControl -Window $script:UiWindow -Name 'CanvasHitChart'
                $c2 = Get-BcUiNamedControl -Window $script:UiWindow -Name 'CanvasThroughputChart'
                if ($null -ne $c1) { Update-BcHitChart -Canvas $c1 -Points ($st.HitPoints.ToArray()) -WindowSeconds $w -YMax 100.0 }
                if ($null -ne $c2) { Update-BcThroughputChart -Canvas $c2 -ReadPoints ($st.ReadPoints.ToArray()) -WritePoints ($st.WritePoints.ToArray()) -WindowSeconds $w -YMax 0.0 }
                if ($null -ne $st.LastProcessedSample) {
                    [void](Update-BcMainUi -Window $script:UiWindow -Snapshot $st.LastSnapshot -Sample $st.LastProcessedSample -Prev $st.LastProcessedSample -State $st)
                }
            } catch { try { Write-BcLog ("time window change error: " + $_.Exception.Message) } catch { } }
        })
    }

    # Button bindings (all flow logic lives in ui-app, controls only route actions).
    $buttons = @(
        @{ Name = 'BtnNewTask'; Action = 'New' },
        @{ Name = 'BtnEditCapacity'; Action = 'EditCapacity' },
        @{ Name = 'BtnDeleteTask'; Action = 'Delete' },
        @{ Name = 'BtnStartResume'; Action = 'StartResume' },
        @{ Name = 'BtnStop'; Action = 'Stop' },
        @{ Name = 'BtnClearCache'; Action = 'ClearCache' },
        @{ Name = 'BtnResetStats'; Action = 'ResetStats' },
        @{ Name = 'BtnRefresh'; Action = 'Refresh' },
        @{ Name = 'BtnOptions'; Action = 'Options' },
        @{ Name = 'BtnLogs'; Action = 'Logs' },
        @{ Name = 'BtnAbout'; Action = 'About' },
        @{ Name = 'BtnRebootNow'; Action = 'RebootNow' },
        @{ Name = 'BtnRebootLater'; Action = 'RebootLater' },
        @{ Name = 'BtnUpdateDriver'; Action = 'UpdateDriver' },
        @{ Name = 'BtnOpenCacheFolder'; Action = 'OpenCacheFolder' },
        @{ Name = 'BtnOpenLogs'; Action = 'Logs' }
    )
    foreach ($b in $buttons) {
        $btn = Get-BcUiNamedControl -Window $Window -Name ([string]$b.Name)
        if ($null -eq $btn) { continue }
        # C-1: BtnEditCapacity is bound once by Register-BcCapacityUiEvents (which
        # is also all an XAML-only window has); adding a second click handler here
        # would open the editor twice per real click.
        if ([string]$b.Name -eq 'BtnEditCapacity') { continue }
        $ActionName = [string]$b.Action
        $btn.Add_Click({ param($sender, $e) Invoke-BcUiAction -Action $ActionName }.GetNewClosure())
    }

    Register-BcUiWindowKeyDown -Window $Window

    $Window.Add_SizeChanged({
        try {
            $st = $script:UiState
            if ($null -eq $st) { return }
            $w = [int]$st.ChartWindowSeconds
            $c1 = Get-BcUiNamedControl -Window $script:UiWindow -Name 'CanvasHitChart'
            $c2 = Get-BcUiNamedControl -Window $script:UiWindow -Name 'CanvasThroughputChart'
            if ($null -ne $c1) { Update-BcHitChart -Canvas $c1 -Points ($st.HitPoints.ToArray()) -WindowSeconds $w -YMax 100.0 }
            if ($null -ne $c2) { Update-BcThroughputChart -Canvas $c2 -ReadPoints ($st.ReadPoints.ToArray()) -WritePoints ($st.WritePoints.ToArray()) -WindowSeconds $w -YMax 0.0 }
        } catch { try { Write-BcLog ("chart resize error: " + $_.Exception.Message) } catch { } }
    })

    # M4 + tray: see Invoke-BcUiMainWindowClosing (close hides to tray; tray exit closes).
    $Window.Add_Closing({
        param($sender, $e)
        Invoke-BcUiMainWindowClosing -Sender $sender -EventArgs $e -State $script:UiState
    })

    $Window.Add_Closed({
        try {
            $st = $script:UiState
            try { $f = $script:UiExitFrame; if ($null -ne $f) { $f.Continue = $false } } catch { }
            try { Remove-BcUiTrayController -State $st } catch { }
            if ($null -ne $st) { [void](Stop-BcUiMonitorOnExit -State $st) }
            try { [void](Save-BcUiWindowBounds -Window $script:UiWindow -Settings $script:BcUiSettings) } catch { }
            try { Invoke-BcUiRetiredTaskCleanup } catch { }
        } catch { try { Write-BcLog ("ui closed cleanup error: " + $_.Exception.Message) } catch { } }
    })

    # Initial frame (skeleton) before the sampler has produced its first snapshot.
    try { [void](Update-BcMainUi -Window $Window -Snapshot $null -Sample $null -Prev $null -State $state -SnapshotError '') } catch { try { Write-BcLog ("initial ui paint failed: " + $_.Exception.Message) } catch { } }

    # Start the background sampler.
    try {
        $mon = Start-BcUiMonitor -LibDir $LibDir -IntervalMs $intervalMs -SnapshotTicks 20
        $state.Monitor = $mon
        $script:Monitor = $mon
        try { if ($null -ne $mon -and $null -ne $mon.Sync) { $mon.Sync['RefreshRequested'] = $true } } catch { }
    } catch {
        $state.SnapshotError = '启动后台状态监控失败：' + $_.Exception.Message
        try { Write-BcLog ("ui monitor start failed: " + $_.Exception.Message) } catch { }
    }
    try { [void](Update-BcMainUi -Window $Window -Snapshot $state.LastSnapshot -Sample $null -Prev $null -State $state -SnapshotError $state.SnapshotError) } catch { }

    # Polling timer (UI thread only reads precomputed sync state; never blocks on monitor stop).
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(250)
    $timer.Add_Tick({ try { Invoke-BcUiTimerTick -Window $script:UiWindow -State $script:UiState } catch { try { Write-BcLog ("ui timer error: " + $_.Exception.Message) } catch { } } })
    $state.Timer = $timer

    $Window.Add_Loaded({
        try {
            $st = $script:UiState
            if ($null -eq $st) { return }
            if ($null -ne $st.Timer) { $st.Timer.Start() }
            if ($null -ne $st.Monitor) {
                try { if ($null -ne $st.Monitor.Sync) { $st.Monitor.Sync['RefreshRequested'] = $true } } catch { }
            }
            Invoke-BcUiTimerTick -Window $script:UiWindow -State $st
        } catch { try { Write-BcLog ("ui loaded error: " + $_.Exception.Message) } catch { } }
    })

    $showError = $null
    $frame = $null
    try { [void](Restore-BcUiWindowBounds -Window $Window -Settings $settings) } catch { }
    try {
        try { Write-BcLog ("ui window show; log=" + [string]$script:UiLogPath) } catch { }
        # Not ShowDialog: WPF's ShowDialog returns as soon as the window is hidden, which
        # would end the app when the user closes it to the tray. Show() + DispatcherFrame
        # keeps pumping messages (job updates, tray clicks) until the window is really closed.
        $frame = New-Object System.Windows.Threading.DispatcherFrame
        $script:UiExitFrame = $frame
        if (-not $Window.IsVisible) { [void]$Window.Show() }
        if (-not $Window.IsVisible) { throw '主窗口未能显示。' }
        [System.Windows.Threading.Dispatcher]::PushFrame($frame)
    } catch {
        $showError = $_
    } finally {
        $script:UiExitFrame = $null
        try { Remove-BcUiTrayController -State $state } catch { }
        try { if ($null -ne $state.ActivateEvent) { $state.ActivateEvent.Dispose() } } catch { }
        $state.ActivateEvent = $null
        try { Invoke-BcUiRetiredTaskCleanup } catch { }
        $stopTask = Stop-BcUiMonitorOnExit -State $state
        if ($null -ne $stopTask) {
            try {
                $finished = Complete-BcMonitorStopTask -StopTask $stopTask
                if (-not $finished) { try { Write-BcLog 'monitor stop still running in background; UI exit does not block' } catch { } }
                elseif (-not [string]::IsNullOrEmpty([string]$stopTask.Error)) { try { Write-BcLog ("monitor stop error: " + [string]$stopTask.Error) } catch { } }
                else { try { Write-BcLog 'monitor stopped' } catch { } }
            } catch { try { Write-BcLog ("monitor stop completion failed: " + $_.Exception.Message) } catch { } }
        }
    }
    if ($null -ne $showError) { throw $showError }
    return $state
}
