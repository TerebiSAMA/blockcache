$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path -Parent $PSScriptRoot
$header = Join-Path $root 'src\l2layout.h'
$testSource = Join-Path $root 'tests\driver-layout.c'
$clang = Join-Path $root 'tools\llvm\bin\clang-cl.exe'
$buildDir = Join-Path $root 'build'
$dll = Join-Path $buildDir 'driver-layout-test.dll'

if (-not (Test-Path -LiteralPath $header -PathType Leaf)) {
    throw "missing required header: $header"
}
if (-not (Test-Path -LiteralPath $testSource -PathType Leaf)) {
    throw "missing test source: $testSource"
}
if (-not (Test-Path -LiteralPath $clang -PathType Leaf)) {
    throw "missing clang-cl: $clang"
}
if (-not (Test-Path -LiteralPath $buildDir -PathType Container)) {
    New-Item -ItemType Directory -Path $buildDir -Force | Out-Null
}
if (Test-Path -LiteralPath $dll) {
    Remove-Item -LiteralPath $dll -Force
}

Push-Location -LiteralPath $root
try {
    & $clang /nologo /GS- /O2 /LD /WX- tests\driver-layout.c /Fe:build\driver-layout-test.dll /link /nodefaultlib /noentry /export:TestDriverLayout
    if ($LASTEXITCODE -ne 0) {
        throw "clang-cl failed with exit code $LASTEXITCODE"
    }
} finally {
    Pop-Location
}

if (-not (Test-Path -LiteralPath $dll -PathType Leaf)) {
    throw "driver layout test dll was not produced: $dll"
}

$dllFull = (Resolve-Path -LiteralPath $dll).Path
$escaped = $dllFull.Replace('\', '\\')
$typeName = 'DriverLayoutNative_' + [guid]::NewGuid().ToString('N')
$typeSource = 'using System.Runtime.InteropServices; public static class ' + $typeName + ' { [DllImport("' + $escaped + '")] public static extern int TestDriverLayout(); }'
$type = Add-Type -TypeDefinition $typeSource -PassThru
$rc = $type::TestDriverLayout()
if ($rc -ne 0) {
    throw "driver layout test failed at line $rc"
}

Write-Output 'PASS driver layout host tests'
