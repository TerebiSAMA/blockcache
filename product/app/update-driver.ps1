[CmdletBinding()]
param(
    [string]$JobId = ''
)

$ErrorActionPreference = 'Stop'
$AppDir = $PSScriptRoot
. (Join-Path $AppDir 'lib\common.ps1')

Initialize-BcDirectories
if (-not $JobId) { $JobId = [guid]::NewGuid().ToString('N') }
Start-BcLog -Name 'update-driver' -JobId $JobId | Out-Null
Write-BcLog ("update-driver job=$JobId")

$script:UpdateState = $null
$state = $null
$result = [ordered]@{
    ok = $false
    message = ''
    rebootRequired = $false
    version = ''
}

function Get-BcUpdatePackageVersion {
    foreach ($vf in @((Join-Path $PSScriptRoot 'VERSION.txt'), (Join-Path $PSScriptRoot 'driver\VERSION.txt'))) {
        if (Test-Path -LiteralPath $vf) {
            foreach ($line in [IO.File]::ReadAllLines($vf, [Text.Encoding]::UTF8)) {
                if ($line -match '^\s*version\s*=\s*(.+?)\s*$') { return $Matches[1] }
            }
        }
    }
    return ''
}

function Get-BcUpdateDriverVersionLabel {
    param([string]$DriverPath, [string]$PackageVersion)
    try {
        $ver = [string](Get-Item -LiteralPath $DriverPath -ErrorAction Stop).VersionInfo.FileVersion
        if (-not [string]::IsNullOrWhiteSpace($ver)) { return $ver.Trim() }
    } catch { }
    if ($PackageVersion) { return [string]$PackageVersion }
    return '0x00030000'
}

function Install-BcUpdateCertificateIfNeeded {
    param([string]$CertPath)
    $cert = Get-PfxCertificate -FilePath $CertPath -ErrorAction Stop
    foreach ($store in @('Root', 'TrustedPublisher')) {
        $target = "Cert:\LocalMachine\$store\$($cert.Thumbprint)"
        if (-not (Test-Path -LiteralPath $target)) {
            try {
                Import-Certificate -FilePath $CertPath -CertStoreLocation "Cert:\LocalMachine\$store" -ErrorAction Stop | Out-Null
                Write-BcLog ("update cert imported: " + $store)
            } catch {
                Write-BcLog ("update Import-Certificate failed for " + $store + ": " + $_.Exception.Message + "; trying certutil")
                $out = (& certutil.exe -addstore -f $store $CertPath 2>&1 | Out-String)
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $target)) {
                    throw ("导入更新证书失败(" + $store + ")：" + $out.Trim())
                }
                Write-BcLog ("update cert imported via certutil: " + $store)
            }
        } else {
            Write-BcLog ("update cert already trusted: " + $store)
        }
    }
}

function Restore-BcUpdateParameters {
    param($Snapshot)
    foreach ($n in @('Disabled','BootAttempt','MaxBootAttempt','TargetVolume','AutoAttach','AutoL2Path','AutoAttachStart','AutoAttachOk','AutoAttachFail','AutoAttachStatus','AutoAttachAttempts','AutoL2Opened','AutoAttachVolume')) {
        $v = $null
        if ($null -ne $Snapshot -and $Snapshot.PSObject.Properties[$n]) { $v = $Snapshot.$n }
        if ($null -eq $v) {
            Remove-BcRegValue -Path $script:BcParamsKey -Name $n
        } else {
            $type = 'DWord'
            if ($n -eq 'TargetVolume' -or $n -eq 'AutoL2Path') { $type = 'String' }
            Set-BcRegValue -Path $script:BcParamsKey -Name $n -Value $v -Type $type
        }
    }
}

$lockTaken = $false
$stagePath = $null
$backupPath = $null
$oldParams = $null
$driverDir = Join-Path $env:SystemRoot 'System32\drivers'
$dstDriver = Join-Path $driverDir 'blockcache.sys'
$hadOldDriver = $false
$oldDriverHash = ''
$paramsTouched = $false
$driverTouched = $false
$movedOldAside = $false
$newDriverPlaced = $false
$stateTouched = $false
try {
    $driverSrc = Join-Path $AppDir 'driver\blockcache.sys'
    $certSrc = Join-Path $AppDir 'driver\blockcache-test.cer'
    if (-not (Test-Path -LiteralPath $driverSrc)) { throw '安装包缺少 app\driver\blockcache.sys，无法更新驱动' }
    if (-not (Test-Path -LiteralPath $certSrc)) { throw '安装包缺少 app\driver\blockcache-test.cer，无法更新驱动' }
    if (-not (Test-BcAdministrator)) { throw '更新驱动需要管理员权限' }

    Enter-BcOperationLock
    $lockTaken = $true

    # Read-only preflight: state, package signature identity, certificate match and hashes. No file/params/cert/state writes before no-op decision.
    $state = Get-BcState
    $script:UpdateState = $state
    if (-not $state) { throw '找不到已有配置状态，无法更新驱动。请先安装，或清理残留后重新安装。' }
    $curStatus = [string]$state.status
    if (@('running','stopped','stopped_pending_reboot') -notcontains $curStatus) {
        if ($curStatus -eq 'pending_reboot') { throw '当前配置正在等待重启完成安装，暂不能更新驱动。请先重启电脑，再执行驱动更新。' }
        if ($curStatus -eq 'installing') { throw '当前正在安装或配置中，不能同时更新驱动。请等待安装任务结束后重试。' }
        if ($curStatus -eq 'failed') { throw '当前配置处于安装失败状态，不能直接更新驱动。请先重试安装，或清理并卸载后重新安装。' }
        throw ("当前配置状态（" + $curStatus + "）不允许更新驱动；仅 running、stopped、stopped_pending_reboot 状态可更新。")
    }
    if (-not $state.cacheFilePath) { throw '配置状态缺少缓存文件路径，无法确认现有配置，已拒绝更新驱动。' }
    if (-not (Test-BcServiceExists)) { throw '驱动服务不存在，无法更新驱动。请先安装，或清理残留后重新安装。' }
    if (-not (Test-BcFilterRegistered)) { throw '驱动过滤器未注册，无法更新驱动。请清理并卸载后重新安装。' }

    Write-BcLog ("state status=" + $curStatus + " cacheFilePath=" + [string]$state.cacheFilePath + " cacheFileBytes=" + [string]$state.cacheFileBytes)

    $cert = Get-PfxCertificate -FilePath $certSrc -ErrorAction Stop
    $sigSrc = Get-AuthenticodeSignature -LiteralPath $driverSrc -ErrorAction Stop
    if (-not $sigSrc.SignerCertificate) { throw '包内驱动缺少签名者证书，无法校验签名身份，已拒绝更新驱动。' }
    if ($cert.Thumbprint -ne $sigSrc.SignerCertificate.Thumbprint) {
        throw '包内证书与驱动签名不匹配，已拒绝更新驱动。'
    }
    $expectedHash = (Get-FileHash -LiteralPath $driverSrc -Algorithm SHA256).Hash.ToUpperInvariant()
    $packageVersion = Get-BcUpdatePackageVersion
    $driverVersion = Get-BcUpdateDriverVersionLabel -DriverPath $driverSrc -PackageVersion $packageVersion
    $peFileVersion = ''
    try { $peFileVersion = [string](Get-Item -LiteralPath $driverSrc -ErrorAction Stop).VersionInfo.FileVersion } catch { }
    $peFileVersionLog = if ([string]::IsNullOrWhiteSpace($peFileVersion)) { '<empty>' } else { $peFileVersion.Trim() }
    Write-BcLog ("package driver hash=" + $expectedHash + " versionLabel=" + $driverVersion + " peFileVersion=" + $peFileVersionLog + " packageVersion=" + $packageVersion + " cert=" + $cert.Thumbprint)

    if (Test-Path -LiteralPath $dstDriver) {
        $hadOldDriver = $true
        $oldDriverHash = (Get-FileHash -LiteralPath $dstDriver -Algorithm SHA256).Hash.ToUpperInvariant()
    } else {
        Write-BcLog 'old driver file not found; update will install a new driver file'
    }

    # M-1: identical installed driver is a true no-op: no certificate, registry, state, or file writes (except the job result).
    if ($hadOldDriver -and $oldDriverHash -eq $expectedHash) {
        $result.ok = $true
        if ($curStatus -eq 'stopped_pending_reboot') {
            $result.rebootRequired = $true
            $result.message = ('驱动已是最新，无需更新。当前配置正在等待重启生效；请重启电脑，无需重新运行驱动更新。版本信息：' + $driverVersion + '。')
        } else {
            $result.rebootRequired = $false
            $result.message = '驱动已是最新，无需更新。'
        }
        $result.version = $driverVersion
        Write-BcLog ("UPDATE-DRIVER NO-OP hash=" + $expectedHash + " status=" + $curStatus + " rebootRequired=" + $result.rebootRequired + " versionLabel=" + $driverVersion)
        Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
        exit 0
    }

    if ($hadOldDriver) {
        Write-BcLog ("system driver differs, will replace: current=" + $oldDriverHash + " expected=" + $expectedHash)
    }

    $oldParams = Get-BcParameters
    $nonceSuffix = [guid]::NewGuid().ToString('N')
    $stagePath = Join-Path $driverDir ('blockcache.sys.new-' + $nonceSuffix)
    $backupPath = Join-Path $driverDir ('blockcache.sys.old-' + $nonceSuffix)

    # Stage the new driver beside the target. Copying to the final path while the old driver may be loaded is forbidden.
    try {
        Copy-Item -LiteralPath $driverSrc -Destination $stagePath -Force -ErrorAction Stop
    } catch {
        throw ("无法在驱动目录暂存新驱动（" + $stagePath + "）：" + $_.Exception.Message + '。现有驱动、参数、状态和缓存文件均未改动。')
    }
    $stageHash = (Get-FileHash -LiteralPath $stagePath -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($stageHash -ne $expectedHash) { throw '暂存驱动文件哈希与安装包不一致，已停止更新' }
    Write-BcLog ("driver staged: " + $stagePath + " hash=" + $stageHash)

    try {
        Install-BcUpdateCertificateIfNeeded -CertPath $certSrc
    } catch {
        throw ("安装更新证书失败：" + $_.Exception.Message + '。现有驱动、参数、状态和缓存文件均未改动。')
    }
    $sigStage = Get-AuthenticodeSignature -LiteralPath $stagePath -ErrorAction Stop
    if ($sigStage.Status -ne 'Valid') {
        throw ("导入证书后暂存驱动数字签名仍无效：" + $sigStage.Status)
    }
    Write-BcLog ("staged driver signature Valid after certificate trust: signer=" + $sigStage.SignerCertificate.Thumbprint)

    $paramsTouched = $true
    Write-BcStep '写入安全参数（禁用服务与自动挂载，保留配置状态与缓存文件）'
    Write-BcSafeParameters
    $safeVerify = Get-BcParameters
    if ([int]$safeVerify.Disabled -ne 1 -or [int]$safeVerify.AutoAttach -ne 0) {
        throw '安全参数写入后读回校验失败'
    }

    # From here on the installed driver may change. All recovery is gated on driver restoration succeeding.
    $driverTouched = $true
    if ($hadOldDriver) {
        try {
            Rename-Item -LiteralPath $dstDriver -NewName (Split-Path -Leaf $backupPath) -ErrorAction Stop
            $movedOldAside = $true
            Write-BcLog ("old driver moved aside: " + $backupPath + " hash=" + $oldDriverHash)
        } catch {
            throw ("无法将旧驱动移开（可能仍被占用）：" + $_.Exception.Message + '。原驱动路径未替换；请重启后重试，或清理并卸载。')
        }
    }
    try {
        Move-Item -LiteralPath $stagePath -Destination $dstDriver -ErrorAction Stop
        $newDriverPlaced = $true
        Write-BcLog ("staged driver moved into place: " + $dstDriver)
    } catch {
        throw ("无法将暂存的新驱动移动到目标路径：" + $_.Exception.Message)
    }
    $gotHash = (Get-FileHash -LiteralPath $dstDriver -Algorithm SHA256).Hash.ToUpperInvariant()
    if ($gotHash -ne $expectedHash) { throw '驱动文件替换后哈希不一致' }
    $sigDst = Get-AuthenticodeSignature -LiteralPath $dstDriver -ErrorAction Stop
    if ($sigDst.Status -ne 'Valid') { throw ("替换后的驱动数字签名无效：" + $sigDst.Status) }
    Write-BcLog ("driver file replaced hash=" + $gotHash)

    $oldStateSnapshot = ($state | ConvertTo-Json -Depth 12) | ConvertFrom-Json
    $stateTouched = $true
    $state.jobId = $JobId
    $state | Add-Member -NotePropertyName driverSha256 -NotePropertyValue $gotHash -Force
    if ($packageVersion) {
        $state | Add-Member -NotePropertyName packageVersion -NotePropertyValue $packageVersion -Force
    }
    if ($curStatus -eq 'running') {
        $state.status = 'stopped_pending_reboot'
        $state.lastError = ''
    }
    Set-BcState $state
    $script:UpdateState = $state

    Write-BcLog '重启后 v3 驱动可读取旧 v2 缓存文件并保留已有命中索引；恢复运行后可在运行中调整容量，无需重启。'
    Write-BcLog '本次更新不重启、不格式化、不删除或重建缓存文件；请在重启后重新启用/恢复加速。'
    $result.ok = $true
    $result.rebootRequired = $true
    $result.version = $driverVersion
    if ($curStatus -eq 'stopped' -or $curStatus -eq 'stopped_pending_reboot') {
        $result.message = '驱动已更新，需要重启电脑。重启后 v3 驱动兼容旧 v2 缓存文件；请重新恢复加速，之后可在运行中调整容量。'
    } else {
        $result.message = '驱动已更新，已写入禁用配置并需要重启电脑。重启前请勿删除缓存文件；重启后请恢复加速，v3 驱动可读取旧 v2 缓存文件并保留命中索引，之后可在运行中调整容量。'
    }
    Write-BcLog ("UPDATE-DRIVER OK versionLabel=" + $driverVersion + " msg=" + $result.message)
    Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
    # Queue the old backup for reboot-time deletion only after the success job result was written.
    if ($hadOldDriver -and $backupPath) {
        try {
            $scheduled = [BCProductNative]::MoveFileExDelayedW($backupPath, [IntPtr]::Zero, 4)
            if (-not $scheduled) {
                $win32Err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
                Write-BcLog ("schedule delayed backup removal failed win32=" + $win32Err + "; backup retained at " + $backupPath)
            } else {
                Write-BcLog ("backup scheduled for deletion after reboot via MoveFileEx(PENDING): " + $backupPath)
            }
        } catch {
            Write-BcLog ("schedule delayed backup removal failed; backup retained at " + $backupPath + ": " + $_.Exception.Message)
        }
    }
    exit 0
}
catch {
    $msg = $_.Exception.Message
    Write-BcLog ("ERROR: " + $msg)
    Write-BcLog ($_.ScriptStackTrace)
    $result.ok = $false
    $result.message = $msg
    $result.version = ''
    $driverRollbackOk = $true
    if ($driverTouched) {
        $driverRollbackOk = $false
        try {
            if ($hadOldDriver) {
                $backupExists = $backupPath -and (Test-Path -LiteralPath $backupPath)
                if ($movedOldAside -or $backupExists) {
                    if ($backupExists) {
                        $backupHash = (Get-FileHash -LiteralPath $backupPath -Algorithm SHA256).Hash.ToUpperInvariant()
                        if ($backupHash -ne $oldDriverHash) { throw '保留的旧驱动备份哈希与原驱动不一致，拒绝覆盖目标' }
                    } else {
                        throw '旧驱动备份文件缺失，无法自动还原'
                    }
                    if (Test-Path -LiteralPath $dstDriver) {
                        Remove-Item -LiteralPath $dstDriver -Force -ErrorAction Stop
                    }
                    Move-Item -LiteralPath $backupPath -Destination $dstDriver -ErrorAction Stop
                    $restoredHash = (Get-FileHash -LiteralPath $dstDriver -Algorithm SHA256).Hash.ToUpperInvariant()
                    if ($restoredHash -ne $oldDriverHash) {
                        try { Move-Item -LiteralPath $dstDriver -Destination $backupPath -ErrorAction Stop } catch { }
                        throw '还原后的驱动哈希与原驱动不一致，旧驱动已退回备份路径'
                    }
                    Write-BcLog ("rollback: old driver restored hash=" + $restoredHash)
                } else {
                    if (-not (Test-Path -LiteralPath $dstDriver)) { throw '目标驱动位置状态未知，无法确认旧驱动仍完好' }
                    $currentHash = (Get-FileHash -LiteralPath $dstDriver -Algorithm SHA256).Hash.ToUpperInvariant()
                    if ($currentHash -ne $oldDriverHash) { throw '目标驱动已变化但缺少可用备份，无法自动还原' }
                    Write-BcLog 'rollback: old driver was never moved and is still intact'
                }
            } else {
                if (Test-Path -LiteralPath $dstDriver) {
                    Remove-Item -LiteralPath $dstDriver -Force -ErrorAction Stop
                }
                Write-BcLog 'rollback: removed newly installed driver file (no previous driver existed)'
            }
            $driverRollbackOk = $true
        } catch {
            $driverRollbackMsg = $_.Exception.Message
            Write-BcLog ("rollback driver ERROR: " + $driverRollbackMsg)
            $msg = $msg + '；还原旧驱动失败：' + $driverRollbackMsg
        }
    }

    if ($driverTouched -and -not $driverRollbackOk) {
        # Driver could not be restored: keep safe parameters, retain backup, mark failed, and require reboot/manual recovery.
        $backupDisplay = if ($backupPath) { [string]$backupPath } else { '未知（旧驱动备份路径未生成）' }
        $safeParamsOk = $false
        try {
            Write-BcSafeParameters
            $safeReadback = Get-BcParameters
            if ([int]$safeReadback.Disabled -eq 1 -and [int]$safeReadback.AutoAttach -eq 0) {
                $safeParamsOk = $true
            } else {
                Write-BcLog ("driver rollback failure ensure safe params readback mismatch: Disabled=" + [string]$safeReadback.Disabled + " AutoAttach=" + [string]$safeReadback.AutoAttach)
            }
        } catch {
            Write-BcLog ("driver rollback failure ensure safe params ERROR: " + $_.Exception.Message)
        }
        # Report backup retention from the file actually on disk now, never from the earlier move attempt.
        $backupCheckState = 'not_expected'
        if ($hadOldDriver) {
            $backupCheckState = 'missing'
            if ($backupPath) {
                try {
                    if (Test-Path -LiteralPath $backupPath -ErrorAction Stop) {
                        $backupCheckState = 'unreadable'
                        $backupNowHash = (Get-FileHash -LiteralPath $backupPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToUpperInvariant()
                        if ($backupNowHash -eq $oldDriverHash) {
                            $backupCheckState = 'verified'
                        } else {
                            $backupCheckState = 'mismatch'
                        }
                    }
                } catch {
                    $backupCheckState = 'unreadable'
                    Write-BcLog ("driver rollback failure backup inspection ERROR: " + $_.Exception.Message)
                }
            }
        }
        if ($backupCheckState -eq 'verified') {
            $backupGuidance = ('已校验旧驱动备份仍完好保留在：' + $backupDisplay + '。请勿删除该备份；请保留它用于恢复。')
        } elseif ($backupCheckState -eq 'missing') {
            $backupGuidance = ('当前未检测到旧驱动备份文件（预期路径：' + $backupDisplay + '）；上次更新前确有旧驱动，但当前备份缺失。不能假定仍可回滚；请保留现场。')
        } elseif ($backupCheckState -eq 'mismatch') {
            $backupGuidance = ('备份路径处的文件不是原旧驱动的完好备份（哈希不一致，路径：' + $backupDisplay + '），不能视为可用备份，请勿将其用于恢复；请保留现场并清理重装。')
        } elseif ($backupCheckState -eq 'unreadable') {
            $backupGuidance = ('无法读取或校验旧驱动备份（预期路径：' + $backupDisplay + '），不能确认仍有可用的旧驱动备份；请保留现场并清理重装。')
        } else {
            $backupGuidance = '本次更新前没有旧驱动文件，因此不存在旧驱动备份，也无需保留或回滚旧驱动。'
        }
        if ($safeParamsOk) {
            $driverFailGuidance = ('旧驱动回滚失败，已重新写入并确认安全禁用参数（服务不会自动启动）。' + $backupGuidance + '请立即重启电脑，或使用安装包执行“清理并卸载”后重新安装驱动。')
        } else {
            $driverFailGuidance = ('旧驱动回滚失败，且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载。' + $backupGuidance + '请立即手动将服务启动类型设为禁用并关闭自动挂载，随后重启电脑检查、清理，或使用安装包执行“清理并卸载”后重新安装驱动。')
        }
        try {
            $state.status = 'failed'
            $state.lastError = ($msg + '；' + $driverFailGuidance)
            Set-BcState $state
            $result.state = $state
        } catch {
            Write-BcLog ("mark state failed ERROR: " + $_.Exception.Message)
        }
        $result.ok = $false
        $result.message = ($msg + '。' + $driverFailGuidance)
        $result.rebootRequired = $true
        Write-BcLog ("UPDATE-DRIVER DRIVER ROLLBACK FAILED safeParamsOk=" + $safeParamsOk + " backup=" + $backupDisplay)
        try { Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result) } catch { Write-BcLog ("write job result failed: " + $_.Exception.Message) }
        exit 1
    }

    $paramsRollbackOk = $true
    if ($driverRollbackOk -and $paramsTouched -and $null -ne $oldParams) {
        try {
            Restore-BcUpdateParameters -Snapshot $oldParams
            Write-BcLog 'rollback: previous driver parameters restored'
        } catch {
            $paramsRollbackOk = $false
            $rollbackParamsMsg = '还原旧驱动参数失败：' + $_.Exception.Message
            Write-BcLog ("rollback params ERROR: " + $rollbackParamsMsg)
            $msg = $msg + '；' + $rollbackParamsMsg
        }
    }
    if (-not $paramsRollbackOk) {
        $result.version = ''
        $result.ok = $false
        $result.rebootRequired = $true
        $safeParamsOk = $false
        try {
            Write-BcSafeParameters
            $safeReadback = Get-BcParameters
            if ([int]$safeReadback.Disabled -eq 1 -and [int]$safeReadback.AutoAttach -eq 0) {
                $safeParamsOk = $true
            } else {
                Write-BcLog ("ensure safe params readback mismatch: Disabled=" + [string]$safeReadback.Disabled + " AutoAttach=" + [string]$safeReadback.AutoAttach)
            }
        } catch {
            Write-BcLog ("ensure safe params ERROR: " + $_.Exception.Message)
        }
        $paramsFailPrefix = ($msg.TrimEnd('。') + '。')
        if ($safeParamsOk) {
            $result.message = ($paramsFailPrefix + '旧驱动已就绪（本次未替换或已成功还原），但旧参数还原失败；已重新写入安全禁用参数（服务不会自动启动），需手动检查或清理后重新安装。')
        } else {
            $result.message = ($paramsFailPrefix + '旧驱动已就绪（本次未替换或已成功还原），但旧参数还原失败，且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载；请立即手动将服务启动类型设为禁用并关闭自动挂载，或重启后检查、清理并卸载。')
        }
        try {
            if ($state) {
                $state.status = 'failed'
                $state.lastError = $result.message
                Set-BcState $state
                $result.state = $state
            }
        } catch { Write-BcLog ("mark state failed after params rollback failure ERROR: " + $_.Exception.Message) }
        Write-BcLog ("UPDATE-DRIVER PARAMS ROLLBACK FAILED safeParamsOk=" + $safeParamsOk + " msg=" + $result.message)
        try { Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result) } catch { Write-BcLog ("write job result failed: " + $_.Exception.Message) }
        exit 1
    }

    if ($stateTouched -and $null -ne $oldStateSnapshot) {
        try {
            Set-BcState $oldStateSnapshot
            $script:UpdateState = $oldStateSnapshot
            Write-BcLog 'rollback: previous state restored'
        } catch {
            $rollbackStateMsg = '还原状态文件失败：' + $_.Exception.Message
            Write-BcLog ("rollback state ERROR: " + $rollbackStateMsg)
            $result.ok = $false
            $result.message = ($msg + '；' + $rollbackStateMsg)
            $result.version = ''
            $result.rebootRequired = $true
            try { Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result) } catch { Write-BcLog ("write job result failed: " + $_.Exception.Message) }
            exit 1
        }
    }

    $result.ok = $false
    $result.message = $msg
    $result.rebootRequired = $false
    $result.version = ''
    if ($driverTouched -or $paramsTouched -or $stateTouched) {
        Write-BcLog 'rollback: driver, parameters and state restored; rebootRequired=false'
    } else {
        Write-BcLog 'rollback: no configuration writes were applied; rebootRequired=false'
    }
    try { Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result) } catch { Write-BcLog ("write job result failed: " + $_.Exception.Message) }
    exit 1
}
finally {
    if ($stagePath -and (Test-Path -LiteralPath $stagePath)) {
        Remove-Item -LiteralPath $stagePath -Force -ErrorAction SilentlyContinue
    }
    if ($lockTaken) { Exit-BcOperationLock }
}
