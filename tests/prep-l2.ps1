# =============================================================================
#  prep-l2.ps1 - create the L2 cache file on the fast volume
#
#  The driver never grows the cache file: it opens it, checks that it is at
#  least as large as the configured cache size, and fails with
#  STATUS_END_OF_FILE otherwise.  So the file has to be created up front.
#
#  fsutil file createnew allocates the file without writing every byte, which
#  is what we want: untouched slots read back as zeroes and are never
#  published as valid, because a slot only becomes valid after the driver has
#  written a full 4K block into it.
#
#  Usage (elevated not required, but the file must not be in use):
#    .\prep-l2.ps1
#    .\prep-l2.ps1 -Bytes 34359738368 -Force
# =============================================================================

[CmdletBinding()]
param(
    [int64]$Bytes = 34359738368,          # 32 GiB
    [string]$Path = 'H:\bcache.bin',
    [switch]$Force
)

$ErrorActionPreference = 'Stop'

if ($Bytes -lt 4294967296) {
    throw "cache file must be at least 4 GiB, got $Bytes bytes"
}

$dir = Split-Path -Parent $Path
if (-not (Test-Path -LiteralPath $dir)) {
    throw "directory not found: $dir"
}

if (Test-Path -LiteralPath $Path) {
    if (-not $Force) {
        Write-Host "file already exists: $Path"
        $f = Get-Item -LiteralPath $Path
        "  size : {0} bytes ({1:N2} GiB)" -f $f.Length, ($f.Length / 1GB)
        "  use -Force to delete and recreate it"
        exit 0
    }
    Remove-Item -LiteralPath $Path -Force
}

Write-Host "creating $Path ($Bytes bytes) ..."
& fsutil.exe file createnew "$Path" "$Bytes"
if ($LASTEXITCODE -ne 0) {
    throw "fsutil file createnew failed with exit code $LASTEXITCODE"
}

$f = Get-Item -LiteralPath $Path
if ($f.Length -ne $Bytes) {
    throw "unexpected file size: $($f.Length), expected $Bytes"
}

"  size : {0} bytes ({1:N2} GiB)" -f $f.Length, ($f.Length / 1GB)
[pscustomobject]@{
    Path  = $f.FullName
    Bytes = $f.Length
    GiB   = [math]::Round($f.Length / 1GB, 2)
}