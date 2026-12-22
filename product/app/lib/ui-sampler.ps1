#requires -Version 5.1
# ui-sampler.ps1 — 后台采样/快照监视器（Task 3）
# 所有驱动/磁盘/WMI/文件 helper 调用都在后台 runspace 中执行并带 try/catch，
# UI 线程只读取由 [hashtable]::Synchronized 保护的快照，绝不阻塞在 IOCTL/WMI 上。
# 测试可通过传入 fake LibDir 完全隔离真实驱动、服务与 ProgramData。

function Get-BcSampleFromMonitor {
    param($Sync)
    if ($null -eq $Sync) { return $null }
    try {
        if ($Sync -is [System.Collections.IDictionary]) {
            if (-not $Sync.Contains('LatestSample')) { return $null }
            return $Sync['LatestSample']
        }
        $prop = $Sync.PSObject.Properties['LatestSample']
        if ($null -eq $prop) { return $null }
        return $prop.Value
    } catch {
        return $null
    }
}

function Start-BcUiMonitor {
    param(
        [string]$LibDir,
        [int]$IntervalMs = 500,
        [int]$SnapshotTicks = 20
    )

    $libPath = ''
    try {
        if ([string]::IsNullOrWhiteSpace($LibDir)) { throw '未指定 lib 目录。' }
        if (-not (Test-Path -LiteralPath $LibDir -PathType Container)) { throw ('找不到 lib 目录：' + $LibDir) }
        $libPath = (Resolve-Path -LiteralPath $LibDir -ErrorAction Stop).ProviderPath
        $required = @('common.ps1', 'disks.ps1', 'driverctl.ps1', 'resize.ps1', 'ui-state.ps1')
        foreach ($name in $required) {
            $candidate = Join-Path $libPath $name
            if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                throw ('缺少依赖文件：' + $name)
            }
        }
    } catch {
        throw ('无法启动 UI 监视器：' + $_.Exception.Message)
    }

    if ($IntervalMs -lt 20) { $IntervalMs = 20 }
    if ($SnapshotTicks -lt 0) { $SnapshotTicks = 0 }

    $sync = [hashtable]::Synchronized(@{
        Stop = $false
        LatestSample = $null
        LatestSnapshot = $null
        SampleTime = $null
        SnapshotTime = $null
        LastError = ''
        LastErrorTime = $null
        RefreshRequested = $false
    })

    $worker = @'
param($Sync, $LibDir, $IntervalMs, $SnapshotTicks)
$ErrorActionPreference = 'Stop'

function Get-BcMonitorValue {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function ConvertTo-BcMonitorUInt64 {
    param($Value)
    if ($null -eq $Value) { return [uint64]0 }
    try {
        if ($Value -is [uint64]) { return $Value }
        return [Convert]::ToUInt64($Value)
    } catch {
        return [uint64]0
    }
}

function New-BcMonitorGapSample {
    return [pscustomobject]@{
        Ready = $false
        VolumeId = -1
        TotalBytes = [uint64]0
        UsedBytes = [uint64]0
        TotalBlocks = [uint32]0
        BlockSize = [uint32]0
        ReadCount = [uint64]0
        ReadHitCount = [uint64]0
        ReadMissCount = [uint64]0
        ReadBytes = [uint64]0
        ReadHitBytes = [uint64]0
        WriteCount = [uint64]0
        WriteBytes = [uint64]0
        FlushCount = [uint64]0
        InvalidatedBlocks = [uint64]0
        L2Errors = [uint64]0
        BypassCount = [uint64]0
        L2ReadCount = [uint64]0
        L2WriteCount = [uint64]0
        L2PopulateCount = [uint64]0
        Stats = $null
        L2 = $null
        Time = [datetime]::UtcNow
        Error = ''
    }
}

function Get-BcMonitorSample {
    $found = Find-BcReadyL2Volume
    $l2 = $null
    if ($null -ne $found) {
        $arr = @($found)
        if ($arr.Count -gt 0) { $l2 = $arr[0] }
    }
    if ($null -eq $l2) {
        return (New-BcMonitorGapSample)
    }
    $volumeId = 0
    $rawVol = Get-BcMonitorValue -Object $l2 -Name 'VolumeId'
    if ($null -ne $rawVol) {
        try { $volumeId = [int]$rawVol } catch { $volumeId = 0 }
    }
    $stats = Get-BcVolumeStats -VolumeId $volumeId
    if ($null -eq $stats) { throw 'Get-BcVolumeStats 返回空。' }
    $totalBlocks64 = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $l2 -Name 'TotalBlocks')
    $blockSize64 = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $l2 -Name 'BlockSize')
    return [pscustomobject]@{
        Ready = $true
        VolumeId = $volumeId
        TotalBytes = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $l2 -Name 'TotalBytes')
        UsedBytes = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $l2 -Name 'UsedBytes')
        TotalBlocks = [uint32]$totalBlocks64
        BlockSize = [uint32]$blockSize64
        ReadCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'ReadCount')
        ReadHitCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'ReadHitCount')
        ReadMissCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'ReadMissCount')
        ReadBytes = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'ReadBytes')
        ReadHitBytes = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'ReadHitBytes')
        WriteCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'WriteCount')
        WriteBytes = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'WriteBytes')
        FlushCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'FlushCount')
        InvalidatedBlocks = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'InvalidatedBlocks')
        L2Errors = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'L2Errors')
        BypassCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'BypassCount')
        L2ReadCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'L2ReadCount')
        L2WriteCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'L2WriteCount')
        L2PopulateCount = ConvertTo-BcMonitorUInt64 (Get-BcMonitorValue -Object $stats -Name 'L2PopulateCount')
        Stats = $stats
        L2 = $l2
        Time = [datetime]::UtcNow
        Error = ''
    }
}

try {
    . (Join-Path $LibDir 'common.ps1')
    . (Join-Path $LibDir 'disks.ps1')
    . (Join-Path $LibDir 'driverctl.ps1')
    . (Join-Path $LibDir 'resize.ps1')
    . (Join-Path $LibDir 'ui-state.ps1')
} catch {
    try {
        $Sync['LastError'] = '加载监视器模块失败：' + $_.Exception.Message
        $Sync['LastErrorTime'] = [datetime]::UtcNow
        $Sync['Stop'] = $true
    } catch { }
    return
}

$tick = 0
$snapshotError = ''
$snapshotErrorTime = $null
while (-not [bool]$Sync['Stop']) {
    $tickStart = [datetime]::UtcNow
    $needSnapshot = $false
    if ($tick -eq 0) { $needSnapshot = $true }
    elseif ($SnapshotTicks -le 0) { $needSnapshot = $true }
    elseif (($tick % $SnapshotTicks) -eq 0) { $needSnapshot = $true }
    if ([bool]$Sync['RefreshRequested']) {
        $needSnapshot = $true
        $Sync['RefreshRequested'] = $false
    }

    $sample = $null
    $sampleError = ''
    $sampleErrorTime = $null
    try {
        $sample = Get-BcMonitorSample
    } catch {
        $sampleError = $_.Exception.Message
    }
    if ($null -eq $sample) {
        $sample = New-BcMonitorGapSample
        if ([string]::IsNullOrEmpty($sampleError)) { $sampleError = '采样失败。' }
    }
    if (-not [string]::IsNullOrEmpty($sampleError)) {
        $sampleErrorTime = [datetime]::UtcNow
    }
    $Sync['LatestSample'] = $sample
    $Sync['SampleTime'] = $sample.Time

    if ($needSnapshot -and -not [bool]$Sync['Stop']) {
        try {
            $snap = Get-BcUiSnapshot
            if ($null -ne $snap) {
                $Sync['LatestSnapshot'] = $snap
                $Sync['SnapshotTime'] = [datetime]::UtcNow
                $snapshotError = ''
                $snapshotErrorTime = $null
            } else {
                $snapshotError = '刷新快照失败：返回空。'
                $snapshotErrorTime = [datetime]::UtcNow
            }
        } catch {
            $snapshotError = '刷新快照失败：' + $_.Exception.Message
            $snapshotErrorTime = [datetime]::UtcNow
        }
    }

    # 采样错误与快照错误分开维护：仅非空快照成功时清快照错误；
    # 合并发布时本次采样错误优先，否则保留最近一次快照错误，两者皆空才清空。
    if (-not [string]::IsNullOrEmpty($sampleError)) {
        $Sync['LastError'] = [string]$sampleError
        $Sync['LastErrorTime'] = $sampleErrorTime
    } elseif (-not [string]::IsNullOrEmpty($snapshotError)) {
        $Sync['LastError'] = [string]$snapshotError
        $Sync['LastErrorTime'] = $snapshotErrorTime
    } else {
        $Sync['LastError'] = ''
        $Sync['LastErrorTime'] = $null
    }

    $tick++
    $elapsed = ([datetime]::UtcNow - $tickStart).TotalMilliseconds
    $remaining = [int]($IntervalMs - $elapsed)
    if ($remaining -gt 0) {
        $slept = 0
        while ($slept -lt $remaining -and -not [bool]$Sync['Stop']) {
            $slice = [Math]::Min(40, $remaining - $slept)
            if ($slice -lt 1) { $slice = 1 }
            Start-Sleep -Milliseconds $slice
            $slept += $slice
        }
    }
}
'@

    $runspace = $null
    $ps = $null
    $handle = $null
    try {
        $runspace = [runspacefactory]::CreateRunspace()
        $runspace.ApartmentState = [System.Threading.ApartmentState]::MTA
        $runspace.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::ReuseThread
        $runspace.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $runspace
        [void]$ps.AddScript($worker)
        [void]$ps.AddArgument($sync)
        [void]$ps.AddArgument($libPath)
        [void]$ps.AddArgument([int]$IntervalMs)
        [void]$ps.AddArgument([int]$SnapshotTicks)
        $handle = $ps.BeginInvoke()
    } catch {
        $message = $_.Exception.Message
        try { if ($null -ne $ps) { $ps.Dispose() } } catch { }
        try { if ($null -ne $runspace) { $runspace.Close(); $runspace.Dispose() } } catch { }
        throw ('无法启动 UI 监视器：' + $message)
    }

    $monitor = [pscustomobject]@{
        Sync = $sync
        Handle = $handle
        PowerShell = $ps
        Runspace = $runspace
        Stopped = $false
    }
    $monitor | Add-Member -MemberType ScriptMethod -Name RefreshNow -Value {
        $s = $this.Sync
        if ($null -eq $s) { return }
        try { $s['RefreshRequested'] = $true } catch { }
    }
    $monitor | Add-Member -MemberType ScriptMethod -Name Stop -Value {
        $s = $this.Sync
        if ($null -ne $s) { try { $s['Stop'] = $true } catch { } }
        if ([bool]$this.Stopped) { return }
        $async = $this.Handle
        $psLocal = $this.PowerShell
        $rsLocal = $this.Runspace
        if ($null -ne $async) {
            try {
                if (-not $async.IsCompleted) { [void]$async.AsyncWaitHandle.WaitOne(1200) }
            } catch { }
        }
        if ($null -ne $psLocal) {
            try {
                if ($null -ne $async -and -not $async.IsCompleted) { $psLocal.Stop() }
            } catch { }
            try { $psLocal.Dispose() } catch { }
        }
        if ($null -ne $rsLocal) {
            try { $rsLocal.Close() } catch { }
            try { $rsLocal.Dispose() } catch { }
        }
        $this.PowerShell = $null
        $this.Runspace = $null
        $this.Handle = $null
        $this.Stopped = $true
    }
    return $monitor
}

# 兼容嵌套作用域 dot-source：公开函数同时发布到 script 作用域（不污染 global）。
foreach ($__bcUiSamplerPublic in @('Start-BcUiMonitor', 'Get-BcSampleFromMonitor')) {
    $__bcUiSamplerCmd = Get-Command -Name $__bcUiSamplerPublic -CommandType Function -ErrorAction SilentlyContinue
    if ($null -ne $__bcUiSamplerCmd) {
        Set-Item -Path ('function:script:' + $__bcUiSamplerPublic) -Value $__bcUiSamplerCmd.ScriptBlock
    }
}
Remove-Variable -Name __bcUiSamplerPublic, __bcUiSamplerCmd -ErrorAction SilentlyContinue
