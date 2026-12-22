# =============================================================================
#  setup-admin.ps1 - one-shot elevated setup for the BlockCache test driver
#
#  Run as Administrator:
#      powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\setup-admin.ps1
#  (tests\install.cmd does this for you - it self-elevates.)
#
#  What it does:
#    1. verifies it is elevated
#    2. imports build\blockcache-test.cer into
#         LocalMachine\Root  and  LocalMachine\TrustedPublisher
#    3. turns on test signing   (bcdedit /set testsigning on)
#    4. copies build\blockcache.sys to %SystemDrive%\bc\blockcache.sys
#    5. creates the "blockcache" kernel service (demand start)
#
#  A reboot is required after step 3 before the driver will load.
# =============================================================================
[CmdletBinding()]
param(
    [string]$Root = ''
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is not populated inside a param() default block, so resolve
# the repository root here instead.
if ([string]::IsNullOrWhiteSpace($Root)) {
    $Root = Split-Path -Parent $PSScriptRoot
}

function Fail($m) { Write-Host "[error] $m" -ForegroundColor Red; exit 1 }

# --- 1. elevation -----------------------------------------------------------
$id = [Security.Principal.WindowsIdentity]::GetCurrent()
$pr = New-Object Security.Principal.WindowsPrincipal($id)
if (-not $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Fail "not elevated.  Right-click -> Run as administrator, or use tests\install.cmd"
}
Write-Host "[ok] running elevated as $($id.Name)"

$sys = Join-Path $Root 'build\blockcache.sys'
$cer = Join-Path $Root 'build\blockcache-test.cer'
if (-not (Test-Path $sys)) { Fail "missing $sys  (run build.bat first)" }
if (-not (Test-Path $cer)) { Fail "missing $cer  (run sign.ps1 first)" }

# --- 2. trust the test certificate -----------------------------------------
Write-Host "importing $cer"
$cert = New-Object System.Security.Cryptography.X509Certificates.X509Certificate2($cer)
foreach ($storeName in 'Root','TrustedPublisher') {
    $store = New-Object System.Security.Cryptography.X509Certificates.X509Store($storeName,'LocalMachine')
    $store.Open('ReadWrite')
    if (-not ($store.Certificates | Where-Object { $_.Thumbprint -eq $cert.Thumbprint })) {
        $store.Add($cert)
        Write-Host "  added to LocalMachine\$storeName"
    } else {
        Write-Host "  already in LocalMachine\$storeName"
    }
    $store.Close()
}

# --- 3. test signing --------------------------------------------------------
$bcd = (bcdedit /enum '{current}' 2>&1 | Out-String)
if ($bcd -match 'testsigning\s+Yes') {
    Write-Host "[ok] test signing already on"
} else {
    Write-Host "enabling test signing (bcdedit /set testsigning on)"
    bcdedit /set testsigning on | Out-Host
    if ($LASTEXITCODE -ne 0) { Fail "bcdedit /set testsigning on failed" }
    Write-Host "  -> a REBOOT is required before the driver will load" -ForegroundColor Yellow
}

# --- 4. stage the driver binary --------------------------------------------
$destDir = Join-Path $env:SystemDrive 'bc'
if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Path $destDir | Out-Null }
Copy-Item $sys (Join-Path $destDir 'blockcache.sys') -Force
Write-Host "[ok] staged $destDir\blockcache.sys"

# --- 5. service -------------------------------------------------------------
$svc = Get-Service -Name blockcache -ErrorAction SilentlyContinue
if ($svc) {
    Write-Host "[ok] service 'blockcache' already exists ($($svc.Status))"
} else {
    Write-Host "creating service 'blockcache'"
    sc.exe create blockcache type= kernel start= demand `
        binPath= "$env:SystemDrive\bc\blockcache.sys" `
        DisplayName= "Block Read Cache (test)" | Out-Host
    if ($LASTEXITCODE -ne 0) { Fail "sc create failed" }
    sc.exe description blockcache "Block-level read cache filter driver (test build)" | Out-Host
}

Write-Host ""
Write-Host "[ok] setup complete."
Write-Host ""
Write-Host "Next:"
Write-Host "  1. reboot                        (required for test signing)"
Write-Host "  2. .\tests\verify.cmd            <- M2 acceptance"
Write-Host "     (starts the driver, runs selftest + 100 load/unload cycles)"
Write-Host ""
Write-Host "Rollback:"
Write-Host "  sc stop blockcache ; sc delete blockcache ; bcdedit /set testsigning off"
Write-Host "  del %SystemDrive%\bc\blockcache.sys ; del H:\bcache.bin"