# =============================================================================
#  sign.ps1 - self-sign build\blockcache.sys for test-mode loading
#
#  Does NOT need admin.  It creates (or reuses) a code-signing certificate in
#  Cert:\CurrentUser\My, signs the driver with SHA256, and exports the public
#  certificate to build\blockcache-test.cer.
#
#  Trusting that certificate in the LocalMachine stores DOES need admin - run
#  tests\setup-admin.ps1 as administrator for that (it also turns on test
#  signing and creates the service).
#
#  Usage:  powershell -NoProfile -ExecutionPolicy Bypass -File .\sign.ps1
# =============================================================================
param(
    [string]$Subject = 'CN=BlockCache Test Driver',
    [string]$File    = 'build\blockcache.sys'
)

$ErrorActionPreference = 'Stop'

$root = $PSScriptRoot
$sys  = Join-Path $root $File
if (-not (Test-Path $sys)) { throw "not found: $sys  (run build.bat first)" }

$cert = Get-ChildItem Cert:\CurrentUser\My -CodeSigningCert -ErrorAction SilentlyContinue |
        Where-Object { $_.Subject -eq $Subject } | Select-Object -First 1

if (-not $cert) {
    Write-Host "creating code-signing certificate $Subject"
    $cert = New-SelfSignedCertificate `
                -Type CodeSigningCert `
                -Subject $Subject `
                -CertStoreLocation Cert:\CurrentUser\My `
                -KeyExportPolicy Exportable `
                -KeySpec Signature `
                -KeyUsage DigitalSignature `
                -KeyLength 2048 `
                -HashAlgorithm SHA256 `
                -NotAfter (Get-Date).AddYears(5)
}

Write-Host "signing $sys"
$sig = Set-AuthenticodeSignature -FilePath $sys -Certificate $cert -HashAlgorithm SHA256 `
                                   -TimestampServer 'http://timestamp.digicert.com'

if ($sig.Status -ne 'Valid') {
    # UnknownError is expected here: the self-signed root is not trusted yet.
    Write-Warning "signature status: $($sig.Status) - $($sig.StatusMessage)"
}

$cer = Join-Path $root 'build\blockcache-test.cer'
[System.IO.File]::WriteAllBytes($cer, $cert.Export('Cert'))
Write-Host "exported public certificate to $cer"

Write-Host ""
Write-Host "[ok] signed."
Write-Host "     Verify:  Get-AuthenticodeSignature .\build\blockcache.sys | Format-List"
Write-Host ""
Write-Host "Next (needs administrator):"
Write-Host "     tests\setup-admin.ps1"
Write-Host "  which trusts the certificate, enables test signing and creates the"
Write-Host "  service.  A reboot is required before the driver will load."