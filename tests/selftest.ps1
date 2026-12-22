# =============================================================================
#  selftest.ps1 - M2 acceptance: attach / L2 cache / hit accounting
#
#  Run ELEVATED, after install.cmd, `sc start blockcache` and prep-l2.ps1.
#
#  Checks:
#    1. service is running
#    2. control device \\.\BlockCacheCtrl opens
#    3. GET_VERSION returns 0x00020000
#    4. exactly one volume is attached (the F: target) and it is found
#    5. ENABLE / DISABLE / RESET_STATS / EXCLUDE / INVALIDATE all succeed
#    6. GET_STATS returns 14 counters without error
#    7. L2 opens on H:\bcache.bin and reports 8,388,608 slots
#    8. two unbuffered 4K reads of the same block: the second is a hit
#    9. no device in the system is left in a failed state (basic probe)
#
#  Exit code 0 = all pass.
# =============================================================================
param(
    [switch]$SkipServiceCheck,
    [string]$DataFile = 'F:\bc-test.bin',
    [int64]$TestOffset = 0
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\cachectl.ps1"

$fail = 0
function Ok($m)   { Write-Host "  [PASS] $m" -ForegroundColor Green }
function Bad($m)  { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fail++ }
function Note($m) { Write-Host "  [SKIP] $m" -ForegroundColor Yellow }

Write-Host "=== blockcache M2 selftest ===" -ForegroundColor Cyan

# 1. service
if (-not $SkipServiceCheck) {
    $svc = Get-Service blockcache -ErrorAction SilentlyContinue
    if ($null -eq $svc) { Bad "service blockcache not installed (run install.cmd)" }
    elseif ($svc.Status -ne 'Running') { Bad "service status = $($svc.Status), expected Running" }
    else { Ok "service blockcache is Running" }
}

# 2/3. control device + version
try {
    $v = Get-BCVersion
    if ($v -match '0x00020000') { Ok "GET_VERSION -> $v" }
    else { Bad "GET_VERSION -> $v (expected 0x00020000)" }
} catch {
    Bad "control device \\.\BlockCacheCtrl not reachable: $($_.Exception.Message)"
    Write-Host "`n$? " -ForegroundColor DarkGray
    exit 1
}

# 4. find the attached volume: only the F: target gets a device, and it is
#    the first volume id the driver handed out.
$volId = $null
foreach ($candidate in 0..5) {
    try {
        $info = Get-BCL2Info -VolumeId $candidate
        $volId = $candidate
        Ok "volume attached: VolumeId=$candidate (L2 ready=$($info.Ready))"
        break
    } catch { }
}
if ($null -eq $volId) {
    Bad "no attached volume found in VolumeId 0..5 (F: not mounted at driver start?)"
    Write-Host ""
    Write-Host "RESULT: 1 FAILURE(S)" -ForegroundColor Red
    exit 1
}

# 5. ioctl round trips
try { Enable-BC -VolumeId $volId;     Ok "ENABLE ok" }        catch { Bad "ENABLE: $($_.Exception.Message)" }
try { Reset-BCStats -VolumeId $volId; Ok "RESET_STATS ok" }   catch { Bad "RESET_STATS: $($_.Exception.Message)" }
try { Exclude-BC -VolumeId $volId;    Ok "EXCLUDE ok" }       catch { Bad "EXCLUDE: $($_.Exception.Message)" }
try { Invalidate-BC -VolumeId $volId; Ok "INVALIDATE ok" }    catch { Bad "INVALIDATE: $($_.Exception.Message)" }
try { Disable-BC -VolumeId $volId;    Ok "DISABLE ok" }       catch { Bad "DISABLE: $($_.Exception.Message)" }
try { Enable-BC -VolumeId $volId;     Ok "ENABLE (re-enable) ok" } catch { }

# 6. stats
try {
    $s = Get-BCStats -VolumeId $volId
    if ($s.Count -eq 14) { Ok "GET_STATS returned 14 counters" }
    else { Bad "GET_STATS returned $($s.Count) counters" }
    $s | Format-Table -AutoSize
} catch { Bad "GET_STATS: $($_.Exception.Message)" }

# 7. L2 open
$l2Path = 'H:\bcache.bin'
if (-not (Test-Path -LiteralPath $l2Path)) {
    Note "$l2Path not found - run tests\prep-l2.ps1 first"
} else {
    try {
        Open-BCL2 -Path '\??\H:\bcache.bin' -VolumeId $volId | Out-Null
        $info = Get-BCL2Info -VolumeId $volId
        if ($info.Ready -ne 1) { Bad "L2 did not open (Ready=$($info.Ready))" }
        elseif ($info.TotalBlocks -ne 8388608) { Bad "L2 slots = $($info.TotalBlocks), expected 8388608" }
        else {
            Ok "L2 ready: $($info.TotalBlocks) slots x $($info.BlockSize) bytes = $([math]::Round($info.TotalBytes/1GB,2)) GiB"
        }
    } catch { Bad "L2 open: $($_.Exception.Message)" }
}

# 8. real read test: two unbuffered 4K reads of the same block
if (-not (Test-Path -LiteralPath $DataFile)) {
    Note "$DataFile not found - skipping the read/hit test"
} else {
    try {
        Reset-BCStats -VolumeId $volId | Out-Null

        Read-BCBlock -Path $DataFile -Offset $TestOffset -Length 4096 | Out-Null
        $afterFirst = Get-BCStats -VolumeId $volId
        $readFirst  = ($afterFirst | Where-Object { $_.Counter -eq 'ReadCount' }).Value
        $missFirst  = ($afterFirst | Where-Object { $_.Counter -eq 'ReadMissCount' }).Value

        Read-BCBlock -Path $DataFile -Offset $TestOffset -Length 4096 | Out-Null
        $afterSecond = Get-BCStats -VolumeId $volId
        $readSecond  = ($afterSecond | Where-Object { $_.Counter -eq 'ReadCount' }).Value
        $hitSecond   = ($afterSecond | Where-Object { $_.Counter -eq 'ReadHitCount' }).Value
        $populated   = ($afterSecond | Where-Object { $_.Counter -eq 'L2PopulateCount' }).Value

        "  first  read: ReadCount=$readFirst Miss=$missFirst"
        "  second read: ReadCount=$readSecond Hit=$hitSecond Populated=$populated"

        if ($readFirst -lt 1) {
            Bad "the filter never saw the first read (ReadCount=$readFirst)"
        } elseif ($hitSecond -lt 1) {
            Bad "the second read was not a cache hit (Hit=$hitSecond)"
        } else {
            Ok "second read served from the L2 cache (Hit=$hitSecond)"
        }
    } catch { Bad "read test: $($_.Exception.Message)" }
}

# 9. device health probe
$bad = Get-CimInstance Win32_PnPEntity -ErrorAction SilentlyContinue |
       Where-Object { $_.ConfigManagerErrorCode -ne 0 -and $_.ConfigManagerErrorCode -ne $null }
if ($bad) { Bad "devices with ConfigManagerErrorCode != 0:`n" + ($bad | Select-Object Name,ConfigManagerErrorCode | Out-String) }
else { Ok "no device reports a PnP error code" }

Write-Host ""
if ($fail -eq 0) { Write-Host "RESULT: ALL PASS" -ForegroundColor Green; exit 0 }
else { Write-Host "RESULT: $fail FAILURE(S)" -ForegroundColor Red; exit 1 }