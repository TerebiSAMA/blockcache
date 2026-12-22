[CmdletBinding()]
param(
    [switch]$DeleteCacheFile,
    [string]$JobId = ''
)

$ErrorActionPreference = 'Stop'
$AppDir = $PSScriptRoot
. (Join-Path $AppDir 'lib\common.ps1')
. (Join-Path $AppDir 'lib\driverctl.ps1')

Initialize-BcDirectories
if (-not $JobId) { $JobId = [guid]::NewGuid().ToString('N') }
Start-BcLog -Name 'uninstall' -JobId $JobId | Out-Null
Write-BcLog ("uninstall job=$JobId DeleteCacheFile=$DeleteCacheFile")

$result = [ordered]@{
    ok = $false; message = ''; rebootRequired = $true
    closeOk = $false; closeTimedOut = $false; deleteCacheFile = [bool]$DeleteCacheFile
    warnings = @(); state = $null
}
$script:uninstWarnings = New-Object System.Collections.Generic.List[string]
$lockTaken = $false
$state = $null

function Add-UninstallWarning {
    param([string]$Message)
    $script:uninstWarnings.Add($Message) | Out-Null
    Write-BcLog ("WARNING: " + $Message)
}

try {
    if (-not (Test-BcAdministrator)) { throw '卸载操作需要管理员权限' }
    Enter-BcOperationLock
    $lockTaken = $true
    $state = Get-BcState
    if ($state) {
        try {
            $state.status = 'uninstalling'
            $state.jobId = $JobId
            Set-BcState $state
        } catch { Write-BcLog ("set uninstalling state failed: " + $_.Exception.Message) }
    }

    # 1. 有界关闭 L2（独立子进程，最多等待 6 秒；卸载不受门禁限制）
    $volumeId = 0
    $closeOk = $false
    $closeTimedOut = $false
    try {
        $ready = Find-BcReadyL2Volume
        if ($ready) { $volumeId = [int]$ready.VolumeId }
    } catch { $volumeId = 0 }
    Write-BcStep ("尝试关闭缓存卷 " + $volumeId + "（最多等待 6 秒）")
    $stopScript = Join-Path $AppDir 'stop.ps1'
    if (Test-Path -LiteralPath $stopScript) {
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $stopScript + '" -CloseOnly -VolumeId ' + $volumeId + ' -JobId "' + $JobId + '"'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $psExe
        $psi.Arguments = $argLine
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        if ($proc.WaitForExit(6000)) {
            $closeOk = ($proc.ExitCode -eq 0)
            Write-BcLog ("CLOSE_L2 helper exited code=" + $proc.ExitCode)
        } else {
            $closeTimedOut = $true
            try { $proc.Kill() } catch { }
            Write-BcLog 'CLOSE_L2 helper timeout after 6000ms'
        }
    } else {
        Add-UninstallWarning '找不到 stop.ps1，跳过 CLOSE_L2'
    }

    # 2. 禁用自动启动并清理配置（保留日志）
    if ((Test-BcServiceExists) -or (Test-Path -LiteralPath $script:BcParamsKey)) {
        Write-BcStep '清理启用参数'
        try {
            Write-BcSafeParameters
        } catch { Add-UninstallWarning ("写入安全参数失败：" + $_.Exception.Message) }
    }

    Write-BcStep '从 UpperFilters 移除 bcok3（保留其他项）'
    $hadFilter = Test-BcFilterRegistered
    Remove-BcFilterRegistration
    if ($hadFilter -and (Test-BcFilterRegistered)) {
        Add-UninstallWarning 'UpperFilters 中仍检测到 bcok3，请重启后确认'
    }

    $hadService = Test-BcServiceExists
    $rebootRequired = ($hadService -or $hadFilter -or $closeTimedOut -or (-not $closeOk))
    if ($hadService) {
        Write-BcStep '停止并删除 bcok3 服务'
        try { Set-BcRegValue $script:BcServiceKey 'Start' 4 'DWord' } catch { Add-UninstallWarning ("设置服务 Start=4 失败：" + $_.Exception.Message) }
        $scOut = (& sc.exe delete bcok3 2>&1 | Out-String)
        $scCode = $LASTEXITCODE
        Write-BcLog ("sc delete bcok3 exit=$scCode output=" + $scOut.Trim())
        if ($scCode -ne 0) {
            Add-UninstallWarning ("服务删除未立即完成（重启后由系统完成）：" + $scOut.Trim())
            $rebootRequired = $true
        }
    }

    Write-BcStep '安排重启时删除驱动文件'
    $drv = Join-Path $env:SystemRoot 'System32\drivers\blockcache.sys'
    if (Test-Path -LiteralPath $drv) {
        try {
            Schedule-BcFileDeleteOnReboot -Path $drv
            Write-BcLog ("scheduled delete on reboot: " + $drv)
            $rebootRequired = $true
        } catch { Add-UninstallWarning ("安排删除驱动文件失败：" + $_.Exception.Message) }
    }

    # 3. 可选删除缓存文件：只有 CLOSE 明确成功且文件可访问时才删
    if ($DeleteCacheFile) {
        if (-not $closeOk) {
            Add-UninstallWarning 'CLOSE_L2 未确认关闭，不立即删除缓存文件；请在重启后清理 blockcache.bin'
        } elseif ($state -and $state.cacheFilePath) {
            $cacheWinPath = ([string]$state.cacheFilePath) -replace '^\\\?\?\\', ''
            if ($cacheWinPath -match '^[A-Za-z]:\\blockcache\.bin$') {
                if (Test-Path -LiteralPath $cacheWinPath) {
                    try {
                        Remove-Item -LiteralPath $cacheWinPath -Force -ErrorAction Stop
                        Write-BcLog ("deleted cache file: " + $cacheWinPath)
                    } catch { Add-UninstallWarning ("删除缓存文件失败（可能仍被占用，重启后可手动删除）：" + $_.Exception.Message) }
                } else {
                    Write-BcLog ("cache file not present: " + $cacheWinPath)
                }
            } else {
                Add-UninstallWarning ("缓存文件路径不安全，跳过删除：" + $cacheWinPath)
            }
        } else {
            Add-UninstallWarning '没有可用的状态记录，跳过删除缓存文件'
        }
    }

    # 4. 删除 state.json（残留检测由服务/过滤项完成）
    Write-BcStep '删除 state.json'
    $statePath = Get-BcStatePath
    try {
        if (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force -ErrorAction Stop }
    } catch { Add-UninstallWarning ("删除 state.json 失败：" + $_.Exception.Message) }

    $result.ok = $true
    $result.closeOk = $closeOk
    $result.closeTimedOut = $closeTimedOut
    $result.rebootRequired = [bool]$rebootRequired
    $result.warnings = [string[]]$script:uninstWarnings.ToArray()
    if ($result.rebootRequired) {
        $result.message = '卸载清理完成。请重启电脑使驱动服务和文件删除完全生效。'
    } else {
        $result.message = '卸载清理完成。'
    }
    if ($script:uninstWarnings.Count -gt 0) {
        $result.message += ' 注意：' + ($script:uninstWarnings -join '；')
    }
    Write-BcLog ("UNINSTALL OK rebootRequired=$rebootRequired warnings=$($script:uninstWarnings.Count) msg=" + $result.message)
    Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
    exit 0
}
catch {
    $msg = $_.Exception.Message
    Write-BcLog ("ERROR: " + $msg)
    Write-BcLog ($_.ScriptStackTrace)
    $result.ok = $false
    $result.message = $msg
    $result.warnings = [string[]]$script:uninstWarnings.ToArray()
    $result.state = $state
    try { Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result) } catch { }
    exit 1
}
finally {
    if ($lockTaken) { Exit-BcOperationLock }
}
