# pack-release.ps1 — 将已验证的基础产品包与本仓库的公开文档、AI 工具合成测试 Release ZIP。
# 这是维护者脚本：不安装驱动、不联网、不改 GitHub Release。需要 Windows PowerShell 5.1+。
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$BasePackage,
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$OutputDir = ''
)

$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
$base = [IO.Path]::GetFullPath($BasePackage)
if ([string]::IsNullOrWhiteSpace($OutputDir)) { $OutputDir = Join-Path $repoRoot 'dist' }
$OutputDir = [IO.Path]::GetFullPath($OutputDir)
if ($Version -notmatch '^v?[0-9A-Za-z][0-9A-Za-z._-]*$') { throw 'Version/tag 含不允许的字符。' }
$assetName = 'BlockCache-' + $Version + '-win-x64.zip'

function Read-IniMap([string]$Path) {
    $map = @{}
    foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $i = ([string]$line).IndexOf('=')
        if ($i -gt 0) { $map[([string]$line).Substring(0, $i).Trim()] = ([string]$line).Substring($i + 1).Trim() }
    }
    return $map
}

if (-not (Test-Path -LiteralPath (Join-Path $base 'app') -PathType Container)) { throw 'BasePackage 缺少 app 目录。' }
$required = @(
    '启动机械盘加速.cmd', 'app\driver\blockcache.sys', 'app\driver\blockcache-test.cer',
    'app\driver\VERSION.txt', 'app\ui.ps1', 'app\install.ps1', 'app\README.txt'
)
foreach ($rel in $required) {
    if (-not (Test-Path -LiteralPath (Join-Path $base $rel) -PathType Leaf)) { throw ('BasePackage 缺少 ' + $rel) }
}
$verPath = Join-Path $base 'app\driver\VERSION.txt'
$meta = Read-IniMap $verPath
if ($meta['driver_sha256'] -notmatch '^[0-9A-Fa-f]{64}$') { throw 'VERSION.txt 的 driver_sha256 无效。' }
if ($Version -notlike ('v' + [string]$meta['version'] + '*')) { throw 'Version 参数与 VERSION.txt 的 version 不一致。' }
$driverHash = (Get-FileHash -LiteralPath (Join-Path $base 'app\driver\blockcache.sys') -Algorithm SHA256).Hash
if ($driverHash -ne $meta['driver_sha256'].ToUpperInvariant()) { throw '驱动 SHA-256 与 VERSION.txt 不一致，拒绝打包。' }
$certHash = (Get-FileHash -LiteralPath (Join-Path $base 'app\driver\blockcache-test.cer') -Algorithm SHA256).Hash
if ($certHash -ne $meta['cert_sha256'].ToUpperInvariant()) { throw '证书 SHA-256 与 VERSION.txt 不一致，拒绝打包。' }
if ((Get-Item -LiteralPath (Join-Path $base 'app\driver\blockcache.sys')).Length.ToString() -ne [string]$meta['driver_size']) { throw '驱动大小与 VERSION.txt 不一致。' }

$readmePath = Join-Path $repoRoot 'README.md'
$readme = [IO.File]::ReadAllText($readmePath, [Text.Encoding]::UTF8)
$shaLinePattern = '(?m)^(- SHA-256：`)[0-9A-Fa-f]{64}(`\s*)$'
$hasPlaceholder = $readme -match '\{\{ZIP_SHA256\}\}'
if (-not $hasPlaceholder -and $readme -notmatch $shaLinePattern) { throw 'README.md 缺少 {{ZIP_SHA256}} 占位符或 SHA-256 行。' }

if (-not (Test-Path -LiteralPath $OutputDir -PathType Container)) { New-Item -ItemType Directory -Path $OutputDir -Force | Out-Null }
$assetPath = Join-Path $OutputDir $assetName
$stage = Join-Path ([IO.Path]::GetTempPath()) ('blockcache-pack-' + [guid]::NewGuid().ToString('N'))

try {
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    Copy-Item -Path (Join-Path $base 'app') -Destination $stage -Recurse -Force
    Copy-Item -LiteralPath (Join-Path $base '启动机械盘加速.cmd') -Destination $stage -Force
    $packDocs = @('README.md', 'AI-DEPLOY.md', 'LICENSE')
    foreach ($f in $packDocs) {
        $src = Join-Path $repoRoot $f
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw ('缺少发布文档 ' + $f) }
        Copy-Item -LiteralPath $src -Destination (Join-Path $stage $f) -Force
    }
    # README 的主视觉、下载按钮与架构插图是相对路径；解压后也应能完整显示。
    $readmeAssets = @('hero.svg', 'btn-download.svg', 'btn-guide.svg', 'ui-showcase.png', 'architecture.svg')
    foreach ($name in $readmeAssets) {
        $src = Join-Path $repoRoot ('assets\readme\' + $name)
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw ('缺少 README 素材 ' + $name) }
    }
    [void](New-Item -ItemType Directory -Path (Join-Path $stage 'assets') -Force)
    Copy-Item -LiteralPath (Join-Path $repoRoot 'assets\readme') -Destination (Join-Path $stage 'assets\readme') -Recurse -Force
    $notice = '最终 ZIP 的 SHA-256 以 GitHub Release 页面公布的 SHA256SUMS.txt 为准（ZIP 无法嵌入自身校验值）'
    if ($hasPlaceholder) {
        $packReadme = $readme.Replace('{{ZIP_SHA256}}', $notice)
    } else {
        # 仓库 README 在发布后写的是实际哈希；重新打包时必须把旧哈希换成包内说明。
        $packReadme = [regex]::Replace($readme, $shaLinePattern, ('${1}' + $notice + '${2}'))
    }
    [IO.File]::WriteAllText((Join-Path $stage 'README.md'), $packReadme, (New-Object Text.UTF8Encoding($false)))
    $toolsDst = Join-Path $stage 'tools'
    [void](New-Item -ItemType Directory -Path (Join-Path $toolsDst 'lib') -Force)
    foreach ($f in @('ai-diagnose.ps1', 'ai-report.ps1', 'lib\ai-redact.ps1')) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot $f) -Destination (Join-Path $toolsDst $f) -Force
    }
    # 发布脚本必须是 UTF-8 BOM（Windows PowerShell 5.1 正确解析中文），且 diagnostics 依赖同目录 lib。
    foreach ($rel in @('ai-diagnose.ps1', 'ai-report.ps1', 'lib\ai-redact.ps1')) {
        $p = Join-Path $toolsDst $rel
        $bytes = [IO.File]::ReadAllBytes($p)
        if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) { throw ('打包脚本缺少 UTF-8 BOM: ' + $rel) }
    }
    # 确保没有把本仓库的 .git、源码或本机恢复资料卷进用户 ZIP。
    foreach ($forbidden in @('.git', 'src', 'tests', 'docs')) {
        if (Test-Path -LiteralPath (Join-Path $stage $forbidden)) { throw ('暂存目录出现不应发布的项: ' + $forbidden) }
    }
    $stageReadme = [IO.File]::ReadAllText((Join-Path $stage 'README.md'), [Text.Encoding]::UTF8)
    if ($stageReadme -match '\{\{ZIP_SHA256\}\}' -or $stageReadme -match $shaLinePattern) { throw 'README 哈希/占位符替换失败。' }

    if (Test-Path -LiteralPath $assetPath -PathType Leaf) { Remove-Item -LiteralPath $assetPath -Force }
    # Windows PowerShell 5.1 的 Compress-Archive / CreateFromDirectory 会把条目分隔符写成反斜杠。
    # 逐项创建条目并显式使用正斜杠，同时写入 UTF-8 名称，跨平台解压工具也能识别中文根脚本。
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipStream = [IO.File]::Open($assetPath, [IO.FileMode]::Create, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
        $archive = New-Object IO.Compression.ZipArchive($zipStream, [IO.Compression.ZipArchiveMode]::Create, $false, [Text.Encoding]::UTF8)
        try {
            foreach ($file in @(Get-ChildItem -LiteralPath $stage -Recurse -File)) {
                $rel = $file.FullName.Substring($stage.Length).TrimStart([char[]]@('\', '/')).Replace('\', '/')
                [void][IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive, $file.FullName, $rel, [IO.Compression.CompressionLevel]::Optimal)
            }
        } finally {
            $archive.Dispose()
        }
    } finally {
        $zipStream.Dispose()
    }
    if (-not (Test-Path -LiteralPath $assetPath -PathType Leaf)) { throw 'ZIP 未生成。' }

    $hash = (Get-FileHash -LiteralPath $assetPath -Algorithm SHA256).Hash
    $size = (Get-Item -LiteralPath $assetPath).Length
    $sumPath = Join-Path $OutputDir 'SHA256SUMS.txt'
    [IO.File]::WriteAllText($sumPath, ($hash.ToLowerInvariant() + '  ' + $assetName + "`n"), (New-Object Text.UTF8Encoding($false)))
    Write-Output ('ASSET=' + $assetPath)
    Write-Output ('SHA256=' + $hash)
    Write-Output ('SIZE=' + $size)
    Write-Output ('SUMS=' + $sumPath)
} finally {
    if (Test-Path -LiteralPath $stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
}
