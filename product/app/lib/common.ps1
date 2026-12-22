$script:BcProductName = '机械盘加速'
$script:BcServiceName = 'bcok3'
$script:BcClassKey = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{71a27cdd-812a-11d0-bec7-08002be2092f}'
$script:BcServiceKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\bcok3'
$script:BcParamsKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\bcok3\Parameters'
$script:BcControlDevice = '\\.\BlockCacheCtrl'
$script:BcLogFile = $null
$script:BcOpMutex = $null

if (-not ('BCProductNative' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class BCProductNative {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool MoveFileExW(string existing, string target, uint flags);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "MoveFileExW")]
    public static extern bool MoveFileExDelayedW(string existing, IntPtr target, uint flags);
}
'@
}

function Get-BcRoot {
    Join-Path $env:ProgramData 'BlockCache'
}
function Get-BcJobsDir { Join-Path (Get-BcRoot) 'jobs' }
function Get-BcLogsDir { Join-Path (Get-BcRoot) 'logs' }
function Get-BcStatePath { Join-Path (Get-BcRoot) 'state.json' }
function Get-BcJobResultPath([string]$JobId) { Join-Path (Get-BcJobsDir) ("job-$JobId.json") }
function Get-BcJobLogPath([string]$JobId) { Join-Path (Get-BcJobsDir) ("job-$JobId.log") }

function Initialize-BcDirectories {
    foreach ($d in @((Get-BcRoot), (Get-BcJobsDir), (Get-BcLogsDir))) {
        if (-not (Test-Path -LiteralPath $d)) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
    }
}

function Start-BcLog {
    param([string]$Name = 'product', [string]$JobId = '')
    Initialize-BcDirectories
    if ($JobId) {
        $script:BcLogFile = Get-BcJobLogPath $JobId
    } else {
        $ts = Get-Date -Format 'yyyyMMdd-HHmmss'
        $script:BcLogFile = Join-Path (Get-BcLogsDir) ("$Name-$ts.log")
    }
    Write-BcLog ("==== " + $Name + " start ====")
    return $script:BcLogFile
}

function Write-BcLog {
    param([string]$Message)
    if (-not $script:BcLogFile) { return }
    $line = ('{0} {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff'), $Message)
    try {
        [IO.File]::AppendAllText($script:BcLogFile, $line + [Environment]::NewLine, (New-Object Text.UTF8Encoding($false)))
    } catch { }
}

function Write-BcStep {
    param([string]$Message)
    Write-BcLog ("[STEP] " + $Message)
}

function Read-BcJsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $text = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return ($text | ConvertFrom-Json)
}

function Write-BcJsonAtomic {
    param([string]$Path, $Object, [int]$Depth = 12)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    $json = $Object | ConvertTo-Json -Depth $Depth
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    if (-not [BCProductNative]::MoveFileExW($tmp, $Path, 1 -bor 8)) {
        $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        throw (New-Object ComponentModel.Win32Exception($err, "atomic write failed: $Path"))
    }
}

function New-BcState {
    [pscustomobject]@{
        schemaVersion = 1
        packageVersion = ''
        driverSha256 = ''
        status = ''
        jobId = ''
        cacheDiskNumber = -1
        targetDriveLetter = ''
        cacheDriveLetter = ''
        cacheFilePath = ''
        cacheFileBytes = [int64]0
        cacheDataBytes = [int64]0
        cacheBlocks = 0
        cacheLayoutVersion = 0
        cacheIndexBytes = [int64]0
        cacheDataOffset = [int64]0
        stepsCompleted = @()
        bootTimeAtInstall = ''
        createdAt = ''
        updatedAt = ''
        lastError = ''
    }
}

function Get-BcState {
    try {
        $loaded = Read-BcJsonFile (Get-BcStatePath)
        if ($null -ne $loaded) {
            if ($null -eq $loaded.PSObject.Properties['cacheLayoutVersion']) { $loaded | Add-Member -NotePropertyName cacheLayoutVersion -NotePropertyValue 0 }
            if ($null -eq $loaded.PSObject.Properties['cacheIndexBytes']) { $loaded | Add-Member -NotePropertyName cacheIndexBytes -NotePropertyValue ([int64]0) }
            if ($null -eq $loaded.PSObject.Properties['cacheDataOffset']) { $loaded | Add-Member -NotePropertyName cacheDataOffset -NotePropertyValue ([int64]0) }
        }
        return $loaded
    } catch { Write-BcLog ("state read failed: " + $_.Exception.Message); return $null }
}

function Set-BcState {
    param($State)
    $now = (Get-Date).ToUniversalTime().ToString('o')
    if (-not $State.PSObject.Properties['createdAt'] -or -not $State.createdAt) { $State | Add-Member -NotePropertyName createdAt -NotePropertyValue $now -Force }
    $State | Add-Member -NotePropertyName updatedAt -NotePropertyValue $now -Force
    Write-BcJsonAtomic -Path (Get-BcStatePath) -Object $State
}

function Add-BcCompletedStep {
    param($State, [string]$Step)
    $list = @($State.stepsCompleted)
    if ($list -notcontains $Step) { $list += $Step }
    $State | Add-Member -NotePropertyName stepsCompleted -NotePropertyValue ([string[]]$list) -Force
}
function Test-BcHasStep {
    param($State, [string]$Step)
    if ($null -eq $State) { return $false }
    return (@($State.stepsCompleted) -contains $Step)
}

function Test-BcAdministrator {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-BcIsHyperV {
    try {
        $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
        return [bool](($cs.Manufacturer -match 'Microsoft') -and ($cs.Model -match 'Virtual Machine'))
    } catch { return $false }
}

function Get-BcDriverIsTestSigned {
    param([string]$DriverPath, [string]$CertPath)
    if (-not (Test-Path -LiteralPath $DriverPath)) { throw "找不到驱动文件：$DriverPath" }
    $sig = Get-AuthenticodeSignature -LiteralPath $DriverPath -ErrorAction Stop
    if ($sig.Status -ne 'Valid') { throw "驱动数字签名无效：$($sig.Status)" }
    if (-not $sig.SignerCertificate) { throw '驱动缺少签名证书信息' }
    if ($CertPath -and (Test-Path -LiteralPath $CertPath)) {
        $cert = Get-PfxCertificate -FilePath $CertPath -ErrorAction Stop
        if ($cert.Thumbprint -eq $sig.SignerCertificate.Thumbprint) { return $true }
    }
    return [bool]($sig.SignerCertificate.Subject -match 'BlockCache Test Driver')
}

function Assert-BcWriteAllowed {
    param([bool]$IsTestMode, [bool]$IsVm, [switch]$AllowTestSignedPhysical)
    if ($IsTestMode -and -not $IsVm -and -not $AllowTestSignedPhysical) {
        throw '当前包内驱动使用测试证书签名。真机需要显式同意启用 Windows 测试签名模式（关闭 Secure Boot、开启 testsigning 并信任随包测试证书）后才能安装或启用。'
    }
}

function Test-BcSecureBootEnabled {
    try { return [bool](Confirm-SecureBootUEFI -ErrorAction Stop) } catch { return $false }
}

function Test-BcTestSigningConfigured {
    try {
        $enum = (& bcdedit.exe /enum '{current}' 2>&1 | Out-String)
        return [bool]($enum -match '(?im)^\s*testsigning\s+Yes\s*$')
    } catch { return $false }
}

function Test-BcTestSigningActive {
    try {
        $opt = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name SystemStartOptions -ErrorAction Stop).SystemStartOptions
        return [bool]([string]$opt -match '\bTESTSIGNING\b')
    } catch { return $false }
}

function Test-BcDriverSupportsV3 {
    param([uint32]$Version)
    return ($Version -ge 0x00030000)
}

function Write-BcJobResult {
    param([string]$JobId, $Result)
    $obj = [pscustomobject]@{}
    foreach ($p in $Result.PSObject.Properties) { $obj | Add-Member -NotePropertyName $p.Name -NotePropertyValue $p.Value -Force }
    $obj | Add-Member -NotePropertyName jobId -NotePropertyValue $JobId -Force
    $obj | Add-Member -NotePropertyName finishedAt -NotePropertyValue ((Get-Date).ToUniversalTime().ToString('o')) -Force
    Write-BcJsonAtomic -Path (Get-BcJobResultPath $JobId) -Object $obj
}

function Read-BcJobResult {
    param([string]$JobId)
    try { return Read-BcJsonFile (Get-BcJobResultPath $JobId) } catch { return $null }
}

function Get-BcLogTail {
    param([string]$JobId, [int]$Lines = 1)
    $p = Get-BcJobLogPath $JobId
    if (-not (Test-Path -LiteralPath $p)) { return '' }
    try {
        $all = @([IO.File]::ReadAllLines($p, [Text.Encoding]::UTF8))
        if ($all.Count -eq 0) { return '' }
        $start = [Math]::Max(0, $all.Count - $Lines)
        return (($all[$start..($all.Count - 1)]) -join "`n")
    } catch { return '' }
}

function Copy-BcUtf8Bom {
    param([string]$Source, [string]$Destination)
    $dir = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $text = [IO.File]::ReadAllText($Source, [Text.Encoding]::UTF8)
    [IO.File]::WriteAllText($Destination, $text, (New-Object Text.UTF8Encoding($true)))
}

function Schedule-BcFileDeleteOnReboot {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    if (-not [BCProductNative]::MoveFileExDelayedW($Path, [IntPtr]::Zero, 4)) {
        $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
        throw (New-Object ComponentModel.Win32Exception($err, "schedule delete failed: $Path"))
    }
    return $true
}

function Get-BcServiceInfo {
    if (-not (Test-Path -LiteralPath $script:BcServiceKey)) { return $null }
    $k = Get-ItemProperty -LiteralPath $script:BcServiceKey -ErrorAction Stop
    $o = [ordered]@{ Exists = $true }
    foreach ($n in @('Start','Type','ImagePath','Group','DisplayName','ErrorControl')) {
        $v = $null
        if ($k.PSObject.Properties[$n]) { $v = $k.$n }
        $o[$n] = $v
    }
    $o.Parameters = Get-BcParameters
    return [pscustomobject]$o
}
function Test-BcServiceExists { return (Test-Path -LiteralPath $script:BcServiceKey) }

function Get-BcParameters {
    $o = [ordered]@{
        Disabled = $null; BootAttempt = $null; MaxBootAttempt = $null
        TargetVolume = $null; AutoAttach = $null; AutoL2Path = $null
        AutoAttachStart = $null; AutoAttachOk = $null; AutoAttachFail = $null
        AutoAttachStatus = $null; AutoAttachAttempts = $null; AutoL2Opened = $null
        AutoAttachVolume = $null
    }
    if (Test-Path -LiteralPath $script:BcParamsKey) {
        $k = Get-ItemProperty -LiteralPath $script:BcParamsKey -ErrorAction Stop
        foreach ($n in @($o.Keys)) {
            if ($k.PSObject.Properties[$n]) { $o[$n] = $k.$n }
        }
    }
    return [pscustomobject]$o
}

function Set-BcRegValue {
    param([string]$Path, [string]$Name, $Value, [string]$Type = 'DWord')
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -Path $Path -Force | Out-Null }
    $propType = $null
    switch ($Type) {
        'DWord' { $propType = 'DWord' }
        'String' { $propType = 'String' }
        'ExpandString' { $propType = 'ExpandString' }
        'MultiString' { $propType = 'MultiString' }
        default { throw "unsupported registry type: $Type" }
    }
    New-ItemProperty -LiteralPath $Path -Name $Name -Value $Value -PropertyType $propType -Force | Out-Null
}
function Remove-BcRegValue {
    param([string]$Path, [string]$Name)
    if (Test-Path -LiteralPath $Path) {
        if ((Get-Item -LiteralPath $Path).Property -contains $Name) {
            Remove-ItemProperty -LiteralPath $Path -Name $Name -Force -ErrorAction SilentlyContinue
        }
    }
}

function Clear-BcAutoMarks {
    foreach ($n in @('AutoAttachStart','AutoAttachOk','AutoAttachFail','AutoAttachStatus','AutoAttachAttempts','AutoL2Opened','AutoAttachVolume')) {
        Remove-BcRegValue -Path $script:BcParamsKey -Name $n
    }
}

function Write-BcSafeParameters {
    if (-not (Test-Path -LiteralPath $script:BcParamsKey)) { New-Item -Path $script:BcParamsKey -Force | Out-Null }
    Set-BcRegValue $script:BcParamsKey 'Disabled' 1 'DWord'
    Set-BcRegValue $script:BcParamsKey 'AutoAttach' 0 'DWord'
    Set-BcRegValue $script:BcParamsKey 'BootAttempt' 0 'DWord'
    Set-BcRegValue $script:BcParamsKey 'MaxBootAttempt' 2147483647 'DWord'
    Set-BcRegValue $script:BcParamsKey 'TargetVolume' '' 'String'
    Set-BcRegValue $script:BcParamsKey 'AutoL2Path' '' 'String'
    Clear-BcAutoMarks
}

function Write-BcEnabledParameters {
    param([string]$TargetDriveLetter, [string]$L2Path)
    $l = ([string]$TargetDriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
    if ($l -notmatch '^[A-Z]$') { throw "目标盘符无效：$TargetDriveLetter" }
    if (-not $L2Path) { throw 'L2 路径为空' }
    if (-not (Test-Path -LiteralPath $script:BcParamsKey)) { New-Item -Path $script:BcParamsKey -Force | Out-Null }
    Set-BcRegValue $script:BcParamsKey 'Disabled' 0 'DWord'
    Set-BcRegValue $script:BcParamsKey 'AutoAttach' 1 'DWord'
    Set-BcRegValue $script:BcParamsKey 'BootAttempt' 0 'DWord'
    Set-BcRegValue $script:BcParamsKey 'MaxBootAttempt' 2147483647 'DWord'
    Set-BcRegValue $script:BcParamsKey 'TargetVolume' ("\DosDevices\{0}:" -f $l) 'String'
    Set-BcRegValue $script:BcParamsKey 'AutoL2Path' $L2Path 'String'
    Clear-BcAutoMarks
}

function Write-BcStoppedParameters {
    # 停止加速时保留 TargetVolume 和 AutoL2Path，方便之后恢复
    if (-not (Test-Path -LiteralPath $script:BcParamsKey)) { New-Item -Path $script:BcParamsKey -Force | Out-Null }
    Set-BcRegValue $script:BcParamsKey 'Disabled' 1 'DWord'
    Set-BcRegValue $script:BcParamsKey 'AutoAttach' 0 'DWord'
    Set-BcRegValue $script:BcParamsKey 'BootAttempt' 0 'DWord'
    Set-BcRegValue $script:BcParamsKey 'MaxBootAttempt' 2147483647 'DWord'
    Clear-BcAutoMarks
}

function Install-BcServiceRegistration {
    if (-not (Test-Path -LiteralPath $script:BcServiceKey)) { New-Item -Path $script:BcServiceKey -Force | Out-Null }
    Set-BcRegValue $script:BcServiceKey 'Type' 1 'DWord'
    Set-BcRegValue $script:BcServiceKey 'Start' 0 'DWord'
    Set-BcRegValue $script:BcServiceKey 'ErrorControl' 1 'DWord'
    Set-BcRegValue $script:BcServiceKey 'ImagePath' '\SystemRoot\System32\drivers\blockcache.sys' 'ExpandString'
    Set-BcRegValue $script:BcServiceKey 'DisplayName' $script:BcProductName 'String'
    Set-BcRegValue $script:BcServiceKey 'Group' 'PnP Filter' 'String'
    if (-not (Test-Path -LiteralPath $script:BcParamsKey)) { New-Item -Path $script:BcParamsKey -Force | Out-Null }
}

function Test-BcFilterRegistered {
    try {
        $k = Get-ItemProperty -LiteralPath $script:BcClassKey -ErrorAction Stop
        $v = @()
        if ($k.PSObject.Properties['UpperFilters']) { $v = @($k.UpperFilters) }
        return ($v -contains $script:BcServiceName)
    } catch { return $false }
}
function Install-BcFilterRegistration {
    $k = Get-ItemProperty -LiteralPath $script:BcClassKey -ErrorAction Stop
    $v = @()
    if ($k.PSObject.Properties['UpperFilters']) { $v = @($k.UpperFilters) }
    if ($v -notcontains $script:BcServiceName) { $v += $script:BcServiceName }
    Set-ItemProperty -LiteralPath $script:BcClassKey -Name 'UpperFilters' -Value ([string[]]$v) -ErrorAction Stop
}
function Remove-BcFilterRegistration {
    try {
        $k = Get-ItemProperty -LiteralPath $script:BcClassKey -ErrorAction Stop
        if (-not $k.PSObject.Properties['UpperFilters']) { return }
        $v = @($k.UpperFilters | Where-Object { $_ -ne $script:BcServiceName })
        Set-ItemProperty -LiteralPath $script:BcClassKey -Name 'UpperFilters' -Value ([string[]]$v) -ErrorAction Stop
    } catch { }
}

function Get-BcCurrentBootTimeUtc {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    return $os.LastBootUpTime.ToUniversalTime()
}
function Get-BcUptimeSeconds {
    return ((Get-Date).ToUniversalTime() - (Get-BcCurrentBootTimeUtc)).TotalSeconds
}

function Enter-BcOperationLock {
    $m = New-Object System.Threading.Mutex($false, 'Global\BlockCacheOps')
    $got = $false
    try { $got = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
    if (-not $got) { $m.Dispose(); throw '另一个安装、停止或卸载操作正在进行，请稍候再试。' }
    $script:BcOpMutex = $m
}
function Exit-BcOperationLock {
    if ($script:BcOpMutex) {
        try { $script:BcOpMutex.ReleaseMutex() } catch { }
        try { $script:BcOpMutex.Dispose() } catch { }
        $script:BcOpMutex = $null
    }
}

function Format-BcBytes {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MiB' -f ($Bytes / 1MB)) }
    return ('{0:N0} B' -f $Bytes)
}
