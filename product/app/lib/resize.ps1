# BlockCache 容量调整：纯决策函数与 journal 持久化辅助。
# 本文件不执行任何系统写入；仅 Get-BcResizeJournalPath 依赖公共路径函数，供脚本与单测共同使用。

$script:BcResizeMinCacheBytes = [int64](256MB)
$script:BcResizeSpaceReserveBytes = [int64](16MB)

function Get-BcResizeJournalPath {
    return (Join-Path (Get-BcRoot) 'resize-journal.json')
}

function Test-BcResizeAllowed {
    # 运行中必须 L2 已就绪；停止态必须 L2 未就绪。其它状态（含重启挂起、失败、安装中等）一律禁止。
    param([string]$Status, [bool]$L2Ready)
    $normalized = ''
    if ($null -ne $Status) { $normalized = $Status.Trim().ToLowerInvariant() }
    if ($normalized -eq 'running') { return [bool]$L2Ready }
    if ($normalized -eq 'stopped') { return (-not [bool]$L2Ready) }
    return $false
}

function Get-BcResizeSpaceBytes {
    # 新文件空间预算 = 卷真实剩余 + 旧缓存文件可释放字节 - 16 MiB 保留空间。
    param(
        [int64]$AvailableBytes,
        [int64]$OldFileBytes,
        [int64]$ReserveBytes = [int64](16MB)
    )
    if ($AvailableBytes -lt 0) { $AvailableBytes = [int64]0 }
    if ($OldFileBytes -lt 0) { $OldFileBytes = [int64]0 }
    if ($ReserveBytes -lt 0) { $ReserveBytes = [int64]0 }
    $budget = [int64]$AvailableBytes + [int64]$OldFileBytes - [int64]$ReserveBytes
    if ($budget -le 0) { return [int64]0 }
    return [int64]$budget
}

function Get-BcResizeRollbackLayout {
    # 仅凭旧 state 的 cacheDataBytes 推导回滚布局；旧 state 没有 v3 字段时同样可用。
    # 数据字节按 4 KiB 向下取整（由 Get-BcLayoutForDataBytes 完成）；不探测文件、不调用创建路径。
    param($OldState)
    if ($null -eq $OldState) {
        throw '旧状态不存在，无法计算回滚布局（无法确定缓存文件原大小）。'
    }
    $prop = $OldState.PSObject.Properties['cacheDataBytes']
    if ($null -eq $prop) {
        throw '旧状态缺少字段 cacheDataBytes，无法计算回滚布局。'
    }
    $raw = $prop.Value
    if ($null -eq $raw -or [string]::IsNullOrWhiteSpace([string]$raw)) {
        throw '旧状态字段 cacheDataBytes 为空，无法计算回滚布局。'
    }
    $dataBytes = [int64]0
    try {
        $dataBytes = [int64]$raw
    } catch {
        throw '旧状态字段 cacheDataBytes 不是有效数值，无法计算回滚布局。'
    }
    if ($dataBytes -lt [int64](256MB)) {
        throw "旧状态缓存容量 cacheDataBytes=$dataBytes 字节小于最小值 256 MiB，无法计算回滚布局。"
    }
    $layout = Get-BcLayoutForDataBytes -DataBytes $dataBytes
    if ($null -eq $layout) {
        throw '旧状态缓存容量无法推导出有效的回滚布局。'
    }
    return $layout
}

function Copy-BcResizeJsonObject {
    param($Object)
    if ($null -eq $Object) { return $null }
    $json = $Object | ConvertTo-Json -Depth 20
    return ($json | ConvertFrom-Json)
}

function Write-BcResizeJournal {
    # 原子写入 journal；oldState/layout 深拷贝，避免调用方后续修改污染恢复依据。
    param(
        [Parameter(Position = 0)]
        $OldState,
        [Parameter(Position = 1)]
        $TargetLayout,
        [Parameter(Position = 2)]
        [string]$Phase = 'created',
        [string]$JobId = '',
        $OldLayout = $null
    )
    if ($null -eq $OldState) { throw '无法写入调整容量 journal：缺少旧状态。' }
    if ($null -eq $TargetLayout) { throw '无法写入调整容量 journal：缺少目标布局。' }
    if ($null -eq $OldLayout) {
        $OldLayout = Get-BcResizeRollbackLayout -OldState $OldState
    }
    if ([string]::IsNullOrWhiteSpace($JobId)) {
        $JobId = [guid]::NewGuid().ToString('N')
    }
    if ([string]::IsNullOrWhiteSpace($Phase)) { $Phase = 'created' }
    $oldStateCopy = Copy-BcResizeJsonObject -Object $OldState
    $oldLayoutCopy = Copy-BcResizeJsonObject -Object $OldLayout
    $targetCopy = Copy-BcResizeJsonObject -Object $TargetLayout
    $journal = [pscustomobject][ordered]@{
        version = 1
        jobId = $JobId
        phase = $Phase
        createdAt = [DateTime]::UtcNow.ToString('o')
        targetCacheBytes = [int64]$TargetLayout.DataBytes
        targetFileBytes = [int64]$TargetLayout.FileBytes
        targetLayout = $targetCopy
        oldState = $oldStateCopy
        oldLayout = $oldLayoutCopy
    }
    Write-BcJsonAtomic -Path (Get-BcResizeJournalPath) -Object $journal -Depth 20
    return $journal
}

function Read-BcResizeJournal {
    param([string]$Path = '')
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = Get-BcResizeJournalPath }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw '调整容量 journal 文件为空，无法读取恢复信息。'
    }
    $trimmed = $raw.Trim()
    if (-not $trimmed.StartsWith('{') -or -not $trimmed.EndsWith('}')) {
        throw '调整容量 journal 顶层必须是 JSON 对象，文件可能已损坏。'
    }
    $parsed = $null
    try {
        $parsed = ($trimmed | ConvertFrom-Json -ErrorAction Stop)
    } catch {
        throw '调整容量 journal 无法解析，文件可能已损坏。'
    }
    if ($null -eq $parsed -or -not ($parsed -is [pscustomobject])) {
        throw '调整容量 journal 无法解析为对象，文件可能已损坏。'
    }
    return $parsed
}

function Remove-BcResizeJournal {
    param([string]$Path = '')
    if ([string]::IsNullOrWhiteSpace($Path)) { $Path = Get-BcResizeJournalPath }
    if (Test-Path -LiteralPath $Path) {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    }
}

function Test-BcResizeJournalInterrupted {
    # journal 存在但 jobId 对应任务不处于运行/排队中 => 上次调整被中断，必须走 -Recover。
    # 缺失 jobId、缺失结果或损坏 journal 均按中断处理（保守）。
    $journalPath = Get-BcResizeJournalPath
    $journal = $null
    try {
        $journal = Read-BcResizeJournal -Path $journalPath
    } catch {
        return $true
    }
    if ($null -eq $journal) { return $false }
    $jobId = ''
    try { $jobId = [string]$journal.jobId } catch { $jobId = '' }
    if ([string]::IsNullOrWhiteSpace($jobId)) { return $true }
    $resultPath = Get-BcJobResultPath -JobId $jobId
    if (-not (Test-Path -LiteralPath $resultPath)) {
        # 结果文件尚未写出时，活跃进程仍在写日志；与 UI 的 Test-BcJobLooksActive 对齐，仅以 20 秒窗口避免把崩溃误判为活跃。
        try {
            $logPath = [string](Get-BcJobLogPath -JobId $jobId)
            if ((-not [string]::IsNullOrWhiteSpace($logPath)) -and (Test-Path -LiteralPath $logPath)) {
                $logItem = Get-Item -LiteralPath $logPath -Force -ErrorAction Stop
                if ($null -ne $logItem) {
                    $logAgeSeconds = ([DateTime]::UtcNow - [DateTime]$logItem.LastWriteTimeUtc).TotalSeconds
                    if ($logAgeSeconds -lt 20) { return $false }
                }
            }
        } catch {
            return $true
        }
        return $true
    }
    $result = $null
    try {
        $result = Read-BcJsonFile -Path $resultPath
    } catch {
        return $true
    }
    if ($null -eq $result) { return $true }
    $type = ''
    $status = ''
    try { $type = [string]$result.type } catch { $type = '' }
    try { $status = [string]$result.status } catch { $status = '' }
    $status = $status.Trim().ToLowerInvariant()
    if ($type -eq 'resize' -and ($status -eq 'running' -or $status -eq 'pending')) {
        return $false
    }
    return $true
}
