# ai-diagnose.ps1 — BlockCache 只读诊断快照，供用户或 AI 在提交公开 Issue 前使用。
# 不安装/卸载/启停服务，不改注册表或启动配置，不联网，不读取加密密钥。
# 输出为 Markdown；自动采集字段先脱敏。Windows PowerShell 5.1+ / PowerShell 7 可用。

[CmdletBinding()]
param(
    [switch]$NoLogs
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\ai-redact.ps1')

$root = Split-Path -Parent $PSScriptRoot
$appDir = Join-Path $root 'app'
$lines = New-Object 'System.Collections.Generic.List[string]'

function Add-Line([string]$Text = '') { [void]$lines.Add($Text) }
function Safe-Text([AllowNull()][string]$Text, [int]$Max = 360) {
    if ($null -eq $Text) { return '' }
    $clean = (Protect-BcAiText -Text $Text) -replace '[\r\n\t]+', ' '
    $clean = ($clean -replace '\s{2,}', ' ').Trim()
    if ($clean.Length -gt $Max) { $clean = $clean.Substring(0, $Max) + '…' }
    return $clean
}
function Get-OptionalProp($Object, [string]$Name) {
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}
function Get-FileSnapshot([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try {
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        $hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash
        $sig = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
        $subject = ''
        if ($null -ne $sig.SignerCertificate) { $subject = Safe-Text ([string]$sig.SignerCertificate.Subject) 180 }
        return [pscustomobject]@{ Size = $item.Length; Sha256 = $hash; SignatureStatus = [string]$sig.Status; Signer = $subject; Error = '' }
    } catch {
        return [pscustomobject]@{ Size = -1; Sha256 = ''; SignatureStatus = '读取失败'; Signer = ''; Error = (Safe-Text $_.Exception.Message) }
    }
}

Add-Line '### 自动采集的快照（ai-diagnose 只读）'
Add-Line ''
Add-Line ('- 采集时间（UTC）：' + [DateTime]::UtcNow.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture))
Add-Line '- 采集脚本版本：1.0.0；自动字段已脱敏，只保留定位问题所需的环境/状态摘要。'

# 发布包信息（只读取 VERSION.txt 的白名单字段）。
$version = @{}
$versionPath = Join-Path $appDir 'driver\VERSION.txt'
if (Test-Path -LiteralPath $versionPath -PathType Leaf) {
    try {
        foreach ($row in @(Get-Content -LiteralPath $versionPath -Encoding UTF8 -ErrorAction Stop)) {
            $text = [string]$row
            $idx = $text.IndexOf('=')
            if ($idx -gt 0) { $version[$text.Substring(0, $idx).Trim()] = $text.Substring($idx + 1).Trim() }
        }
    } catch { }
}
Add-Line ''
Add-Line '#### 发布包与版本'
if ($version.Count -gt 0) {
    foreach ($key in @('package', 'version', 'driver_build', 'signature')) {
        if ($version.ContainsKey($key)) { Add-Line ('- ' + $key + '：' + (Safe-Text ([string]$version[$key]) 160)) }
    }
    if ($version.ContainsKey('driver_sha256')) { Add-Line ('- 发布包内驱动 SHA-256：' + (Safe-Text ([string]$version['driver_sha256']) 80)) }
} else {
    Add-Line '- 未从完整发布包运行，或缺少 app\driver\VERSION.txt。'
}
$bundled = Get-FileSnapshot (Join-Path $appDir 'driver\blockcache.sys')
if ($null -ne $bundled) {
    Add-Line ('- 发布包内驱动文件：' + $bundled.Size + ' 字节；SHA-256=' + $bundled.Sha256 + '；Authenticode=' + $bundled.SignatureStatus + $(if ($bundled.Signer) { '；签名者=' + $bundled.Signer } else { '' }))
    if ($version.ContainsKey('driver_sha256') -and ([string]$version['driver_sha256']) -match '^[0-9A-Fa-f]{64}$') {
        $expectedHash = ([string]$version['driver_sha256']).ToUpperInvariant()
        if ($bundled.Sha256 -eq $expectedHash) { Add-Line '- 随包驱动与 VERSION.txt 预期哈希：一致' }
        else { Add-Line ('- 随包驱动与 VERSION.txt 预期哈希：不一致（预期 ' + $expectedHash + '）') }
    } else {
        Add-Line '- 随包驱动与 VERSION.txt 预期哈希：无法核对（版本清单缺少有效的 driver_sha256）'
    }
} else {
    Add-Line '- 发布包内未找到 app\driver\blockcache.sys。'
}

# 操作系统与权限。
Add-Line ''
Add-Line '#### 系统与安全启动状态'
try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    Add-Line ('- Windows：' + (Safe-Text ([string]$os.Caption) 120) + '；版本 ' + $os.Version + '；内部版本 ' + $os.BuildNumber + '；' + $os.OSArchitecture)
} catch { Add-Line ('- Windows 版本：读取失败（' + (Safe-Text $_.Exception.Message) + '）') }

$isAdmin = $false
try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    $isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }
Add-Line ('- 当前 PowerShell 是否管理员：' + $(if ($isAdmin) { '是' } else { '否' }))

try {
    $cs = Get-CimInstance -ClassName Win32_ComputerSystem -ErrorAction Stop
    $maker = [string]$cs.Manufacturer
    $model = [string]$cs.Model
    if ($maker -match 'Microsoft' -and $model -match 'Virtual Machine') {
        Add-Line '- 虚拟化：Hyper-V 虚拟机（产品内置检测应识别为虚拟机）'
    } elseif ($maker -match 'VMware|VirtualBox|QEMU|Xen|Parallels|innotek') {
        Add-Line '- 虚拟化：疑似非 Hyper-V 虚拟机（产品只自动识别 Hyper-V，可能需要显式测试签名/物理机确认参数）'
    } else {
        Add-Line '- 虚拟化：未识别为 Hyper-V 虚拟机（可能是物理机或其他虚拟化平台）'
    }
} catch { Add-Line '- 虚拟化：读取失败' }

$sbText = '无法读取'
try {
    $sb = Confirm-SecureBootUEFI -ErrorAction Stop
    if ($sb) { $sbText = '已开启' } else { $sbText = '已关闭' }
} catch {
    $msg = [string]$_.Exception.Message
    if ($msg -match 'not supported|不支持|Cmdlet not recognized|无法识别') { $sbText = '固件不支持 UEFI Secure Boot 或当前无法读取' }
    else {
        # 某些系统上 Confirm-SecureBootUEFI 需要管理员；只读注册表状态可作为无提权回退。
        try {
            $sbReg = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State' -Name UEFISecureBootEnabled -ErrorAction Stop).UEFISecureBootEnabled
            if ([int]$sbReg -eq 1) { $sbText = '已开启（来自只读注册表状态）' }
            elseif ([int]$sbReg -eq 0) { $sbText = '已关闭（来自只读注册表状态）' }
            else { $sbText = '无法读取' }
        } catch { $sbText = '无法读取（非管理员或旧系统，可由管理员用 Confirm-SecureBootUEFI 查询）' }
    }
}
Add-Line ('- UEFI Secure Boot：' + $sbText)

$testSignConfigured = '未知'
$bcdExe = Join-Path $env:SystemRoot 'System32\bcdedit.exe'
if (Test-Path -LiteralPath $bcdExe -PathType Leaf) {
    try {
        $bcdOutput = (& $bcdExe /enum '{current}' 2>&1 | Out-String)
        if ($LASTEXITCODE -eq 0) {
            if ($bcdOutput -match '(?im)^\s*testsigning\s+(\S+)') {
                if ($Matches[1] -ieq 'Yes') { $testSignConfigured = '已配置开启' } else { $testSignConfigured = '已配置关闭' }
            } else { $testSignConfigured = '未配置（默认关闭）' }
        }
    } catch { }
}
$testSignActive = '未知（尚未重启或无法读取启动选项）'
try {
    $startOptions = [string](Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name SystemStartOptions -ErrorAction Stop).SystemStartOptions
    if ($startOptions -match '(?i)\bTESTSIGNING\b') { $testSignActive = '是' } else { $testSignActive = '否' }
} catch { }
Add-Line ('- 测试签名（testsigning）：' + $testSignConfigured + '；当前启动选项显示已生效：' + $testSignActive)

# 已安装驱动和服务/过滤器。
Add-Line ''
Add-Line '#### 已安装的驱动与任务状态'
$installedPath = Join-Path $env:SystemRoot 'System32\drivers\blockcache.sys'
$installed = Get-FileSnapshot $installedPath
if ($null -ne $installed) {
    Add-Line ('- 已安装驱动：存在；' + $installed.Size + ' 字节；SHA-256=' + $installed.Sha256 + '；Authenticode=' + $installed.SignatureStatus + $(if ($installed.Signer) { '；签名者=' + $installed.Signer } else { '' }))
} else {
    Add-Line '- 已安装驱动：未检测到 System32\drivers\blockcache.sys'
}
if ($null -ne $bundled -and $null -ne $installed) {
    if ($bundled.Sha256 -eq $installed.Sha256) { Add-Line '- 随包与已安装驱动哈希：一致' }
    else { Add-Line '- 随包与已安装驱动哈希：不一致（可能仍在使用旧驱动、安装未完成或尚未重启；请结合版本信息确认）' }
} elseif ($null -eq $bundled) {
    Add-Line '- 随包与已安装驱动哈希：无法对比（未找到随包驱动文件）'
} else {
    Add-Line '- 随包与已安装驱动哈希：无法对比（未检测到已安装驱动）'
}
try {
    $svc = Get-Service -Name 'bcok3' -ErrorAction SilentlyContinue
    if ($null -eq $svc) { Add-Line '- 内核服务 bcok3：未安装或已删除' }
    else {
        $startValue = $null
        try { $startValue = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\bcok3' -Name Start -ErrorAction Stop).Start } catch { }
        $startMap = @{ 0 = 'Boot'; 1 = 'System'; 2 = 'Automatic'; 3 = 'Manual'; 4 = 'Disabled' }
        $startName = '未知'
        if ($null -ne $startValue -and $startMap.ContainsKey([int]$startValue)) { $startName = $startMap[[int]$startValue] }
        Add-Line ('- 内核服务 bcok3：状态 ' + [string]$svc.Status + '；启动类型 ' + $startName)
    }
} catch { Add-Line '- 内核服务 bcok3：读取失败' }
try {
    $cls = 'HKLM:\SYSTEM\CurrentControlSet\Control\Class\{71a27cdd-812a-11d0-bec7-08002be2092f}'
    $upper = (Get-ItemProperty -LiteralPath $cls -Name UpperFilters -ErrorAction Stop).UpperFilters
    $registered = (@($upper) -contains 'bcok3')
    Add-Line ('- 卷过滤驱动注册（UpperFilters 含 bcok3）：' + $(if ($registered) { '是' } else { '否' }))
} catch { Add-Line '- 卷过滤驱动注册：无法读取 UpperFilters' }

$statePath = Join-Path $env:ProgramData 'BlockCache\state.json'
Add-Line ''
Add-Line '#### 产品状态 state.json（仅安全白名单字段）'
if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    try {
        $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        foreach ($name in @('status', 'packageVersion')) {
            $v = Get-OptionalProp $state $name
            if ($null -ne $v) { Add-Line ('- ' + $name + '：' + (Safe-Text ([string]$v) 120)) }
        }
        foreach ($name in @('targetDriveLetter', 'cacheDriveLetter')) {
            $v = [string](Get-OptionalProp $state $name)
            if ($v -match '^[A-Za-z]:?$') { Add-Line ('- ' + $name + '：' + $v.Substring(0, 1).ToUpperInvariant() + ':') }
        }
        foreach ($name in @('cacheDiskNumber', 'cacheDataBytes', 'cacheFileBytes')) {
            $v = Get-OptionalProp $state $name
            if ($null -ne $v -and [string]$v -match '^\d+$') { Add-Line ('- ' + $name + '：' + [string]$v) }
        }
        $lastError = Get-OptionalProp $state 'lastError'
        if ($null -ne $lastError -and -not [string]::IsNullOrWhiteSpace([string]$lastError)) {
            Add-Line ('- 最近错误（已脱敏）：' + (Safe-Text ([string]$lastError) 500))
        }
    } catch { Add-Line ('- 读取失败（' + (Safe-Text $_.Exception.Message) + '）') }
} else {
    Add-Line '- 未发现 state.json（可能尚未安装或已卸载）。'
}

# 仅抓取近期日志中的错误/告警摘要，不打包完整日志或作业 JSON。
Add-Line ''
Add-Line '#### 近期日志中的错误/告警摘要'
if ($NoLogs) {
    Add-Line '- 已按 -NoLogs 跳过。'
} else {
    $candidates = New-Object 'System.Collections.Generic.List[object]'
    foreach ($dir in @((Join-Path $env:ProgramData 'BlockCache\logs'), (Join-Path $env:ProgramData 'BlockCache\jobs'))) {
        if (Test-Path -LiteralPath $dir -PathType Container) {
            try {
                foreach ($f in @(Get-ChildItem -LiteralPath $dir -File -Filter '*.log' -ErrorAction Stop | Sort-Object LastWriteTime -Descending | Select-Object -First 6)) {
                    [void]$candidates.Add($f)
                }
            } catch { Add-Line ('- 无法列出某日志目录（' + (Safe-Text $_.Exception.Message) + '）') }
        }
    }
    $chosen = @($candidates | Sort-Object LastWriteTime -Descending | Select-Object -First 4)
    if ($chosen.Count -eq 0) {
        Add-Line '- 未发现可读取的 .log 文件。'
    } else {
        $anyHit = $false
        foreach ($file in $chosen) {
            $label = Safe-Text $file.Name 100
            try {
                $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
                try {
                    $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8, $true)
                    try {
                        $tail = New-Object 'System.Collections.Generic.Queue[string]'
                        while ($null -ne ($row = $reader.ReadLine())) {
                            $tail.Enqueue($row)
                            if ($tail.Count -gt 250) { [void]$tail.Dequeue() }
                        }
                    } finally { $reader.Dispose() }
                } finally { $stream.Dispose() }
                $bad = @($tail | Where-Object { $_ -match '(?i)\b(error|fail(?:ed|ure)?|fatal|exception|timeout|warning|rollback)\b|失败|错误|异常|超时|拒绝|无法|未找到|不匹配' } | Select-Object -Last 8)
                if ($bad.Count -gt 0) {
                    $anyHit = $true
                    Add-Line ('- 文件 ' + $label + '（修改时间 ' + $file.LastWriteTimeUtc.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture) + ' UTC）：')
                    foreach ($entry in $bad) { Add-Line ('  - ' + (Safe-Text ([string]$entry) 320)) }
                }
            } catch {
                Add-Line ('- 文件 ' + $label + ' 读取失败（' + (Safe-Text $_.Exception.Message) + '）')
            }
        }
        if (-not $anyHit) { Add-Line '- 最近 4 个日志中未命中错误/告警关键词。' }
    }
}
Add-Line ''
Add-Line '> 自动采集完毕。日志摘要与用户描述仅供参考；发到公开仓库前请亲自确认没有不希望公开的信息。'

Write-Output ($lines -join "`n")
