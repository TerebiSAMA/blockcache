param(
    [string]$OutputDir = 'dist\机械盘加速',
    [string]$Version = '1.0.2'
)

$ErrorActionPreference = 'Stop'
$workspace = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$productDir = Join-Path $workspace 'product'
$driverSrc = Join-Path $workspace 'build\blockcache-productfix.sys'
$certSrc = Join-Path $workspace 'build\blockcache-test.cer'
$expectedDriverSha = '4B6A8BD1E008EC72734DE23F46A76877EE62576252EE9A843BF4D9318879785B'

function Fail([string]$Message) { throw $Message }
function Assert-True([bool]$Condition, [string]$Message) { if (-not $Condition) { Fail $Message } }

if (-not [IO.Path]::IsPathRooted($OutputDir)) { $OutputDir = Join-Path $workspace $OutputDir }
$outputFull = [IO.Path]::GetFullPath($OutputDir)
$workspaceRoot = [IO.Path]::GetPathRoot($workspace)
$outputRoot = [IO.Path]::GetPathRoot($outputFull)
$outputParent = Split-Path -Parent $outputFull
Assert-True (-not [string]::IsNullOrEmpty($outputParent)) '输出目录不能是磁盘根目录'
Assert-True ($outputFull -ne $workspace) '输出目录不能等于工作区根目录'
Assert-True ($outputFull -ne $productDir) '输出目录不能覆盖 product 源目录'
Assert-True ($outputFull -ne $driverSrc) '输出目录不能是驱动文件'
Assert-True ($outputFull.StartsWith($outputParent + [IO.Path]::DirectorySeparatorChar)) '输出目录解析异常'

$productFull = [IO.Path]::GetFullPath($productDir)
Assert-True ($outputFull -ne $productFull) '输出目录不能等于 product 源目录'
Assert-True ($outputFull -ne (Join-Path $workspace 'build')) '输出目录不能等于 build 目录'
Assert-True ($outputFull -ne (Join-Path $workspace 'docs')) '输出目录不能等于 docs 目录'
Assert-True ($outputFull -ne (Join-Path $workspace 'tests')) '输出目录不能等于 tests 目录'
Assert-True ($outputFull -ne (Join-Path $workspace 'tools')) '输出目录不能等于 tools 目录'

$rootCmdName = '启动机械盘加速.cmd'
$requiredUiFiles = @(
    'app\ui\styles.xaml','app\ui\main.xaml','app\ui\wizard.xaml','app\ui\options.xaml',
    'app\lib\ui-model.ps1','app\lib\ui-state.ps1','app\lib\ui-sampler.ps1','app\lib\ui-charts.ps1',
    'app\lib\ui-xaml.ps1','app\lib\ui-app.ps1','app\lib\ui-wizard.ps1','app\lib\ui-options.ps1'
)
$requiredProductFiles = @(
    $rootCmdName,
    'app\ui.ps1','app\install.ps1','app\uninstall.ps1','app\stop.ps1','app\resize.ps1','app\update-driver.ps1','app\cache-ops.ps1','app\README.txt',
    'app\lib\common.ps1','app\lib\disks.ps1','app\lib\driverctl.ps1','app\lib\cachefile.ps1','app\lib\resize.ps1'
)
foreach ($rel in $requiredUiFiles) {
    Assert-True (Test-Path -LiteralPath (Join-Path $productDir $rel) -PathType Leaf) ("缺少打包输入: " + $rel)
}
foreach ($rel in $requiredProductFiles) {
    Assert-True (Test-Path -LiteralPath (Join-Path $productDir $rel) -PathType Leaf) ("缺少打包输入: " + $rel)
}
foreach ($required in @($driverSrc, $certSrc)) {
    Assert-True (Test-Path -LiteralPath $required -PathType Leaf) ("缺少打包输入: " + $required)
}

$driverHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $driverSrc).Hash
Assert-True ($driverHash -eq $expectedDriverSha) ("驱动 SHA256 不匹配: " + $driverHash)
$driverSize = (Get-Item -LiteralPath $driverSrc).Length
$sig = Get-AuthenticodeSignature -LiteralPath $driverSrc
Assert-True ($sig.Status -eq 'Valid') ("驱动 Authenticode 状态不是 Valid: " + $sig.Status)
Assert-True ($null -ne $sig.SignerCertificate) '驱动缺少签名证书'
Assert-True ($sig.SignerCertificate.Subject -like '*CN=BlockCache Test Driver*') ("驱动签名者不是测试证书: " + $sig.SignerCertificate.Subject)
$cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($certSrc)
Assert-True ($cert.Thumbprint -eq $sig.SignerCertificate.Thumbprint) '证书公钥与驱动签名证书指纹不一致'
$certHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $certSrc).Hash

$parent = Split-Path -Parent $outputFull
if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
$staging = Join-Path $parent ('.package-staging-' + [Guid]::NewGuid().ToString('N'))

try {
    New-Item -ItemType Directory -Path $staging -Force | Out-Null
    Copy-Item -Path (Join-Path $productDir '*') -Destination $staging -Recurse -Force

    $driverDir = Join-Path $staging 'app\driver'
    New-Item -ItemType Directory -Path $driverDir -Force | Out-Null
    Copy-Item -LiteralPath $driverSrc -Destination (Join-Path $driverDir 'blockcache.sys') -Force
    Copy-Item -LiteralPath $certSrc -Destination (Join-Path $driverDir 'blockcache-test.cer') -Force

    $pkgDriver = Join-Path $driverDir 'blockcache.sys'
    $pkgCert = Join-Path $driverDir 'blockcache-test.cer'
    Assert-True ((Get-FileHash -Algorithm SHA256 -LiteralPath $pkgDriver).Hash -eq $expectedDriverSha) '打包后驱动 SHA256 不一致'
    Assert-True ((Get-Item -LiteralPath $pkgDriver).Length -eq $driverSize) '打包后驱动大小不一致'
    Assert-True ((Get-FileHash -Algorithm SHA256 -LiteralPath $pkgCert).Hash -eq $certHash) '打包后证书 SHA256 不一致'
    Assert-True ((Get-AuthenticodeSignature -LiteralPath $pkgDriver).Status -eq 'Valid') '打包后驱动签名校验失败'

    $versionText = @(
        'package=机械盘加速',
        ('version=' + $Version),
        'driver=blockcache.sys',
        ('driver_sha256=' + $driverHash),
        ('driver_size=' + $driverSize),
        ('driver_build=2026-12-16'),
        'signature=test-signed (CN=BlockCache Test Driver)',
        ('cert_sha256=' + $certHash),
        'note=测试签名包：真机需显式同意启用 Windows 测试签名（关闭 Secure Boot、开启 testsigning、信任测试证书）；虚拟机可直接启用。'
    ) -join "`r`n"
    [IO.File]::WriteAllText((Join-Path $driverDir 'VERSION.txt'), $versionText + "`r`n", (New-Object Text.UTF8Encoding($true)))

    # 统一包内脚本为 UTF-8 BOM，避免 Windows PowerShell 5.1 误读中文。
    $utf8Bom = New-Object Text.UTF8Encoding($true)
    foreach ($ps1 in @(Get-ChildItem -LiteralPath $staging -Recurse -Filter '*.ps1' -File)) {
        $text = [IO.File]::ReadAllText($ps1.FullName, [Text.Encoding]::UTF8)
        [IO.File]::WriteAllText($ps1.FullName, $text, $utf8Bom)
    }

    $rootItems = @(Get-ChildItem -LiteralPath $staging -Force)
    Assert-True ($rootItems.Count -eq 2) ("交付根目录必须只有 2 项，实际: " + (($rootItems | ForEach-Object Name) -join ', '))
    Assert-True (@($rootItems | Where-Object Name -eq $rootCmdName).Count -eq 1) '根目录缺少启动 cmd'
    Assert-True (@($rootItems | Where-Object { $_.Name -eq 'app' -and $_.PSIsContainer }).Count -eq 1) '根目录缺少 app 目录'

    foreach ($rel in @(
        'app\ui.ps1','app\install.ps1','app\uninstall.ps1','app\stop.ps1','app\resize.ps1','app\update-driver.ps1','app\cache-ops.ps1','app\README.txt',
        'app\lib\common.ps1','app\lib\disks.ps1','app\lib\driverctl.ps1','app\lib\cachefile.ps1','app\lib\resize.ps1',
        'app\ui\styles.xaml','app\ui\main.xaml','app\ui\wizard.xaml','app\ui\options.xaml',
        'app\lib\ui-model.ps1','app\lib\ui-state.ps1','app\lib\ui-sampler.ps1','app\lib\ui-charts.ps1',
        'app\lib\ui-xaml.ps1','app\lib\ui-app.ps1','app\lib\ui-wizard.ps1','app\lib\ui-options.ps1',
        'app\driver\blockcache.sys','app\driver\blockcache-test.cer','app\driver\VERSION.txt'
    )) {
        Assert-True (Test-Path -LiteralPath (Join-Path $staging $rel) -PathType Leaf) ("包内缺少文件: " + $rel)
    }

    foreach ($ps1 in @(Get-ChildItem -LiteralPath $staging -Recurse -Filter '*.ps1' -File)) {
        $bytes = [IO.File]::ReadAllBytes($ps1.FullName)
        Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) ("脚本不是 UTF-8 BOM: " + $ps1.Name)
        Assert-True (-not ($bytes -contains 0x0D)) ("脚本不是 LF-only: " + $ps1.Name)
    }

    $cmdPath = Join-Path $staging $rootCmdName
    $cmdBytes = [IO.File]::ReadAllBytes($cmdPath)
    Assert-True (@($cmdBytes | Where-Object { $_ -gt 0x7F }).Count -eq 0) '启动 cmd 必须为 ASCII'

    foreach ($forbidden in @('*.pfx','*.p12','*.pem','*.key','*.snk')) {
        $hits = @(Get-ChildItem -LiteralPath $staging -Recurse -File -Filter $forbidden)
        Assert-True ($hits.Count -eq 0) ("包内发现禁止的私钥文件: " + (($hits | ForEach-Object Name) -join ', '))
    }

    $needles = @($workspace, 'abcd1234', [Environment]::UserName)
    foreach ($file in @(Get-ChildItem -LiteralPath $staging -Recurse -File)) {
        if ($file.Extension -in @('.sys','.cer')) { continue }
        if ($file.Length -gt 2MB) { continue }
        $content = [IO.File]::ReadAllText($file.FullName, [Text.Encoding]::UTF8)
        foreach ($needle in $needles) {
            if ($content.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
                Fail ("包内文件包含禁止内容 '" + $needle + "': " + $file.Name)
            }
        }
    }

    if (Test-Path -LiteralPath $outputFull) {
        Remove-Item -LiteralPath $outputFull -Recurse -Force
    }
    Move-Item -LiteralPath $staging -Destination $outputFull
    $finalRoot = @(Get-ChildItem -LiteralPath $outputFull -Force)
    Assert-True ($finalRoot.Count -eq 2) '最终交付根目录校验失败'
    $finalHash = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $outputFull 'app\driver\blockcache.sys')).Hash
    Assert-True ($finalHash -eq $expectedDriverSha) '最终交付驱动 SHA256 校验失败'

    Write-Output ('PACKAGED ' + $outputFull)
    Write-Output ('VERSION ' + $Version)
    Write-Output ('DRIVER_SHA256 ' + $finalHash)
    Write-Output ('DRIVER_SIZE ' + $driverSize)
    Write-Output ('CERT_SHA256 ' + $certHash)
    Write-Output ('ROOT_ITEMS ' + (($finalRoot | ForEach-Object Name | Sort-Object) -join ', '))
    $fileCount = @(Get-ChildItem -LiteralPath $outputFull -Recurse -File).Count
    Write-Output ('FILE_COUNT ' + $fileCount)
    exit 0
} catch {
    Write-Error ("PACKAGE FAILED: " + $_.Exception.Message)
    try {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    } catch { }
    exit 1
}
