[CmdletBinding()]
param(
    [int]$CacheDiskNumber = -1,
    [string]$TargetDriveLetter = '',
    [switch]$Repair,
    [switch]$Resume,
    [switch]$Reconfigure,
    [switch]$AllowTestSignedPhysical,
    [string]$JobId = '',
    [int64]$CacheBytes = 0
)

$ErrorActionPreference = 'Stop'
$AppDir = $PSScriptRoot
. (Join-Path $AppDir 'lib\common.ps1')
. (Join-Path $AppDir 'lib\disks.ps1')
. (Join-Path $AppDir 'lib\driverctl.ps1')
. (Join-Path $AppDir 'lib\cachefile.ps1')

Initialize-BcDirectories
if (-not $JobId) { $JobId = [guid]::NewGuid().ToString('N') }
Start-BcLog -Name 'install' -JobId $JobId | Out-Null
Write-BcLog ("job=$JobId args CacheDiskNumber=$CacheDiskNumber Target=$TargetDriveLetter Repair=$Repair Resume=$Resume Reconfigure=$Reconfigure AllowTestSignedPhysical=$AllowTestSignedPhysical CacheBytes=$CacheBytes")

$mode = 'install'
if ($Repair) { $mode = 'repair' }
elseif ($Resume) { $mode = 'resume' }
elseif ($Reconfigure) { $mode = 'reconfigure' }

$script:InstallState = $null
$script:PreflightFailed = $false
$state = $null
$result = [ordered]@{
    ok = $false; message = ''; rebootRequired = $false
    cacheBytes = [int64]0; cacheLetter = ''; targetLetter = ''; state = $null
}

function Get-PackageVersion {
    $vf = Join-Path $PSScriptRoot 'VERSION.txt'
    if (Test-Path -LiteralPath $vf) {
        foreach ($line in [IO.File]::ReadAllLines($vf, [Text.Encoding]::UTF8)) {
            if ($line -match '^\s*version\s*=\s*(.+?)\s*$') { return $Matches[1] }
        }
    }
    return '1.0.2'
}

function Get-BcInstallTotalRamBytes {
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $kb = [int64]$os.TotalVisibleMemorySize
        if ($kb -le 0) { throw 'TotalVisibleMemorySize 无效' }
        return [int64]($kb * 1024)
    } catch {
        Write-BcLog ("WARNING: 查询系统总内存失败，跳过内存安全上限校验（按不设内存上限处理）: " + $_.Exception.Message)
        return [int64]::MaxValue
    }
}

function Assert-BcV3DriverReady {
    param(
        [string]$Action,
        [switch]$AllowNoDriver
    )
    $ver = $null
    try {
        $ver = [uint32](Get-BcCtrlVersion)
    } catch {
        if ($AllowNoDriver) {
            Write-BcLog ("runtime driver not queryable (" + $_.Exception.Message + "); install flow will deploy or reuse the verified bundled v3 driver")
            return
        }
        throw ("无法读取已安装驱动版本，不能" + $Action + "。请先更新驱动并重启电脑后再继续。详情：" + $_.Exception.Message)
    }
    Write-BcLog ("driver runtime version=0x" + $ver.ToString('X8'))
    if (-not (Test-BcDriverSupportsV3 -Version $ver)) {
        throw ("当前驱动版本 0x{0:X8} 不支持 v3 缓存布局，不能{1}。请先更新驱动并重启电脑后再继续。" -f $ver, $Action)
    }
}

function Enable-BcTestSigning {
    if (Test-BcSecureBootEnabled) {
        throw 'Secure Boot 已开启，无法启用测试签名。请先在 BIOS/UEFI 设置中关闭 Secure Boot（安全启动），保存重启后再试。'
    }
    $enum = (& bcdedit.exe /enum '{current}' 2>&1 | Out-String)
    if ($enum -match '(?im)^\s*testsigning\s+Yes\s*$') { Write-BcLog 'testsigning already enabled'; return }
    $out = (& bcdedit.exe /set testsigning on 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw ("启用测试签名失败：" + $out.Trim() + '。如果提示受 Secure Boot 策略保护，请先在 BIOS 关闭 Secure Boot 后重试。') }
    Write-BcLog ('testsigning enabled: ' + $out.Trim())
}

function Install-BcCertificateIfNeeded {
    param([string]$CertPath)
    $cert = Get-PfxCertificate -FilePath $CertPath -ErrorAction Stop
    foreach ($store in @('Root', 'TrustedPublisher')) {
        $target = "Cert:\LocalMachine\$store\$($cert.Thumbprint)"
        if (-not (Test-Path -LiteralPath $target)) {
            try {
                Import-Certificate -FilePath $CertPath -CertStoreLocation "Cert:\LocalMachine\$store" -ErrorAction Stop | Out-Null
                Write-BcLog ("cert imported: " + $store)
            } catch {
                Write-BcLog ("Import-Certificate failed for " + $store + ": " + $_.Exception.Message + "; trying certutil")
                $out = (& certutil.exe -addstore -f $store $CertPath 2>&1 | Out-String)
                if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $target)) {
                    throw ("导入证书失败(" + $store + ")：" + $out.Trim())
                }
                Write-BcLog ("cert imported via certutil: " + $store)
            }
        }
    }
}

function Install-BcDriverFile {
    param([string]$Source, [string]$ExpectedHash)
    $dst = Join-Path $env:SystemRoot 'System32\drivers\blockcache.sys'
    $need = $true
    if (Test-Path -LiteralPath $dst) {
        $cur = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash
        if ($cur -eq $ExpectedHash) { $need = $false; Write-BcLog 'driver file already current' }
        else { Write-BcLog ("driver file differs, replacing: current=$cur expected=$ExpectedHash") }
    }
    if ($need) {
        try { Copy-Item -LiteralPath $Source -Destination $dst -Force -ErrorAction Stop }
        catch { throw ("驱动文件正在使用，无法替换。请先卸载驱动并重启后再安装。详情：" + $_.Exception.Message) }
    }
    $got = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash
    if ($got -ne $ExpectedHash) { throw '驱动文件复制后哈希不一致' }
    $sig = Get-AuthenticodeSignature -LiteralPath $dst -ErrorAction Stop
    if ($sig.Status -ne 'Valid') { throw "驱动数字签名无效：$($sig.Status)" }
}

function Format-BcCacheDisk {
    param([int]$DiskNumber)
    $d = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ($d.IsSystem -or $d.IsBoot) { throw '拒绝格式化系统盘或引导盘' }
    if ($d.IsOffline) { Set-Disk -Number $DiskNumber -IsOffline $false -ErrorAction Stop }
    if ($d.IsReadOnly) { Set-Disk -Number $DiskNumber -IsReadOnly $false -ErrorAction Stop }
    Write-BcStep ("格式化缓存磁盘 " + $DiskNumber)
    try { Clear-Disk -Number $DiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop } catch {
        Write-BcLog ("Clear-Disk warning: " + $_.Exception.Message)
    }
    Start-Sleep -Milliseconds 500
    $d = Get-Disk -Number $DiskNumber -ErrorAction Stop
    $style = [string]$d.PartitionStyle
    if ($style -eq 'RAW' -or $style -eq '' -or $null -eq $d.PartitionStyle) {
        Initialize-Disk -Number $DiskNumber -PartitionStyle GPT -Confirm:$false -ErrorAction Stop | Out-Null
    }
    $part = New-Partition -DiskNumber $DiskNumber -UseMaximumSize -AssignDriveLetter -ErrorAction Stop
    $letter = ''
    for ($i = 0; $i -lt 15; $i++) {
        $p = Get-Partition -DiskNumber $DiskNumber -PartitionNumber $part.PartitionNumber -ErrorAction SilentlyContinue
        if ($p -and $p.DriveLetter) { $letter = [string]$p.DriveLetter; break }
        Start-Sleep -Seconds 1
    }
    if (-not $letter) { throw '无法为新的缓存卷分配盘符' }
    for ($i = 0; $i -lt 10; $i++) {
        try {
            $v = Get-Volume -DriveLetter $letter -ErrorAction Stop
            if ($v) { break }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    Format-Volume -DriveLetter $letter -FileSystem NTFS -NewFileSystemLabel 'BlockCache' -Confirm:$false -Force -ErrorAction Stop | Out-Null
    for ($i = 0; $i -lt 20; $i++) {
        try {
            $v = Get-Volume -DriveLetter $letter -ErrorAction Stop
            if ($v.FileSystem -eq 'NTFS') { Write-BcLog ("formatted cache volume " + $letter + ": " + (Format-BcBytes $v.Size)); return $letter }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    throw ("缓存卷格式化后未就绪：" + $letter)
}

function Get-BcDiskVolumeLetter {
    param([int]$DiskNumber, [string]$Preferred = '')
    if ($Preferred) {
        $p = $Preferred.Trim().TrimEnd(':').ToUpperInvariant()
        try {
            $v = Get-Volume -DriveLetter $p -ErrorAction Stop
            $part = Get-Partition -DriveLetter $p -ErrorAction Stop
            if ($part.DiskNumber -eq $DiskNumber -and $v.FileSystem -eq 'NTFS') { return $p }
        } catch { }
    }
    $parts = @(Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Where-Object { $_.DriveLetter })
    foreach ($part in $parts) {
        $l = [string]$part.DriveLetter
        try {
            $v = Get-Volume -DriveLetter $l -ErrorAction Stop
            if ($v.FileSystem -eq 'NTFS') { return $l }
        } catch { }
    }
    throw ("缓存磁盘 " + $DiskNumber + " 上没有可用的 NTFS 卷")
}

function Ensure-BcCacheDiskOnline([int]$DiskNumber) {
    $d = Get-Disk -Number $DiskNumber -ErrorAction Stop
    if ($d.IsSystem -or $d.IsBoot) { throw '缓存盘不能是系统盘或引导盘' }
    if ($d.IsOffline) { Write-BcLog 'bringing cache disk online'; Set-Disk -Number $DiskNumber -IsOffline $false -ErrorAction Stop }
    if ($d.IsReadOnly) { Write-BcLog 'clearing cache disk read-only'; Set-Disk -Number $DiskNumber -IsReadOnly $false -ErrorAction Stop }
}

function Get-BcDiskByNumber([int]$DiskNumber) {
    return (Get-Disk -Number $DiskNumber -ErrorAction Stop)
}

function Test-TargetDriveValid {
    param([string]$Letter, [int]$CacheDiskNumber)
    $l = $Letter.Trim().TrimEnd(':').ToUpperInvariant()
    if ($l -notmatch '^[A-Z]$') { throw "目标盘符无效：$Letter" }
    $sys = $env:SystemDrive.TrimEnd(':').ToUpperInvariant()
    if ($l -eq $sys) { throw '不能选择系统盘作为缓存加速目标' }
    $part = Get-Partition -DriveLetter $l -ErrorAction Stop
    $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
    if ($disk.IsSystem -or $disk.IsBoot) { throw '不能选择系统/引导磁盘上的卷' }
    if ($disk.Number -eq $CacheDiskNumber) { throw '缓存盘和目标盘不能是同一块物理磁盘' }
    $vol = Get-Volume -DriveLetter $l -ErrorAction Stop
    if ($vol.DriveType -and $vol.DriveType -ne 'Fixed') { throw '目标卷不是本地固定卷' }
    return $l
}

function Start-BcCachingNow {
    param([string]$TargetLetter, [string]$L2Path)
    Write-BcStep ('立即启动缓存：target=' + $TargetLetter + ' l2=' + $L2Path)
    Write-BcEnabledParameters -TargetDriveLetter $TargetLetter -L2Path $L2Path
    $attachPath = ('\??\{0}:' -f $TargetLetter)
    Invoke-BcAttachVolume -Path $attachPath
    Write-BcLog ("ATTACH_VOLUME ok: " + $attachPath)
    Invoke-BcOpenL2 -Path $L2Path
    Write-BcLog ("OPEN_L2 ok: " + $L2Path)
    $ready = $null
    for ($i = 0; $i -lt 40; $i++) {
        $ready = Find-BcReadyL2Volume
        if ($ready) { break }
        Start-Sleep -Milliseconds 250
    }
    if (-not $ready) { throw '驱动已接受 OPEN_L2，但缓存文件在等待时间内未就绪' }
    return $ready
}

$lockTaken = $false
$script:MutationStarted = $false
try {
    $driverSrc = Join-Path $AppDir 'driver\blockcache.sys'
    $certSrc = Join-Path $AppDir 'driver\blockcache-test.cer'
    if (-not (Test-Path -LiteralPath $driverSrc)) { throw '安装包缺少 app\driver\blockcache.sys' }
    if (-not (Test-Path -LiteralPath $certSrc)) { throw '安装包缺少 app\driver\blockcache-test.cer' }
    $testMode = Get-BcDriverIsTestSigned -DriverPath $driverSrc -CertPath $certSrc
    $isVm = Get-BcIsHyperV
    if (-not (Test-BcAdministrator)) { throw '安装操作需要管理员权限' }
    $allowPhysical = [bool]$AllowTestSignedPhysical
    if ($testMode -and -not $isVm) { Write-BcLog ("physical host test-signed consent=" + $allowPhysical) }
    Assert-BcWriteAllowed -IsTestMode $testMode -IsVm $isVm -AllowTestSignedPhysical:$allowPhysical
    $srcHash = (Get-FileHash -LiteralPath $driverSrc -Algorithm SHA256).Hash.ToUpperInvariant()
    $srcSize = (Get-Item -LiteralPath $driverSrc).Length
    $pkgVersion = Get-PackageVersion
    Write-BcLog ("package version=$pkgVersion driver=$srcHash size=$srcSize testMode=$testMode isVm=$isVm")

    Enter-BcOperationLock
    $lockTaken = $true

    # Read-only validation phase: no test-signing, certificate, registry, state, disk, cache-file or driver writes occur here.
    try {
        $state = Get-BcState
        $script:InstallState = $state

        if ($mode -eq 'install' -or $mode -eq 'reconfigure') {
            $preDiskNumber = $CacheDiskNumber
            $preTargetLetter = $TargetDriveLetter.Trim().TrimEnd(':').ToUpperInvariant()
            if ($preDiskNumber -lt 0) { throw '请选择缓存磁盘' }
            if ($preTargetLetter -notmatch '^[A-Z]$') { throw '请选择目标盘' }

            if ($mode -eq 'reconfigure') {
                if (-not $state) { throw '找不到配置状态，无法重新配置' }
                if ($state.status -ne 'stopped') { throw '只有“已停止”状态可以重新配置；如正在等待重启，请先重启。' }
                if (-not (Test-BcServiceExists)) { throw '驱动服务不存在，请使用清理并卸载后重新安装。' }
                if ($preDiskNumber -lt 0 -or -not $preTargetLetter) { throw '重新配置需要指定新的缓存盘和目标盘' }
            } else {
                if ($state) {
                    if ($state.status -in @('pending_reboot','running','stopped','stopped_pending_reboot','uninstalling')) {
                        throw ("已存在 $($state.status) 状态的配置，不能重复安装。")
                    }
                    if ($state.status -eq 'installing') {
                        Write-BcLog 'found stale installing state under lock, treating as retry'
                    } elseif ($state.status -eq 'failed') {
                        if ($preDiskNumber -ne [int]$state.cacheDiskNumber -or $preTargetLetter -ne ([string]$state.targetDriveLetter).ToUpperInvariant()) {
                            throw '安装失败后的重试只接受同一个缓存盘和目标盘；如需更换，请清理并卸载。'
                        }
                    } else {
                        throw ("未知配置状态：" + $state.status)
                    }
                } else {
                    if ((Test-BcServiceExists) -or (Test-BcFilterRegistered)) {
                        throw '检测到残留驱动服务或卷过滤器。请先使用“清理并卸载”，重启后再安装。'
                    }
                }
            }

            $preDisk = Get-BcDiskByNumber $preDiskNumber
            if ($preDisk.IsSystem -or $preDisk.IsBoot) { throw '不能选择系统盘作为缓存盘' }
            if ([string]$preDisk.BusType -match 'CDROM|ODD') { throw '不能选择光驱作为缓存盘' }
            [void](Test-TargetDriveValid -Letter $preTargetLetter -CacheDiskNumber $preDiskNumber)
            $preDiskBytes = [int64]$preDisk.Size
            $preDiskBudget = Get-BcFormattedDiskFreeLowerBound -DiskBytes $preDiskBytes
            $preMaxData = Get-BcMaxDataBytesForDisk -DiskBytes $preDiskBudget
            $preRamBytes = Get-BcInstallTotalRamBytes
            Assert-BcV3DriverReady -Action '创建或重建缓存文件' -AllowNoDriver:($mode -eq 'install')
            if ($null -eq $preMaxData) { throw '缓存盘容量太小，无法建立缓存文件（至少需要约 273 MiB）' }
            $preRequested = [int64]$CacheBytes
            if ($preRequested -lt 0) {
                throw '缓存容量不能为负数；请输入 0.25 GiB 到 1 TiB 之间的容量（0 表示默认容量）。'
            }
            if ($preRequested -eq 0) {
                $preRequested = [int64][Math]::Min([int64](32GB), [int64]$preMaxData)
            }
            $preCap = Test-BcCapacityRequest -DataBytes $preRequested -DiskBytes $preDiskBudget -TotalRamBytes $preRamBytes
            if (-not $preCap.Ok) {
                throw ("缓存容量请求无效（" + (Format-BcBytes $preRequested) + "）：" + $preCap.Error + '。请调整缓存容量后重试；未对缓存盘做任何写入。')
            }
            $dataBytes = [int64]$preCap.Layout.DataBytes
            $totalRamBytes = $preRamBytes
            Write-BcLog ("capacity preflight OK requestedParam=" + $CacheBytes + " dataBytes=" + $dataBytes + " fileBytes=" + $preCap.Layout.FileBytes + " blocks=" + $preCap.Layout.Blocks + " diskBytes=" + $preDiskBytes + " formattedFreeLowerBound=" + $preDiskBudget + " maxDataByDisk=" + $preMaxData + " totalRamBytes=" + $preRamBytes)
        }
        elseif ($mode -eq 'resume') {
            if (-not $state) { throw '找不到配置状态，无法恢复加速' }
            if ($state.status -ne 'stopped') { throw '只有“已停止”状态可以恢复加速；如正在等待重启，请先重启。' }
            if (-not (Test-BcServiceExists) -or -not (Test-BcFilterRegistered)) { throw '驱动服务或过滤器缺失，请使用清理并卸载后重新安装。' }
            Assert-BcV3DriverReady -Action '恢复加速并写入启用配置'
            $resumeTargetLetter = ([string]$state.targetDriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
            $resumeCacheLetter = ([string]$state.cacheDriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
            if (-not $resumeTargetLetter -or -not $resumeCacheLetter) { throw '配置状态不完整，无法恢复加速' }
            [void](Test-TargetDriveValid -Letter $resumeTargetLetter -CacheDiskNumber ([int]$state.cacheDiskNumber))
            $resumeVol = Get-Volume -DriveLetter $resumeCacheLetter -ErrorAction Stop
            $resumeWinFile = ('{0}:\blockcache.bin' -f $resumeCacheLetter)
            if (-not (Test-Path -LiteralPath $resumeWinFile)) { throw '缓存文件缺失，恢复加速不会清空缓存盘。请选择“重新配置”重建缓存，或清理并卸载。' }
            $resumeFi = Get-Item -LiteralPath $resumeWinFile -Force
            if ($resumeFi.Length -ne [int64]$state.cacheFileBytes) { throw '缓存文件长度与记录不符，请选择“重新配置”或清理并卸载。' }
        }
        elseif ($mode -eq 'repair') {
            if (-not $state) { throw '找不到配置状态，无法重试启动缓存' }
            if (-not (Test-BcServiceExists) -or -not (Test-BcFilterRegistered)) { throw '驱动服务或过滤器缺失，请卸载后重新安装。' }
            if ([int]$state.cacheLayoutVersion -ge 3) {
                Assert-BcV3DriverReady -Action '重试启动 v3 缓存'
            }
            $repairTargetLetter = ([string]$state.targetDriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
            $repairCacheDisk = [int]$state.cacheDiskNumber
            if (-not $repairTargetLetter -or $repairCacheDisk -lt 0) { throw '配置状态不完整，无法重试启动缓存' }
            [void](Test-TargetDriveValid -Letter $repairTargetLetter -CacheDiskNumber $repairCacheDisk)
            $expectedRepairBytes = [int64]$state.cacheFileBytes
            if ($expectedRepairBytes -le 0) { throw '配置状态缺少缓存文件长度记录，无法重试启动缓存；请重新配置或清理并卸载。' }
            $repairDiskInfo = Get-Disk -Number $repairCacheDisk -ErrorAction Stop
            if ($repairDiskInfo.IsSystem -or $repairDiskInfo.IsBoot) { throw '缓存盘不能是系统盘或引导盘' }
            if ([bool]$repairDiskInfo.IsOffline) { throw '缓存盘当前处于离线状态；请先在“磁盘管理”中联机后重试修复，本次未改动配置。' }
            $repairCacheLetter = Get-BcDiskVolumeLetter -DiskNumber $repairCacheDisk -Preferred ([string]$state.cacheDriveLetter)
            $repairVol = Get-Volume -DriveLetter $repairCacheLetter -ErrorAction Stop
            $repairExistingPath = ('{0}:\blockcache.bin' -f $repairCacheLetter)
            $repairExistingOk = $false
            if (Test-Path -LiteralPath $repairExistingPath) {
                $fiRepair = Get-Item -LiteralPath $repairExistingPath -Force -ErrorAction Stop
                if ($fiRepair.Length -eq $expectedRepairBytes) { $repairExistingOk = $true }
            }
            if (-not $repairExistingOk -and $expectedRepairBytes -gt [int64]$repairVol.SizeRemaining) {
                throw ("缓存卷可用空间不足以重建缓存文件（需要 " + $expectedRepairBytes + " 字节，可用 " + [int64]$repairVol.SizeRemaining + " 字节）；原容量保持不变，请重新配置或清理并卸载。")
            }
        }
        else {
            throw ("未知安装模式：" + $mode)
        }
    } catch {
        $script:PreflightFailed = $true
        throw
    }

    # All read-only validation passed. Any later failure is a runtime failure after mutations began.
    $script:MutationStarted = $true

    if ($testMode) {
        Write-BcStep '检查测试签名环境与测试证书'
        Enable-BcTestSigning
        Install-BcCertificateIfNeeded -CertPath $certSrc
        Write-BcLog ("test signing configured=" + (Test-BcTestSigningConfigured) + " active=" + (Test-BcTestSigningActive))
    }

    if ($mode -eq 'install' -or $mode -eq 'reconfigure') {
        $cacheDiskNumber = $CacheDiskNumber
        $targetLetter = $TargetDriveLetter.Trim().TrimEnd(':').ToUpperInvariant()
        if ($mode -eq 'reconfigure') {
            $state.stepsCompleted = @()
            $state.cacheDriveLetter = ''
            $state.cacheFilePath = ''
            $state.cacheFileBytes = [int64]0
            $state.cacheDataBytes = [int64]0
            $state.cacheBlocks = 0
            $state.cacheLayoutVersion = 0
            $state.cacheIndexBytes = [int64]0
            $state.cacheDataOffset = [int64]0
        } elseif (-not $state) {
            $state = New-BcState
        }
        $state.status = 'installing'
        $state.jobId = $JobId
        $state.packageVersion = $pkgVersion
        $state.driverSha256 = $srcHash
        $state.cacheDiskNumber = $cacheDiskNumber
        $state.targetDriveLetter = $targetLetter
        $state.lastError = ''
        if (-not $state.bootTimeAtInstall) { $state.bootTimeAtInstall = '' }
        if (Test-BcHasStep $state 'driver_installed') {
            $installedDriverPath = Join-Path $env:SystemRoot 'System32\drivers\blockcache.sys'
            $installedDriverHash = ''
            if (Test-Path -LiteralPath $installedDriverPath) {
                try { $installedDriverHash = (Get-FileHash -LiteralPath $installedDriverPath -Algorithm SHA256).Hash.ToUpperInvariant() } catch { }
            }
            if ($installedDriverHash -ne $srcHash) {
                Write-BcLog ("previously completed driver_installed step no longer matches package driver; will reinstall. current=" + $installedDriverHash + " expected=" + $srcHash)
                $state.stepsCompleted = @($state.stepsCompleted | Where-Object { $_ -ne 'driver_installed' })
            }
        }
        Set-BcState $state
        $script:InstallState = $state

        if (-not (Test-BcHasStep $state 'driver_installed')) {
            Write-BcStep '安装驱动文件与证书'
            Install-BcDriverFile -Source $driverSrc -ExpectedHash $srcHash
            Add-BcCompletedStep $state 'driver_installed'; Set-BcState $state
        } else { Write-BcLog 'step driver_installed already completed' }

        if (-not (Test-BcHasStep $state 'service_installed')) {
            Write-BcStep '注册开机服务 bcok3'
            Install-BcServiceRegistration
            Add-BcCompletedStep $state 'service_installed'; Set-BcState $state
        } else { Write-BcLog 'step service_installed already completed' }

        if (-not (Test-BcHasStep $state 'filter_registered')) {
            Write-BcStep '注册卷过滤器 UpperFilters'
            Install-BcFilterRegistration
            Add-BcCompletedStep $state 'filter_registered'; Set-BcState $state
        } else { Write-BcLog 'step filter_registered already completed' }

        if (-not (Test-BcHasStep $state 'params_safe')) {
            Write-BcStep '写入禁用/安全参数'
            Write-BcSafeParameters
            Add-BcCompletedStep $state 'params_safe'; Set-BcState $state
        } else { Write-BcLog 'step params_safe already completed' }

        $cacheLetter = ''
        if (-not (Test-BcHasStep $state 'cache_formatted')) {
            Format-BcCacheDisk -DiskNumber $cacheDiskNumber | ForEach-Object { $cacheLetter = [string]$_ }
            $state.cacheDriveLetter = $cacheLetter
            Add-BcCompletedStep $state 'cache_formatted'; Set-BcState $state
        } else {
            Ensure-BcCacheDiskOnline -DiskNumber $cacheDiskNumber
            $cacheLetter = Get-BcDiskVolumeLetter -DiskNumber $cacheDiskNumber -Preferred ([string]$state.cacheDriveLetter)
            $state.cacheDriveLetter = $cacheLetter
            Write-BcLog ('reusing formatted cache volume ' + $cacheLetter)
        }

        $vol = Get-Volume -DriveLetter $cacheLetter -ErrorAction Stop
        $volumeFreeBytes = [int64]$vol.SizeRemaining
        $maxDataAfterFormat = Get-BcMaxDataBytesForDisk -DiskBytes $volumeFreeBytes
        if ($null -eq $maxDataAfterFormat) { throw ('缓存卷可用空间不足，无法建立缓存文件（可用 ' + (Format-BcBytes $volumeFreeBytes) + '）') }
        $postCap = Test-BcCapacityRequest -DataBytes $dataBytes -DiskBytes $volumeFreeBytes -TotalRamBytes $totalRamBytes
        if (-not $postCap.Ok) {
            throw ("缓存容量校验失败（格式化后卷可用空间 " + (Format-BcBytes $volumeFreeBytes) + "）：" + $postCap.Error + '。未写入缓存文件。')
        }
        $layout = Get-BcLayoutForDataBytes -DataBytes $dataBytes
        if ($null -eq $layout -or [int64]$layout.DataBytes -ne $dataBytes -or [int64]$layout.FileBytes -ne [int64]$postCap.Layout.FileBytes -or [int64]$layout.FileBytes -gt ($volumeFreeBytes - 16MB)) {
            throw '缓存布局复核不一致，已停止创建缓存文件'
        }
        Write-BcLog ("capacity post-format OK volumeSize=" + [int64]$vol.Size + " volumeFree=" + $volumeFreeBytes + " maxDataByFree=" + $maxDataAfterFormat + " dataBytes=" + $layout.DataBytes + " fileBytes=" + $layout.FileBytes)
        Write-BcStep ('创建缓存文件，容量 ' + (Format-BcBytes $layout.DataBytes) + '，文件 ' + (Format-BcBytes $layout.FileBytes))
        New-BcL2File -DriveLetter $cacheLetter -FileBytes ([int64]$layout.FileBytes) | ForEach-Object { $winFile = [string]$_ }
        $l2Path = ('\??\{0}:\blockcache.bin' -f $cacheLetter)
        $state.cacheDriveLetter = $cacheLetter
        $state.cacheFilePath = $l2Path
        $state.cacheFileBytes = [int64]$layout.FileBytes
        $state.cacheDataBytes = [int64]$layout.DataBytes
        $state.cacheBlocks = [int64]$layout.Blocks
        $state.cacheLayoutVersion = 3
        $state.cacheIndexBytes = [int64]$layout.IndexBytes
        $state.cacheDataOffset = [int64]$layout.DataOffset
        Add-BcCompletedStep $state 'l2_created'; Set-BcState $state

        Write-BcStep '写入启用参数（下次开机自动附加并打开缓存）'
        Write-BcEnabledParameters -TargetDriveLetter $targetLetter -L2Path $l2Path
        $verify = Get-BcParameters
        if ([int]$verify.Disabled -ne 0 -or [int]$verify.AutoAttach -ne 1 -or [int]$verify.MaxBootAttempt -ne 2147483647 -or [string]$verify.AutoL2Path -ne $l2Path -or [string]$verify.TargetVolume -ne ("\DosDevices\{0}:" -f $targetLetter)) {
            throw '启用参数写入后读回校验失败'
        }
        Add-BcCompletedStep $state 'params_enabled'
        $state.status = 'pending_reboot'
        $state.bootTimeAtInstall = (Get-BcCurrentBootTimeUtc).ToString('o')
        $state.lastError = ''
        Set-BcState $state
        $result.ok = $true
        $result.rebootRequired = $true
        $result.cacheBytes = [int64]$layout.DataBytes
        $result.cacheLetter = $cacheLetter
        $result.targetLetter = $targetLetter
        $result.state = $state
        $result.message = ('安装完成：缓存盘 {0}:，目标盘 {1}:，缓存容量 {2}（文件 {3}）。请重启电脑完成启用。' -f $cacheLetter, $targetLetter, (Format-BcBytes $layout.DataBytes), (Format-BcBytes $layout.FileBytes))
        Write-BcLog ("INSTALL OK " + $result.message)
        Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
        exit 0
    }
    elseif ($mode -eq 'resume') {
        $targetLetter = $resumeTargetLetter
        $cacheLetter = $resumeCacheLetter
        $l2Path = ('\??\{0}:\blockcache.bin' -f $cacheLetter)
        Write-BcStep '恢复启用参数'
        Write-BcEnabledParameters -TargetDriveLetter $targetLetter -L2Path $l2Path
        $state.cacheFilePath = $l2Path
        $state.status = 'pending_reboot'
        $state.bootTimeAtInstall = (Get-BcCurrentBootTimeUtc).ToString('o')
        $state.lastError = ''
        Set-BcState $state
        $result.ok = $true; $result.rebootRequired = $true
        $result.cacheBytes = [int64]$state.cacheDataBytes
        $result.cacheLetter = $cacheLetter; $result.targetLetter = $targetLetter; $result.state = $state
        $result.message = '已恢复加速配置，请重启电脑。'
        Write-BcStep $result.message
        Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
        exit 0
    }
    elseif ($mode -eq 'repair') {
        $targetLetter = $repairTargetLetter
        $cacheDisk = $repairCacheDisk
        $expectedBytes = $expectedRepairBytes
        # Offline disks were already rejected in read-only preflight; this only defends against a concurrent offline/read-only transition after MutationStarted.
        Ensure-BcCacheDiskOnline -DiskNumber $cacheDisk
        $cacheLetter = $repairCacheLetter
        $vol = Get-Volume -DriveLetter $cacheLetter -ErrorAction Stop
        if ($vol.IsReadOnly) { try { Set-Volume -DriveLetter $cacheLetter -ReadOnly $false -ErrorAction Stop } catch { Write-BcLog ("Set-Volume readonly warning: " + $_.Exception.Message) } }
        $existingRepairPath = ('{0}:\blockcache.bin' -f $cacheLetter)
        $existingRepairOk = $false
        if (Test-Path -LiteralPath $existingRepairPath) {
            $fiRepair = Get-Item -LiteralPath $existingRepairPath -Force -ErrorAction Stop
            if ($fiRepair.Length -eq $expectedBytes) { $existingRepairOk = $true }
        }
        if (-not $existingRepairOk -and $expectedBytes -gt [int64]$vol.SizeRemaining) {
            throw ("缓存卷可用空间不足以重建缓存文件（需要 " + $expectedBytes + " 字节，可用 " + [int64]$vol.SizeRemaining + " 字节）；原容量保持不变，请重新配置或清理并卸载。")
        }
        New-BcL2File -DriveLetter $cacheLetter -FileBytes $expectedBytes | ForEach-Object { $winFile = [string]$_ }
        Write-BcLog ("L2 file ready for repair: " + $winFile + " bytes=" + $expectedBytes)
        $l2Path = ('\??\{0}:\blockcache.bin' -f $cacheLetter)
        $state.cacheDriveLetter = $cacheLetter
        $state.cacheFilePath = $l2Path
        $state.cacheFileBytes = $expectedBytes
        Set-BcState $state
        if ($testMode -and -not (Test-BcTestSigningActive)) {
            Write-BcStep '测试签名已配置但本次启动尚未生效，改为下次开机自动启用'
            Write-BcEnabledParameters -TargetDriveLetter $targetLetter -L2Path $l2Path
            $state.status = 'pending_reboot'
            $state.bootTimeAtInstall = (Get-BcCurrentBootTimeUtc).ToString('o')
            $state.lastError = ''
            Set-BcState $state
            $result.ok = $true; $result.rebootRequired = $true
            $result.cacheBytes = [int64]$state.cacheDataBytes
            $result.cacheLetter = $cacheLetter; $result.targetLetter = $targetLetter; $result.state = $state
            $result.message = '已开启 Windows 测试签名并导入测试证书；请重启电脑，重启后将自动启用缓存。'
            Write-BcLog ("REPAIR PENDING REBOOT " + $result.message)
            Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
            exit 0
        }
        $ready = Start-BcCachingNow -TargetLetter $targetLetter -L2Path $l2Path
        $state.status = 'running'
        $state.lastError = ''
        Set-BcState $state
        $result.ok = $true; $result.rebootRequired = $false
        $result.cacheBytes = [int64]$state.cacheDataBytes
        $result.cacheLetter = $cacheLetter; $result.targetLetter = $targetLetter; $result.state = $state
        $result.message = ('缓存已重新启动：目标盘 {0}:，卷 {1}，容量 {2}。' -f $targetLetter, $ready.VolumeId, (Format-BcBytes $ready.TotalBytes))
        Write-BcLog ("REPAIR OK " + $result.message)
        Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result)
        exit 0
    }
}
catch {
    $msg = $_.Exception.Message
    Write-BcLog ("ERROR: " + $msg)
    Write-BcLog ($_.ScriptStackTrace)
    $result.ok = $false
    $result.message = $msg
    $result.version = ''
    $result.state = $null
    if ($script:MutationStarted -and -not $script:PreflightFailed) {
      try {
        if ($mode -eq 'install' -or $mode -eq 'reconfigure') {
            if ($state -or (Test-BcServiceExists)) { Write-BcSafeParameters }
            if ($state) {
                $state.status = 'failed'
                $state.lastError = $msg
                $state.jobId = $JobId
                Set-BcState $state
                $result.state = $state
            }
        } elseif ($mode -eq 'repair') {
            Write-BcSafeParameters
            if ($state) {
                $state.lastError = $msg
                if ($state.status -eq 'running') { $state.status = 'pending_reboot' }
                Set-BcState $state
                $result.state = $state
            }
        } elseif ($mode -eq 'resume') {
            Write-BcSafeParameters
            if ($state) {
                $state.status = 'stopped'
                $state.lastError = $msg
                Set-BcState $state
                $result.state = $state
            }
        }
      } catch { Write-BcLog ("safe failure handling failed: " + $_.Exception.Message) }
    } else {
        Write-BcLog 'preflight rejected request before any state/cache/disk/driver writes; failure handling skipped'
    }
    try { Write-BcJobResult -JobId $JobId -Result ([pscustomobject]$result) } catch { }
    exit 1
}
finally {
    if ($lockTaken) { Exit-BcOperationLock }
}
