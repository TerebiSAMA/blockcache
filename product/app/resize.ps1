param(
    [int64]$CacheBytes = 0,
    [switch]$Recover,
    [string]$JobId = ''
)

$ErrorActionPreference = 'Stop'

$script:ResizeAppDir = $PSScriptRoot
$script:ResizeLibDir = Join-Path $script:ResizeAppDir 'lib'
# 调整容量 journal 固定为 BlockCache\resize-journal.json；读写与校验由 lib\resize.ps1 提供。
# 运行中停止 L2 由 lib/cachefile.ps1 的 Stop-BcL2ViaChild 子进程（stop.ps1 -CloseOnly）完成，本脚本不直接调用 stop.ps1。
. (Join-Path $script:ResizeLibDir 'common.ps1')
. (Join-Path $script:ResizeLibDir 'disks.ps1')
. (Join-Path $script:ResizeLibDir 'driverctl.ps1')
. (Join-Path $script:ResizeLibDir 'cachefile.ps1')
. (Join-Path $script:ResizeLibDir 'resize.ps1')

function ConvertTo-BcResizeWin32Path {
    param([string]$Path)
    $p = ([string]$Path).Trim()
    if ($p.StartsWith('\??\')) { $p = $p.Substring(4) }
    return $p
}

function ConvertTo-BcResizeDevicePath {
    param([string]$Path)
    $p = ([string]$Path).Trim()
    if (-not $p.StartsWith('\??\')) { $p = '\??\' + $p }
    return $p
}

function ConvertTo-BcResizeLetter {
    param([string]$Value)
    $s = ([string]$Value).Trim().TrimEnd(':').ToUpperInvariant()
    if ($s -notmatch '^[A-Z]$') { throw "盘符无效：$Value。" }
    return $s
}

function ConvertTo-BcResizeCanonicalCachePath {
    param([string]$Path)
    $p = ConvertTo-BcResizeWin32Path $Path
    if ($p -notmatch '^[A-Za-z]:\\blockcache\.bin$') {
        throw "缓存文件路径无效：$Path（必须为 <盘符>:\blockcache.bin）。"
    }
    return ($p.Substring(0, 1).ToUpperInvariant() + $p.Substring(1))
}

function Copy-BcResizeStateWithLayout {
    param($State, $Layout, [string]$JobId)
    $copy = $State | ConvertTo-Json -Depth 20 | ConvertFrom-Json
    $copy | Add-Member -NotePropertyName cacheDataBytes -NotePropertyValue ([int64]$Layout.DataBytes) -Force
    $copy | Add-Member -NotePropertyName cacheFileBytes -NotePropertyValue ([int64]$Layout.FileBytes) -Force
    $copy | Add-Member -NotePropertyName cacheBlocks -NotePropertyValue ([int64]$Layout.Blocks) -Force
    $copy | Add-Member -NotePropertyName cacheLayoutVersion -NotePropertyValue ([int]3) -Force
    $copy | Add-Member -NotePropertyName cacheIndexBytes -NotePropertyValue ([int64]$Layout.IndexBytes) -Force
    $copy | Add-Member -NotePropertyName cacheDataOffset -NotePropertyValue ([int64]$Layout.DataOffset) -Force
    $copy | Add-Member -NotePropertyName jobId -NotePropertyValue $JobId -Force
    return $copy
}

function New-BcResizeOutcome {
    param(
        [bool]$Ok,
        [string]$Message = '',
        [string]$Error = '',
        [int64]$Capacity = 0,
        [int64]$Blocks = 0
    )
    return [pscustomobject][ordered]@{
        Ok = $Ok
        Message = $Message
        Error = $Error
        Capacity = [int64]$Capacity
        Blocks = [int64]$Blocks
    }
}

function Get-BcResizeVolumeContext {
    param(
        [string]$CacheLetter,
        [string]$TargetLetter,
        [int]$CacheDiskNumber
    )
    $cacheVol = $null
    try { $cacheVol = Get-Volume -DriveLetter $CacheLetter } catch { throw ("无法读取缓存卷 ${CacheLetter}: 的信息：" + $_.Exception.Message) }
    if ($null -eq $cacheVol) { throw "找不到缓存卷 ${CacheLetter}:，无法调整容量。" }
    $targetVol = $null
    try { $targetVol = Get-Volume -DriveLetter $TargetLetter } catch { throw ("无法读取目标卷 ${TargetLetter}: 的信息：" + $_.Exception.Message) }
    if ($null -eq $targetVol) { throw "找不到目标卷 ${TargetLetter}:，无法调整容量。" }
    foreach ($pair in @(@('缓存卷', $cacheVol), @('目标卷', $targetVol))) {
        $label = [string]$pair[0]
        $vol = $pair[1]
        if ([string]$vol.HealthStatus -ne 'Healthy') { throw "$label $($vol.DriveLetter) 健康状态为 $($vol.HealthStatus)，不能调整容量。" }
        if ($vol.PSObject.Properties['IsReadOnly'] -and [bool]$vol.IsReadOnly) { throw "$label $($vol.DriveLetter) 处于只读状态，不能调整容量。" }
        if ([string]$vol.DriveType -eq 'CD-ROM') { throw "$label $($vol.DriveLetter) 不是可写数据卷，不能调整容量。" }
        if ([string]::IsNullOrWhiteSpace([string]$vol.FileSystem)) { throw "$label $($vol.DriveLetter) 未检测到可识别的文件系统。" }
        if ($null -eq $vol.SizeRemaining) { throw "$label $($vol.DriveLetter) 缺少可用空间信息 SizeRemaining。" }
        if ($null -eq $vol.Size -or [int64]$vol.Size -le 0) { throw "$label $($vol.DriveLetter) 卷容量无效。" }
    }
    $disk = $null
    try { $disk = Get-Disk -Number $CacheDiskNumber } catch { throw ("无法读取缓存磁盘编号 $CacheDiskNumber 的信息：" + $_.Exception.Message) }
    if ($null -eq $disk) { throw "找不到缓存卷所在的磁盘编号 $CacheDiskNumber。" }
    if ([bool]$disk.IsOffline) { throw "缓存磁盘 $CacheDiskNumber 处于离线状态，不能调整容量。" }
    if ([bool]$disk.IsReadOnly) { throw "缓存磁盘 $CacheDiskNumber 处于只读状态，不能调整容量。" }
    if ([bool]$disk.IsBoot) { throw "缓存磁盘 $CacheDiskNumber 是系统启动盘，不能作为缓存盘调整容量。" }
    if ([bool]$disk.IsSystem) { throw "缓存磁盘 $CacheDiskNumber 是系统盘，不能作为缓存盘调整容量。" }
    return [pscustomobject]@{
        CacheVolume = $cacheVol
        TargetVolume = $targetVol
        CacheDisk = $disk
        CacheLetter = $CacheLetter
        TargetLetter = $TargetLetter
    }
}

function Assert-BcResizeCacheContext {
    param(
        [string]$CacheLetter,
        [string]$TargetLetter,
        [int]$CacheDiskNumber
    )
    if ($CacheLetter -eq $TargetLetter) {
        throw "缓存卷 ${CacheLetter}: 与目标数据卷 ${TargetLetter}: 不能是同一个卷，无法调整容量。"
    }
    $ctx = Get-BcResizeVolumeContext -CacheLetter $CacheLetter -TargetLetter $TargetLetter -CacheDiskNumber $CacheDiskNumber
    if ([string]$ctx.CacheVolume.FileSystem -ne 'NTFS') {
        throw "缓存卷 ${CacheLetter}: 的文件系统为 $($ctx.CacheVolume.FileSystem)，仅支持 NTFS，无法调整容量。"
    }
    $actualCacheDisk = $null
    try { $actualCacheDisk = Get-BcDrivePhysicalDisk -DriveLetter $CacheLetter } catch { $actualCacheDisk = $null }
    if ($null -eq $actualCacheDisk) {
        throw "无法确定缓存卷 ${CacheLetter}: 实际所在的物理磁盘，无法校验缓存盘。"
    }
    if ([int]$actualCacheDisk -ne [int]$CacheDiskNumber) {
        throw "缓存卷 ${CacheLetter}: 实际位于磁盘 $actualCacheDisk，与状态记录的缓存磁盘编号 $CacheDiskNumber 不一致，无法调整容量。"
    }
    if (-not (Test-BcServiceExists)) {
        throw 'BlockCache 服务未安装或服务注册缺失，请先修复安装后再调整容量。'
    }
    if (-not (Test-BcFilterRegistered)) {
        throw 'BlockCache 过滤驱动未注册或缺失，请先修复安装后再调整容量。'
    }
    return $ctx
}

function Invoke-BcResizeRunningMode {
    param(
        $State,
        $OldLayout,
        $TargetLayout,
        [string]$CacheLetter,
        [string]$TargetLetter,
        [string]$CacheFilePath,
        [string]$JobId,
        $Ready = $null,
        [switch]$Recover
    )
    $RollbackLayout = $OldLayout
    $targetLayout = $TargetLayout
    $winCacheFile = ConvertTo-BcResizeWin32Path $CacheFilePath
    $deviceCachePath = ConvertTo-BcResizeDevicePath $CacheFilePath
    $attachPath = '\??\' + $TargetLetter + ':'
    $volumeId = 0
    if ($null -ne $Ready) { $volumeId = [int]$Ready.VolumeId }

    if (($null -eq $Ready) -and (-not $Recover)) {
        $m = '当前运行中的 L2 缓存未就绪，无法在线调整容量。'
        return (New-BcResizeOutcome -Ok $false -Message $m -Error $m)
    }

    if (-not $Recover) {
        try {
            Write-BcResizeJournal -JobId $JobId -Phase 'closing' -OldState $State -OldLayout $RollbackLayout -TargetLayout $targetLayout | Out-Null
        } catch {
            $jerr = $_.Exception.Message
            $m = "无法写入调整容量 journal，已中止且未修改缓存：$jerr"
            return (New-BcResizeOutcome -Ok $false -Message $m -Error $m)
        }
    }

    if ($null -ne $Ready) {
        $stoppedOk = $false
        $stopErr = ''
        try { $stoppedOk = [bool](Stop-BcL2ViaChild -VolumeId $volumeId -TimeoutMs 10000) } catch { $stopErr = $_.Exception.Message; $stoppedOk = $false }
        if (-not $stoppedOk) {
            if ($Recover) {
                $m = "恢复旧缓存布局失败：无法停止当前 L2 缓存。$stopErr"
                try { Write-BcLog ("[FAIL] " + $m) } catch { }
                return (New-BcResizeOutcome -Ok $false -Message $m -Error $m)
            }
            try { Remove-BcResizeJournal } catch { }
            $m = "无法停止当前 L2 缓存，调整容量已中止，缓存文件与状态未修改。$stopErr"
            try { Write-BcLog ("[FAIL] " + $m) } catch { }
            return (New-BcResizeOutcome -Ok $false -Message $m -Error $m)
        }
    }

    try {
        if (-not $Recover) {
            Write-BcLog "[STEP] L2 已停止，准备删除旧缓存文件。"
            Write-BcResizeJournal -JobId $JobId -Phase 'deleting' -OldState $State -OldLayout $RollbackLayout -TargetLayout $targetLayout | Out-Null
        } else {
            Write-BcLog "[STEP] 恢复模式：已停止可能存在的当前 L2，准备清理半成品并重建旧布局缓存文件。"
        }
        if (Test-Path -LiteralPath $winCacheFile) {
            Remove-Item -LiteralPath $winCacheFile -Force -ErrorAction Stop
        }
        if (-not $Recover) {
            Write-BcResizeJournal -JobId $JobId -Phase 'creating' -OldState $State -OldLayout $RollbackLayout -TargetLayout $targetLayout | Out-Null
        }
        $createdPath = New-BcL2File -DriveLetter $CacheLetter -FileBytes ([int64]$targetLayout.FileBytes)
        if ([string]::IsNullOrWhiteSpace([string]$createdPath)) { throw '创建缓存文件失败：未返回缓存文件路径。' }
        if (-not $Recover) {
            Write-BcResizeJournal -JobId $JobId -Phase 'opening' -OldState $State -OldLayout $RollbackLayout -TargetLayout $targetLayout | Out-Null
        }
        Invoke-BcAttachVolume -Path $attachPath
        Invoke-BcOpenL2 -Path $deviceCachePath
        $openedReady = $null
        try { $openedReady = Find-BcReadyL2Volume } catch { $openedReady = $null }
        $openedVolumeId = $volumeId
        if ($null -ne $openedReady) { $openedVolumeId = [int]$openedReady.VolumeId }
        $readyOk = [bool](Wait-BcL2Ready -VolumeId $openedVolumeId -Layout $targetLayout -TimeoutMs 10000)
        if (-not $readyOk) { throw '新缓存文件未通过就绪校验或等待超时（目标布局未就绪）。' }

        $newState = Copy-BcResizeStateWithLayout -State $State -Layout $targetLayout -JobId $JobId
        $newState | Add-Member -NotePropertyName status -NotePropertyValue 'running' -Force
        Set-BcState $newState
        Remove-BcResizeJournal
        $okMsg = "缓存已按新容量重建，正在重新预热；$TargetLetter 盘数据不受影响。"
        Write-BcLog $okMsg
        return (New-BcResizeOutcome -Ok $true -Message $okMsg -Capacity ([int64]$targetLayout.DataBytes) -Blocks ([int64]$targetLayout.Blocks))
    } catch {
        $primaryError = $_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($primaryError)) { $primaryError = '运行中调整容量失败。' }
        try { Write-BcLog ("[FAIL] 调整容量失败：" + $primaryError) } catch { }
        $rollbackProblems = New-Object System.Collections.Generic.List[string]
        $journalCleanupProblem = ''
        try {
            $activeNow = $null
            try { $activeNow = Find-BcReadyL2Volume } catch { $activeNow = $null }
            if ($null -ne $activeNow) {
                $rbStopOk = $false
                try { $rbStopOk = [bool](Stop-BcL2ViaChild -VolumeId ([int]$activeNow.VolumeId) -TimeoutMs 10000) } catch { $rollbackProblems.Add("无法关闭新缓存 L2：" + $_.Exception.Message) }
                if (-not $rbStopOk) { $rollbackProblems.Add('无法关闭新缓存 L2，不能安全重建旧文件。') }
            }
            if ($rollbackProblems.Count -eq 0) {
                $oldIntact = $false
                if (Test-Path -LiteralPath $winCacheFile) {
                    try {
                        $curItem = Get-Item -LiteralPath $winCacheFile -Force
                        if ($null -ne $curItem -and [int64]$curItem.Length -eq [int64]$RollbackLayout.FileBytes) { $oldIntact = $true }
                    } catch { $oldIntact = $false }
                }
                if (-not $oldIntact) {
                    if (Test-Path -LiteralPath $winCacheFile) { Remove-Item -LiteralPath $winCacheFile -Force -ErrorAction Stop }
                    $rbPath = New-BcL2File -DriveLetter $CacheLetter -FileBytes ([int64]$RollbackLayout.FileBytes)
                    if ([string]::IsNullOrWhiteSpace([string]$rbPath)) { throw '回滚重建旧缓存文件失败：未返回缓存文件路径。' }
                }
                Invoke-BcAttachVolume -Path $attachPath
                Invoke-BcOpenL2 -Path $deviceCachePath
                $rbReadyNow = $null
                try { $rbReadyNow = Find-BcReadyL2Volume } catch { $rbReadyNow = $null }
                $rbVolumeId = $volumeId
                if ($null -ne $rbReadyNow) { $rbVolumeId = [int]$rbReadyNow.VolumeId }
                $rbWaitOk = [bool](Wait-BcL2Ready -VolumeId $rbVolumeId -Layout $RollbackLayout -TimeoutMs 10000)
                if (-not $rbWaitOk) { throw '回滚后旧布局缓存未就绪（等待超时或校验失败）。' }
                $restoredState = Copy-BcResizeStateWithLayout -State $State -Layout $RollbackLayout -JobId $JobId
                $restoredState | Add-Member -NotePropertyName status -NotePropertyValue 'running' -Force
                Set-BcState $restoredState
            }
        } catch {
            $rollbackProblems.Add($_.Exception.Message)
        }
        # journal 清理不属于回滚是否成功的判定：回滚成功后单独尝试清理，失败时如实报告。
        if ($rollbackProblems.Count -eq 0 -and (-not $Recover)) {
            try {
                Remove-BcResizeJournal
            } catch {
                $journalCleanupProblem = [string]$_.Exception.Message
                if ([string]::IsNullOrWhiteSpace($journalCleanupProblem)) { $journalCleanupProblem = '无法删除 journal 文件。' }
            }
        }
        if ($rollbackProblems.Count -gt 0) {
            $rbDetail = ($rollbackProblems -join '；')
            if ($Recover) {
                $failMsg = "恢复旧缓存布局失败：$primaryError；回滚也未能完全恢复：$rbDetail。journal 已保留，请重试 -Recover。"
            } else {
                $failMsg = "调整容量失败：$primaryError；回滚失败：$rbDetail。未完成回滚的 journal 已保留，请运行 -Recover 恢复。"
            }
            try { Write-BcLog ("[FAIL] " + $failMsg) } catch { }
            return (New-BcResizeOutcome -Ok $false -Message $failMsg -Error $failMsg)
        }
        if (-not [string]::IsNullOrWhiteSpace($journalCleanupProblem)) {
            $failMsg = "调整容量失败：$primaryError。已回滚到旧容量，但 journal 清理失败（$journalCleanupProblem）；请重试 -Recover 或手工处理 journal。"
            try { Write-BcLog ("[FAIL] " + $failMsg) } catch { }
            return (New-BcResizeOutcome -Ok $false -Message $failMsg -Error $failMsg)
        }
        if ($Recover) {
            $failMsg = "恢复旧缓存布局失败：$primaryError。缓存已回到旧布局运行，journal 已保留，可再次运行 -Recover。"
        } else {
            $failMsg = "调整容量失败：$primaryError。已回滚到调整前的缓存容量并恢复运行，旧配置状态已还原。"
        }
        try { Write-BcLog ("[FAIL] " + $failMsg) } catch { }
        return (New-BcResizeOutcome -Ok $false -Message $failMsg -Error $failMsg)
    }
}

function Invoke-BcResizeStoppedMode {
    param(
        $State,
        $OldLayout,
        $TargetLayout,
        [string]$CacheLetter,
        [string]$TargetLetter,
        [string]$CacheFilePath,
        [string]$JobId,
        [switch]$Recover
    )
    $RollbackLayout = $OldLayout
    $winCacheFile = ConvertTo-BcResizeWin32Path $CacheFilePath

    if (-not $Recover) {
        try {
            Write-BcResizeJournal -JobId $JobId -Phase 'creating' -OldState $State -OldLayout $RollbackLayout -TargetLayout $TargetLayout | Out-Null
        } catch {
            $jerr = $_.Exception.Message
            $m = "无法写入调整容量 journal，已中止且未修改缓存：$jerr"
            return (New-BcResizeOutcome -Ok $false -Message $m -Error $m)
        }
    }

    try {
        if (Test-Path -LiteralPath $winCacheFile) {
            Remove-Item -LiteralPath $winCacheFile -Force -ErrorAction Stop
        }
        $createdPath = New-BcL2File -DriveLetter $CacheLetter -FileBytes ([int64]$TargetLayout.FileBytes)
        if ([string]::IsNullOrWhiteSpace([string]$createdPath)) { throw '创建缓存文件失败：未返回缓存文件路径。' }
        $newState = Copy-BcResizeStateWithLayout -State $State -Layout $TargetLayout -JobId $JobId
        $newState | Add-Member -NotePropertyName status -NotePropertyValue 'stopped' -Force
        Set-BcState $newState
        Remove-BcResizeJournal
        $okMsg = '缓存文件已按新容量重建；当前保持停止状态，重新启用加速后生效，数据盘数据不受影响。'
        Write-BcLog $okMsg
        return (New-BcResizeOutcome -Ok $true -Message $okMsg -Capacity ([int64]$TargetLayout.DataBytes) -Blocks ([int64]$TargetLayout.Blocks))
    } catch {
        $primaryError = $_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($primaryError)) { $primaryError = '停止状态下调整容量失败。' }
        try { Write-BcLog ("[FAIL] 调整容量失败：" + $primaryError) } catch { }
        $fileProblem = ''
        $stateRestoreError = ''
        $stateRestored = $false
        $journalCleanupProblem = ''
        # 文件重建与 state 写回彼此解耦：文件重建失败也必须独立尽力写回旧 state，并如实报告各自结果。
        try {
            $oldIntact = $false
            if (Test-Path -LiteralPath $winCacheFile) {
                try {
                    $curItem = Get-Item -LiteralPath $winCacheFile -Force
                    if ($null -ne $curItem -and [int64]$curItem.Length -eq [int64]$RollbackLayout.FileBytes) { $oldIntact = $true }
                } catch { $oldIntact = $false }
            }
            if (-not $oldIntact) {
                if (Test-Path -LiteralPath $winCacheFile) { Remove-Item -LiteralPath $winCacheFile -Force -ErrorAction Stop }
                $rbPath = New-BcL2File -DriveLetter $CacheLetter -FileBytes ([int64]$RollbackLayout.FileBytes)
                if ([string]::IsNullOrWhiteSpace([string]$rbPath)) { throw '回滚重建旧缓存文件失败：未返回缓存文件路径。' }
            }
        } catch {
            $fileProblem = [string]$_.Exception.Message
            if ([string]::IsNullOrWhiteSpace($fileProblem)) { $fileProblem = '重建旧缓存文件失败。' }
        }
        try {
            $restoredState = Copy-BcResizeStateWithLayout -State $State -Layout $RollbackLayout -JobId $JobId
            $restoredState | Add-Member -NotePropertyName status -NotePropertyValue 'stopped' -Force
            Set-BcState $restoredState
            $stateRestored = $true
        } catch {
            $stateRestoreError = [string]$_.Exception.Message
            if ([string]::IsNullOrWhiteSpace($stateRestoreError)) { $stateRestoreError = '写回旧 state 失败。' }
        }
        $rollbackComplete = ([string]::IsNullOrWhiteSpace($fileProblem) -and $stateRestored)
        # journal 清理只在文件与 state 都确认回滚后单独尝试；失败不算回滚失败，但必须报告清理失败并保留 journal。
        if ($rollbackComplete -and (-not $Recover)) {
            try {
                Remove-BcResizeJournal
            } catch {
                $journalCleanupProblem = [string]$_.Exception.Message
                if ([string]::IsNullOrWhiteSpace($journalCleanupProblem)) { $journalCleanupProblem = '无法删除 journal 文件。' }
            }
        }
        if (-not $rollbackComplete) {
            $msgPrefix = "调整容量失败：$primaryError；"
            if ($Recover) { $msgPrefix = "恢复旧缓存布局失败：$primaryError；" }
            if ($stateRestored) {
                $failMsg = $msgPrefix + "旧缓存文件回滚失败：$fileProblem。旧容量 state 已写回，但旧缓存文件缺失/不完整，journal 已保留，请重试 -Recover。"
            } elseif (-not [string]::IsNullOrWhiteSpace($fileProblem)) {
                $failMsg = $msgPrefix + "旧缓存文件回滚失败：$fileProblem；写回旧 state 失败：$stateRestoreError。state 可能仍指向新容量，journal 已保留，请重试 -Recover 或重新配置。"
            } else {
                $failMsg = $msgPrefix + "旧缓存文件已恢复，但写回旧 state 失败：$stateRestoreError。state 可能仍指向新容量，journal 已保留，请重试 -Recover 或重新配置。"
            }
            try { Write-BcLog ("[FAIL] " + $failMsg) } catch { }
            return (New-BcResizeOutcome -Ok $false -Message $failMsg -Error $failMsg)
        }
        if (-not [string]::IsNullOrWhiteSpace($journalCleanupProblem)) {
            $failMsg = "调整容量失败：$primaryError。已回滚到旧容量，但 journal 清理失败（$journalCleanupProblem）；请重试 -Recover 或手工处理 journal。"
            try { Write-BcLog ("[FAIL] " + $failMsg) } catch { }
            return (New-BcResizeOutcome -Ok $false -Message $failMsg -Error $failMsg)
        }
        if ($Recover) {
            $failMsg = "恢复旧缓存布局失败：$primaryError。已回到旧缓存布局，journal 已保留，可再次运行 -Recover。"
            try { Write-BcLog ("[FAIL] " + $failMsg) } catch { }
            return (New-BcResizeOutcome -Ok $false -Message $failMsg -Error $failMsg)
        }
        $failMsg = "调整容量失败：$primaryError。已回滚到调整前的缓存容量并恢复停止状态，旧配置状态已还原。"
        try { Write-BcLog ("[FAIL] " + $failMsg) } catch { }
        return (New-BcResizeOutcome -Ok $false -Message $failMsg -Error $failMsg)
    }
}

function Invoke-BcResizeRecoverMode {
    param(
        $OldState,
        $RollbackLayout,
        [string]$CacheLetter,
        [string]$TargetLetter,
        [string]$CacheFilePath,
        [string]$JobId,
        $Ready = $null
    )
    $oldStatus = ([string]$OldState.status).Trim().ToLowerInvariant()
    if ($oldStatus -eq 'running') {
        return (Invoke-BcResizeRunningMode -State $OldState -OldLayout $RollbackLayout -TargetLayout $RollbackLayout -CacheLetter $CacheLetter -TargetLetter $TargetLetter -CacheFilePath $CacheFilePath -JobId $JobId -Ready $Ready -Recover)
    }
    return (Invoke-BcResizeStoppedMode -State $OldState -OldLayout $RollbackLayout -TargetLayout $RollbackLayout -CacheLetter $CacheLetter -TargetLetter $TargetLetter -CacheFilePath $CacheFilePath -JobId $JobId -Recover)
}

$resolvedJobId = $JobId
if ([string]::IsNullOrWhiteSpace($resolvedJobId)) {
    $resolvedJobId = [guid]::NewGuid().ToString('N')
}
$resolvedJobId = ($resolvedJobId -replace '[^A-Za-z0-9._-]', '_')

$result = [pscustomobject][ordered]@{
    type = 'resize'
    ok = $false
    capacity = [int64]0
    blocks = [int64]0
    rebootRequired = $false
    message = ''
    error = ''
}
$lockTaken = $false
$logStarted = $false

try {
    if (-not (Test-BcAdministrator)) { throw '需要以管理员身份运行调整容量脚本。' }
    Enter-BcOperationLock
    $lockTaken = $true
    Start-BcLog -Name 'resize' -JobId $resolvedJobId | Out-Null
    $logStarted = $true
    Write-BcLog ("开始调整容量：JobId=$resolvedJobId；Recover=$($Recover.IsPresent)；请求容量=$CacheBytes 字节。")

    $state = Get-BcState
    if ($null -eq $state) { throw '未找到安装状态 state.json（可能尚未安装），无法调整容量。' }

    $ready = Find-BcReadyL2Volume
    $status = ''
    if ($null -ne $state.PSObject.Properties['status']) { $status = [string]$state.status }
    $status = $status.Trim().ToLowerInvariant()

    $existingJournal = Read-BcResizeJournal
    $journalInterrupted = Test-BcResizeJournalInterrupted
    if ($Recover) {
        if ($null -eq $existingJournal) { throw '没有找到未完成的调整容量 journal，无法执行 -Recover 恢复。' }
    } else {
        if (($null -ne $existingJournal) -or $journalInterrupted) { throw '检测到未完成的调整容量 journal（可能存在中断的调整任务），请先运行 resize.ps1 -Recover 恢复后再调整容量。' }
    }

    $driverVersion = 0
    try { $driverVersion = [int](Get-BcCtrlVersion) } catch { throw ('无法读取 BlockCache 驱动版本：' + $_.Exception.Message) }
    $driverOk = $false
    try { $driverOk = [bool](Test-BcDriverSupportsV3 -Version ([uint32]$driverVersion)) } catch { $driverOk = $false }
    if (-not $driverOk) { throw "驱动版本 $driverVersion 不支持 v3 容量布局，无法调整容量；请先升级驱动并重启。" }

    $recoverOldState = $null
    $rollbackLayout = $null
    $targetLayout = $null
    $cacheLetter = ''
    $targetLetter = ''
    $cacheFilePath = ''
    $winCacheFile = ''
    $oldFileBytes = [int64]0
    $diskNumber = -1

    if ($Recover) {
        $recoverOldState = $existingJournal.oldState
        if ($null -eq $recoverOldState) { throw '调整容量 journal 缺少旧状态 oldState，无法恢复。' }
        $oldStatus = ''
        if ($null -ne $recoverOldState.PSObject.Properties['status']) { $oldStatus = [string]$recoverOldState.status }
        $oldStatus = $oldStatus.Trim().ToLowerInvariant()
        if (($oldStatus -ne 'running') -and ($oldStatus -ne 'stopped')) { throw "调整容量 journal 的旧状态为 $oldStatus，无法恢复。" }
        $rollbackLayout = Get-BcResizeRollbackLayout -OldState $recoverOldState
        $targetLayout = $rollbackLayout
        $cacheLetter = ConvertTo-BcResizeLetter ([string]$recoverOldState.cacheDriveLetter)
        $targetLetter = ConvertTo-BcResizeLetter ([string]$recoverOldState.targetDriveLetter)
        $cacheFilePath = [string]$recoverOldState.cacheFilePath
        if ([string]::IsNullOrWhiteSpace($cacheFilePath)) { $cacheFilePath = $cacheLetter + ':\blockcache.bin' }
        $cacheFilePath = ConvertTo-BcResizeDevicePath $cacheFilePath
        $winCacheFile = ConvertTo-BcResizeWin32Path $cacheFilePath
        $canonicalCachePath = ConvertTo-BcResizeCanonicalCachePath $winCacheFile
        $expectedCachePath = $cacheLetter + ':\blockcache.bin'
        if ($canonicalCachePath -cne $expectedCachePath) { throw "旧状态缓存文件路径必须为 $expectedCachePath，实际为 $winCacheFile。" }
        $winCacheFile = $canonicalCachePath
        $diskNumber = -1
        if ($null -ne $recoverOldState.PSObject.Properties['cacheDiskNumber'] -and $null -ne $recoverOldState.cacheDiskNumber) {
            try { $diskNumber = [int]$recoverOldState.cacheDiskNumber } catch { $diskNumber = -1 }
        }
        if ($diskNumber -lt 0) { throw '旧状态缺少有效的缓存磁盘编号 cacheDiskNumber，无法校验缓存卷。' }
        $ctx = Assert-BcResizeCacheContext -CacheLetter $cacheLetter -TargetLetter $targetLetter -CacheDiskNumber $diskNumber
        $existingBytes = [int64]0
        try {
            if (Test-Path -LiteralPath $winCacheFile) {
                $existingItem = Get-Item -LiteralPath $winCacheFile -Force -ErrorAction Stop
                if ($null -eq $existingItem) { throw 'Get-Item 未返回文件信息。' }
                $existingBytes = [int64]$existingItem.Length
            }
        } catch {
            throw ('无法读取缓存文件信息以校验缓存卷可用空间：' + $_.Exception.Message)
        }
        $recoverSpaceBudget = Get-BcResizeSpaceBytes -AvailableBytes ([int64]$ctx.CacheVolume.SizeRemaining) -OldFileBytes $existingBytes -ReserveBytes ([int64](16MB))
        if ([int64]$rollbackLayout.FileBytes -gt [int64]$recoverSpaceBudget) { throw "缓存盘可用空间不足：恢复旧缓存文件需要 $($rollbackLayout.FileBytes) 字节，可用预算仅 $recoverSpaceBudget 字节（剩余空间 + 旧文件长度 - 16 MiB 预留）。" }
        Write-BcLog ("恢复模式：按 journal.oldState 的旧容量 $($rollbackLayout.DataBytes) 字节和旧状态 $oldStatus 恢复，忽略请求容量；预检通过：旧缓存文件需 $($rollbackLayout.FileBytes) 字节，缓存卷可用预算 $recoverSpaceBudget 字节。")
    } else {
        if (-not (Test-BcResizeAllowed -Status $status -L2Ready ($null -ne $ready))) { throw "当前状态 $status 不允许调整容量（仅运行中且缓存已就绪，或已停止且缓存未加载时允许）。" }
        $rollbackLayout = Get-BcResizeRollbackLayout -OldState $state
        $cacheLetter = ConvertTo-BcResizeLetter ([string]$state.cacheDriveLetter)
        $targetLetter = ConvertTo-BcResizeLetter ([string]$state.targetDriveLetter)
        $cacheFilePath = [string]$state.cacheFilePath
        if ([string]::IsNullOrWhiteSpace($cacheFilePath)) { $cacheFilePath = $cacheLetter + ':\blockcache.bin' }
        $cacheFilePath = ConvertTo-BcResizeDevicePath $cacheFilePath
        $winCacheFile = ConvertTo-BcResizeWin32Path $cacheFilePath
        $canonicalCachePath = ConvertTo-BcResizeCanonicalCachePath $winCacheFile
        $expectedCachePath = $cacheLetter + ':\blockcache.bin'
        if ($canonicalCachePath -cne $expectedCachePath) { throw "旧状态缓存文件路径必须为 $expectedCachePath，实际为 $winCacheFile。" }
        $winCacheFile = $canonicalCachePath
        if ($null -ne $state.PSObject.Properties['cacheDiskNumber'] -and $null -ne $state.cacheDiskNumber) {
            try { $diskNumber = [int]$state.cacheDiskNumber } catch { $diskNumber = -1 }
        }
        if ($diskNumber -lt 0) { throw '旧状态缺少有效的缓存磁盘编号 cacheDiskNumber，无法校验缓存卷。' }
        $ctx = Assert-BcResizeCacheContext -CacheLetter $cacheLetter -TargetLetter $targetLetter -CacheDiskNumber $diskNumber
        if (-not (Test-Path -LiteralPath $winCacheFile)) { throw "旧的缓存文件不存在：$winCacheFile，无法调整容量。" }
        $oldItem = $null
        try { $oldItem = Get-Item -LiteralPath $winCacheFile -Force } catch { throw ('无法读取旧缓存文件信息：' + $_.Exception.Message) }
        if ($null -eq $oldItem) { throw "旧的缓存文件不存在：$winCacheFile，无法调整容量。" }
        $oldFileBytes = [int64]$oldItem.Length
        if ($oldFileBytes -le 0) { throw '旧的缓存文件长度为 0，无法调整容量。' }
        if ($oldFileBytes -ne [int64]$rollbackLayout.FileBytes) { throw "旧的缓存文件长度 $oldFileBytes 与旧状态推导的布局文件长度 $($rollbackLayout.FileBytes) 不一致，无法安全调整容量。" }
        $ramBytes = [int64]0
        try {
            $osInfo = Get-CimInstance -ClassName Win32_OperatingSystem
            $ramKb = [int64]$osInfo.TotalVisibleMemorySize
            if ($ramKb -gt 0) { $ramBytes = [int64]($ramKb * 1024) }
        } catch { $ramBytes = [int64]0 }
        if ($ramBytes -le 0) { throw '无法读取本机物理内存容量，无法校验缓存容量安全上限。' }
        $layoutPreview = Get-BcLayoutForDataBytes -DataBytes $CacheBytes
        $memorySafeBytes = Estimate-MaxCacheByMemory -TotalRamBytes $ramBytes
        $capacityCheck = Test-BcCapacityRequest -DataBytes $CacheBytes -DiskBytes ([int64]$ctx.CacheVolume.Size) -TotalRamBytes $ramBytes
        if (-not $capacityCheck.Ok) { throw ("指定容量 $CacheBytes 字节不可用（有效范围 256 MiB 至 1 TiB，且需满足磁盘与内存限制）：" + [string]$capacityCheck.Error) }
        $targetLayout = $capacityCheck.Layout
        if ($null -eq $targetLayout) { throw '无法按指定容量计算目标布局。' }
        if (([int64]$targetLayout.Blocks -ne [int64]$layoutPreview.Blocks) -or ([int64]$targetLayout.FileBytes -ne [int64]$layoutPreview.FileBytes)) { throw '容量预览布局与容量校验布局不一致，已中止调整。' }
        $spaceBudget = Get-BcResizeSpaceBytes -AvailableBytes ([int64]$ctx.CacheVolume.SizeRemaining) -OldFileBytes $oldFileBytes -ReserveBytes ([int64](16MB))
        if ([int64]$targetLayout.FileBytes -gt [int64]$spaceBudget) { throw "缓存盘可用空间不足：目标缓存文件需要 $($targetLayout.FileBytes) 字节，可用预算仅 $spaceBudget 字节（剩余空间 + 旧文件长度 - 16 MiB 预留）。" }
        Write-BcLog ("预检通过：目标容量 $($targetLayout.DataBytes) 字节，目标文件 $($targetLayout.FileBytes) 字节，内存安全上限约 $memorySafeBytes 字节，可用预算 $spaceBudget 字节。")
    }

    $script:MutationStarted = $true
    if ($Recover) {
        if (($oldStatus -ne 'running') -and ($null -ne $ready)) {
            # 旧状态为 stopped 但当前仍有就绪 L2（例如异常残留）时，重建旧文件前必须先只读关闭它。
            $stopRecoverOk = $false
            try { $stopRecoverOk = [bool](Stop-BcL2ViaChild -VolumeId ([int]$ready.VolumeId) -TimeoutMs 10000) } catch { $stopRecoverOk = $false }
            if (-not $stopRecoverOk) { throw '恢复旧缓存布局失败：无法停止当前活动的 L2 缓存，未改动缓存文件与状态。' }
        }
        $outcome = Invoke-BcResizeRecoverMode -OldState $recoverOldState -RollbackLayout $rollbackLayout -CacheLetter $cacheLetter -TargetLetter $targetLetter -CacheFilePath $cacheFilePath -JobId $resolvedJobId -Ready $ready
    } elseif ($status -eq 'running') {
        $outcome = Invoke-BcResizeRunningMode -State $state -OldLayout $rollbackLayout -TargetLayout $targetLayout -CacheLetter $cacheLetter -TargetLetter $targetLetter -CacheFilePath $cacheFilePath -JobId $resolvedJobId -Ready $ready
    } else {
        $outcome = Invoke-BcResizeStoppedMode -State $state -OldLayout $rollbackLayout -TargetLayout $targetLayout -CacheLetter $cacheLetter -TargetLetter $targetLetter -CacheFilePath $cacheFilePath -JobId $resolvedJobId
    }
    $result.capacity = [int64]$outcome.Capacity
    $result.blocks = [int64]$outcome.Blocks
    $result.rebootRequired = $false
    if ($outcome.Ok) {
        $result.ok = $true
        $result.error = ''
        $result.message = [string]$outcome.Message
        if ([string]::IsNullOrWhiteSpace($result.message)) { $result.message = '缓存容量调整成功。' }
    } else {
        $result.ok = $false
        $result.error = [string]$outcome.Error
        if ([string]::IsNullOrWhiteSpace($result.error)) { $result.error = [string]$outcome.Message }
        if ([string]::IsNullOrWhiteSpace($result.error)) { $result.error = '调整容量失败。' }
        $result.message = [string]$outcome.Message
        if ([string]::IsNullOrWhiteSpace($result.message)) { $result.message = $result.error }
    }
} catch {
    $errMsg = $_.Exception.Message
    if ([string]::IsNullOrWhiteSpace($errMsg)) { $errMsg = '调整容量失败（未知错误）。' }
    $result.ok = $false
    $result.capacity = [int64]0
    $result.blocks = [int64]0
    $result.rebootRequired = $false
    $result.error = $errMsg
    $result.message = $errMsg
    if ($logStarted) { try { Write-BcLog ("[FAIL] " + $errMsg) } catch { } }
} finally {
    try {
        if ($logStarted) { Write-BcLog ("调整容量结束：ok=" + [string]$result.ok) }
    } catch { }
    try {
        Write-BcJobResult -JobId $resolvedJobId -Result $result
    } catch {
        try { [Console]::Error.WriteLine('写入调整容量任务结果失败：' + $_.Exception.Message) } catch { }
    }
    if ($lockTaken) { try { Exit-BcOperationLock } catch { } }
}

if ($result.ok) { exit 0 }
exit 1
