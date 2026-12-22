[CmdletBinding()]
param(
    [string]$Action = '',
    [int]$VolumeId = -1,
    [string]$JobId = ''
)

$ErrorActionPreference = 'Stop'
$AppDir = $PSScriptRoot
if (-not (Get-Command -Name 'Start-BcLog' -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $AppDir 'lib\common.ps1')
}
if (-not (Get-Command -Name 'Invoke-BcInvalidate' -CommandType Function -ErrorAction SilentlyContinue)) {
    . (Join-Path $AppDir 'lib\driverctl.ps1')
}

function ConvertTo-BcCacheOpsAction {
    param([string]$Raw)
    switch -Regex ([string]$Raw) {
        '^\s*(?i:Invalidate)\s*$' { return 'Invalidate' }
        '^\s*(?i:ResetStats)\s*$' { return 'ResetStats' }
        default { return '' }
    }
}

function Invoke-BcCacheOpsMain {
    param(
        [string]$Action = '',
        [int]$VolumeId = -1,
        [string]$JobId = ''
    )
    if ([string]::IsNullOrWhiteSpace($JobId)) { $JobId = [guid]::NewGuid().ToString('N') }
    $normalizedAction = ConvertTo-BcCacheOpsAction -Raw $Action
    $logPath = ''
    $result = [ordered]@{
        ok = $false
        type = 'cache-ops'
        action = if ($normalizedAction) { $normalizedAction } else { [string]$Action }
        volumeId = $VolumeId
        rebootRequired = $false
        message = ''
        logPath = ''
    }
    $exitCode = 1
    try {
        Initialize-BcDirectories
        Start-BcLog -Name 'cache-ops' -JobId $JobId | Out-Null
        $logPath = [string](Get-BcJobLogPath $JobId)
        $result.logPath = $logPath
        Write-BcLog ("cache-ops job=" + $JobId + " action=" + $Action + " volumeId=" + $VolumeId)
        if (-not $normalizedAction) {
            throw ("未知的缓存操作：'" + $Action + "'。仅支持 Invalidate（清空缓存内容）与 ResetStats（重置性能统计）。")
        }
        if ($VolumeId -lt 0 -or $VolumeId -gt 31) {
            throw ("无效的 L2 缓存卷号：" + $VolumeId + "（有效范围为 0..31），未执行任何操作。")
        }
        if ($normalizedAction -eq 'Invalidate') {
            Write-BcLog ("calling driver Invalidate volumeId=" + $VolumeId)
            Invoke-BcInvalidate -VolumeId $VolumeId
            Write-BcLog 'driver accepted Invalidate'
            $result.ok = $true
            $result.message = '缓存内容与索引已清空；缓存继续运行并正在重新预热，命中率会下降并随着新访问逐步回升，无需重启，F: 数据不受影响。'
            $exitCode = 0
        } elseif ($normalizedAction -eq 'ResetStats') {
            Write-BcLog ("calling driver ResetStats volumeId=" + $VolumeId)
            Invoke-BcResetStats -VolumeId $VolumeId
            Write-BcLog 'driver accepted ResetStats'
            $result.ok = $true
            $result.message = '性能统计已重置；命中率与吞吐量曲线将重新开始采样，不会清空缓存内容，也不影响 F: 数据。'
            $exitCode = 0
        }
    } catch {
        $errMsg = $_.Exception.Message
        $prefix = '缓存操作失败：'
        if ($normalizedAction -eq 'Invalidate') { $prefix = '清空缓存失败：' }
        elseif ($normalizedAction -eq 'ResetStats') { $prefix = '重置统计失败：' }
        $result.ok = $false
        $result.message = $prefix + $errMsg
        $result.rebootRequired = $false
        try { Write-BcLog ("ERROR: " + $errMsg) } catch { }
        $exitCode = 1
    }
    if (-not $logPath) {
        try { $logPath = [string](Get-BcJobLogPath $JobId) } catch { $logPath = '' }
    }
    $result.logPath = $logPath
    try {
        Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
    } catch {
        $writeErr = $_.Exception.Message
        try { Write-BcLog ("write job result failed: " + $writeErr) } catch { }
        return 1
    }
    return $exitCode
}

if ($MyInvocation.InvocationName -ne '.') {
    $code = Invoke-BcCacheOpsMain -Action $Action -VolumeId $VolumeId -JobId $JobId
    exit $code
}
