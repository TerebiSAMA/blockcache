[CmdletBinding()]
param(
    [string]$JobId = '',
    [switch]$CloseOnly,
    [int]$VolumeId = -1
)

$ErrorActionPreference = 'Stop'
$AppDir = $PSScriptRoot
. (Join-Path $AppDir 'lib\common.ps1')
. (Join-Path $AppDir 'lib\driverctl.ps1')

Initialize-BcDirectories
if (-not $JobId) { $JobId = [guid]::NewGuid().ToString('N') }

if ($CloseOnly) {
    # 独立子进程模式：只执行 CLOSE_L2，让父进程可以限时等待并在超时后放弃。
    $script:BcLogFile = Get-BcJobLogPath $JobId
    try {
        if ($VolumeId -lt 0) { throw 'close helper 缺少 VolumeId' }
        Write-BcLog ("close-helper begin volumeId=" + $VolumeId)
        Invoke-BcCloseL2 -VolumeId $VolumeId
        Write-BcLog ("close-helper OK volumeId=" + $VolumeId)
        exit 0
    } catch {
        Write-BcLog ("close-helper ERROR: " + $_.Exception.Message)
        exit 1
    }
}

Start-BcLog -Name 'stop' -JobId $JobId | Out-Null
Write-BcLog ("stop job=$JobId args VolumeId=$VolumeId")

$result = [ordered]@{
    ok = $false; message = ''; rebootRequired = $true
    closeOk = $false; closeTimedOut = $false; volumeId = $VolumeId; state = $null
}
$lockTaken = $false
$state = $null
try {
    if (-not (Test-BcAdministrator)) { throw '停止操作需要管理员权限' }
    Enter-BcOperationLock
    $lockTaken = $true
    $state = Get-BcState
    $result.state = $state

    if ($VolumeId -lt 0) {
        $ready = Find-BcReadyL2Volume
        if ($ready) { $VolumeId = [int]$ready.VolumeId }
        else { $VolumeId = 0 }
    }
    $result.volumeId = $VolumeId
    Write-BcStep ("关闭缓存卷 " + $VolumeId + "（最多等待 6 秒）")

    $closeTimedOut = $false
    $closeOk = $false
    $closeExit = $null
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { throw '找不到 Windows PowerShell 可执行文件' }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '" -CloseOnly -VolumeId ' + $VolumeId + ' -JobId "' + $JobId + '"'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $exited = $proc.WaitForExit(6000)
    if ($exited) {
        $closeExit = $proc.ExitCode
        $closeOk = ($closeExit -eq 0)
        Write-BcLog ("CLOSE_L2 helper exited code=$closeExit closeOk=$closeOk volumeId=$VolumeId")
    } else {
        $closeTimedOut = $true
        try { $proc.Kill() } catch { Write-BcLog ("kill helper failed: " + $_.Exception.Message) }
        Write-BcLog ("CLOSE_L2 helper timeout after 6000ms volumeId=$VolumeId")
    }

    if (-not (Test-BcServiceExists)) {
        Write-BcLog 'bcok3 service key not found; writing disabled parameters only if service exists is skipped'
    }
    Write-BcStep '写入禁用参数（保留 TargetVolume 与 AutoL2Path，便于之后恢复）'
    if (Test-BcServiceExists) {
        Write-BcStoppedParameters
        $verify = Get-BcParameters
        if ([int]$verify.Disabled -ne 1 -or [int]$verify.AutoAttach -ne 0) {
            throw '禁用参数写入后读回校验失败'
        }
    } else {
        throw '驱动服务不存在，无法写入停止配置'
    }

    $timeoutMsg = '缓存未能在 10 秒内关闭，重启后释放，缓存文件可能仍被占用'
    if ($state) {
        $state.status = 'stopped_pending_reboot'
        $state.lastError = if ($closeTimedOut -or -not $closeOk) { $timeoutMsg } else { '' }
        $state.jobId = $JobId
        Set-BcState $state
        $result.state = $state
    }

    $result.ok = $true
    $result.rebootRequired = $true
    $result.closeOk = $closeOk
    $result.closeTimedOut = $closeTimedOut
    if ($closeOk) {
        $result.message = '加速已停止。请重启电脑完全停止缓存；请勿在重启前删除缓存文件。'
    } else {
        $result.message = '加速已停止，但' + $timeoutMsg + '。请重启电脑后再处理缓存文件。'
    }
    Write-BcLog ("STOP OK closeOk=$closeOk closeTimedOut=$closeTimedOut msg=" + $result.message)
    Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
    exit 0
}
catch {
    $msg = $_.Exception.Message
    Write-BcLog ("ERROR: " + $msg)
    Write-BcLog ($_.ScriptStackTrace)
    $result.ok = $false
    $result.message = $msg
    $result.state = $state
    try { Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result) } catch { }
    exit 1
}
finally {
    if ($lockTaken) { Exit-BcOperationLock }
}
