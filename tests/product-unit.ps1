$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$lib = Join-Path $root 'product\app\lib'
$failed = 0
function Check([string]$name, [scriptblock]$body) {
    try {
        & $body
        Write-Host ("PASS  " + $name)
    } catch {
        $script:failed++
        Write-Host ("FAIL  " + $name + " :: " + $_.Exception.Message)
    }
}
function Assert-True([bool]$cond, [string]$msg) {
    if (-not $cond) { throw $msg }
}

$oldProgramData = $env:ProgramData
$tempRoot = Join-Path $env:TEMP ('bc-unit-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
$env:ProgramData = $tempRoot

try {
    Check 'libraries exist' {
        foreach ($f in @('common.ps1','disks.ps1','driverctl.ps1')) {
            $p = Join-Path $lib $f
            Assert-True (Test-Path -LiteralPath $p) "missing $p"
        }
    }
    if ($failed -gt 0) { throw 'libraries missing; stop here' }

    . (Join-Path $lib 'common.ps1')
    . (Join-Path $lib 'disks.ps1')
    . (Join-Path $lib 'driverctl.ps1')
    if (Test-Path -LiteralPath (Join-Path $lib 'ui-model.ps1')) { . (Join-Path $lib 'ui-model.ps1') }
    Initialize-BcDirectories

    Check 'capacity bounds and v3 file formula' {
        $min = Get-BcMinCacheBytes
        Assert-True ($min -is [int64]) "min type=$($min -is [int64])"
        Assert-True ($min -eq 268435456) "min=$min"
        $max = Get-BcMaxCacheBytes
        Assert-True ($max -is [int64]) "max type=$($max -is [int64])"
        Assert-True ($max -eq 1099511627776) "max=$max"
        $cases = @(
            @{ Blocks = [int64]65536; File = [int64]268963840 },
            @{ Blocks = [int64]10485760; File = [int64]43033563136 },
            @{ Blocks = [int64]10485761; File = [int64]43033571328 },
            @{ Blocks = [int64]122093568; File = [int64]501072007168 },
            @{ Blocks = [int64]268435456; File = [int64]1101659115520 }
        )
        foreach ($case in $cases) {
            $f = Get-BcV3FileBytesForBlocks $case.Blocks
            Assert-True ($f -is [int64]) "file($($case.Blocks)) type=$($f -is [int64])"
            Assert-True ($f -eq $case.File) "file($($case.Blocks))=$f expected $($case.File)"
        }
    }
    Check 'layout 40GiB uses whole requested capacity' {
        $l = Get-BcLayoutForDataBytes ([int64](40GB))
        Assert-True ($null -ne $l) 'layout null'
        Assert-True (-not ($l -is [array])) 'layout must be one object'
        Assert-True ($l.Blocks -eq 10485760) "blocks=$($l.Blocks)"
        Assert-True ($l.DataBytes -eq 42949672960) "data=$($l.DataBytes)"
        Assert-True ($l.IndexBytes -eq 83886080) "index=$($l.IndexBytes)"
        Assert-True ($l.IndexAligned -eq 83886080) "aligned=$($l.IndexAligned)"
        Assert-True ($l.DataOffset -eq 83890176) "offset=$($l.DataOffset)"
        Assert-True ($l.FileBytes -eq 43033563136) "file=$($l.FileBytes)"
        Assert-True ($l.CapacityBytes -eq 42949672960) "capacity=$($l.CapacityBytes)"
        Assert-True ($l.IndexMemoryBytes -eq 167772160) "index memory=$($l.IndexMemoryBytes)"
        Assert-True ($l.PeakMemoryBytes -eq 251658240) "peak memory=$($l.PeakMemoryBytes)"
        foreach ($name in @('Blocks','DataBytes','IndexBytes','IndexAligned','DataOffset','FileBytes','CapacityBytes','IndexMemoryBytes','PeakMemoryBytes')) {
            Assert-True ($l.$name -is [int64]) "$name is not Int64"
        }
    }
    Check 'layout 300MiB gives 76800 blocks' {
        $l = Get-BcLayoutForDataBytes ([int64](300MB))
        Assert-True ($null -ne $l) 'layout null'
        Assert-True ($l.Blocks -eq 76800) "blocks=$($l.Blocks)"
        Assert-True ($l.DataBytes -eq 314572800) "data=$($l.DataBytes)"
        Assert-True ($l.IndexBytes -eq 614400) "index=$($l.IndexBytes)"
        Assert-True ($l.IndexAligned -eq 614400) "aligned=$($l.IndexAligned)"
        Assert-True ($l.DataOffset -eq 618496) "offset=$($l.DataOffset)"
        Assert-True ($l.FileBytes -eq 315191296) "file=$($l.FileBytes)"
        Assert-True ($l.CapacityBytes -eq 314572800) "capacity=$($l.CapacityBytes)"
        Assert-True ($l.IndexMemoryBytes -eq 1228800) "index memory=$($l.IndexMemoryBytes)"
        Assert-True ($l.PeakMemoryBytes -eq 1843200) "peak memory=$($l.PeakMemoryBytes)"
    }
    Check 'layout clamps below 256MiB to the minimum layout' {
        $l = Get-BcLayoutForDataBytes ([int64](200MB))
        Assert-True ($l.Blocks -eq 65536) "blocks=$($l.Blocks)"
        Assert-True ($l.DataBytes -eq 268435456) "data=$($l.DataBytes)"
        Assert-True ($l.IndexBytes -eq 524288) "index=$($l.IndexBytes)"
        Assert-True ($l.IndexAligned -eq 524288) "aligned=$($l.IndexAligned)"
        Assert-True ($l.DataOffset -eq 528384) "offset=$($l.DataOffset)"
        Assert-True ($l.FileBytes -eq 268963840) "file=$($l.FileBytes)"
        Assert-True ($l.CapacityBytes -eq 268435456) "capacity=$($l.CapacityBytes)"
        Assert-True ($l.IndexMemoryBytes -eq 1048576) "index memory=$($l.IndexMemoryBytes)"
        Assert-True ($l.PeakMemoryBytes -eq 1572864) "peak memory=$($l.PeakMemoryBytes)"
        $edge = Get-BcLayoutForDataBytes ([int64]268435455)
        Assert-True ($edge.Blocks -eq 65536) "one-byte-short blocks=$($edge.Blocks)"
        $top = Get-BcLayoutForDataBytes ([int64](1TB))
        Assert-True ($top.Blocks -eq 268435456) "1TiB blocks=$($top.Blocks)"
        Assert-True ($top.DataBytes -eq 1099511627776) "1TiB data=$($top.DataBytes)"
        Assert-True ($top.IndexBytes -eq 2147483648) "1TiB index=$($top.IndexBytes)"
        Assert-True ($top.IndexAligned -eq 2147483648) "1TiB aligned=$($top.IndexAligned)"
        Assert-True ($top.DataOffset -eq 2147487744) "1TiB offset=$($top.DataOffset)"
        Assert-True ($top.FileBytes -eq 1101659115520) "1TiB file=$($top.FileBytes)"
        Assert-True ($top.IndexMemoryBytes -eq 4294967296) "1TiB index memory=$($top.IndexMemoryBytes)"
        Assert-True ($top.PeakMemoryBytes -eq 6442450944) "1TiB peak memory=$($top.PeakMemoryBytes)"
        $over = Get-BcLayoutForDataBytes ([int64](2TB))
        Assert-True ($over.Blocks -eq 268435456) "2TB clamp blocks=$($over.Blocks)"
        Assert-True ($over.DataBytes -eq 1099511627776) "2TB clamp data=$($over.DataBytes)"
        Assert-True ($over.CapacityBytes -eq 1099511627776) "2TB clamp capacity=$($over.CapacityBytes)"
        Assert-True ($over.FileBytes -eq 1101659115520) "2TB clamp file=$($over.FileBytes)"
    }
    Check 'layout rounds data down to 4KiB blocks' {
        $low = Get-BcLayoutForDataBytes ([int64]42949672960 + 4095)
        Assert-True ($low.Blocks -eq 10485760) "low blocks=$($low.Blocks)"
        Assert-True ($low.DataBytes -eq 42949672960) "low data=$($low.DataBytes)"
        $high = Get-BcLayoutForDataBytes ([int64]42949672960 + 4096)
        Assert-True ($high.Blocks -eq 10485761) "high blocks=$($high.Blocks)"
        Assert-True ($high.DataBytes -eq 42949677056) "high data=$($high.DataBytes)"
        Assert-True ($high.IndexBytes -eq 83886088) "high index=$($high.IndexBytes)"
        Assert-True ($high.IndexAligned -eq 83890176) "high aligned=$($high.IndexAligned)"
        Assert-True ($high.DataOffset -eq 83894272) "high offset=$($high.DataOffset)"
        Assert-True ($high.FileBytes -eq 43033571328) "high file=$($high.FileBytes)"
    }
    Check 'layout 465.75GiB stays aligned and block addressed' {
        $l = Get-BcLayoutForDataBytes ([int64]500095254528)
        Assert-True ($null -ne $l) 'layout null'
        Assert-True (-not ($l -is [array])) 'layout must be one object'
        Assert-True ($l.Blocks -eq 122093568) "blocks=$($l.Blocks)"
        Assert-True ($l.DataBytes -eq 500095254528) "data=$($l.DataBytes)"
        Assert-True ($l.IndexBytes -eq 976748544) "index=$($l.IndexBytes)"
        Assert-True ($l.IndexAligned -eq 976748544) "aligned=$($l.IndexAligned)"
        Assert-True ($l.DataOffset -eq 976752640) "offset=$($l.DataOffset)"
        Assert-True ($l.FileBytes -eq 501072007168) "file=$($l.FileBytes)"
        Assert-True ($l.CapacityBytes -eq 500095254528) "capacity=$($l.CapacityBytes)"
        Assert-True ($l.IndexMemoryBytes -eq 1953497088) "index memory=$($l.IndexMemoryBytes)"
        Assert-True ($l.PeakMemoryBytes -eq 2930245632) "peak memory=$($l.PeakMemoryBytes)"
    }
    Check 'layout 4GiB uses whole requested capacity' {
        $l = Get-BcLayoutForDataBytes ([int64](4GB))
        Assert-True ($l.Blocks -eq 1048576) "blocks=$($l.Blocks)"
        Assert-True ($l.DataBytes -eq 4294967296) "data=$($l.DataBytes)"
        Assert-True ($l.IndexBytes -eq 8388608) "index=$($l.IndexBytes)"
        Assert-True ($l.IndexAligned -eq 8388608) "aligned=$($l.IndexAligned)"
        Assert-True ($l.DataOffset -eq 8392704) "offset=$($l.DataOffset)"
        Assert-True ($l.FileBytes -eq 4303360000) "file=$($l.FileBytes)"
        Assert-True ($l.CapacityBytes -eq 4294967296) "capacity=$($l.CapacityBytes)"
        Assert-True ($l.IndexMemoryBytes -eq 16777216) "index memory=$($l.IndexMemoryBytes)"
        Assert-True ($l.PeakMemoryBytes -eq 25165824) "peak memory=$($l.PeakMemoryBytes)"
    }
    Check 'max cache fills disk budget and drops one block when one byte short' {
        $reserve = [int64](16MB)
        $cases = @(
            @{ Data = [int64]42949672960; Blocks = [int64]10485760; File = [int64]43033563136 },
            @{ Data = [int64]500095254528; Blocks = [int64]122093568; File = [int64]501072007168 }
        )
        foreach ($case in $cases) {
            $disk = [int64]($case.File + $reserve)
            $got = Get-BcMaxDataBytesForDisk $disk
            Assert-True ($got -is [int64]) "exact budget type=$($got -is [int64])"
            Assert-True ($got -eq $case.Data) "exact budget got $got expected $($case.Data)"
            $l = Get-BcLayoutForDataBytes $got
            Assert-True ($l.Blocks -eq $case.Blocks) "exact blocks=$($l.Blocks)"
            Assert-True ($l.FileBytes -le ($disk - $reserve)) 'exact layout exceeds budget'
            Assert-True ((Get-BcV3FileBytesForBlocks ($l.Blocks + 1)) -gt ($disk - $reserve)) 'exact result is not maximal'
            $shortDisk = [int64]($disk - 1)
            $short = Get-BcMaxDataBytesForDisk $shortDisk
            Assert-True ($short -is [int64]) "short budget type=$($short -is [int64])"
            Assert-True ($short -eq ($case.Data - 4096)) "short budget got $short expected $($case.Data - 4096)"
            $ls = Get-BcLayoutForDataBytes $short
            Assert-True ($ls.FileBytes -le ($shortDisk - $reserve)) 'short layout exceeds budget'
            Assert-True ((Get-BcV3FileBytesForBlocks ($ls.Blocks + 1)) -gt ($shortDisk - $reserve)) 'short result is not maximal'
        }
    }
    Check 'max cache returns null below minimum disk budget and honors reserve and cap' {
        $minDisk = [int64]285741056
        Assert-True ($null -eq (Get-BcMaxDataBytesForDisk ([int64](200MB)))) '200MB disk should return null'
        Assert-True ($null -eq (Get-BcMaxDataBytesForDisk ([int64]($minDisk - 1)))) 'one byte under minimum disk should return null'
        $min = Get-BcMaxDataBytesForDisk $minDisk
        Assert-True ($min -is [int64]) "minimum disk type=$($min -is [int64])"
        Assert-True ($min -eq 268435456) "minimum disk got $min"
        $max = Get-BcMaxDataBytesForDisk ([int64]1101675892736)
        Assert-True ($max -is [int64]) "maximum disk type=$($max -is [int64])"
        Assert-True ($max -eq 1099511627776) "maximum disk got $max"
        $huge = Get-BcMaxDataBytesForDisk ([int64](2TB))
        Assert-True ($huge -eq 1099511627776) "2TB disk should clamp to 1TiB, got $huge"
        $custom = Get-BcMaxDataBytesForDisk -DiskBytes ([int64]268963840) -ReserveBytes ([int64]0)
        Assert-True ($custom -is [int64]) "zero reserve type=$($custom -is [int64])"
        Assert-True ($custom -eq 268435456) "zero reserve got $custom"
    }
    Check 'memory cap follows per-block accounting and returns zero below minimum' {
        $cap8 = Estimate-MaxCacheByMemory ([int64](8GB))
        Assert-True ($cap8 -is [int64]) "8GB cap type=$($cap8 -is [int64])"
        Assert-True ($cap8 -eq [int64]733007749120) "8GB cap=$cap8"
        Assert-True (($cap8 % 4096) -eq 0) "8GB cap not block aligned: $cap8"
        $l8 = Get-BcLayoutForDataBytes $cap8
        Assert-True ($l8.DataBytes -eq $cap8) "8GB cap data=$($l8.DataBytes)"
        Assert-True ($l8.PeakMemoryBytes -le [int64](4GB)) "8GB cap peak=$($l8.PeakMemoryBytes)"
        $cap2 = Estimate-MaxCacheByMemory ([int64](2GB))
        Assert-True ($cap2 -is [int64]) "2GB cap type=$($cap2 -is [int64])"
        Assert-True ($cap2 -ge 0) "2GB cap negative: $cap2"
        Assert-True (($cap2 -eq 0) -or ($cap2 -lt [int64]268435456)) "2GB cap should be zero or below minimum: $cap2"
        $cap64 = Estimate-MaxCacheByMemory ([int64](64GB))
        Assert-True ($cap64 -is [int64]) "64GB cap type=$($cap64 -is [int64])"
        Assert-True ($cap64 -eq 1099511627776) "64GB cap should reach 1TiB, got $cap64"
    }
    Check 'capacity request rejects invalid ranges, disk overflow and memory overflow' {
        $ram = [int64](64GB)
        $disk = [int64](2TB)
        $low = Test-BcCapacityRequest ([int64]268435455) $disk $ram
        Assert-True ($low -is [hashtable]) 'low range result not hashtable'
        Assert-True ($low.Ok -eq $false) 'below-minimum capacity accepted'
        Assert-True ($low.Error -match '[\u4e00-\u9fff]') "low range error not Chinese: $($low.Error)"
        Assert-True ($low.Error -match '容量必须在') "low range error=$($low.Error)"
        $high = Test-BcCapacityRequest ([int64]1099511627777) $disk $ram
        Assert-True ($high -is [hashtable]) 'high range result not hashtable'
        Assert-True ($high.Ok -eq $false) 'above-maximum capacity accepted'
        Assert-True ($high.Error -match '[\u4e00-\u9fff]') "high range error not Chinese: $($high.Error)"
        Assert-True ($high.Error -match '容量必须在') "high range error=$($high.Error)"
        $diskShort = Test-BcCapacityRequest ([int64]500095254528) ([int64]501088784383) $ram
        Assert-True ($diskShort -is [hashtable]) 'disk overflow result not hashtable'
        Assert-True ($diskShort.Ok -eq $false) 'insufficient disk budget accepted'
        Assert-True ($diskShort.Error -match '[\u4e00-\u9fff]') "disk error not Chinese: $($diskShort.Error)"
        Assert-True ($diskShort.Error -match '缓存盘') "disk error=$($diskShort.Error)"
        $memoryShort = Test-BcCapacityRequest ([int64]268435456) $disk ([int64](2GB))
        Assert-True ($memoryShort -is [hashtable]) 'memory overflow result not hashtable'
        Assert-True ($memoryShort.Ok -eq $false) 'insufficient memory accepted'
        Assert-True ($memoryShort.Error -match '[\u4e00-\u9fff]') "memory error not Chinese: $($memoryShort.Error)"
        Assert-True ($memoryShort.Error -match '内存') "memory error=$($memoryShort.Error)"
    }
    Check 'capacity request accepts exact budgets at minimum, 465.75GiB and maximum' {
        $ram = [int64](64GB)
        $min = Test-BcCapacityRequest ([int64]268435456) ([int64]285741056) $ram
        Assert-True ($min -is [hashtable]) 'minimum result not hashtable'
        Assert-True ($min.Ok -eq $true) "minimum rejected: $($min.Error)"
        Assert-True ($min.Error -eq '') 'minimum valid request has error text'
        Assert-True (-not ($min.Layout -is [array])) 'minimum layout must be one object'
        Assert-True ($min.Layout.Blocks -eq 65536) "minimum blocks=$($min.Layout.Blocks)"
        Assert-True ($min.Layout.DataBytes -eq 268435456) "minimum data=$($min.Layout.DataBytes)"
        Assert-True ($min.Layout.FileBytes -eq 268963840) "minimum file=$($min.Layout.FileBytes)"
        $ok = Test-BcCapacityRequest ([int64]500095254528) ([int64]501088784384) $ram
        Assert-True ($ok -is [hashtable]) '465.75GiB result not hashtable'
        Assert-True ($ok.Ok -eq $true) "465.75GiB rejected: $($ok.Error)"
        Assert-True ($ok.Error -eq '') '465.75GiB valid request has error text'
        Assert-True (-not ($ok.Layout -is [array])) '465.75GiB layout must be one object'
        Assert-True ($ok.Layout.Blocks -eq 122093568) "465.75GiB blocks=$($ok.Layout.Blocks)"
        Assert-True ($ok.Layout.DataBytes -eq 500095254528) "465.75GiB data=$($ok.Layout.DataBytes)"
        Assert-True ($ok.Layout.FileBytes -eq 501072007168) "465.75GiB file=$($ok.Layout.FileBytes)"
        $max = Test-BcCapacityRequest ([int64]1099511627776) ([int64]1101675892736) $ram
        Assert-True ($max -is [hashtable]) 'maximum result not hashtable'
        Assert-True ($max.Ok -eq $true) "maximum rejected: $($max.Error)"
        Assert-True ($max.Error -eq '') 'maximum valid request has error text'
        Assert-True (-not ($max.Layout -is [array])) 'maximum layout must be one object'
        Assert-True ($max.Layout.Blocks -eq 268435456) "maximum blocks=$($max.Layout.Blocks)"
        Assert-True ($max.Layout.DataBytes -eq 1099511627776) "maximum data=$($max.Layout.DataBytes)"
        Assert-True ($max.Layout.FileBytes -eq 1101659115520) "maximum file=$($max.Layout.FileBytes)"
    }
    Check 'legacy layout wrapper fits the full cache disk and preserves the minimum' {
        $disk40 = [int64](40GB)
        $reserve = [int64](16MB)
        $l40 = Get-BcLayoutForBytes $disk40
        Assert-True ($null -ne $l40) '40GiB disk layout null'
        Assert-True (-not ($l40 -is [array])) '40GiB disk layout must be one object'
        Assert-True ($l40.CapacityBytes -ge [int64](32GB)) "40GiB disk capacity=$($l40.CapacityBytes)"
        Assert-True ($l40.Blocks -eq 10461230) "40GiB disk blocks=$($l40.Blocks)"
        Assert-True ($l40.DataBytes -eq 42849198080) "40GiB disk data=$($l40.DataBytes)"
        Assert-True ($l40.CapacityBytes -eq 42849198080) "40GiB disk capacity=$($l40.CapacityBytes)"
        Assert-True ($l40.FileBytes -eq 42932895744) "40GiB disk file=$($l40.FileBytes)"
        Assert-True ($l40.FileBytes -le ($disk40 - $reserve)) '40GiB disk layout exceeds budget'
        Assert-True ((Get-BcV3FileBytesForBlocks ($l40.Blocks + 1)) -gt ($disk40 - $reserve)) '40GiB disk result is not maximal'
        $named = Get-BcLayoutForBytes -Bytes $disk40
        Assert-True ($null -ne $named -and $named.Blocks -eq $l40.Blocks) 'legacy named -Bytes parameter failed'
        $l300 = Get-BcLayoutForBytes ([int64](300MB))
        Assert-True ($null -ne $l300) '300MiB disk layout null'
        Assert-True ($l300.Blocks -eq 72561) "300MiB disk blocks=$($l300.Blocks)"
        Assert-True ($l300.DataBytes -eq 297209856) "300MiB disk data=$($l300.DataBytes)"
        Assert-True ($l300.CapacityBytes -eq 297209856) "300MiB disk capacity=$($l300.CapacityBytes)"
        Assert-True ($l300.FileBytes -eq 297795584) "300MiB disk file=$($l300.FileBytes)"
        Assert-True ((Get-BcV3FileBytesForBlocks ($l300.Blocks + 1)) -gt ([int64](300MB) - $reserve)) '300MiB disk result is not maximal'
        Assert-True ($null -eq (Get-BcLayoutForBytes ([int64](200MB)))) '200MB disk should return null'
    }
    Check 'state roundtrip and atomic temp cleanup' {
        $s = New-BcState
        $s.status = 'installing'
        $s.targetDriveLetter = 'F'
        $s.lastError = '中文错误'
        Set-BcState $s
        $r = Get-BcState
        Assert-True ($r.status -eq 'installing') 'status mismatch'
        Assert-True ($r.targetDriveLetter -eq 'F') 'target mismatch'
        Assert-True ($r.lastError -eq '中文错误') 'utf8 mismatch'
        $tmp = @(Get-ChildItem -LiteralPath (Split-Path -Parent (Get-BcStatePath)) -Filter '*.tmp' -ErrorAction SilentlyContinue)
        Assert-True ($tmp.Count -eq 0) 'temp files left'
    }
    Check 'cache candidates filter' {
        $disks = @(
            [pscustomobject]@{Number=0;FriendlyName='sys';BusType='RAID';Size=[int64]500GB;IsSystem=$true;IsBoot=$true;IsOffline=$false;IsReadOnly=$false;DriveLetters=@('C');Volumes=@([pscustomobject]@{DriveLetter='C';Label='Windows';Size=[int64]500GB})},
            [pscustomobject]@{Number=1;FriendlyName='cache';BusType='RAID';Size=[int64]40GB;IsSystem=$false;IsBoot=$false;IsOffline=$false;IsReadOnly=$false;DriveLetters=@('X');Volumes=@([pscustomobject]@{DriveLetter='X';Label='Cache';Size=[int64]40GB})},
            [pscustomobject]@{Number=2;FriendlyName='offline';BusType='RAID';Size=[int64]40GB;IsSystem=$false;IsBoot=$false;IsOffline=$true;IsReadOnly=$true;DriveLetters=@();Volumes=@()},
            [pscustomobject]@{Number=3;FriendlyName='target';BusType='RAID';Size=[int64]100GB;IsSystem=$false;IsBoot=$false;IsOffline=$false;IsReadOnly=$false;DriveLetters=@('F');Volumes=@([pscustomobject]@{DriveLetter='F';Label='Data';Size=[int64]100GB})},
            [pscustomobject]@{Number=4;FriendlyName='cd';BusType='CDROM';Size=[int64]1GB;IsSystem=$false;IsBoot=$false;IsOffline=$false;IsReadOnly=$true;DriveLetters=@('D');Volumes=@()},
            [pscustomobject]@{Number=5;FriendlyName='small';BusType='RAID';Size=[int64]100MB;IsSystem=$false;IsBoot=$false;IsOffline=$false;IsReadOnly=$false;DriveLetters=@();Volumes=@()}
        )
        $c = @(Get-BcCacheCandidates -Disks $disks -TargetDiskNumber 3)
        $nums = @($c | ForEach-Object { $_.Number })
        Assert-True (($nums -contains 1) -and ($nums -contains 2)) "cache got $($nums -join ',')"
        Assert-True (($nums -notcontains 0) -and ($nums -notcontains 3) -and ($nums -notcontains 4) -and ($nums -notcontains 5)) "cache got $($nums -join ',')"
        $t = @(Get-BcTargetCandidates -Disks $disks -CacheDiskNumber 1)
        $letters = @($t | ForEach-Object { $_.DriveLetter })
        Assert-True ($letters.Count -eq 1 -and $letters[0] -eq 'F') "targets got $($letters -join ',')"
    }
    Check 'test-signed gate requires explicit consent on physical host' {
        $threw = $false
        try { Assert-BcWriteAllowed -IsTestMode $true -IsVm $false } catch { $threw = $true }
        Assert-True $threw 'expected throw without consent'
        Assert-BcWriteAllowed -IsTestMode $true -IsVm $false -AllowTestSignedPhysical
        $threw2 = $false
        try { Assert-BcWriteAllowed -IsTestMode $true -IsVm $false -AllowTestSignedPhysical:$false } catch { $threw2 = $true }
        Assert-True $threw2 'expected throw with false switch'
        Assert-BcWriteAllowed -IsTestMode $false -IsVm $false
        Assert-BcWriteAllowed -IsTestMode $true -IsVm $true
        Assert-True ((Test-Path function:Test-BcTestSigningActive) -and (Test-Path function:Test-BcTestSigningConfigured) -and (Test-Path function:Test-BcSecureBootEnabled)) 'missing test-signing helpers'
    }
    Check 'job result roundtrip' {
        Write-BcJobResult -JobId 'unitjob' -Result ([pscustomobject]@{ ok=$true; message='完成'; rebootRequired=$true })
        $r = Read-BcJobResult -JobId 'unitjob'
        Assert-True ($r.ok -eq $true) 'ok'
        Assert-True ($r.message -eq '完成') 'message'
        Assert-True ($r.rebootRequired -eq $true) 'reboot'
    }
    Check 'utf8 bom copy' {
        $src = Join-Path $tempRoot 'src.txt'
        $dst = Join-Path $tempRoot 'dst.ps1'
        [IO.File]::WriteAllText($src, '中文测试', (New-Object Text.UTF8Encoding($false)))
        Copy-BcUtf8Bom -Source $src -Destination $dst
        $b = [IO.File]::ReadAllBytes($dst)
        Assert-True ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF) 'no bom'
        Assert-True ([IO.File]::ReadAllText($dst, [Text.Encoding]::UTF8) -eq '中文测试') 'content'
    }
    Check 'driver test-mode detection' {
        $sys = Join-Path $root 'build\blockcache-shutdown-bounded.sys'
        $cer = Join-Path $root 'build\blockcache-test.cer'
        if (-not (Test-Path -LiteralPath $sys) -or -not (Test-Path -LiteralPath $cer)) {
            Write-Host 'SKIP  driver test-mode detection (build artifacts not present in repo)'
            return
        }
        Assert-True (Get-BcDriverIsTestSigned -DriverPath $sys -CertPath $cer) 'expected test signed'
    }
    Check 'ready L2 lookup finds target volume above id 4' {
        $origCtrl = ${function:Get-BcCtrlVersion}
        $origL2 = ${function:Get-BcL2State}
        $origParams = ${function:Get-BcParameters}
        try {
            Set-Item function:Get-BcCtrlVersion { return 0x20000 }
            Set-Item function:Get-BcParameters { [pscustomobject]@{ AutoAttachVolume = 7 } }
            Set-Item function:Get-BcL2State {
                param([int]$VolumeId = 0)
                [pscustomobject]@{
                    VolumeId = $VolumeId; TotalBytes = $(if ($VolumeId -eq 7) { 34359738368 } else { 0 })
                    TotalBlocks = $(if ($VolumeId -eq 7) { 8388608 } else { 0 }); BlockSize = 4096
                    Ready = $(if ($VolumeId -eq 7) { 1 } else { 0 })
                }
            }
            $found = Find-BcReadyL2Volume
            Assert-True ($null -ne $found) 'ready volume not found'
            Assert-True ($found.VolumeId -eq 7) "volume id=$($found.VolumeId)"
            Assert-True ($found.TotalBytes -eq 34359738368) 'total bytes'
        } finally {
            Set-Item function:Get-BcCtrlVersion $origCtrl
            Set-Item function:Get-BcL2State $origL2
            Set-Item function:Get-BcParameters $origParams
        }
    }
    Check 'install/stop/uninstall/ui scripts parse' {
        foreach ($rel in @('product\app\install.ps1','product\app\stop.ps1','product\app\uninstall.ps1','product\app\ui.ps1','product\app\lib\driverctl.ps1','tools\package.ps1')) {
            $p = Join-Path $root $rel
            Assert-True (Test-Path -LiteralPath $p) "missing $p"
            $tokens = $null; $errs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
            Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        }
    }
    Check 'driver control client exposes Invalidate and ResetStats' {
        $type = [BCProductClient]
        foreach ($name in @('Invalidate','ResetStats')) {
            $m = $type.GetMethod($name, [Reflection.BindingFlags]'Public,Static')
            Assert-True ($null -ne $m) "missing static method $name"
            Assert-True ($m.ReturnType -eq [int]) "$name return type=$($m.ReturnType)"
            $ps = @($m.GetParameters())
            Assert-True (($ps.Count -eq 1) -and ($ps[0].ParameterType -eq [int])) "$name signature mismatch"
        }
    }
    Check 'driver control wrappers are exported with mandatory VolumeId' {
        foreach ($name in @('Invoke-BcInvalidate','Invoke-BcResetStats')) {
            $cmd = Get-Command $name -ErrorAction SilentlyContinue
            Assert-True (($null -ne $cmd) -and ($cmd.CommandType -eq 'Function')) "missing function $name"
            Assert-True ($cmd.Parameters.ContainsKey('VolumeId')) "$name missing VolumeId parameter"
            Assert-True ($cmd.Parameters['VolumeId'].ParameterType -eq [int]) "$name VolumeId type mismatch"
            $mandatory = @($cmd.Parameters['VolumeId'].Attributes | Where-Object { ($_ -is [System.Management.Automation.ParameterAttribute]) -and $_.Mandatory })
            Assert-True ($mandatory.Count -ge 1) "$name VolumeId must be mandatory"
        }
    }
    Check 'v3 driver version boundary check' {
        Assert-True ((Test-BcDriverSupportsV3 0x0002FFFF) -eq $false) '0x0002FFFF must not be treated as v3'
        Assert-True ((Test-BcDriverSupportsV3 0x00030000) -eq $true) '0x00030000 must be treated as v3'
        Assert-True ((Test-BcDriverSupportsV3 0x00030001) -eq $true) '0x00030001 must be treated as v3'
    }
    Check 'install.ps1 declares int64 CacheBytes defaulting to zero' {
        $p = Join-Path $root 'product\app\install.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $found = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'CacheBytes' })
        Assert-True ($found.Count -eq 1) "CacheBytes parameter count=$($found.Count)"
        $param = $found[0]
        $typeNames = @($param.Attributes | Where-Object { $_ -is [System.Management.Automation.Language.TypeConstraintAst] } | ForEach-Object { $_.TypeName.FullName })
        Assert-True (($typeNames -contains 'System.Int64') -or ($param.StaticType -eq [int64])) "CacheBytes type=$($typeNames -join ',') static=$($param.StaticType)"
        Assert-True ($null -ne $param.DefaultValue) 'CacheBytes needs default 0'
        $def = $param.DefaultValue.SafeGetValue()
        Assert-True (($def -is [int]) -or ($def -is [int64])) "CacheBytes default type=$($def.GetType().FullName)"
        Assert-True ([int64]$def -eq 0) "CacheBytes default=$def"
    }
    Check 'install.ps1 wires v3 layout, state fields, file helper and driver guard' {
        $p = Join-Path $root 'product\app\install.ps1'
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        foreach ($token in @('cacheLayoutVersion','cacheIndexBytes','cacheDataOffset','Get-BcLayoutForDataBytes','Test-BcDriverSupportsV3','New-BcL2File','lib\cachefile.ps1','Get-BcMaxDataBytesForDisk','Test-BcCapacityRequest')) {
            Assert-True ($src.Contains($token)) "install.ps1 missing $token"
        }
        Assert-True ($src -match 'cacheLayoutVersion\s*=\s*3') 'cacheLayoutVersion not written as 3'
        Assert-True ($src -match 'cacheIndexBytes\s*=\s*(\[int64\])?\$layout\.IndexBytes') 'cacheIndexBytes not sourced from layout.IndexBytes'
        Assert-True ($src -match 'cacheDataOffset\s*=\s*(\[int64\])?\$layout\.DataOffset') 'cacheDataOffset not sourced from layout.DataOffset'
        Assert-True ($src -notmatch 'Get-BcLayoutForBytes\s+-Bytes\s+\(\[int64\]\$d\.Size\)') 'install.ps1 still creates layout from disk size'
        Assert-True ($src -notmatch 'Get-BcLayoutForBytes\s+-Bytes\s+\(\[int64\]\$vol\.Size\)') 'install.ps1 still creates layout from volume size'
        $guardAt = $src.IndexOf('Test-BcDriverSupportsV3')
        $formatCallAt = $src.LastIndexOf('Format-BcCacheDisk -DiskNumber')
        $createCallAt = $src.LastIndexOf('New-BcL2File')
        Assert-True ($guardAt -ge 0 -and $formatCallAt -gt 0 -and $guardAt -lt $formatCallAt) 'v3 driver guard must precede cache disk formatting'
        Assert-True ($createCallAt -gt 0 -and $guardAt -lt $createCallAt) 'v3 driver guard must precede cache file creation'
    }
    Check 'cachefile.ps1 exists, parses and exports resize contracts' {
        $p = Join-Path $lib 'cachefile.ps1'
        Assert-True (Test-Path -LiteralPath $p) "missing $p"
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $defaults = @{}
        foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
            $pb = $fn.Body.ParamBlock
            if ($pb) {
                foreach ($prm in $pb.Parameters) {
                    if ($null -ne $prm.DefaultValue) { $defaults[$fn.Name + ':' + $prm.Name.VariablePath.UserPath] = $prm.DefaultValue.SafeGetValue() }
                }
            }
        }
        . $p
        $newCmd = Get-Command 'New-BcL2File' -CommandType Function -ErrorAction SilentlyContinue
        Assert-True ($null -ne $newCmd) 'missing New-BcL2File'
        Assert-True ($newCmd.Parameters.ContainsKey('DriveLetter') -and $newCmd.Parameters['DriveLetter'].ParameterType -eq [string]) 'New-BcL2File DriveLetter must be string'
        Assert-True ($newCmd.Parameters.ContainsKey('FileBytes') -and $newCmd.Parameters['FileBytes'].ParameterType -eq [int64]) 'New-BcL2File FileBytes must be int64'
        $waitCmd = Get-Command 'Wait-BcL2Ready' -CommandType Function -ErrorAction SilentlyContinue
        Assert-True ($null -ne $waitCmd) 'missing Wait-BcL2Ready'
        Assert-True ($waitCmd.Parameters.ContainsKey('VolumeId') -and $waitCmd.Parameters['VolumeId'].ParameterType -eq [int]) 'Wait-BcL2Ready VolumeId must be int'
        Assert-True ($waitCmd.Parameters.ContainsKey('Layout')) 'Wait-BcL2Ready missing Layout'
        Assert-True ($waitCmd.Parameters.ContainsKey('TimeoutMs') -and $waitCmd.Parameters['TimeoutMs'].ParameterType -eq [int]) 'Wait-BcL2Ready TimeoutMs must be int'
        Assert-True ($defaults['Wait-BcL2Ready:TimeoutMs'] -eq 10000) "Wait-BcL2Ready timeout default=$($defaults['Wait-BcL2Ready:TimeoutMs'])"
        $stopCmd = Get-Command 'Stop-BcL2ViaChild' -CommandType Function -ErrorAction SilentlyContinue
        Assert-True ($null -ne $stopCmd) 'missing Stop-BcL2ViaChild'
        Assert-True ($stopCmd.Parameters.ContainsKey('VolumeId') -and $stopCmd.Parameters['VolumeId'].ParameterType -eq [int]) 'Stop-BcL2ViaChild VolumeId must be int'
        Assert-True ($stopCmd.Parameters.ContainsKey('TimeoutMs') -and $stopCmd.Parameters['TimeoutMs'].ParameterType -eq [int]) 'Stop-BcL2ViaChild TimeoutMs must be int'
        Assert-True ($defaults['Stop-BcL2ViaChild:TimeoutMs'] -eq 10000) "Stop-BcL2ViaChild timeout default=$($defaults['Stop-BcL2ViaChild:TimeoutMs'])"
    }
    Check 'Wait-BcL2Ready requires ready state and exact geometry' {
        $p = Join-Path $lib 'cachefile.ps1'
        Assert-True (Test-Path -LiteralPath $p) "missing $p"
        . $p
        $origL2 = ${function:Get-BcL2State}
        try {
            $layout = [pscustomobject]@{ Blocks = [int64]65536; BlockSize = 4096; DataBytes = [int64]268435456 }
            Set-Item function:Get-BcL2State {
                param([int]$VolumeId = 0)
                [pscustomobject]@{ VolumeId = $VolumeId; Ready = 1; TotalBlocks = [int64]65536; BlockSize = 4096 }
            }
            $ok = Wait-BcL2Ready -VolumeId 9 -Layout $layout -TimeoutMs 300
            Assert-True ($ok -eq $true) "ready matching layout returned $ok"
            $badCases = @(
                @{ Name = 'not ready'; Ready = 0; TotalBlocks = [int64]65536; BlockSize = 4096 },
                @{ Name = 'wrong blocks'; Ready = 1; TotalBlocks = [int64]65535; BlockSize = 4096 },
                @{ Name = 'wrong block size'; Ready = 1; TotalBlocks = [int64]65536; BlockSize = 8192 }
            )
            foreach ($c in $badCases) {
                $script:mockReady = $c
                Set-Item function:Get-BcL2State {
                    param([int]$VolumeId = 0)
                    [pscustomobject]@{ VolumeId = $VolumeId; Ready = [int]$script:mockReady.Ready; TotalBlocks = [int64]$script:mockReady.TotalBlocks; BlockSize = [int]$script:mockReady.BlockSize }
                }
                $r = Wait-BcL2Ready -VolumeId 9 -Layout $layout -TimeoutMs 120
                Assert-True ($r -eq $false) "bad geometry $($c.Name) accepted: $r"
            }
            $script:pollCount = 0
            Set-Item function:Get-BcL2State {
                param([int]$VolumeId = 0)
                $script:pollCount++
                if ($script:pollCount -lt 3) {
                    [pscustomobject]@{ VolumeId = $VolumeId; Ready = 0; TotalBlocks = [int64]65536; BlockSize = 4096 }
                } else {
                    [pscustomobject]@{ VolumeId = $VolumeId; Ready = 1; TotalBlocks = [int64]65536; BlockSize = 4096 }
                }
            }
            $late = Wait-BcL2Ready -VolumeId 9 -Layout $layout -TimeoutMs 1500
            Assert-True ($late -eq $true) 'did not become ready after polling'
            Assert-True ($script:pollCount -ge 3) "poll count=$($script:pollCount)"
        } finally {
            Set-Item function:Get-BcL2State $origL2
        }
    }
    Check 'update-driver.ps1 exists, parses and safely upgrades without touching cache file' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        Assert-True (Test-Path -LiteralPath $p) "missing $p"
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $found = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'JobId' })
        Assert-True ($found.Count -eq 1) "JobId parameter count=$($found.Count)"
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        foreach ($token in @('Write-BcSafeParameters','Get-AuthenticodeSignature','rebootRequired','Write-BcJobResult','Get-BcState','Set-BcState','update-driver')) {
            Assert-True ($src.Contains($token)) "update-driver.ps1 missing $token"
        }
        Assert-True ($src -match "Status\s+-ne\s+'Valid'|Status\s+-eq\s+'Valid'") 'update-driver.ps1 must check Authenticode Valid'
        Assert-True ($src -notmatch '(?im)Remove-Item[^\r\n]*cacheFilePath') 'update-driver.ps1 must not remove cacheFilePath'
        Assert-True ($src -notmatch '(?im)Remove-Item[^\r\n]*blockcache\.bin') 'update-driver.ps1 must not remove blockcache.bin'
        Assert-True ($src -notmatch '(?im)^\s*\.\s+.*install\.ps1') 'update-driver.ps1 must not dot-source install.ps1'
    }

    # ---- Task 5 R2 regression contracts (added after R1 T5 checks; earlier checks untouched) ----
    Check 'Get-BcFormattedDiskFreeLowerBound returns conservative formatted-free lower bound' {
        $cmd = Get-Command 'Get-BcFormattedDiskFreeLowerBound' -ErrorAction SilentlyContinue
        Assert-True ($null -ne $cmd) 'missing Get-BcFormattedDiskFreeLowerBound'
        $cases = @(
            @{ In = [int64]0; Expect = [int64]0 },
            @{ In = [int64](-1); Expect = [int64]0 },
            @{ In = [int64]314572800; Expect = [int64]301989888 },
            @{ In = [int64]68719476736; Expect = [int64]68577843478 },
            @{ In = [int64]500107862016; Expect = [int64]499103451987 },
            @{ In = [int64]1099511627776; Expect = [int64]1097308410216 }
        )
        foreach ($c in $cases) {
            $got = Get-BcFormattedDiskFreeLowerBound -DiskBytes $c.In
            Assert-True ($got -is [int64]) "DiskBytes=$($c.In) returned $($got.GetType().FullName), expected Int64"
            Assert-True ([int64]$got -eq [int64]$c.Expect) "DiskBytes=$($c.In) got=$got expect=$($c.Expect)"
        }
        $smallBound = Get-BcFormattedDiskFreeLowerBound -DiskBytes ([int64]300MB)
        $smallMax = Get-BcMaxDataBytesForDisk -DiskBytes $smallBound
        Assert-True ($null -ne $smallMax -and [int64]$smallMax -ge [int64]256MB) "300MiB disk bound=$smallBound maxData=$smallMax"
        $capOk = Test-BcCapacityRequest -DataBytes ([int64]$smallMax) -DiskBytes ([int64]$smallBound) -TotalRamBytes ([int64]64GB)
        Assert-True ($capOk.Ok -eq $true) "300MiB conservative max rejected: $($capOk.Error)"
        Assert-True ([int64]$capOk.Layout.FileBytes -le ($smallBound - 16MB)) 'layout exceeds conservative disk budget'
        $capTooBig = Test-BcCapacityRequest -DataBytes ([int64]$smallMax + 4096) -DiskBytes ([int64]$smallBound) -TotalRamBytes ([int64]64GB)
        Assert-True ($capTooBig.Ok -eq $false) 'one data block above conservative max must not fit'
    }

    Check 'install.ps1 preflight uses lower-bound budget and post-format rechecks real free space' {
        $p = Join-Path $root 'product\app\install.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        Assert-True ($src.Contains('$preDiskBudget = Get-BcFormattedDiskFreeLowerBound -DiskBytes $preDiskBytes')) 'preflight lower-bound assignment missing'
        Assert-True ($src -match 'Get-BcMaxDataBytesForDisk\s+-DiskBytes\s+\$preDiskBudget') 'preflight maxData must use lower-bound budget'
        Assert-True ($src -match 'Test-BcCapacityRequest\s+-DataBytes\s+\$preRequested\s+-DiskBytes\s+\$preDiskBudget\s+-TotalRamBytes\s+\$preRamBytes') 'preflight capacity must use lower-bound budget'
        foreach ($token in @('formattedFreeLowerBound=', 'maxDataByDisk=', 'fileBytes=', 'diskBytes=')) {
            Assert-True ($src.Contains($token)) "capacity preflight log missing $token"
        }
        Assert-True ($src -match 'Test-BcCapacityRequest\s+-DataBytes\s+\$dataBytes\s+-DiskBytes\s+\$volumeFreeBytes\s+-TotalRamBytes\s+\$totalRamBytes') 'post-format real SizeRemaining recheck missing'
        $boundAt = $src.IndexOf('$preDiskBudget = Get-BcFormattedDiskFreeLowerBound -DiskBytes $preDiskBytes')
        $mutationAt = $src.IndexOf('$script:MutationStarted = $true')
        Assert-True ($boundAt -ge 0 -and $mutationAt -ge 0 -and $boundAt -lt $mutationAt) 'lower-bound preflight must precede mutations'
    }

    Check 'install.ps1 rejects invalid states before side effects and gates runtime cleanup' {
        $p = Join-Path $root 'product\app\install.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        Assert-True ($src.Contains('$script:MutationStarted = $false')) 'missing MutationStarted flag initialization'
        Assert-True ($src.Contains('$script:PreflightFailed = $true')) 'missing PreflightFailed marking'
        $marker = '$script:MutationStarted = $true'
        $markerCount = ([regex]::Matches($src, [regex]::Escape($marker))).Count
        Assert-True ($markerCount -eq 1) "MutationStarted=true count=$markerCount"
        $mAt = $src.IndexOf($marker)
        Assert-True ($mAt -ge 0) 'MutationStarted=true assignment missing'

        foreach ($msg in @('只有“已停止”状态可以重新配置', '只有“已停止”状态可以恢复加速', '检测到残留驱动服务或卷过滤器', '驱动服务或过滤器缺失')) {
            $pos = $src.IndexOf($msg)
            Assert-True ($pos -ge 0 -and $pos -lt $mAt) "precondition message not in read-only validation phase: $msg"
        }
        $v3At = $src.IndexOf('Assert-BcV3DriverReady -Action')
        Assert-True ($v3At -ge 0 -and $v3At -lt $mAt) 'v3 driver validation must precede MutationStarted'
        $sideEffects = @(
            'Enable-BcTestSigning',
            'Install-BcCertificateIfNeeded\s+-CertPath',
            'Write-BcSafeParameters',
            'Set-BcState\s+\$state',
            'Install-BcDriverFile',
            'Install-BcServiceRegistration',
            'Install-BcFilterRegistration',
            'Format-BcCacheDisk\s+-DiskNumber',
            'Ensure-BcCacheDiskOnline\s+-DiskNumber',
            'New-BcL2File\s+-DriveLetter'
        )
        foreach ($pat in $sideEffects) {
            $m = [regex]::Match($src, "(?m)^[ \t]*$pat\b")
            Assert-True ($m.Success) "missing side-effect invocation /$pat/"
            Assert-True ($m.Index -gt $mAt) "side effect /$pat/ at $($m.Index) must be after MutationStarted at $mAt"
        }
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $mainTry = $tries[0]
        $catchText = $mainTry.CatchClauses[0].Body.Extent.Text
        $guard = 'if ($script:MutationStarted -and -not $script:PreflightFailed)'
        $guardIdx = $catchText.IndexOf($guard)
        Assert-True ($guardIdx -ge 0) 'catch runtime guard missing'
        $beforeGuard = $catchText.Substring(0, $guardIdx)
        Assert-True ($beforeGuard -notmatch 'Write-BcSafeParameters|Set-BcState|\$result\.state\s*=\s*\$state') 'preflight rejection prefix must not touch params/state/result.state'
        Assert-True ($beforeGuard -match '\$result\.state\s*=\s*\$null') 'preflight rejection must keep result.state null'
        $guarded = $catchText.Substring($guardIdx)
        foreach ($token in @('Write-BcSafeParameters', 'Set-BcState $state', '$result.state = $state')) {
            Assert-True ($guarded.Contains($token)) "runtime cleanup missing $token"
        }
    }

    Check 'update-driver.ps1 stages in driver dir, moves old aside and never deletes backup in finally' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        Assert-True ($src.Contains("Start-BcLog -Name 'update-driver' -JobId `$JobId")) 'update-driver must log to JobId-specific path'
        Assert-True ($src -notmatch "Start-BcLog[^\r\n]*-JobId\s+''") 'update-driver Start-BcLog must not use empty JobId'
        foreach ($token in @(
            "`$driverDir = Join-Path `$env:SystemRoot 'System32\drivers'",
            "`$dstDriver = Join-Path `$driverDir 'blockcache.sys'",
            'blockcache.sys.new-',
            'blockcache.sys.old-'
        )) {
            Assert-True ($src.Contains($token)) "update-driver missing path/staging token: $token"
        }
        $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $copyStage = @($cmds | Where-Object { $_.GetCommandName() -eq 'Copy-Item' -and $_.Extent.Text -match '\$stagePath' })
        Assert-True ($copyStage.Count -ge 1) 'staging Copy-Item to $stagePath missing'
        Assert-True ($src -notmatch 'Copy-Item[^\r\n]*-Destination\s+\$dstDriver') 'must not Copy-Item directly onto $dstDriver'
        $copyToDst = @($cmds | Where-Object { $_.GetCommandName() -eq 'Copy-Item' -and $_.Extent.Text -match '\$dstDriver' })
        Assert-True ($copyToDst.Count -eq 0) 'Copy-Item command must not reference target driver (use stage -> Rename/Move)'
        $renameCmds = @($cmds | Where-Object { $_.GetCommandName() -eq 'Rename-Item' -and $_.Extent.Text -match '\$backupPath' })
        Assert-True ($renameCmds.Count -ge 1) 'Rename-Item old driver to $backupPath missing'
        $moveCmds = @($cmds | Where-Object { $_.GetCommandName() -eq 'Move-Item' -and $_.Extent.Text -match '\$stagePath' -and $_.Extent.Text -match '\$dstDriver' })
        Assert-True ($moveCmds.Count -ge 1) 'Move-Item staged driver to target missing'
        $assignments = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
        $driverTouch = @($assignments | Where-Object { $_.Left.Extent.Text.Trim() -eq '$driverTouched' -and $_.Right.Extent.Text.Trim() -eq '$true' })
        Assert-True ($driverTouch.Count -eq 1) 'driverTouched=true assignment missing'
        $firstOp = [Math]::Min($renameCmds[0].Extent.StartOffset, $moveCmds[0].Extent.StartOffset)
        Assert-True ($driverTouch[0].Extent.StartOffset -lt $firstOp) 'driverTouched=true must precede Rename-Item/Move-Item'

        $delayed = [regex]::Match($src, 'MoveFileExDelayedW\(\s*\$backupPath\s*,\s*\[IntPtr\]::Zero\s*,\s*4\s*\)')
        Assert-True ($delayed.Success) 'MoveFileExDelayedW($backupPath,[IntPtr]::Zero,4) missing'
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $finallyText = $tries[0].Finally.Extent.Text
        Assert-True ($finallyText.Contains('$stagePath')) 'finally must clean stage file'
        Assert-True ($finallyText -notmatch '\$backupPath') 'finally must NEVER delete or touch backup file'
        Assert-True ($finallyText -notmatch 'MoveFileExDelayedW') 'delayed backup deletion must not run in finally'
        $removeBackup = @($cmds | Where-Object { $_.GetCommandName() -eq 'Remove-Item' -and $_.Extent.Text -match '\$backupPath' })
        Assert-True ($removeBackup.Count -eq 0) 'update-driver must never Remove-Item the backup path'
    }

    Check 'update-driver.ps1 rollback is gated: driver first, params/state only after driver restored' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $catchAst = $tries[0].CatchClauses[0].Body
        $catchText = $catchAst.Extent.Text
        Assert-True ($catchText -match '\$result\.ok\s*=\s*\$false') 'failure result.ok=false missing from catch'
        Assert-True ($catchText -match '\$result\.version\s*=\s*''''' ) 'failure result.version empty string missing from catch'
        $guardIf = @($catchAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$driverTouched\s+-and\s+-not\s+\$driverRollbackOk' })
        Assert-True ($guardIf.Count -ge 1) 'driver rollback failure safety guard missing'
        $guardText = $guardIf[0].Extent.Text
        foreach ($token in @('$state.status = ''failed''', '$backupPath', '$result.rebootRequired = $true', 'Write-BcJobResult', 'exit 1')) {
            Assert-True ($guardText.Contains($token)) "driver rollback failure guard missing $token"
        }
        Assert-True ($guardText -notmatch 'Restore-BcUpdateParameters') 'driver rollback failure must not restore old parameters'
        Assert-True ($guardText -notmatch 'Set-BcState\s+\$oldStateSnapshot') 'driver rollback failure must not restore old state'
        Assert-True ($guardText -notmatch '已回滚|回滚成功|rollback succeeded') 'driver rollback failure must not claim rollback succeeded'
        foreach ($token in @('$backupDisplay = if ($backupPath)', '$driverFailGuidance =', '$state.lastError = ($msg + ''；'' + $driverFailGuidance)')) {
            Assert-True ($guardText.Contains($token)) "driver rollback failure state guidance missing $token"
        }

        $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $restoreParams = @($cmds | Where-Object { $_.GetCommandName() -eq 'Restore-BcUpdateParameters' })
        Assert-True ($restoreParams.Count -eq 1) "Restore-BcUpdateParameters call count=$($restoreParams.Count) (expected single gated call)"
        Assert-True ($restoreParams[0].Extent.StartOffset -gt $guardIf[0].Extent.EndOffset) 'Restore-BcUpdateParameters must be after driver rollback failure guard'
        $restoreState = @($cmds | Where-Object { $_.GetCommandName() -eq 'Set-BcState' -and $_.Extent.Text -match '\$oldStateSnapshot' })
        Assert-True ($restoreState.Count -eq 1) "Set-BcState old snapshot call count=$($restoreState.Count)"
        Assert-True ($restoreState[0].Extent.StartOffset -gt $restoreParams[0].Extent.StartOffset) 'old state restore must follow successful params restore'
        $paramsFailGuard = @($catchAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$paramsRollbackOk' -and $_.Extent.Text -match '\$result\.version\s*=\s*''''' })
        Assert-True ($paramsFailGuard.Count -ge 1) 'params rollback failure guard missing'
        Assert-True ($paramsFailGuard[0].Extent.EndOffset -lt $restoreState[0].Extent.StartOffset) 'params rollback failure guard must exit before state restore'
        $falseAssignments = [regex]::Matches($catchText, '\$result\.rebootRequired\s*=\s*\$false')
        Assert-True ($falseAssignments.Count -eq 1) "catch rebootRequired=false count=$($falseAssignments.Count) (expected only full-rollback path)"
        Assert-True (($catchAst.Extent.StartOffset + $falseAssignments[0].Index) -gt $restoreState[0].Extent.StartOffset) 'rebootRequired=false must only be set after state rollback succeeds'
    }

    Check 'update-driver.ps1 no-op and certificate/signature ordering follow M-1 and M-2' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        $ifs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true))
        $noop = @($ifs | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$hadOldDriver\s+-and\s+\$oldDriverHash\s+-eq\s+\$expectedHash' })
        Assert-True ($noop.Count -ge 1) 'hash-equal no-op branch missing'
        $noopText = $noop[0].Extent.Text
        foreach ($token in @('Write-BcJobResult', 'exit 0', '驱动已是最新，无需更新。', 'stopped_pending_reboot')) {
            Assert-True ($noopText.Contains($token)) "no-op branch missing $token"
        }
        Assert-True ($noopText -match '\$result\.ok\s*=\s*\$true') 'no-op must return ok=true'
        Assert-True ($noopText -match '\$result\.rebootRequired\s*=\s*\$true' -and $noopText -match '\$result\.rebootRequired\s*=\s*\$false') 'no-op must set rebootRequired by state'
        Assert-True ($noopText -notmatch 'Write-BcSafeParameters|Install-BcUpdateCertificateIfNeeded|Import-Certificate|Set-BcState') 'no-op must not write params/cert/state'

        $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $certCall = @($cmds | Where-Object { $_.GetCommandName() -eq 'Install-BcUpdateCertificateIfNeeded' })
        Assert-True ($certCall.Count -eq 1) "certificate import call count=$($certCall.Count)"
        $copyStage = @($cmds | Where-Object { $_.GetCommandName() -eq 'Copy-Item' -and $_.Extent.Text -match '\$stagePath' })
        Assert-True ($copyStage.Count -ge 1) 'stage copy missing'
        Assert-True ($noop[0].Extent.StartOffset -lt $copyStage[0].Extent.StartOffset) 'no-op branch must precede stage copy'
        Assert-True ($copyStage[0].Extent.StartOffset -lt $certCall[0].Extent.StartOffset) 'stage copy must occur before cert import'
        $sigStage = @($cmds | Where-Object { $_.GetCommandName() -eq 'Get-AuthenticodeSignature' -and $_.Extent.Text -match '\$stagePath' })
        Assert-True ($sigStage.Count -ge 1) 'stage signature verification missing'
        Assert-True ($certCall[0].Extent.StartOffset -lt $sigStage[0].Extent.StartOffset) 'certificate import/check must precede stage signature Valid re-verification'
        $sigDst = @($cmds | Where-Object { $_.GetCommandName() -eq 'Get-AuthenticodeSignature' -and $_.Extent.Text -match '\$dstDriver' })
        Assert-True ($sigDst.Count -ge 1) 'target signature verification missing'
        $thumbAt = $src.IndexOf('$sigSrc.SignerCertificate.Thumbprint')
        Assert-True ($thumbAt -ge 0) 'signer thumbprint precheck missing'
        Assert-True ($thumbAt -lt $certCall[0].Extent.StartOffset) 'signer thumbprint must be checked before importing certificate'
        Assert-True ($src -notmatch "\$sigSrc\.Status\s+-ne\s+'Valid'") 'must not reject source only because cert is not yet trusted; re-verify after import'
        Assert-True ($src.Contains('[BCProductNative]::MoveFileExDelayedW($backupPath, [IntPtr]::Zero, 4)')) 'delayed deletion must reuse common BCProductNative helper'
        Assert-True ($src -notmatch 'class BCUpdateNative') 'must not redefine a duplicate native helper in update-driver.ps1'
        foreach ($token in @('function Get-BcUpdateDriverVersionLabel {', 'param([string]$DriverPath, [string]$PackageVersion)', "if (`$PackageVersion) { return [string]`$PackageVersion }", "return '0x00030000'", 'Get-BcUpdateDriverVersionLabel -DriverPath $driverSrc -PackageVersion $packageVersion', 'peFileVersion=')) {
            Assert-True ($src.Contains($token)) "version label fallback contract missing $token"
        }
        Assert-True ($src.Contains('versionLabel=') -and $src.Contains('peFileVersion=')) 'log must distinguish fallback version label from actual PE FileVersion'
        Assert-True ($src -notmatch '\$versionLabel\b') 'version label fallback must use the defined variable (no undefined $versionLabel)'
    }

    Check 'update-driver.ps1 sets touched flags before writes and snapshots state before Set-BcState' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $assignments = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true))
        $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $paramsTouch = @($assignments | Where-Object { $_.Left.Extent.Text.Trim() -eq '$paramsTouched' -and $_.Right.Extent.Text.Trim() -eq '$true' })
        Assert-True ($paramsTouch.Count -eq 1) 'paramsTouched=true assignment missing'
        $writeSafe = @($cmds | Where-Object { $_.GetCommandName() -eq 'Write-BcSafeParameters' })
        Assert-True ($writeSafe.Count -ge 1) 'Write-BcSafeParameters call missing'
        Assert-True ($paramsTouch[0].Extent.StartOffset -lt $writeSafe[0].Extent.StartOffset) 'paramsTouched=true must precede Write-BcSafeParameters'

        $snapshot = @($assignments | Where-Object { $_.Left.Extent.Text.Trim() -eq '$oldStateSnapshot' })
        Assert-True ($snapshot.Count -eq 1) 'oldStateSnapshot assignment missing'
        $stateTouch = @($assignments | Where-Object { $_.Left.Extent.Text.Trim() -eq '$stateTouched' -and $_.Right.Extent.Text.Trim() -eq '$true' })
        Assert-True ($stateTouch.Count -eq 1) 'stateTouched=true assignment missing'
        $setState = @($cmds | Where-Object { $_.GetCommandName() -eq 'Set-BcState' -and $_.Extent.Text -match '\$state\s*$' })
        Assert-True ($setState.Count -ge 1) 'Set-BcState $state call missing'
        Assert-True ($snapshot[0].Extent.StartOffset -lt $stateTouch[0].Extent.StartOffset) 'snapshot old state before setting stateTouched'
        Assert-True ($stateTouch[0].Extent.StartOffset -lt $setState[0].Extent.StartOffset) 'stateTouched=true must precede Set-BcState'
    }

    # ---- Task 5 R3 regression contracts (added after R2 T5 checks; earlier checks untouched) ----
    Check 'update-driver.ps1 params rollback failure re-applies safe parameters before marking failed (contract)' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $catchAst = $tries[0].CatchClauses[0].Body
        $guard = @($catchAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$paramsRollbackOk' -and $_.Extent.Text -match '\$result\.version\s*=\s*''''' })
        Assert-True ($guard.Count -eq 1) "params rollback failure guard count=$($guard.Count)"
        $g = $guard[0]
        $gText = $g.Extent.Text
        $cmds = @($g.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $safeWrites = @($cmds | Where-Object { $_.GetCommandName() -eq 'Write-BcSafeParameters' })
        Assert-True ($safeWrites.Count -ge 1) 'params rollback failure must re-apply Write-BcSafeParameters'
        $reads = @($cmds | Where-Object { $_.GetCommandName() -eq 'Get-BcParameters' })
        Assert-True ($reads.Count -ge 1) 'params rollback failure must read back Get-BcParameters'
        Assert-True ($gText -match '\[int\]\$safeReadback\.Disabled\s*-eq\s*1') 'missing Disabled==1 readback check'
        Assert-True ($gText -match '\[int\]\$safeReadback\.AutoAttach\s*-eq\s*0') 'missing AutoAttach==0 readback check'
        $setStates = @($cmds | Where-Object { $_.GetCommandName() -eq 'Set-BcState' })
        Assert-True ($setStates.Count -ge 1) 'params rollback failure must mark state failed'
        Assert-True ($safeWrites[0].Extent.StartOffset -lt $reads[0].Extent.StartOffset) 'safe parameter write must precede readback'
        Assert-True ($reads[0].Extent.StartOffset -lt $setStates[0].Extent.StartOffset) 'safe parameter readback must precede Set-BcState failed'
        Assert-True ($safeWrites[0].Extent.StartOffset -lt $setStates[0].Extent.StartOffset) 'safe parameter write must precede Set-BcState failed'
        $successMsg = '旧驱动已就绪（本次未替换或已成功还原），但旧参数还原失败；已重新写入安全禁用参数（服务不会自动启动），需手动检查或清理后重新安装。'
        $failMsg = '旧驱动已就绪（本次未替换或已成功还原），但旧参数还原失败，且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载；请立即手动将服务启动类型设为禁用并关闭自动挂载，或重启后检查、清理并卸载。'
        Assert-True ($src.Contains($successMsg)) 'safe re-disable success message missing'
        Assert-True ($src.Contains($failMsg)) 'safe re-disable failure message missing'
        Assert-True ($gText.Contains('当前配置可能仍启用旧自动挂载')) 'failure branch must disclose auto-attach may still be enabled'
        Assert-True ($gText.Contains('手动将服务启动类型设为禁用并关闭自动挂载')) 'failure branch must give manual disable guidance'
        Assert-True ($gText -match '\$state\.lastError\s*=\s*\$result\.message') 'state.lastError must equal result.message'
        Assert-True ($gText -notmatch '保持安全|安全禁用参数仍然有效') 'params rollback failure branch must not claim safety unconditionally'
        Assert-True ($src.Contains('UPDATE-DRIVER PARAMS ROLLBACK FAILED')) 'params rollback failure must leave explicit log marker'
    }

    Check 'update-driver.ps1 params rollback failure isolated behavior stub distinguishes safe rewrite success and failure' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $catchAst = $tries[0].CatchClauses[0].Body
        $guard = @($catchAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$paramsRollbackOk' -and $_.Extent.Text -match '\$result\.version\s*=\s*''''' })
        Assert-True ($guard.Count -eq 1) "params rollback failure guard count=$($guard.Count)"
        $branchPath = Join-Path $tempRoot 'r3-n1-branch.ps1'
        $harnessPath = Join-Path $tempRoot 'r3-n1-harness.ps1'
        [IO.File]::WriteAllText($branchPath, $guard[0].Extent.Text, (New-Object System.Text.UTF8Encoding($true)))
        $harnessText = @'
param([string]$BranchPath, [string]$Mode, [string]$EventsPath)
$ErrorActionPreference = 'Stop'
$script:R3Events = $EventsPath
$script:R3Mode = $Mode
function Add-R3Event([string]$Name, $Data) {
    $o = [ordered]@{ ev = $Name }
    if ($null -ne $Data) {
        foreach ($k in @($Data.Keys)) { $o[$k] = $Data[$k] }
    }
    $line = (([pscustomobject]$o) | ConvertTo-Json -Compress -Depth 8) + "`n"
    [IO.File]::AppendAllText($script:R3Events, $line, (New-Object System.Text.UTF8Encoding($false)))
}
function Write-BcLog { param([string]$Message) }
function Restore-BcUpdateParameters { param($Snapshot) Add-R3Event 'restore' $null; throw 'stub restore failure' }
function Write-BcSafeParameters {
    Add-R3Event 'safe-write' $null
    if ($script:R3Mode -eq 'write-throw') { throw 'stub safe write failure' }
}
function Get-BcParameters {
    Add-R3Event 'params-read' $null
    if ($script:R3Mode -eq 'read-throw') { throw 'stub readback failure' }
    if ($script:R3Mode -eq 'bad-read') { return [pscustomobject]@{ Disabled = 0; AutoAttach = 1 } }
    return [pscustomobject]@{ Disabled = 1; AutoAttach = 0 }
}
function Set-BcState { param($State) Add-R3Event 'set-state' ([ordered]@{ status = [string]$State.status; lastError = [string]$State.lastError }) }
function Write-BcJobResult {
    param($JobId, $Result)
    $stateStatus = ''; $stateLastError = ''
    if ($null -ne $Result.PSObject.Properties['state'] -and $Result.state) {
        $stateStatus = [string]$Result.state.status
        $stateLastError = [string]$Result.state.lastError
    }
    Add-R3Event 'job-result' ([ordered]@{
        ok = [bool]$Result.ok
        message = [string]$Result.message
        rebootRequired = [bool]$Result.rebootRequired
        version = [string]$Result.version
        stateStatus = $stateStatus
        stateLastError = $stateLastError
    })
}
$JobId = 'r3stub'
$msg = '原始失败'
$state = [pscustomobject]@{ status = 'running'; lastError = '' }
$result = [ordered]@{ ok = $true; message = ''; rebootRequired = $false; version = '1.0' }
$paramsRollbackOk = $false
$branchText = [IO.File]::ReadAllText($BranchPath, [Text.Encoding]::UTF8)
$sb = [scriptblock]::Create($branchText)
& $sb
Add-R3Event 'returned' $null
exit 0
'@
        [IO.File]::WriteAllText($harnessPath, ($harnessText -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($true)))
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        function Invoke-R3N1Stub([string]$mode) {
            $eventsPath = Join-Path $tempRoot ('r3-n1-' + $mode + '.jsonl')
            if (Test-Path -LiteralPath $eventsPath) { Remove-Item -LiteralPath $eventsPath -Force }
            $out = @(& $psExe -NoProfile -ExecutionPolicy Bypass -File $harnessPath -BranchPath $branchPath -Mode $mode -EventsPath $eventsPath 2>&1)
            $code = $LASTEXITCODE
            $events = @()
            if (Test-Path -LiteralPath $eventsPath) {
                $events = @([IO.File]::ReadAllLines($eventsPath, [Text.Encoding]::UTF8) | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
            }
            return [pscustomobject]@{ Code = $code; Output = ($out -join "`n"); Events = $events }
        }
        $expectedSuccess = '旧驱动已就绪（本次未替换或已成功还原），但旧参数还原失败；已重新写入安全禁用参数（服务不会自动启动），需手动检查或清理后重新安装。'
        $expectedFailure = '旧驱动已就绪（本次未替换或已成功还原），但旧参数还原失败，且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载；请立即手动将服务启动类型设为禁用并关闭自动挂载，或重启后检查、清理并卸载。'
        $okRun = Invoke-R3N1Stub 'safe-ok'
        Assert-True ($okRun.Code -eq 1) "safe-ok stub exit=$($okRun.Code) output=$($okRun.Output)"
        $evNames = @($okRun.Events | ForEach-Object { $_.ev })
        $iSafe = [Array]::IndexOf($evNames, 'safe-write')
        $iRead = [Array]::IndexOf($evNames, 'params-read')
        $iState = [Array]::IndexOf($evNames, 'set-state')
        $iJob = [Array]::IndexOf($evNames, 'job-result')
        Assert-True ($iSafe -ge 0 -and $iRead -gt $iSafe -and $iState -gt $iRead -and $iJob -gt $iState) "safe-ok stub order unexpected: $($evNames -join ',')"
        $stateEv = @($okRun.Events | Where-Object { $_.ev -eq 'set-state' })[0]
        $jobEv = @($okRun.Events | Where-Object { $_.ev -eq 'job-result' })[0]
        Assert-True ($stateEv.status -eq 'failed') "safe-ok stub state=$($stateEv.status)"
        Assert-True ([string]$jobEv.message -eq ('原始失败。' + $expectedSuccess)) "safe-ok message=$($jobEv.message)"
        Assert-True ($stateEv.lastError -eq $jobEv.message -and $jobEv.stateLastError -eq $jobEv.message) 'safe-ok state.lastError and result.message must agree'
        Assert-True ($jobEv.ok -eq $false -and $jobEv.rebootRequired -eq $true -and $jobEv.version -eq '') 'safe-ok failure result flags wrong'
        foreach ($mode in @('write-throw', 'read-throw', 'bad-read')) {
            $badRun = Invoke-R3N1Stub $mode
            Assert-True ($badRun.Code -eq 1) "$mode stub exit=$($badRun.Code) output=$($badRun.Output)"
            $names = @($badRun.Events | ForEach-Object { $_.ev })
            $iSafe = [Array]::IndexOf($names, 'safe-write')
            $iState = [Array]::IndexOf($names, 'set-state')
            $iJob = [Array]::IndexOf($names, 'job-result')
            Assert-True ($iSafe -ge 0 -and $iState -gt $iSafe -and $iJob -gt $iState) "$mode stub order unexpected: $($names -join ',')"
            if ($mode -eq 'bad-read') {
                $iRead = [Array]::IndexOf($names, 'params-read')
                Assert-True ($iRead -gt $iSafe -and $iRead -lt $iState) "$mode readback order unexpected: $($names -join ',')"
            }
            $st = @($badRun.Events | Where-Object { $_.ev -eq 'set-state' })[0]
            $jb = @($badRun.Events | Where-Object { $_.ev -eq 'job-result' })[0]
            Assert-True ($st.status -eq 'failed') "$mode state status=$($st.status)"
            Assert-True ([string]$jb.message -eq ('原始失败。' + $expectedFailure)) "$mode message=$($jb.message)"
            Assert-True ($st.lastError -eq $jb.message -and $jb.stateLastError -eq $jb.message) "$mode state.lastError and result.message must agree"
            Assert-True ([string]$jb.message -notmatch '已重新写入安全禁用参数|保持安全|安全禁用参数仍然有效') "$mode message must not claim safe params: $($jb.message)"
            Assert-True ($jb.ok -eq $false -and $jb.rebootRequired -eq $true -and $jb.version -eq '') "$mode failure result flags wrong"
        }
    }

    Check 'update-driver.ps1 driver rollback failure honestly reports safe parameter rewrite outcome (contract)' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $catchAst = $tries[0].CatchClauses[0].Body
        $driverGuard = @($catchAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$driverTouched\s+-and\s+-not\s+\$driverRollbackOk' })
        Assert-True ($driverGuard.Count -eq 1) "driver rollback failure guard count=$($driverGuard.Count)"
        $dg = $driverGuard[0]
        $dgText = $dg.Extent.Text
        $cmds = @($dg.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $safeWrites = @($cmds | Where-Object { $_.GetCommandName() -eq 'Write-BcSafeParameters' })
        $reads = @($cmds | Where-Object { $_.GetCommandName() -eq 'Get-BcParameters' })
        Assert-True ($safeWrites.Count -ge 1 -and $reads.Count -ge 1) 'driver rollback failure must rewrite and read back safe parameters'
        Assert-True ($safeWrites[0].Extent.StartOffset -lt $reads[0].Extent.StartOffset) 'driver rollback safe rewrite must precede readback'
        Assert-True ($dgText -match '\[int\]\$safeReadback\.Disabled\s*-eq\s*1') 'driver rollback failure missing Disabled==1 readback check'
        Assert-True ($dgText -match '\[int\]\$safeReadback\.AutoAttach\s*-eq\s*0') 'driver rollback failure missing AutoAttach==0 readback check'
        $guidanceAssigns = @($dg.FindAll({ param($n) ($n -is [System.Management.Automation.Language.AssignmentStatementAst]) -and ($n.Left.Extent.Text.Trim() -eq '$driverFailGuidance') }, $true))
        Assert-True ($guidanceAssigns.Count -eq 2) "driver rollback failure guidance assignments=$($guidanceAssigns.Count) (expected confirmed-safe and unconfirmed)"
        Assert-True ($reads[0].Extent.StartOffset -lt $guidanceAssigns[0].Extent.StartOffset) 'driver rollback guidance must follow safe parameter readback'
        Assert-True ($dgText.Contains('已重新写入并确认安全禁用参数（服务不会自动启动）')) 'confirmed-safe guidance missing'
        Assert-True ($dgText.Contains('且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载')) 'unconfirmed-safe guidance must disclose auto-attach may remain enabled'
        Assert-True ($dgText.Contains('手动将服务启动类型设为禁用并关闭自动挂载')) 'unconfirmed-safe guidance missing manual disable steps'
    }

    Check 'update-driver.ps1 schedules delayed backup deletion only after successful job result write (contract)' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $bodyStmts = @($tries[0].Body.Statements)
        Assert-True ($bodyStmts.Count -ge 3) "main try body statement count=$($bodyStmts.Count)"
        $last = $bodyStmts[$bodyStmts.Count - 1]
        Assert-True ($last -is [System.Management.Automation.Language.ExitStatementAst]) 'main try must end with exit statement'
        Assert-True ($last.Extent.Text.Trim() -eq 'exit 0') "last statement=$($last.Extent.Text.Trim())"
        $prev = $bodyStmts[$bodyStmts.Count - 2]
        Assert-True ($prev.Extent.Text -match 'MoveFileExDelayedW') 'delayed backup deletion block must be immediately before exit 0'
        Assert-True ($prev.Extent.Text -match '\$hadOldDriver\s+-and\s+\$backupPath') 'delayed deletion must remain gated on old-driver backup'
        $beforePrev = $bodyStmts[$bodyStmts.Count - 3]
        Assert-True ($beforePrev -is [System.Management.Automation.Language.PipelineAst]) 'statement before delayed deletion must be Write-BcJobResult pipeline'
        Assert-True ($beforePrev.Extent.Text.TrimStart().StartsWith('Write-BcJobResult')) "statement before delayed deletion=$($beforePrev.Extent.Text.TrimStart())"
        Assert-True ($beforePrev.Extent.Text -match '-JobId\s+\$JobId\s+-Result\s+\(\[pscustomobject\]\$result\)') 'successful Write-BcJobResult call shape changed'
        Assert-True ($beforePrev.Extent.EndOffset -lt $prev.Extent.StartOffset) 'delayed deletion must follow Write-BcJobResult'
        Assert-True ($prev.Extent.EndOffset -lt $last.Extent.StartOffset) 'exit 0 must follow delayed deletion block'
        $delayed = [regex]::Match($src, 'MoveFileExDelayedW\(\s*\$backupPath\s*,\s*\[IntPtr\]::Zero\s*,\s*4\s*\)')
        Assert-True ($delayed.Success) 'MoveFileExDelayedW($backupPath,[IntPtr]::Zero,4) missing'
        Assert-True ($beforePrev.Extent.EndOffset -le $delayed.Index -and $delayed.Index -lt $last.Extent.StartOffset) 'delayed delete call must be after job result statement and before exit 0'
        $innerTries = @($prev.FindAll({ param($n) $n -is [System.Management.Automation.Language.TryStatementAst] }, $true))
        Assert-True ($innerTries.Count -eq 1) "delayed deletion try count=$($innerTries.Count)"
        Assert-True ($innerTries[0].CatchClauses.Count -ge 1) 'delayed deletion must catch and log failures'
        $throws = @($prev.FindAll({ param($n) $n -is [System.Management.Automation.Language.ThrowStatementAst] }, $true))
        Assert-True ($throws.Count -eq 0) 'delayed deletion block must not throw or fail the update'
        Assert-True ($innerTries[0].CatchClauses[0].Body.Extent.Text -match 'Write-BcLog') 'delayed deletion catch must only log'
        Assert-True ($prev.Extent.Text -notmatch 'Write-BcJobResult') 'delayed deletion block must not write job result again'
    }

    Check 'update-driver.ps1 delayed backup deletion isolated behavior stub runs only after job result returns' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $bodyStmts = @($tries[0].Body.Statements)
        Assert-True ($bodyStmts.Count -ge 3) "main try body statement count=$($bodyStmts.Count)"
        $last = $bodyStmts[$bodyStmts.Count - 1]
        $tailStart = $bodyStmts[$bodyStmts.Count - 3].Extent.StartOffset
        $tailEnd = $last.Extent.EndOffset
        $tailText = $src.Substring($tailStart, $tailEnd - $tailStart)
        $tailPath = Join-Path $tempRoot 'r3-n2-tail.ps1'
        $harnessPath = Join-Path $tempRoot 'r3-n2-harness.ps1'
        [IO.File]::WriteAllText($tailPath, $tailText, (New-Object System.Text.UTF8Encoding($true)))
        $harnessText = @'
param([string]$TailPath, [string]$Mode, [string]$EventsPath)
$ErrorActionPreference = 'Stop'
$script:R3Events = $EventsPath
$script:R3Mode = $Mode
Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.Text;
public static class BCProductNative {
    public static string EventPath;
    public static bool MoveFileExDelayedW(string path, IntPtr dest, int flags) {
        File.AppendAllText(EventPath, "{\"ev\":\"delayed\"}\n", new UTF8Encoding(false));
        return true;
    }
}
"@
[BCProductNative]::EventPath = $EventsPath
function Add-R3Event([string]$Name, [string]$Detail) {
    $o = [ordered]@{ ev = $Name }
    if ($Detail) { $o['detail'] = $Detail }
    $line = (([pscustomobject]$o) | ConvertTo-Json -Compress -Depth 6) + "`n"
    [IO.File]::AppendAllText($script:R3Events, $line, (New-Object System.Text.UTF8Encoding($false)))
}
function Write-BcLog { param([string]$Message) }
function Write-BcJobResult {
    param($JobId, $Result)
    Add-R3Event 'job-result' ([string]$Result.message)
    if ($script:R3Mode -eq 'result-throw') { throw 'stub job result failure' }
}
$JobId = 'r3stub'
$driverVersion = 'v3-label'
$hadOldDriver = $true
$backupPath = 'C:\stub\blockcache.sys.old-r3'
$result = [ordered]@{ ok = $true; message = 'stub ok'; rebootRequired = $true; version = '1.0' }
$tailText = [IO.File]::ReadAllText($TailPath, [Text.Encoding]::UTF8)
$sb = [scriptblock]::Create($tailText)
try {
    & $sb
    Add-R3Event 'returned' ''
} catch {
    Add-R3Event 'exception' ([string]$_.Exception.Message)
}
exit 0
'@
        [IO.File]::WriteAllText($harnessPath, ($harnessText -replace "`r`n", "`n"), (New-Object System.Text.UTF8Encoding($true)))
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        function Invoke-R3N2Stub([string]$mode) {
            $eventsPath = Join-Path $tempRoot ('r3-n2-' + $mode + '.jsonl')
            if (Test-Path -LiteralPath $eventsPath) { Remove-Item -LiteralPath $eventsPath -Force }
            $out = @(& $psExe -NoProfile -ExecutionPolicy Bypass -File $harnessPath -TailPath $tailPath -Mode $mode -EventsPath $eventsPath 2>&1)
            $code = $LASTEXITCODE
            $events = @()
            if (Test-Path -LiteralPath $eventsPath) {
                $events = @([IO.File]::ReadAllLines($eventsPath, [Text.Encoding]::UTF8) | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
            }
            return [pscustomobject]@{ Code = $code; Output = ($out -join "`n"); Events = $events }
        }
        $okRun = Invoke-R3N2Stub 'normal'
        Assert-True ($okRun.Code -eq 0) "normal stub exit=$($okRun.Code) output=$($okRun.Output)"
        $names = @($okRun.Events | ForEach-Object { $_.ev })
        Assert-True ($names.Count -eq 2 -and $names[0] -eq 'job-result' -and $names[1] -eq 'delayed') "normal stub order=$($names -join ',')"
        $badRun = Invoke-R3N2Stub 'result-throw'
        Assert-True ($badRun.Code -eq 0) "result-throw stub exit=$($badRun.Code) output=$($badRun.Output)"
        $badNames = @($badRun.Events | ForEach-Object { $_.ev })
        Assert-True ($badNames -contains 'job-result') 'result-throw stub did not reach Write-BcJobResult'
        Assert-True ($badNames -contains 'exception') 'result-throw stub did not observe thrown job result failure'
        Assert-True ($badNames -notcontains 'delayed') "result-throw must not schedule delayed deletion: $($badNames -join ',')"
    }

    Check 'install.ps1 repair offline preflight strictly rejects before MutationStarted with zero writes' {
        $p = Join-Path $root 'product\app\install.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
        $offlineMsg = '缓存盘当前处于离线状态；请先在“磁盘管理”中联机后重试修复，本次未改动配置。'
        Assert-True ($src.Contains($offlineMsg)) 'exact offline preflight rejection message missing'
        Assert-True ($src -notmatch '\$repairDiskOnline') 'legacy repairDiskOnline offline-skip variable must be removed'
        Assert-True ($src -notmatch 'repair preflight: cache disk is offline') 'legacy offline-skip log must be removed'
        Assert-True ($src -notmatch 'volume/file/space checks will run after it is brought online') 'legacy deferred-validation log must be removed'
        $mutation = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) | Where-Object { $_.Left.Extent.Text.Trim() -eq '$script:MutationStarted' -and $_.Right.Extent.Text.Trim() -eq '$true' })
        Assert-True ($mutation.Count -eq 1) "MutationStarted=true assignment count=$($mutation.Count)"
        $mOff = $mutation[0].Extent.StartOffset
        $offlineIfs = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$repairDiskInfo\.IsOffline' })
        Assert-True ($offlineIfs.Count -ge 1) 'repair offline preflight guard missing'
        $offlineIf = $offlineIfs[0]
        Assert-True ($offlineIf.Extent.EndOffset -lt $mOff) 'repair offline rejection must precede MutationStarted=true'
        Assert-True ($offlineIf.Extent.Text -notmatch '\$repairDiskOnline') 'offline guard must not depend on legacy skip flag'
        $offlineThrows = @($offlineIf.FindAll({ param($n) $n -is [System.Management.Automation.Language.ThrowStatementAst] }, $true))
        Assert-True ($offlineThrows.Count -eq 1) "repair offline guard throw count=$($offlineThrows.Count)"
        Assert-True ($offlineThrows[0].Extent.Text.Contains($offlineMsg)) 'offline throw must use exact zero-write message'
        Assert-True ($offlineIf.Extent.Text -notmatch 'Write-BcLog|Get-Volume|Get-BcDiskVolumeLetter|Set-Disk|Ensure-BcCacheDiskOnline|Write-BcSafeParameters|Set-BcState') 'offline guard must only throw without logging or system calls'
        $repairVol = [regex]::Match($src, '\$repairVol\s*=\s*Get-Volume\s+-DriveLetter\s+\$repairCacheLetter')
        Assert-True ($repairVol.Success -and $repairVol.Index -lt $mOff) 'repair online volume check must remain in read-only preflight before MutationStarted'
        $repairFile = [regex]::Match($src, '\$repairExistingPath\s*=\s*\(\x27\{0\}:\\blockcache\.bin\x27\s+-f\s+\$repairCacheLetter\)')
        Assert-True ($repairFile.Success -and $repairFile.Index -lt $mOff) 'repair online file-length check must remain before MutationStarted'
        $repairSpace = [regex]::Match($src, '\$expectedRepairBytes\s+-gt\s+\[int64\]\$repairVol\.SizeRemaining')
        Assert-True ($repairSpace.Success -and $repairSpace.Index -lt $mOff) 'repair online space check must remain before MutationStarted'
        $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $ensureCalls = @($cmds | Where-Object { $_.GetCommandName() -eq 'Ensure-BcCacheDiskOnline' })
        Assert-True ($ensureCalls.Count -ge 1) 'runtime Ensure-BcCacheDiskOnline defense missing'
        foreach ($call in $ensureCalls) {
            Assert-True ($call.Extent.StartOffset -gt $mOff) 'Ensure-BcCacheDiskOnline may only remain in runtime phase after MutationStarted'
        }
    }

    # ---- T6 resize capacity: pure decisions, journal, syntax and source contracts ----
    $t6ResizeLibPath = Join-Path $lib 'resize.ps1'
    $t6ResizeScriptPath = Join-Path (Split-Path -Parent $lib) 'resize.ps1'
    if (Test-Path -LiteralPath $t6ResizeLibPath) { . $t6ResizeLibPath }
    Check 'T6 resize library exists and exports pure functions' {
        Assert-True (Test-Path -LiteralPath $t6ResizeLibPath) "missing $t6ResizeLibPath"
        foreach ($fn in @('Test-BcResizeAllowed','Get-BcResizeSpaceBytes','Get-BcResizeRollbackLayout','Write-BcResizeJournal','Read-BcResizeJournal','Remove-BcResizeJournal','Test-BcResizeJournalInterrupted')) {
            $cmd = Get-Command $fn -CommandType Function -ErrorAction SilentlyContinue
            Assert-True ($null -ne $cmd) "missing exported function $fn"
        }
    }

    Check 'T6 Test-BcResizeAllowed permits only safe running and stopped states' {
        Assert-True ((Test-BcResizeAllowed -Status 'running' -L2Ready $true) -eq $true) 'running + Ready must be allowed'
        Assert-True ((Test-BcResizeAllowed -Status 'stopped' -L2Ready $false) -eq $true) 'stopped + no L2 must be allowed'
        Assert-True ((Test-BcResizeAllowed -Status 'running' -L2Ready $false) -eq $false) 'running without Ready L2 must be blocked'
        Assert-True ((Test-BcResizeAllowed -Status 'stopped' -L2Ready $true) -eq $false) 'stopped with a live L2 must be blocked'
        foreach ($bad in @('stopped_pending_reboot','pending_reboot','initializing','failed','installing','')) {
            Assert-True ((Test-BcResizeAllowed -Status $bad -L2Ready $false) -eq $false) "status '$bad' must be blocked"
        }
        Assert-True ((Test-BcResizeAllowed -Status 'RUNNING' -L2Ready $true) -eq $true) 'status comparison should be case-insensitive'
    }

    Check 'T6 Get-BcResizeSpaceBytes budgets real remaining plus old file minus 16 MiB' {
        $b = Get-BcResizeSpaceBytes -AvailableBytes ([int64]10GB) -OldFileBytes ([int64]32GB)
        $expected = ([int64]10GB + [int64]32GB - [int64]16MB)
        Assert-True ($b -is [int64]) "budget type must be int64, got $($b.GetType().FullName)"
        Assert-True ($b -eq $expected) "budget=$b expected=$expected"
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]8MB) -OldFileBytes ([int64]0)) -eq [int64]0) 'below reserve must clamp to 0'
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]0) -OldFileBytes ([int64]1000000)) -eq [int64]0) 'small old file must clamp to 0'
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]16MB) -OldFileBytes ([int64]0)) -eq [int64]0) 'exact reserve must yield 0'
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]16MB) -OldFileBytes ([int64]4096)) -eq [int64]4096) 'reclaimed bytes above reserve must remain'
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]100) -OldFileBytes ([int64]50) -ReserveBytes ([int64]0)) -eq [int64]150) 'zero reserve must sum remaining and old file'
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]100) -OldFileBytes ([int64]50) -ReserveBytes ([int64]200)) -eq [int64]0) 'large reserve must clamp to 0'
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]100) -OldFileBytes ([int64]-5)) -eq [int64]0) 'negative old bytes must not inflate budget'
        Assert-True ((Get-BcResizeSpaceBytes -AvailableBytes ([int64]-100) -OldFileBytes ([int64]50) -ReserveBytes ([int64]0)) -eq [int64]50) 'negative available must be treated as zero'
    }

    Check 'T6 Get-BcResizeRollbackLayout derives v3 old layout and rejects invalid old state' {
        $l = Get-BcResizeRollbackLayout -OldState ([pscustomobject]@{ status = 'running'; cacheDataBytes = [int64](32GB) })
        Assert-True ($null -ne $l) 'rollback layout null'
        Assert-True (-not ($l -is [array])) 'rollback layout must be a single object'
        $exp = Get-BcLayoutForDataBytes -DataBytes ([int64](32GB))
        foreach ($name in @('Blocks','DataBytes','IndexBytes','IndexAligned','DataOffset','FileBytes','CapacityBytes','IndexMemoryBytes','PeakMemoryBytes')) {
            Assert-True ([int64]$l.$name -eq [int64]$exp.$name) "rollback $name=$($l.$name) expected $($exp.$name)"
        }
        $oddBytes = [int64]([int64](32GB) + [int64](4096 * 3) + [int64]777)
        $l2 = Get-BcResizeRollbackLayout -OldState ([pscustomobject]@{ cacheDataBytes = $oddBytes })
        $oddBlocks = [int64]8388611
        Assert-True ([int64]$l2.Blocks -eq $oddBlocks) "floored blocks=$($l2.Blocks) expected $oddBlocks"
        Assert-True ([int64]$l2.DataBytes -eq ($oddBlocks * 4096)) "floored data=$($l2.DataBytes)"
        Assert-True ([int64]$l2.FileBytes -eq ([int64]$l2.DataOffset + [int64]$l2.DataBytes)) 'file bytes must equal data offset + data'
        $badCases = @(
            @{ Label = 'null state'; State = $null; Pattern = '状态' },
            @{ Label = 'missing field'; State = ([pscustomobject]@{ status = 'running' }); Pattern = 'cacheDataBytes' },
            @{ Label = 'null field'; State = ([pscustomobject]@{ cacheDataBytes = $null }); Pattern = 'cacheDataBytes' },
            @{ Label = 'non numeric'; State = ([pscustomobject]@{ cacheDataBytes = 'abc' }); Pattern = 'cacheDataBytes' },
            @{ Label = 'zero'; State = ([pscustomobject]@{ cacheDataBytes = [int64]0 }); Pattern = '缓存容量' },
            @{ Label = 'below minimum'; State = ([pscustomobject]@{ cacheDataBytes = [int64]4096 }); Pattern = '缓存容量' }
        )
        foreach ($c in $badCases) {
            $threw = $false
            $msg = ''
            try { $null = Get-BcResizeRollbackLayout -OldState $c.State } catch { $threw = $true; $msg = [string]$_.Exception.Message }
            Assert-True $threw "$($c.Label): expected throw"
            Assert-True ($msg -match '[\u4e00-\u9fff]') "$($c.Label): error must be Chinese, got '$msg'"
            Assert-True ($msg -match $c.Pattern) "$($c.Label): error '$msg' must mention $($c.Pattern)"
        }
    }

    Check 'T6 resize journal round-trips deep-copied state with explicit and generated jobId' {
        $journalPath = Join-Path (Get-BcRoot) 'resize-journal.json'
        Assert-True (-not (Test-Path -LiteralPath $journalPath)) 'journal must not exist before journal test'
        try {
            $old = [pscustomobject][ordered]@{
                status = 'running'; cacheDataBytes = [int64](32GB); cacheLayoutVersion = 2
                nested = [pscustomobject]@{ a = 1; b = @('x','y') }
                stepsCompleted = @('preflight','open-l2')
            }
            $layout = Get-BcLayoutForDataBytes -DataBytes ([int64](32GB))
            $expectedBlocks = [int64]$layout.Blocks
            Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'created' -JobId 'job-rt-explicit'
            Assert-True (Test-Path -LiteralPath $journalPath) 'journal file must be created at BlockCache root'
            $j = Read-BcResizeJournal
            Assert-True ($null -ne $j) 'journal unreadable'
            Assert-True ([int]$j.version -eq 1) "journal version=$($j.version)"
            Assert-True ([string]$j.jobId -eq 'job-rt-explicit') "journal jobId=$($j.jobId)"
            Assert-True ([string]$j.phase -eq 'created') "journal phase=$($j.phase)"
            Assert-True ([int64]$j.targetCacheBytes -eq [int64]$layout.DataBytes) 'targetCacheBytes mismatch'
            Assert-True ([int64]$j.targetFileBytes -eq [int64]$layout.FileBytes) 'targetFileBytes mismatch'
            Assert-True ($null -ne $j.oldState) 'oldState missing'
            Assert-True ([string]$j.oldState.status -eq 'running') 'oldState.status mismatch'
            Assert-True ([int64]$j.oldState.cacheDataBytes -eq [int64](32GB)) 'oldState.cacheDataBytes mismatch'
            Assert-True ([int]$j.oldState.nested.a -eq 1) 'nested oldState not preserved'
            Assert-True (@($j.oldState.stepsCompleted).Count -eq 2) 'oldState array not preserved'
            Assert-True ([int64]$j.targetLayout.Blocks -eq $expectedBlocks) 'targetLayout.Blocks mismatch'
            Assert-True ([int64]$j.targetLayout.FileBytes -eq [int64]$layout.FileBytes) 'targetLayout.FileBytes mismatch'
            Assert-True ([int64]$j.targetLayout.DataBytes -eq [int64]$layout.DataBytes) 'targetLayout.DataBytes mismatch'
            Assert-True (-not [string]::IsNullOrWhiteSpace([string]$j.createdAt)) 'createdAt missing'
            # Mutating caller objects must not alter the stored snapshot or later reads.
            $old.cacheDataBytes = [int64]1
            $old.nested.a = 99
            $old.stepsCompleted += 'mutated'
            $layout.Blocks = [int64]1
            $j2 = Read-BcResizeJournal
            Assert-True ([int64]$j2.oldState.cacheDataBytes -eq [int64](32GB)) 'oldState must be deep-copied at write time'
            Assert-True ([int]$j2.oldState.nested.a -eq 1) 'nested oldState must be deep-copied'
            Assert-True (@($j2.oldState.stepsCompleted).Count -eq 2) 'oldState array must be deep-copied'
            Assert-True ([int64]$j2.targetLayout.Blocks -eq $expectedBlocks) 'targetLayout must be deep-copied at write time'
            Remove-BcResizeJournal
            Assert-True (-not (Test-Path -LiteralPath $journalPath)) 'journal not removed'
            Assert-True ($null -eq (Read-BcResizeJournal)) 'Read after Remove must return null'
            Remove-BcResizeJournal
            # Optional jobId parameter must preserve backwards-compatible 3-argument calls by generating an id.
            $old2 = [pscustomobject]@{ status = 'stopped'; cacheDataBytes = [int64](1GB) }
            $layout2 = Get-BcLayoutForDataBytes -DataBytes ([int64](1GB))
            Write-BcResizeJournal -OldState $old2 -TargetLayout $layout2 -Phase 'closing'
            $j3 = Read-BcResizeJournal
            Assert-True ($null -ne $j3) '3-arg journal unreadable'
            Assert-True (-not [string]::IsNullOrWhiteSpace([string]$j3.jobId)) 'generated journal jobId empty'
            Assert-True ([string]$j3.jobId -match '^[0-9a-f]{32}$') "generated journal jobId must be a bare guid (got $($j3.jobId))"
            Assert-True ([string]$j3.jobId -notmatch '^job-') 'generated journal jobId must not carry the job- prefix'
            $generatedId = [string]$j3.jobId
            Assert-True ((Get-BcJobResultPath $generatedId) -match '\\jobs\\job-[0-9a-f]{32}\.json$') 'generated jobId result path adds job- prefix exactly once'
            Assert-True ((Get-BcJobLogPath $generatedId) -match '\\jobs\\job-[0-9a-f]{32}\.log$') 'generated jobId log path adds job- prefix exactly once'
            Assert-True ([string]$j3.phase -eq 'closing') '3-arg phase mismatch'
            Remove-BcResizeJournal
            Assert-True (-not (Test-Path -LiteralPath $journalPath)) 'journal not removed after 3-arg call'
        } finally {
            if (Test-Path -LiteralPath $journalPath) { Remove-Item -LiteralPath $journalPath -Force -ErrorAction SilentlyContinue }
        }
    }

    Check 'T6 Test-BcResizeJournalInterrupted follows journal.jobId job state only' {
        $journalPath = Join-Path (Get-BcRoot) 'resize-journal.json'
        $statePath = Get-BcStatePath
        $hadState = Test-Path -LiteralPath $statePath
        $oldStateBytes = if ($hadState) { [IO.File]::ReadAllBytes($statePath) } else { $null }
        $jobIds = @('job-t6-stateonly','job-t6-live','job-t6-other','job-t6-log-live')
        try {
            $layout = Get-BcLayoutForDataBytes -DataBytes ([int64](1GB))
            $old = [pscustomobject]@{ status = 'running'; cacheDataBytes = [int64](1GB) }
            if (Test-Path -LiteralPath $journalPath) { Remove-Item -LiteralPath $journalPath -Force }
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $false) 'no journal => not interrupted'
            # state.jobId points to a live running job, but the journal job file is missing.
            Write-BcJsonAtomic -Path (Get-BcJobResultPath 'job-t6-stateonly') -Object ([pscustomobject]@{ jobId = 'job-t6-stateonly'; type = 'resize'; status = 'running' }) -Depth 6
            Write-BcJsonAtomic -Path $statePath -Object ([pscustomobject]@{ status = 'running'; jobId = 'job-t6-stateonly'; cacheDataBytes = [int64](1GB) }) -Depth 6
            Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'opening' -JobId 'job-t6-missing-journal-owner'
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'missing journal job file must be interrupted, ignoring state.jobId'
            # Running and pending resize jobs are still live => not interrupted.
            foreach ($st in @('running','pending')) {
                Write-BcJsonAtomic -Path (Get-BcJobResultPath 'job-t6-live') -Object ([pscustomobject]@{ jobId = 'job-t6-live'; type = 'resize'; status = $st }) -Depth 6
                Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'opening' -JobId 'job-t6-live'
                Assert-True ((Test-BcResizeJournalInterrupted) -eq $false) "status $st must be live (false)"
            }
            # Completed / failed status and finished result shape => interrupted.
            foreach ($st in @('completed','failed')) {
                Write-BcJsonAtomic -Path (Get-BcJobResultPath 'job-t6-live') -Object ([pscustomobject]@{ jobId = 'job-t6-live'; type = 'resize'; status = $st }) -Depth 6
                Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'opening' -JobId 'job-t6-live'
                Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) "status $st must be interrupted (true)"
            }
            Write-BcJsonAtomic -Path (Get-BcJobResultPath 'job-t6-live') -Object ([pscustomobject]@{ jobId = 'job-t6-live'; type = 'resize'; ok = $true; message = 'done' }) -Depth 6
            Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'opening' -JobId 'job-t6-live'
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'finished job result without status must be interrupted'
            Write-BcJsonAtomic -Path (Get-BcJobResultPath 'job-t6-live') -Object ([pscustomobject]@{ jobId = 'job-t6-live'; type = 'resize'; ok = $false; message = 'failed' }) -Depth 6
            Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'opening' -JobId 'job-t6-live'
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'finished failed job result without status must be interrupted'
            # A live job of another type is not this resize owner.
            Write-BcJsonAtomic -Path (Get-BcJobResultPath 'job-t6-other') -Object ([pscustomobject]@{ jobId = 'job-t6-other'; type = 'install'; status = 'running' }) -Depth 6
            Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'opening' -JobId 'job-t6-other'
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'live non-resize job must not make resize journal live'
            # Real job protocol while no result file exists yet: a fresh resize job log means active.
            Write-BcResizeJournal -OldState $old -TargetLayout $layout -Phase 'opening' -JobId 'job-t6-log-live'
            $liveLog = Get-BcJobLogPath 'job-t6-log-live'
            $liveLogDir = Split-Path -Parent $liveLog
            if (-not (Test-Path -LiteralPath $liveLogDir)) { [void][IO.Directory]::CreateDirectory($liveLogDir) }
            [IO.File]::WriteAllText($liveLog, 'active job log', (New-Object Text.UTF8Encoding($false)))
            [IO.File]::SetLastWriteTimeUtc($liveLog, [DateTime]::UtcNow.AddSeconds(-1))
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $false) 'fresh job log without result must be treated as active (false)'
            # state.jobId is irrelevant even for the log path: only journal.jobId owns liveness.
            Assert-True ([string]$old.jobId -ne 'job-t6-log-live') 'state/job fixture must differ from journal owner'
            [IO.File]::SetLastWriteTimeUtc($liveLog, [DateTime]::UtcNow.AddSeconds(-21))
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'stale job log beyond 20 seconds must be interrupted (true)'
            Remove-Item -LiteralPath $liveLog -Force
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'missing result and missing log must be interrupted (true)'
            # Missing jobId / corrupt journal => conservative true (interrupted).
            [IO.File]::WriteAllText($journalPath, '{"version":1,"phase":"opening"}', (New-Object Text.UTF8Encoding($false)))
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'journal without jobId must be interrupted'
            [IO.File]::WriteAllText($journalPath, '{"version":1,"jobId":"","phase":"opening"}', (New-Object Text.UTF8Encoding($false)))
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'journal with empty jobId must be interrupted'
            [IO.File]::WriteAllText($journalPath, '{not-json', (New-Object Text.UTF8Encoding($false)))
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'corrupt journal must be interrupted'
            Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) 'corrupt journal must stay interrupted'
        } finally {
            if (Test-Path -LiteralPath $journalPath) { Remove-Item -LiteralPath $journalPath -Force -ErrorAction SilentlyContinue }
            foreach ($jid in $jobIds) {
                $jp = Get-BcJobResultPath $jid
                if (Test-Path -LiteralPath $jp) { Remove-Item -LiteralPath $jp -Force -ErrorAction SilentlyContinue }
                $lp = Get-BcJobLogPath $jid
                if (Test-Path -LiteralPath $lp) { Remove-Item -LiteralPath $lp -Force -ErrorAction SilentlyContinue }
            }
            if ($null -ne $oldStateBytes) { [IO.File]::WriteAllBytes($statePath, $oldStateBytes) }
            elseif (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue }
        }
    }

    $GiB = [int64](1GB)

    Check 'T6 resize scripts are BOM LF parser-clean with required parameters' {
        foreach ($p in @($t6ResizeLibPath, $t6ResizeScriptPath)) {
            Assert-True (Test-Path -LiteralPath $p) "missing $p"
            $bytes = [IO.File]::ReadAllBytes($p)
            Assert-True ($bytes.Length -gt 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "UTF-8 BOM missing: $p"
            $hasCr = $false
            foreach ($byte in $bytes) { if ($byte -eq 13) { $hasCr = $true; break } }
            Assert-True (-not $hasCr) "CR byte found (must be pure LF): $p"
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errors)
            Assert-True ($errors.Count -eq 0) ("PowerShell 5.1 parser errors in ${p}: " + (($errors | ForEach-Object { $_.Message }) -join '; '))
        }
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($t6ResizeScriptPath, [ref]$tokens, [ref]$errors)
        Assert-True ($errors.Count -eq 0) 'resize.ps1 parse errors'
        $paramMap = @{}
        foreach ($p in $ast.ParamBlock.Parameters) { $paramMap[$p.Name.VariablePath.UserPath] = $p }
        foreach ($name in @('CacheBytes','JobId','Recover')) {
            Assert-True $paramMap.ContainsKey($name) "resize.ps1 missing parameter $name"
        }
        Assert-True ($paramMap['CacheBytes'].StaticType.FullName -eq 'System.Int64') "CacheBytes type=$($paramMap['CacheBytes'].StaticType.FullName)"
        Assert-True ($paramMap['JobId'].StaticType.FullName -eq 'System.String') "JobId type=$($paramMap['JobId'].StaticType.FullName)"
        Assert-True ($paramMap['Recover'].StaticType.FullName -eq 'System.Management.Automation.SwitchParameter') "Recover type=$($paramMap['Recover'].StaticType.FullName)"
        Assert-True ($paramMap['CacheBytes'].DefaultValue.Extent.Text.Trim() -eq '0') 'CacheBytes default must be 0'
        Assert-True ($paramMap['JobId'].DefaultValue.Extent.Text.Trim() -match "^(''|`"`")$") 'JobId default must be empty string'
    }

    Check 'T6 resize source contract keeps preflight read-only and wires v3 APIs' {
        Assert-True (Test-Path -LiteralPath $t6ResizeLibPath) 'lib missing'
        Assert-True (Test-Path -LiteralPath $t6ResizeScriptPath) 'script missing'
        $scriptSrc = [IO.File]::ReadAllText($t6ResizeScriptPath)
        $libSrc = [IO.File]::ReadAllText($t6ResizeLibPath)
        foreach ($needle in @('resize-journal.json','CloseOnly','Get-BcResizeRollbackLayout','New-BcL2File')) {
            Assert-True ($scriptSrc.Contains($needle)) "resize.ps1 source must contain $needle"
        }
        foreach ($needle in @('Stop-BcL2ViaChild','Wait-BcL2Ready','Find-BcReadyL2Volume','Invoke-BcAttachVolume','Invoke-BcOpenL2','Get-BcLayoutForDataBytes','Test-BcCapacityRequest','Estimate-MaxCacheByMemory','Get-BcResizeSpaceBytes','Test-BcResizeAllowed','Test-BcResizeJournalInterrupted','Read-BcResizeJournal','Write-BcResizeJournal','Remove-BcResizeJournal','Set-BcState')) {
            Assert-True ($scriptSrc.Contains($needle)) "resize.ps1 must wire $needle"
        }
        foreach ($src in @($scriptSrc, $libSrc)) {
            Assert-True ($src -notmatch 'Get-BcLayoutForBytes') 'forbidden alias Get-BcLayoutForBytes used'
            Assert-True ($src -notmatch 'Get-BcLayoutForBytes\s+-Bytes') 'forbidden -Bytes creation shape used'
        }
        Assert-True ($scriptSrc -match "Test-BcResizeAllowed\s+-Status\s+\`$status\s+-L2Ready\s+\(\`$null\s+-ne\s+\`$ready\)") 'resize must gate on Test-BcResizeAllowed using Ready state'
        Assert-True ($scriptSrc -match 'Get-BcResizeSpaceBytes[^\r\n]*-AvailableBytes[^\r\n]*SizeRemaining') 'space budget must use real volume SizeRemaining'
        Assert-True ($scriptSrc -notmatch 'Get-BcResizeSpaceBytes[^\r\n]*-AvailableBytes[^\r\n]*\.Size\b') 'space budget must not use raw disk/volume Size'
        Assert-True ($scriptSrc -match 'Get-BcResizeSpaceBytes[^\r\n]*-ReserveBytes[^\r\n]*16MB') 'space budget must reserve 16 MiB'
        Assert-True ($scriptSrc -match 'Wait-BcL2Ready[^\r\n]*-Layout\s+\$targetLayout') 'new L2 Wait-BcL2Ready must validate target layout'
        Assert-True ($scriptSrc -match 'Wait-BcL2Ready[^\r\n]*-Layout\s+\$RollbackLayout') 'rollback Wait-BcL2Ready must validate rollback layout'
        $volumeFn = @($libSrc -split '(?m)^\s*function\s+')[0]
        $resizeFn = @($scriptSrc -split '(?m)^\s*function\s+')
        $volDef = $resizeFn | Where-Object { $_ -match '^Get-BcResizeVolumeContext\b' } | Select-Object -First 1
        Assert-True ($null -ne $volDef) 'Get-BcResizeVolumeContext helper missing'
        foreach ($needle in @('Get-Volume','Get-Disk','SizeRemaining')) { Assert-True ($volDef.Contains($needle)) "volume helper missing $needle" }
        foreach ($bad in @('New-BcL2File','Set-BcState','Stop-BcL2ViaChild','Remove-Item','Invoke-BcOpenL2','Write-BcResizeJournal')) {
            Assert-True (-not $volDef.Contains($bad)) "volume preflight helper must not call $bad"
        }
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($t6ResizeScriptPath, [ref]$tokens, [ref]$errors)
        $assignments = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true) | Where-Object { $_.Left.Extent.Text.Trim() -eq '$script:MutationStarted' -and $_.Right.Extent.Text.Trim() -eq '$true' })
        Assert-True ($assignments.Count -eq 1) "MutationStarted=true assignment count=$($assignments.Count)"
        $mOff = $assignments[0].Extent.StartOffset
        $mainTry = @($ast.EndBlock.Statements | Where-Object { $_ -is [System.Management.Automation.Language.TryStatementAst] -and $_.Extent.StartOffset -lt $mOff -and $_.Extent.EndOffset -gt $mOff }) | Select-Object -First 1
        Assert-True ($null -ne $mainTry) 'main try containing MutationStarted not found'
        $beforeCmds = @($mainTry.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.Extent.StartOffset -lt $mOff })
        $beforeNames = @($beforeCmds | ForEach-Object { $_.GetCommandName() })
        foreach ($c in @('Test-BcAdministrator','Enter-BcOperationLock','Get-BcState','Get-BcResizeRollbackLayout','Find-BcReadyL2Volume','Test-BcResizeAllowed','Get-BcResizeSpaceBytes','Get-BcLayoutForDataBytes','Estimate-MaxCacheByMemory','Test-BcCapacityRequest','Test-BcResizeJournalInterrupted','Read-BcResizeJournal')) {
            Assert-True ($beforeNames -contains $c) "preflight command $c must run before MutationStarted=true"
        }
        foreach ($bad in @('New-BcL2File','Set-BcState','Stop-BcL2ViaChild','Invoke-BcAttachVolume','Invoke-BcOpenL2','Write-BcResizeJournal','Remove-BcResizeJournal','Remove-Item')) {
            Assert-True (-not ($beforeNames -contains $bad)) "mutating command $bad must not run before MutationStarted=true"
        }
        foreach ($fn in @('Invoke-BcResizeRunningMode','Invoke-BcResizeStoppedMode','Invoke-BcResizeRecoverMode')) {
            Assert-True ($scriptSrc -match ('(?m)^\s*function\s+' + $fn + '\b')) "missing mode function $fn"
        }
        foreach ($call in @('Invoke-BcResizeRunningMode','Invoke-BcResizeStoppedMode','Invoke-BcResizeRecoverMode')) {
            $afterCmds = @($mainTry.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | Where-Object { $_.Extent.StartOffset -gt $mOff })
            $afterNames = @($afterCmds | ForEach-Object { $_.GetCommandName() })
            Assert-True ($afterNames -contains $call) "mode $call must run after MutationStarted=true"
        }
        $bodyA = @($scriptSrc -split '(?m)^\s*function\s+')
        $runDef = $bodyA | Where-Object { $_ -match '^Invoke-BcResizeRunningMode\b' } | Select-Object -First 1
        Assert-True ($runDef.Contains('Stop-BcL2ViaChild')) 'running mode must call Stop-BcL2ViaChild'
        Assert-True ($runDef.Contains('Invoke-BcAttachVolume')) 'running mode must call Invoke-BcAttachVolume'
        Assert-True ($runDef.Contains('Invoke-BcOpenL2')) 'running mode must call Invoke-BcOpenL2'
        Assert-True ($runDef.Contains('Wait-BcL2Ready')) 'running mode must call Wait-BcL2Ready'
        Assert-True ($runDef.Contains('New-BcL2File')) 'running mode must call New-BcL2File'
        Assert-True ($runDef.Contains('Set-BcState')) 'running mode must call Set-BcState'
        Assert-True ($libSrc.Contains('Get-BcJobResultPath')) 'journal interruption must read job result paths'
        Assert-True ($libSrc -match 'jobId') 'journal must carry jobId'
    }

    Check 'T6 R1 source contract pins cache volume budgets and required preflight guards' {
        $appSrc = [IO.File]::ReadAllText($t6ResizeScriptPath)
        $libSrc = [IO.File]::ReadAllText($t6ResizeLibPath)
        Assert-True ($appSrc.Contains('Test-BcCapacityRequest -DataBytes $CacheBytes -DiskBytes ([int64]$ctx.CacheVolume.Size) -TotalRamBytes $ramBytes')) 'capacity request must use cache volume total size'
        Assert-True ($appSrc.Contains('Get-BcResizeSpaceBytes -AvailableBytes ([int64]$ctx.CacheVolume.SizeRemaining)')) 'space budget must use cache volume remaining space'
        Assert-True ($appSrc -notmatch 'TargetVolume\s*\.\s*(Size|SizeRemaining)\b') 'target data volume must never drive cache capacity/space budgets'
        Assert-True ($appSrc -notmatch '\$requestedLayout') 'unused requestedLayout variable must be removed'
        foreach ($needle in @('Get-BcDrivePhysicalDisk','Test-BcServiceExists','Test-BcFilterRegistered',"FileSystem -ne 'NTFS'")) {
            Assert-True ($appSrc.Contains($needle)) "resize.ps1 preflight must wire $needle"
        }
        Assert-True ($appSrc -notmatch '旧配置状态未改动') 'rollback messages must not falsely claim old state was untouched'
        Assert-True ($libSrc -notmatch "'job-'\s*\+\s*\[guid\]") 'library default jobId must not add job- prefix'
        Assert-True ($libSrc.Contains('Get-BcJobLogPath')) 'journal liveness must inspect the job log path'
        Assert-True ($libSrc.Contains('LastWriteTime') -and $libSrc.Contains('20')) 'journal liveness must use the 20-second log freshness window'
    }



    # ---- T6 resize isolated behavior harness (temp app/lib, fake cache file, real resize.ps1) ----
    function Get-T6ResizeHarness {
        $appDir = Join-Path $tempRoot 't6-app'
        $libDir = Join-Path $appDir 'lib'
        [void][IO.Directory]::CreateDirectory($libDir)
        Copy-Item -LiteralPath (Join-Path $root 'product\app\resize.ps1') -Destination (Join-Path $appDir 'resize.ps1') -Force
        foreach ($f in @('resize.ps1','disks.ps1')) {
            Copy-Item -LiteralPath (Join-Path $lib $f) -Destination (Join-Path $libDir $f) -Force
        }
        $common = @'
$ErrorActionPreference = 'Stop'
$script:T6EventsPath = [string]$env:BC_T6_EVENTS
function Add-T6Event {
    param([string]$Name, $Data)
    if (-not $script:T6EventsPath) { return }
    $record = [ordered]@{ event = $Name; data = $Data }
    $line = ($record | ConvertTo-Json -Depth 8 -Compress)
    [IO.File]::AppendAllText($script:T6EventsPath, $line + "`n", (New-Object Text.UTF8Encoding($false)))
}
function Get-BcRoot { return (Join-Path $env:ProgramData 'BlockCache') }
function Get-BcJobsDir { return (Join-Path (Get-BcRoot) 'jobs') }
function Get-BcStatePath { return (Join-Path (Get-BcRoot) 'state.json') }
function Get-BcJobResultPath { param([string]$JobId) return (Join-Path (Get-BcJobsDir) ('job-' + $JobId + '.json')) }
function Get-BcJobLogPath { param([string]$JobId) return (Join-Path (Get-BcJobsDir) ('job-' + $JobId + '.log')) }
function Initialize-BcDirectories {
    foreach ($d in @((Get-BcRoot), (Get-BcJobsDir), (Join-Path (Get-BcRoot) 'logs'))) {
        if (-not [IO.Directory]::Exists($d)) { [void][IO.Directory]::CreateDirectory($d) }
    }
}
function Start-BcLog {
    param([string]$Name = 'product', [string]$JobId = '')
    Initialize-BcDirectories
    Add-T6Event 'log-start' ([ordered]@{ name = $Name; jobId = $JobId })
    $logPath = Get-BcJobLogPath $JobId
    if ($JobId -and -not [IO.File]::Exists($logPath)) { [IO.File]::WriteAllText($logPath, "stub log start`n", (New-Object Text.UTF8Encoding($false))) }
    $script:T6CurrentLogPath = $logPath
    return $logPath
}
function Write-BcLog {
    param([string]$Message)
    Add-T6Event 'log' ([ordered]@{ message = [string]$Message })
    if ($script:T6CurrentLogPath) {
        try { [IO.File]::AppendAllText($script:T6CurrentLogPath, ([string]$Message + "`n"), (New-Object Text.UTF8Encoding($false))) } catch { }
    }
}
function Write-BcStep {
    param([string]$Message)
    Write-BcLog $Message
}
function Write-BcJsonAtomic {
    param([string]$Path, $Object, [int]$Depth = 12)
    if ($Path -match 'resize-journal\.json$') { Add-T6Event 'journal-write' $null }
    $dir = Split-Path -Parent $Path
    if ($dir -and -not [IO.Directory]::Exists($dir)) { [void][IO.Directory]::CreateDirectory($dir) }
    $json = $Object | ConvertTo-Json -Depth $Depth
    [IO.File]::WriteAllText($Path, $json, (New-Object Text.UTF8Encoding($false)))
}
function Read-BcJsonFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}
function Get-BcState { return (Read-BcJsonFile -Path (Get-BcStatePath)) }
function Set-BcState {
    param($State)
    $script:T6SetStateCount = [int]$script:T6SetStateCount + 1
    Add-T6Event 'set-state' ([ordered]@{
        attempt = [int]$script:T6SetStateCount
        status = [string]$State.status
        cacheDataBytes = [int64]$State.cacheDataBytes
        cacheFileBytes = [int64]$State.cacheFileBytes
        cacheBlocks = [int64]$State.cacheBlocks
        cacheLayoutVersion = [int]$State.cacheLayoutVersion
        cacheIndexBytes = [int64]$State.cacheIndexBytes
        cacheDataOffset = [int64]$State.cacheDataOffset
        jobId = [string]$State.jobId
        lastError = [string]$State.lastError
    })
    $failState = ($env:BC_T6_FAIL_SET_STATE -eq '1')
    if ($env:BC_T6_FAIL_SET_STATE_INDEX) {
        $failStateIndexes = @(([string]$env:BC_T6_FAIL_SET_STATE_INDEX).Split(','))
        if ($failStateIndexes -contains [string]$script:T6SetStateCount) { $failState = $true }
    }
    if ($failState) { throw ('stub set-state failure at attempt ' + $script:T6SetStateCount) }
    Write-BcJsonAtomic -Path (Get-BcStatePath) -Object $State -Depth 12
}
function Write-BcJobResult {
    param([string]$JobId, $Result)
    $obj = [ordered]@{}
    foreach ($p in $Result.PSObject.Properties) { $obj[$p.Name] = $p.Value }
    $obj['jobId'] = $JobId
    $obj['finishedAt'] = (Get-Date).ToUniversalTime().ToString('o')
    Write-BcJsonAtomic -Path (Get-BcJobResultPath $JobId) -Object ([pscustomobject]$obj) -Depth 12
}
function Enter-BcOperationLock { Add-T6Event 'lock-enter' $null }
function Exit-BcOperationLock { Add-T6Event 'lock-exit' $null }
function Test-BcServiceExists { return ($env:BC_T6_NO_SERVICE -ne '1') }
function Test-BcFilterRegistered { return ($env:BC_T6_NO_FILTER -ne '1') }
function Test-BcDriverSupportsV3 { param([uint32]$Version) return ($Version -ge 0x00030000) }
function Test-BcAdministrator { if ($env:BC_T6_NOT_ADMIN -eq '1') { return $false }; return $true }
function Get-BcParameters { return [pscustomobject]@{ Disabled = 0; AutoAttach = 1; AutoAttachVolume = 7 } }
function Get-Volume {
    param([string]$DriveLetter)
    $l = ([string]$DriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
    Add-T6Event 'get-volume' ([ordered]@{ drive = $l })
    if ($l -eq 'G') {
        $sizeText = '536870912000'
        if ($env:BC_T6_VOLUME_SIZE) { $sizeText = [string]$env:BC_T6_VOLUME_SIZE } elseif ($env:BC_T6_CACHE_VOLUME_SIZE) { $sizeText = [string]$env:BC_T6_CACHE_VOLUME_SIZE }
        $remainingText = '42949672960'
        if ($env:BC_T6_REMAINING) { $remainingText = [string]$env:BC_T6_REMAINING } elseif ($env:BC_T6_CACHE_REMAINING) { $remainingText = [string]$env:BC_T6_CACHE_REMAINING }
        $fs = 'NTFS'
        if ($env:BC_T6_CACHE_FILESYSTEM) { $fs = [string]$env:BC_T6_CACHE_FILESYSTEM }
        return [pscustomobject]@{ DriveLetter = 'G'; FileSystem = $fs; DriveType = 'Fixed'; HealthStatus = 'Healthy'; SizeRemaining = [int64]$remainingText; Size = [int64]$sizeText; IsReadOnly = $false }
    }
    if ($l -eq 'F') {
        $targetSize = '2199023255552'
        if ($env:BC_T6_TARGET_VOLUME_SIZE) { $targetSize = [string]$env:BC_T6_TARGET_VOLUME_SIZE }
        $targetRemaining = '1610612736000'
        if ($env:BC_T6_TARGET_REMAINING) { $targetRemaining = [string]$env:BC_T6_TARGET_REMAINING }
        return [pscustomobject]@{ DriveLetter = 'F'; FileSystem = 'NTFS'; DriveType = 'Fixed'; HealthStatus = 'Healthy'; SizeRemaining = [int64]$targetRemaining; Size = [int64]$targetSize; IsReadOnly = $false }
    }
    return $null
}
function Get-Partition {
    param([string]$DriveLetter, $ErrorAction = 'Stop')
    $l = ([string]$DriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
    Add-T6Event 'get-partition' ([ordered]@{ drive = $l })
    $map = @{ G = 5; F = 6 }
    if ($env:BC_T6_PARTITION_MAP) {
        foreach ($pair in ([string]$env:BC_T6_PARTITION_MAP).Split(',')) {
            $kv = $pair.Split('=')
            if ($kv.Count -eq 2) { $map[$kv[0].Trim().TrimEnd(':').ToUpperInvariant()] = [int]$kv[1].Trim() }
        }
    }
    if ($map.ContainsKey($l)) { return [pscustomobject]@{ DiskNumber = [int]$map[$l]; DriveLetter = $l } }
    throw ("No MSFT_Partition objects found with DriveLetter = '" + $l + "'")
}
function Get-Disk {
    param([int]$Number)
    Add-T6Event 'get-disk' ([ordered]@{ number = $Number })
    return [pscustomobject]@{ Number = $Number; IsOffline = $false; IsReadOnly = $false; IsBoot = $false; IsSystem = $false }
}
function Get-CimInstance {
    param([string]$ClassName)
    Add-T6Event 'get-cim' ([ordered]@{ class = $ClassName })
    return [pscustomobject]@{ TotalVisibleMemorySize = [int64]$env:BC_T6_RAM_KB }
}
'@
        $driver = @'
function Get-BcCtrlVersion {
    $v = [string]$env:BC_T6_DRIVER_VERSION
    if (-not $v) { $v = '196608' }
    return [int]$v
}
function Get-BcL2State {
    param([int]$VolumeId)
    if ($script:T6L2Ready) { return [pscustomobject]@{ VolumeId = $VolumeId; TotalBytes = 0; UsedBytes = 0; TotalBlocks = 0; BlockSize = 4096; Ready = 1 } }
    return [pscustomobject]@{ VolumeId = $VolumeId; TotalBytes = 0; UsedBytes = 0; TotalBlocks = 0; BlockSize = 4096; Ready = 0 }
}
function Find-BcReadyL2Volume {
    Add-T6Event 'find-ready' $null
    if ($script:T6L2Ready) { return [pscustomobject]@{ VolumeId = 7; TotalBytes = 0; UsedBytes = 0; TotalBlocks = 0; BlockSize = 4096; Ready = 1 } }
    return $null
}
function Invoke-BcAttachVolume {
    param([string]$Path)
    Add-T6Event 'attach' ([ordered]@{ path = [string]$Path })
}
function Invoke-BcOpenL2 {
    param([string]$Path)
    Add-T6Event 'open-l2' ([ordered]@{ path = [string]$Path })
    $script:T6OpenCount = [int]$script:T6OpenCount + 1
    if ($env:BC_T6_FAIL_FIRST_OPEN -eq '1' -and $script:T6OpenCount -eq 1) { throw 'stub open failure' }
    $script:T6L2Ready = $true
}
function Invoke-BcCloseL2 {
    param([int]$VolumeId)
    Add-T6Event 'close-l2' ([ordered]@{ volumeId = $VolumeId })
    $script:T6L2Ready = $false
}
function Wait-BcL2Ready {
    param([int]$VolumeId, $Layout, [int]$TimeoutMs = 10000)
    Add-T6Event 'wait-ready' ([ordered]@{ volumeId = $VolumeId; blocks = [int64]$Layout.Blocks; dataBytes = [int64]$Layout.DataBytes; fileBytes = [int64]$Layout.FileBytes })
    if ($env:BC_T6_FAIL_WAIT_BYTES) {
        $list = @(([string]$env:BC_T6_FAIL_WAIT_BYTES).Split(','))
        if ($list -contains [string]$Layout.FileBytes) { return $false }
    }
    return $true
}
'@
        $cache = @'
$script:T6FakeExists = $false
$script:T6FakeLength = [int64]0
if ($env:BC_T6_FILE_BYTES -and $env:BC_T6_FILE_BYTES -ne '') {
    $script:T6FakeExists = $true
    $script:T6FakeLength = [int64]$env:BC_T6_FILE_BYTES
}
$script:T6L2Ready = ($env:BC_T6_INITIAL_READY -eq '1')
$script:T6OpenCount = 0
$script:T6NewCount = 0
$script:T6JournalDeleteCount = 0
$script:T6SetStateCount = 0
function Test-T6CacheFilePath { param([string]$Path) return ($Path -match '^[A-Za-z]:\\blockcache\.bin$') }
function Test-Path {
    param([string]$LiteralPath, [switch]$Force, $ErrorAction = 'Continue')
    if (Test-T6CacheFilePath $LiteralPath) { return [bool]$script:T6FakeExists }
    return (Microsoft.PowerShell.Management\Test-Path -LiteralPath $LiteralPath)
}
function Get-Item {
    param([string]$LiteralPath, [switch]$Force, $ErrorAction = 'Stop')
    if (Test-T6CacheFilePath $LiteralPath) {
        if (-not $script:T6FakeExists) { throw ("Cannot find path '" + $LiteralPath + "' because it does not exist.") }
        return [pscustomobject]@{ Length = [int64]$script:T6FakeLength; FullName = $LiteralPath }
    }
    return (Microsoft.PowerShell.Management\Get-Item -LiteralPath $LiteralPath -Force:$Force -ErrorAction $ErrorAction)
}
function Remove-Item {
    param([string]$LiteralPath, [switch]$Force, $ErrorAction = 'Continue')
    if (Test-T6CacheFilePath $LiteralPath) {
        Add-T6Event 'file-delete' ([ordered]@{ exists = [bool]$script:T6FakeExists; length = [int64]$script:T6FakeLength })
        if ($env:BC_T6_FAIL_DELETE -eq '1') { throw 'stub delete failure' }
        if ($script:T6FakeExists) { $script:T6FakeExists = $false; $script:T6FakeLength = [int64]0 }
        return
    }
    if ($LiteralPath -match 'resize-journal\.json$') {
        $script:T6JournalDeleteCount = [int]$script:T6JournalDeleteCount + 1
        Add-T6Event 'journal-delete' ([ordered]@{ attempt = [int]$script:T6JournalDeleteCount })
        $failJournalDelete = ($env:BC_T6_FAIL_JOURNAL_DELETE -eq '1')
        if ($env:BC_T6_FAIL_JOURNAL_DELETE_INDEX) {
            $failJournalIndexes = @(([string]$env:BC_T6_FAIL_JOURNAL_DELETE_INDEX).Split(','))
            if ($failJournalIndexes -contains [string]$script:T6JournalDeleteCount) { $failJournalDelete = $true }
        }
        if ($failJournalDelete) { throw ('stub journal delete failure at attempt ' + $script:T6JournalDeleteCount) }
    }
    Microsoft.PowerShell.Management\Remove-Item -LiteralPath $LiteralPath -Force:$Force -ErrorAction $ErrorAction
}
function New-BcL2File {
    param([string]$DriveLetter, [int64]$FileBytes)
    Add-T6Event 'new-file' ([ordered]@{ drive = [string]$DriveLetter; bytes = [int64]$FileBytes })
    $script:T6NewCount = [int]$script:T6NewCount + 1
    $failIndexes = @()
    if ($env:BC_T6_FAIL_NEW_INDEX) { $failIndexes = @(([string]$env:BC_T6_FAIL_NEW_INDEX).Split(',')) }
    if (($env:BC_T6_FAIL_NEW_BYTES -and ([string]$FileBytes -eq [string]$env:BC_T6_FAIL_NEW_BYTES)) -or ($failIndexes -contains [string]$script:T6NewCount)) {
        $script:T6FakeExists = $true
        $script:T6FakeLength = [int64]4096
        throw ('stub New-BcL2File failure for bytes ' + $FileBytes)
    }
    $script:T6FakeExists = $true
    $script:T6FakeLength = [int64]$FileBytes
    return ($DriveLetter + ':\blockcache.bin')
}
function Stop-BcL2ViaChild {
    param([int]$VolumeId, [int]$TimeoutMs = 10000)
    Add-T6Event 'stop-l2' ([ordered]@{ volumeId = $VolumeId; timeoutMs = $TimeoutMs })
    if ($env:BC_T6_FAIL_STOP -eq '1') { return $false }
    $script:T6L2Ready = $false
    return $true
}
'@
        $enc = New-Object Text.UTF8Encoding($true)
        [IO.File]::WriteAllText((Join-Path $libDir 'common.ps1'), $common, $enc)
        [IO.File]::WriteAllText((Join-Path $libDir 'driverctl.ps1'), $driver, $enc)
        [IO.File]::WriteAllText((Join-Path $libDir 'cachefile.ps1'), $cache, $enc)
        return $appDir
    }

    function Invoke-T6ResizeCase {
        param(
            [string]$CaseName,
            $State,
            [string]$FileBytes,
            [hashtable]$EnvVars = @{},
            [string[]]$ChildArgs = @(),
            [string]$JobId = '',
            $Journal = $null,
            [switch]$NoState
        )
        $appDir = Get-T6ResizeHarness
        $base = Join-Path $tempRoot ('t6-pd-' + $CaseName)
        if (Test-Path -LiteralPath $base) { Remove-Item -LiteralPath $base -Recurse -Force }
        $pd = Join-Path $base 'BlockCache'
        $jobs = Join-Path $pd 'jobs'
        [void][IO.Directory]::CreateDirectory($jobs)
        $statePath = Join-Path $pd 'state.json'
        if (-not $NoState -and $null -ne $State) { Write-BcJsonAtomic -Path $statePath -Object $State -Depth 12 }
        if ($null -ne $Journal) {
            [IO.File]::WriteAllText((Join-Path $pd 'resize-journal.json'), ($Journal | ConvertTo-Json -Depth 12), (New-Object Text.UTF8Encoding($false)))
        }
        $eventsPath = Join-Path $base 'events.jsonl'
        $names = @('BC_T6_EVENTS','BC_T6_FILE_BYTES','BC_T6_REMAINING','BC_T6_VOLUME_SIZE','BC_T6_CACHE_VOLUME_SIZE','BC_T6_CACHE_REMAINING','BC_T6_TARGET_VOLUME_SIZE','BC_T6_TARGET_REMAINING','BC_T6_CACHE_FILESYSTEM','BC_T6_PARTITION_MAP','BC_T6_RAM_KB','BC_T6_DRIVER_VERSION','BC_T6_INITIAL_READY','BC_T6_FAIL_STOP','BC_T6_FAIL_DELETE','BC_T6_FAIL_NEW_BYTES','BC_T6_FAIL_NEW_INDEX','BC_T6_FAIL_FIRST_OPEN','BC_T6_FAIL_WAIT_BYTES','BC_T6_FAIL_JOURNAL_DELETE','BC_T6_FAIL_JOURNAL_DELETE_INDEX','BC_T6_FAIL_SET_STATE','BC_T6_FAIL_SET_STATE_INDEX','BC_T6_NO_SERVICE','BC_T6_NO_FILTER','BC_T6_NOT_ADMIN')
        $saved = @{}
        foreach ($n in $names) { $saved[$n] = [Environment]::GetEnvironmentVariable($n) }
        $savedPd = $env:ProgramData
        try {
            foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $null) }
            $initialReady = '0'
            if ($null -ne $State -and ([string]$State.status).Trim().ToLowerInvariant() -eq 'running') { $initialReady = '1' }
            $defaults = [ordered]@{
                BC_T6_EVENTS = $eventsPath
                BC_T6_FILE_BYTES = [string]$FileBytes
                BC_T6_CACHE_VOLUME_SIZE = '536870912000'
                BC_T6_CACHE_REMAINING = '42949672960'
                BC_T6_TARGET_VOLUME_SIZE = '2199023255552'
                BC_T6_TARGET_REMAINING = '1610612736000'
                BC_T6_RAM_KB = '268435456'
                BC_T6_DRIVER_VERSION = '196608'
                BC_T6_INITIAL_READY = $initialReady
            }
            foreach ($k in $defaults.Keys) { [Environment]::SetEnvironmentVariable($k, [string]$defaults[$k]) }
            foreach ($k in $EnvVars.Keys) { [Environment]::SetEnvironmentVariable($k, [string]$EnvVars[$k]) }
            $env:ProgramData = $base
            $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $scriptPath = Join-Path $appDir 'resize.ps1'
            $output = @(& $psExe -NoProfile -ExecutionPolicy Bypass -File $scriptPath @ChildArgs 2>&1 | ForEach-Object { [string]$_ })
            $exitCode = $LASTEXITCODE
        } finally {
            $env:ProgramData = $savedPd
            foreach ($n in $names) { [Environment]::SetEnvironmentVariable($n, $saved[$n]) }
        }
        $events = @()
        if (Test-Path -LiteralPath $eventsPath) {
            foreach ($line in [IO.File]::ReadAllLines($eventsPath)) {
                if ($line.Trim().Length -gt 0) { $events += ($line | ConvertFrom-Json) }
            }
        }
        $job = $null
        if ($JobId) {
            $jp = Join-Path $jobs ('job-' + $JobId + '.json')
            if (Test-Path -LiteralPath $jp) { $job = [IO.File]::ReadAllText($jp, [Text.Encoding]::UTF8) | ConvertFrom-Json }
        }
        $jobFiles = @()
        if (Test-Path -LiteralPath $jobs) { $jobFiles = @(Get-ChildItem -LiteralPath $jobs -Filter 'job-*.json' -File | ForEach-Object { $_.Name }) }
        if (-not $JobId -and $jobFiles.Count -eq 1) {
            $jpAuto = Join-Path $jobs $jobFiles[0]
            $job = [IO.File]::ReadAllText($jpAuto, [Text.Encoding]::UTF8) | ConvertFrom-Json
        }
        $stateOut = $null
        if (Test-Path -LiteralPath $statePath) { $stateOut = [IO.File]::ReadAllText($statePath, [Text.Encoding]::UTF8) | ConvertFrom-Json }
        $journalPath = Join-Path $pd 'resize-journal.json'
        $journalOut = $null
        if (Test-Path -LiteralPath $journalPath) { $journalOut = [IO.File]::ReadAllText($journalPath, [Text.Encoding]::UTF8) | ConvertFrom-Json }
        return [pscustomobject]@{
            ExitCode = [int]$exitCode
            Output = ($output -join "`n")
            Events = $events
            JobResult = $job
            JobFiles = $jobFiles
            State = $stateOut
            JournalExists = (Test-Path -LiteralPath $journalPath)
            Journal = $journalOut
            Base = $base
        }
    }

    function Get-T6EventIndex {
        param($Run, [string]$Name, [int]$Occurrence = 0)
        $seen = 0
        for ($i = 0; $i -lt @($Run.Events).Count; $i++) {
            if ([string]$Run.Events[$i].event -eq $Name) {
                if ($seen -eq $Occurrence) { return $i }
                $seen++
            }
        }
        return -1
    }
    function Get-T6EventData {
        param($Run, [string]$Name)
        $list = @()
        foreach ($ev in @($Run.Events)) { if ([string]$ev.event -eq $Name) { $list += $ev.data } }
        return ,$list
    }
    function Get-T6EventNames {
        param($Run)
        return @($Run.Events | ForEach-Object { [string]$_.event })
    }


    function New-T6ResizeState {
        param([string]$Status = 'running', [string]$JobId = 'job-old', $Layout = $null)
        if ($null -eq $Layout) { $Layout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32) }
        return [pscustomobject]@{
            schemaVersion = 3
            status = $Status
            jobId = $JobId
            targetDriveLetter = 'F:'
            cacheDriveLetter = 'G:'
            cacheDiskNumber = 5
            cacheFilePath = '\??\G:\blockcache.bin'
            cacheDataBytes = [int64]$Layout.DataBytes
            cacheFileBytes = [int64]$Layout.FileBytes
            cacheBlocks = [int64]$Layout.Blocks
            cacheLayoutVersion = 3
            cacheIndexBytes = [int64]$Layout.IndexBytes
            cacheDataOffset = [int64]$Layout.DataOffset
            params = [pscustomobject]@{ autoAttach = $true; bypass = $false }
            installDir = 'C:\Program Files\BlockCache'
        }
    }
    function New-T6ResizeJournal {
        param($OldState, $OldLayout, $Target, [string]$JobId = 'job-interrupted', [string]$Phase = 'opening')
        return [pscustomobject]@{
            version = 1
            jobId = $JobId
            phase = $Phase
            createdAt = '2026-12-18T00:00:00.0000000Z'
            targetCacheBytes = [int64]$Target.DataBytes
            targetFileBytes = [int64]$Target.FileBytes
            targetLayout = $Target
            oldState = $OldState
            oldLayout = $OldLayout
        }
    }
    function Assert-T6NoMutations {
        param($Run, [string]$Label)
        $forbidden = @('journal-write','journal-delete','set-state','file-delete','new-file','stop-l2','close-l2','attach','open-l2')
        $hits = @()
        foreach ($ev in @($Run.Events)) {
            if ($forbidden -contains [string]$ev.event) { $hits += [string]$ev.event }
        }
        Assert-True ($hits.Count -eq 0) ("$Label zero mutating events (got: " + ($hits -join ',') + ")")
    }
    function Assert-T6StateCore {
        param($State, $Layout, [string]$Status, [string]$JobId, [string]$Label)
        Assert-True ($null -ne $State) "$Label state exists"
        Assert-True ([string]$State.status -eq $Status) "$Label status=$Status (got $($State.status))"
        Assert-True (@($JobId, 'job-old') -contains [string]$State.jobId) "$Label jobId is job-old or $JobId (got $($State.jobId))"
        Assert-True ([int64]$State.cacheDataBytes -eq [int64]$Layout.DataBytes) "$Label cacheDataBytes matches layout"
        Assert-True ([int64]$State.cacheFileBytes -eq [int64]$Layout.FileBytes) "$Label cacheFileBytes matches layout"
        Assert-True ([int64]$State.cacheBlocks -eq [int64]$Layout.Blocks) "$Label cacheBlocks matches layout"
        Assert-True ([int]$State.cacheLayoutVersion -eq 3) "$Label cacheLayoutVersion=3"
        Assert-True ([int64]$State.cacheIndexBytes -eq [int64]$Layout.IndexBytes) "$Label cacheIndexBytes matches layout"
        Assert-True ([int64]$State.cacheDataOffset -eq [int64]$Layout.DataOffset) "$Label cacheDataOffset matches layout"
    }
    function Assert-T6JobFailed {
        param($Run, [string]$Label)
        Assert-True ($Run.ExitCode -ne 0) "$Label exit code nonzero (got $($Run.ExitCode))"
        Assert-True ($null -ne $Run.JobResult) "$Label job result exists"
        if ($null -eq $Run.JobResult) { return }
        $names = @($Run.JobResult.PSObject.Properties | ForEach-Object { $_.Name })
        foreach ($need in @('ok','message','rebootRequired','capacity','blocks','error')) {
            Assert-True ($names -contains $need) "$Label job result has field $need"
        }
        Assert-True ($Run.JobResult.ok -eq $false) "$Label job ok=false"
        Assert-True ($Run.JobResult.rebootRequired -eq $false) "$Label job rebootRequired=false"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$Run.JobResult.error)) "$Label job error nonempty"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$Run.JobResult.message)) "$Label job message nonempty"
    }
    function Assert-T6JobSucceeded {
        param($Run, $Layout, [string]$Label)
        Assert-True ($Run.ExitCode -eq 0) "$Label exit code 0 (got $($Run.ExitCode); output: $($Run.Output))"
        Assert-True ($null -ne $Run.JobResult) "$Label job result exists"
        if ($null -eq $Run.JobResult) { return }
        $names = @($Run.JobResult.PSObject.Properties | ForEach-Object { $_.Name })
        foreach ($need in @('ok','message','rebootRequired','capacity','blocks','error')) {
            Assert-True ($names -contains $need) "$Label job result has field $need"
        }
        Assert-True ($Run.JobResult.ok -eq $true) "$Label job ok=true"
        Assert-True ($Run.JobResult.rebootRequired -eq $false) "$Label job rebootRequired=false"
        Assert-True ([int64]$Run.JobResult.capacity -eq [int64]$Layout.DataBytes) "$Label job capacity=target cache data bytes (got $($Run.JobResult.capacity))"
        Assert-True ([int64]$Run.JobResult.blocks -eq [int64]$Layout.Blocks) "$Label job blocks=target blocks (got $($Run.JobResult.blocks))"
        Assert-True ([string]::IsNullOrEmpty([string]$Run.JobResult.error)) "$Label job error empty (got $($Run.JobResult.error))"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$Run.JobResult.message)) "$Label job message nonempty"
    }

    Check 'T6 resize running success rewrites layout, keeps running and reports job result' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $run = Invoke-T6ResizeCase -CaseName 'run-ok' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', 'job-run-ok') -JobId 'job-run-ok'
        Assert-T6JobSucceeded $run $targetLayout 'running success'
        Assert-T6StateCore $run.State $targetLayout 'running' 'job-run-ok' 'running success'
        Assert-True ([string]$run.State.cacheFilePath -eq '\??\G:\blockcache.bin') 'running success preserves cacheFilePath'
        Assert-True (-not $run.JournalExists) 'running success removes journal'
        $names = Get-T6EventNames $run
        $iStop = Get-T6EventIndex $run 'stop-l2'
        $iDel = Get-T6EventIndex $run 'file-delete'
        $iNew = Get-T6EventIndex $run 'new-file'
        $iAttach = Get-T6EventIndex $run 'attach'
        $iOpen = Get-T6EventIndex $run 'open-l2'
        $iWait = Get-T6EventIndex $run 'wait-ready'
        $iState = Get-T6EventIndex $run 'set-state'
        $iJDel = Get-T6EventIndex $run 'journal-delete'
        $iJWrite = Get-T6EventIndex $run 'journal-write'
        Assert-True ($iJWrite -ge 0 -and $iJWrite -lt $iStop) 'journal written before stop'
        Assert-True ($iStop -ge 0 -and $iStop -lt $iDel -and $iDel -lt $iNew -and $iNew -lt $iAttach -and $iAttach -lt $iOpen -and $iOpen -lt $iWait -and $iWait -lt $iState -and $iState -lt $iJDel) ("running success event order stop<delete<new<attach<open<wait<state<journal-delete (names: " + ($names -join ',') + ")")
        $newEv = Get-T6EventData $run 'new-file'
        Assert-True ($newEv.Count -eq 1 -and [int64]$newEv[0].bytes -eq [int64]$targetLayout.FileBytes) 'new file uses target layout FileBytes'
        Assert-True ([string]$newEv[0].drive -eq 'G') 'new file uses cache drive G'
        $att = Get-T6EventData $run 'attach'
        Assert-True ($att.Count -eq 1 -and [string]$att[0].path -eq '\??\F:') ("attach path \??\F: (got " + [string]$att[0].path + ")")
        $op = Get-T6EventData $run 'open-l2'
        Assert-True ($op.Count -eq 1 -and [string]$op[0].path -eq '\??\G:\blockcache.bin') 'open L2 on \??\G:\blockcache.bin'
        $wt = Get-T6EventData $run 'wait-ready'
        Assert-True ($wt.Count -eq 1 -and [int64]$wt[0].blocks -eq [int64]$targetLayout.Blocks -and [int64]$wt[0].fileBytes -eq [int64]$targetLayout.FileBytes) 'wait ready validates target layout blocks/fileBytes'
        $logs = Get-T6EventData $run 'log'
        $allLogs = (@($logs | ForEach-Object { [string]$_.message })) -join "`n"
        Assert-True ($allLogs -match '预热|不受影响|不影响') 'log states data is unaffected and cache needs prewarm'
    }

    Check 'T6 resize stopped success rewrites file and state without starting L2' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 40)
        $run = Invoke-T6ResizeCase -CaseName 'stop-ok' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', 'job-stop-ok') -JobId 'job-stop-ok'
        Assert-T6JobSucceeded $run $targetLayout 'stopped success'
        Assert-T6StateCore $run.State $targetLayout 'stopped' 'job-stop-ok' 'stopped success'
        Assert-True (-not $run.JournalExists) 'stopped success removes journal'
        $newEv = Get-T6EventData $run 'new-file'
        Assert-True ($newEv.Count -eq 1 -and [int64]$newEv[0].bytes -eq [int64]$targetLayout.FileBytes) 'stopped success creates target file'
        foreach ($mut in @('stop-l2','close-l2','attach','open-l2','wait-ready')) {
            Assert-True ((Get-T6EventIndex $run $mut) -lt 0) "stopped success must not call $mut"
        }
        $iJWrite = Get-T6EventIndex $run 'journal-write'
        $iDel = Get-T6EventIndex $run 'file-delete'
        $iNew = Get-T6EventIndex $run 'new-file'
        $iState = Get-T6EventIndex $run 'set-state'
        $iJDel = Get-T6EventIndex $run 'journal-delete'
        Assert-True ($iJWrite -ge 0 -and $iJWrite -lt $iDel -and $iDel -lt $iNew -and $iNew -lt $iState -and $iState -lt $iJDel) 'stopped success event order journal<delete<new<state<journal-delete'
    }

    Check 'T6 resize preflight rejects bad requests before any journal/state/file/L2 mutation' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $cases = @(
            @{ Name = 'capto-low'; Args = @('-CacheBytes', '4096', '-JobId', 'job-pre-low'); Pattern = '容量|范围|过小|无效'; State = (New-T6ResizeState -Status 'running'); NoState = $false; Env = @{} },
            @{ Name = 'capto-zero'; Args = @('-CacheBytes', '0', '-JobId', 'job-pre-zero'); Pattern = '容量|范围|过小|无效|指定'; State = (New-T6ResizeState -Status 'running'); NoState = $false; Env = @{} },
            @{ Name = 'capto-space'; Args = @('-CacheBytes', [string]([int64]$GiB * 80), '-JobId', 'job-pre-space'); Pattern = '空间|剩余|可用|不足'; State = (New-T6ResizeState -Status 'running'); NoState = $false; Env = @{ BC_T6_RAM_KB = '1073741824'; BC_T6_CACHE_VOLUME_SIZE = '2199023255552'; BC_T6_CACHE_REMAINING = '10737418240' } },
            @{ Name = 'capto-status'; Args = @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', 'job-pre-status'); Pattern = '状态|重启|停止|不允许'; State = (New-T6ResizeState -Status 'pending_reboot'); NoState = $false; Env = @{} },
            @{ Name = 'capto-driver'; Args = @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', 'job-pre-driver'); Pattern = '驱动|版本'; State = (New-T6ResizeState -Status 'running'); NoState = $false; Env = @{ BC_T6_DRIVER_VERSION = '131072' } },
            @{ Name = 'capto-missing-state'; Args = @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', 'job-pre-missing'); Pattern = '状态|state|安装'; State = $null; NoState = $true; Env = @{} }
        )
        foreach ($c in $cases) {
            $run = Invoke-T6ResizeCase -CaseName $c.Name -State $c.State -NoState:$c.NoState -FileBytes ([string]$oldLayout.FileBytes) -EnvVars $c.Env -ChildArgs $c.Args -JobId $c.Args[3]
            Assert-T6JobFailed $run $c.Name
            Assert-T6NoMutations $run $c.Name
            Assert-True (-not $run.JournalExists) "$($c.Name) leaves no journal"
            Assert-True ($run.JobResult.error -match $c.Pattern) "$($c.Name) error matches $($c.Pattern) (got: $($run.JobResult.error))"
            if (-not $c.NoState) {
                Assert-T6StateCore $run.State $oldLayout ([string]$c.State.status) 'job-old' $c.Name
            }
        }
        # Existing resize journal (interrupted job) blocks non-recover resize with zero mutation.
        $st = New-T6ResizeState -Status 'running'
        $target = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $j = New-T6ResizeJournal -OldState $st -OldLayout $oldLayout -Target $target -JobId 'job-interrupted' -Phase 'opening'
        $runJ = Invoke-T6ResizeCase -CaseName 'capto-journal' -State $st -FileBytes ([string]$oldLayout.FileBytes) -Journal $j -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', 'job-pre-journal') -JobId 'job-pre-journal'
        Assert-T6JobFailed $runJ 'existing journal'
        Assert-T6NoMutations $runJ 'existing journal'
        Assert-True ($runJ.JournalExists -and [string]$runJ.Journal.jobId -eq 'job-interrupted') 'existing journal preserved with original jobId'
        Assert-True ($runJ.JobResult.error -match 'journal|中断|恢复|未完成|进行中') "existing journal error mentions journal/recover (got: $($runJ.JobResult.error))"
        Assert-T6StateCore $runJ.State $oldLayout 'running' 'job-old' 'existing journal'
    }

    Check 'T6 resize running failure rolls back to old layout and stays running' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $variants = @(
            @{ Name = 'wait-fail'; Env = @{ BC_T6_FAIL_WAIT_BYTES = [string]$targetLayout.FileBytes }; Pattern = '就绪|超时|校验|失败' },
            @{ Name = 'open-fail'; Env = @{ BC_T6_FAIL_FIRST_OPEN = '1' }; Pattern = '打开|L2|失败' },
            @{ Name = 'new-fail'; Env = @{ BC_T6_FAIL_NEW_BYTES = [string]$targetLayout.FileBytes }; Pattern = '创建|文件|失败' }
        )
        foreach ($v in $variants) {
            $jobId = 'job-run-' + $v.Name
            $run = Invoke-T6ResizeCase -CaseName $v.Name -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars $v.Env -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $jobId) -JobId $jobId
            Assert-T6JobFailed $run $v.Name
            Assert-True ($run.JobResult.error -match $v.Pattern) "$($v.Name) error matches $($v.Pattern) (got: $($run.JobResult.error))"
            Assert-T6StateCore $run.State $oldLayout 'running' $jobId $v.Name
            Assert-True (-not $run.JournalExists) "$($v.Name) removes journal after successful rollback"
            $newEv = Get-T6EventData $run 'new-file'
            Assert-True ($newEv.Count -eq 2 -and [int64]$newEv[0].bytes -eq [int64]$targetLayout.FileBytes -and [int64]$newEv[1].bytes -eq [int64]$oldLayout.FileBytes) "$($v.Name) rebuilds old file after failed target"
            $wt = Get-T6EventData $run 'wait-ready'
            Assert-True ($wt.Count -ge 1 -and [int64]$wt[$wt.Count - 1].blocks -eq [int64]$oldLayout.Blocks) "$($v.Name) waits for old layout during rollback"
            $op = Get-T6EventData $run 'open-l2'
            Assert-True ($op.Count -ge 1 -and [string]$op[$op.Count - 1].path -eq '\??\G:\blockcache.bin') "$($v.Name) reopens old cache file"
        }
    }

    Check 'T6 resize running rollback failure keeps journal and reports error truthfully' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $envVars = @{ BC_T6_FAIL_WAIT_BYTES = [string]$targetLayout.FileBytes; BC_T6_FAIL_NEW_BYTES = [string]$oldLayout.FileBytes }
        $run = Invoke-T6ResizeCase -CaseName 'run-rb-fail' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars $envVars -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', 'job-rb-fail') -JobId 'job-rb-fail'
        Assert-T6JobFailed $run 'running rollback failure'
        Assert-True ($run.JobResult.error -match '回滚') "running rollback failure error mentions 回滚 (got: $($run.JobResult.error))"
        Assert-True ($run.JournalExists) 'running rollback failure keeps journal'
        if ($run.JournalExists) {
            Assert-True ([string]$run.Journal.jobId -eq 'job-rb-fail') 'running rollback failure journal keeps jobId'
            Assert-True ($null -ne $run.Journal.oldState) 'running rollback failure journal keeps oldState'
        }
        $newEv = Get-T6EventData $run 'new-file'
        Assert-True ($newEv.Count -eq 2 -and [int64]$newEv[1].bytes -eq [int64]$oldLayout.FileBytes) 'running rollback failure attempted old file rebuild'
    }

    Check 'T6 resize stopped failure rolls back old file and keeps stopped state' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 40)
        $run = Invoke-T6ResizeCase -CaseName 'stop-fail' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_NEW_INDEX = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', 'job-stop-fail') -JobId 'job-stop-fail'
        Assert-T6JobFailed $run 'stopped failure'
        Assert-T6StateCore $run.State $oldLayout 'stopped' 'job-stop-fail' 'stopped rollback'
        Assert-True (-not $run.JournalExists) 'stopped rollback success removes journal'
        $newEv = Get-T6EventData $run 'new-file'
        Assert-True ($newEv.Count -eq 2 -and [int64]$newEv[0].bytes -eq [int64]$targetLayout.FileBytes -and [int64]$newEv[1].bytes -eq [int64]$oldLayout.FileBytes) 'stopped failure rebuilds old file'
        foreach ($mut in @('stop-l2','close-l2','attach','open-l2','wait-ready')) {
            Assert-True ((Get-T6EventIndex $run $mut) -lt 0) "stopped rollback must not call $mut"
        }
        # Rollback failure in stopped mode: rewrite old state with current jobId and keep journal, report rollback error.
        $run2 = Invoke-T6ResizeCase -CaseName 'stop-rb-fail' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_NEW_INDEX = '1,2' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', 'job-stop-rbfail') -JobId 'job-stop-rbfail'
        Assert-T6JobFailed $run2 'stopped rollback failure'
        Assert-True ($run2.JobResult.error -match '回滚') "stopped rollback failure error mentions 回滚 (got: $($run2.JobResult.error))"
        Assert-True ($run2.JournalExists) 'stopped rollback failure keeps journal'
        Assert-T6StateCore $run2.State $oldLayout 'stopped' 'job-stop-rbfail' 'stopped rollback failure restores old state with current jobId'
    }

    Check 'T6 resize -Recover rebuilds old running layout, stops current L2 and ignores CacheBytes' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $oldState = New-T6ResizeState -Status 'running' -JobId 'job-old'
        $j = New-T6ResizeJournal -OldState $oldState -OldLayout $oldLayout -Target $targetLayout -JobId 'job-interrupted' -Phase 'opening'
        $run = Invoke-T6ResizeCase -CaseName 'recover-run' -State $oldState -FileBytes ([string]$targetLayout.FileBytes) -Journal $j -EnvVars @{ BC_T6_INITIAL_READY = '1' } -ChildArgs @('-Recover', '-CacheBytes', '123456', '-JobId', 'job-rec-run') -JobId 'job-rec-run'
        Assert-T6JobSucceeded $run $oldLayout 'recover running'
        Assert-T6StateCore $run.State $oldLayout 'running' 'job-rec-run' 'recover running'
        Assert-True (-not $run.JournalExists) 'recover running removes journal'
        $iStop = Get-T6EventIndex $run 'stop-l2'
        $iDel = Get-T6EventIndex $run 'file-delete'
        $iNew = Get-T6EventIndex $run 'new-file'
        $iAttach = Get-T6EventIndex $run 'attach'
        $iOpen = Get-T6EventIndex $run 'open-l2'
        $iWait = Get-T6EventIndex $run 'wait-ready'
        Assert-True ($iStop -ge 0 -and $iStop -lt $iDel -and $iDel -lt $iNew -and $iNew -lt $iAttach -and $iAttach -lt $iOpen -and $iOpen -lt $iWait) 'recover running stops current L2 before rebuilding/reopening old layout'
        $newEv = Get-T6EventData $run 'new-file'
        Assert-True ($newEv.Count -eq 1 -and [int64]$newEv[0].bytes -eq [int64]$oldLayout.FileBytes) 'recover running ignores CacheBytes and rebuilds old FileBytes'
        $wt = Get-T6EventData $run 'wait-ready'
        Assert-True ($wt.Count -eq 1 -and [int64]$wt[0].blocks -eq [int64]$oldLayout.Blocks) 'recover running waits for oldBlocks'
        $op = Get-T6EventData $run 'open-l2'
        Assert-True ($op.Count -eq 1 -and [string]$op[0].path -eq '\??\G:\blockcache.bin') 'recover running opens old cache file'
    }

    Check 'T6 resize -Recover restores stopped layout without starting L2 and ignores CacheBytes' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $oldState = New-T6ResizeState -Status 'stopped' -JobId 'job-old'
        $j = New-T6ResizeJournal -OldState $oldState -OldLayout $oldLayout -Target $targetLayout -JobId 'job-interrupted' -Phase 'creating'
        $run = Invoke-T6ResizeCase -CaseName 'recover-stop' -State $oldState -FileBytes '4096' -Journal $j -ChildArgs @('-Recover', '-JobId', 'job-rec-stop') -JobId 'job-rec-stop'
        Assert-T6JobSucceeded $run $oldLayout 'recover stopped'
        Assert-T6StateCore $run.State $oldLayout 'stopped' 'job-rec-stop' 'recover stopped'
        Assert-True (-not $run.JournalExists) 'recover stopped removes journal'
        $newEv = Get-T6EventData $run 'new-file'
        Assert-True ($newEv.Count -eq 1 -and [int64]$newEv[0].bytes -eq [int64]$oldLayout.FileBytes) 'recover stopped rebuilds old FileBytes'
        foreach ($mut in @('stop-l2','close-l2','attach','open-l2','wait-ready')) {
            Assert-True ((Get-T6EventIndex $run $mut) -lt 0) "recover stopped must not call $mut"
        }
    }

    Check 'T6 resize -Recover failure preserves journal and reports error' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $oldState = New-T6ResizeState -Status 'running' -JobId 'job-old'
        $j = New-T6ResizeJournal -OldState $oldState -OldLayout $oldLayout -Target $targetLayout -JobId 'job-interrupted' -Phase 'opening'
        $run = Invoke-T6ResizeCase -CaseName 'recover-fail' -State $oldState -FileBytes ([string]$targetLayout.FileBytes) -Journal $j -EnvVars @{ BC_T6_INITIAL_READY = '1'; BC_T6_FAIL_NEW_BYTES = [string]$oldLayout.FileBytes } -ChildArgs @('-Recover', '-JobId', 'job-rec-fail') -JobId 'job-rec-fail'
        Assert-T6JobFailed $run 'recover failure'
        Assert-True ($run.JournalExists -and [string]$run.Journal.jobId -eq 'job-interrupted') 'recover failure keeps original journal'
        Assert-True ($run.JobResult.error -match '恢复|重建|失败') "recover failure error matches 恢复/重建/失败 (got: $($run.JobResult.error))"
    }

    Check 'T6 resize journal accepts documented positional arguments' {
        $journalPath = Join-Path (Get-BcRoot) 'resize-journal.json'
        try {
            $old = [pscustomobject]@{ status = 'running'; cacheDataBytes = [int64](6GB) }
            $layout = Get-BcLayoutForDataBytes -DataBytes ([int64](8GB))
            Write-BcResizeJournal $old $layout 'closing'
            $j = Read-BcResizeJournal
            Assert-True ($null -ne $j) 'positional journal unreadable'
            Assert-True ([string]$j.phase -eq 'closing') "positional phase=$($j.phase)"
            Assert-True (-not [string]::IsNullOrWhiteSpace([string]$j.jobId)) 'positional journal must generate jobId'
            Assert-True ([int64]$j.oldState.cacheDataBytes -eq [int64](6GB)) 'positional oldState mismatch'
            Assert-True ([int64]$j.targetLayout.Blocks -eq [int64]$layout.Blocks) 'positional targetLayout mismatch'
            Assert-True ([int64]$j.targetCacheBytes -eq [int64](8GB)) 'positional targetCacheBytes mismatch'
            Remove-BcResizeJournal
            Assert-True (-not (Test-Path -LiteralPath $journalPath)) 'positional journal not removed'
        } finally {
            Remove-BcResizeJournal
        }
    }

    Check 'T6 resize -Recover for a stopped journal stops a lingering ready L2 before rebuilding old file' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 12)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 24)
        $oldState = New-T6ResizeState -Status 'stopped' -JobId 'job-old' -Layout $oldLayout
        $j = New-T6ResizeJournal -OldState $oldState -OldLayout $oldLayout -Target $targetLayout -JobId 'job-interrupted-stopped-live' -Phase 'creating'
        $run = Invoke-T6ResizeCase -CaseName 'recover-stop-live' -State $oldState -FileBytes ([string]$targetLayout.FileBytes) -Journal $j -EnvVars @{ BC_T6_INITIAL_READY = '1' } -ChildArgs @('-Recover', '-JobId', 'job-rec-stop-live') -JobId 'job-rec-stop-live'
        Assert-T6JobSucceeded $run $oldLayout 'recover stopped with ready L2'
        Assert-T6StateCore $run.State $oldLayout 'stopped' 'job-rec-stop-live' 'recover stopped with ready L2'
        Assert-True (-not $run.JournalExists) 'recover stopped with ready L2 removes journal'
        $iStop = Get-T6EventIndex $run 'stop-l2'
        $iDel = Get-T6EventIndex $run 'file-delete'
        $iNew = Get-T6EventIndex $run 'new-file'
        Assert-True ($iStop -ge 0 -and $iStop -lt $iDel -and $iDel -lt $iNew) 'lingering ready L2 must be stopped before old file rebuild'
        $stopEv = Get-T6EventData $run 'stop-l2'
        Assert-True ($stopEv.Count -eq 1 -and [int]$stopEv[0].volumeId -eq 7) 'stop must target current ready L2 volume'
        $newEv = Get-T6EventData $run 'new-file'
        Assert-True ($newEv.Count -eq 1 -and [int64]$newEv[0].bytes -eq [int64]$oldLayout.FileBytes) 'recover stopped with ready L2 rebuilds old FileBytes'
        foreach ($mut in @('close-l2','attach','open-l2','wait-ready')) {
            Assert-True ((Get-T6EventIndex $run $mut) -lt 0) "recover stopped with ready L2 must not call $mut"
        }
    }

    Check 'T6 resize -Recover for a stopped journal preserves journal when lingering L2 cannot be stopped' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 12)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 24)
        $oldState = New-T6ResizeState -Status 'stopped' -JobId 'job-old' -Layout $oldLayout
        $j = New-T6ResizeJournal -OldState $oldState -OldLayout $oldLayout -Target $targetLayout -JobId 'job-interrupted-stop-fail' -Phase 'creating'
        $run = Invoke-T6ResizeCase -CaseName 'recover-stop-live-fail' -State $oldState -FileBytes ([string]$targetLayout.FileBytes) -Journal $j -EnvVars @{ BC_T6_INITIAL_READY = '1'; BC_T6_FAIL_STOP = '1' } -ChildArgs @('-Recover', '-JobId', 'job-rec-stop-fail') -JobId 'job-rec-stop-fail'
        Assert-T6JobFailed $run 'recover stopped with unstoppable ready L2'
        Assert-True ($run.JournalExists -and [string]$run.Journal.jobId -eq 'job-interrupted-stop-fail') 'failed lingering stop keeps original journal'
        Assert-True ($run.JobResult.error -match '无法停止当前活动的 L2') "failed lingering stop error mentions stop failure (got: $($run.JobResult.error))"
        Assert-True ((Get-T6EventIndex $run 'stop-l2') -ge 0) 'stop must be attempted'
        foreach ($mut in @('file-delete','new-file','journal-delete','set-state')) {
            Assert-True ((Get-T6EventIndex $run $mut) -lt 0) "failed lingering stop must not mutate before stop succeeds ($mut)"
        }
        $stateOut = $run.State
        Assert-True ($null -ne $stateOut -and [string]$stateOut.status -eq 'stopped' -and [int64]$stateOut.cacheDataBytes -eq [int64]$oldState.cacheDataBytes) 'failed lingering stop leaves old state untouched'
    }

    # ---- T6 R1: cache-volume budgets, truthful rollback/state, preflight and liveness ----
    Check 'T6 R1 capacity and space budgets use cache volume G, never target data volume F' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $state = New-T6ResizeState -Status 'running'
        $job1 = 'job-r1-cap-reject'
        $env1 = @{
            BC_T6_CACHE_VOLUME_SIZE = [string]([int64]$GiB * 500)
            BC_T6_CACHE_REMAINING = [string]([int64]$GiB * 50)
            BC_T6_TARGET_VOLUME_SIZE = [string]([int64]$GiB * 2000)
            BC_T6_TARGET_REMAINING = [string]([int64]$GiB * 1500)
        }
        $run = Invoke-T6ResizeCase -CaseName 'r1-cap-reject' -State $state -FileBytes ([string]$oldLayout.FileBytes) -EnvVars $env1 -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 200), '-JobId', $job1) -JobId $job1
        Assert-T6JobFailed $run 'R1 cache-volume overcommit rejection'
        Assert-T6NoMutations $run 'R1 cache-volume overcommit rejection'
        Assert-True (-not $run.JournalExists) 'rejected capacity leaves no journal'
        Assert-True ($run.JobResult.error -match '空间|不足|可用|容量') "rejected capacity error mentions space (got: $($run.JobResult.error))"
        Assert-T6StateCore $run.State $oldLayout 'running' 'job-old' 'rejected capacity keeps state'
        Assert-True ((Get-T6EventData $run 'new-file').Count -eq 0) 'rejected capacity creates no cache file'
        Assert-True ((Get-T6EventData $run 'file-delete').Count -eq 0) 'rejected capacity deletes nothing'

        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 64)
        $job2 = 'job-r1-cap-ok'
        $env2 = @{
            BC_T6_CACHE_VOLUME_SIZE = [string]([int64]$GiB * 500)
            BC_T6_CACHE_REMAINING = [string]([int64]$GiB * 450)
            BC_T6_TARGET_VOLUME_SIZE = [string]([int64]$GiB * 2000)
            BC_T6_TARGET_REMAINING = [string]([int64]$GiB * 4)
        }
        $run2 = Invoke-T6ResizeCase -CaseName 'r1-cap-ok' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars $env2 -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 64), '-JobId', $job2) -JobId $job2
        Assert-T6JobSucceeded $run2 $targetLayout 'R1 low target free space still succeeds using cache volume'
        Assert-T6StateCore $run2.State $targetLayout 'running' $job2 'R1 cache volume success'
        Assert-True ([string]$run2.State.cacheFilePath -eq '\??\G:\blockcache.bin') 'R1 success keeps canonical G cache file path'
        $newEv = Get-T6EventData $run2 'new-file'
        Assert-True ($newEv.Count -eq 1 -and [string]$newEv[0].drive -eq 'G' -and [int64]$newEv[0].bytes -eq [int64]$targetLayout.FileBytes) 'R1 new cache file is created on G:'
        $openEv = Get-T6EventData $run2 'open-l2'
        Assert-True ($openEv.Count -eq 1 -and [string]$openEv[0].path -eq '\??\G:\blockcache.bin') 'R1 OpenL2 points at G:\blockcache.bin'
        $attachEv = Get-T6EventData $run2 'attach'
        Assert-True ($attachEv.Count -eq 1 -and [string]$attachEv[0].path -eq '\??\F:') 'R1 attach still targets data drive F:'
    }

    Check 'T6 R1 preflight rejects path filesystem service filter and cache-disk mismatches with zero mutations' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $badPath = New-T6ResizeState -Status 'running'
        $badPath.cacheFilePath = '\??\F:\blockcache.bin'
        $badDisk = New-T6ResizeState -Status 'running'
        $badDisk.cacheDiskNumber = 6
        $cases = @(
            @{ Name = 'r1-path'; State = $badPath; Env = @{}; Pattern = '路径|缓存文件|不一致|无效' },
            @{ Name = 'r1-ntfs'; State = (New-T6ResizeState -Status 'running'); Env = @{ BC_T6_CACHE_FILESYSTEM = 'exFAT' }; Pattern = 'NTFS|文件系统' },
            @{ Name = 'r1-service'; State = (New-T6ResizeState -Status 'running'); Env = @{ BC_T6_NO_SERVICE = '1' }; Pattern = '服务|bcok3|安装|缺失' },
            @{ Name = 'r1-filter'; State = (New-T6ResizeState -Status 'running'); Env = @{ BC_T6_NO_FILTER = '1' }; Pattern = '过滤|驱动|安装|缺失' },
            @{ Name = 'r1-disk'; State = $badDisk; Env = @{}; Pattern = '磁盘|不一致' }
        )
        foreach ($c in $cases) {
            $jobId = 'job-' + $c.Name
            $run = Invoke-T6ResizeCase -CaseName $c.Name -State $c.State -FileBytes ([string]$oldLayout.FileBytes) -EnvVars $c.Env -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $jobId) -JobId $jobId
            Assert-T6JobFailed $run $c.Name
            Assert-T6NoMutations $run $c.Name
            Assert-True (-not $run.JournalExists) "$($c.Name) leaves no journal"
            Assert-True ($run.JobResult.error -match $c.Pattern) "$($c.Name) error matches $($c.Pattern) (got: $($run.JobResult.error))"
            Assert-T6StateCore $run.State $oldLayout 'running' 'job-old' $c.Name
            if ($c.Name -eq 'r1-path') {
                Assert-True ([string]$run.State.cacheFilePath -eq '\??\F:\blockcache.bin') 'path mismatch failure leaves old state file path unchanged'
            }
        }
    }

    Check 'T6 R1 Recover preflight rejects bad path filesystem service disk and low space before touching anything' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $badPath = New-T6ResizeState -Status 'stopped' -JobId 'job-old'
        $badPath.cacheFilePath = '\??\F:\blockcache.bin'
        $badDisk = New-T6ResizeState -Status 'stopped' -JobId 'job-old'
        $badDisk.cacheDiskNumber = 6
        $spaceState = New-T6ResizeState -Status 'running' -JobId 'job-old'
        $cases = @(
            @{ Name = 'r1-rec-path'; State = $badPath; Env = @{}; FileBytes = [string]$targetLayout.FileBytes; Pattern = '路径|缓存文件|不一致|无效' },
            @{ Name = 'r1-rec-ntfs'; State = (New-T6ResizeState -Status 'stopped' -JobId 'job-old'); Env = @{ BC_T6_CACHE_FILESYSTEM = 'exFAT' }; FileBytes = [string]$targetLayout.FileBytes; Pattern = 'NTFS|文件系统' },
            @{ Name = 'r1-rec-service'; State = (New-T6ResizeState -Status 'stopped' -JobId 'job-old'); Env = @{ BC_T6_NO_SERVICE = '1' }; FileBytes = [string]$targetLayout.FileBytes; Pattern = '服务|bcok3|安装|缺失' },
            @{ Name = 'r1-rec-filter'; State = (New-T6ResizeState -Status 'stopped' -JobId 'job-old'); Env = @{ BC_T6_NO_FILTER = '1' }; FileBytes = [string]$targetLayout.FileBytes; Pattern = '过滤|驱动|安装|缺失' },
            @{ Name = 'r1-rec-disk'; State = $badDisk; Env = @{}; FileBytes = [string]$targetLayout.FileBytes; Pattern = '磁盘|不一致' },
            @{ Name = 'r1-rec-space-absent'; State = $spaceState; Env = @{ BC_T6_CACHE_REMAINING = [string]([int64]$GiB * 1); BC_T6_INITIAL_READY = '1' }; FileBytes = ''; Pattern = '空间|不足|可用' },
            @{ Name = 'r1-rec-space-zero'; State = $spaceState; Env = @{ BC_T6_CACHE_REMAINING = [string]([int64]$GiB * 1); BC_T6_INITIAL_READY = '1' }; FileBytes = '0'; Pattern = '空间|不足|可用' }
        )
        foreach ($c in $cases) {
            $jobId = 'job-' + $c.Name
            $j = New-T6ResizeJournal -OldState $c.State -OldLayout $oldLayout -Target $targetLayout -JobId ('journal-' + $c.Name) -Phase 'opening'
            $run = Invoke-T6ResizeCase -CaseName $c.Name -State $c.State -FileBytes $c.FileBytes -Journal $j -EnvVars $c.Env -ChildArgs @('-Recover', '-JobId', $jobId) -JobId $jobId
            Assert-T6JobFailed $run $c.Name
            Assert-T6NoMutations $run $c.Name
            Assert-True ($run.JournalExists -and [string]$run.Journal.jobId -eq ('journal-' + $c.Name)) "$($c.Name) preserves original journal"
            Assert-True ($run.JobResult.error -match $c.Pattern) "$($c.Name) error matches $($c.Pattern) (got: $($run.JobResult.error))"
            Assert-T6StateCore $run.State $oldLayout ([string]$c.State.status) 'job-old' $c.Name
        }
    }

    Check 'T6 R1 stopped rollback restores old state independently and reports journal cleanup truthfully' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 40)

        $job1 = 'job-r1-stop-state'
        $env1 = @{ BC_T6_FAIL_JOURNAL_DELETE_INDEX = '1'; BC_T6_FAIL_NEW_BYTES = [string]$oldLayout.FileBytes }
        $run1 = Invoke-T6ResizeCase -CaseName 'r1-stop-state' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars $env1 -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', $job1) -JobId $job1
        Assert-T6JobFailed $run1 'R1 stopped file rebuild failure still restores state'
        Assert-T6StateCore $run1.State $oldLayout 'stopped' $job1 'R1 stopped state restored after rebuild failure'
        Assert-True ($run1.JournalExists) 'R1 incomplete stopped rollback keeps journal'
        Assert-True ($run1.JobResult.error -match '旧容量 state 已写回') "R1 message states old state was written back (got: $($run1.JobResult.error))"
        Assert-True ($run1.JobResult.error -match '旧缓存文件缺失/不完整') 'R1 message states old cache file is missing/incomplete'
        Assert-True ($run1.JobResult.error -match 'journal 已保留' -and $run1.JobResult.error -match '-Recover') 'R1 message keeps journal guidance'
        Assert-True ($run1.JobResult.error -notmatch '旧配置状态未改动|旧配置状态已还原|已回滚到调整前') 'R1 message must not claim full rollback or untouched state'

        $job2 = 'job-r1-stop-jdel-retry'
        $run2 = Invoke-T6ResizeCase -CaseName 'r1-stop-jdel-retry' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_JOURNAL_DELETE_INDEX = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', $job2) -JobId $job2
        Assert-T6JobFailed $run2 'R1 stopped first journal delete fails but rollback succeeds'
        Assert-T6StateCore $run2.State $oldLayout 'stopped' $job2 'R1 stopped rollback with retried journal delete'
        Assert-True (-not $run2.JournalExists) 'R1 second journal delete after complete rollback removes it'
        Assert-True ($run2.JobResult.error -match '已回滚|已还原') "R1 rollback-success message says rolled back (got: $($run2.JobResult.error))"
        Assert-True ($run2.JobResult.error -notmatch '回滚失败|回滚到旧缓存布局失败|清理失败') 'R1 rollback-success message must not claim rollback/cleanup failure'
        Assert-True ((Get-T6EventData $run2 'journal-delete').Count -eq 2) 'R1 journal delete is retried exactly after rollback'

        $job3 = 'job-r1-stop-jdel-stuck'
        $run3 = Invoke-T6ResizeCase -CaseName 'r1-stop-jdel-stuck' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_JOURNAL_DELETE_INDEX = '1,2' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', $job3) -JobId $job3
        Assert-T6JobFailed $run3 'R1 stopped rollback succeeds but journal cleanup still fails'
        Assert-T6StateCore $run3.State $oldLayout 'stopped' $job3 'R1 stopped rollback complete with stuck journal'
        Assert-True ($run3.JournalExists) 'R1 stuck journal remains after successful rollback'
        Assert-True ($run3.JobResult.error -match '已回滚到旧容量') 'R1 stuck journal message confirms rollback to old capacity'
        Assert-True ($run3.JobResult.error -match 'journal 清理失败') 'R1 stuck journal message reports cleanup failure'
        Assert-True ($run3.JobResult.error -match '手工处理|重试 -Recover') 'R1 stuck journal message gives cleanup guidance'
        Assert-True ($run3.JobResult.error -notmatch '回滚失败|回滚到旧缓存布局失败') 'R1 stuck journal message must not misreport rollback failure'
    }

    Check 'T6 R1 running journal-cleanup failure still reports completed rollback truthfully' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)

        $job1 = 'job-r1-run-jdel-retry'
        $run1 = Invoke-T6ResizeCase -CaseName 'r1-run-jdel-retry' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_JOURNAL_DELETE_INDEX = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $job1) -JobId $job1
        Assert-T6JobFailed $run1 'R1 running first journal delete fails but rollback succeeds'
        Assert-T6StateCore $run1.State $oldLayout 'running' $job1 'R1 running rollback with retried journal delete'
        Assert-True (-not $run1.JournalExists) 'R1 running second journal delete after complete rollback removes it'
        Assert-True ($run1.JobResult.error -match '已回滚|已还原') "R1 running rollback-success message says rolled back (got: $($run1.JobResult.error))"
        Assert-True ($run1.JobResult.error -notmatch '回滚失败|回滚到旧缓存布局失败|清理失败') 'R1 running rollback-success message must not claim failure'
        $newEv1 = Get-T6EventData $run1 'new-file'
        Assert-True ($newEv1.Count -eq 2 -and [int64]$newEv1[0].bytes -eq [int64]$targetLayout.FileBytes -and [int64]$newEv1[1].bytes -eq [int64]$oldLayout.FileBytes -and [string]$newEv1[1].drive -eq 'G') 'R1 running rollback rebuilds old file on G:'
        $op1 = Get-T6EventData $run1 'open-l2'
        Assert-True ($op1.Count -ge 2 -and [string]$op1[$op1.Count - 1].path -eq '\??\G:\blockcache.bin') 'R1 running rollback reopens old G cache file'

        $job2 = 'job-r1-run-jdel-stuck'
        $run2 = Invoke-T6ResizeCase -CaseName 'r1-run-jdel-stuck' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_JOURNAL_DELETE_INDEX = '1,2' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $job2) -JobId $job2
        Assert-T6JobFailed $run2 'R1 running rollback succeeds but journal cleanup still fails'
        Assert-T6StateCore $run2.State $oldLayout 'running' $job2 'R1 running rollback complete with stuck journal'
        Assert-True ($run2.JournalExists) 'R1 running stuck journal remains after successful rollback'
        Assert-True ($run2.JobResult.error -match '已回滚到旧容量') 'R1 running stuck journal confirms rollback to old capacity'
        Assert-True ($run2.JobResult.error -match 'journal 清理失败') 'R1 running stuck journal reports cleanup failure'
        Assert-True ($run2.JobResult.error -match '手工处理|重试 -Recover') 'R1 running stuck journal gives cleanup guidance'
        Assert-True ($run2.JobResult.error -notmatch '回滚失败|回滚到旧缓存布局失败') 'R1 running stuck journal must not misreport rollback failure'
    }

    Check 'T6 R1 non-admin and running stop failure leave file and state untouched' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $job1 = 'job-r1-not-admin'
        $run1 = Invoke-T6ResizeCase -CaseName 'r1-not-admin' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_NOT_ADMIN = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $job1) -JobId $job1
        Assert-T6JobFailed $run1 'R1 non-admin rejection'
        Assert-T6NoMutations $run1 'R1 non-admin rejection'
        Assert-True (-not $run1.JournalExists) 'R1 non-admin rejection leaves no journal'
        Assert-True ($run1.JobResult.error -match '管理员') "R1 non-admin error mentions administrator (got: $($run1.JobResult.error))"
        Assert-T6StateCore $run1.State $oldLayout 'running' 'job-old' 'R1 non-admin rejection'

        $job2 = 'job-r1-stop-fail'
        $run2 = Invoke-T6ResizeCase -CaseName 'r1-run-stop-fail' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_STOP = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $job2) -JobId $job2
        Assert-T6JobFailed $run2 'R1 running stop failure'
        Assert-T6StateCore $run2.State $oldLayout 'running' 'job-old' 'R1 running stop failure keeps old state'
        Assert-True (-not $run2.JournalExists) 'R1 running stop failure removes newly written journal'
        Assert-True ($run2.JobResult.error -match '无法停止|未修改') "R1 stop failure error explains abort (got: $($run2.JobResult.error))"
        Assert-True ((Get-T6EventData $run2 'journal-write').Count -ge 1 -and (Get-T6EventData $run2 'journal-delete').Count -ge 1) 'R1 stop failure writes then removes journal'
        Assert-True ((Get-T6EventIndex $run2 'stop-l2') -ge 0) 'R1 stop failure attempted stopping L2'
        foreach ($mut in @('file-delete','new-file','attach','open-l2','close-l2','set-state')) {
            Assert-True ((Get-T6EventIndex $run2 $mut) -lt 0) "R1 running stop failure must not perform $mut"
        }
    }

    Check 'T6 R1 old-file delete failure keeps intact file and rolls back running cache' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $jobId = 'job-r1-del-fail'
        $run = Invoke-T6ResizeCase -CaseName 'r1-del-fail' -State (New-T6ResizeState -Status 'running') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_DELETE = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $jobId) -JobId $jobId
        Assert-T6JobFailed $run 'R1 delete old file failure'
        Assert-T6StateCore $run.State $oldLayout 'running' $jobId 'R1 delete failure restores old state'
        Assert-True (-not $run.JournalExists) 'R1 delete failure with intact old file completes rollback and removes journal'
        Assert-True ($run.JobResult.error -match '已回滚|已还原') "R1 delete failure message says rolled back (got: $($run.JobResult.error))"
        Assert-True ($run.JobResult.error -notmatch '回滚失败|回滚到旧缓存布局失败') 'R1 delete failure rollback is not reported as failed'
        Assert-True ((Get-T6EventData $run 'file-delete').Count -eq 1) 'R1 intact old file is not deleted or recreated again'
        Assert-True ((Get-T6EventData $run 'new-file').Count -eq 0) 'R1 intact old file avoids New-BcL2File during rollback'
        Assert-True ((Get-T6EventData $run 'stop-l2').Count -eq 1) 'R1 old L2 was stopped before failed delete'
        Assert-True ((Get-T6EventData $run 'attach').Count -eq 1 -and (Get-T6EventData $run 'open-l2').Count -eq 1 -and (Get-T6EventData $run 'wait-ready').Count -eq 1) 'R1 rollback reopens the intact old cache file'
    }

    Check 'T6 R1 Set-BcState failure rolls back and write-back failure is reported honestly' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 40)
        $job1 = 'job-r1-setstate-fail'
        $run1 = Invoke-T6ResizeCase -CaseName 'r1-setstate-fail' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_SET_STATE_INDEX = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', $job1) -JobId $job1
        Assert-T6JobFailed $run1 'R1 commit Set-BcState failure'
        Assert-T6StateCore $run1.State $oldLayout 'stopped' $job1 'R1 commit state failure rolls back old state'
        Assert-True (-not $run1.JournalExists) 'R1 fully rolled back state failure removes journal'
        Assert-True ($run1.JobResult.error -match '已回滚|已还原') "R1 state failure rollback message says rolled back (got: $($run1.JobResult.error))"
        Assert-True ($run1.JobResult.error -notmatch '回滚失败|旧配置状态未改动') 'R1 state failure rollback is reported as successful'
        $newEv = Get-T6EventData $run1 'new-file'
        Assert-True ($newEv.Count -eq 2 -and [int64]$newEv[0].bytes -eq [int64]$targetLayout.FileBytes -and [int64]$newEv[1].bytes -eq [int64]$oldLayout.FileBytes) 'R1 state failure rebuilds old file from new target file'
        $stateEv = Get-T6EventData $run1 'set-state'
        Assert-True ($stateEv.Count -eq 2 -and [int64]$stateEv[0].cacheDataBytes -eq [int64]$targetLayout.DataBytes -and [int64]$stateEv[1].cacheDataBytes -eq [int64]$oldLayout.DataBytes) 'R1 state failure writes target then old state'

        $job2 = 'job-r1-setstate-allfail'
        $run2 = Invoke-T6ResizeCase -CaseName 'r1-setstate-allfail' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -EnvVars @{ BC_T6_FAIL_SET_STATE = '1' } -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', $job2) -JobId $job2
        Assert-T6JobFailed $run2 'R1 commit and rollback state write failures'
        Assert-True ($run2.JournalExists) 'R1 state write-back failure keeps journal'
        Assert-True ($run2.JobResult.error -match 'state 可能仍指向新容量') "R1 state write-back failure warns state may point to new capacity (got: $($run2.JobResult.error))"
        Assert-True ($run2.JobResult.error -notmatch '旧配置状态未改动|旧配置状态已还原') 'R1 state write-back failure must not claim old state restored/untouched'
        Assert-True ((Get-T6EventData $run2 'set-state').Count -eq 2) 'R1 state write-back was attempted independently of file rebuild'
        $newEv2 = Get-T6EventData $run2 'new-file'
        Assert-True ($newEv2.Count -eq 2 -and [int64]$newEv2[1].bytes -eq [int64]$oldLayout.FileBytes) 'R1 file rollback still occurs even when state write-back fails'
    }

    Check 'T6 R1 legacy v2 state adjusts normally and -Recover restores with v3 fields' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $v2 = New-T6ResizeState -Status 'running' -JobId 'job-old'
        $v2.PSObject.Properties.Remove('cacheLayoutVersion')
        $v2.PSObject.Properties.Remove('cacheIndexBytes')
        $job1 = 'job-r1-v2-adjust'
        $run1 = Invoke-T6ResizeCase -CaseName 'r1-v2-adjust' -State $v2 -FileBytes ([string]$oldLayout.FileBytes) -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $job1) -JobId $job1
        Assert-T6JobSucceeded $run1 $targetLayout 'R1 legacy v2 adjust'
        Assert-T6StateCore $run1.State $targetLayout 'running' $job1 'R1 legacy v2 adjust writes v3 fields'
        Assert-True ([int]$run1.State.cacheLayoutVersion -eq 3 -and [int64]$run1.State.cacheIndexBytes -eq [int64]$targetLayout.IndexBytes) 'R1 adjusted v2 state gains cacheLayoutVersion/cacheIndexBytes'
        Assert-True (-not $run1.JournalExists) 'R1 legacy adjust removes journal'

        $v2b = New-T6ResizeState -Status 'running' -JobId 'job-old'
        $v2b.PSObject.Properties.Remove('cacheLayoutVersion')
        $v2b.PSObject.Properties.Remove('cacheIndexBytes')
        $j = New-T6ResizeJournal -OldState $v2b -OldLayout $oldLayout -Target $targetLayout -JobId 'journal-r1-v2' -Phase 'opening'
        $job2 = 'job-r1-v2-recover'
        $run2 = Invoke-T6ResizeCase -CaseName 'r1-v2-recover' -State $v2b -FileBytes ([string]$targetLayout.FileBytes) -Journal $j -EnvVars @{ BC_T6_INITIAL_READY = '1' } -ChildArgs @('-Recover', '-JobId', $job2) -JobId $job2
        Assert-T6JobSucceeded $run2 $oldLayout 'R1 legacy v2 recover'
        Assert-T6StateCore $run2.State $oldLayout 'running' $job2 'R1 legacy v2 recover restores v3 fields'
        Assert-True ([int]$run2.State.cacheLayoutVersion -eq 3 -and [int64]$run2.State.cacheIndexBytes -eq [int64]$oldLayout.IndexBytes) 'R1 recovered v2 state gains cacheLayoutVersion/cacheIndexBytes'
        Assert-True (-not $run2.JournalExists) 'R1 legacy recover removes journal'
    }

    Check 'T6 R1 -Recover running mode keeps original journal when current L2 cannot be stopped' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $oldState = New-T6ResizeState -Status 'running' -JobId 'job-old'
        $j = New-T6ResizeJournal -OldState $oldState -OldLayout $oldLayout -Target $targetLayout -JobId 'journal-r1-rec-stop-fail' -Phase 'opening'
        $jobId = 'job-r1-rec-stop-fail'
        $run = Invoke-T6ResizeCase -CaseName 'r1-rec-stop-fail' -State $oldState -FileBytes ([string]$targetLayout.FileBytes) -Journal $j -EnvVars @{ BC_T6_INITIAL_READY = '1'; BC_T6_FAIL_STOP = '1' } -ChildArgs @('-Recover', '-JobId', $jobId) -JobId $jobId
        Assert-T6JobFailed $run 'R1 Recover running stop failure'
        Assert-True ($run.JournalExists -and [string]$run.Journal.jobId -eq 'journal-r1-rec-stop-fail') 'R1 Recover stop failure preserves original journal'
        Assert-True ($run.JobResult.error -match '无法停止当前.*L2|无法停止') "R1 Recover stop failure error mentions stop failure (got: $($run.JobResult.error))"
        Assert-True ((Get-T6EventIndex $run 'stop-l2') -ge 0) 'R1 Recover stop failure attempted Stop-BcL2ViaChild'
        foreach ($mut in @('file-delete','new-file','attach','open-l2','wait-ready','close-l2','set-state','journal-write','journal-delete')) {
            Assert-True ((Get-T6EventIndex $run $mut) -lt 0) "R1 Recover stop failure must not perform $mut"
        }
        Assert-T6StateCore $run.State $oldLayout 'running' 'job-old' 'R1 Recover stop failure keeps old state'
    }

    Check 'T6 R1 state status whitespace is normalized for allowed checks, dispatch and -Recover' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $target48 = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 48)
        $job1 = 'job-r1-ws-running'
        $run1 = Invoke-T6ResizeCase -CaseName 'r1-ws-running' -State (New-T6ResizeState -Status 'running ') -FileBytes ([string]$oldLayout.FileBytes) -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 48), '-JobId', $job1) -JobId $job1
        Assert-T6JobSucceeded $run1 $target48 'R1 running status with trailing space'
        Assert-T6StateCore $run1.State $target48 'running' $job1 'R1 normalized running status'
        Assert-True ((Get-T6EventIndex $run1 'stop-l2') -ge 0 -and (Get-T6EventIndex $run1 'open-l2') -ge 0) 'R1 trailing-space running state takes running mode instead of stopped mode'

        $target40 = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 40)
        $job2 = 'job-r1-ws-stopped'
        $run2 = Invoke-T6ResizeCase -CaseName 'r1-ws-stopped' -State (New-T6ResizeState -Status 'stopped ') -FileBytes ([string]$oldLayout.FileBytes) -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40), '-JobId', $job2) -JobId $job2
        Assert-T6JobSucceeded $run2 $target40 'R1 stopped status with trailing space'
        Assert-T6StateCore $run2.State $target40 'stopped' $job2 'R1 normalized stopped status'
        Assert-True ((Get-T6EventIndex $run2 'stop-l2') -lt 0) 'R1 trailing-space stopped state must not try stopping L2'

        $wsOld = New-T6ResizeState -Status 'running ' -JobId 'job-old'
        $j = New-T6ResizeJournal -OldState $wsOld -OldLayout $oldLayout -Target $target48 -JobId 'journal-r1-ws-recover' -Phase 'opening'
        $job3 = 'job-r1-ws-recover'
        $run3 = Invoke-T6ResizeCase -CaseName 'r1-ws-recover' -State $wsOld -FileBytes ([string]$target48.FileBytes) -Journal $j -EnvVars @{ BC_T6_INITIAL_READY = '1' } -ChildArgs @('-Recover', '-JobId', $job3) -JobId $job3
        Assert-T6JobSucceeded $run3 $oldLayout 'R1 Recover with normalized running oldState'
        Assert-T6StateCore $run3.State $oldLayout 'running' $job3 'R1 Recover normalized running oldState'
        Assert-True ((Get-T6EventIndex $run3 'stop-l2') -ge 0 -and (Get-T6EventIndex $run3 'attach') -ge 0) 'R1 Recover trailing-space running oldState takes running recovery'
    }

    Check 'T6 R1 resize without JobId generates one bare guid for state, result and log files' {
        $oldLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 32)
        $targetLayout = Get-BcLayoutForDataBytes -DataBytes ([int64]$GiB * 40)
        $run = Invoke-T6ResizeCase -CaseName 'r1-auto-jobid' -State (New-T6ResizeState -Status 'stopped') -FileBytes ([string]$oldLayout.FileBytes) -ChildArgs @('-CacheBytes', [string]([int64]$GiB * 40)) -JobId ''
        Assert-T6JobSucceeded $run $targetLayout 'R1 automatic JobId'
        $generated = [string]$run.JobResult.jobId
        Assert-True ($generated -match '^[0-9a-f]{32}$') "R1 auto JobId must be a bare guid (got '$generated')"
        Assert-True ($generated -notmatch '^job-') 'R1 auto JobId must not include job- prefix'
        Assert-True ($run.JobFiles.Count -eq 1 -and $run.JobFiles[0] -eq ('job-' + $generated + '.json')) "R1 auto result file must be job-<guid>.json (got: $($run.JobFiles -join ','))"
        Assert-True ($run.JobFiles[0] -notmatch '^job-job-') 'R1 auto result file must not have double job prefix'
        Assert-True ([string]$run.State.jobId -eq $generated) 'R1 auto JobId stored in state matches result jobId'
        $autoLog = Join-Path $run.Base ('BlockCache\jobs\job-' + $generated + '.log')
        Assert-True (Test-Path -LiteralPath $autoLog) "R1 auto JobId log is locatable at jobs\\job-<guid>.log (expected $autoLog)"
    }

    # ---- T7 R4 follow-up: runtime checks for truthful rollback guidance and fail-closed journal parsing ----
    Check 'T6 follow-up Read-BcResizeJournal rejects non-object JSON and interrupted detection fails closed' {
        $parsePath = Join-Path $tempRoot 't7-resize-journal-parse.json'
        $nonObjects = @('null', 'false', 'true', '0', '42', '3.14', '"text"', '[]', '[1,2]', '[{"jobId":"live-resize","version":1}]')
        foreach ($raw in $nonObjects) {
            [IO.File]::WriteAllText($parsePath, $raw, (New-Object Text.UTF8Encoding($false)))
            $threw = $false
            $msg = ''
            try { $null = Read-BcResizeJournal -Path $parsePath } catch { $threw = $true; $msg = [string]$_.Exception.Message }
            Assert-True $threw "non-object journal ($raw) must throw"
            Assert-True ($msg -match '[\u4e00-\u9fff]' -and $msg -match 'journal|调整容量') "non-object journal ($raw) error must be a Chinese journal error, got '$msg'"
        }
        [IO.File]::WriteAllText($parsePath, '{}', (New-Object Text.UTF8Encoding($false)))
        $emptyObj = Read-BcResizeJournal -Path $parsePath
        Assert-True ($emptyObj -is [pscustomobject]) 'empty JSON object journal must remain readable as an object'
        [IO.File]::WriteAllText($parsePath, ' {"jobId":"abc","version":1} ', (New-Object Text.UTF8Encoding($false)))
        $validObj = Read-BcResizeJournal -Path $parsePath
        Assert-True ($validObj -is [pscustomobject] -and [string]$validObj.jobId -eq 'abc') 'valid JSON object journal with surrounding whitespace must remain readable'

        $journalPath = Get-BcResizeJournalPath
        $hadJournal = Test-Path -LiteralPath $journalPath
        $oldJournalBytes = if ($hadJournal) { [IO.File]::ReadAllBytes($journalPath) } else { $null }
        try {
            foreach ($raw in @('null', '[]', '[{"jobId":"live-resize","version":1}]')) {
                $journalDir = Split-Path -Parent $journalPath
                if (-not (Test-Path -LiteralPath $journalDir)) { [void][IO.Directory]::CreateDirectory($journalDir) }
                [IO.File]::WriteAllText($journalPath, $raw, (New-Object Text.UTF8Encoding($false)))
                Assert-True ((Test-BcResizeJournalInterrupted) -eq $true) "non-object journal ($raw) must be reported as interrupted, never active/absent"
            }
        } finally {
            if ($hadJournal) { [IO.File]::WriteAllBytes($journalPath, $oldJournalBytes) }
            elseif (Test-Path -LiteralPath $journalPath) { Remove-Item -LiteralPath $journalPath -Force -ErrorAction SilentlyContinue }
        }
    }

    Check 'T7 update-driver rollback failure guidance reflects real backup file state at runtime' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $tries = @($ast.FindAll({ param($n) ($n -is [System.Management.Automation.Language.TryStatementAst]) -and ($null -ne $n.Finally) -and ($n.CatchClauses.Count -gt 0) }, $true))
        Assert-True ($tries.Count -ge 1) 'main try/catch/finally not found'
        $catchAst = $tries[0].CatchClauses[0].Body
        $driverGuard = @($catchAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.IfStatementAst] }, $true) | Where-Object { $_.Clauses[0].Item1.Extent.Text -match '\$driverTouched\s+-and\s+-not\s+\$driverRollbackOk' })
        Assert-True ($driverGuard.Count -eq 1) "driver rollback failure guard count=$($driverGuard.Count)"
        $branchPath = Join-Path $tempRoot 't7-driver-guard.ps1'
        $harnessPath = Join-Path $tempRoot 't7-driver-guard-harness.ps1'
        [IO.File]::WriteAllText($branchPath, $driverGuard[0].Extent.Text, (New-Object Text.UTF8Encoding($true)))
        $harnessText = @'
param([string]$BranchPath, [string]$BackupPath, [string]$OldHash, [string]$HadOld, [string]$SafeMode, [string]$EventsPath)
$ErrorActionPreference = 'Stop'
$script:T7Events = $EventsPath
$script:T7SafeMode = $SafeMode
function Add-T7Event([string]$Name, $Data) {
    $o = [ordered]@{ ev = $Name }
    if ($null -ne $Data) {
        foreach ($k in @($Data.Keys)) { $o[$k] = $Data[$k] }
    }
    $line = (([pscustomobject]$o) | ConvertTo-Json -Compress -Depth 8) + "`n"
    [IO.File]::AppendAllText($script:T7Events, $line, (New-Object Text.UTF8Encoding($false)))
}
function Write-BcLog { param([string]$Message) }
function Write-BcSafeParameters { Add-T7Event 'safe-write' $null }
function Get-BcParameters {
    Add-T7Event 'params-read' $null
    if ($script:T7SafeMode -ne 'ok') { return [pscustomobject]@{ Disabled = 0; AutoAttach = 1 } }
    return [pscustomobject]@{ Disabled = 1; AutoAttach = 0 }
}
function Set-BcState {
    param($State)
    Add-T7Event 'set-state' ([ordered]@{ status = [string]$State.status; lastError = [string]$State.lastError })
}
function Write-BcJobResult {
    param($JobId, $Result)
    $stateStatus = ''; $stateLastError = ''
    if ($null -ne $Result.PSObject.Properties['state'] -and $Result.state) {
        $stateStatus = [string]$Result.state.status
        $stateLastError = [string]$Result.state.lastError
    }
    Add-T7Event 'job-result' ([ordered]@{
        ok = [bool]$Result.ok
        message = [string]$Result.message
        rebootRequired = [bool]$Result.rebootRequired
        version = [string]$Result.version
        stateStatus = $stateStatus
        stateLastError = $stateLastError
    })
}
$JobId = 't7stub'
$driverTouched = $true
$driverRollbackOk = $false
$hadOldDriver = ($HadOld -eq 'true')
$backupPath = if ([string]::IsNullOrEmpty($BackupPath)) { $null } else { $BackupPath }
$oldDriverHash = if ($OldHash -eq '__EMPTY_HASH__') { '' } else { $OldHash }
$msg = '原始失败'
$state = [pscustomobject]@{ status = 'running'; lastError = '' }
$result = [ordered]@{ ok = $true; message = ''; rebootRequired = $false; version = '' }
$branchText = [IO.File]::ReadAllText($BranchPath, [Text.Encoding]::UTF8)
$sb = [scriptblock]::Create($branchText)
& $sb
Add-T7Event 'returned' $null
exit 0
'@
        [IO.File]::WriteAllText($harnessPath, ($harnessText -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding($true)))
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $fixtureDir = Join-Path $tempRoot 't7-driver-guidance'
        [void][IO.Directory]::CreateDirectory($fixtureDir)
        $oldPath = Join-Path $fixtureDir 'expected-old.sys'
        [IO.File]::WriteAllBytes($oldPath, [Text.Encoding]::ASCII.GetBytes('original-old-driver-bytes'))
        $oldHash = (Get-FileHash -LiteralPath $oldPath -Algorithm SHA256).Hash.ToUpperInvariant()
        $verifiedPath = Join-Path $fixtureDir 'blockcache.sys.old-verified'
        [IO.File]::WriteAllBytes($verifiedPath, [IO.File]::ReadAllBytes($oldPath))
        $missingPath = Join-Path $fixtureDir 'blockcache.sys.old-missing'
        if (Test-Path -LiteralPath $missingPath) { Remove-Item -LiteralPath $missingPath -Recurse -Force }
        $mismatchPath = Join-Path $fixtureDir 'blockcache.sys.old-mismatch'
        [IO.File]::WriteAllBytes($mismatchPath, [Text.Encoding]::ASCII.GetBytes('tampered-different-bytes'))
        $directoryPath = Join-Path $fixtureDir 'blockcache.sys.old-directory'
        [void][IO.Directory]::CreateDirectory($directoryPath)
        $notExpectedPath = Join-Path $fixtureDir 'blockcache.sys.old-not-expected'
        if (Test-Path -LiteralPath $notExpectedPath) { Remove-Item -LiteralPath $notExpectedPath -Recurse -Force }
        function Invoke-T7DriverGuard([string]$caseName, [string]$backupPathValue, [string]$hashValue, [string]$hadOldValue, [string]$safeModeValue) {
            $eventsPath = Join-Path $fixtureDir ($caseName + '.jsonl')
            if (Test-Path -LiteralPath $eventsPath) { Remove-Item -LiteralPath $eventsPath -Force }
            $hashArg = if ([string]::IsNullOrEmpty($hashValue)) { '__EMPTY_HASH__' } else { $hashValue }
            $out = @(& $psExe -NoProfile -ExecutionPolicy Bypass -File $harnessPath -BranchPath $branchPath -BackupPath $backupPathValue -OldHash $hashArg -HadOld $hadOldValue -SafeMode $safeModeValue -EventsPath $eventsPath 2>&1)
            $code = $LASTEXITCODE
            $events = @()
            if (Test-Path -LiteralPath $eventsPath) {
                $events = @([IO.File]::ReadAllLines($eventsPath, [Text.Encoding]::UTF8) | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
            }
            return [pscustomobject]@{ Name = $caseName; Code = $code; Output = ($out -join "`n"); Events = $events }
        }
        function Assert-T7GuardFailure($run, [string]$label) {
            Assert-True ($run.Code -eq 1) "$label stub exit=$($run.Code), expected 1; output=$($run.Output)"
            $job = @($run.Events | Where-Object { $_.ev -eq 'job-result' })
            $st = @($run.Events | Where-Object { $_.ev -eq 'set-state' })
            Assert-True ($job.Count -eq 1 -and $st.Count -eq 1) "$label stub must write state and job result once"
            $j = $job[0]; $s = $st[0]
            Assert-True ($s.status -eq 'failed' -and $j.stateStatus -eq 'failed') "$label must keep state failed"
            Assert-True ($j.ok -eq $false -and $j.rebootRequired -eq $true -and $j.version -eq '') "$label failure flags wrong"
            Assert-True ([string]$j.message -match '^原始失败。') "$label message must retain original error"
            Assert-True ($j.stateLastError -eq $s.lastError) "$label job result must carry the persisted state.lastError"
            Assert-True ([string]$s.lastError -match '^原始失败；' -and [string]$j.message -match '^原始失败。') "$label both messages must retain the original error with their existing separators"
            $stateGuidance = ([string]$s.lastError).Substring('原始失败；'.Length)
            $resultGuidance = ([string]$j.message).Substring('原始失败。'.Length)
            Assert-True ($stateGuidance -eq $resultGuidance) "$label state.lastError and result.message must carry identical rollback guidance"
            return $j
        }

        $backupRetentionClaims = '仍完好保留|请勿删除该备份|已保留旧驱动备份|并保留旧驱动备份'
        $run = Invoke-T7DriverGuard 'verified-ok' $verifiedPath $oldHash 'true' 'ok'
        $j = Assert-T7GuardFailure $run 'verified-ok'
        Assert-True ([string]$j.message -match '已校验旧驱动备份仍完好保留在：') "verified backup must be explicitly confirmed intact: $($j.message)"
        Assert-True (([string]$j.message).Contains($verifiedPath)) 'verified backup guidance must name the actual retained backup path'
        Assert-True ([string]$j.message -match '请勿删除该备份') 'verified backup must carry a preserve warning'
        Assert-True ([string]$j.message -notmatch '未检测到旧驱动备份文件|备份缺失|不存在旧驱动备份') 'verified backup must not be reported missing or not expected'
        Assert-True ([string]$j.message -match '已重新写入并确认安全禁用参数（服务不会自动启动）') 'verified-ok must still report confirmed safe parameters'

        $run = Invoke-T7DriverGuard 'verified-bad' $verifiedPath $oldHash 'true' 'bad'
        $j = Assert-T7GuardFailure $run 'verified-bad'
        Assert-True ([string]$j.message -match '已校验旧驱动备份仍完好保留在：' -and ([string]$j.message).Contains($verifiedPath) -and [string]$j.message -match '请勿删除该备份') 'verified-bad must retain truthful backup report'
        Assert-True ([string]$j.message -match '且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载') 'verified-bad must disclose unsafe parameters'
        Assert-True ([string]$j.message -match '手动将服务启动类型设为禁用并关闭自动挂载') 'verified-bad must give manual disable steps'

        $run = Invoke-T7DriverGuard 'missing-ok' $missingPath $oldHash 'true' 'ok'
        $j = Assert-T7GuardFailure $run 'missing-ok'
        Assert-True ([string]$j.message -match '未检测到旧驱动备份文件') "missing backup must be reported absent: $($j.message)"
        Assert-True (([string]$j.message).Contains($missingPath)) 'missing backup must name the expected backup path'
        Assert-True ([string]$j.message -match '备份缺失') 'missing backup must explicitly say the backup is missing'
        Assert-True ([string]$j.message -notmatch $backupRetentionClaims) 'missing backup must never claim a backup is retained or tell the user to preserve it'
        Assert-True ([string]$j.message -match '已重新写入并确认安全禁用参数（服务不会自动启动）') 'missing-ok must still report confirmed safe parameters'

        $run = Invoke-T7DriverGuard 'missing-bad' $missingPath $oldHash 'true' 'bad'
        $j = Assert-T7GuardFailure $run 'missing-bad'
        Assert-True ([string]$j.message -match '未检测到旧驱动备份文件' -and ([string]$j.message).Contains($missingPath) -and [string]$j.message -match '备份缺失') 'missing-bad must disclose missing backup'
        Assert-True ([string]$j.message -notmatch $backupRetentionClaims) 'missing-bad must not claim a retained backup'
        Assert-True ([string]$j.message -match '且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载' -and [string]$j.message -match '手动将服务启动类型设为禁用并关闭自动挂载') 'missing-bad must disclose unsafe parameters and manual steps'

        $run = Invoke-T7DriverGuard 'mismatch-ok' $mismatchPath $oldHash 'true' 'ok'
        $j = Assert-T7GuardFailure $run 'mismatch-ok'
        Assert-True ([string]$j.message -match '不是原旧驱动的完好备份' -and [string]$j.message -match '哈希不一致') "mismatched backup must be rejected as a valid old backup: $($j.message)"
        Assert-True (([string]$j.message).Contains($mismatchPath)) 'mismatched backup must name the inspected path'
        Assert-True ([string]$j.message -notmatch $backupRetentionClaims) 'mismatched backup must never be presented as intact retained backup'
        Assert-True ([string]$j.message -match '已重新写入并确认安全禁用参数（服务不会自动启动）') 'mismatch-ok must still report confirmed safe parameters'

        $run = Invoke-T7DriverGuard 'unreadable-ok' $directoryPath $oldHash 'true' 'ok'
        $j = Assert-T7GuardFailure $run 'unreadable-ok'
        Assert-True ([string]$j.message -match '无法读取或校验旧驱动备份') "unreadable backup must be reported unverified: $($j.message)"
        Assert-True (([string]$j.message).Contains($directoryPath)) 'unreadable backup must name the inspected path'
        Assert-True ([string]$j.message -notmatch $backupRetentionClaims) 'unreadable backup must never be presented as intact retained backup'
        Assert-True ([string]$j.message -match '已重新写入并确认安全禁用参数（服务不会自动启动）') 'unreadable-ok must still report confirmed safe parameters'

        $run = Invoke-T7DriverGuard 'no-old-ok' $notExpectedPath '' 'false' 'ok'
        $j = Assert-T7GuardFailure $run 'no-old-ok'
        Assert-True ([string]$j.message -match '本次更新前没有旧驱动文件') "no-old-driver must state no old driver existed: $($j.message)"
        Assert-True ([string]$j.message -match '不存在旧驱动备份，也无需保留或回滚旧驱动') 'no-old-driver must say no backup exists or is needed'
        Assert-True (-not ([string]$j.message).Contains($notExpectedPath) -and [string]$j.message -notmatch '请勿删除该备份|已保留旧驱动备份|仍完好保留|备份缺失') 'no-old-driver must not mention a backup path or ask to preserve a nonexistent backup'
        Assert-True ([string]$j.message -match '已重新写入并确认安全禁用参数（服务不会自动启动）') 'no-old-ok must still report confirmed safe parameters'

        $run = Invoke-T7DriverGuard 'no-old-bad' $notExpectedPath '' 'false' 'bad'
        $j = Assert-T7GuardFailure $run 'no-old-bad'
        Assert-True ([string]$j.message -match '本次更新前没有旧驱动文件' -and [string]$j.message -match '不存在旧驱动备份，也无需保留或回滚旧驱动') 'no-old-bad must state no old driver backup existed'
        Assert-True (-not ([string]$j.message).Contains($notExpectedPath) -and [string]$j.message -notmatch '请勿删除该备份|已保留旧驱动备份|仍完好保留|备份缺失') 'no-old-bad must not mention a backup path or ask to preserve a nonexistent backup'
        Assert-True ([string]$j.message -match '且重新写入安全禁用参数失败，当前配置可能仍启用旧自动挂载' -and [string]$j.message -match '手动将服务启动类型设为禁用并关闭自动挂载') 'no-old-bad must disclose unsafe parameters and manual steps'
    }

    # T7 / v3 capacity state schema regressions. Previously passed checks above
    # are intentionally left unchanged.
    Check 'T7 regression: New-BcState defines v3 capacity fields' {
        $s = New-BcState
        foreach ($name in @('cacheLayoutVersion','cacheIndexBytes','cacheDataOffset')) {
            Assert-True ($null -ne $s.PSObject.Properties[$name]) "New-BcState missing $name"
        }
        Assert-True ($s.cacheLayoutVersion -eq 0) "cacheLayoutVersion default=$($s.cacheLayoutVersion)"
        Assert-True ($s.cacheIndexBytes -is [int64] -and $s.cacheIndexBytes -eq 0) "cacheIndexBytes default=$($s.cacheIndexBytes) type=$($s.cacheIndexBytes.GetType().FullName)"
        Assert-True ($s.cacheDataOffset -is [int64] -and $s.cacheDataOffset -eq 0) "cacheDataOffset default=$($s.cacheDataOffset) type=$($s.cacheDataOffset.GetType().FullName)"
    }
    Check 'T7 regression: v3 capacity fields assign and roundtrip' {
        $s = New-BcState
        $s.status = 'running'
        $s.cacheLayoutVersion = 3
        $s.cacheIndexBytes = [int64]123
        $s.cacheDataOffset = [int64]456
        Assert-True ($s.cacheLayoutVersion -eq 3 -and $s.cacheIndexBytes -eq 123 -and $s.cacheDataOffset -eq 456) 'in-memory v3 fields wrong'
        Set-BcState $s
        $loaded = Get-BcState
        Assert-True ($null -ne $loaded) 'state did not roundtrip'
        Assert-True ($loaded.cacheLayoutVersion -eq 3) "roundtrip cacheLayoutVersion=$($loaded.cacheLayoutVersion)"
        Assert-True ($loaded.cacheIndexBytes -eq 123) "roundtrip cacheIndexBytes=$($loaded.cacheIndexBytes)"
        Assert-True ($loaded.cacheDataOffset -eq 456) "roundtrip cacheDataOffset=$($loaded.cacheDataOffset)"
    }
    Check 'T7 regression: old v2 state normalizes missing v3 fields' {
        $old = New-BcState
        foreach ($n in @('cacheLayoutVersion','cacheIndexBytes','cacheDataOffset')) {
            if ($null -ne $old.PSObject.Properties[$n]) { $old.PSObject.Properties.Remove($n) }
        }
        $old.status = 'stopped'
        $old.packageVersion = '1.0.2'
        $old.cacheBlocks = 8388608
        Set-BcState $old
        $raw = [IO.File]::ReadAllText((Get-BcStatePath), [Text.Encoding]::UTF8)
        Assert-True ($raw -notmatch 'cacheLayoutVersion|cacheIndexBytes|cacheDataOffset') 'old-state fixture unexpectedly contains v3 fields'
        $loaded = Get-BcState
        Assert-True ($null -ne $loaded) 'old state did not load'
        Assert-True ($loaded.status -eq 'stopped' -and $loaded.cacheBlocks -eq 8388608) 'existing old fields changed'
        foreach ($name in @('cacheLayoutVersion','cacheIndexBytes','cacheDataOffset')) {
            Assert-True ($null -ne $loaded.PSObject.Properties[$name]) "Get-BcState did not normalize $name"
            Assert-True ($loaded.$name -eq 0) "normalized $name=$($loaded.$name)"
        }
        Assert-True ($loaded.cacheIndexBytes -is [int64] -and $loaded.cacheDataOffset -is [int64]) 'normalized offsets must be Int64'
        $loaded.cacheLayoutVersion = 3
        $loaded.cacheIndexBytes = [int64]123
        $loaded.cacheDataOffset = [int64]456
        Set-BcState $loaded
        $again = Get-BcState
        Assert-True ($again.cacheLayoutVersion -eq 3 -and $again.cacheIndexBytes -eq 123 -and $again.cacheDataOffset -eq 456) 'normalized old state did not persist v3 fields'
    }

    # ---------------- T1: UI pure-function model ----------------
    Check 'T1 ui-model: library exists and is loaded' {
        $p = Join-Path $lib 'ui-model.ps1'
        Assert-True (Test-Path -LiteralPath $p) 'missing product\app\lib\ui-model.ps1'
        Assert-True ($null -ne (Get-Command Get-BcDefaultUiSettings -ErrorAction SilentlyContinue)) 'ui-model.ps1 was not dot-sourced'
    }

    Check 'T1 ui-model: GiB text conversion is invariant and strict' {
        $oldCulture = [Threading.Thread]::CurrentThread.CurrentCulture
        try {
            [Threading.Thread]::CurrentThread.CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('de-DE')
            $t = ConvertTo-BcGiBText ([int64]500095254528)
            Assert-True ($t -is [string] -and $t -ceq '465.75') "465.75GiB text='$t'"
            Assert-True ((ConvertTo-BcGiBText ([int64]34359738368)) -eq '32.00') '32GiB text'
            Assert-True ((ConvertTo-BcGiBText ([int64]0)) -eq '0.00') '0GiB text'
            foreach ($pair in @(@('465.75',465.75), @('0.25',0.25), @(' 1 ',1.0), @('1.2',1.2), @('001.50',1.5))) {
                $v = ConvertFrom-BcGiBText $pair[0]
                Assert-True ($null -ne $v) "parse '$($pair[0])' returned null"
                Assert-True ([math]::Abs([double]$v - [double]$pair[1]) -lt 1e-9) "parse '$($pair[0])'=$v"
            }
            foreach ($bad in @('', '   ', '-1', '1.234', 'abc', '1,5', '.5', '5.', '+1', '1e3', '1 2', 'NaN', 'Infinity')) {
                $v = ConvertFrom-BcGiBText $bad
                Assert-True ($null -eq $v) "parse '$bad' should be null, got $v"
            }
            Assert-True ($null -eq (ConvertFrom-BcGiBText $null)) 'null text should parse to null'
        } finally {
            [Threading.Thread]::CurrentThread.CurrentCulture = $oldCulture
        }
    }

    Check 'T1 ui-model: capacity edit state valid, max, dirty and detail' {
        $max = [int64]500095254528
        $cur = [int64]34359738368
        $s = Get-BcCapacityEditState -Text '465.75' -MaxDataBytes $max -CurrentBytes $cur
        Assert-True ($s.Valid -is [bool] -and $s.Valid) "465.75 should be valid: $($s.Error)"
        Assert-True ([string]::IsNullOrEmpty([string]$s.Error)) "valid state error should be empty: $($s.Error)"
        Assert-True ($s.DataBytes -is [int64] -and $s.DataBytes -eq 500095254528) "DataBytes=$($s.DataBytes) type=$($s.DataBytes.GetType().FullName)"
        Assert-True ($null -ne $s.Layout -and $s.Layout.Blocks -eq 122093568) "Layout.Blocks=$($s.Layout.Blocks)"
        Assert-True ($s.ActualGiBText -eq '465.75') "ActualGiBText=$($s.ActualGiBText)"
        Assert-True ($s.MaxGiBText -eq '465.75') "MaxGiBText=$($s.MaxGiBText)"
        Assert-True ($s.RangeText -eq '可用范围 0.25 – 最大 465.75 GiB') "RangeText=$($s.RangeText)"
        $dt = [string]$s.DetailText
        foreach ($needle in @('实际容量','465.75','122093568','1.82','2.73','索引常驻','峰值')) {
            Assert-True ($dt.Contains($needle)) "DetailText missing '$needle': $dt"
        }
        Assert-True ($s.Dirty -is [bool] -and $s.Dirty) '465.75 differs from 32GiB so Dirty should be true'
        Assert-True ($s.IsMax -is [bool] -and $s.IsMax) '465.75 should be IsMax'

        $same = Get-BcCapacityEditState -Text '32.00' -MaxDataBytes $max -CurrentBytes $cur
        Assert-True ($same.Valid -and -not $same.Dirty) "same current capacity should not be dirty (valid=$($same.Valid) dirty=$($same.Dirty) err=$($same.Error))"
        Assert-True (-not $same.IsMax) '32GiB is not max'
        $maxViaText = Get-BcCapacityEditState -Text $s.MaxGiBText -MaxDataBytes $max -CurrentBytes $cur
        Assert-True ($maxViaText.Valid -and $maxViaText.IsMax) 'MaxGiBText input should be valid + IsMax'

        $small = Get-BcCapacityEditState -Text '0.25' -MaxDataBytes $max -CurrentBytes $cur
        Assert-True ($small.Valid) "0.25 should be valid: $($small.Error)"
        Assert-True ($small.Layout.Blocks -eq 65536) "0.25GiB Blocks=$($small.Layout.Blocks)"
        Assert-True ($small.DataBytes -eq 268435456) "0.25GiB DataBytes=$($small.DataBytes)"
        Assert-True ($small.ActualGiBText -eq '0.25') "0.25GiB Actual=$($small.ActualGiBText)"
        Assert-True (-not $small.IsMax -and $small.Dirty) '0.25GiB should be dirty and not max'

        $tiny = Get-BcCapacityEditState -Text '0.24' -MaxDataBytes $max -CurrentBytes $cur
        Assert-True (-not $tiny.Valid -and [string]$tiny.Error -match '[\u4e00-\u9fff]') "0.24 should be invalid with Chinese error: $($tiny.Error)"
        Assert-True ([string]$tiny.Error -match '0\.25') "0.24 error should mention 0.25: $($tiny.Error)"
        Assert-True ($null -eq $tiny.Layout -and $tiny.DataBytes -eq 0 -and -not $tiny.Dirty) 'invalid state should have no layout/bytes/dirty'

        $overMax = Get-BcCapacityEditState -Text '500' -MaxDataBytes $max -CurrentBytes $cur
        Assert-True (-not $overMax.Valid -and [string]$overMax.Error -match '465\.75' -and [string]$overMax.Error -match '[\u4e00-\u9fff]') "500 should exceed max with Chinese error: $($overMax.Error)"
        $huge = Get-BcCapacityEditState -Text '9999' -MaxDataBytes $max -CurrentBytes $cur
        Assert-True (-not $huge.Valid -and [string]$huge.Error -match '[\u4e00-\u9fff]') "9999 should be invalid: $($huge.Error)"
        Assert-True ($overMax.Error -ne $huge.Error) 'over-max and over-1TiB should be distinguishable errors'
        Assert-True ([string]$huge.Error -match '465\.75') "over-1TiB error should also mention the disk maximum: $($huge.Error)"

        foreach ($absurdText in @(('9' * 30), ('9' * 400))) {
            $absurd = Get-BcCapacityEditState -Text $absurdText -MaxDataBytes $max -CurrentBytes $cur
            Assert-True (-not $absurd.Valid -and [string]$absurd.Error -match '[\u4e00-\u9fff]' -and $null -eq $absurd.Layout) 'huge numeric text must be rejected as invalid state, never throw or return a layout'
        }

        $oneTiB = [int64]1099511627776
        $exactMax = Get-BcCapacityEditState -Text '1024' -MaxDataBytes $oneTiB -CurrentBytes $cur
        Assert-True ($exactMax.Valid -and $exactMax.DataBytes -eq $oneTiB -and $exactMax.Layout.Blocks -eq 268435456) "1024GiB at 1TiB max should be valid: $($exactMax.Error)"
        Assert-True ($exactMax.IsMax) '1024GiB at 1TiB max should be IsMax'
        $overTiB = Get-BcCapacityEditState -Text '1024.01' -MaxDataBytes $oneTiB -CurrentBytes $cur
        Assert-True (-not $overTiB.Valid -and [string]$overTiB.Error -match '1 TiB') "1024.01 should exceed 1TiB: $($overTiB.Error)"
        Assert-True ($overTiB.Error -ne $overMax.Error) 'over-1TiB and over-disk-max should be distinct'

        $fmtErrors = @{}
        foreach ($badText in @('', 'abc', '-1', '1.234', '1,5')) {
            $b = Get-BcCapacityEditState -Text $badText -MaxDataBytes $max -CurrentBytes $cur
            Assert-True (-not $b.Valid) "bad text '$badText' should be invalid"
            Assert-True ([string]$b.Error -match '[\u4e00-\u9fff]') "bad text '$badText' should have Chinese error: $($b.Error)"
            $fmtErrors[[string]$b.Error] = $true
        }
        Assert-True (-not $fmtErrors.ContainsKey([string]$overMax.Error)) 'format error should differ from range errors'

        $nonAligned = Get-BcCapacityEditState -Text '0.26' -MaxDataBytes $max -CurrentBytes 0
        Assert-True ($nonAligned.Valid) '0.26 valid'
        Assert-True ($nonAligned.DataBytes -ne $nonAligned.Layout.DataBytes) '0.26 should produce a non-block-aligned request vs layout'
        $dirtyCheck = Get-BcCapacityEditState -Text '0.26' -MaxDataBytes $max -CurrentBytes $nonAligned.Layout.DataBytes
        Assert-True (-not $dirtyCheck.Dirty) 'Dirty must compare actual block-aligned capacity with CurrentBytes'

        $disabled = Get-BcCapacityEditState -Text '465.75' -MaxDataBytes $max -CurrentBytes $cur -Enabled $false
        Assert-True (-not $disabled.Valid) 'disabled state must not be valid for apply'
        Assert-True ([string]::IsNullOrEmpty([string]$disabled.Error)) 'disabled valid-input state leaves Error empty so UI can show status reason'
        Assert-True ($disabled.DataBytes -eq 500095254528 -and $null -ne $disabled.Layout -and ([string]$disabled.DetailText).Contains('1.82')) 'disabled state still reports computed details'
        $disabledBad = Get-BcCapacityEditState -Text 'abc' -MaxDataBytes $max -CurrentBytes $cur -Enabled $false
        Assert-True (-not $disabledBad.Valid -and [string]$disabledBad.Error -match '[\u4e00-\u9fff]') 'disabled state still reports input error'

        foreach ($oddMax in @([int64]500095254528, [int64](500095254528 + 123456789), [int64](500095254528 - 123456789), ([int64]10737418240 + 4096))) {
            $probe = Get-BcCapacityEditState -Text (ConvertTo-BcGiBText $oddMax) -MaxDataBytes $oddMax -CurrentBytes 0
            Assert-True ($probe.Valid -and $probe.IsMax -and $probe.DataBytes -le $oddMax -and $probe.Layout.DataBytes -le $oddMax) "typing displayed max for $oddMax must be valid/max/not exceed max (err=$($probe.Error) max=$($probe.IsMax) data=$($probe.DataBytes))"
        }
    }

    Check 'T1 ui-model: status metadata covers all states' {
        $table = [ordered]@{
            unconfigured = @{ Title='未配置'; Tone='neutral'; Reboot=$false; Busy=$false; Residual=$false }
            residual = @{ Title='检测到残留驱动'; Tone='danger'; Reboot=$false; Busy=$false; Residual=$true }
            installing = @{ Title='安装中'; Tone='accent'; Reboot=$false; Busy=$true; Residual=$false }
            failed = @{ Title='部分安装失败'; Tone='danger'; Reboot=$false; Busy=$false; Residual=$false }
            pending_reboot = @{ Title='等待重启'; Tone='warning'; Reboot=$true; Busy=$false; Residual=$false }
            initializing = @{ Title='初始化中'; Tone='accent'; Reboot=$false; Busy=$true; Residual=$false }
            running = @{ Title='加速运行中'; Tone='success'; Reboot=$false; Busy=$false; Residual=$false }
            stopped_pending_reboot = @{ Title='已停止，待重启'; Tone='warning'; Reboot=$true; Busy=$false; Residual=$false }
            stopped = @{ Title='已停止'; Tone='neutral'; Reboot=$false; Busy=$false; Residual=$false }
            abnormal = @{ Title='异常'; Tone='danger'; Reboot=$false; Busy=$false; Residual=$false }
        }
        foreach ($status in $table.Keys) {
            $exp = $table[$status]
            $m = Get-BcStatusMeta $status
            Assert-True ($null -ne $m) "meta for $status null"
            Assert-True ($m.Title -eq $exp.Title) "$status Title=$($m.Title) expected $($exp.Title)"
            Assert-True ($m.Tone -eq $exp.Tone) "$status Tone=$($m.Tone) expected $($exp.Tone)"
            Assert-True ([string]$m.Message -match '[\u4e00-\u9fff]') "$status Message must be Chinese: $($m.Message)"
            Assert-True ($m.IsRebootPending -is [bool] -and $m.IsRebootPending -eq $exp.Reboot) "$status IsRebootPending=$($m.IsRebootPending)"
            Assert-True ($m.IsBusy -is [bool] -and $m.IsBusy -eq $exp.Busy) "$status IsBusy=$($m.IsBusy)"
            Assert-True ($m.IsResidual -is [bool] -and $m.IsResidual -eq $exp.Residual) "$status IsResidual=$($m.IsResidual)"
        }
        $ab = Get-BcStatusMeta 'abnormal'
        foreach ($unknown in @('mystery', '', $null)) {
            $m = Get-BcStatusMeta $unknown
            Assert-True ($m.Title -eq $ab.Title -and $m.Tone -eq $ab.Tone -and [string]$m.Message -eq [string]$ab.Message) "unknown status '$unknown' should map to abnormal"
            Assert-True ($m.IsRebootPending -eq $ab.IsRebootPending -and $m.IsBusy -eq $ab.IsBusy -and $m.IsResidual -eq $ab.IsResidual) "unknown status '$unknown' flags should match abnormal"
        }
        $trimmed = Get-BcStatusMeta ' RUNNING '
        Assert-True ($trimmed.Title -eq '加速运行中' -and $trimmed.Tone -eq 'success') 'status matching should be trimmed and case-insensitive'
    }

    Check 'T1 ui-model: action matrix per status' {
        $allActions = @('New','EditCapacity','Delete','Cleanup','StartResume','Stop','ClearCache','ResetStats','Reconfigure','RebootNow','RebootLater','RetryInstall','RetryStart','Refresh','Logs','Options')
        $read = @('Refresh','Logs','Options')
        $allowed = @{
            unconfigured = @($read + @('New'))
            residual = @($read + @('Cleanup'))
            installing = @($read)
            failed = @($read + @('Cleanup','RetryInstall'))
            pending_reboot = @($read + @('Delete','RebootNow','RebootLater'))
            initializing = @($read)
            running = @($read + @('EditCapacity','Delete','Stop','ClearCache','ResetStats'))
            stopped_pending_reboot = @($read + @('Delete','RebootNow','RebootLater'))
            stopped = @($read + @('EditCapacity','Delete','StartResume','Reconfigure'))
            abnormal = @($read + @('Delete','RetryStart'))
        }
        foreach ($status in $allowed.Keys) {
            $m = Get-BcAllowedActions $status
            Assert-True ($m -is [hashtable]) "$status actions should be a hashtable, got $($m.GetType().FullName)"
            Assert-True ($m.Count -eq 16) "$status action count=$($m.Count)"
            foreach ($a in $allActions) {
                Assert-True ($m.ContainsKey($a)) "$status missing action $a"
                Assert-True ($m[$a] -is [bool]) "$status action $a must be bool"
                $expect = ($allowed[$status] -contains $a)
                Assert-True ($m[$a] -eq $expect) "$status action $a=$($m[$a]) expected $expect"
                $reason = Get-BcActionDisabledReason $status $a
                if ($expect) {
                    Assert-True ([string]::IsNullOrEmpty([string]$reason)) "$status/$a allowed but reason='$reason'"
                } else {
                    Assert-True (-not [string]::IsNullOrEmpty([string]$reason)) "$status/$a disabled but reason empty"
                    Assert-True ([string]$reason -match '[\u4e00-\u9fff]') "$status/$a reason must be Chinese: $reason"
                }
            }
        }
        $bogus = Get-BcAllowedActions 'bogus'
        $abnormalMatrix = Get-BcAllowedActions 'abnormal'
        foreach ($a in $allActions) { Assert-True ($bogus[$a] -eq $abnormalMatrix[$a]) "unknown status action $a should match abnormal" }
        Assert-True ([string](Get-BcActionDisabledReason 'pending_reboot' 'EditCapacity') -match '重启') 'pending_reboot EditCapacity reason should mention restart'
        Assert-True ([string](Get-BcActionDisabledReason 'running' 'New') -match '一个缓存任务') 'running New reason should mention single task limit'
        Assert-True (-not [string]::IsNullOrEmpty([string](Get-BcActionDisabledReason 'running' 'NoSuchAction'))) 'unknown action should have a reason'
        $m1 = Get-BcAllowedActions 'running'; $m1['New'] = $true
        Assert-True (-not (Get-BcAllowedActions 'running')['New']) 'action matrix must be a fresh hashtable per call'
        $upper = Get-BcAllowedActions 'RUNNING'
        Assert-True ($upper['Stop'] -and -not $upper['New']) 'status matching should be case-insensitive'
    }

    Check 'T1 ui-model: sample derived happy path' {
        $prev = [pscustomobject]@{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=200; ReadHitCount=180; L2ReadCount=1000; L2WriteCount=500 }
        $cur = [pscustomobject]@{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=300; ReadHitCount=280; L2ReadCount=1200; L2WriteCount=600 }
        $d = Get-BcSampleDerived -Prev $prev -Cur $cur -ElapsedSeconds 2
        Assert-True ($d.Gap -is [bool] -and -not $d.Gap) "Gap=$($d.Gap)"
        Assert-True ([math]::Abs([double]$d.HitRatePct - 93.3333333333333) -lt 1e-6) "HitRatePct=$($d.HitRatePct)"
        Assert-True ([math]::Abs([double]$d.IntervalHitRatePct - 100.0) -lt 1e-9) "IntervalHitRatePct=$($d.IntervalHitRatePct)"
        Assert-True ([math]::Abs([double]$d.L2ReadMiBps - 0.390625) -lt 1e-9) "L2ReadMiBps=$($d.L2ReadMiBps)"
        Assert-True ([math]::Abs([double]$d.L2WriteMiBps - 0.1953125) -lt 1e-9) "L2WriteMiBps=$($d.L2WriteMiBps)"
        Assert-True ([math]::Abs([double]$d.OccupancyPct - 50.0) -lt 1e-9) "OccupancyPct=$($d.OccupancyPct)"
        Assert-True ($d.CapacityBytes -is [int64] -and $d.CapacityBytes -eq 268435456) "CapacityBytes=$($d.CapacityBytes)"
        Assert-True ($d.UsedBytes -is [int64] -and $d.UsedBytes -eq 134217728) "UsedBytes=$($d.UsedBytes)"

        $flat = [pscustomobject]@{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=300; ReadHitCount=280; L2ReadCount=1200; L2WriteCount=600 }
        $d2 = Get-BcSampleDerived -Prev $cur -Cur $flat -ElapsedSeconds 2
        Assert-True (-not $d2.Gap) 'flat counters should not be a gap'
        Assert-True ($null -eq $d2.IntervalHitRatePct) 'delta ReadCount=0 should give null interval hit rate'
        Assert-True ([math]::Abs([double]$d2.L2ReadMiBps) -lt 1e-12 -and [math]::Abs([double]$d2.L2WriteMiBps) -lt 1e-12) 'flat L2 counters give zero rates'
        Assert-True ([math]::Abs([double]$d2.HitRatePct - 93.3333333333333) -lt 1e-6) 'flat cumulative hit rate should still compute'
        $d3 = Get-BcSampleDerived -Prev $cur -Cur $flat -ElapsedSeconds 0
        Assert-True (-not $d3.Gap) 'dt=0 alone is not a counter gap'
        Assert-True ($null -eq $d3.L2ReadMiBps -and $null -eq $d3.L2WriteMiBps) 'dt<=0 must yield null rates'
    }

    Check 'T1 ui-model: sample derived gap conditions' {
        $basePrev = @{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=200; ReadHitCount=180; L2ReadCount=1000; L2WriteCount=500 }
        $baseCur = @{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=300; ReadHitCount=280; L2ReadCount=1200; L2WriteCount=600 }
        $mk = { param($b, $o) $h = @{}; foreach ($k in $b.Keys) { $h[$k] = $b[$k] }; foreach ($k in $o.Keys) { $h[$k] = $o[$k] }; return $h }

        $d = Get-BcSampleDerived -Prev $null -Cur (& $mk $baseCur @{}) -ElapsedSeconds 2
        Assert-True ($d.Gap -is [bool] -and $d.Gap) 'null prev must be a gap'
        Assert-True ($null -eq $d.IntervalHitRatePct -and $null -eq $d.L2ReadMiBps -and $null -eq $d.L2WriteMiBps) 'gap must null interval and rates'
        Assert-True ($null -ne $d.HitRatePct -and [math]::Abs([double]$d.HitRatePct - 93.3333333333333) -lt 1e-6) 'gap still computes cumulative hit rate when cur ready'
        Assert-True ([math]::Abs([double]$d.OccupancyPct - 50.0) -lt 1e-9 -and $d.CapacityBytes -eq 268435456) 'gap still reports occupancy/capacity from cur'

        $d = Get-BcSampleDerived -Prev (& $mk $basePrev @{ Ready=$false }) -Cur (& $mk $baseCur @{}) -ElapsedSeconds 2
        Assert-True ($d.Gap -and $null -eq $d.IntervalHitRatePct -and $null -eq $d.L2ReadMiBps) 'prev not ready must be a gap'
        Assert-True ($null -ne $d.HitRatePct) 'prev not ready still computes cumulative hit rate from cur'

        $d = Get-BcSampleDerived -Prev (& $mk $basePrev @{}) -Cur (& $mk $baseCur @{ Ready=$false; TotalBlocks=0; UsedBytes=0; ReadCount=0; ReadHitCount=0; L2ReadCount=0; L2WriteCount=0 }) -ElapsedSeconds 2
        Assert-True ($d.Gap -and $null -eq $d.IntervalHitRatePct -and $null -eq $d.L2ReadMiBps -and $null -eq $d.L2WriteMiBps) 'cur not ready must be a gap'
        Assert-True ($null -eq $d.HitRatePct) 'cur not ready must yield null cumulative hit rate'
        Assert-True ($null -eq $d.OccupancyPct -and $d.CapacityBytes -eq 0 -and $d.UsedBytes -eq 0) 'cur not ready with zero blocks yields null occupancy'

        $d = Get-BcSampleDerived -Prev (& $mk $basePrev @{}) -Cur (& $mk $baseCur @{ Ready=$false }) -ElapsedSeconds 2
        Assert-True ($d.Gap -and $null -eq $d.HitRatePct -and $null -eq $d.IntervalHitRatePct -and $null -eq $d.L2ReadMiBps -and $null -eq $d.L2WriteMiBps) 'cur not ready with stale counters must be a gap with null rates and hit rate'
        Assert-True ($d.CapacityBytes -eq 268435456 -and $d.UsedBytes -eq 134217728 -and [math]::Abs([double]$d.OccupancyPct - 50.0) -lt 1e-9) 'gap still reports capacity, used bytes and occupancy from cur fields'

        $d = Get-BcSampleDerived -Prev (& $mk $basePrev @{}) -Cur $null -ElapsedSeconds 2
        Assert-True ($d.Gap -and $null -eq $d.HitRatePct -and $null -eq $d.IntervalHitRatePct -and $null -eq $d.L2ReadMiBps) 'null cur must be gap/null'

        $d = Get-BcSampleDerived -Prev (& $mk $basePrev @{}) -Cur (& $mk $baseCur @{ VolumeId=1 }) -ElapsedSeconds 2
        Assert-True ($d.Gap -and $null -eq $d.IntervalHitRatePct -and $null -eq $d.L2ReadMiBps -and $null -eq $d.L2WriteMiBps) 'VolumeId change must be a gap'
        Assert-True ($null -ne $d.HitRatePct) 'VolumeId gap still computes cumulative hit rate'

        $regressions = @(
            @{ Name='ReadCount'; Override=@{ ReadCount=199 } },
            @{ Name='ReadHitCount'; Override=@{ ReadHitCount=179 } },
            @{ Name='L2ReadCount'; Override=@{ L2ReadCount=999 } },
            @{ Name='L2WriteCount'; Override=@{ L2WriteCount=499 } }
        )
        foreach ($r in $regressions) {
            $d = Get-BcSampleDerived -Prev (& $mk $basePrev @{}) -Cur (& $mk $baseCur $r.Override) -ElapsedSeconds 2
            Assert-True ($d.Gap) "$($r.Name) regression must be a gap"
            Assert-True ($null -eq $d.IntervalHitRatePct -and $null -eq $d.L2ReadMiBps -and $null -eq $d.L2WriteMiBps) "$($r.Name) regression must null interval/rates"
            Assert-True ($null -ne $d.HitRatePct) "$($r.Name) regression while cur ready still computes cumulative hit rate"
        }
        $d = Get-BcSampleDerived -Prev (& $mk $basePrev @{}) -Cur (& $mk $baseCur @{ ReadCount=0; ReadHitCount=0; L2ReadCount=0; L2WriteCount=0 }) -ElapsedSeconds 2
        Assert-True ($d.Gap -and $null -eq $d.HitRatePct) 'ReadCount=0 after regression is a gap with null hit rate'
        $zero = Get-BcSampleDerived -Prev $null -Cur (& $mk $baseCur @{ ReadCount=0; ReadHitCount=0 }) -ElapsedSeconds 2
        Assert-True ($zero.Gap -and $null -eq $zero.HitRatePct) 'Ready with ReadCount=0 yields null HitRatePct'
    }

    Check 'T1 ui-model: window rectangle visibility' {
        $wa = @{ Left=0; Top=0; Width=1920; Height=1080 }
        Assert-True (Test-BcRectVisible -Rect @{Left=100;Top=100;Width=1200;Height=760} -WorkAreas @($wa)) 'inside 1920x1080 should be visible'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=1500;Top=500;Width=1200;Height=760} -WorkAreas @($wa))) 'overflowing rect should be invisible'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=100;Top=100;Width=800;Height=760} -WorkAreas @($wa))) 'width < 1024 should be invisible'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=100;Top=100;Width=1200;Height=679} -WorkAreas @($wa))) 'height < 680 should be invisible'
        Assert-True (Test-BcRectVisible -Rect @{Left=0;Top=0;Width=1024;Height=680} -WorkAreas @($wa)) 'minimum size at origin should be visible'
        Assert-True (Test-BcRectVisible -Rect @{Left=720;Top=320;Width=1200;Height=760} -WorkAreas @($wa)) 'exact right/bottom edge fit should be visible'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=721;Top=320;Width=1200;Height=760} -WorkAreas @($wa))) 'one pixel past right edge should be invisible'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=100;Top=100;Width=1200;Height=760} -WorkAreas @(@{Left=0;Top=0;Width=800;Height=600}))) 'smaller workarea should reject'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=0;Top=0;Width=1200;Height=760} -WorkAreas @())) 'no workareas should be invisible'
        Assert-True (-not (Test-BcRectVisible -Rect $null -WorkAreas @($wa))) 'null rect should be invisible'
        $leftMonitor = [pscustomobject]@{ Left=-1920; Top=0; Width=1920; Height=1080 }
        $primary = [pscustomobject]@{ Left=0; Top=0; Width=1920; Height=1080 }
        Assert-True (Test-BcRectVisible -Rect @{Left=-1700;Top=100;Width=1200;Height=760} -WorkAreas @($leftMonitor, $primary)) 'rect on left secondary monitor should be visible'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=-700;Top=100;Width=1200;Height=760} -WorkAreas @($leftMonitor, $primary))) 'rect spanning monitors should be invisible'
        Assert-True (-not (Test-BcRectVisible -Rect @{Left=0;Top=0;Width=1200;Height=760} -WorkAreas @([pscustomobject]@{ Left=0; Top=0; Width='wide'; Height=1080 }))) 'malformed workarea should be skipped'
    }

    Check 'T1 ui-model: wizard and resize argument builders' {
        $a = @(Get-BcWizardInstallArgs -Mode 'install' -CacheDiskNumber 2 -TargetDriveLetter 'F' -CacheBytes ([int64]500095254528))
        Assert-True ($a.Count -eq 6) "install args count=$($a.Count)"
        Assert-True (($a -join '|') -eq '-CacheDiskNumber|2|-TargetDriveLetter|F|-CacheBytes|500095254528') "install args=$(($a -join '|'))"
        foreach ($x in $a) { Assert-True ($x -is [string]) "arg should be string: $x" }
        $r = @(Get-BcWizardInstallArgs -Mode 'reconfigure' -CacheDiskNumber 2 -TargetDriveLetter 'F' -CacheBytes ([int64]500095254528))
        Assert-True ($r.Count -eq 7) "reconfigure args count=$($r.Count)"
        Assert-True (($r -join '|') -eq '-Reconfigure|-CacheDiskNumber|2|-TargetDriveLetter|F|-CacheBytes|500095254528') "reconfigure args=$(($r -join '|'))"
        $threw = $false
        try { [void](Get-BcWizardInstallArgs -Mode 'bogus' -CacheDiskNumber 2 -TargetDriveLetter 'F' -CacheBytes ([int64]1)) } catch { $threw = $true }
        Assert-True $threw 'invalid WizardInstall mode should throw'
        $j = @(Get-BcResizeJobArgs -CacheBytes ([int64]34359738368) -JobId 'job-abc123')
        Assert-True ($j.Count -eq 4) "resize args count=$($j.Count)"
        Assert-True (($j -join '|') -eq '-CacheBytes|34359738368|-JobId|job-abc123') "resize args=$(($j -join '|'))"
        foreach ($x in $j) { Assert-True ($x -is [string]) "resize arg should be string: $x" }
    }

    Check 'T1 ui-model: wizard default capacity modes' {
        $max = [int64]500095254528
        $last = [int64]10737418240
        $gi32 = [int64]34359738368
        $r = Get-BcWizardDefaultCapacityBytes -Mode 'max' -LastCapacityBytes $last -MaxDataBytes $max
        Assert-True ($r -is [int64] -and $r -eq $max) "max mode=$r type=$($r.GetType().FullName)"
        $r = Get-BcWizardDefaultCapacityBytes -Mode '32gib' -LastCapacityBytes $last -MaxDataBytes $max
        Assert-True ($r -is [int64] -and $r -eq $gi32) "32gib mode=$r"
        $r = Get-BcWizardDefaultCapacityBytes -Mode 'last' -LastCapacityBytes $last -MaxDataBytes $max
        Assert-True ($r -is [int64] -and $r -eq $last) "last mode=$r"
        $r = Get-BcWizardDefaultCapacityBytes -Mode 'last' -LastCapacityBytes ([int64]0) -MaxDataBytes $max
        Assert-True ($r -is [int64] -and $r -eq $max) "last=0 mode=$r"
        $small = [int64]10737418240
        $r = Get-BcWizardDefaultCapacityBytes -Mode '32gib' -LastCapacityBytes $last -MaxDataBytes $small
        Assert-True ($r -is [int64] -and $r -eq $small) "32gib capped by max=$r"
        $r = Get-BcWizardDefaultCapacityBytes -Mode 'last' -LastCapacityBytes ([int64]21474836480) -MaxDataBytes $small
        Assert-True ($r -is [int64] -and $r -eq $small) "last capped by max=$r"
        $r = Get-BcWizardDefaultCapacityBytes -Mode 'MAX' -LastCapacityBytes ([int64]1) -MaxDataBytes $small
        Assert-True ($r -eq $small) "uppercase MAX=$r"
        $r = Get-BcWizardDefaultCapacityBytes -Mode 'unknown' -LastCapacityBytes $last -MaxDataBytes $max
        Assert-True ($r -eq $max) "unknown mode falls back to max=$r"
    }

    Check 'T1 ui-model: settings defaults and merge sanitization' {
        $def = Get-BcDefaultUiSettings
        Assert-True ($def -is [pscustomobject]) 'default settings should be pscustomobject'
        Assert-True ($def.Version -eq 1) "Version=$($def.Version)"
        Assert-True ($def.DefaultCapacityMode -eq 'max') "mode=$($def.DefaultCapacityMode)"
        Assert-True ($def.LastCapacityBytes -is [int64] -and $def.LastCapacityBytes -eq 0) "LastCapacityBytes=$($def.LastCapacityBytes)"
        Assert-True ($def.RememberWindow -is [bool] -and $def.RememberWindow) "RememberWindow=$($def.RememberWindow)"
        Assert-True ($null -ne $def.Window.PSObject.Properties['Left'] -and $null -eq $def.Window.Left -and $null -eq $def.Window.Top) 'default Left/Top should exist and be null'
        Assert-True ($def.Window.Width -eq 1200 -and $def.Window.Height -eq 760) "default Window=$($def.Window.Width)x$($def.Window.Height)"
        Assert-True ($def.SampleIntervalMs -eq 1000) "SampleIntervalMs=$($def.SampleIntervalMs)"
        Assert-True ($def.ChartWindowSeconds -eq 120) "ChartWindowSeconds=$($def.ChartWindowSeconds)"
        $def.Window.Width = 1500
        $def.DefaultCapacityMode = '32gib'
        $def2 = Get-BcDefaultUiSettings
        Assert-True ($def2.Window.Width -eq 1200 -and $def2.DefaultCapacityMode -eq 'max') 'default settings must be a fresh object each call'

        $m = Merge-BcUiSettings $null
        Assert-True ($m.Version -eq 1 -and $m.DefaultCapacityMode -eq 'max' -and $m.SampleIntervalMs -eq 1000 -and $m.Window.Width -eq 1200) 'null merge should be defaults'
        $m = Merge-BcUiSettings ([pscustomobject]@{})
        Assert-True ($m.DefaultCapacityMode -eq 'max' -and $m.ChartWindowSeconds -eq 120 -and $m.Window.Height -eq 760) 'empty object merge should fill defaults'
        $m = Merge-BcUiSettings @{ DefaultCapacityMode = '32gib' }
        Assert-True ($m.DefaultCapacityMode -eq '32gib' -and $m.SampleIntervalMs -eq 1000 -and $m.RememberWindow -eq $true) 'partial hashtable merge should keep valid field and default others'
        $m = Merge-BcUiSettings ([pscustomobject]@{ DefaultCapacityMode = 'LAST'; SampleIntervalMs = 5000; ChartWindowSeconds = 60; RememberWindow = $false; LastCapacityBytes = [int64]10737418240; Window = @{ Left = -800; Top = 120; Width = 1600; Height = 900 }; Extra = 'drop me'; Version = 99 })
        Assert-True ($m.Version -eq 1) 'Version should be normalized to 1'
        Assert-True ($m.DefaultCapacityMode -eq 'last') "mode normalize=$($m.DefaultCapacityMode)"
        Assert-True ($m.SampleIntervalMs -eq 5000 -and $m.ChartWindowSeconds -eq 60) 'valid interval/chart should survive'
        Assert-True ($m.RememberWindow -is [bool] -and $m.RememberWindow -eq $false) 'RememberWindow false should survive'
        Assert-True ($m.LastCapacityBytes -is [int64] -and $m.LastCapacityBytes -eq 10737418240) 'valid LastCapacityBytes should survive'
        Assert-True ($m.Window.Left -eq -800 -and $m.Window.Top -eq 120 -and $m.Window.Width -eq 1600 -and $m.Window.Height -eq 900) 'valid Window should survive'
        Assert-True ($null -eq $m.PSObject.Properties['Extra']) 'unknown fields should be dropped'
        Assert-True (@($m.PSObject.Properties).Count -eq 7) "merged settings should have 7 fields, got $(@($m.PSObject.Properties).Count)"
        $raw = [pscustomobject]@{ DefaultCapacityMode='bogus'; SampleIntervalMs=1500; ChartWindowSeconds=121; RememberWindow='no'; LastCapacityBytes=-5; Window=@{ Left='abc'; Top=$null; Width=1023; Height=3001 } }
        $m = Merge-BcUiSettings $raw
        Assert-True ($m.DefaultCapacityMode -eq 'max') "bogus mode -> $($m.DefaultCapacityMode)"
        Assert-True ($m.SampleIntervalMs -eq 1000) "bogus interval -> $($m.SampleIntervalMs)"
        Assert-True ($m.ChartWindowSeconds -eq 120) "bogus chart -> $($m.ChartWindowSeconds)"
        Assert-True ($m.RememberWindow -eq $true) "bogus RememberWindow -> $($m.RememberWindow)"
        Assert-True ($m.LastCapacityBytes -eq 0) "negative LastCapacityBytes -> $($m.LastCapacityBytes)"
        Assert-True ($null -eq $m.Window.Left -and $null -eq $m.Window.Top) 'invalid Left/Top -> null'
        Assert-True ($m.Window.Width -eq 1200 -and $m.Window.Height -eq 760) "invalid window size -> $($m.Window.Width)x$($m.Window.Height)"
        $m = Merge-BcUiSettings @{ Window = @{ Left = 50; Top = 60; Width = 1024; Height = 680 }; SampleIntervalMs = 2000; ChartWindowSeconds = 300; DefaultCapacityMode = 'max' }
        Assert-True ($m.Window.Width -eq 1024 -and $m.Window.Height -eq 680 -and $m.SampleIntervalMs -eq 2000 -and $m.ChartWindowSeconds -eq 300) 'min window size and enum boundaries should be accepted'
        $m = Merge-BcUiSettings @{ Window = @{ Width = 4000; Height = 3000 }; SampleIntervalMs = '1000'; ChartWindowSeconds = '120'; LastCapacityBytes = '123' }
        Assert-True ($m.Window.Width -eq 4000 -and $m.Window.Height -eq 3000) 'max window size boundary should be accepted'
        Assert-True ($m.SampleIntervalMs -eq 1000 -and $m.ChartWindowSeconds -eq 120 -and $m.LastCapacityBytes -eq 0) 'string-typed numeric fields should fall back to defaults'
        $m = Merge-BcUiSettings @{ LastCapacityBytes = [int64]1099511627777 }
        Assert-True ($m.LastCapacityBytes -eq 0) 'LastCapacityBytes above 1TiB should fall back'
        $m = Merge-BcUiSettings @{ DefaultCapacityMode = 'max'; RememberWindow = 1 }
        Assert-True ($m.RememberWindow -eq $true -and $m.PSObject.Properties['RememberWindow'].Value -is [bool]) 'non-bool RememberWindow falls back to default true'
        $orig = @{ Window = @{ Width = 100000 } }
        [void](Merge-BcUiSettings $orig)
        Assert-True ($orig.Window.Width -eq 100000) 'Merge must not mutate its input'
    }

    Check 'T1 ui-model: settings roundtrip, no BOM and corrupt fallback logs' {
        $savedPd = $env:ProgramData
        $savedLogFile = $script:BcLogFile
        $uiRoot = Join-Path $tempRoot ('t1-ui-pd-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($uiRoot)
        $env:ProgramData = $uiRoot
        $script:BcLogFile = $null
        try {
            $expectedPath = Join-Path $uiRoot 'BlockCache\ui-settings.json'
            $logsDir = Join-Path $uiRoot 'BlockCache\logs'
            $first = Read-BcUiSettings
            Assert-True ($first.Version -eq 1 -and $first.DefaultCapacityMode -eq 'max' -and $first.Window.Width -eq 1200 -and $first.SampleIntervalMs -eq 1000 -and $first.ChartWindowSeconds -eq 120) 'missing settings file should return defaults'
            Assert-True (-not (Test-Path -LiteralPath $expectedPath)) 'reading missing settings must not create the file'
            $logFiles = @(Get-ChildItem -LiteralPath $logsDir -Filter '*.log' -ErrorAction SilentlyContinue)
            Assert-True ($logFiles.Count -ge 1) 'missing settings should write a log record under BlockCache\logs'
            $logText = (@($logFiles | ForEach-Object { [IO.File]::ReadAllText($_.FullName, [Text.Encoding]::UTF8) }) -join "`n")
            Assert-True ($logText.Contains('ui-settings')) "settings log should mention ui-settings: $logText"
            Assert-True ($logText.Contains('不存在')) "missing-settings log should explain absence: $logText"
            Assert-True ($null -eq $script:BcLogFile) 'Read-BcUiSettings must not leave the global log file changed'

            $def = Get-BcDefaultUiSettings
            Save-BcUiSettings $def
            Assert-True (Test-Path -LiteralPath $expectedPath) "settings file should be at $expectedPath"
            $bytes = [IO.File]::ReadAllBytes($expectedPath)
            Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) 'settings JSON must not have UTF-8 BOM'
            $rawText = [Text.Encoding]::UTF8.GetString($bytes)
            Assert-True ($rawText.TrimStart().StartsWith('{')) 'settings file should contain a JSON object'
            Assert-True (@(Get-ChildItem -LiteralPath (Split-Path -Parent $expectedPath) -Filter '*.tmp' -ErrorAction SilentlyContinue).Count -eq 0) 'atomic save should leave no temp files'
            $loaded = Read-BcUiSettings
            Assert-True ($loaded.Version -eq $def.Version -and $loaded.DefaultCapacityMode -eq $def.DefaultCapacityMode -and $loaded.LastCapacityBytes -eq $def.LastCapacityBytes -and $loaded.RememberWindow -eq $def.RememberWindow -and $loaded.SampleIntervalMs -eq $def.SampleIntervalMs -and $loaded.ChartWindowSeconds -eq $def.ChartWindowSeconds) 'default settings should roundtrip'
            Assert-True ($null -eq $loaded.Window.Left -and $null -eq $loaded.Window.Top -and $loaded.Window.Width -eq 1200 -and $loaded.Window.Height -eq 760) 'window geometry should roundtrip'

            $custom = [pscustomobject]@{ Version=1; DefaultCapacityMode='last'; LastCapacityBytes=[int64]10737418240; RememberWindow=$false; Window=@{ Left=-800; Top=120; Width=1400; Height=860 }; SampleIntervalMs=2000; ChartWindowSeconds=300 }
            Save-BcUiSettings $custom
            $back = Read-BcUiSettings
            Assert-True ($back.DefaultCapacityMode -eq 'last' -and $back.LastCapacityBytes -eq 10737418240 -and $back.RememberWindow -is [bool] -and -not $back.RememberWindow) 'custom enums/values should roundtrip'
            Assert-True ($back.Window.Left -eq -800 -and $back.Window.Top -eq 120 -and $back.Window.Width -eq 1400 -and $back.Window.Height -eq 860) 'custom window should roundtrip'
            Assert-True ($back.SampleIntervalMs -eq 2000 -and $back.ChartWindowSeconds -eq 300) 'custom monitor values should roundtrip'

            Save-BcUiSettings @{ DefaultCapacityMode='bogus'; SampleIntervalMs=1500 }
            $sanitized = Read-BcUiSettings
            Assert-True ($sanitized.DefaultCapacityMode -eq 'max' -and $sanitized.SampleIntervalMs -eq 1000) 'Save should persist sanitized settings'

            [IO.File]::WriteAllText($expectedPath, '{ not valid json !!!', (New-Object Text.UTF8Encoding($false)))
            $fallback = Read-BcUiSettings
            Assert-True ($fallback.Version -eq 1 -and $fallback.DefaultCapacityMode -eq 'max' -and $fallback.Window.Width -eq 1200) 'corrupt settings JSON should fall back to defaults'
            $logText2 = (@(@(Get-ChildItem -LiteralPath $logsDir -Filter '*.log' -ErrorAction SilentlyContinue) | ForEach-Object { [IO.File]::ReadAllText($_.FullName, [Text.Encoding]::UTF8) }) -join "`n")
            Assert-True ($logText2 -match 'ui-settings' -and $logText2.Contains('损坏')) "corrupt JSON should be logged: $logText2"
            Assert-True ($null -eq $script:BcLogFile) 'corrupt read must not leave the global log file changed'

            [IO.File]::WriteAllText($expectedPath, '   ', (New-Object Text.UTF8Encoding($false)))
            $emptyFallback = Read-BcUiSettings
            Assert-True ($emptyFallback.DefaultCapacityMode -eq 'max') 'empty settings file should fall back to defaults'
        } finally {
            $script:BcLogFile = $savedLogFile
            $env:ProgramData = $savedPd
            Remove-Item -LiteralPath $uiRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Check 'T1 ui-model: percentages clamp to 0..100 on inconsistent samples' {
        $prev = [pscustomobject]@{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=100; ReadHitCount=50; L2ReadCount=100; L2WriteCount=100 }
        $cur = [pscustomobject]@{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=536870912; ReadCount=1000; ReadHitCount=1200; L2ReadCount=200; L2WriteCount=200 }
        $d = Get-BcSampleDerived -Prev $prev -Cur $cur -ElapsedSeconds 2
        Assert-True (-not $d.Gap) 'inconsistent but monotonic counters must not be reported as a gap'
        Assert-True ([math]::Abs([double]$d.HitRatePct - 100.0) -lt 1e-9) "HitRatePct must clamp to 100, got $($d.HitRatePct)"
        Assert-True ([math]::Abs([double]$d.IntervalHitRatePct - 100.0) -lt 1e-9) "IntervalHitRatePct must clamp to 100, got $($d.IntervalHitRatePct)"
        Assert-True ([math]::Abs([double]$d.OccupancyPct - 100.0) -lt 1e-9) "OccupancyPct must clamp to 100, got $($d.OccupancyPct)"
        Assert-True ($d.HitRatePct -ge 0.0 -and $d.HitRatePct -le 100.0 -and $d.IntervalHitRatePct -ge 0.0 -and $d.IntervalHitRatePct -le 100.0 -and $d.OccupancyPct -ge 0.0 -and $d.OccupancyPct -le 100.0) 'all percentages must stay within 0..100'
        Assert-True ($null -ne $d.L2ReadMiBps -and $null -ne $d.L2WriteMiBps) 'non-gap sample rates should still be computed'

        $negPrev = [pscustomobject]@{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=100; ReadHitCount=-20; L2ReadCount=100; L2WriteCount=100 }
        $negCur = [pscustomobject]@{ Ready=$true; VolumeId=0; TotalBlocks=65536; UsedBytes=134217728; ReadCount=1000; ReadHitCount=-10; L2ReadCount=200; L2WriteCount=200 }
        $dn = Get-BcSampleDerived -Prev $negPrev -Cur $negCur -ElapsedSeconds 2
        Assert-True (-not $dn.Gap) 'negative monotonic hit counters should not create a gap'
        Assert-True ([math]::Abs([double]$dn.HitRatePct) -lt 1e-9) "negative cumulative hit rate must clamp to 0, got $($dn.HitRatePct)"
        Assert-True ($dn.HitRatePct -ge 0.0 -and $dn.HitRatePct -le 100.0) 'clamped hit rate must stay within 0..100'
    }

    Check 'T1 ui-model: capacity max normalization boundaries' {
        $min = [int64]268435456
        $oneTiB = [int64]1099511627776
        foreach ($lowMax in @([int64]0, [int64]1, [int64]104857600, [int64]($min - 1))) {
            $s = Get-BcCapacityEditState -Text '0.25' -MaxDataBytes $lowMax -CurrentBytes 0
            Assert-True ($s.Valid -and $s.IsMax -and $s.DataBytes -eq $min) "low max $lowMax should normalize to 0.25GiB max (valid=$($s.Valid) isMax=$($s.IsMax) data=$($s.DataBytes) err=$($s.Error))"
            Assert-True ($s.MaxGiBText -eq '0.25' -and $s.RangeText -eq '可用范围 0.25 – 最大 0.25 GiB') "low max $lowMax text=$($s.MaxGiBText) range=$($s.RangeText)"
            $above = Get-BcCapacityEditState -Text '0.26' -MaxDataBytes $lowMax -CurrentBytes 0
            Assert-True (-not $above.Valid -and [string]$above.Error -match '0\.25' -and [string]$above.Error -match '[\u4e00-\u9fff]') "above normalized 0.25 max ($lowMax) should be rejected: $($above.Error)"
            $below = Get-BcCapacityEditState -Text '0.24' -MaxDataBytes $lowMax -CurrentBytes 0
            Assert-True (-not $below.Valid -and [string]$below.Error -match '0\.25') "below min for low max $lowMax should still mention 0.25: $($below.Error)"
        }
        foreach ($highMax in @([int64]($oneTiB + 1), [int64]2199023255552, [int64]::MaxValue)) {
            $s = Get-BcCapacityEditState -Text '1024' -MaxDataBytes $highMax -CurrentBytes 0
            Assert-True ($s.Valid -and $s.IsMax -and $s.DataBytes -eq $oneTiB) "high max $highMax should normalize to 1TiB max (valid=$($s.Valid) isMax=$($s.IsMax) data=$($s.DataBytes) err=$($s.Error))"
            Assert-True ($s.MaxGiBText -eq '1024.00' -and $s.RangeText -eq '可用范围 0.25 – 最大 1024.00 GiB') "high max $highMax text=$($s.MaxGiBText) range=$($s.RangeText)"
            $below = Get-BcCapacityEditState -Text '1023.99' -MaxDataBytes $highMax -CurrentBytes 0
            Assert-True ($below.Valid -and -not $below.IsMax) "1023.99 under high normalized max $highMax should be valid and not max (valid=$($below.Valid) isMax=$($below.IsMax) err=$($below.Error))"
            $above = Get-BcCapacityEditState -Text '1024.01' -MaxDataBytes $highMax -CurrentBytes 0
            Assert-True (-not $above.Valid -and [string]$above.Error -match '1 TiB') "above normalized 1TiB max ($highMax) should be rejected: $($above.Error)"
        }
        $negative = Get-BcCapacityEditState -Text '0.25' -MaxDataBytes ([int64](-1)) -CurrentBytes 0
        Assert-True ($negative.Valid -and $negative.IsMax -and $negative.MaxGiBText -eq '0.25' -and $negative.RangeText -eq '可用范围 0.25 – 最大 0.25 GiB') 'negative max should normalize to minimum'
    }

    Check 'T1 ui-model: non-object settings roots log and fall back' {
        $savedPd = $env:ProgramData
        $savedLogFile = $script:BcLogFile
        $uiRoot = Join-Path $tempRoot ('t1-ui-roots-' + [guid]::NewGuid().ToString('N'))
        [void][IO.Directory]::CreateDirectory($uiRoot)
        $env:ProgramData = $uiRoot
        $script:BcLogFile = $null
        try {
            $settingsPath = Join-Path $uiRoot 'BlockCache\ui-settings.json'
            $logsDir = Join-Path $uiRoot 'BlockCache\logs'
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $settingsPath))
            $utf8NoBom = New-Object Text.UTF8Encoding($false)
            $roots = @(
                '[{"DefaultCapacityMode":"last","SampleIntervalMs":2000}]',
                '[]',
                '"x"',
                '123',
                'true',
                'null'
            )
            foreach ($json in $roots) {
                [IO.File]::WriteAllText($settingsPath, $json, $utf8NoBom)
                $beforeText = (@(@(Get-ChildItem -LiteralPath $logsDir -Filter '*.log' -ErrorAction SilentlyContinue) | ForEach-Object { [IO.File]::ReadAllText($_.FullName, [Text.Encoding]::UTF8) }) -join "`n")
                $beforeMarks = ([regex]::Matches($beforeText, '内容无法识别')).Count
                $fallback = Read-BcUiSettings
                Assert-True ($fallback.Version -eq 1 -and $fallback.DefaultCapacityMode -eq 'max' -and $fallback.LastCapacityBytes -eq 0 -and $fallback.RememberWindow -eq $true -and $fallback.SampleIntervalMs -eq 1000 -and $fallback.ChartWindowSeconds -eq 120) "non-object JSON root $json must fall back to default settings (mode=$($fallback.DefaultCapacityMode) interval=$($fallback.SampleIntervalMs))"
                Assert-True ($fallback.Window.Width -eq 1200 -and $fallback.Window.Height -eq 760 -and $null -eq $fallback.Window.Left -and $null -eq $fallback.Window.Top) "non-object JSON root $json must reset window defaults"
                $afterText = (@(@(Get-ChildItem -LiteralPath $logsDir -Filter '*.log' -ErrorAction SilentlyContinue) | ForEach-Object { [IO.File]::ReadAllText($_.FullName, [Text.Encoding]::UTF8) }) -join "`n")
                $afterMarks = ([regex]::Matches($afterText, '内容无法识别')).Count
                Assert-True ($afterMarks -eq ($beforeMarks + 1)) "non-object JSON root $json must append a ui-settings fallback log record (before=$beforeMarks after=$afterMarks)"
                Assert-True ($afterText.Contains('ui-settings')) "non-object JSON root $json log must mention ui-settings"
                Assert-True ($null -eq $script:BcLogFile) 'non-object root read must not leave the global log file changed'
            }
        } finally {
            $script:BcLogFile = $savedLogFile
            $env:ProgramData = $savedPd
            Remove-Item -LiteralPath $uiRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Check 'update-driver.ps1 persists refreshed driverSha256/packageVersion and reads driver\VERSION.txt (T7 review M-1/M-2)' {
        $p = Join-Path $root 'product\app\update-driver.ps1'
        $tokens = $null; $errs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tokens, [ref]$errs)
        Assert-True (($null -eq $errs) -or ($errs.Count -eq 0)) ("parse errors: " + ($errs | Out-String))
        $src = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)

        $cmds = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $setState = @($cmds | Where-Object { $_.GetCommandName() -eq 'Set-BcState' -and $_.Extent.Text -match '\$state\s*$' })
        Assert-True ($setState.Count -ge 1) 'Set-BcState $state call missing'
        $stateSetOffset = $setState[0].Extent.StartOffset
        $stateSetLine = $setState[0].Extent.StartLineNumber
        $successDriverSha = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Add-Member' -and $n.Extent.Text -match 'driverSha256' -and $n.Extent.Text -match '\$gotHash' }, $true))
        Assert-True ($successDriverSha.Count -ge 1) 'update success path must refresh state.driverSha256 from verified $gotHash'
        Assert-True ($successDriverSha[0].Extent.StartOffset -lt $stateSetOffset) 'driverSha256 refresh must occur before Set-BcState $state'
        Assert-True ($successDriverSha[0].Extent.StartLineNumber -gt 190) 'driverSha256 refresh must be after oldStateSnapshot (inside success path, not preflight)'
        $pkgAssign = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Add-Member' -and $n.Extent.Text -match 'packageVersion' -and $n.Extent.Text -match '\$packageVersion' }, $true) | Where-Object { $_.Extent.StartOffset -lt $stateSetOffset })
        Assert-True ($pkgAssign.Count -ge 1) 'update success path must refresh non-empty state.packageVersion before Set-BcState'
        $restore = @($cmds | Where-Object { $_.GetCommandName() -eq 'Set-BcState' -and $_.Extent.Text -match '\$oldStateSnapshot' })
        Assert-True ($restore.Count -ge 1) 'rollback must still restore oldStateSnapshot'
        Assert-True ($src.Contains("Join-Path `$PSScriptRoot 'VERSION.txt'") -and $src.Contains("Join-Path `$PSScriptRoot 'driver\VERSION.txt'")) 'Get-BcUpdatePackageVersion must support package root VERSION.txt and app\driver\VERSION.txt'

        $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-BcUpdatePackageVersion' }, $true)
        Assert-True ($fn.Count -eq 1) 'Get-BcUpdatePackageVersion function not found exactly once'
        $probeDir = Join-Path $tempRoot 'update-version-probe'
        $appDir = Join-Path $probeDir 'app'
        $driverDir = Join-Path $appDir 'driver'
        New-Item -ItemType Directory -Path $driverDir -Force | Out-Null
        $probePath = Join-Path $appDir 'probe.ps1'
        $fnText = $fn[0].Extent.Text
        $probeBody = @"
`$ErrorActionPreference = 'Stop'
$fnText
`$v1 = Get-BcUpdatePackageVersion
[IO.File]::WriteAllText((Join-Path '$driverDir' 'VERSION.txt'), "version=1.0.2`r`n", (New-Object Text.UTF8Encoding(`$true)))
`$v2 = Get-BcUpdatePackageVersion
[IO.File]::WriteAllText((Join-Path '$appDir' 'VERSION.txt'), "version=1.0.3`r`n", (New-Object Text.UTF8Encoding(`$true)))
`$v3 = Get-BcUpdatePackageVersion
Write-Output ("`$v1|`$v2|`$v3")
"@
        [IO.File]::WriteAllText($probePath, $probeBody, (New-Object Text.UTF8Encoding($true)))
        $probeOut = (& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $probePath | Out-String).Trim()
        Assert-True ($probeOut -eq '|1.0.2|1.0.3') "Get-BcUpdatePackageVersion dynamic probe expected '|1.0.2|1.0.3', got '$probeOut'"
    }

    Check 'T2 UI: assets exist, UTF-8 valid, BOM and loader contract' {
        $uiDir = Join-Path $root 'product\app\ui'
        $loaderPath = Join-Path $lib 'ui-xaml.ps1'
        $smokePath = Join-Path $root 'tests\ui-smoke.ps1'
        $xamlNames = @('styles.xaml','main.xaml','wizard.xaml','options.xaml')
        foreach ($xName in $xamlNames) {
            $xPath = Join-Path $uiDir $xName
            Assert-True (Test-Path -LiteralPath $xPath -PathType Leaf) "missing product\app\ui\$xName"
        }
        Assert-True (Test-Path -LiteralPath $loaderPath -PathType Leaf) 'missing product\app\lib\ui-xaml.ps1'
        Assert-True (Test-Path -LiteralPath $smokePath -PathType Leaf) 'missing tests\ui-smoke.ps1'
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        foreach ($xName in $xamlNames) {
            $xPath = Join-Path $uiDir $xName
            $bytes = [IO.File]::ReadAllBytes($xPath)
            $text = $strictUtf8.GetString($bytes).TrimStart([char]0xFEFF)
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml($text)
            Assert-True ($null -ne $doc.DocumentElement) "empty XML document: $xName"
        }
        foreach ($scriptPath in @($loaderPath, $smokePath)) {
            $bytes = [IO.File]::ReadAllBytes($scriptPath)
            Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) ("PowerShell script must be UTF-8 with BOM: " + $scriptPath)
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$errors)
            Assert-True (@($errors).Count -eq 0) ("parser errors in " + $scriptPath + ": " + ((@($errors) | ForEach-Object { $_.Message }) -join '; '))
        }
        $loaderText = $strictUtf8.GetString([IO.File]::ReadAllBytes($loaderPath)).TrimStart([char]0xFEFF)
        foreach ($needle in @('function Initialize-BcWpfApplication','function Read-BcXamlFile','Application]::Current','MergedDictionaries','OnExplicitShutdown','XmlReader','XamlReader]::Load')) {
            Assert-True ($loaderText.Contains($needle)) "ui-xaml.ps1 missing loader contract token: $needle"
        }
        $smokeText = $strictUtf8.GetString([IO.File]::ReadAllBytes($smokePath)).TrimStart([char]0xFEFF)
        Assert-True ($smokeText.StartsWith("`$ErrorActionPreference = 'Stop'")) 'ui-smoke.ps1 must start with $ErrorActionPreference = Stop'
        Assert-True ($smokeText.Contains('PASS ui xaml smoke')) 'ui-smoke.ps1 missing success marker'
        Assert-True (-not ($smokeText -match '\.Show(?:Dialog)?\s*\(')) 'ui-smoke.ps1 must not call Show/ShowDialog'
    }

    Check 'T2 UI: styles palette, button/input templates and typography' {
        $xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
        $stylesPath = Join-Path $root 'product\app\ui\styles.xaml'
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $stylesText = $strictUtf8.GetString([IO.File]::ReadAllBytes($stylesPath)).TrimStart([char]0xFEFF)
        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml($stylesText)
        Assert-True ($doc.DocumentElement.LocalName -eq 'ResourceDictionary') 'styles.xaml root must be ResourceDictionary'
        $byKey = @{}
        foreach ($node in @($doc.DocumentElement.ChildNodes)) {
            if ($node.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
            $key = $node.GetAttribute('Key', $xNs)
            if ($key) { $byKey[$key] = $node }
        }
        $expectedColors = [ordered]@{
            BrushBg = '#F4F6F9'; BrushCard = '#FFFFFF'; BrushBorder = '#E2E8F0'; BrushText = '#1F2937'; BrushMuted = '#64748B';
            BrushAccent = '#2563EB'; BrushSuccess = '#15803D'; BrushWarning = '#B45309'; BrushDanger = '#B91C1C'
        }
        foreach ($key in $expectedColors.Keys) {
            Assert-True ($byKey.ContainsKey($key)) "styles.xaml missing color key $key"
            $node = $byKey[$key]
            Assert-True ($node.LocalName -eq 'SolidColorBrush') "$key must be a SolidColorBrush"
            Assert-True ($node.GetAttribute('Color').ToUpperInvariant() -eq $expectedColors[$key]) ("$key color expected $($expectedColors[$key]), got " + $node.GetAttribute('Color'))
        }
        foreach ($key in @('CardBorder','PrimaryButton','SecondaryButton','DangerButton','IconButton','InputTextBox')) {
            Assert-True ($byKey.ContainsKey($key)) "styles.xaml missing style key $key"
            Assert-True ($byKey[$key].LocalName -eq 'Style') "$key must be a Style"
        }
        $cardStyleXml = $byKey['CardBorder'].OuterXml
        Assert-True ($cardStyleXml -match 'Property="CornerRadius"' -and $cardStyleXml -match 'Value="8"') 'CardBorder must set 8px rounded corner'
        foreach ($key in @('PrimaryButton','SecondaryButton','DangerButton','IconButton')) {
            $xml = $byKey[$key].OuterXml
            Assert-True ($xml -match 'Property="Template"' -and $xml -match 'BcButtonTemplate') "$key must use BcButtonTemplate ControlTemplate"
        }
        foreach ($templateKey in @('BcButtonTemplate','BcTextBoxTemplate','BcMultilineTextBoxTemplate')) {
            Assert-True ($byKey.ContainsKey($templateKey)) "styles.xaml missing ControlTemplate $templateKey"
            Assert-True ($byKey[$templateKey].LocalName -eq 'ControlTemplate') "$templateKey must be a ControlTemplate"
        }
        $buttonTemplateXml = $byKey['BcButtonTemplate'].OuterXml
        Assert-True ($buttonTemplateXml -match 'CornerRadius="8"') 'BcButtonTemplate must use CornerRadius 8'
        Assert-True ($buttonTemplateXml -match 'IsKeyboardFocused' -and $buttonTemplateXml -match 'FocusRing') 'BcButtonTemplate must expose keyboard focus ring'
        $textBoxTemplateXml = $byKey['BcTextBoxTemplate'].OuterXml
        Assert-True ($textBoxTemplateXml -match 'PART_ContentHost') 'BcTextBoxTemplate must contain PART_ContentHost'
        Assert-True ($textBoxTemplateXml -match 'CornerRadius="8"') 'BcTextBoxTemplate must use CornerRadius 8'
        Assert-True ($byKey['InputTextBox'].OuterXml -match 'Value="32"') 'InputTextBox height must be 32'
        Assert-True ($stylesText -match 'IsMouseOver' -and $stylesText -match 'IsPressed' -and $stylesText -match 'IsEnabled') 'styles must define hover, pressed and disabled states'
        Assert-True ($stylesText.Contains('Segoe UI, Microsoft YaHei UI')) 'styles must declare Segoe UI, Microsoft YaHei UI font family'
        foreach ($fontSize in @('12','13','15','16','22')) {
            Assert-True ($stylesText -match ('Value="' + $fontSize + '"')) "styles missing typography size $fontSize"
        }
        Assert-True ($byKey['CardBorder'].OuterXml -match 'Value="16"') 'CardBorder padding should be 16'
        Assert-True ($stylesText.Contains('BrushDanger')) 'DangerButton must use the danger palette'
    }

    Check 'T2 UI: main names, sizing, layout structure and hidden defaults' {
        $mainPath = Join-Path $root 'product\app\ui\main.xaml'
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $mainText = $strictUtf8.GetString([IO.File]::ReadAllBytes($mainPath)).TrimStart([char]0xFEFF)
        $doc = New-Object System.Xml.XmlDocument
        $doc.LoadXml($mainText)
        $xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
        $ns = New-Object System.Xml.XmlNamespaceManager -ArgumentList $doc.NameTable
        $ns.AddNamespace('x', $xNs)
        $ns.AddNamespace('p', 'http://schemas.microsoft.com/winfx/2006/xaml/presentation')
        $mainNames = @(
            'MainWindow','Toolbar','BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnRefresh','BtnOptions','BtnLogs','BtnAbout',
            'TaskListPanel','EmptyStatePanel','TaskItems','ConfigCard','TxtTaskTitle','TxtTargetSummary','TxtCacheSummary','TxtStatusBadge','TxtCachePath',
            'CapacityEditPanel','TxtCapacityInput','SliderCapacity','BtnCapacityMax','BtnCapacityApply','BtnCapacityCancel','TxtCapacityRange','TxtCapacityDetail','TxtCapacityHint','TxtCapacityError',
            'StatsCard','TxtHitRate','TxtReadHits','TxtL2ReadRate','TxtL2WriteRate','TxtCacheUsage','TxtCacheCapacity','CanvasHitChart','CanvasThroughputChart','CmbTimeWindow','BtnResetStats',
            'MemoryCard','TxtMemory','TxtIndexEstimate','TxtDriverVersion','TxtTestSigning','BtnOpenCacheFolder','BtnOpenLogs',
            'StatusBar','TxtAdminStatus','TxtLastRefresh','TxtTaskSummary',
            'BannerPendingReboot','BtnRebootNow','BtnRebootLater','BannerOldDriver','BtnUpdateDriver','BannerResizeJournal','BtnRecoverResize','BusyPanel','TxtJobStep','TxtJobLog'
        )
        $nameNodes = @($doc.SelectNodes('//*[@x:Name]', $ns))
        $names = @{}
        foreach ($node in $nameNodes) { $names[$node.GetAttribute('Name', $xNs)] = $true }
        foreach ($name in $mainNames) { Assert-True ($names.ContainsKey($name)) "main.xaml missing x:Name=$name" }
        $win = $doc.DocumentElement
        Assert-True ($win.GetAttribute('Name', $xNs) -eq 'MainWindow') 'main.xaml root x:Name must be MainWindow'
        Assert-True ($win.GetAttribute('Width') -eq '1200' -and $win.GetAttribute('Height') -eq '760') 'main window must be 1200x760'
        Assert-True ($win.GetAttribute('MinWidth') -eq '1024' -and $win.GetAttribute('MinHeight') -eq '680') 'main window must have MinWidth=1024 MinHeight=680'
        Assert-True ($win.GetAttribute('ResizeMode') -eq 'CanResize') 'main window ResizeMode must be CanResize'
        $rootGrid = $doc.SelectSingleNode("//*[@x:Name='RootGrid']", $ns)
        Assert-True ($null -ne $rootGrid) 'main.xaml missing RootGrid layout'
        Assert-True (@($rootGrid.SelectNodes('./p:Grid.RowDefinitions/p:RowDefinition', $ns)).Count -eq 3) 'RootGrid must define 3 rows'
        $bodyGrid = $doc.SelectSingleNode("//*[@x:Name='BodyGrid']", $ns)
        Assert-True ($null -ne $bodyGrid) 'main.xaml missing BodyGrid layout'
        $bodyCols = @($bodyGrid.SelectNodes('./p:Grid.ColumnDefinitions/p:ColumnDefinition', $ns))
        Assert-True ($bodyCols.Count -eq 2) 'BodyGrid must define 2 columns'
        $leftW = 0.0
        Assert-True ([double]::TryParse($bodyCols[0].GetAttribute('Width'), [ref]$leftW)) 'left task list column width must be numeric'
        Assert-True ($leftW -ge 300.0 -and $leftW -le 320.0) "left task list column width must be 300-320, got $leftW"
        Assert-True ($bodyCols[1].GetAttribute('Width') -eq '*') 'right column width must be *'
        $rightGrid = $doc.SelectSingleNode("//*[@x:Name='RightCardsGrid']", $ns)
        Assert-True ($null -ne $rightGrid) 'main.xaml missing RightCardsGrid layout'
        $rightRows = @($rightGrid.SelectNodes('./p:Grid.RowDefinitions/p:RowDefinition', $ns))
        Assert-True ($rightRows.Count -eq 3) 'RightCardsGrid must define 3 rows'
        $expectedAdaptiveRows = @(
            @{ Height = '2*'; MinHeight = '246'; MaxHeight = '258' },
            @{ Height = '1.2*'; MinHeight = '217'; MaxHeight = '' },
            @{ Height = '0.5*'; MinHeight = '70'; MaxHeight = '110' }
        )
        for ($rowIndex = 0; $rowIndex -lt 3; $rowIndex++) {
            $rowNode = $rightRows[$rowIndex]
            Assert-True ($rowNode.GetAttribute('Height') -eq $expectedAdaptiveRows[$rowIndex].Height) ("right cards row $($rowIndex + 1) must use adaptive weight " + $expectedAdaptiveRows[$rowIndex].Height)
            Assert-True ($rowNode.GetAttribute('MinHeight') -eq $expectedAdaptiveRows[$rowIndex].MinHeight) ("right cards row $($rowIndex + 1) MinHeight mismatch")
            Assert-True ($rowNode.GetAttribute('MaxHeight') -eq $expectedAdaptiveRows[$rowIndex].MaxHeight) ("right cards row $($rowIndex + 1) MaxHeight mismatch")
        }
        $configCard = $doc.SelectSingleNode("//*[@x:Name='ConfigCard']", $ns)
        Assert-True ($null -ne $configCard -and $configCard.GetAttribute('MinHeight') -eq '238') 'ConfigCard must specify adaptive MinHeight=238'
        $kpiGrid = $doc.SelectSingleNode("//*[@x:Name='KpiGrid']", $ns)
        Assert-True ($null -ne $kpiGrid -and @($kpiGrid.SelectNodes('./p:Grid.ColumnDefinitions/p:ColumnDefinition', $ns)).Count -eq 6) 'KpiGrid must have 6 equal columns'
        $chartsGrid = $doc.SelectSingleNode("//*[@x:Name='ChartsGrid']", $ns)
        Assert-True ($null -ne $chartsGrid) 'main.xaml missing ChartsGrid'
        $chartCols = @($chartsGrid.SelectNodes('./p:Grid.ColumnDefinitions/p:ColumnDefinition', $ns))
        Assert-True ($chartCols.Count -eq 2 -and $chartCols[0].GetAttribute('Width') -eq '*' -and $chartCols[1].GetAttribute('Width') -eq '*') 'ChartsGrid must use two equal * columns'
        $statusGrid = $doc.SelectSingleNode("//*[@x:Name='StatusGrid']", $ns)
        Assert-True ($null -ne $statusGrid -and @($statusGrid.SelectNodes('./p:Grid.ColumnDefinitions/p:ColumnDefinition', $ns)).Count -eq 3) 'StatusGrid must have 3 columns'
        foreach ($hiddenName in @('BannerPendingReboot','BannerOldDriver','BannerResizeJournal','CapacityEditPanel','BusyPanel')) {
            $node = $doc.SelectSingleNode("//*[@x:Name='$hiddenName']", $ns)
            Assert-True ($null -ne $node -and $node.GetAttribute('Visibility') -eq 'Collapsed') "$hiddenName must default to Visibility=Collapsed"
        }
        $emptyNode = $doc.SelectSingleNode("//*[@x:Name='EmptyStatePanel']", $ns)
        $taskItemsNode = $doc.SelectSingleNode("//*[@x:Name='TaskItems']", $ns)
        Assert-True ($null -ne $emptyNode -and $emptyNode.GetAttribute('Visibility') -ne 'Collapsed') 'EmptyStatePanel should be visible by default'
        Assert-True ($null -ne $taskItemsNode -and $taskItemsNode.GetAttribute('Visibility') -eq 'Collapsed') 'TaskItems should be collapsed by default'
    }

    Check 'T2 UI: wizard/options names, dimensions, copy and hidden pages' {
        $xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        foreach ($spec in @(
            @{ File='wizard.xaml'; Root='WizardWindow'; Width='780'; Height='620'; Names=@(
                'WizardWindow','LstWizardSteps','WizardContent','WizardPageTarget','WizardPageCache','WizardPageConfirm','WizardPageProgress',
                'CmbWizardTarget','LstWizardCacheDisks','TxtWizardCapacity','SliderWizardCapacity','BtnWizardMax','TxtWizardRange','TxtWizardDetail','TxtWizardError','TxtWizardSummary','ChkWipeConsent',
                'BtnWizardCancel','BtnWizardBack','BtnWizardNext','BtnWizardSubmit','TxtWizardLog'
            ); Hidden=@('WizardPageCache','WizardPageConfirm','WizardPageProgress'); Visible=@('WizardPageTarget') },
            @{ File='options.xaml'; Root='OptionsWindow'; Width='640'; Height='520'; Names=@(
                'OptionsWindow','OptionsNav','OptionsContent','PnlOptionGeneral','PnlOptionMonitor','PnlOptionLogs','PnlOptionAbout',
                'CmbDefaultCapacity','ChkRememberWindow','BtnResetOptions','CmbSampleInterval','CmbChartWindow','TxtLogDir','BtnCopyLogDir','BtnOpenLogDir','BtnOpenLatestLog','TxtAbout',
                'BtnOptionsOk','BtnOptionsCancel','BtnOptionsApply'
            ); Hidden=@('PnlOptionMonitor','PnlOptionLogs','PnlOptionAbout'); Visible=@('PnlOptionGeneral') }
        )) {
            $path = Join-Path $root ('product\app\ui\' + $spec.File)
            $text = $strictUtf8.GetString([IO.File]::ReadAllBytes($path)).TrimStart([char]0xFEFF)
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml($text)
            $ns = New-Object System.Xml.XmlNamespaceManager -ArgumentList $doc.NameTable
            $ns.AddNamespace('x', $xNs)
            $win = $doc.DocumentElement
            Assert-True ($win.GetAttribute('Name', $xNs) -eq $spec.Root) "$($spec.File) root must be $($spec.Root)"
            Assert-True ($win.GetAttribute('Width') -eq $spec.Width -and $win.GetAttribute('Height') -eq $spec.Height) "$($spec.File) size must be $($spec.Width)x$($spec.Height)"
            $names = @{}
            foreach ($node in @($doc.SelectNodes('//*[@x:Name]', $ns))) { $names[$node.GetAttribute('Name', $xNs)] = $true }
            foreach ($name in $spec.Names) { Assert-True ($names.ContainsKey($name)) "$($spec.File) missing x:Name=$name" }
            foreach ($name in $spec.Hidden) {
                $node = $doc.SelectSingleNode("//*[@x:Name='$name']", $ns)
                Assert-True ($null -ne $node -and $node.GetAttribute('Visibility') -eq 'Collapsed') "$($spec.File) $name must default to Collapsed"
            }
            foreach ($name in $spec.Visible) {
                $node = $doc.SelectSingleNode("//*[@x:Name='$name']", $ns)
                Assert-True ($null -ne $node -and $node.GetAttribute('Visibility') -ne 'Collapsed') "$($spec.File) $name should be visible by default"
            }
        }
        $wizardText = $strictUtf8.GetString([IO.File]::ReadAllBytes((Join-Path $root 'product\app\ui\wizard.xaml'))).TrimStart([char]0xFEFF)
        $wizardDoc = New-Object System.Xml.XmlDocument
        $wizardDoc.LoadXml($wizardText)
        $wNs = New-Object System.Xml.XmlNamespaceManager -ArgumentList $wizardDoc.NameTable
        $wNs.AddNamespace('x', $xNs)
        $consent = $wizardDoc.SelectSingleNode("//*[@x:Name='ChkWipeConsent']", $wNs)
        Assert-True ($null -ne $consent -and $consent.LocalName -eq 'CheckBox') 'ChkWipeConsent must be a CheckBox'
        Assert-True ($consent.GetAttribute('Content').Contains('我已知晓并同意清空磁盘')) 'ChkWipeConsent must contain the exact consent phrase 我已知晓并同意清空磁盘'
        Assert-True ($consent.GetAttribute('IsChecked') -eq 'False') 'ChkWipeConsent must default to unchecked'
        Assert-True ($wizardText.Contains('所有数据永久丢失') -and $wizardText.Contains('格式化为 NTFS')) 'wizard must display the full-disk format/data-loss warning'
        $logControl = $wizardDoc.SelectSingleNode("//*[@x:Name='TxtWizardLog']", $wNs)
        Assert-True ($null -ne $logControl -and $logControl.GetAttribute('IsReadOnly') -eq 'True') 'TxtWizardLog must be read-only'
        $optionsDoc = New-Object System.Xml.XmlDocument
        $optionsDoc.LoadXml($strictUtf8.GetString([IO.File]::ReadAllBytes((Join-Path $root 'product\app\ui\options.xaml'))).TrimStart([char]0xFEFF))
        $oNs = New-Object System.Xml.XmlNamespaceManager -ArgumentList $optionsDoc.NameTable
        $oNs.AddNamespace('x', $xNs)
        $logDir = $optionsDoc.SelectSingleNode("//*[@x:Name='TxtLogDir']", $oNs)
        Assert-True ($null -ne $logDir -and $logDir.GetAttribute('IsReadOnly') -eq 'True') 'TxtLogDir must be read-only'
        Assert-True ($optionsDoc.DocumentElement.OuterXml.Contains('尽可能大') -and $optionsDoc.DocumentElement.OuterXml.Contains('上次使用的容量') -and $optionsDoc.DocumentElement.OuterXml.Contains('记住窗口大小与位置')) 'options.xaml missing required Chinese option labels'
    }

    Check 'T2 UI: interactive controls accessibility, disabled buttons and tab order' {
        $xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $interactiveTags = @('Button','TextBox','ComboBox','Slider','ListBox','CheckBox','ToggleButton','RadioButton','ListBoxItem','ComboBoxItem')
        $tagExpr = ($interactiveTags | ForEach-Object { "local-name()='$_'" }) -join ' or '
        $query = "//*[$tagExpr]"
        foreach ($file in @('main.xaml','wizard.xaml','options.xaml')) {
            $path = Join-Path $root ('product\app\ui\' + $file)
            $text = $strictUtf8.GetString([IO.File]::ReadAllBytes($path)).TrimStart([char]0xFEFF)
            $doc = New-Object System.Xml.XmlDocument
            $doc.LoadXml($text)
            $ns = New-Object System.Xml.XmlNamespaceManager -ArgumentList $doc.NameTable
            $ns.AddNamespace('x', $xNs)
            $nodes = @($doc.SelectNodes($query, $ns))
            Assert-True ($nodes.Count -gt 0) "$file has no interactive controls"
            foreach ($node in $nodes) {
                $nodeName = $node.GetAttribute('Name', $xNs)
                $label = "$file::$nodeName($($node.LocalName))"
                $autoName = $node.GetAttribute('AutomationProperties.Name')
                $tooltip = $node.GetAttribute('ToolTip')
                Assert-True (-not [string]::IsNullOrWhiteSpace($autoName)) "$label missing AutomationProperties.Name"
                Assert-True (-not [string]::IsNullOrWhiteSpace($tooltip)) "$label missing ToolTip"
                if ($node.LocalName -eq 'Button') {
                    Assert-True ($node.GetAttribute('IsEnabled') -eq 'False') "$label button must default to IsEnabled=False"
                }
                if (@('Button','TextBox','ComboBox','Slider','ListBox','CheckBox') -contains $node.LocalName) {
                    Assert-True ($node.GetAttribute('TabIndex') -match '^\d+$') "$label missing numeric TabIndex"
                }
            }
        }
        $mainDoc = New-Object System.Xml.XmlDocument
        $mainDoc.LoadXml($strictUtf8.GetString([IO.File]::ReadAllBytes((Join-Path $root 'product\app\ui\main.xaml'))).TrimStart([char]0xFEFF))
        $mNs = New-Object System.Xml.XmlNamespaceManager -ArgumentList $mainDoc.NameTable
        $mNs.AddNamespace('x', $xNs)
        $toolbarNames = @('BtnNewTask','BtnEditCapacity','BtnDeleteTask','BtnStartResume','BtnStop','BtnClearCache','BtnRefresh','BtnOptions','BtnLogs','BtnAbout')
        $lastTab = -1
        foreach ($name in $toolbarNames) {
            $node = $mainDoc.SelectSingleNode("//*[@x:Name='$name']", $mNs)
            Assert-True ($null -ne $node) "main.xaml missing toolbar button $name"
            $tab = [int]$node.GetAttribute('TabIndex')
            Assert-True ($tab -gt $lastTab) "toolbar TabIndex must be ascending at $name (got $tab, previous $lastTab)"
            $lastTab = $tab
        }
        $configTab = [int]$mainDoc.SelectSingleNode("//*[@x:Name='TxtCapacityInput']", $mNs).GetAttribute('TabIndex')
        $statsTab = [int]$mainDoc.SelectSingleNode("//*[@x:Name='CmbTimeWindow']", $mNs).GetAttribute('TabIndex')
        $statusTab = [int]$mainDoc.SelectSingleNode("//*[@x:Name='BtnOpenLogs']", $mNs).GetAttribute('TabIndex')
        Assert-True ($configTab -gt $lastTab -and $statsTab -gt $configTab -and $statusTab -gt $statsTab) 'Tab order must flow toolbar -> task list -> config -> stats -> status bar'
    }

    Check 'T2 UI review: defensive XAML loader contract and negative smoke coverage' {
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $loaderPath = Join-Path $root 'product\app\lib\ui-xaml.ps1'
        $loaderText = $strictUtf8.GetString([IO.File]::ReadAllBytes($loaderPath)).TrimStart([char]0xFEFF)
        foreach ($needle in @(
            'function Get-BcXamlFailureInfo',
            'DtdProcessing = [System.Xml.DtdProcessing]::Prohibit',
            'XmlResolver = $null',
            'if (-not (Test-Path -LiteralPath $Path -PathType Leaf))',
            '$failure = Get-BcXamlFailureInfo -Exception $_.Exception',
            'XML 格式错误，无法加载 XAML',
            '禁止在 XAML 中使用 DTD/DOCTYPE',
            '$loaded = Read-BcXamlFile -Path $StylesPath',
            '$loaded.Contains($markerKey)',
            '$requiredKeys = @(',
            '$missingKeys.Count -gt 0',
            '$app = [System.Windows.Application]::Current',
            'MergedDictionaries.Add($loaded)'
        )) {
            Assert-True ($loaderText.Contains($needle)) "ui-xaml.ps1 missing defensive loader contract token: $needle"
        }

        $initStart = $loaderText.IndexOf('function Initialize-BcWpfApplication')
        Assert-True ($initStart -ge 0) 'Initialize-BcWpfApplication definition missing'
        $initText = $loaderText.Substring($initStart)
        $readPos = $initText.IndexOf('$loaded = Read-BcXamlFile -Path $StylesPath')
        $markerPos = $initText.IndexOf('$loaded.Contains($markerKey)')
        $keysPos = $initText.IndexOf('$requiredKeys = @(')
        $missingPos = $initText.IndexOf('if ($missingKeys.Count -gt 0)')
        $appCurrentPos = $initText.IndexOf('$app = [System.Windows.Application]::Current')
        $addPos = $initText.IndexOf('$app.Resources.MergedDictionaries.Add($loaded)')
        Assert-True ($readPos -ge 0 -and $markerPos -gt $readPos -and $keysPos -gt $markerPos -and $missingPos -gt $keysPos -and $appCurrentPos -gt $missingPos -and $addPos -gt $appCurrentPos) 'Initialize-BcWpfApplication must read and validate the candidate styles before creating or mutating Application resources'

        $smokePath = Join-Path $root 'tests\ui-smoke.ps1'
        $smokeText = $strictUtf8.GetString([IO.File]::ReadAllBytes($smokePath)).TrimStart([char]0xFEFF)
        foreach ($needle in @(
            'function Assert-UiNamedTabOrder',
            'AdjustWindowRectExForDpi',
            'function Get-UiClientDipForOuter',
            'Get-UiClientDipForOuter -OuterWidth 1200 -OuterHeight 760',
            'Get-UiClientDipForOuter -OuterWidth 1024 -OuterHeight 680',
            'malformed =',
            'wrongRoot =',
            'missingMarker =',
            'missingRequired =',
            'dtd =',
            'Read-BcXamlFile 必须拒绝 DTD/DOCTYPE',
            'Initialize-BcWpfApplication -StylesPath $fixturePaths.malformed',
            'Initialize-BcWpfApplication -StylesPath $fixturePaths.wrongRoot',
            'Initialize-BcWpfApplication -StylesPath $fixturePaths.missingMarker',
            'Initialize-BcWpfApplication -StylesPath $fixturePaths.missingRequired',
            'Initialize-BcWpfApplication -StylesPath $fixturePaths.dtd',
            '$normalHitBounds.Height -ge 110.0',
            '$hitBounds.Height -ge 80.0',
            '$hitBounds.Height -lt ($normalHitBounds.Height - 20.0)',
            '$minConfigBounds.Height -lt ($normalConfigBounds.Height - 1.0)',
            '$hitParentBoundsInRoot.Bottom -le'
        )) {
            Assert-True ($smokeText.Contains($needle)) "ui-smoke.ps1 missing review regression coverage token: $needle"
        }
    }

    Check 'T2 UI review: complete palette, monitoring semantics, tabbable lists and modal defaults' {
        $xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $stylesPath = Join-Path $root 'product\app\ui\styles.xaml'
        $stylesDoc = New-Object System.Xml.XmlDocument
        $stylesDoc.LoadXml($strictUtf8.GetString([IO.File]::ReadAllBytes($stylesPath)).TrimStart([char]0xFEFF))
        $sNs = New-Object System.Xml.XmlNamespaceManager -ArgumentList $stylesDoc.NameTable
        $sNs.AddNamespace('x', $xNs)
        $expectedColors = [ordered]@{
            BrushBg = '#F4F6F9'; BrushCard = '#FFFFFF'; BrushBorder = '#E2E8F0'; BrushText = '#1F2937'; BrushMuted = '#64748B';
            BrushAccent = '#2563EB'; BrushSuccess = '#15803D'; BrushWarning = '#B45309'; BrushDanger = '#B91C1C'; BrushFocus = '#93C5FD';
            BrushAccentSoft = '#EFF6FF'; BrushSuccessSoft = '#F0FDF4'; BrushWarningSoft = '#FFFBEB'; BrushDangerSoft = '#FEF2F2';
            BrushNeutralSoft = '#F1F5F9'; BrushChartGrid = '#E2E8F0'; BrushChartSecondary = '#94A3B8'
        }
        Assert-True ($expectedColors.Count -eq 17) 'palette expectation count must stay complete'
        foreach ($colorKey in $expectedColors.Keys) {
            $brush = $stylesDoc.SelectSingleNode("//*[@x:Key='$colorKey']", $sNs)
            Assert-True ($null -ne $brush -and $brush.GetAttribute('Color') -ceq $expectedColors[$colorKey]) "styles.xaml color $colorKey must be $($expectedColors[$colorKey])"
        }

        $mainDoc = New-Object System.Xml.XmlDocument
        $mainDoc.LoadXml($strictUtf8.GetString([IO.File]::ReadAllBytes((Join-Path $root 'product\app\ui\main.xaml'))).TrimStart([char]0xFEFF))
        $mNs = New-Object System.Xml.XmlNamespaceManager -ArgumentList $mainDoc.NameTable
        $mNs.AddNamespace('x', $xNs)
        $mNs.AddNamespace('p', 'http://schemas.microsoft.com/winfx/2006/xaml/presentation')
        $kpiLabels = [ordered]@{
            TxtHitRate = '缓存命中率'; TxtReadHits = '读取命中'; TxtL2ReadRate = 'L2 读取（瞬时）';
            TxtL2WriteRate = 'L2 写入（瞬时）'; TxtCacheUsage = '缓存占用（%）'; TxtCacheCapacity = '缓存容量'
        }
        foreach ($valueName in $kpiLabels.Keys) {
            $valueNode = $mainDoc.SelectSingleNode("//*[@x:Name='$valueName']", $mNs)
            Assert-True ($null -ne $valueNode -and $valueNode.LocalName -eq 'TextBlock') "main.xaml missing KPI value $valueName"
            $labelNodes = @($valueNode.SelectNodes('../p:TextBlock', $mNs))
            Assert-True ($labelNodes.Count -eq 2) "KPI $valueName must have exactly two TextBlock siblings"
            Assert-True ($labelNodes[1].GetAttribute('Text') -ceq $kpiLabels[$valueName]) "KPI $valueName label must be $($kpiLabels[$valueName])"
        }
        foreach ($rateName in @('TxtL2ReadRate','TxtL2WriteRate')) {
            $rateNode = $mainDoc.SelectSingleNode("//*[@x:Name='$rateName']", $mNs)
            Assert-True ($rateNode.GetAttribute('Text').Contains('MiB/s')) "$rateName initial value must show MiB/s unit"
            Assert-True ($rateNode.GetAttribute('ToolTip').Contains('MiB/s') -and $rateNode.GetAttribute('ToolTip').Contains('瞬时')) "$rateName tooltip must say instantaneous MiB/s"
            Assert-True ($rateNode.GetAttribute('AutomationProperties.HelpText').Contains('MiB/s') -and $rateNode.GetAttribute('AutomationProperties.HelpText').Contains('瞬时')) "$rateName HelpText must say instantaneous MiB/s"
            Assert-True ($rateNode.GetAttribute('ToolTip').Contains('不是命中率')) "$rateName tooltip must distinguish the instantaneous rate from hit rate"
        }

        $combo = $mainDoc.SelectSingleNode("//*[@x:Name='CmbTimeWindow']", $mNs)
        Assert-True ($null -ne $combo -and $combo.GetAttribute('SelectedIndex') -eq '1') 'CmbTimeWindow must default to SelectedIndex=1 (120 seconds)'
        $comboItems = @($combo.SelectNodes('./p:ComboBoxItem', $mNs))
        Assert-True ($comboItems.Count -eq 3) 'CmbTimeWindow must have three time windows'
        $timeSpecs = @(
            @{ Seconds = 60; Content = '60 秒' },
            @{ Seconds = 120; Content = '120 秒（默认）' },
            @{ Seconds = 300; Content = '300 秒' }
        )
        for ($i = 0; $i -lt 3; $i++) {
            $item = $comboItems[$i]
            Assert-True ($item.GetAttribute('Content') -ceq $timeSpecs[$i].Content) "CmbTimeWindow item $i content mismatch"
            Assert-True ($item.GetAttribute('AutomationProperties.Name').Contains([string]$timeSpecs[$i].Seconds + ' 秒')) "CmbTimeWindow item $i accessible name missing seconds"
            Assert-True ($item.GetAttribute('ToolTip').Contains([string]$timeSpecs[$i].Seconds + ' 秒')) "CmbTimeWindow item $i tooltip missing seconds"
        }

        $taskItems = $mainDoc.SelectSingleNode("//*[@x:Name='TaskItems']", $mNs)
        Assert-True ($null -ne $taskItems -and $taskItems.GetAttribute('IsTabStop') -eq 'True') 'TaskItems must be keyboard focusable (IsTabStop=True)'
        $jobLog = $mainDoc.SelectSingleNode("//*[@x:Name='TxtJobLog']", $mNs)
        Assert-True ($jobLog.GetAttribute('IsReadOnly') -eq 'True' -and $jobLog.GetAttribute('IsTabStop') -eq 'False') 'TxtJobLog must be read-only and excluded from tab order'

        foreach ($modalSpec in @(
            @{ File = 'wizard.xaml'; ListName = 'LstWizardCacheDisks'; LogName = 'TxtWizardLog'; LogTabbable = 'True' },
            @{ File = 'options.xaml'; ListName = 'OptionsNav'; LogName = 'TxtLogDir'; LogTabbable = 'True' }
        )) {
            $modalDoc = New-Object System.Xml.XmlDocument
            $modalDoc.LoadXml($strictUtf8.GetString([IO.File]::ReadAllBytes((Join-Path $root ('product\app\ui\' + $modalSpec.File)))).TrimStart([char]0xFEFF))
            $rootNode = $modalDoc.DocumentElement
            Assert-True ($rootNode.GetAttribute('ResizeMode') -ceq 'NoResize') "$($modalSpec.File) must be non-resizable"
            Assert-True ($rootNode.GetAttribute('ShowInTaskbar') -ceq 'False') "$($modalSpec.File) must not show in taskbar"
            Assert-True ($rootNode.GetAttribute('WindowStartupLocation') -ceq 'CenterOwner') "$($modalSpec.File) must center on owner"
            $modalNs = New-Object System.Xml.XmlNamespaceManager -ArgumentList $modalDoc.NameTable
            $modalNs.AddNamespace('x', $xNs)
            $listNode = $modalDoc.SelectSingleNode("//*[@x:Name='$($modalSpec.ListName)']", $modalNs)
            Assert-True ($null -ne $listNode -and $listNode.GetAttribute('IsTabStop') -eq 'True') "$($modalSpec.ListName) must be keyboard focusable"
            $modalLog = $modalDoc.SelectSingleNode("//*[@x:Name='$($modalSpec.LogName)']", $modalNs)
            Assert-True ($modalLog.GetAttribute('IsReadOnly') -eq 'True' -and $modalLog.GetAttribute('IsTabStop') -eq $modalSpec.LogTabbable) "$($modalSpec.LogName) must stay read-only and tabbable for keyboard scroll/copy"
        }
    }

    Check 'T2 UI review: adaptive cards, chart containment and real-client geometry guards' {
        $xNs = 'http://schemas.microsoft.com/winfx/2006/xaml'
        $strictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)
        $mainPath = Join-Path $root 'product\app\ui\main.xaml'
        $mainDoc = New-Object System.Xml.XmlDocument
        $mainDoc.LoadXml($strictUtf8.GetString([IO.File]::ReadAllBytes($mainPath)).TrimStart([char]0xFEFF))
        $mNs = New-Object System.Xml.XmlNamespaceManager -ArgumentList $mainDoc.NameTable
        $mNs.AddNamespace('x', $xNs)
        $mNs.AddNamespace('p', 'http://schemas.microsoft.com/winfx/2006/xaml/presentation')
        $rightGrid = $mainDoc.SelectSingleNode("//*[@x:Name='RightCardsGrid']", $mNs)
        $rightRows = @($rightGrid.SelectNodes('./p:Grid.RowDefinitions/p:RowDefinition', $mNs))
        Assert-True ($rightRows.Count -eq 3) 'adaptive right cards must have three weighted rows'
        $expectedRows = @(
            @{ Height = '2*'; MinHeight = '246'; MaxHeight = '258' },
            @{ Height = '1.2*'; MinHeight = '217'; MaxHeight = '' },
            @{ Height = '0.5*'; MinHeight = '70'; MaxHeight = '110' }
        )
        for ($i = 0; $i -lt 3; $i++) {
            Assert-True ($rightRows[$i].GetAttribute('Height') -ceq $expectedRows[$i].Height) "adaptive row $i must use weight $($expectedRows[$i].Height)"
            Assert-True ($rightRows[$i].GetAttribute('MinHeight') -ceq $expectedRows[$i].MinHeight) "adaptive row $i MinHeight mismatch"
            Assert-True ($rightRows[$i].GetAttribute('MaxHeight') -ceq $expectedRows[$i].MaxHeight) "adaptive row $i MaxHeight mismatch"
        }
        foreach ($cardSpec in @(
            @{ Name = 'ConfigCard'; Row = '0'; MinHeight = '238' },
            @{ Name = 'StatsCard'; Row = '1'; MinHeight = '' },
            @{ Name = 'MemoryCard'; Row = '2'; MinHeight = '' }
        )) {
            $cardNode = $mainDoc.SelectSingleNode("//*[@x:Name='$($cardSpec.Name)']", $mNs)
            Assert-True ($null -ne $cardNode -and $cardNode.GetAttribute('Grid.Row') -ceq $cardSpec.Row) "$($cardSpec.Name) must occupy adaptive row $($cardSpec.Row)"
            if ($cardSpec.MinHeight -ne '') {
                Assert-True ($cardNode.GetAttribute('MinHeight') -ceq $cardSpec.MinHeight) "$($cardSpec.Name) MinHeight must be $($cardSpec.MinHeight)"
            }
        }
        $chartsGrid = $mainDoc.SelectSingleNode("//*[@x:Name='ChartsGrid']", $mNs)
        Assert-True ($chartsGrid.ParentNode.LocalName -eq 'Grid') 'ChartsGrid must be nested in StatsCard inner Grid'
        foreach ($chartSpec in @(
            @{ Name = 'CanvasHitChart'; Column = '0'; ParentMinHeight = '84' },
            @{ Name = 'CanvasThroughputChart'; Column = '1'; ParentMinHeight = '84' }
        )) {
            $canvas = $mainDoc.SelectSingleNode("//*[@x:Name='$($chartSpec.Name)']", $mNs)
            $parent = $canvas.ParentNode
            Assert-True ($canvas.LocalName -eq 'Canvas' -and $canvas.GetAttribute('MinHeight') -eq '80') "$($chartSpec.Name) must be a Canvas with MinHeight=80"
            Assert-True ($parent.LocalName -eq 'Border' -and $parent.GetAttribute('MinHeight') -eq $chartSpec.ParentMinHeight) "$($chartSpec.Name) must be directly contained by a height-preserving Border"
            Assert-True ($parent.ParentNode.LocalName -eq 'Grid' -and $parent.ParentNode.GetAttribute('Grid.Column') -eq $chartSpec.Column -and $parent.GetAttribute('Grid.Row') -eq '1') "$($chartSpec.Name) chart lane must bind its grid column and star row"
            Assert-True ($parent.ParentNode.ParentNode -eq $chartsGrid) "$($chartSpec.Name) chart lane must belong to ChartsGrid"
        }
        $smokeText = $strictUtf8.GetString([IO.File]::ReadAllBytes((Join-Path $root 'tests\ui-smoke.ps1'))).TrimStart([char]0xFEFF)
        foreach ($needle in @(
            '$normalClient = Get-UiClientDipForOuter -OuterWidth 1200 -OuterHeight 760',
            '$minClient = Get-UiClientDipForOuter -OuterWidth 1024 -OuterHeight 680',
            'CanvasHitChart 的直接可视父级必须是 Border',
            'CanvasThroughputChart 的直接可视父级必须是 Border',
            '默认窗口内存卡应维持约 110 DIP',
            '真实最小窗口图表可用高度不足（至少 80 DIP）'
        )) {
            Assert-True ($smokeText.Contains($needle)) "ui-smoke.ps1 must retain real-client layout guard: $needle"
        }
    }

    # ================= Task 3: UI 状态 / 采样器 / 图表（TDD） =================
    $uiStatePath = Join-Path $lib 'ui-state.ps1'
    $uiSamplerPath = Join-Path $lib 'ui-sampler.ps1'
    $uiChartsPath = Join-Path $lib 'ui-charts.ps1'

    function Write-BcT3File([string]$Path, [string]$Text) {
        $dir = Split-Path -Parent $Path
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $enc = New-Object System.Text.UTF8Encoding($true)
        [IO.File]::WriteAllBytes($Path, $enc.GetBytes($Text))
    }
    function Write-BcT3Json([string]$Path, $Object) {
        $json = $Object | ConvertTo-Json -Depth 6
        [IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
    }
    function Wait-BcT3Condition([scriptblock]$Condition, [int]$TimeoutMs = 4000) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
            if (& $Condition) { return $true }
            Start-Sleep -Milliseconds 40
        }
        return [bool](& $Condition)
    }
    function New-BcT3FakeLib([string]$Dir, [bool]$UseRealUiState) {
        Write-BcT3File (Join-Path $Dir 'common.ps1') @'
function Get-BcJobResultPath { param([string]$JobId) return (Join-Path $env:BC_T3_FAKE_DIR ('result-' + $JobId + '.json')) }
function Get-BcJobLogPath { param([string]$JobId) return (Join-Path $env:BC_T3_FAKE_DIR ('job-' + $JobId + '.log')) }
function Write-BcLog { param([string]$Message) }
function Format-BcBytes { param([double]$Bytes) return ('{0:N1} B' -f $Bytes) }
function Get-BcLogTail { param([string]$JobId, [int]$Lines = 20) return '' }
function Get-BcProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
    return $prop.Value
}
function Get-BcState {
    $p = Join-Path $env:BC_T3_FAKE_DIR 'state.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $raw = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
    return ($raw | ConvertFrom-Json)
}
function Set-BcState { param($State) }
function Test-BcServiceExists { return $true }
function Test-BcFilterRegistered { return $true }
function Get-BcParameters { return [pscustomobject]@{ TargetVolume = '\??\F:'; AutoL2Path = 'G:\blockcache.bin'; AutoAttachFailStatus = 0; AutoAttachAttempts = 1 } }
function Test-BcAdministrator { return $true }
function Test-BcTestSigningActive { return $false }
function Test-BcDriverSupportsV3 { param([uint32]$Version = 0) return ($Version -ge [uint32]0x00030000) }
function Get-BcCurrentBootTimeUtc { return [datetime]::UtcNow.AddHours(-2) }
function Get-CimInstance {
    param([string]$ClassName)
    if ($ClassName -eq 'Win32_OperatingSystem') {
        return [pscustomobject]@{ TotalVisibleMemorySize = [uint64]16777216; FreePhysicalMemory = [uint64]4194304 }
    }
    return $null
}
'@
        Write-BcT3File (Join-Path $Dir 'disks.ps1') @'
function Get-BcDiskInventory { return @() }
function Get-BcCacheCandidates { param($Disks) return @() }
function Get-BcTargetCandidates { param($Disks) return @() }
'@
        Write-BcT3File (Join-Path $Dir 'driverctl.ps1') @'
function Get-BcCtrlVersion { return [uint32]0x00030200 }
function Find-BcReadyL2Volume {
    $p = Join-Path $env:BC_T3_FAKE_DIR 'l2.json'
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    $j = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if (-not [bool]$j.ready) { return $null }
    return [pscustomobject]@{ VolumeId = [int]$j.VolumeId; TotalBytes = [uint64]$j.TotalBytes; UsedBytes = [uint64]$j.UsedBytes; TotalBlocks = [uint32]$j.TotalBlocks; BlockSize = [uint32]4096; Ready = [uint32]1 }
}
function Get-BcL2State {
    param([int]$VolumeId = 0)
    $st = Find-BcReadyL2Volume
    if ($null -eq $st) { return $null }
    return $st
}
function Get-BcVolumeStats {
    param([int]$VolumeId = 0)
    $p = Join-Path $env:BC_T3_FAKE_DIR 'stats.json'
    if (-not (Test-Path -LiteralPath $p)) { throw 'fake stats.json missing' }
    $j = [IO.File]::ReadAllText($p, [Text.Encoding]::UTF8) | ConvertFrom-Json
    $o = [ordered]@{ VolumeId = $VolumeId }
    foreach ($n in @('ReadCount','ReadHitCount','ReadMissCount','ReadBytes','ReadHitBytes','WriteCount','WriteBytes','FlushCount','InvalidatedBlocks','L2Errors','BypassCount','L2ReadCount','L2WriteCount','L2PopulateCount')) {
        $o[$n] = [uint64](Get-BcProp $j $n ([uint64]0))
    }
    return [pscustomobject]$o
}
'@
        Write-BcT3File (Join-Path $Dir 'resize.ps1') @'
function Read-BcResizeJournal { return $null }
function Test-BcResizeJournalInterrupted { return $false }
'@
        if ($UseRealUiState) {
            $wrapper = @'
. (Join-Path $env:BC_T3_REAL_LIB 'ui-state.ps1')
function Get-BcScState { return 'RUNNING' }
'@
            Write-BcT3File (Join-Path $Dir 'ui-state.ps1') $wrapper
        } else {
            Write-BcT3File (Join-Path $Dir 'ui-state.ps1') @'
function Get-BcUiSnapshot { return [pscustomobject]@{ Key = 'running'; Title = 'fake'; DriverVersion = [uint32]0x00030200; Admin = $true } }
'@
        }
    }

    Check 'T3 static: UI modules exist with UTF-8 BOM and clean PowerShell 5.1 parse' {
        $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $specs = @(
            @{ Path = $uiStatePath; Needles = @('function Convert-BcUtcString','function Get-BcScState','function Test-BcJobLooksActive','function Get-BcUiSnapshot','DriverVersion','DriverSupportsV3','TestSigning','TotalRamBytes','FreeRamBytes','UsedRamBytes','CacheCandidates','TargetCandidates','ResizeJournalInterrupted','ResizeJournal','Admin') },
            @{ Path = $uiSamplerPath; Needles = @('function Start-BcUiMonitor','function Get-BcSampleFromMonitor','CreateRunspace','Synchronized','Start-Sleep','Get-BcUiSnapshot','RefreshRequested','Find-BcReadyL2Volume','Get-BcVolumeStats') },
            @{ Path = $uiChartsPath; Needles = @('function Update-BcHitChart','function Update-BcThroughputChart','Polyline','TextBlock','BrushAccent','BrushSuccess','BrushChartGrid','SnapsToDevicePixels') }
        )
        foreach ($spec in $specs) {
            Assert-True (Test-Path -LiteralPath $spec.Path -PathType Leaf) ("missing module: " + $spec.Path)
            $bytes = [IO.File]::ReadAllBytes($spec.Path)
            Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) ("module must be UTF-8 BOM: " + $spec.Path)
            $text = $strictUtf8.GetString($bytes, 3, $bytes.Length - 3)
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$errors)
            Assert-True ($null -eq $errors -or $errors.Count -eq 0) ("parser errors in " + $spec.Path + ": " + (@($errors | ForEach-Object { $_.Message }) -join '; '))
            foreach ($needle in $spec.Needles) { Assert-True ($text.Contains($needle)) ("missing token '$needle' in " + $spec.Path) }
        }
    }

    Check 'T3 ui-state: migrated Convert-BcUtcString, Get-BcScState and Test-BcJobLooksActive' {
        Assert-True (Test-Path -LiteralPath $uiStatePath -PathType Leaf) 'ui-state.ps1 missing'
        . $uiStatePath
        $dt = Convert-BcUtcString '2026-12-18T12:00:00+08:00'
        Assert-True ($dt -is [datetime]) 'Convert-BcUtcString should return DateTime'
        Assert-True ($dt.Kind -eq [System.DateTimeKind]::Utc) ("kind=" + $dt.Kind)
        Assert-True ($dt -eq ([datetime]'2026-12-18T04:00:00Z').ToUniversalTime()) ("utc value=" + $dt.ToString('o'))
        Assert-True ($null -eq (Convert-BcUtcString '')) 'empty should map to null'
        Assert-True ($null -eq (Convert-BcUtcString $null)) 'null should map to null'
        Assert-True ($null -eq (Convert-BcUtcString 'not-a-date')) 'invalid should map to null'
        Assert-True ($null -ne (Get-Command Get-BcScState -CommandType Function)) 'Get-BcScState missing'
        $jobId = 't3active' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        Assert-True (-not (Test-BcJobLooksActive '')) 'empty job id should be inactive'
        Assert-True (-not (Test-BcJobLooksActive $jobId)) 'no log yet should be inactive'
        $jobDir = Get-BcJobsDir
        if (-not (Test-Path -LiteralPath $jobDir)) { [void](New-Item -ItemType Directory -Path $jobDir -Force) }
        $log = Get-BcJobLogPath $jobId
        [IO.File]::WriteAllText($log, 'working', (New-Object System.Text.UTF8Encoding($false)))
        (Get-Item -LiteralPath $log).LastWriteTime = Get-Date
        Assert-True (Test-BcJobLooksActive $jobId) 'fresh log without result should be active'
        (Get-Item -LiteralPath $log).LastWriteTime = (Get-Date).AddSeconds(-60)
        Assert-True (-not (Test-BcJobLooksActive $jobId)) 'stale log should be inactive'
        (Get-Item -LiteralPath $log).LastWriteTime = Get-Date
        $res = Get-BcJobResultPath $jobId
        [IO.File]::WriteAllText($res, '{"status":"done"}', (New-Object System.Text.UTF8Encoding($false)))
        Assert-True (-not (Test-BcJobLooksActive $jobId)) 'result file should make job inactive'
    }

    Check 'T3 ui-state: snapshot preserves legacy fields and adds auxiliary fields' {
        function Get-BcState {
            return [pscustomobject][ordered]@{
                status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]34359738368
                jobId = ''; lastError = ''; bootTimeAtInstall = ''; updatedAt = ''
            }
        }
        function Set-BcState { param($State) }
        function Test-BcServiceExists { return $true }
        function Test-BcFilterRegistered { return $true }
        function Get-BcParameters {
            return [pscustomobject]@{ TargetVolume = '\??\F:'; AutoL2Path = 'G:\blockcache.bin'; AutoAttachFailStatus = 0; AutoAttachAttempts = 2 }
        }
        function Get-BcCtrlVersion { return [uint32]0x00030200 }
        function Get-BcScState { return 'RUNNING' }
        function Get-BcCurrentBootTimeUtc { return [datetime]::UtcNow.AddMinutes(-10) }
        function Find-BcReadyL2Volume {
            return [pscustomobject]@{ VolumeId = 2; TotalBytes = [uint64]536870912; UsedBytes = [uint64]134217728; TotalBlocks = [uint32]131072; BlockSize = [uint32]4096; Ready = [uint32]1 }
        }
        function Get-BcVolumeStats {
            param([int]$VolumeId = 0)
            $o = [ordered]@{ VolumeId = $VolumeId }
            foreach ($n in @('ReadCount','ReadHitCount','ReadMissCount','ReadBytes','ReadHitBytes','WriteCount','WriteBytes','FlushCount','InvalidatedBlocks','L2Errors','BypassCount','L2ReadCount','L2WriteCount','L2PopulateCount')) { $o[$n] = [uint64]0 }
            $o['ReadCount'] = [uint64]1000; $o['ReadHitCount'] = [uint64]900; $o['ReadBytes'] = [uint64]10485760
            $o['L2ReadCount'] = [uint64]50; $o['L2WriteCount'] = [uint64]4
            return [pscustomobject]$o
        }
        function Get-BcDiskInventory {
            return @(
                [pscustomobject]@{ Number = 1; FriendlyName = 'Disk A'; IsSystem = $false; IsBoot = $false },
                [pscustomobject]@{ Number = 3; FriendlyName = 'Disk B'; IsSystem = $false; IsBoot = $false }
            )
        }
        function Get-BcCacheCandidates { param($Disks) return [pscustomobject]@{ Number = @($Disks).Count; DiskNumber = @($Disks)[1].Number; SizeBytes = [uint64]1000 } }
        function Get-BcTargetCandidates {
            param($Disks)
            return @(
                [pscustomobject]@{ Number = @($Disks)[0].Number; Letter = 'F'; SizeBytes = [uint64]2000 },
                [pscustomobject]@{ Number = @($Disks)[1].Number; Letter = 'G'; SizeBytes = [uint64]3000 }
            )
        }
        function Test-BcResizeJournalInterrupted { return $true }
        function Read-BcResizeJournal { return [pscustomobject]@{ jobId = 'job-t3'; percent = 42 } }
        function Test-BcTestSigningActive { return $true }
        function Test-BcAdministrator { return $true }
        function Get-CimInstance {
            param([string]$ClassName)
            return [pscustomobject]@{ TotalVisibleMemorySize = [uint64]33554432; FreePhysicalMemory = [uint64]12582912 }
        }
        $snap = Get-BcUiSnapshot
        Assert-True ($snap -is [pscustomobject]) 'snapshot should be pscustomobject'
        Assert-True ($snap.Key -eq 'running' -and $snap.Title -eq '加速运行中') ("key/title wrong: $($snap.Key) / $($snap.Title)")
        Assert-True ($snap.Detail -like '*目标盘：F:*' -and $snap.Detail -like '*缓存盘：G:*' -and $snap.Detail -like '*缓存容量：512.0 MiB*') ("detail=" + $snap.Detail)
        Assert-True ($snap.Stats -like '*读取命中：900 / 1,000（90.0%）*' -and $snap.Stats -like '*读取总量：10.0 MiB*') ("stats=" + $snap.Stats)
        Assert-True (-not $snap.IsError -and $snap.Message -like '*关闭窗口不会停止缓存*') ("message=" + $snap.Message)
        Assert-True ($null -ne $snap.State -and $snap.State.status -eq 'running') 'State should carry current state'
        Assert-True ($null -ne $snap.Ready -and $snap.Ready.VolumeId -eq 2) 'legacy Ready wrong'
        Assert-True ($null -ne $snap.L2 -and [object]::ReferenceEquals($snap.Ready, $snap.L2)) 'L2 should equal Ready object'
        Assert-True ($snap.DriverVersion -is [uint32] -and $snap.DriverVersion -eq [uint32]0x00030200) ("DriverVersion=" + $snap.DriverVersion)
        Assert-True ($snap.DriverSupportsV3 -is [bool] -and $snap.DriverSupportsV3 -eq $true) 'DriverSupportsV3 should be true'
        Assert-True ($snap.TestSigning -is [bool] -and $snap.TestSigning -eq $true) 'TestSigning should be true'
        Assert-True ($snap.TotalRamBytes -is [int64] -and $snap.TotalRamBytes -eq [int64]34359738368) ("TotalRamBytes=" + $snap.TotalRamBytes)
        Assert-True ($snap.FreeRamBytes -is [int64] -and $snap.FreeRamBytes -eq [int64]12884901888) ("FreeRamBytes=" + $snap.FreeRamBytes)
        Assert-True ($snap.UsedRamBytes -is [int64] -and $snap.UsedRamBytes -eq [int64]21474836480) ("UsedRamBytes=" + $snap.UsedRamBytes)
        Assert-True ($snap.Disks -is [array] -and $snap.Disks.Count -eq 2 -and $snap.Disks[0].Number -eq 1 -and $snap.Disks[1].Number -eq 3) 'Disks wrong'
        Assert-True ($snap.CacheCandidates -is [array] -and $snap.CacheCandidates.Count -eq 1 -and $snap.CacheCandidates[0].Number -eq 2 -and $snap.CacheCandidates[0].DiskNumber -eq 3) 'CacheCandidates should reuse the same disk inventory'
        Assert-True ($snap.TargetCandidates -is [array] -and $snap.TargetCandidates.Count -eq 2 -and $snap.TargetCandidates[0].Letter -eq 'F' -and $snap.TargetCandidates[1].Letter -eq 'G') 'TargetCandidates wrong'
        Assert-True ($snap.TargetCandidates[0].Number -eq 1 -and $snap.TargetCandidates[1].Number -eq 3) 'TargetCandidates should reuse the same disk inventory'
        Assert-True ($snap.ResizeJournalInterrupted -is [bool] -and $snap.ResizeJournalInterrupted -eq $true) 'ResizeJournalInterrupted should be true'
        Assert-True ($null -ne $snap.ResizeJournal -and $snap.ResizeJournal.jobId -eq 'job-t3') 'ResizeJournal wrong'
        Assert-True ($snap.Admin -is [bool] -and $snap.Admin -eq $true) 'Admin should be true'
        Assert-True ($snap.AuxErrors -is [string[]] -and $snap.AuxErrors.Count -eq 0) ("AuxErrors should be empty: " + ($snap.AuxErrors -join ' | '))
        # 旧驱动（V2）应保留 DriverVersion 数值，但不宣称支持 V3。
        function Get-BcCtrlVersion { return [uint32]0x00020000 }
        $snapOld = Get-BcUiSnapshot
        Assert-True ($snapOld.DriverVersion -eq [uint32]0x00020000 -and $snapOld.DriverSupportsV3 -eq $false) ("old driver version=$($snapOld.DriverVersion) supportsV3=$($snapOld.DriverSupportsV3)")
    }

    Check 'T3 ui-state: new helper failures are isolated with safe defaults' {
        function Get-BcState { return $null }
        function Test-BcServiceExists { return $false }
        function Test-BcFilterRegistered { return $false }
        function Get-BcParameters { return [pscustomobject]@{} }
        function Get-BcCtrlVersion { throw 'fake ctrl version unavailable' }
        function Test-BcDriverSupportsV3 { param([uint32]$Version) throw 'fake driver version helper failed' }
        function Find-BcReadyL2Volume { throw 'should not be called when version failed' }
        function Get-BcCurrentBootTimeUtc { throw 'fake boot time failed' }
        function Get-BcScState { return 'UNKNOWN' }
        function Get-BcVolumeStats { param([int]$VolumeId = 0) throw 'fake stats failed' }
        function Get-BcDiskInventory { throw 'fake disk inventory failed' }
        function Get-BcCacheCandidates { param($Disks) throw 'fake cache candidates failed' }
        function Get-BcTargetCandidates { param($Disks) throw 'fake target candidates failed' }
        function Test-BcResizeJournalInterrupted { throw 'fake journal flag failed' }
        function Read-BcResizeJournal { throw 'fake journal read failed' }
        function Test-BcTestSigningActive { throw 'fake test signing failed' }
        function Test-BcAdministrator { throw 'fake admin check failed' }
        function Get-CimInstance { param([string]$ClassName) throw 'fake memory query failed' }
        $snap = $null
        $err = $null
        try { $snap = Get-BcUiSnapshot } catch { $err = $_ }
        Assert-True ($null -eq $err) ('Get-BcUiSnapshot threw: ' + $err)
        Assert-True ($snap.Key -eq 'unconfigured' -and $snap.Title -eq '未配置' -and $snap.Message -like '*选择一块空盘*') ("legacy unconfigured fields broken: key=$($snap.Key)")
        Assert-True ($null -eq $snap.Ready -and $null -eq $snap.L2 -and $null -eq $snap.ResizeJournal -and $null -eq $snap.State) 'failed helpers should default to null'
        Assert-True ($snap.DriverVersion -is [uint32] -and $snap.DriverVersion -eq 0) ("DriverVersion default wrong: " + $snap.DriverVersion)
        Assert-True ($snap.DriverSupportsV3 -eq $false -and $snap.TestSigning -eq $false -and $snap.Admin -eq $false -and $snap.ResizeJournalInterrupted -eq $false) 'bool defaults should be false'
        Assert-True ($snap.TotalRamBytes -eq 0 -and $snap.FreeRamBytes -eq 0 -and $snap.UsedRamBytes -eq 0) 'memory defaults should be zero'
        Assert-True ($snap.Disks -is [array] -and $snap.Disks.Count -eq 0) 'Disks default should be empty array'
        Assert-True ($snap.CacheCandidates -is [array] -and $snap.CacheCandidates.Count -eq 0) 'CacheCandidates default should be empty array'
        Assert-True ($snap.TargetCandidates -is [array] -and $snap.TargetCandidates.Count -eq 0) 'TargetCandidates default should be empty array'
        Assert-True ($snap.AuxErrors -is [string[]] -and $snap.AuxErrors.Count -ge 8) ("AuxErrors should record failures: " + $snap.AuxErrors.Count)
        $joined = ($snap.AuxErrors -join "`n")
        foreach ($needle in @('DriverVersion','DriverSupportsV3','TestSigning','Memory','Disks','CacheCandidates','TargetCandidates','ResizeJournal','ResizeJournalInterrupted','Admin')) {
            Assert-True ($joined -like ('*' + $needle + '*')) ("AuxErrors missing $needle : $joined")
        }
    }

    Check 'T3 ui-state: legacy state machine semantics retained' {
        $script:__t3SetState = $null
        $t0 = [datetime]::UtcNow
        $script:__t3BootNow = $t0.AddSeconds(-40)
        $script:__t3InstallBoot = $t0.AddSeconds(-40)
        function Set-BcState { param($State) $script:__t3SetState = $State }
        function Test-BcServiceExists { return $true }
        function Test-BcFilterRegistered { return $true }
        function Get-BcParameters { return [pscustomobject]@{ AutoAttachFailStatus = 0; AutoAttachAttempts = 0 } }
        function Get-BcCtrlVersion { return [uint32]0x00030200 }
        function Get-BcScState { return 'STOPPED' }
        function Get-BcCurrentBootTimeUtc { return $script:__t3BootNow }
        function Find-BcReadyL2Volume { return $null }
        function Get-BcVolumeStats { param([int]$VolumeId = 0) throw 'no ready volume' }
        function Get-BcDiskInventory { return @() }
        function Get-BcCacheCandidates { param($Disks) return @() }
        function Get-BcTargetCandidates { param($Disks) return @() }
        function Test-BcResizeJournalInterrupted { return $false }
        function Read-BcResizeJournal { return $null }
        function Test-BcTestSigningActive { return $false }
        function Test-BcAdministrator { return $false }
        function Get-CimInstance { param([string]$ClassName) return [pscustomobject]@{ TotalVisibleMemorySize = [uint64]8388608; FreePhysicalMemory = [uint64]2097152 } }
        function Get-BcState {
            return [pscustomobject]@{
                status = 'installing'; jobId = 't3job'; targetDriveLetter = ''; cacheDriveLetter = ''; cacheDataBytes = 0
                bootTimeAtInstall = $script:__t3InstallBoot.ToString('o'); updatedAt = ''; lastError = 'boom'
            }
        }
        $jobDir = Get-BcJobsDir
        if (-not (Test-Path -LiteralPath $jobDir)) { [void](New-Item -ItemType Directory -Path $jobDir -Force) }
        $logPath = Get-BcJobLogPath 't3job'
        $resPath = Get-BcJobResultPath 't3job'
        if (Test-Path -LiteralPath $resPath) { Remove-Item -LiteralPath $resPath -Force }
        [IO.File]::WriteAllText($logPath, "line1`nline2`n", (New-Object System.Text.UTF8Encoding($false)))
        (Get-Item -LiteralPath $logPath).LastWriteTime = Get-Date
        $snap = Get-BcUiSnapshot
        Assert-True ($snap.Key -eq 'installing' -and $snap.Title -eq '安装中' -and $snap.BusyTitle -like '*正在安装*') ("installing active wrong: key=$($snap.Key) title=$($snap.Title)")
        Assert-True ($snap.BusyLog -like '*line2*') ("BusyLog should tail job log: " + $snap.BusyLog)
        [IO.File]::WriteAllText($resPath, '{"status":"done"}', (New-Object System.Text.UTF8Encoding($false)))
        $snap = Get-BcUiSnapshot
        Assert-True ($snap.Key -eq 'partial_failed' -and $snap.IsError -and $snap.Message -like '*boom*') ("installing finished should be partial_failed: key=$($snap.Key)")
        # pending_reboot 同一启动窗口 → pending_reboot；跨启动且 uptime<130 → initializing
        function Get-BcState {
            return [pscustomobject]@{
                status = 'pending_reboot'; jobId = ''; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]1000
                bootTimeAtInstall = $script:__t3InstallBoot.ToString('o'); updatedAt = ''; lastError = ''
            }
        }
        $script:__t3BootNow = $t0.AddSeconds(-40)
        $script:__t3InstallBoot = $t0.AddSeconds(-40)
        $snap = Get-BcUiSnapshot
        Assert-True ($snap.Key -eq 'pending_reboot' -and $snap.Title -like '*等待重启*') ("pending same boot wrong: key=$($snap.Key)")
        $script:__t3BootNow = $t0.AddSeconds(-100)
        $script:__t3InstallBoot = $t0.AddSeconds(-300)
        $snap = Get-BcUiSnapshot
        Assert-True ($snap.Key -eq 'initializing' -and $snap.BusyTitle -like '*正在初始化*') ("pending old boot wrong: key=$($snap.Key)")
        # stopped_pending_reboot 已重启、无就绪卷、服务仍在 → stopped 并持久化状态
        $script:__t3SetState = $null
        $script:__t3BootNow = $t0.AddSeconds(-5)
        function Get-BcState {
            return [pscustomobject]@{
                status = 'stopped_pending_reboot'; jobId = ''; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]1000
                bootTimeAtInstall = ''; updatedAt = $script:__t3UpdatedAt.ToString('o'); lastError = ''
            }
        }
        $script:__t3UpdatedAt = $t0.AddSeconds(-60)
        $snap = Get-BcUiSnapshot
        Assert-True ($snap.Key -eq 'stopped' -and $snap.Title -eq '已停止') ("stopped after reboot wrong: key=$($snap.Key) / $($snap.Title)")
        Assert-True ($null -ne $script:__t3SetState -and $script:__t3SetState.status -eq 'stopped') 'stopped transition should persist status=stopped'
        Assert-True ($snap.L2 -eq $null -and $snap.DriverVersion -eq [uint32]0x00030200) 'aux fields should still be present on state-machine paths'
    }

    Check 'T3 ui-charts: module functions and nice axis max helper' {
        Assert-True (Test-Path -LiteralPath $uiChartsPath -PathType Leaf) 'ui-charts.ps1 missing'
        . $uiChartsPath
        $cases = @(
            @{ In = [double]0.0; Out = [double]1.0 },
            @{ In = [double]0.5; Out = [double]1.0 },
            @{ In = [double]1.0; Out = [double]1.0 },
            @{ In = [double]1.01; Out = [double]2.0 },
            @{ In = [double]2.0; Out = [double]2.0 },
            @{ In = [double]2.1; Out = [double]2.5 },
            @{ In = [double]4.9; Out = [double]5.0 },
            @{ In = [double]5.1; Out = [double]10.0 },
            @{ In = [double]12.0; Out = [double]20.0 },
            @{ In = [double]23.0; Out = [double]25.0 },
            @{ In = [double]99.0; Out = [double]100.0 },
            @{ In = [double]250.0; Out = [double]250.0 },
            @{ In = [double]::NaN; Out = [double]1.0 }
        )
        foreach ($case in $cases) {
            $got = Get-BcChartNiceMax -Value $case.In
            Assert-True ([double]$got -eq $case.Out) ("nice max({0})={1}, expected {2}" -f $case.In, $got, $case.Out)
        }
        Assert-True ([double](Get-BcChartNiceMax -Value -5.0) -eq 1.0) 'negative max should clamp to 1'
        Assert-True (Test-Path -LiteralPath $uiSamplerPath -PathType Leaf) 'ui-sampler.ps1 missing'
        . $uiSamplerPath
        Assert-True ($null -ne (Get-Command Start-BcUiMonitor -CommandType Function)) 'Start-BcUiMonitor missing'
        Assert-True ($null -ne (Get-Command Get-BcSampleFromMonitor -CommandType Function)) 'Get-BcSampleFromMonitor missing'
    }

    Check 'T3 ui-sampler: Get-BcSampleFromMonitor and startup validation' {
        Assert-True (Test-Path -LiteralPath $uiSamplerPath -PathType Leaf) 'ui-sampler.ps1 missing'
        . $uiSamplerPath
        Assert-True ($null -eq (Get-BcSampleFromMonitor -Sync $null)) 'null sync should return null'
        $emptySync = [hashtable]::Synchronized(@{ LatestSample = $null })
        Assert-True ($null -eq (Get-BcSampleFromMonitor -Sync $emptySync)) 'null LatestSample should return null'
        $noKey = [hashtable]::Synchronized(@{})
        Assert-True ($null -eq (Get-BcSampleFromMonitor -Sync $noKey)) 'missing LatestSample key should return null'
        $obj = [pscustomobject]@{ Ready = $true; VolumeId = 7 }
        $sync = [hashtable]::Synchronized(@{ LatestSample = $obj })
        function Find-BcReadyL2Volume { throw 'Get-BcSampleFromMonitor must not call driver helpers' }
        $got = Get-BcSampleFromMonitor -Sync $sync
        Assert-True ([object]::ReferenceEquals($got, $obj)) 'Get-BcSampleFromMonitor should return the published sample object'
        $badDir = Join-Path $tempRoot ('t3-missing-' + [guid]::NewGuid().ToString('N'))
        $threw = $false
        $msg = ''
        try { [void](Start-BcUiMonitor -LibDir $badDir -IntervalMs 50 -SnapshotTicks 1) } catch { $threw = $true; $msg = $_.Exception.Message }
        Assert-True $threw 'Start-BcUiMonitor should throw for missing LibDir'
        Assert-True ($msg -like '*监视器*') ('startup error message should mention 监视器: ' + $msg)
        $incompleteDir = Join-Path $tempRoot ('t3-incomplete-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $incompleteDir -Force)
        $threw2 = $false
        $msg2 = ''
        try { [void](Start-BcUiMonitor -LibDir $incompleteDir -IntervalMs 50 -SnapshotTicks 1) } catch { $threw2 = $true; $msg2 = $_.Exception.Message }
        Assert-True $threw2 'Start-BcUiMonitor should throw when dependency files are missing'
        Assert-True ($msg2 -like '*监视器*') ('incomplete lib error message should mention 监视器: ' + $msg2)
    }

    Check 'T3 ui-sampler: background monitor publishes samples, refreshes and stops promptly' {
        $fakeDir = Join-Path $tempRoot ('t3-fake-' + [guid]::NewGuid().ToString('N'))
        $fakeLib = Join-Path $fakeDir 'lib'
        [void](New-Item -ItemType Directory -Path $fakeLib -Force)
        New-BcT3FakeLib -Dir $fakeLib -UseRealUiState $true
        $oldFakeDir = $env:BC_T3_FAKE_DIR
        $oldRealLib = $env:BC_T3_REAL_LIB
        $mon = $null
        try {
            $env:BC_T3_FAKE_DIR = $fakeDir
            $env:BC_T3_REAL_LIB = $lib
            Write-BcT3Json (Join-Path $fakeDir 'l2.json') ([ordered]@{ ready = $true; VolumeId = 2; TotalBytes = 536870912; UsedBytes = 134217728; TotalBlocks = 131072 })
            Write-BcT3Json (Join-Path $fakeDir 'stats.json') ([ordered]@{ ReadCount = 1000; ReadHitCount = 900; ReadMissCount = 100; ReadBytes = 10485760; ReadHitBytes = 9437184; WriteCount = 7; WriteBytes = 4096; FlushCount = 2; InvalidatedBlocks = 1; L2Errors = 0; BypassCount = 0; L2ReadCount = 50; L2WriteCount = 4; L2PopulateCount = 3 })
            Write-BcT3Json (Join-Path $fakeDir 'state.json') ([ordered]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]536870912; jobId = ''; lastError = ''; bootTimeAtInstall = ''; updatedAt = '' })
            $mon = Start-BcUiMonitor -LibDir $fakeLib -IntervalMs 80 -SnapshotTicks 1000
            Assert-True ($null -ne $mon) 'Start-BcUiMonitor returned null'
            Assert-True ($mon.Sync -is [hashtable] -and $mon.Sync.IsSynchronized) 'Sync must be a synchronized hashtable'
            foreach ($k in @('Stop','LatestSample','LatestSnapshot','SampleTime','SnapshotTime','LastError','LastErrorTime','RefreshRequested')) {
                Assert-True ($mon.Sync.ContainsKey($k)) "Sync missing key $k"
            }
            Assert-True (Wait-BcT3Condition { $null -ne $mon.Sync.LatestSample } 6000) ('timeout waiting for sample; LastError=' + $mon.Sync.LastError)
            Assert-True (Wait-BcT3Condition { $null -ne $mon.Sync.LatestSnapshot } 6000) ('timeout waiting for snapshot; LastError=' + $mon.Sync.LastError)
            $sample = Get-BcSampleFromMonitor -Sync $mon.Sync
            Assert-True ($null -ne $sample -and $sample.Ready -eq $true -and $sample.VolumeId -eq 2) 'published sample should be ready on volume 2'
            Assert-True ($sample.TotalBlocks -eq [uint32]131072 -and $sample.UsedBytes -eq [uint64]134217728) ("sample size fields wrong: blocks=$($sample.TotalBlocks) used=$($sample.UsedBytes)")
            Assert-True ($sample.ReadCount -eq [uint64]1000 -and $sample.ReadHitCount -eq [uint64]900 -and $sample.ReadBytes -eq [uint64]10485760 -and $sample.L2ReadCount -eq [uint64]50 -and $sample.L2WriteCount -eq [uint64]4) 'flattened counters wrong'
            Assert-True ($sample.BypassCount -eq [uint64]0 -and $sample.InvalidatedBlocks -eq [uint64]1 -and $sample.L2PopulateCount -eq [uint64]3) 'remaining flattened counters wrong'
            Assert-True ($null -ne $sample.Stats -and $sample.Stats.ReadCount -eq [uint64]1000) 'nested Stats wrong'
            Assert-True ($null -ne $sample.L2 -and $sample.L2.TotalBlocks -eq [uint32]131072) 'nested L2 wrong'
            Assert-True ($sample.Time -is [datetime]) 'sample Time missing'
            Assert-True ($mon.Sync.SampleTime -eq $sample.Time) 'SampleTime should equal sample.Time'
            $snap = $mon.Sync.LatestSnapshot
            Assert-True ($snap.Key -eq 'running' -and $snap.Title -eq '加速运行中') ("snapshot wrong: key=$($snap.Key) title=$($snap.Title)")
            Assert-True ($snap.DriverVersion -eq [uint32]0x00030200 -and $snap.DriverSupportsV3 -eq $true) 'snapshot driver fields wrong'
            Assert-True ($snap.Admin -eq $true -and $snap.TestSigning -eq $false) 'snapshot admin/test signing wrong'
            Assert-True ($snap.TotalRamBytes -eq [int64]17179869184 -and $snap.FreeRamBytes -eq [int64]4294967296 -and $snap.UsedRamBytes -eq [int64]12884901888) 'snapshot memory fields wrong'
            Assert-True ($null -ne $snap.L2 -and $null -ne $snap.Ready -and $snap.L2.VolumeId -eq 2) 'snapshot should carry L2/Ready'
            Assert-True ([string]::IsNullOrEmpty([string]$mon.Sync.LastError)) ('unexpected LastError: ' + $mon.Sync.LastError)
            # 更新 fake 统计文件，LatestSample 应随下一 tick 变化
            Write-BcT3Json (Join-Path $fakeDir 'stats.json') ([ordered]@{ ReadCount = 2000; ReadHitCount = 1500; ReadMissCount = 500; ReadBytes = 20971520; ReadHitBytes = 15728640; WriteCount = 8; WriteBytes = 8192; FlushCount = 2; InvalidatedBlocks = 1; L2Errors = 0; BypassCount = 0; L2ReadCount = 80; L2WriteCount = 9; L2PopulateCount = 3 })
            Assert-True (Wait-BcT3Condition { $null -ne $mon.Sync.LatestSample -and $mon.Sync.LatestSample.ReadCount -eq [uint64]2000 } 4000) 'LatestSample did not refresh after stats change'
            $sample2 = Get-BcSampleFromMonitor -Sync $mon.Sync
            Assert-True ($sample2.ReadHitCount -eq [uint64]1500 -and $sample2.L2ReadCount -eq [uint64]80) 'refreshed counters wrong'
            # RefreshNow / RefreshRequested 应立即触发快照，而无需等 1000 tick
            $t1 = $mon.Sync.SnapshotTime
            Write-BcT3Json (Join-Path $fakeDir 'state.json') ([ordered]@{ status = 'failed'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]536870912; jobId = ''; lastError = 't3 boom'; bootTimeAtInstall = ''; updatedAt = '' })
            $mon.RefreshNow()
            Assert-True (Wait-BcT3Condition { $null -ne $mon.Sync.LatestSnapshot -and $mon.Sync.LatestSnapshot.Key -eq 'partial_failed' } 4000) ('RefreshRequested snapshot not applied; key=' + $mon.Sync.LatestSnapshot.Key)
            Assert-True ($mon.Sync.SnapshotTime -gt $t1) 'SnapshotTime did not advance on refresh'
            Assert-True ($mon.Sync.RefreshRequested -eq $false) 'RefreshRequested should reset after refresh'
            Assert-True ($mon.Sync.LatestSnapshot.Message -like '*t3 boom*') 'refreshed snapshot content wrong'
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $mon.Stop()
            $sw.Stop()
            Assert-True ($sw.ElapsedMilliseconds -lt 2000) ("Stop took {0} ms" -f $sw.ElapsedMilliseconds)
            Assert-True ($mon.Sync.Stop -eq $true) 'Sync.Stop should be true after Stop'
            $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
            $mon.Stop()
            $sw2.Stop()
            Assert-True ($sw2.ElapsedMilliseconds -lt 500) ("second Stop took {0} ms" -f $sw2.ElapsedMilliseconds)
            $mon = $null
        } finally {
            if ($null -ne $mon) { try { $mon.Stop() } catch { } }
            $env:BC_T3_FAKE_DIR = $oldFakeDir
            $env:BC_T3_REAL_LIB = $oldRealLib
        }
    }

    Check 'T3 ui-sampler: not-ready gap sample, error capture and recovery' {
        $fakeDir = Join-Path $tempRoot ('t3-fake-' + [guid]::NewGuid().ToString('N'))
        $fakeLib = Join-Path $fakeDir 'lib'
        [void](New-Item -ItemType Directory -Path $fakeLib -Force)
        New-BcT3FakeLib -Dir $fakeLib -UseRealUiState $true
        $oldFakeDir = $env:BC_T3_FAKE_DIR
        $oldRealLib = $env:BC_T3_REAL_LIB
        $mon = $null
        try {
            $env:BC_T3_FAKE_DIR = $fakeDir
            $env:BC_T3_REAL_LIB = $lib
            Write-BcT3Json (Join-Path $fakeDir 'state.json') ([ordered]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDataBytes = [int64]536870912; jobId = ''; lastError = ''; bootTimeAtInstall = ''; updatedAt = '' })
            $mon = Start-BcUiMonitor -LibDir $fakeLib -IntervalMs 80 -SnapshotTicks 1000
            Assert-True (Wait-BcT3Condition { $null -ne $mon.Sync.LatestSample } 6000) ('no initial sample; LastError=' + $mon.Sync.LastError)
            $sample = Get-BcSampleFromMonitor -Sync $mon.Sync
            Assert-True ($sample.Ready -eq $false -and $sample.VolumeId -eq -1 -and $sample.TotalBlocks -eq 0 -and $sample.UsedBytes -eq 0 -and $null -eq $sample.Stats) 'missing L2 should publish not-ready gap sample'
            Assert-True ($sample.ReadCount -eq 0 -and $sample.L2ReadCount -eq 0 -and $null -eq $sample.L2) 'not-ready sample counters should be zero'
            # 只提供就绪 L2，但不提供 stats.json → helper 抛错，监视器不退出并发布 gap 样本
            Write-BcT3Json (Join-Path $fakeDir 'l2.json') ([ordered]@{ ready = $true; VolumeId = 2; TotalBytes = 536870912; UsedBytes = 134217728; TotalBlocks = 131072 })
            Assert-True (Wait-BcT3Condition { -not [string]::IsNullOrEmpty([string]$mon.Sync.LastError) } 4000) 'LastError not recorded when stats helper throws'
            Assert-True ($mon.Sync.LastError -like '*fake stats.json missing*') ('LastError should carry helper message: ' + $mon.Sync.LastError)
            Assert-True ($null -ne $mon.Sync.LastErrorTime) 'LastErrorTime should be set'
            $errSample = Get-BcSampleFromMonitor -Sync $mon.Sync
            Assert-True ($errSample.Ready -eq $false -and $errSample.VolumeId -eq -1 -and $null -eq $errSample.Stats) 'stats failure must publish a gap sample'
            # 恢复 stats.json → 监视器自动恢复，LastError 清空
            Write-BcT3Json (Join-Path $fakeDir 'stats.json') ([ordered]@{ ReadCount = 10; ReadHitCount = 8; ReadMissCount = 2; ReadBytes = 4096; ReadHitBytes = 3276; WriteCount = 0; WriteBytes = 0; FlushCount = 0; InvalidatedBlocks = 0; L2Errors = 0; BypassCount = 0; L2ReadCount = 1; L2WriteCount = 0; L2PopulateCount = 0 })
            Assert-True (Wait-BcT3Condition { $s = $mon.Sync.LatestSample; $null -ne $s -and $s.Ready -eq $true -and $s.ReadCount -eq [uint64]10 -and [string]::IsNullOrEmpty([string]$mon.Sync.LastError) } 4000) 'monitor did not recover after stats.json restored'
            $recSample = Get-BcSampleFromMonitor -Sync $mon.Sync
            Assert-True ($recSample.ReadHitCount -eq [uint64]8 -and $recSample.L2ReadCount -eq [uint64]1) 'recovered counters wrong'
            Assert-True ($null -eq $mon.Sync.LastErrorTime) 'LastErrorTime should clear after recovery'
            $mon.Stop()
            $mon = $null
        } finally {
            if ($null -ne $mon) { try { $mon.Stop() } catch { } }
            $env:BC_T3_FAKE_DIR = $oldFakeDir
            $env:BC_T3_REAL_LIB = $oldRealLib
        }
    }

} finally {
    $env:ProgramData = $oldProgramData
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed -gt 0) {
    Write-Host ("UNIT FAILED: $failed")
    exit 1
}
Write-Host 'UNIT PASSED'

# ===== Task 3 review fix M2 regression (appended after existing suite; existing lines untouched) =====
$script:__t3FixCimCalls = 0
$script:__t3FixFindCalls = 0
$script:__t3FixVersionMode = 'ok'
$script:__t3FixMemMode = 'normal'
$script:__t3FixL2Mode = 'null'

function Get-BcCtrlVersion {
    if ($script:__t3FixVersionMode -eq 'throw') { throw 'probe-version-fail' }
    return [uint32]3
}
function Test-BcDriverSupportsV3 {
    param($Version)
    return ([uint32]$Version -ge [uint32]3)
}
function Test-BcTestSigningActive { return $true }
function Get-CimInstance {
    param([string]$ClassName, $ErrorAction)
    $script:__t3FixCimCalls++
    if ($script:__t3FixMemMode -eq 'throw') { throw 'probe-memory-fail' }
    if ($script:__t3FixMemMode -eq 'null') { return $null }
    return [pscustomobject]@{ TotalVisibleMemorySize = [int64]8388608; FreePhysicalMemory = [int64]2097152 }
}
function Get-BcDiskInventory {
    return @([pscustomobject]@{ Number = 0; FriendlyName = 'probe-fake-disk' })
}
function Get-BcCacheCandidates { param($Disks) return @() }
function Get-BcTargetCandidates { param($Disks) return @() }
function Test-BcResizeJournalInterrupted { return $false }
function Read-BcResizeJournal { return $null }
function Test-BcAdministrator { return $true }
function Get-BcState {
    return [pscustomobject]@{
        status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'
        cacheDataBytes = [int64]536870912; jobId = ''; lastError = ''
        bootTimeAtInstall = ''; updatedAt = ''
    }
}
function Test-BcServiceExists { return $true }
function Test-BcFilterRegistered { return $true }
function Get-BcParameters {
    return [pscustomobject]@{ TargetVolume = 'F:'; AutoL2Path = 'G:\blockcache.bin' }
}
function Get-BcCurrentBootTimeUtc { return [datetime]::UtcNow.AddSeconds(-500) }
function Get-BcScState { return 'Running' }
function Find-BcReadyL2Volume {
    $script:__t3FixFindCalls++
    if ($script:__t3FixL2Mode -eq 'throw') { throw 'probe-l2-fail' }
    if ($script:__t3FixL2Mode -eq 'forbidden') { throw 'probe-l2-should-not-run' }
    if ($script:__t3FixL2Mode -eq 'ok') {
        return [pscustomobject]@{ VolumeId = 3; TotalBytes = [uint64]536870912; UsedBytes = [uint64]268435456; TotalBlocks = [uint32]131072; BlockSize = [uint32]4096 }
    }
    return $null
}
function Get-BcVolumeStats {
    param([int]$VolumeId = 0)
    return [pscustomobject]@{ VolumeId = $VolumeId; ReadCount = [uint64]100; ReadHitCount = [uint64]80; ReadMissCount = [uint64]20; ReadBytes = [uint64]409600; ReadHitBytes = [uint64]327680; L2ReadCount = [uint64]10 }
}

Check 'T3-fix M2: memory null result and L2 query exception recorded in AuxErrors' {
    $script:__t3FixVersionMode = 'ok'
    $script:__t3FixMemMode = 'null'
    $script:__t3FixL2Mode = 'throw'
    $script:__t3FixCimCalls = 0
    $script:__t3FixFindCalls = 0
    $snap = Get-BcUiSnapshot
    Assert-True ($null -ne $snap) 'snapshot null'
    Assert-True ($script:__t3FixCimCalls -eq 1) ('fake Get-CimInstance not called: ' + $script:__t3FixCimCalls)
    Assert-True ($script:__t3FixFindCalls -eq 1) ('Find-BcReadyL2Volume call count: ' + $script:__t3FixFindCalls)
    Assert-True ($snap.TotalRamBytes -eq [int64]0 -and $snap.FreeRamBytes -eq [int64]0 -and $snap.UsedRamBytes -eq [int64]0) 'null memory query should yield zero bytes'
    Assert-True (@($snap.AuxErrors | Where-Object { $_ -like 'Memory:*' -and $_ -like '*空结果*' }).Count -eq 1) ('Memory null result not recorded: ' + (@($snap.AuxErrors) -join '; '))
    Assert-True (@($snap.AuxErrors | Where-Object { $_ -like 'L2:*' -and $_ -like '*probe-l2-fail*' }).Count -eq 1) ('L2 exception not recorded: ' + (@($snap.AuxErrors) -join '; '))
    Assert-True ($null -eq $snap.L2 -and $null -eq $snap.Ready) 'failed L2 lookup must leave Ready/L2 null'
    Assert-True ($snap.DriverVersion -eq [uint32]3 -and $snap.DriverSupportsV3 -eq $true) 'driver version fields degraded'
    Assert-True (@($snap.AuxErrors | Where-Object { $_ -like 'DriverVersion:*' -or $_ -like 'DriverSupportsV3:*' }).Count -eq 0) ('unexpected driver error: ' + (@($snap.AuxErrors) -join '; '))
}
Check 'T3-fix M2: version failure skips L2 lookup and memory exception remains recorded' {
    $script:__t3FixVersionMode = 'throw'
    $script:__t3FixMemMode = 'normal'
    $script:__t3FixL2Mode = 'forbidden'
    $script:__t3FixCimCalls = 0
    $script:__t3FixFindCalls = 0
    $snap = Get-BcUiSnapshot
    Assert-True ($script:__t3FixFindCalls -eq 0) ('Find-BcReadyL2Volume must not run when version query fails: ' + $script:__t3FixFindCalls)
    Assert-True ($snap.DriverVersion -eq [uint32]0 -and $snap.DriverSupportsV3 -eq $false) 'failed driver query fields wrong'
    Assert-True (@($snap.AuxErrors | Where-Object { $_ -like 'DriverVersion:*' -and $_ -like '*probe-version-fail*' }).Count -eq 1) ('DriverVersion error missing: ' + (@($snap.AuxErrors) -join '; '))
    Assert-True (@($snap.AuxErrors | Where-Object { $_ -like 'L2:*' }).Count -eq 0) ('L2 error should be absent when skip: ' + (@($snap.AuxErrors) -join '; '))
    Assert-True ($snap.TotalRamBytes -eq [int64]8589934592 -and $snap.FreeRamBytes -eq [int64]2147483648 -and $snap.UsedRamBytes -eq [int64]6442450944) 'normal memory conversion wrong'
    Assert-True (@($snap.AuxErrors | Where-Object { $_ -like 'Memory:*' }).Count -eq 0) ('unexpected memory error: ' + (@($snap.AuxErrors) -join '; '))

    $script:__t3FixVersionMode = 'ok'
    $script:__t3FixMemMode = 'throw'
    $script:__t3FixL2Mode = 'null'
    $snap2 = Get-BcUiSnapshot
    Assert-True ($snap2.TotalRamBytes -eq [int64]0 -and $snap2.FreeRamBytes -eq [int64]0 -and $snap2.UsedRamBytes -eq [int64]0) 'memory throw should yield zero bytes'
    Assert-True (@($snap2.AuxErrors | Where-Object { $_ -like 'Memory:*' -and $_ -like '*probe-memory-fail*' }).Count -eq 1) ('Memory exception missing: ' + (@($snap2.AuxErrors) -join '; '))
}
Check 'T3-fix M2: successful snapshot keeps AuxErrors empty' {
    $script:__t3FixVersionMode = 'ok'
    $script:__t3FixMemMode = 'normal'
    $script:__t3FixL2Mode = 'ok'
    $script:__t3FixCimCalls = 0
    $script:__t3FixFindCalls = 0
    $snap = Get-BcUiSnapshot
    Assert-True ($script:__t3FixCimCalls -eq 1 -and $script:__t3FixFindCalls -eq 1) 'helpers not called in happy path'
    Assert-True ($snap.DriverVersion -eq [uint32]3 -and $snap.DriverSupportsV3 -eq $true -and $snap.TestSigning -eq $true -and $snap.Admin -eq $true) 'driver/admin fields wrong'
    Assert-True ($null -ne $snap.L2 -and $null -ne $snap.Ready -and $snap.Ready.VolumeId -eq 3) 'ready L2 missing'
    Assert-True ($snap.TotalRamBytes -eq [int64]8589934592 -and $snap.FreeRamBytes -eq [int64]2147483648 -and $snap.UsedRamBytes -eq [int64]6442450944) 'memory fields wrong'
    Assert-True (@($snap.AuxErrors).Count -eq 0) ('AuxErrors should be empty: ' + (@($snap.AuxErrors) -join '; '))
    Assert-True (@($snap.Disks).Count -eq 1 -and @($snap.CacheCandidates).Count -eq 0 -and @($snap.TargetCandidates).Count -eq 0) 'list fields wrong'
    Assert-True ($snap.Key -eq 'running' -and $snap.Title -eq '加速运行中') ('legacy state semantics degraded: ' + [string]$snap.Key)
}
if ($failed -gt 0) {
    Write-Host ("UNIT FAILED: $failed (task3-fix)")
    exit 1
}
Write-Host 'TASK3-FIX M2 PASSED'

# ===========================================================================
# Task 4: UI application layer (entry rewrite, presenter, jobs, M4 async stop)
# Appended only; all existing 105 + T1 + T2 + T3 assertions above are unchanged.
# ===========================================================================
$t4AppPath = Join-Path $lib 'ui-app.ps1'
$t4EntryPath = Join-Path $root 'product\app\ui.ps1'

Check 'T4: ui.ps1 entry and lib/ui-app.ps1 exist, UTF-8 BOM, LF-only, PS5.1 parser 0 errors' {
    foreach ($p in @($t4EntryPath, $t4AppPath)) {
        Assert-True (Test-Path -LiteralPath $p) "missing $p"
        $bytes = [System.IO.File]::ReadAllBytes($p)
        Assert-True ($bytes.Length -gt 200) "too small: $p ($($bytes.Length))"
        Assert-True ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "missing UTF-8 BOM: $p"
        $crCount = 0
        for ($bi = 0; $bi -lt $bytes.Length; $bi++) { if ($bytes[$bi] -eq 13) { $crCount++ } }
        Assert-True ($crCount -eq 0) "CR bytes found in $p ($crCount)"
        $parseTokens = $null; $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$parseTokens, [ref]$parseErrors)
        Assert-True ($parseErrors.Count -eq 0) ("parse errors in $p : " + (($parseErrors | ForEach-Object { $_.Message }) -join '; '))
    }
}

$t4EntryText = ''
$t4AppText = ''
if (Test-Path -LiteralPath $t4EntryPath) { $t4EntryText = [System.IO.File]::ReadAllText($t4EntryPath, [System.Text.Encoding]::UTF8) }
if (Test-Path -LiteralPath $t4AppPath) { $t4AppText = [System.IO.File]::ReadAllText($t4AppPath, [System.Text.Encoding]::UTF8) }

Check 'T4: ui.ps1 is a thin entry preserving elevation, mutex, error exit semantics, load order' {
    Assert-True ($t4EntryText.Length -gt 0) 'ui.ps1 empty'
    Assert-True ($t4EntryText -notmatch '<Window') 'ui.ps1 must no longer contain inline Window XAML'
    Assert-True ($t4EntryText -notmatch 'function\s+Get-BcUiSnapshot') 'ui.ps1 must not define Get-BcUiSnapshot anymore'
    foreach ($token in @('param([switch]$Elevated)', '-Verb RunAs', 'Global\BlockCacheUi', 'ReleaseMutex', 'Initialize-BcWpfApplication', 'Read-BcXamlFile', 'Start-BcUiApp', 'Get-BcDriverIsTestSigned', 'Get-BcIsHyperV', 'Start-BcLog', 'exit 0', 'exit 1', 'MessageBox')) {
        Assert-True ($t4EntryText.Contains($token)) "ui.ps1 missing token: $token"
    }
    $order = @('common.ps1','disks.ps1','driverctl.ps1','ui-model.ps1','ui-state.ps1','ui-xaml.ps1','ui-charts.ps1','ui-sampler.ps1','ui-app.ps1','Start-BcUiApp')
    $last = -1
    foreach ($token in $order) {
        $idx = $t4EntryText.IndexOf($token, [System.StringComparison]::Ordinal)
        Assert-True ($idx -gt $last) "ui.ps1 load/order violation at $token (idx=$idx, last=$last)"
        $last = $idx
    }
}

Check 'T4: ui-app.ps1 stays view-only (no WMI/driver/capacity sampling) and has no sync Monitor.Stop call' {
    Assert-True ($t4AppText.Length -gt 0) 'ui-app.ps1 empty'
    foreach ($forbidden in @('Get-CimInstance','Get-Disk','Get-BcVolumeStats','Get-BcL2State')) {
        Assert-True (-not $t4AppText.Contains($forbidden)) "ui-app.ps1 must not contain $forbidden"
    }
    Assert-True ($t4AppText -notmatch '\$(?:script:)?Monitor\s*\.\s*Stop\s*\(') 'ui-app.ps1 must not call $Monitor.Stop( synchronously'
    foreach ($required in @('Start-BcUiApp','Update-BcMainUi','Start-BcUiJob','Update-BcJobUi','Complete-BcUiJob','Update-BcJobProgress','Confirm-BcDialog','Confirm-BcTestSigningConsent','Add-BcTestSignedPhysicalArg','Invoke-BcUninstallFlow','Invoke-BcRebootNow','Invoke-BcUiStopFallback','Start-BcMonitorStopAsync','Wait-BcMonitorStopAsync','Get-BcUiStatusKey','Get-BcUiShortcutAction','Get-BcUiMemoryModel')) {
        Assert-True ($t4AppText -match ('function\s+' + [regex]::Escape($required) + '\b')) "ui-app.ps1 missing function $required"
    }
}

Check 'T4: frozen Task2/T3 UI files unchanged (model/xaml/styles/main/wizard/options)' {
    $expected = @{
        'product\app\lib\ui-model.ps1' = '8D1E69BBAC55C58D8AC48AFDC6AF5AF252B554BE5FD12D05FD07C4188492B5D5'
        'product\app\lib\ui-xaml.ps1' = '64FA382CB773C2BC2750AAEACC38235F1344CAAC8C2B692190CBEDEF0BAA1A02'
        'product\app\ui\main.xaml' = 'A6252B9013F958150805EC84A76D63BCF4012FDD0512FE6FAC68A48F54CEEE3E'
        'product\app\ui\styles.xaml' = 'E9313981051DAF06238BC149B229402B8024E5CF2A318C1C0CCFBE8020AA4EE4'
        'product\app\ui\wizard.xaml' = '3BF5264334667CCFD73478D15E1D818852799952A22EEF7102AA00602904294A'
        'product\app\ui\options.xaml' = '946E62B5D2945DAB74B1B9C107227E392016641B7D4C440B8FE2F87B5ADC42BC'
    }
    foreach ($rel in $expected.Keys) {
        $fp = Join-Path $root $rel
        Assert-True (Test-Path -LiteralPath $fp) "missing frozen file $rel"
        $actual = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash
        Assert-True ($actual -eq $expected[$rel]) ("frozen file changed: $rel actual=$actual")
    }
}

if (Test-Path -LiteralPath $t4AppPath) { . $t4AppPath }

Check 'T4: ui-app.ps1 dot-sources without WPF/STA and exposes required functions' {
    foreach ($fn in @('Start-BcUiApp','Update-BcMainUi','Start-BcUiJob','Update-BcJobUi','Complete-BcUiJob','Update-BcJobProgress','Confirm-BcDialog','Confirm-BcTestSigningConsent','Add-BcTestSignedPhysicalArg','Invoke-BcUninstallFlow','Invoke-BcRebootNow','Invoke-BcUiStopFallback','Start-BcMonitorStopAsync','Wait-BcMonitorStopAsync','Get-BcUiStatusKey','Get-BcUiJobTitle','Get-BcUiMemoryModel','Get-BcUiShortcutAction','New-BcUiAppState','Request-BcUiRefresh')) {
        $cmd = Get-Command -Name $fn -CommandType Function -ErrorAction SilentlyContinue
        Assert-True ($null -ne $cmd) "function not loaded: $fn"
    }
}

Check 'T4: status key normalization and job titles' {
    Assert-True ((Get-BcUiStatusKey -Snapshot $null) -eq 'unconfigured') 'null snapshot'
    Assert-True ((Get-BcUiStatusKey -Snapshot ([pscustomobject]@{ Key = 'partial_failed' })) -eq 'failed') 'partial_failed should map to failed'
    Assert-True ((Get-BcUiStatusKey -Snapshot ([pscustomobject]@{ Key = 'Running' })) -eq 'running') 'case normalization'
    Assert-True ((Get-BcUiStatusKey -Snapshot ([pscustomobject]@{ Key = ''; State = [pscustomobject]@{ status = 'stopped' } })) -eq 'stopped') 'empty key should fall back to State.status'
    Assert-True ((Get-BcUiStatusKey -Snapshot ([pscustomobject]@{ Key = $null; State = [pscustomobject]@{ status = 'residual' } })) -eq 'residual') 'null key fallback'
    Assert-True ((Get-BcUiStatusKey -Snapshot ([pscustomobject]@{ Key = 'partial_failed'; State = [pscustomobject]@{ status = 'failed' } })) -eq 'failed') 'partial_failed normalization'
    $titles = @{ install = '安装'; reconfigure = '重新配置'; retry_install = '重试安装'; resize = '调整缓存容量'; stop = '停止'; uninstall = '卸载'; resume = '恢复'; repair = '重试启动'; update_driver = '更新驱动' }
    foreach ($k in $titles.Keys) {
        $t = Get-BcUiJobTitle -Kind $k
        Assert-True (-not [string]::IsNullOrWhiteSpace($t) -and $t.Contains($titles[$k])) "job title wrong for $k : $t"
    }
    Assert-True (-not [string]::IsNullOrWhiteSpace((Get-BcUiJobTitle -Kind 'something-else'))) 'unknown job title should still be non-empty'
}

Check 'T4: memory/index/driver/test-signing card model' {
    $snap = [pscustomobject]@{
        TotalRamBytes = [int64]17179869184; UsedRamBytes = [int64]8589934592; FreeRamBytes = [int64]8589934592
        DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true; TestSigning = $true
        L2 = [pscustomobject]@{ TotalBlocks = [int64]1048576 }
    }
    $m = Get-BcUiMemoryModel -Snapshot $snap
    Assert-True ($m.MemoryText -eq '内存占用：8.00 / 16.00 GiB') ('MemoryText=' + $m.MemoryText)
    Assert-True ($m.IndexText -eq '索引预估：16.0 MiB') ('IndexText=' + $m.IndexText)
    Assert-True ($m.DriverText -eq '驱动：3.2.0') ('DriverText=' + $m.DriverText)
    Assert-True ($m.TestSigningText -eq '测试签名：已启用') ('TestSigningText=' + $m.TestSigningText)
    $snap2 = [pscustomobject]@{ TotalRamBytes = [int64]0; UsedRamBytes = [int64]0; FreeRamBytes = [int64]0; DriverVersion = [uint32]0; TestSigning = $false; Ready = [pscustomobject]@{ TotalBlocks = [int64]0 } }
    $m2 = Get-BcUiMemoryModel -Snapshot $snap2
    Assert-True ($m2.MemoryText -eq '内存占用：—') ('MemoryText2=' + $m2.MemoryText)
    Assert-True ($m2.IndexText -eq '索引预估：—') ('IndexText2=' + $m2.IndexText)
    Assert-True ($m2.DriverText -eq '驱动：—') ('DriverText2=' + $m2.DriverText)
    Assert-True ($m2.TestSigningText -eq '测试签名：未启用') ('TestSigningText2=' + $m2.TestSigningText)
    $snap3 = [pscustomobject]@{ TestSigning = $null }
    $m3 = Get-BcUiMemoryModel -Snapshot $snap3
    Assert-True ($m3.TestSigningText -eq '测试签名：未知') ('TestSigningText3=' + $m3.TestSigningText)
    $m4 = Get-BcUiMemoryModel -Snapshot $null
    Assert-True ($m4.MemoryText -eq '内存占用：—' -and $m4.IndexText -eq '索引预估：—' -and $m4.DriverText -eq '驱动：—' -and $m4.TestSigningText -eq '测试签名：未知') 'null snapshot memory model wrong'
    $snapBlocks = [pscustomobject]@{ L2 = [pscustomobject]@{ TotalBlocks = [int64]0 }; Ready = [pscustomobject]@{ TotalBlocks = [int64]65536 } }
    $m5 = Get-BcUiMemoryModel -Snapshot $snapBlocks
    Assert-True ($m5.IndexText -eq '索引预估：1.0 MiB') ('Ready fallback index=' + $m5.IndexText)
}

Check 'T4: keyboard shortcut mapping respects modifiers and enabled state' {
    Assert-True ((Get-BcUiShortcutAction -Key 'F5' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'Refresh') 'F5'
    Assert-True ((Get-BcUiShortcutAction -Key 'N' -Modifiers 'Control' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'New') 'Ctrl+N'
    Assert-True ((Get-BcUiShortcutAction -Key 'N' -Modifiers 'Ctrl' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'New') 'Ctrl+N alias'
    Assert-True ((Get-BcUiShortcutAction -Key 'N' -Modifiers 'Control' -NewEnabled $false -DeleteEnabled $true -CapacityApplyEnabled $false) -eq '') 'disabled New'
    Assert-True ((Get-BcUiShortcutAction -Key 'N' -Modifiers 'Control,Shift' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'New') 'Ctrl+Shift+N'
    Assert-True ((Get-BcUiShortcutAction -Key 'N' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq '') 'plain N'
    Assert-True ((Get-BcUiShortcutAction -Key 'Delete' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $false) -eq 'Delete') 'Delete'
    Assert-True ((Get-BcUiShortcutAction -Key 'Delete' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $false -CapacityApplyEnabled $false) -eq '') 'disabled Delete'
    Assert-True ((Get-BcUiShortcutAction -Key 'Enter' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $false -CapacityApplyEnabled $true) -eq 'ApplyCapacity') 'Enter apply'
    Assert-True ((Get-BcUiShortcutAction -Key 'Return' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $false -CapacityApplyEnabled $true) -eq 'ApplyCapacity') 'Return apply'
    Assert-True ((Get-BcUiShortcutAction -Key 'Enter' -Modifiers 'None' -NewEnabled $true -DeleteEnabled $false -CapacityApplyEnabled $false) -eq '') 'Enter without edit panel'
    Assert-True ((Get-BcUiShortcutAction -Key 'S' -Modifiers 'Control' -NewEnabled $true -DeleteEnabled $true -CapacityApplyEnabled $true) -eq '') 'unmapped Ctrl+S'
    Assert-True ((Get-BcUiShortcutAction -Key 'F5' -Modifiers 'None' -NewEnabled $false -DeleteEnabled $false -CapacityApplyEnabled $false) -eq 'Refresh') 'F5 is always allowed'
}

Check 'T4: time-window combo mapping and app state factory' {
    Assert-True ((Get-BcUiWindowSecondsForIndex -Index 0) -eq 60) 'idx0'
    Assert-True ((Get-BcUiWindowSecondsForIndex -Index 1) -eq 120) 'idx1'
    Assert-True ((Get-BcUiWindowSecondsForIndex -Index 2) -eq 300) 'idx2'
    Assert-True ((Get-BcUiWindowSecondsForIndex -Index 9) -eq 120) 'idx fallback'
    $s = New-BcUiAppState
    Assert-True ($s.ChartWindowSeconds -eq 120 -and $s.SampleIntervalMs -eq 1000) 'defaults wrong'
    Assert-True ($s.LastProcessedSample -eq $null -and $s.LastDerived -eq $null -and $s.LastSnapshot -eq $null) 'initial fields wrong'
    Assert-True ($s.CloseAfterJob -eq $false) 'CloseAfterJob default'
    Assert-True ($s.HitPoints -is [System.Collections.ArrayList]) 'HitPoints type'
    Assert-True ($s.ReadPoints -is [System.Collections.ArrayList] -and $s.WritePoints -is [System.Collections.ArrayList]) 'throughput list types'
    Assert-True ($s.HitPoints.Count -eq 0 -and $s.ReadPoints.Count -eq 0 -and $s.WritePoints.Count -eq 0) 'lists should start empty'
    $s2 = New-BcUiAppState -ChartWindowSeconds 300 -SampleIntervalMs 500
    Assert-True ($s2.ChartWindowSeconds -eq 300 -and $s2.SampleIntervalMs -eq 500) 'custom state args ignored'
    Assert-True (-not [object]::ReferenceEquals($s.HitPoints, $s2.HitPoints)) 'state instances must not share lists'
}

# R2 C-2: real asynchronous monitor fixture (no main-session ScriptMethod Stop).
# The worker runs a private runspace that blocks in a native sleep; the pure .NET
# stop worker waits on the thread-safe Sync map / AsyncResult without blocking UI.
function New-T4AsyncStopMonitor {
    param([int]$SleepMs = 350, [string]$ThrowMessage = '')
    $sync = [hashtable]::Synchronized(@{ Stop = $false; Done = $false })
    $ps = [powershell]::Create()
    if (-not [string]::IsNullOrEmpty($ThrowMessage)) {
        [void]$ps.AddScript('param([hashtable]$Sync, [string]$Message) $Sync["Stop"] = $true; throw $Message').AddArgument($sync).AddArgument($ThrowMessage)
    } else {
        [void]$ps.AddScript('param([hashtable]$Sync, [int]$SleepMs) [System.Threading.Thread]::Sleep($SleepMs); $Sync["Done"] = $true').AddArgument($sync).AddArgument($SleepMs)
    }
    $handle = $ps.BeginInvoke()
    return [pscustomobject]@{ Stopped = $false; Sync = $sync; PowerShell = $ps; Handle = $handle; Runspace = $null }
}

Check 'T4 M4: Start-BcMonitorStopAsync returns immediately and completes in background' {
    $mon = New-T4AsyncStopMonitor -SleepMs 350
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $task = Start-BcMonitorStopAsync -Monitor $mon
    $startMs = $sw.ElapsedMilliseconds
    Assert-True ($null -ne $task) 'stop task is null'
    Assert-True ($startMs -lt 250) "Start-BcMonitorStopAsync blocked UI thread for $startMs ms"
    Assert-True ($task.Completed -eq $false) 'task should not be completed immediately'
    Assert-True ($task.TimedOut -eq $false) 'task should not start timed out'
    $done = Wait-BcMonitorStopAsync -StopTask $task -TimeoutMs 4000
    Assert-True ($done -eq $true) 'background stop did not complete within 4s'
    Assert-True ($task.Completed -eq $true) 'task.Completed should be true after wait'
    Assert-True ($mon.Stopped -eq $true -and [bool]$mon.Sync['Stop'] -eq $true -and [bool]$mon.Sync['Done'] -eq $true) 'real async monitor was not stopped via thread-safe Sync flag'
    Assert-True ([string]::IsNullOrEmpty([string]$task.Error)) ('unexpected task error: ' + [string]$task.Error)
    Assert-True ($null -eq $mon.PowerShell -and $null -eq $mon.Handle) 'stopped monitor handles should be released'
    $sw.Stop()
    Assert-True ($sw.ElapsedMilliseconds -lt 3000) ("wait took too long: $($sw.ElapsedMilliseconds) ms")
}

Check 'T4 M4: Wait timeout returns promptly, background stop can still finish later' {
    $mon = New-T4AsyncStopMonitor -SleepMs 700
    $task = Start-BcMonitorStopAsync -Monitor $mon
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $early = Wait-BcMonitorStopAsync -StopTask $task -TimeoutMs 80
    $waitMs = $sw.ElapsedMilliseconds
    Assert-True ($early -eq $false) 'wait should time out early'
    Assert-True ($task.TimedOut -eq $true) 'TimedOut flag should be set'
    Assert-True ($task.Completed -eq $false) 'task should still be running after early timeout'
    Assert-True ($waitMs -lt 450) "timeout wait blocked too long: $waitMs ms"
    $done = Wait-BcMonitorStopAsync -StopTask $task -TimeoutMs 4000
    Assert-True ($done -eq $true -and $task.Completed -eq $true) 'deferred completion not observed'
    Assert-True ($mon.Stopped -eq $true -and [bool]$mon.Sync['Done'] -eq $true) 'background Stop never completed'
}

Check 'T4 M4: null monitor/task safe; Stop exception captured without throwing' {
    Assert-True ($null -eq (Start-BcMonitorStopAsync -Monitor $null)) 'null monitor should produce null task'
    Assert-True ((Wait-BcMonitorStopAsync -StopTask $null -TimeoutMs 10) -eq $true) 'null task wait should succeed'
    $mon = New-T4AsyncStopMonitor -SleepMs 0 -ThrowMessage 'boom-stop'
    $task = Start-BcMonitorStopAsync -Monitor $mon
    $done = Wait-BcMonitorStopAsync -StopTask $task -TimeoutMs 4000
    Assert-True ($done -eq $true) 'failing stop should complete'
    Assert-True ($task.Completed -eq $true) 'failing stop task should be marked completed'
    Assert-True (-not [string]::IsNullOrEmpty([string]$task.Error) -and ([string]$task.Error).Contains('boom-stop')) ('Stop exception not captured: ' + [string]$task.Error)
}

Check 'T4: app root resolution points at product app directory' {
    $t4ExpectedAppDir = Join-Path $root 'product\app'
    Assert-True ((Get-BcUiAppRoot) -eq $t4ExpectedAppDir) ("Get-BcUiAppRoot=" + (Get-BcUiAppRoot) + ' expected=' + $t4ExpectedAppDir)
    Assert-True ((Get-BcUiAppRoot -LibDir ('C:\x\app\custom-lib')) -eq 'C:\x\app') 'explicit lib dir should resolve to its parent app directory'
    $t4AppSrc = [IO.File]::ReadAllText($t4AppPath, [Text.Encoding]::UTF8)
    Assert-True ($t4AppSrc.Contains('if ([string]::IsNullOrWhiteSpace($LibDir)) { $LibDir = $script:BcUiAppLibDir }')) 'Start-BcUiApp must default LibDir to the lib directory'
}

Check 'T4: busy-state read-only actions and no-sample chart reset wiring' {
    $t4AppSrc2 = [IO.File]::ReadAllText($t4AppPath, [Text.Encoding]::UTF8)
    Assert-True ($t4AppSrc2.Contains("'Refresh', 'Logs', 'About', 'Options', 'OpenCacheFolder'")) 'Options/OpenCacheFolder should remain reachable while a job runs'
    Assert-True ($t4AppSrc2.Contains('$State.HitPoints.Clear()') -and $t4AppSrc2.Contains('$State.ReadPoints.Clear()') -and $t4AppSrc2.Contains('$State.WritePoints.Clear()')) 'null sample should clear stale chart series'
}

# ===========================================================================
# Task 4 review fixes: M2 dialog defaults, M3 action guard, C1/I4 non-blocking
# UI paths, background job monitor runspace. Appended only.
# ===========================================================================
Check 'T4 review M2: Confirm-BcDialog checkbox defaults match the old baseline (RequireCheck/ShowCheck default true)' {
    $t4SrcM2 = [IO.File]::ReadAllText($t4AppPath, [Text.Encoding]::UTF8)
    Assert-True ($t4SrcM2 -match '\[bool\]\$RequireCheck\s*=\s*\$true') 'RequireCheck must default to $true'
    Assert-True ($t4SrcM2 -match '\[bool\]\$ShowCheck\s*=\s*\$true') 'ShowCheck must default to $true'
    Assert-True (-not ($t4SrcM2 -match '\[switch\]\$RequireCheck')) 'RequireCheck should not be a default-false switch'
    Assert-True (-not ($t4SrcM2 -match '\[switch\]\$ShowCheck')) 'ShowCheck should not be a default-false switch'
    Assert-True ($t4SrcM2.Contains("-RequireCheck:`$true -ShowCheck:`$true")) 'test-signing consent should pass explicit checkbox booleans'
}

Check 'T4 review M3: Test-BcUiActionAllowed enforces the status/action matrix before dispatch' {
    Assert-True ((Test-BcUiActionAllowed -Action 'New' -Status 'unconfigured') -eq $true) 'New in unconfigured'
    Assert-True ((Test-BcUiActionAllowed -Action 'New' -Status 'running') -eq $false) 'New in running'
    Assert-True ((Test-BcUiActionAllowed -Action 'Stop' -Status 'running') -eq $true) 'Stop in running'
    Assert-True ((Test-BcUiActionAllowed -Action 'Stop' -Status 'stopped') -eq $false) 'Stop in stopped'
    Assert-True ((Test-BcUiActionAllowed -Action 'StartResume' -Status 'stopped') -eq $true) 'StartResume in stopped'
    Assert-True ((Test-BcUiActionAllowed -Action 'StartResume' -Status 'abnormal') -eq $true) 'StartResume contextual RetryStart in abnormal'
    Assert-True ((Test-BcUiActionAllowed -Action 'StartResume' -Status 'failed') -eq $true) 'StartResume contextual RetryInstall in failed'
    Assert-True ((Test-BcUiActionAllowed -Action 'StartResume' -Status 'running') -eq $false) 'StartResume in running'
    Assert-True ((Test-BcUiActionAllowed -Action 'StartResume' -Status 'unconfigured') -eq $false) 'StartResume in unconfigured'
    Assert-True ((Test-BcUiActionAllowed -Action 'Delete' -Status 'residual') -eq $true) 'Delete button routes to Cleanup in residual'
    Assert-True ((Test-BcUiActionAllowed -Action 'Delete' -Status 'unconfigured') -eq $false) 'Delete in unconfigured'
    Assert-True ((Test-BcUiActionAllowed -Action 'Cleanup' -Status 'partial_failed') -eq $true) 'Cleanup in partial_failed context'
    Assert-True ((Test-BcUiActionAllowed -Action 'ApplyCapacity' -Status 'stopped') -eq $true) 'ApplyCapacity in stopped'
    Assert-True ((Test-BcUiActionAllowed -Action 'ApplyCapacity' -Status 'unconfigured') -eq $false) 'ApplyCapacity in unconfigured'
    Assert-True ((Test-BcUiActionAllowed -Action 'ApplyCapacity' -Status 'abnormal') -eq $false) 'ApplyCapacity in abnormal'
    Assert-True ((Test-BcUiActionAllowed -Action 'ClearCache' -Status 'running') -eq $true) 'ClearCache in running'
    Assert-True ((Test-BcUiActionAllowed -Action 'ClearCache' -Status 'stopped') -eq $false) 'ClearCache in stopped'
    Assert-True ((Test-BcUiActionAllowed -Action 'RetryInstall' -Status 'failed') -eq $true) 'RetryInstall in failed'
    Assert-True ((Test-BcUiActionAllowed -Action 'RetryStart' -Status 'abnormal') -eq $true) 'RetryStart in abnormal'
    Assert-True ((Test-BcUiActionAllowed -Action 'RebootNow' -Status 'pending_reboot') -eq $true) 'RebootNow in pending_reboot'
    Assert-True ((Test-BcUiActionAllowed -Action 'RebootNow' -Status 'running') -eq $false) 'RebootNow in running'
    Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'running') -eq $true) 'UpdateDriver in running'
    Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'installing') -eq $false) 'UpdateDriver in installing'
    Assert-True ((Test-BcUiActionAllowed -Action 'RecoverResize' -Status 'initializing') -eq $false) 'RecoverResize in initializing'
    foreach ($ro in @('Refresh', 'Logs', 'About', 'Options', 'OpenCacheFolder')) {
        Assert-True ((Test-BcUiActionAllowed -Action $ro -Status 'installing') -eq $true) "read-only $ro should stay allowed"
    }
    Assert-True ((Test-BcUiActionAllowed -Action 'Bogus' -Status 'running') -eq $false) 'unknown action must be rejected'
}

Check 'T4 review C1/I4: UI-thread paths contain no synchronous wait, sleep, file or process polling' {
    $t4AstTokens = $null; $t4AstErrors = $null
    $t4Ast = [System.Management.Automation.Language.Parser]::ParseFile($t4AppPath, [ref]$t4AstTokens, [ref]$t4AstErrors)
    $t4FnMap = @{}
    $t4Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object {
        if (-not $t4FnMap.ContainsKey($_.Name)) { $t4FnMap[$_.Name] = $_.Extent.Text }
    }
    foreach ($fnName in @('Start-BcUiApp', 'Update-BcJobProgress', 'Update-BcJobUi', 'Start-BcUiJob', 'Invoke-BcUiTimerTick', 'Stop-BcUiMonitorOnExit', 'Complete-BcMonitorStopTask')) {
        Assert-True ($t4FnMap.ContainsKey($fnName)) "missing function AST: $fnName"
    }
    $appBody = [string]$t4FnMap['Start-BcUiApp']
    Assert-True (-not $appBody.Contains('Wait-BcMonitorStopAsync')) 'Start-BcUiApp must not call Wait-BcMonitorStopAsync'
    Assert-True (-not $appBody.Contains('WaitOne')) 'Start-BcUiApp must not call WaitOne'
    Assert-True (-not $appBody.Contains('Start-Sleep')) 'Start-BcUiApp must not sleep'
    Assert-True ($appBody.Contains('Stop-BcUiMonitorOnExit') -and $appBody.Contains('Complete-BcMonitorStopTask')) 'Start-BcUiApp should use non-blocking stop helpers'
    $progressBody = [string]$t4FnMap['Update-BcJobProgress']
    foreach ($bad in @('Start-Sleep', 'Read-BcJobResult', 'Get-BcLogTail', 'HasExited', 'Invoke-BcUiStopFallback', '.Kill(', 'ReadAllText', 'ReadAllLines', 'Test-Path')) {
        Assert-True (-not $progressBody.Contains($bad)) "Update-BcJobProgress must not contain $bad"
    }
    Assert-True ($progressBody.Contains('AsyncState')) 'Update-BcJobProgress should consume the background AsyncState bag'
    $jobUiBody = [string]$t4FnMap['Update-BcJobUi']
    foreach ($bad in @('Get-BcLogTail', 'Test-Path', 'ReadAllText', 'ReadAllLines', 'Get-Content')) {
        Assert-True (-not $jobUiBody.Contains($bad)) "Update-BcJobUi must not read job files on UI thread: $bad"
    }
    $startJobBody = [string]$t4FnMap['Start-BcUiJob']
    Assert-True (-not $startJobBody.Contains('HasExited') -and -not $startJobBody.Contains('Start-Sleep')) 'Start-BcUiJob must not poll process'
    Assert-True ($startJobBody.Contains('Start-BcJobMonitorAsync')) 'Start-BcUiJob must start the background job monitor'
    $tickBody = [string]$t4FnMap['Invoke-BcUiTimerTick']
    Assert-True ($tickBody.Contains("`$sync['LastError']")) 'timer tick must read Sync LastError unconditionally'
    Assert-True (-not $tickBody.Contains('Wait-BcMonitorStopAsync') -and -not $tickBody.Contains('Start-Sleep')) 'timer tick must not block'
    $onExitBody = [string]$t4FnMap['Stop-BcUiMonitorOnExit']
    Assert-True (-not $onExitBody.Contains('WaitOne') -and -not $onExitBody.Contains('Wait-BcMonitorStopAsync') -and -not $onExitBody.Contains('EndInvoke')) 'Stop-BcUiMonitorOnExit must only start/reuse the async task'
    $completeStopBody = [string]$t4FnMap['Complete-BcMonitorStopTask']
    Assert-True (-not $completeStopBody.Contains('WaitOne')) 'Complete-BcMonitorStopTask must poll IsCompleted, never wait'
}

Check 'T4 review C1: Stop-BcUiMonitorOnExit returns at once; completion is non-blocking and idempotent' {
    $mon = New-T4AsyncStopMonitor -SleepMs 650
    $st = New-BcUiAppState
    $st.Monitor = $mon
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $task = Stop-BcUiMonitorOnExit -State $st
    $startMs = $sw.ElapsedMilliseconds
    Assert-True ($null -ne $task) 'Stop-BcUiMonitorOnExit returned null task'
    Assert-True ($startMs -lt 150) "Stop-BcUiMonitorOnExit blocked for $startMs ms"
    $again = Stop-BcUiMonitorOnExit -State $st
    Assert-True ([object]::ReferenceEquals($again, $task)) 'Stop-BcUiMonitorOnExit must reuse existing StopTask'
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $early = Complete-BcMonitorStopTask -StopTask $task
    Assert-True ($early -eq $false -and $sw2.ElapsedMilliseconds -lt 80) 'Complete-BcMonitorStopTask must return immediately while running'
    $done = Wait-BcMonitorStopAsync -StopTask $task -TimeoutMs 4000
    Assert-True ($done -eq $true -and $task.Completed -eq $true -and $mon.Stopped -eq $true -and [bool]$mon.Sync['Done'] -eq $true) 'background stop did not finish'
    Assert-True ((Complete-BcMonitorStopTask -StopTask $task) -eq $true) 'completion after done should be idempotent'
}

Check 'T4 review I4: background job monitor runspace tails log, parses result and reports exit without UI-thread IO' {
    $t4JobTmp = Join-Path ([IO.Path]::GetTempPath()) ('bc_t4_jobmon_' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($t4JobTmp)
    $taskA = $null; $taskB = $null
    try {
        $resA = Join-Path $t4JobTmp 'result-a.json'
        $logA = Join-Path $t4JobTmp 'job-a.log'
        $procA = [pscustomobject]@{ HasExited = $false; ExitCode = 0 }
        $jobA = [pscustomobject]@{ Id = 'fake-job-a'; Kind = 'resize'; ResultPath = $resA; LogPath = $logA; Process = $procA; Started = (Get-Date) }
        $swA = [System.Diagnostics.Stopwatch]::StartNew()
        $taskA = Start-BcJobMonitorAsync -Job $jobA
        $startMsA = $swA.ElapsedMilliseconds
        Assert-True ($null -ne $taskA) 'Start-BcJobMonitorAsync returned null'
        Assert-True ($startMsA -lt 350) "Start-BcJobMonitorAsync blocked for $startMsA ms"
        Assert-True ($null -ne $jobA.AsyncState -and $null -ne $jobA.AsyncTask) 'job should expose AsyncState/AsyncTask'
        [IO.File]::WriteAllText($logA, "line1`nresize-step-1`nresize-step-2`n", (New-Object System.Text.UTF8Encoding($false)))
        $tailSeen = $false
        for ($i = 0; $i -lt 60; $i++) {
            try { if (([string]$jobA.AsyncState['Tail']) -like '*resize-step-2*') { $tailSeen = $true; break } } catch { }
            Start-Sleep -Milliseconds 100
        }
        Assert-True $tailSeen ('background monitor did not tail log; tail=' + [string]$jobA.AsyncState['Tail'])
        [IO.File]::WriteAllText($resA, '{"ok":true,"message":"job ok","type":"resize"}', (New-Object System.Text.UTF8Encoding($false)))
        $doneSeen = $false
        for ($i = 0; $i -lt 60; $i++) {
            try { if ([bool]$jobA.AsyncState['Done']) { $doneSeen = $true; break } } catch { }
            Start-Sleep -Milliseconds 100
        }
        Assert-True $doneSeen 'background monitor did not observe result file'
        Assert-True ([bool]$jobA.AsyncState['Result'].ok -eq $true -and [string]$jobA.AsyncState['Result'].message -eq 'job ok') 'worker result mismatch'
        Assert-True ([string]::IsNullOrEmpty([string]$jobA.AsyncState['Error'])) ('worker error: ' + [string]$jobA.AsyncState['Error'])
        for ($i = 0; $i -lt 40 -and -not $taskA.Handle.IsCompleted; $i++) { Start-Sleep -Milliseconds 50 }
        Assert-True ($taskA.Handle.IsCompleted -eq $true) 'worker runspace did not finish after Done'
        try { $taskA.PowerShell.Dispose() } catch { }

        $resB = Join-Path $t4JobTmp 'result-b.json'
        $logB = Join-Path $t4JobTmp 'job-b.log'
        $procB = [pscustomobject]@{ HasExited = $false; ExitCode = 7 }
        $jobB = [pscustomobject]@{ Id = 'fake-job-b'; Kind = 'repair'; ResultPath = $resB; LogPath = $logB; Process = $procB; Started = (Get-Date) }
        $taskB = Start-BcJobMonitorAsync -Job $jobB
        Start-Sleep -Milliseconds 350
        $procB.HasExited = $true
        $exitSeen = $false
        for ($i = 0; $i -lt 60; $i++) {
            try { if ([bool]$jobB.AsyncState['Done']) { $exitSeen = $true; break } } catch { }
            Start-Sleep -Milliseconds 100
        }
        Assert-True $exitSeen 'background monitor did not report exited process without result'
        $resObj = $jobB.AsyncState['Result']
        Assert-True ([bool]$resObj.ok -eq $false -and ([string]$resObj.message) -like '*意外退出*7*') ('unexpected exit result: ' + [string]$resObj.message)
        for ($i = 0; $i -lt 40 -and -not $taskB.Handle.IsCompleted; $i++) { Start-Sleep -Milliseconds 50 }
        try { $taskB.PowerShell.Dispose() } catch { }
    } finally {
        try { if ($null -ne $taskA -and $null -ne $taskA.PowerShell -and $null -ne $taskA.Handle -and $taskA.Handle.IsCompleted) { $taskA.PowerShell.Dispose() } } catch { }
        try { if ($null -ne $taskB -and $null -ne $taskB.PowerShell -and $null -ne $taskB.Handle -and $taskB.Handle.IsCompleted) { $taskB.PowerShell.Dispose() } } catch { }
        if (Test-Path -LiteralPath $t4JobTmp) { try { Remove-Item -LiteralPath $t4JobTmp -Recurse -Force } catch { } }
    }
}

Check 'T4 review I1/I2: list visibility toggles children (panel stays visible); timer surfaces LastError unconditionally' {
    $t4SrcR = [IO.File]::ReadAllText($t4AppPath, [Text.Encoding]::UTF8)
    Assert-True ($t4SrcR.Contains("Set-BcUiVisibility -Window `$Window -Name 'TaskListPanel' -Visible `$true")) 'TaskListPanel must stay visible'
    Assert-True ($t4SrcR.Contains("Set-BcUiVisibility -Window `$Window -Name 'TaskItems' -Visible (-not `$isEmptyState)")) 'TaskItems must toggle with empty state'
    Assert-True ($t4SrcR.Contains("`$State.SnapshotError = [string]`$SnapshotError")) 'Update-BcMainUi must persist the latest error string'
    Assert-True ($t4SrcR.Contains("`$badgeText = '读取状态失败'")) 'error state must set the badge text'
}

Check 'T4 fix2 I5: Complete-BcUiJob/timer path has no file-write commands and legacy result type is inferred in memory only' {
    $t4fAstTokens = $null; $t4fAstErrors = $null
    $t4fAst = [System.Management.Automation.Language.Parser]::ParseFile($t4AppPath, [ref]$t4fAstTokens, [ref]$t4fAstErrors)
    $t4fFns = @{}
    $t4fAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object {
        if (-not $t4fFns.ContainsKey($_.Name)) { $t4fFns[$_.Name] = $_ }
    }
    $forbiddenCommands = @('Write-BcJsonAtomic','Set-Content','Add-Content','Clear-Content','Out-File','Export-Clixml','Export-Csv','Copy-Item','Move-Item','Rename-Item','New-Item','Remove-Item','Set-Item')
    $forbiddenMembers = @('WriteAllText','WriteAllBytes','WriteAllLines','AppendAllText','AppendAllLines','CreateText','OpenWrite')
    foreach ($fnName in @('Complete-BcUiJob','Update-BcJobProgress','Update-BcJobUi','Invoke-BcUiTimerTick','Request-BcUiRefresh')) {
        Assert-True ($t4fFns.ContainsKey($fnName)) "missing function AST: $fnName"
        $fnAst = $t4fFns[$fnName]
        $cmds = @($fnAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        foreach ($c in $cmds) {
            if ([string]::IsNullOrWhiteSpace($c)) { continue }
            $lc = $c.ToLowerInvariant()
            foreach ($bad in $forbiddenCommands) {
                Assert-True ($lc -ne $bad.ToLowerInvariant()) "$fnName must not invoke file-writing command $bad"
            }
        }
        $members = @($fnAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) | ForEach-Object { [string]$_.Member.Value })
        foreach ($m in $members) {
            Assert-True ($forbiddenMembers -notcontains $m) "$fnName must not call file-writing member $m"
        }
    }
    $completeBody = [string]$t4fFns['Complete-BcUiJob'].Extent.Text
    Assert-True (-not $completeBody.Contains('Write-BcJsonAtomic')) 'Complete-BcUiJob must not call Write-BcJsonAtomic'
    Assert-True (-not $t4AppText.Contains('job result type backfill')) 'type backfill from UI thread must be removed'
    Assert-True ($completeBody.Contains('infer for display in memory only')) 'Complete-BcUiJob should document in-memory type inference'
    Assert-True ($completeBody.Contains('NoMessageBox')) 'Complete-BcUiJob should support headless test mode'
    Assert-True ($completeBody.Contains('Add-BcUiRetiredMonitorTask')) 'Complete-BcUiJob should retire an unfinished monitor task non-blockingly'

    $t4fTmp = Join-Path ([IO.Path]::GetTempPath()) ('bc_t4_legacy_' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($t4fTmp)
    $savedActiveJob = $script:ActiveJob
    $savedUiState = $script:UiState
    $savedUiWindow = $script:UiWindow
    $savedUiWin = $script:Window
    $savedLogFile = $script:BcLogFile
    try {
        $legacyPath = Join-Path $t4fTmp 'result-legacy.json'
        $logPath = Join-Path $t4fTmp 'ui-test.log'
        $legacyText = '{"ok":true,"message":"legacy complete"}'
        [IO.File]::WriteAllText($legacyPath, $legacyText, (New-Object System.Text.UTF8Encoding($false)))
        $fixedTime = [datetime]::SpecifyKind([datetime]'2020-01-02T03:04:05Z', [DateTimeKind]::Utc)
        [IO.File]::SetLastWriteTimeUtc($legacyPath, $fixedTime)
        $hashBefore = (Get-FileHash -LiteralPath $legacyPath -Algorithm SHA256).Hash
        $mtimeBefore = [IO.File]::GetLastWriteTimeUtc($legacyPath)
        $legacyObj = $legacyText | ConvertFrom-Json
        Assert-True ($null -eq $legacyObj.PSObject.Properties['type']) 'fixture must not contain type'
        $fakeJob = [pscustomobject]@{ Id = 'fake-legacy-complete'; Kind = 'resize'; Type = 'resize'; ResultPath = $legacyPath; LogPath = (Join-Path $t4fTmp 'job.log'); Title = (Get-BcUiJobTitle -Kind 'resize'); AsyncState = $null; AsyncTask = $null }
        $script:ActiveJob = $fakeJob
        $script:UiState = $null
        $script:UiWindow = $null
        $script:Window = $null
        $script:BcLogFile = $logPath
        $swProbe = [System.Diagnostics.Stopwatch]::StartNew()
        Complete-BcUiJob -Job $fakeJob -Result $legacyObj -NoMessageBox
        $swProbe.Stop()
        Assert-True ($null -eq $script:ActiveJob) 'Complete-BcUiJob should clear ActiveJob'
        Assert-True ([string]$legacyObj.type -eq 'resize') ('legacy result type must be inferred in memory, got: ' + [string]$legacyObj.type)
        $textAfter = [IO.File]::ReadAllText($legacyPath, [Text.Encoding]::UTF8)
        Assert-True ($textAfter -eq $legacyText) 'Complete-BcUiJob must not modify legacy result file content'
        Assert-True ((Get-FileHash -LiteralPath $legacyPath -Algorithm SHA256).Hash -eq $hashBefore) 'legacy result file hash changed'
        Assert-True ([IO.File]::GetLastWriteTimeUtc($legacyPath) -eq $mtimeBefore) 'legacy result file mtime changed'
        Assert-True ($swProbe.ElapsedMilliseconds -lt 2000) 'Complete-BcUiJob probe took unexpectedly long'
        Assert-True (Test-Path -LiteralPath $logPath) 'temp UI log was not written'
        $uiLogText = [IO.File]::ReadAllText($logPath, [Text.Encoding]::UTF8)
        Assert-True ($uiLogText -match 'job completed id=fake-legacy-complete kind=resize type=resize ok=True') ('completion log must include inferred type; log=' + $uiLogText)
    } finally {
        $script:ActiveJob = $savedActiveJob
        $script:UiState = $savedUiState
        $script:UiWindow = $savedUiWindow
        $script:Window = $savedUiWin
        $script:BcLogFile = $savedLogFile
        if (Test-Path -LiteralPath $t4fTmp) { try { Remove-Item -LiteralPath $t4fTmp -Recurse -Force } catch { } }
    }
}

Check 'T4 fix2 I5: background job monitor adds missing result type in memory only' {
    $t4fJobTmp = Join-Path ([IO.Path]::GetTempPath()) ('bc_t4_jobtype_' + [guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($t4fJobTmp)
    $taskC = $null
    try {
        $resC = Join-Path $t4fJobTmp 'result-legacy.json'
        $logC = Join-Path $t4fJobTmp 'job-legacy.log'
        $procC = [pscustomobject]@{ HasExited = $false; ExitCode = 0 }
        $jobC = [pscustomobject]@{ Id = 'fake-job-legacy'; Kind = 'resize'; ResultPath = $resC; LogPath = $logC; Process = $procC; Started = (Get-Date) }
        $taskC = Start-BcJobMonitorAsync -Job $jobC
        Assert-True ($null -ne $taskC) 'Start-BcJobMonitorAsync returned null for legacy fixture'
        $legacyJson = '{"ok":true,"message":"legacy worker ok"}'
        [IO.File]::WriteAllText($resC, $legacyJson, (New-Object System.Text.UTF8Encoding($false)))
        $fixedTimeC = [datetime]::SpecifyKind([datetime]'2020-01-03T04:05:06Z', [DateTimeKind]::Utc)
        [IO.File]::SetLastWriteTimeUtc($resC, $fixedTimeC)
        $hashC = (Get-FileHash -LiteralPath $resC -Algorithm SHA256).Hash
        $mtimeC = [IO.File]::GetLastWriteTimeUtc($resC)
        $doneC = $false
        for ($i = 0; $i -lt 60; $i++) {
            try { if ([bool]$jobC.AsyncState['Done']) { $doneC = $true; break } } catch { }
            Start-Sleep -Milliseconds 100
        }
        Assert-True $doneC 'legacy worker did not observe result'
        $resCobj = $jobC.AsyncState['Result']
        Assert-True ([bool]$resCobj.ok -eq $true -and [string]$resCobj.message -eq 'legacy worker ok') 'legacy worker result mismatch'
        Assert-True ([string]$resCobj.type -eq 'resize') ('worker must publish inferred type=resize, got: ' + [string]$resCobj.type)
        Assert-True ([string]::IsNullOrEmpty([string]$jobC.AsyncState['Error'])) ('worker error: ' + [string]$jobC.AsyncState['Error'])
        Assert-True ([IO.File]::ReadAllText($resC, [Text.Encoding]::UTF8) -eq $legacyJson) 'worker must not rewrite legacy result file'
        Assert-True ((Get-FileHash -LiteralPath $resC -Algorithm SHA256).Hash -eq $hashC) 'worker modified legacy result file hash'
        Assert-True ([IO.File]::GetLastWriteTimeUtc($resC) -eq $mtimeC) 'worker modified legacy result file mtime'
        Assert-True (@(Get-ChildItem -LiteralPath $t4fJobTmp).Count -eq 1) 'worker created unexpected files'
        for ($i = 0; $i -lt 60 -and -not $taskC.Handle.IsCompleted; $i++) { Start-Sleep -Milliseconds 50 }
        Assert-True ($taskC.Handle.IsCompleted -eq $true) 'legacy worker runspace did not finish'
        try { $null = $taskC.PowerShell.EndInvoke($taskC.Handle) } catch { }
        try { $taskC.PowerShell.Dispose() } catch { }
        $taskC.Completed = $true
        $taskC.PowerShell = $null
    } finally {
        try { if ($null -ne $taskC -and $null -ne $taskC.PowerShell -and $null -ne $taskC.Handle -and $taskC.Handle.IsCompleted) { $taskC.PowerShell.Dispose() } } catch { }
        if (Test-Path -LiteralPath $t4fJobTmp) { try { Remove-Item -LiteralPath $t4fJobTmp -Recurse -Force } catch { } }
    }
}

Check 'T4 fix2 M4: completed job monitor tasks are retired asynchronously and drained once the runspace completes' {
    Assert-True ($null -ne $script:BcUiRetiredMonitorTasks) 'retired monitor task queue missing'
    $before = $script:BcUiRetiredMonitorTasks.Count
    $fakeHandle = [pscustomobject]@{ IsCompleted = $false }
    $fakePs = [pscustomobject]@{ EndInvokeCalls = 0; DisposeCalls = 0 }
    $fakePs | Add-Member -MemberType ScriptMethod -Name 'EndInvoke' -Value { param($h) $this.EndInvokeCalls = [int]$this.EndInvokeCalls + 1 }
    $fakePs | Add-Member -MemberType ScriptMethod -Name 'Dispose' -Value { $this.DisposeCalls = [int]$this.DisposeCalls + 1 }
    $fakeTask = [pscustomobject]@{ PowerShell = $fakePs; Handle = $fakeHandle; Completed = $false }
    Add-BcUiRetiredMonitorTask -Task $fakeTask
    Add-BcUiRetiredMonitorTask -Task $fakeTask
    Assert-True ($script:BcUiRetiredMonitorTasks.Count -eq ($before + 1)) 'retired task should be queued once'
    $swClean = [System.Diagnostics.Stopwatch]::StartNew()
    Invoke-BcUiRetiredTaskCleanup
    Assert-True ($swClean.ElapsedMilliseconds -lt 100) 'cleanup probe must not block'
    Assert-True ($fakeTask.Completed -eq $false -and [int]$fakePs.DisposeCalls -eq 0) 'unfinished task must not be disposed early'
    $stillQueued = $false
    foreach ($q in $script:BcUiRetiredMonitorTasks) { if ([object]::ReferenceEquals($q, $fakeTask)) { $stillQueued = $true } }
    Assert-True $stillQueued 'unfinished task must remain queued'
    $fakeHandle.IsCompleted = $true
    Invoke-BcUiRetiredTaskCleanup
    Assert-True ($fakeTask.Completed -eq $true -and $null -eq $fakeTask.PowerShell) 'completed retired task should be released'
    Assert-True ([int]$fakePs.EndInvokeCalls -eq 1 -and [int]$fakePs.DisposeCalls -eq 1) 'retired task should EndInvoke once and Dispose once'
    Assert-True ($script:BcUiRetiredMonitorTasks.Count -eq $before) 'retired task should be removed after cleanup'
    $srcCleanup = [IO.File]::ReadAllText($t4AppPath, [Text.Encoding]::UTF8)
    Assert-True ($srcCleanup.Contains('Add-BcUiRetiredMonitorTask -Task $monitorTask')) 'Complete-BcUiJob must retire unfinished async monitor tasks'
    Assert-True ($srcCleanup.Contains('Invoke-BcUiRetiredTaskCleanup')) 'timer/closed/finally should drain retired monitor tasks'
}

    # ===== Task 5: capacity editing, resize jobs, recovery, reconfigure =====
    Check 'T5 capacity panel model: bounds, dirty preservation, invalid input, status matrix' {
        $olds = @{}
        foreach ($n in @('ActiveJob','UiWindow','UiState','CapacityEditText','CapacityDirty','CapacityBaselineText','CapacityEditAllowed','CapacityLastSnapshot','CapacityLastWindow','CapacityLastState','CapacityLastStatus','CapacityLastBusy','CapacityOriginalBytes')) {
            $olds[$n] = Get-Variable -Name $n -Scope Script -ValueOnly -ErrorAction SilentlyContinue
            Set-Variable -Name $n -Scope Script -Value $null -ErrorAction SilentlyContinue
        }
        $script:CapacityDirty = $false
        $script:CapacityEditText = ''
        $script:CapacityBaselineText = ''
        try {
            $t5State = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin'; cacheFileBytes = [int64]34366152704 }
            $t5Snap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $t5State; CapacityMaxBytes = [int64]68719476736; CacheCandidates = @(); Disks = @(); ResizeJournalInterrupted = $false; L2 = $null; ResizeJournal = $null }
            $p0 = Update-BcCapacityPanel -Window $null -Snapshot $t5Snap -Sample $null -State $null -StatusKey 'running' -Busy $false
            Assert-True ($p0.Enabled -eq $true) 'running panel should be enabled'
            Assert-True ($p0.OldBytes -eq [int64]34359738368) 'old bytes mismatch'
            Assert-True ($p0.MaxBytes -eq [int64]68719476736) 'explicit max mismatch'
            Assert-True ($p0.SliderMaxGiB -eq 64.0 -and $p0.SliderMinGiB -eq 0.25) 'slider bounds mismatch'
            Assert-True ($script:CapacityEditText -eq '32.00') ('baseline text mismatch: ' + $script:CapacityEditText)
            Assert-True ($p0.Model.Valid -eq $true -and $p0.Model.Dirty -eq $false -and $p0.CanApply -eq $false) 'clean state should not be applicable'
            Assert-True ([string]$p0.RangeText -like '*0.25*64.00*') ('range text: ' + $p0.RangeText)
            Assert-True ([string]$p0.DetailText -like '*当前：32.00 GiB*' -and [string]$p0.DetailText -like '*索引常驻*') ('detail text: ' + $p0.DetailText)
            Assert-True ($p0.CanCancel -eq $false) 'clean state should have no cancel'

            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true
            $p1 = Update-BcCapacityPanel -Window $null -Snapshot $t5Snap -Sample $null -State $null -StatusKey 'running' -Busy $false
            Assert-True ($p1.Enabled -eq $true -and $p1.Model.Valid -eq $true -and $p1.Model.Dirty -eq $true -and $p1.CanApply -eq $true) 'max dirty should apply'
            Assert-True ($p1.Model.IsMax -eq $true -and $p1.Model.DataBytes -eq [int64]68719476736) 'max didn''t mark IsMax/DataBytes'
            Assert-True ($p1.CanCancel -eq $true -and $script:CapacityEditText -eq '64.00') 'dirty edit overwritten by refresh'
            Assert-True ([string]$p1.DetailText -like '*64.00 GiB*' -and [string]$p1.DetailText -like '*当前：32.00 GiB*') ('dirty detail: ' + $p1.DetailText)

            foreach ($bad in @('0.24','0','abc','-1','64.01','999999999999999999999','64.123')) {
                $script:CapacityEditText = $bad; $script:CapacityDirty = $true
                $pb = Update-BcCapacityPanel -Window $null -Snapshot $t5Snap -Sample $null -State $null -StatusKey 'running' -Busy $false
                Assert-True ($pb.Model.Valid -eq $false -and $pb.CanApply -eq $false) "invalid input '$bad' must not apply"
                Assert-True (-not [string]::IsNullOrWhiteSpace([string]$pb.ErrorText)) "invalid input '$bad' lacks error"
                Assert-True ($script:CapacityEditText -eq $bad) "invalid input '$bad' was overwritten"
            }
            $script:CapacityEditText = '0.25'; $script:CapacityDirty = $true
            $pMin = Update-BcCapacityPanel -Window $null -Snapshot $t5Snap -Sample $null -State $null -StatusKey 'running' -Busy $false
            Assert-True ($pMin.Model.Valid -eq $true -and $pMin.Model.DataBytes -eq [int64]268435456) 'minimum 0.25 GiB should apply'
            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true
            $pMax = Update-BcCapacityPanel -Window $null -Snapshot $t5Snap -Sample $null -State $null -StatusKey 'running' -Busy $false
            Assert-True ($pMax.Model.Valid -eq $true) 'maximum should apply'

            $pStopped = Update-BcCapacityPanel -Window $null -Snapshot ([pscustomobject]@{ Key = 'stopped'; State = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368 }; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @() }) -Sample $null -State $null -StatusKey 'stopped' -Busy $false
            Assert-True ($pStopped.Enabled -eq $true) 'stopped with capacity should allow capacity edit'
            $pPending = Update-BcCapacityPanel -Window $null -Snapshot ([pscustomobject]@{ Key = 'pending_reboot'; State = $t5State; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @() }) -Sample $null -State $null -StatusKey 'pending_reboot' -Busy $false
            Assert-True ($pPending.Enabled -eq $false -and $pPending.CanApply -eq $false -and -not [string]::IsNullOrWhiteSpace([string]$pPending.Reason)) 'pending_reboot must disable capacity edit with reason'
            $pJournal = Update-BcCapacityPanel -Window $null -Snapshot ([pscustomobject]@{ Key = 'running'; State = $t5State; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $true; ResizeJournal = [pscustomobject]@{ jobId = 'old' }; CacheCandidates = @(); Disks = @() }) -Sample $null -State $null -StatusKey 'running' -Busy $false
            Assert-True ($pJournal.Enabled -eq $false -and $pJournal.JournalInterrupted -eq $true -and [string]$pJournal.Reason -like '*恢复*') ('journal should disable with recovery reason: ' + $pJournal.Reason)
            $pBusy = Update-BcCapacityPanel -Window $null -Snapshot $t5Snap -Sample $null -State $null -StatusKey 'running' -Busy $true
            Assert-True ($pBusy.Enabled -eq $false -and [string]$pBusy.Reason -like '*等待*') ('busy should disable with reason: ' + $pBusy.Reason)
            $pUnconf = Update-BcCapacityPanel -Window $null -Snapshot ([pscustomobject]@{ Key = 'unconfigured'; State = $null; CapacityMaxBytes = [int64]0; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @() }) -Sample $null -State $null -StatusKey 'unconfigured' -Busy $false
            Assert-True ($pUnconf.Enabled -eq $false -and -not [string]::IsNullOrWhiteSpace([string]$pUnconf.Reason)) 'unconfigured must disable'
            $pNoCap = Update-BcCapacityPanel -Window $null -Snapshot ([pscustomobject]@{ Key = 'stopped'; State = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDiskNumber = 1; cacheDataBytes = [int64]0 }; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @() }) -Sample $null -State $null -StatusKey 'stopped' -Busy $false
            Assert-True ($pNoCap.Enabled -eq $false -and -not [string]::IsNullOrWhiteSpace([string]$pNoCap.Reason)) 'zero capacity must disable'

            $maxUnknown = Get-BcCapacityMaxBytes -Snapshot ([pscustomobject]@{ CapacityMaxBytes = 0; State = $t5State; CacheCandidates = @(); Disks = @() }) -CurrentBytes ([int64]34359738368)
            Assert-True ($maxUnknown -gt [int64]0 -and $maxUnknown -le [int64]1099511627776) ('unknown max out of range: ' + $maxUnknown)
            $maxDerived = Get-BcCapacityMaxBytes -Snapshot ([pscustomobject]@{ State = $t5State; Disks = @([pscustomobject]@{ Number = 1; Size = [int64]137438953472 }); CacheCandidates = @([pscustomobject]@{ Number = 1; Size = [int64]137438953472; Layout = [pscustomobject]@{ CapacityBytes = [int64]103079215104 } }) }) -CurrentBytes ([int64]34359738368)
            Assert-True ($maxDerived -eq [int64]103079215104) ('derived max mismatch: ' + $maxDerived)

            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true
            Invoke-BcUiCapacityCancel
            Assert-True ($script:CapacityDirty -eq $false -and $script:CapacityEditText -eq '32.00') ('cancel did not restore baseline: ' + $script:CapacityEditText)
        } finally {
            foreach ($n in $olds.Keys) {
                if ($null -eq $olds[$n]) { Remove-Variable -Name $n -Scope Script -ErrorAction SilentlyContinue }
                else { Set-Variable -Name $n -Scope Script -Value $olds[$n] -ErrorAction SilentlyContinue }
            }
        }
    }

    Check 'T5 fix: capacity max uses cache volume size and passes resize backend check' {
        $volSize = [int64]500091056128
        $physSize = [int64]500107862016
        $candCap = [int64]499116240896
        $ramBytes = [int64]68719476736
        $curBytes = [int64]34359738368
        $stateG = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 0; cacheDataBytes = $curBytes; cacheFilePath = 'G:\blockcache.bin' }
        $disksG = @([pscustomobject]@{ Number = 0; Size = $physSize; Volumes = @([pscustomobject]@{ DriveLetter = 'G'; Label = 'BlockCache'; Size = $volSize; FileSystem = 'NTFS'; DriveType = 'Fixed' }) })
        $candsG = @([pscustomobject]@{ Number = 0; Size = $physSize; Layout = [pscustomobject]@{ CapacityBytes = $candCap } })
        $snapG = [pscustomobject]@{ Key = 'running'; State = $stateG; CapacityMaxBytes = [int64]0; TotalRamBytes = $ramBytes; Disks = $disksG; CacheCandidates = $candsG; ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
        $expected = Get-BcMaxDataBytesForDisk -DiskBytes $volSize
        Assert-True ($null -ne $expected -and [int64]$expected -lt $candCap) 'fixture: volume max should be below physical-disk max'
        $max = Get-BcCapacityMaxBytes -Snapshot $snapG -CurrentBytes $curBytes
        Assert-True ([int64]$max -eq [int64]$expected) ('capacity max must use cache volume size: got ' + $max + ' expected ' + $expected)
        $check = Test-BcCapacityRequest -DataBytes ([int64]$max) -DiskBytes $volSize -TotalRamBytes $ramBytes
        Assert-True ($check.Ok -eq $true) ('resize backend must accept UI max: ' + [string]$check.Error)
        $text = ConvertTo-BcGiBText -Bytes ([int64]$max)
        $model = Get-BcCapacityEditState -Text $text -MaxDataBytes ([int64]$max) -CurrentBytes $curBytes -Enabled $true
        Assert-True ($model.Valid -eq $true -and $model.IsMax -eq $true) ('UI max text should be valid: ' + [string]$model.Error)
        $checkModel = Test-BcCapacityRequest -DataBytes ([int64]$model.DataBytes) -DiskBytes $volSize -TotalRamBytes $ramBytes
        Assert-True ($checkModel.Ok -eq $true) ('resize backend must accept max from the UI text field: ' + [string]$checkModel.Error)

        $snapNoVol = [pscustomobject]@{ Key = 'running'; State = $stateG; CapacityMaxBytes = [int64]0; TotalRamBytes = $ramBytes; Disks = @([pscustomobject]@{ Number = 0; Size = $physSize; Volumes = @() }); CacheCandidates = $candsG; ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
        $maxNoVol = Get-BcCapacityMaxBytes -Snapshot $snapNoVol -CurrentBytes $curBytes
        Assert-True ([int64]$maxNoVol -eq $candCap) ('without volume info, max should fall back to candidate layout: ' + $maxNoVol)
    }

    Check 'T5 fix2: capacity max follows resize space budget (free + old file - 16 MiB reserve)' {
        $volSize = [int64]500091056128
        $physSize = [int64]500107862016
        $candCap = [int64]499116240896
        $ramBytes = [int64]68719476736
        $curBytes = [int64]34359738368
        $oldFileBytes = [int64]34426851328
        $freeBytes = [int64]465548115968
        $budget = Get-BcResizeSpaceBytes -AvailableBytes $freeBytes -OldFileBytes $oldFileBytes -ReserveBytes ([int64](16MB))
        $expected = Get-BcMaxDataBytesForDisk -DiskBytes $budget -ReserveBytes 0
        Assert-True ($budget -eq [int64]499958190080 -and $expected -eq [int64]498983608320) ("fixture: budget=$budget expected=$expected")
        $stateG = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 0; cacheDataBytes = $curBytes; cacheFileBytes = $oldFileBytes; cacheFilePath = 'G:\blockcache.bin' }
        $disksG = @([pscustomobject]@{ Number = 0; Size = $physSize; Volumes = @([pscustomobject]@{ DriveLetter = 'G'; Label = 'BlockCache'; Size = $volSize; SizeRemaining = $freeBytes; FileSystem = 'NTFS'; DriveType = 'Fixed' }) })
        $candsG = @([pscustomobject]@{ Number = 0; Size = $physSize; Layout = [pscustomobject]@{ CapacityBytes = $candCap } })
        $snapG = [pscustomobject]@{ Key = 'stopped'; State = $stateG; CapacityMaxBytes = [int64]0; TotalRamBytes = $ramBytes; Disks = $disksG; CacheCandidates = $candsG; ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
        $max = Get-BcCapacityMaxBytes -Snapshot $snapG -CurrentBytes $curBytes
        Assert-True ([int64]$max -eq [int64]$expected) ('space-budget max mismatch: got ' + $max + ' expected ' + $expected)
        $layout = Get-BcLayoutForDataBytes -DataBytes ([int64]$max)
        Assert-True ([int64]$layout.FileBytes -le $budget) ('max layout exceeds resize budget: ' + $layout.FileBytes + ' > ' + $budget)
        $check = Test-BcCapacityRequest -DataBytes ([int64]$max) -DiskBytes $volSize -TotalRamBytes $ramBytes
        Assert-True ($check.Ok -eq $true) ('capacity request rejects max: ' + [string]$check.Error)
        $text = ConvertTo-BcGiBText -Bytes ([int64]$max)
        Assert-True ($text -eq '464.71') ('max text expected 464.71, got ' + $text)
        $model = Get-BcCapacityEditState -Text $text -MaxDataBytes ([int64]$max) -CurrentBytes $curBytes -Enabled $true
        Assert-True ($model.Valid -eq $true -and $model.IsMax -eq $true) ('max text should be valid and IsMax: ' + [string]$model.Error)
        Assert-True ([int64](Get-BcLayoutForDataBytes -DataBytes ([int64]$model.DataBytes)).FileBytes -le $budget) 'max text layout exceeds resize budget'

        $stateNoFile = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 0; cacheDataBytes = $curBytes; cacheFilePath = 'G:\blockcache.bin' }
        $snapNoFile = [pscustomobject]@{ Key = 'stopped'; State = $stateNoFile; CapacityMaxBytes = [int64]0; TotalRamBytes = $ramBytes; Disks = $disksG; CacheCandidates = $candsG; ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
        $maxNoFile = Get-BcCapacityMaxBytes -Snapshot $snapNoFile -CurrentBytes $curBytes
        Assert-True ([int64]$maxNoFile -eq [int64]$expected) ('derived old-file max mismatch: ' + $maxNoFile)

        $tightDisks = @([pscustomobject]@{ Number = 0; Size = $physSize; Volumes = @([pscustomobject]@{ DriveLetter = 'G'; Label = 'BlockCache'; Size = $volSize; SizeRemaining = [int64]1048576; FileSystem = 'NTFS'; DriveType = 'Fixed' }) })
        $tightSnap = [pscustomobject]@{ Key = 'stopped'; State = $stateG; CapacityMaxBytes = [int64]0; TotalRamBytes = $ramBytes; Disks = $tightDisks; CacheCandidates = $candsG; ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
        $curAligned = [int64](Get-BcLayoutForDataBytes -DataBytes $curBytes).DataBytes
        $tightMax = Get-BcCapacityMaxBytes -Snapshot $tightSnap -CurrentBytes $curBytes
        Assert-True ([int64]$tightMax -eq [int64]$curAligned) ('tight-space max must not drop below current capacity: ' + $tightMax + ' current=' + $curAligned)
        $modelTight = Get-BcCapacityEditState -Text (ConvertTo-BcGiBText -Bytes $curAligned) -MaxDataBytes ([int64]$tightMax) -CurrentBytes $curBytes -Enabled $true
        Assert-True ($modelTight.Valid -eq $true -and $modelTight.Dirty -eq $false) ('current capacity should remain valid at tight-space max: ' + [string]$modelTight.Error)
    }

    Check 'T7 fix2 I-2/C-1: zero memory safety limit disables capacity editing; unknown RAM keeps disk limit' {
        $saved = @{}
        foreach ($n in @('ActiveJob','UiWindow','UiState','CapacityEditText','CapacityDirty','CapacityBaselineText','CapacityOriginalBytes','CapacityEditOpen','CapacityLastSnapshot','CapacityLastWindow','CapacityLastState','CapacityLastStatus','CapacityLastBusy')) {
            $saved[$n] = Get-Variable -Name $n -Scope Script -ValueOnly -ErrorAction SilentlyContinue
        }
        try {
            $lowState = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            $lowRamBytes = [int64]4123168604  # 3.84 GiB: below the 4 GiB keep-reserve.
            $lowSnap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $lowState; CapacityMaxBytes = [int64]500095254528; TotalRamBytes = $lowRamBytes; Disks = @(); CacheCandidates = @(); ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
            Assert-True ((Estimate-MaxCacheByMemory -TotalRamBytes $lowRamBytes) -eq 0) '3.84 GiB RAM must yield a zero memory safety limit'
            $lowMax = Get-BcCapacityMaxBytes -Snapshot $lowSnap -CurrentBytes ([int64]34359738368)
            Assert-True ($lowMax -eq 0) ('low-memory max must be zero, not disk fallback: ' + $lowMax)

            $script:ActiveJob = $null
            $script:UiWindow = $null
            $script:CapacityEditOpen = $true
            $script:CapacityDirty = $false
            $script:CapacityEditText = ''
            $pLow = Update-BcCapacityPanel -Window $null -Snapshot $lowSnap -Sample $null -State $null -StatusKey 'running' -Busy $false
            Assert-True ($pLow.MemoryBlocked -eq $true -and $pLow.Enabled -eq $false -and $pLow.MaxBytes -eq 0 -and $pLow.SliderMaxGiB -eq 0.0 -and $pLow.CanApply -eq $false) 'low-memory panel must be blocked and expose zero maximum'
            Assert-True ($pLow.Model.Valid -eq $false -and $pLow.Model.MaxGiBText -eq '0.00' -and $pLow.Model.Dirty -eq $false) 'low-memory model must be invalid with 0.00 max'
            Assert-True ($pLow.ErrorText -like '*内存*' -and $pLow.RangeText -like '*内存*' -and $pLow.Reason -like '*内存*') ('low-memory text must explain memory: ' + $pLow.ErrorText + ' / ' + $pLow.RangeText)
            Assert-True ($pLow.ErrorText -notmatch '479|465|上限.*GiB') ('low-memory error must not offer a disk GiB limit: ' + $pLow.ErrorText)
            Assert-True ($pLow.PanelOpen -eq $false -and $script:CapacityEditOpen -eq $false) 'low-memory refresh must close an open editor panel'

            $lowUi = New-BcUiAppState -ChartWindowSeconds 300 -SampleIntervalMs 1000
            $lowUi.LastSnapshot = $lowSnap
            $script:UiState = $lowUi
            $script:CapacityEditOpen = $false
            $lowClick = Invoke-BcUiEditCapacity
            Assert-True ($null -eq $lowClick -and $script:CapacityEditOpen -eq $false) 'low-memory edit entry must not open the editor'

            # 8 GiB: memory cap is positive and stricter than an oversized disk/base max.
            $eightRam = [int64]8589934592
            $eightSnap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $lowState; CapacityMaxBytes = [int64]1099511627776; TotalRamBytes = $eightRam; Disks = @(); CacheCandidates = @(); ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
            $eightExpected = Estimate-MaxCacheByMemory -TotalRamBytes $eightRam
            Assert-True ($eightExpected -gt 0 -and $eightExpected -lt [int64]1099511627776) '8 GiB memory cap must be positive and stricter than 1 TiB'
            $eightMax = Get-BcCapacityMaxBytes -Snapshot $eightSnap -CurrentBytes ([int64]34359738368)
            Assert-True ($eightMax -eq $eightExpected) ('8 GiB max mismatch: ' + $eightMax + ' != ' + $eightExpected)
            $script:CapacityEditOpen = $true
            $pEight = Update-BcCapacityPanel -Window $null -Snapshot $eightSnap -Sample $null -State $null -StatusKey 'running' -Busy $false
            Assert-True ($pEight.MemoryBlocked -eq $false -and $pEight.Enabled -eq $true -and $pEight.MaxBytes -eq $eightExpected) '8 GiB panel should use the memory limit'
            Assert-True ([math]::Abs($pEight.SliderMaxGiB - ([double]$eightExpected / 1073741824.0)) -lt 0.001) ('8 GiB slider max mismatch: ' + $pEight.SliderMaxGiB)
            Assert-True ($pEight.PanelOpen -eq $true) '8 GiB refresh must keep an open editor panel open'

            # Unknown RAM (0 bytes) must still fall back to the explicit disk/base limit.
            $unknownSnap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $lowState; CapacityMaxBytes = [int64]68719476736; TotalRamBytes = [int64]0; Disks = @(); CacheCandidates = @(); ResizeJournalInterrupted = $false; ResizeJournal = $null; L2 = $null }
            $unknownMax = Get-BcCapacityMaxBytes -Snapshot $unknownSnap -CurrentBytes ([int64]34359738368)
            Assert-True ($unknownMax -eq [int64]68719476736) ('unknown RAM must keep explicit max: ' + $unknownMax)
        } finally {
            foreach ($n in $saved.Keys) {
                if ($null -eq $saved[$n]) { Remove-Variable -Name $n -Scope Script -ErrorAction SilentlyContinue }
                else { Set-Variable -Name $n -Scope Script -Value $saved[$n] -ErrorAction SilentlyContinue }
            }
        }
    }

    Check 'T5 resize confirm/cancel, validation, job arguments and job identity normalization' {
        $origConfirm = $script:BcResizeConfirmHandler; $origRecoverConfirm = $script:BcResizeRecoverConfirmHandler
        $origState = $script:UiState; $origWindow = $script:UiWindow; $origActive = $script:ActiveJob
        $origText = $script:CapacityEditText; $origDirty = $script:CapacityDirty; $origBaseline = $script:CapacityBaselineText
        $script:T5StartCalls = New-Object System.Collections.ArrayList
        try {
            $script:T5Launches = New-Object System.Collections.ArrayList
            function Start-Process { [CmdletBinding()] param([string]$FilePath,[string]$ArgumentList,[string]$WindowStyle,[switch]$PassThru) [void]$script:T5Launches.Add([pscustomobject]@{ FilePath=$FilePath; ArgumentList=$ArgumentList; WindowStyle=$WindowStyle }); return [pscustomobject]@{ Id=4242; HasExited=$false } }
            function Start-BcJobMonitorAsync { param($Job) [void]$script:T5StartCalls.Add($Job); return $null }
            $t5State = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            $t5Snap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $t5State; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; ResizeJournal = $null; CacheCandidates = @(); Disks = @(); L2 = $null }
            $t5Ui = New-BcUiAppState -ChartWindowSeconds 300 -SampleIntervalMs 1000
            $t5Ui.LastSnapshot = $t5Snap; $t5Ui.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
            $script:UiState = $t5Ui; $script:UiWindow = $null; $script:ActiveJob = $null
            $script:CapacityEditText = ''; $script:CapacityDirty = $false; $script:CapacityBaselineText = ''
            $pBase = Update-BcCapacityPanel -Window $null -Snapshot $t5Snap -Sample $null -State $t5Ui -StatusKey 'running' -Busy $false
            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true
            $script:T5ConfirmCalls = 0; $script:T5LastCtx = $null
            $script:BcResizeConfirmHandler = { param($ctx) $script:T5ConfirmCalls = [int]$script:T5ConfirmCalls + 1; $script:T5LastCtx = $ctx; return $false }
            $ret = Invoke-BcUiResizeApply
            Assert-True ($null -eq $ret -and $script:T5StartCalls.Count -eq 0) 'confirm cancel must not start a job'
            Assert-True ($script:T5ConfirmCalls -eq 1 -and $null -ne $script:T5LastCtx) 'confirm dialog not invoked once'
            $ctx = $script:T5LastCtx
            Assert-True ($ctx.OldGiBText -eq '32.00' -and $ctx.NewGiBText -eq '64.00' -and $ctx.OldBytes -eq [int64]34359738368 -and $ctx.NewBytes -eq [int64]68719476736) 'confirm context old/new mismatch'
            Assert-True ($ctx.IndexMemoryBytes -eq $ctx.Layout.IndexMemoryBytes -and $ctx.IndexMemoryBytes -gt 0 -and $ctx.Blocks -eq $ctx.Layout.Blocks) 'confirm context layout estimates missing'
            foreach ($needle in @('32.00','64.00','会清空缓存内容并重新预热','不影响 F: 数据','无需重启（运行中）','索引常驻')) { Assert-True ([string]$ctx.Message -like ('*' + $needle + '*')) ('confirm message missing ' + $needle + ': ' + $ctx.Message) }
            Assert-True ($script:CapacityDirty -eq $true -and $script:CapacityEditText -eq '64.00') 'confirm cancellation must preserve dirty edit and have no side effects'
            Assert-True ((Confirm-BcResizeDialog -Context $ctx -ConfirmHandler { param($c) return $false }) -eq $false) 'Confirm-BcResizeDialog injected false ignored'
            Assert-True ((Confirm-BcResizeDialog -Context $ctx -ConfirmHandler { param($c) return $true }) -eq $true) 'Confirm-BcResizeDialog injected true ignored'

            # stopped wording must not claim a running-mode hot clear/prewarm
            $t5StopSnap = [pscustomobject]@{ Key = 'stopped'; Title = '已停止'; State = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368 }; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; CacheJournal = $null; CacheCandidates = @(); Disks = @() }
            $t5Ui.LastSnapshot = $t5StopSnap
            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true; $script:T5ConfirmCalls = 0; $script:T5LastCtx = $null
            $script:BcResizeConfirmHandler = { param($ctx) $script:T5ConfirmCalls = [int]$script:T5ConfirmCalls + 1; $script:T5LastCtx = $ctx; return $false }
            [void](Invoke-BcUiResizeApply)
            $stopCtx = $script:T5LastCtx
            Assert-True ($script:T5ConfirmCalls -eq 1 -and $null -ne $stopCtx -and $script:T5Launches.Count -eq 0) 'stopped resize must confirm before launching'
            foreach ($needle in @('仅重建缓存文件','保持停止','恢复加速后生效','不影响 F: 数据')) { Assert-True ([string]$stopCtx.Message -like ('*' + $needle + '*')) ('stopped confirm message missing ' + $needle + ': ' + $stopCtx.Message) }
            foreach ($bad in @('无需重启（运行中）','会清空缓存内容并重新预热','重新预热')) { Assert-True ([string]$stopCtx.Message -notlike ('*' + $bad + '*')) ('stopped confirm message must not claim running behavior ' + $bad + ': ' + $stopCtx.Message) }
            Assert-True ($script:CapacityDirty -eq $true -and $script:CapacityEditText -eq '64.00') 'stopped confirm cancel must preserve dirty edit'
            $t5Ui.LastSnapshot = $t5Snap

            # programmatic entry must treat layout-equivalent capacity (raw old bytes + 819) as a no-op
            $noopProbe = Get-BcCapacityEditState -Text '100.30' -MaxDataBytes ([int64]137438953472) -CurrentBytes ([int64]0) -Enabled $true
            $noopOldRaw = [int64]$noopProbe.Layout.DataBytes + 819
            $noopSnap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = $noopOldRaw }; CapacityMaxBytes = [int64]137438953472; ResizeJournalInterrupted = $false; ResizeJournal = $null; CacheCandidates = @(); Disks = @(); L2 = $null }
            $t5Ui.LastSnapshot = $noopSnap
            $script:CapacityEditText = '100.30'; $script:CapacityDirty = $true; $script:T5ConfirmCalls = 0; $script:T5Launches.Clear()
            $script:BcResizeConfirmHandler = { param($ctx) $script:T5ConfirmCalls = [int]$script:T5ConfirmCalls + 1; return $true }
            $noopRet = Invoke-BcUiResizeApply
            Assert-True ($null -eq $noopRet -and $script:T5ConfirmCalls -eq 0 -and $script:T5Launches.Count -eq 0 -and $null -eq $script:ActiveJob) 'equivalent capacity (aligned layout equals current bytes+819) must not confirm or launch'
            $t5Ui.LastSnapshot = $t5Snap

            $script:CapacityEditText = '0.10'; $script:CapacityDirty = $true; $script:T5ConfirmCalls = 0
            [void](Invoke-BcUiResizeApply)
            Assert-True ($script:T5StartCalls.Count -eq 0 -and $script:T5Launches.Count -eq 0 -and $script:T5ConfirmCalls -eq 0) 'invalid capacity must not confirm or start job'

            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true
            $script:BcResizeConfirmHandler = { param($ctx) $script:T5LastCtx = $ctx; return $true }
            $ret = Invoke-BcUiResizeApply
            Assert-True ($script:T5StartCalls.Count -eq 1) 'confirmed resize did not start one job'
            $call = $script:T5StartCalls[0]
            Assert-True ($ret -eq $call -and $script:ActiveJob -eq $call) 'resize did not return/store the real started job'
            Assert-True ($call.Kind -eq 'resize' -and $call.Script -eq 'resize.ps1' -and $call.Operation -eq 'resize') 'resize job kind/script/operation mismatch'
            Assert-True (@($call.Arguments).Count -eq 2 -and $call.Arguments[0] -eq '-CacheBytes' -and $call.Arguments[1] -eq '68719476736') ('normalized resize job arguments mismatch: ' + (@($call.Arguments) -join ' '))
            Assert-True ([string]$call.Id -match '^[0-9a-f]{32}$') ('resize job id invalid: ' + [string]$call.Id)
            Assert-True ($script:T5Launches.Count -eq 1 -and ([string]$script:T5Launches[0].ArgumentList).Contains('-File "' + (Join-Path (Get-BcUiAppRoot) 'resize.ps1') + '"') -and ([string]$script:T5Launches[0].ArgumentList) -like ('*-CacheBytes 68719476736 -JobId "' + [string]$call.Id + '"*') -and ([regex]::Matches([string]$script:T5Launches[0].ArgumentList, '-JobId').Count -eq 1)) ('real resize launch line mismatch: ' + [string]$script:T5Launches[0].ArgumentList)
            $plan = Get-BcUiJobLaunchPlan -Arguments @('-CacheBytes','68719476736','-JobId',$call.Id) -DefaultJobId 'fallback-id'
            Assert-True ($plan.JobId -eq $call.Id) 'existing -JobId was not reused'
            Assert-True (@($plan.Arguments) -notcontains '-JobId' -and @($plan.Arguments).Count -eq 2) ('job launch plan did not strip duplicate -JobId: ' + (@($plan.Arguments) -join ' '))
            $planNew = Get-BcUiJobLaunchPlan -Arguments @('-Recover') -DefaultJobId 'generated-id'
            Assert-True ($planNew.JobId -eq 'generated-id' -and @($planNew.Arguments).Count -eq 1) 'generated job id plan mismatch'

            $recoverSnap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $t5State; ResizeJournalInterrupted = $true; ResizeJournal = [pscustomobject]@{ jobId = 'interrupted-1'; phase = 'opening' }; CapacityMaxBytes = [int64]68719476736; CacheCandidates = @(); Disks = @() }
            $t5Ui.LastSnapshot = $recoverSnap
            $script:ActiveJob = $null
            $script:CapacityDirty = $true; $script:CapacityEditText = '64.00'
            [void](Invoke-BcUiResizeApply)
            Assert-True ($script:T5StartCalls.Count -eq 1 -and $script:T5Launches.Count -eq 1) 'journal interrupted must block apply without confirmation'
            $script:T5RecoverCalls = 0; $script:T5RecoverCtx = $null
            $script:BcResizeRecoverConfirmHandler = { param($ctx) $script:T5RecoverCalls = [int]$script:T5RecoverCalls + 1; $script:T5RecoverCtx = $ctx; return $false }
            [void](Invoke-BcUiRecoverResize)
            Assert-True ($script:T5StartCalls.Count -eq 1 -and $script:T5RecoverCalls -eq 1 -and $null -ne $script:T5RecoverCtx) 'recover confirm cancel must not start job'
            Assert-True ([string]$script:T5RecoverCtx.Message -like '*未完成*') ('recover confirm message: ' + $script:T5RecoverCtx.Message)
            $script:BcResizeRecoverConfirmHandler = { param($ctx) $script:T5RecoverCtx = $ctx; return $true }
            [void](Invoke-BcUiRecoverResize)
            Assert-True ($script:T5StartCalls.Count -eq 2) 'confirmed recovery did not start job'
            $rc = $script:T5StartCalls[1]
            Assert-True ($rc.Kind -eq 'resize' -and $rc.Script -eq 'resize.ps1' -and $rc.Operation -eq 'recover' -and @($rc.Arguments).Count -eq 1 -and $rc.Arguments[0] -eq '-Recover') ('real recover job normalized args/operation mismatch: ' + (@($rc.Arguments) -join ' ') + ' op=' + $rc.Operation)
            Assert-True ([string]$rc.Id -match '^[0-9a-f]{32}$' -and $rc.Id -ne $call.Id) 'recover job id must be a fresh guid'
            Assert-True ($script:T5Launches.Count -eq 2 -and ([string]$script:T5Launches[1].ArgumentList) -like ('*-File "' + (Join-Path (Get-BcUiAppRoot) 'resize.ps1') + '" -Recover -JobId "' + [string]$rc.Id + '"') -and ([regex]::Matches([string]$script:T5Launches[1].ArgumentList, '-JobId').Count -eq 1)) ('real recover launch line mismatch: ' + [string]$script:T5Launches[1].ArgumentList)
        } finally {
            $script:BcResizeConfirmHandler = $origConfirm; $script:BcResizeRecoverConfirmHandler = $origRecoverConfirm
            $script:UiState = $origState; $script:UiWindow = $origWindow; $script:ActiveJob = $origActive
            $script:CapacityEditText = $origText; $script:CapacityDirty = $origDirty; $script:CapacityBaselineText = $origBaseline
            Remove-Variable -Name T5StartCalls,T5Launches,T5ConfirmCalls,T5LastCtx,T5RecoverCalls,T5RecoverCtx -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T5 Complete-BcUiJob: resize/recover/reconfigure outcomes, messages and chart baseline reset' {
        $origState = $script:UiState; $origWindow = $script:UiWindow; $origActive = $script:ActiveJob
        $origHit = $script:HitPoints; $origRead = $script:ReadPoints; $origWrite = $script:WritePoints; $origPrev = $script:PrevSample
        $origText = $script:CapacityEditText; $origDirty = $script:CapacityDirty; $origBaseline = $script:CapacityBaselineText
        try {
            $script:T5C3Launches = New-Object System.Collections.ArrayList
            $script:T5C3Jobs = New-Object System.Collections.ArrayList
            function Start-Process { [CmdletBinding()] param([string]$FilePath,[string]$ArgumentList,[string]$WindowStyle,[switch]$PassThru) [void]$script:T5C3Launches.Add([pscustomobject]@{ FilePath=$FilePath; ArgumentList=$ArgumentList }); return [pscustomobject]@{ Id=5151; HasExited=$false } }
            function Start-BcJobMonitorAsync { param($Job) [void]$script:T5C3Jobs.Add($Job); return $null }
            function Get-BcJobLogPath { param([string]$JobId) return ('C:\fake\' + ($JobId -replace '^job-','') + '.log') }
            function New-T5BaselineState([string]$Key = 'running') {
                $st = New-BcUiAppState -ChartWindowSeconds 300 -SampleIntervalMs 1000
                [void]$st.HitPoints.Add(90.0); [void]$st.HitPoints.Add(80.0)
                [void]$st.ReadPoints.Add(1.0); [void]$st.WritePoints.Add(2.0)
                $st.LastProcessedSample = [pscustomobject]@{ Time = [datetime]::Now; ReadCount = [int64]10 }
                $script:HitPoints = New-Object System.Collections.ArrayList; [void]$script:HitPoints.Add(1.0)
                $script:ReadPoints = New-Object System.Collections.ArrayList; [void]$script:ReadPoints.Add(1.0)
                $script:WritePoints = New-Object System.Collections.ArrayList; [void]$script:WritePoints.Add(1.0)
                $script:PrevSample = [pscustomobject]@{ ReadCount = [int64]10 }
                $st.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
                $script:UiWindow = $null
                return $st
            }
            $t5State = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            $snap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $t5State; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @(); L2 = $null }
            $st = New-T5BaselineState
            $st.LastSnapshot = $snap; $script:UiState = $st; $script:ActiveJob = $null
            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true
            $job = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments @('-CacheBytes','68719476736','-JobId','job-resize-ok')
            Assert-True ($null -ne $job -and $job.Id -eq 'job-resize-ok' -and $job.Kind -eq 'resize' -and $job.Script -eq 'resize.ps1' -and $job.Operation -eq 'resize' -and @($job.Arguments).Count -eq 2 -and @($job.Arguments) -notcontains '-JobId') 'real Start-BcUiJob did not store normalized resize job metadata'
            Assert-True ($script:T5C3Launches.Count -eq 1 -and ([regex]::Matches([string]$script:T5C3Launches[0].ArgumentList, '-JobId').Count -eq 1) -and ([string]$script:T5C3Launches[0].ArgumentList) -like '*-CacheBytes 68719476736 -JobId "job-resize-ok"') ('real resize launch line mismatch: ' + [string]$script:T5C3Launches[0].ArgumentList)
            Assert-True ($script:T5C3Jobs.Count -eq 1 -and $script:T5C3Jobs[0].Id -eq $job.Id -and $script:T5C3Jobs[0].Kind -eq 'resize' -and $script:T5C3Jobs[0].Operation -eq 'resize') 'real Start-BcUiJob did not hand job to monitor boundary'
            Complete-BcUiJob -Job $job -Result ([pscustomobject]@{ ok = $true; type = 'resize'; capacity = [int64]68719476736; blocks = [int64]16777216; message = 'raw worker ok' }) -NoMessageBox
            $done = $script:BcUiLastCompletion
            Assert-True ($null -ne $done -and $done.Ok -eq $true -and $done.Kind -eq 'resize' -and $done.Recover -eq $false) 'resize success completion record mismatch'
            Assert-True ($done.Message -eq '缓存已按新容量重建，正在重新预热；F: 数据不受影响') ('resize success message mismatch: ' + $done.Message)
            Assert-True ($done.Capacity -eq [int64]68719476736 -and $done.Blocks -eq [int64]16777216) 'resize result capacity/blocks not recorded'
            Assert-True ($done.RebootRequired -eq $false) 'resize should not require reboot'
            Assert-True ($st.HitPoints.Count -eq 0 -and $st.ReadPoints.Count -eq 0 -and $st.WritePoints.Count -eq 0 -and $null -eq $st.LastProcessedSample) 'state chart baseline not reset after running resize success'
            Assert-True ($script:HitPoints.Count -eq 0 -and $script:ReadPoints.Count -eq 0 -and $script:WritePoints.Count -eq 0 -and $null -eq $script:PrevSample) 'script chart baseline not reset after running resize success'
            Assert-True ($st.ChartWindowSeconds -eq 300) 'time window selection must remain unchanged after resize'
            Assert-True ([bool]$st.Monitor.Sync['RefreshRequested'] -eq $true) 'resize success must request snapshot refresh'
            Assert-True ($script:CapacityDirty -eq $false) 'resize completion must clear dirty capacity edit'
            Assert-True ([string]::IsNullOrEmpty([string]$script:ActiveJob)) 'ActiveJob not cleared after completion'

            # failure: real error + rollback guidance + log path, no success text, charts NOT reset
            $stF = New-T5BaselineState
            $stF.LastSnapshot = $snap; $script:UiState = $stF; $script:ActiveJob = $null
            $script:CapacityEditText = '64.00'; $script:CapacityDirty = $true
            $jobF = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments @('-CacheBytes','68719476736','-JobId','job-resize-fail')
            Assert-True ($null -ne $jobF -and $jobF.Operation -eq 'resize' -and $jobF.LogPath -eq 'C:\fake\resize-fail.log') 'real resize failure job metadata mismatch'
            Complete-BcUiJob -Job $jobF -Result ([pscustomobject]@{ ok = $false; type = 'resize'; message = '新容量建文件失败，已回滚到旧容量' }) -NoMessageBox
            $df = $script:BcUiLastCompletion
            Assert-True ($df.Ok -eq $false -and $df.Kind -eq 'resize' -and $df.Recover -eq $false) 'resize failure marked success or wrong kind'
            Assert-True ([string]$df.Message -like '*新容量建文件失败，已回滚到旧容量*' -and [string]$df.Message -like '*resize-fail.log*') ('resize failure message missing error/log: ' + $df.Message)
            Assert-True ([string]$df.Message -notlike '*正在重新预热*') 'resize failure must not display success prompt'
            Assert-True ($stF.HitPoints.Count -eq 2 -and $null -ne $stF.LastProcessedSample) 'resize failure should not clear chart history'
            Assert-True ([bool]$stF.Monitor.Sync['RefreshRequested'] -eq $true) 'resize failure must request refresh'
            Assert-True ($script:CapacityDirty -eq $false) 'resize failure must reset dirty edit'

            $stF2 = New-T5BaselineState; $stF2.LastSnapshot = $snap; $script:UiState = $stF2; $script:ActiveJob = $null
            $jobF2 = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments @('-JobId','job-resize-fail2')
            Assert-True ($null -ne $jobF2 -and $jobF2.Operation -eq 'resize' -and @($jobF2.Arguments).Count -eq 0 -and $jobF2.LogPath -eq 'C:\fake\resize-fail2.log') 'real resize failure job without args metadata mismatch'
            Complete-BcUiJob -Job $jobF2 -Result ([pscustomobject]@{ ok = $false; type = 'resize'; message = '' }) -NoMessageBox
            $df2 = $script:BcUiLastCompletion
            Assert-True ([string]$df2.Message -like '*回滚*' -and [string]$df2.Message -like '*resize-fail2.log*') ('default resize failure rollback guidance missing: ' + $df2.Message)

            # recover success/failure preserve journal snapshot flags; distinct display
            $recSnap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = $t5State; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $true; ResizeJournal = [pscustomobject]@{ jobId = 'interrupted-1' }; CacheCandidates = @(); Disks = @(); L2 = $null }
            $stR = New-T5BaselineState; $stR.LastSnapshot = $recSnap; $script:UiState = $stR; $script:ActiveJob = $null
            $jobRecOk = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments @('-Recover','-JobId','job-rec-ok')
            Assert-True ($null -ne $jobRecOk -and $jobRecOk.Operation -eq 'recover' -and @($jobRecOk.Arguments).Count -eq 1 -and $jobRecOk.Arguments[0] -eq '-Recover' -and $jobRecOk.LogPath -eq 'C:\fake\rec-ok.log') 'real recover success job metadata mismatch'
            Complete-BcUiJob -Job $jobRecOk -Result ([pscustomobject]@{ ok = $true; type = 'resize'; capacity = [int64]34359738368; blocks = [int64]8388608 }) -NoMessageBox
            $dr = $script:BcUiLastCompletion
            Assert-True ($dr.Ok -eq $true -and $dr.Kind -eq 'resize' -and $dr.Recover -eq $true) ('recover success not recorded as recover: ' + ($dr | ConvertTo-Json -Compress))
            Assert-True ([string]$dr.Message -like '*恢复*' -and [string]$dr.Message -like '*正在重新预热*' -and [string]$dr.Message -like '*F: 数据不受影响*') ('recover success message: ' + $dr.Message)
            Assert-True ($stR.HitPoints.Count -eq 0 -and $null -eq $stR.LastProcessedSample -and $null -eq $script:PrevSample) 'recover success must clear chart baseline'
            Assert-True ($stR.LastSnapshot.ResizeJournalInterrupted -eq $true) 'recover completion must not optimistically clear journal flag before refresh'
            $stRF = New-T5BaselineState; $stRF.LastSnapshot = $recSnap; $script:UiState = $stRF; $script:ActiveJob = $null
            $jobRecFail = Start-BcUiJob -Kind 'resize' -ScriptName 'resize.ps1' -Arguments @('-Recover','-JobId','job-rec-fail')
            Assert-True ($null -ne $jobRecFail -and $jobRecFail.Operation -eq 'recover' -and @($jobRecFail.Arguments).Count -eq 1 -and $jobRecFail.Arguments[0] -eq '-Recover' -and $jobRecFail.LogPath -eq 'C:\fake\rec-fail.log') 'real recover failure job metadata mismatch'
            Complete-BcUiJob -Job $jobRecFail -Result ([pscustomobject]@{ ok = $false; type = 'resize'; message = '恢复中断，回滚失败' }) -NoMessageBox
            $drf = $script:BcUiLastCompletion
            Assert-True ($drf.Ok -eq $false -and $drf.Kind -eq 'resize' -and $drf.Recover -eq $true -and [string]$drf.Message -like '*恢复中断，回滚失败*' -and [string]$drf.Message -like '*rec-fail.log*') ('recover failure message/record: ' + $drf.Message)
            Assert-True ($stRF.LastSnapshot.ResizeJournalInterrupted -eq $true -and $stRF.LastSnapshot.ResizeJournal.jobId -eq 'interrupted-1') 'recover failure must keep journal state'
            Assert-True ($stRF.HitPoints.Count -eq 2) 'recover failure must not clear chart history'

            # reconfigure success -> pending_reboot; failure -> no state promotion
            $stopState = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368 }
            $stopSnap = [pscustomobject]@{ Key = 'stopped'; Title = '已停止'; State = $stopState; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @(); L2 = $null }
            $stC = New-T5BaselineState; $stC.LastSnapshot = $stopSnap; $script:UiState = $stC; $script:ActiveJob = $null
            $jobReconfOk = Start-BcUiJob -Kind 'reconfigure' -ScriptName 'install.ps1' -Arguments @('-Reconfigure','-CacheDiskNumber','1','-TargetDriveLetter','F','-CacheBytes','51539607552','-JobId','job-reconf-ok')
            Assert-True ($null -ne $jobReconfOk -and $jobReconfOk.Operation -eq 'reconfigure' -and $jobReconfOk.Script -eq 'install.ps1' -and $jobReconfOk.LogPath -eq 'C:\fake\reconf-ok.log') 'real reconfigure success job metadata mismatch'
            $stC.Monitor.Sync['RefreshRequested'] = $false
            Complete-BcUiJob -Job $jobReconfOk -Result ([pscustomobject]@{ ok = $true; type = 'reconfigure'; rebootRequired = $true; capacity = [int64]51539607552; blocks = [int64]12582912; message = '重新配置完成' }) -NoMessageBox
            $dc = $script:BcUiLastCompletion
            Assert-True ($dc.Ok -eq $true -and $dc.Kind -eq 'reconfigure' -and $dc.Recover -eq $false -and $dc.RebootRequired -eq $true) 'reconfigure success record mismatch'
            Assert-True ([string]$dc.Message -like '*重启*') ('reconfigure success message: ' + $dc.Message)
            Assert-True ($stC.LastSnapshot.Key -eq 'pending_reboot' -and $stopState.status -eq 'pending_reboot') 'reconfigure success must enter pending_reboot before refresh'
            Assert-True ($dc.Capacity -eq [int64]51539607552 -and $dc.Blocks -eq [int64]12582912) 'reconfigure capacity/blocks missing'
            Assert-True ($stC.HitPoints.Count -eq 0 -and $stC.ReadPoints.Count -eq 0 -and $stC.WritePoints.Count -eq 0 -and $null -eq $stC.LastProcessedSample) 'reconfigure success must reset state chart baseline'
            Assert-True ($script:HitPoints.Count -eq 0 -and $script:ReadPoints.Count -eq 0 -and $script:WritePoints.Count -eq 0 -and $null -eq $script:PrevSample) 'reconfigure success must reset script chart baseline/PrevSample'
            Assert-True ($stC.ChartWindowSeconds -eq 300 -and [bool]$stC.Monitor.Sync['RefreshRequested'] -eq $true) 'reconfigure success must preserve time window and request refresh'
            $stopStateF = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368 }
            $stopSnapF = [pscustomobject]@{ Key = 'stopped'; Title = '已停止'; State = $stopStateF; CapacityMaxBytes = [int64]68719476736; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @(); L2 = $null }
            $stCF = New-T5BaselineState; $stCF.LastSnapshot = $stopSnapF; $script:UiState = $stCF; $script:ActiveJob = $null
            $jobReconfFail = Start-BcUiJob -Kind 'reconfigure' -ScriptName 'install.ps1' -Arguments @('-Reconfigure','-CacheDiskNumber','1','-TargetDriveLetter','F','-CacheBytes','51539607552','-JobId','job-reconf-fail')
            Assert-True ($null -ne $jobReconfFail -and $jobReconfFail.Operation -eq 'reconfigure' -and $jobReconfFail.LogPath -eq 'C:\fake\reconf-fail.log') 'real reconfigure failure job metadata mismatch'
            $stCF.Monitor.Sync['RefreshRequested'] = $false
            Complete-BcUiJob -Job $jobReconfFail -Result ([pscustomobject]@{ ok = $false; type = 'reconfigure'; message = '格式化失败，未修改配置' }) -NoMessageBox
            $dcf = $script:BcUiLastCompletion
            Assert-True ($dcf.Ok -eq $false -and $dcf.Kind -eq 'reconfigure' -and $dcf.Recover -eq $false -and [string]$dcf.Message -like '*格式化失败*' -and [string]$dcf.Message -like '*reconf-fail.log*') ('reconfigure failure message/record: ' + $dcf.Message)
            Assert-True ($stCF.LastSnapshot.Key -eq 'stopped' -and $stopStateF.status -eq 'stopped') 'reconfigure failure must not enter pending_reboot'
            Assert-True ([string]$dcf.Message -notlike '*重新配置完成*') 'reconfigure failure must not display success text'
            Assert-True ($stCF.HitPoints.Count -eq 2 -and $stCF.ReadPoints.Count -eq 1 -and $stCF.WritePoints.Count -eq 1 -and $null -ne $stCF.LastProcessedSample) 'reconfigure failure must preserve state chart history'
            Assert-True ($script:HitPoints.Count -eq 1 -and $script:ReadPoints.Count -eq 1 -and $script:WritePoints.Count -eq 1 -and $null -ne $script:PrevSample) 'reconfigure failure must preserve script chart history/PrevSample'
            Assert-True ($stCF.ChartWindowSeconds -eq 300 -and [bool]$stCF.Monitor.Sync['RefreshRequested'] -eq $true) 'reconfigure failure must preserve time window and request refresh'
        } finally {
            $script:UiState = $origState; $script:UiWindow = $origWindow; $script:ActiveJob = $origActive
            $script:HitPoints = $origHit; $script:ReadPoints = $origRead; $script:WritePoints = $origWrite; $script:PrevSample = $origPrev
            $script:CapacityEditText = $origText; $script:CapacityDirty = $origDirty; $script:CapacityBaselineText = $origBaseline
            Remove-Variable -Name BcUiLastCompletion,T5C3Launches,T5C3Jobs -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T5 reconfigure flow: stopped only, wizard interface, install args, test-signed gate' {
        $origWizard = $script:BcTaskWizardHandler; $origState = $script:UiState; $origWindow = $script:UiWindow; $origActive = $script:ActiveJob; $origPhysical = $script:PhysicalTestMode
        $script:T5StartCalls = New-Object System.Collections.ArrayList
        try {
            $script:T5C4Launches = New-Object System.Collections.ArrayList
            function Start-Process { [CmdletBinding()] param([string]$FilePath,[string]$ArgumentList,[string]$WindowStyle,[switch]$PassThru) [void]$script:T5C4Launches.Add([pscustomobject]@{ FilePath=$FilePath; ArgumentList=$ArgumentList; WindowStyle=$WindowStyle }); return [pscustomobject]@{ Id=6262; HasExited=$false } }
            function Start-BcJobMonitorAsync { param($Job) [void]$script:T5StartCalls.Add($Job); return $null }
            Assert-True ($null -ne (Get-Command Show-BcTaskWizard -CommandType Function -ErrorAction SilentlyContinue)) 'Show-BcTaskWizard fallback/interface missing'
            $t5StateObj = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            $runningSnap = [pscustomobject]@{ Key = 'running'; Title = '加速运行中'; State = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368 }; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @() }
            $stoppedState = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            $stoppedSnap = [pscustomobject]@{ Key = 'stopped'; Title = '已停止'; State = $stoppedState; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @() }
            $t5Ui = New-BcUiAppState; $script:UiState = $t5Ui; $script:UiWindow = $null; $script:ActiveJob = $null
            $wizCalls = 0; $script:T5WizardCtx = $null
            $script:BcTaskWizardHandler = { param($ctx) $script:T5WizardCalls = [int]$script:T5WizardCalls + 1; $script:T5WizardCtx = $ctx; return [pscustomobject]@{ Mode='reconfigure'; TargetDriveLetter='E'; CacheDiskNumber=2; CacheBytes=[int64]51539607552; Submitted=$false } }
            $script:T5WizardCalls = 0
            $t5Ui.LastSnapshot = $runningSnap
            [void](Invoke-BcUiReconfigure)
            Assert-True ($script:T5WizardCalls -eq 0 -and $script:T5StartCalls.Count -eq 0 -and $script:T5C4Launches.Count -eq 0) 'running must not open reconfigure wizard'
            $t5Ui.LastSnapshot = $stoppedSnap
            $script:PhysicalTestMode = $true
            [void](Invoke-BcUiReconfigure)
            Assert-True ($script:T5WizardCalls -eq 1 -and $script:T5StartCalls.Count -eq 1) 'stopped reconfigure did not invoke wizard/start job'
            $wc = $script:T5WizardCtx
            Assert-True ($wc.Mode -eq 'reconfigure' -and [object]::ReferenceEquals($wc.Prefill, $stoppedState) -and [object]::ReferenceEquals($wc.Snapshot, $stoppedSnap)) 'wizard context interface mismatch'
            Assert-True ($null -ne $wc.Settings -and [string]::IsNullOrWhiteSpace([string]$wc.AppRoot) -eq $false) 'wizard context missing settings/appRoot'
            $cc = $script:T5StartCalls[0]
            Assert-True ($cc.Kind -eq 'reconfigure' -and $cc.Script -eq 'install.ps1' -and $cc.Operation -eq 'reconfigure' -and [string]$cc.Id -match '^[0-9a-f]{32}$') 'reconfigure job kind/script/operation/id mismatch'
            $expectedArgs = @('-Reconfigure','-CacheDiskNumber','2','-TargetDriveLetter','E','-CacheBytes','51539607552','-AllowTestSignedPhysical')
            Assert-True ((@($cc.Arguments) -join '|') -eq ($expectedArgs -join '|')) ('reconfigure normalized args mismatch: ' + (@($cc.Arguments) -join ' '))
            Assert-True ($script:T5C4Launches.Count -eq 1 -and ([string]$script:T5C4Launches[0].ArgumentList).Contains('-File "' + (Join-Path (Get-BcUiAppRoot) 'install.ps1') + '"') -and ([string]$script:T5C4Launches[0].ArgumentList) -like ('*-Reconfigure -CacheDiskNumber 2 -TargetDriveLetter E -CacheBytes 51539607552 -AllowTestSignedPhysical -JobId "' + [string]$cc.Id + '"') -and ([regex]::Matches([string]$script:T5C4Launches[0].ArgumentList, '-JobId').Count -eq 1)) ('real reconfigure launch line mismatch: ' + [string]$script:T5C4Launches[0].ArgumentList)
            Assert-True ($script:ActiveJob -eq $cc) 'reconfigure job was not stored as ActiveJob'
            $script:PhysicalTestMode = $false
            $script:ActiveJob = $null

            $script:T5WizardCalls = 0
            $script:BcTaskWizardHandler = { param($ctx) $script:T5WizardCalls = [int]$script:T5WizardCalls + 1; return $null }
            [void](Invoke-BcUiReconfigure)
            Assert-True ($script:T5WizardCalls -eq 1 -and $script:T5StartCalls.Count -eq 1 -and $script:T5C4Launches.Count -eq 1) 'wizard cancel must not start job'
            $script:BcTaskWizardHandler = { param($ctx) return [pscustomobject]@{ Mode='reconfigure'; TargetDriveLetter='F'; CacheDiskNumber=1; CacheBytes=[int64]0; Submitted=$false } }
            [void](Invoke-BcUiReconfigure)
            Assert-True ($script:T5StartCalls.Count -eq 1) 'invalid plan capacity must not start job'
            $script:BcTaskWizardHandler = { param($ctx) return [pscustomobject]@{ Mode='reconfigure'; TargetDriveLetter='F'; CacheDiskNumber=1; CacheBytes=[int64]34359738368; Submitted=$true } }
            $submitted = Invoke-BcUiReconfigure
            Assert-True ($null -ne $submitted -and $submitted.Submitted -eq $true -and $script:T5StartCalls.Count -eq 1) 'wizard already-submitted result must not start duplicate job'
            $script:BcTaskWizardHandler = { param($ctx) $script:T5WizardCalls = [int]$script:T5WizardCalls + 1; return [pscustomobject]@{ Mode='reconfigure'; TargetDriveLetter='F'; CacheDiskNumber=1; CacheBytes=[int64]34359738368; Submitted=$false } }
            $t5Ui.LastSnapshot = [pscustomobject]@{ Key = 'stopped'; Title = '已停止'; State = $stoppedState; ResizeJournalInterrupted = $true; ResizeJournal = [pscustomobject]@{ jobId = 'j' }; CacheCandidates = @(); Disks = @() }
            $beforeJournal = $script:T5StartCalls.Count; $beforeWiz = $script:T5WizardCalls
            [void](Invoke-BcUiReconfigure)
            Assert-True ($script:T5WizardCalls -eq $beforeWiz -and $script:T5StartCalls.Count -eq $beforeJournal) 'journal interrupted must disable reconfigure'
            $t5Ui.LastSnapshot = [pscustomobject]@{ Key = 'pending_reboot'; Title = '待重启'; State = [pscustomobject]@{ status = 'pending_reboot'; cacheDiskNumber = 1 }; ResizeJournalInterrupted = $false; CacheCandidates = @(); Disks = @() }
            [void](Invoke-BcUiReconfigure)
            Assert-True ($script:T5WizardCalls -eq $beforeWiz -and $script:T5StartCalls.Count -eq $beforeJournal) 'pending_reboot must disable reconfigure'
            $script:BcTaskWizardHandler = $null
            $fallbackPlan = Show-BcTaskWizard -Mode 'reconfigure' -Prefill $stoppedState
            Assert-True ($null -eq $fallbackPlan) 'stub wizard fallback should cancel safely without job'
            Assert-True ($script:T5StartCalls.Count -eq $beforeJournal) 'stub wizard fallback started unexpected job'
            $script:ActiveJob = $null
            $script:BcTaskWizardHandler = { param($ctx) return [pscustomobject]@{ Mode='reconfigure'; TargetDriveLetter='F'; CacheDiskNumber=1; CacheBytes=[int64]34359738368; Submitted=$false } }
            $t5Ui.LastSnapshot = $stoppedSnap; $script:PhysicalTestMode = $false
            $secondJob = Invoke-BcUiReconfigure
            $expectedNoFlag = @('-Reconfigure','-CacheDiskNumber','1','-TargetDriveLetter','F','-CacheBytes','34359738368')
            Assert-True ($null -ne $secondJob -and $secondJob.Kind -eq 'reconfigure' -and (@($secondJob.Arguments) -join '|') -eq ($expectedNoFlag -join '|') -and [string]$secondJob.Id -match '^[0-9a-f]{32}$' -and $secondJob.Id -ne $cc.Id) 'second reconfigure without PhysicalTestMode metadata mismatch'
            Assert-True ($script:T5C4Launches.Count -eq 2 -and ([string]$script:T5C4Launches[1].ArgumentList) -notlike '*-AllowTestSignedPhysical*' -and ([string]$script:T5C4Launches[1].ArgumentList) -like ('*-Reconfigure -CacheDiskNumber 1 -TargetDriveLetter F -CacheBytes 34359738368 -JobId "' + [string]$secondJob.Id + '"')) ('second reconfigure launch line mismatch: ' + [string]$script:T5C4Launches[1].ArgumentList)
        } finally {
            $script:BcTaskWizardHandler = $origWizard; $script:UiState = $origState; $script:UiWindow = $origWindow; $script:ActiveJob = $origActive; $script:PhysicalTestMode = $origPhysical
            Remove-Variable -Name T5StartCalls,T5C4Launches,T5WizardCalls,T5WizardCtx -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T5 UI-thread safety: new Task5 paths contain no blocking waits or synchronous disk I/O' {
        $t5AstTokens = $null; $t5AstErrors = $null
        $t5Ast = [System.Management.Automation.Language.Parser]::ParseFile($root + '\product\app\lib\ui-app.ps1', [ref]$t5AstTokens, [ref]$t5AstErrors)
        Assert-True (@($t5AstErrors).Count -eq 0) 'ui-app.ps1 parser errors found during Task5 AST check'
        $t5Fns = @{}
        $t5Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { if (-not $t5Fns.ContainsKey($_.Name)) { $t5Fns[$_.Name] = $_.Extent.Text } }
        foreach ($fn in @('Update-BcCapacityPanel','Invoke-BcUiResizeApply','Confirm-BcResizeDialog','Invoke-BcUiRecoverResize','Invoke-BcUiReconfigure','Start-BcReconfigureJob','Complete-BcUiJob')) {
            Assert-True ($t5Fns.ContainsKey($fn)) "missing Task5 function: $fn"
            $body = [string]$t5Fns[$fn]
            foreach ($bad in @('Start-Sleep','WaitOne','Wait-BcMonitorStopAsync','EndInvoke','ReadAllText','ReadAllLines','WriteAllText','WriteAllBytes','Write-BcJsonAtomic','Set-Content','Add-Content','Out-File','Get-Content','Test-Path','Get-ChildItem')) {
                Assert-True (-not $body.Contains($bad)) "$fn must not contain synchronous/blocking/disk-IO token $bad"
            }
        }
        $recBody = [string]$t5Fns['Invoke-BcUiReconfigure']
        Assert-True (-not $recBody.Contains('Read-BcUiSettings')) 'reconfigure must use cached settings, not synchronous Read-BcUiSettings on UI thread'
        Assert-True ($recBody.Contains('Show-BcTaskWizard') -and $recBody.Contains('-Prefill')) 'reconfigure must call Show-BcTaskWizard with Task6 -Prefill interface'
        $applyBody = [string]$t5Fns['Invoke-BcUiResizeApply']
        Assert-True ($applyBody.Contains('Get-BcResizeJobArgs') -and $applyBody.Contains("'resize'") -and $applyBody.Contains("'resize.ps1'")) 'resize apply must use Get-BcResizeJobArgs and resize.ps1'
        $recoverBody = [string]$t5Fns['Invoke-BcUiRecoverResize']
        Assert-True ($recoverBody.Contains('-Recover') -and $recoverBody.Contains("'resize'")) 'recovery must pass explicit -Recover flag to resize job'
        $completeBody = [string]$t5Fns['Complete-BcUiJob']
        Assert-True ($completeBody.Contains('Reset-BcCapacityEditState') -and $completeBody.Contains('Clear-BcUiChartBaseline') -and $completeBody.Contains('pending_reboot')) 'Complete-BcUiJob missing Task5 completion handling'
        Assert-True (-not $completeBody.Contains('Write-BcJsonAtomic')) 'Complete-BcUiJob must never write result JSON'
    }


    # ===== Task 6: new-task wizard and options dialog =====
    $t6WizardPath = Join-Path $lib 'ui-wizard.ps1'
    $t6OptionsPath = Join-Path $lib 'ui-options.ps1'
    Check 'T6 wizard/options libraries exist, are BOM/LF and parse in PS5.1' {
        foreach ($p in @($t6WizardPath, $t6OptionsPath)) {
            Assert-True (Test-Path -LiteralPath $p) "missing $p"
            $bytes = [IO.File]::ReadAllBytes($p)
            Assert-True ($bytes.Length -gt 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) ("missing UTF-8 BOM: $p")
            $hasCr = $false
            foreach ($b in $bytes) { if ($b -eq 13) { $hasCr = $true; break } }
            Assert-True (-not $hasCr) ("CR byte found (LF-only required): $p")
            $tok = $null; $err = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($p, [ref]$tok, [ref]$err)
            Assert-True (@($err).Count -eq 0) ("parser errors in $p : " + (@($err) -join '; '))
        }
        $uiSrc = [IO.File]::ReadAllText((Join-Path $root 'product\app\ui.ps1'), [Text.Encoding]::UTF8)
        $iApp = $uiSrc.IndexOf("lib\ui-app.ps1"); $iWiz = $uiSrc.IndexOf("lib\ui-wizard.ps1"); $iOpt = $uiSrc.IndexOf("lib\ui-options.ps1"); $iStart = $uiSrc.IndexOf('Start-BcUiApp')
        Assert-True ($iApp -gt 0 -and $iWiz -gt $iApp -and $iOpt -gt $iWiz -and $iStart -gt $iOpt) 'ui.ps1 must dot-source ui-wizard.ps1 and ui-options.ps1 after ui-app.ps1 and before Start-BcUiApp'
    }
    if (Test-Path -LiteralPath $t6WizardPath) { . $t6WizardPath }
    if (Test-Path -LiteralPath $t6OptionsPath) { . $t6OptionsPath }
    # T6 must exercise the real candidate enumerators; earlier T3 checks leave small fakes in scope.
    try { . (Join-Path $lib 'disks.ps1') } catch { }

    $t6Snap = [pscustomobject]@{
        Key = 'stopped'; Title = '已停止'; State = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDiskNumber = 2; cacheDataBytes = [int64]34359738368 }
        TotalRamBytes = [int64](512GB); FreeRamBytes = [int64](256GB); UsedRamBytes = [int64](256GB)
        DriverVersion = '1.2.3-test'; TestSigning = $true; ResizeJournalInterrupted = $false
        Disks = @(
            [pscustomobject]@{ Number = 0; FriendlyName = 'SystemDisk'; BusType = 'NVMe'; Size = [int64](500GB); IsSystem = $true; IsBoot = $true; IsOffline = $false; IsReadOnly = $false; Volumes = @([pscustomobject]@{ DriveLetter = 'C'; Label = 'System'; Size = [int64](500GB) }) }
            [pscustomobject]@{ Number = 1; FriendlyName = 'DataHDD'; BusType = 'SATA'; Size = [int64](4TB); IsSystem = $false; IsBoot = $false; IsOffline = $false; IsReadOnly = $false; Volumes = @([pscustomobject]@{ DriveLetter = 'F'; Label = 'Data'; Size = [int64](4TB) }) }
            [pscustomobject]@{ Number = 2; FriendlyName = 'CacheSSD'; BusType = 'SATA'; Size = [int64](512GB); IsSystem = $false; IsBoot = $false; IsOffline = $false; IsReadOnly = $false; Volumes = @([pscustomobject]@{ DriveLetter = 'G'; Label = 'Cache'; Size = [int64](512GB) }) }
            [pscustomobject]@{ Number = 3; FriendlyName = 'OfflineSSD'; BusType = 'SATA'; Size = [int64](256GB); IsSystem = $false; IsBoot = $false; IsOffline = $true; IsReadOnly = $false; Volumes = @() }
            [pscustomobject]@{ Number = 4; FriendlyName = 'ReadOnlySSD'; BusType = 'SATA'; Size = [int64](256GB); IsSystem = $false; IsBoot = $false; IsOffline = $false; IsReadOnly = $true; Volumes = @() }
        )
        TargetCandidates = $null; CacheCandidates = $null
    }
    $t6Settings = Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'max'; SampleIntervalMs = 1000; ChartWindowSeconds = 120; RememberWindow = $true })
    $script:T6WizardPersist = New-Object System.Collections.ArrayList
    $script:BcWizardPersistHandler = { param($Settings) [void]$script:T6WizardPersist.Add($Settings) }

    Check 'T6 wizard model: 4 steps, validation, consent, zero-job cancel/decline' {
        Assert-True ($null -ne (Get-Command Initialize-BcWizardModel -ErrorAction SilentlyContinue)) 'Initialize-BcWizardModel missing'
        $script:T6Jobs = New-Object System.Collections.ArrayList
        $script:T6FinalCalls = 0; $script:T6ConsentCalls = 0; $script:T6CompleteCalls = 0
        $script:BcWizardJobStarter = { param($Kind, $Arguments) $j = [pscustomobject]@{ Id = ('job-t6-' + $script:T6Jobs.Count); Kind = $Kind; Script = 'install.ps1'; Arguments = @($Arguments); LogPath = ('C:\fake\t6-' + $script:T6Jobs.Count + '.log'); AsyncState = $null }; [void]$script:T6Jobs.Add($j); return $j }
        $script:BcWizardJobCompleter = { param($Job, $Result) $script:T6CompleteCalls = [int]$script:T6CompleteCalls + 1 }
        $script:BcWizardFinalConfirmHandler = { param($w) $script:T6FinalCalls = [int]$script:T6FinalCalls + 1; return $false }
        $script:BcWizardConsentHandler = { param($w, $ActionText) $script:T6ConsentCalls = [int]$script:T6ConsentCalls + 1; return $false }
        try {
            $w = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            Assert-True ($w.Step -eq 1 -and $w.Status -eq 'editing') 'wizard should start at step 1 editing'
            Assert-True ($null -eq (Get-BcWizardPlan -Wizard $w)) 'unsubmitted wizard plan must be null'
            Assert-True (@($w.Targets | Where-Object { $_.DriveLetter -eq 'F' }).Count -eq 1) 'target candidates missing F:'
            Assert-True ((Invoke-BcWizardNext -Wizard $w) -eq $false -and $w.Step -eq 1 -and -not [string]::IsNullOrWhiteSpace([string]$w.ValidationError)) 'Next must be blocked without a target'
            Assert-True ((Set-BcWizardTarget -Wizard $w -DriveLetter 'F') -eq $true -and $w.SelectedTargetLetter -eq 'F') 'select target F failed'
            Assert-True (@($w.CacheCandidates).Count -eq 3) ('expected 3 cache candidates, got ' + @($w.CacheCandidates).Count)
            Assert-True ($w.CanGoNext -eq $true -and $w.Step -eq 1) 'target selection should allow Next to the cache step without preselecting a cache disk'
            [void](Set-BcWizardCacheDisk -Wizard $w -DiskNumber 3)
            Assert-True ($null -eq $w.SelectedCache -and [string]$w.ValidationError -like '*离线*' -and (Invoke-BcWizardNext -Wizard $w) -eq $false) 'offline cache must be rejected'
            [void](Set-BcWizardCacheDisk -Wizard $w -DiskNumber 4)
            Assert-True ($null -eq $w.SelectedCache -and [string]$w.ValidationError -like '*只读*' -and (Invoke-BcWizardNext -Wizard $w) -eq $false) 'readonly cache must be rejected'
            [void](Set-BcWizardCacheDisk -Wizard $w -DiskNumber 2)
            Assert-True ($null -ne $w.SelectedCache -and $w.SelectedCacheDisk -eq 2 -and [int64]$w.MaxDataBytes -gt 34359738368) 'cache disk 2 should be valid with MaxDataBytes > 32GiB'
            $wizBudget = Get-BcFormattedDiskFreeLowerBound -DiskBytes ([int64](512GB))
            $wizPreCap = Test-BcCapacityRequest -DataBytes ([int64]$w.MaxDataBytes) -DiskBytes $wizBudget -TotalRamBytes ([int64](512GB))
            Assert-True ($wizPreCap.Ok -eq $true) ('wizard max must pass install preflight budget: ' + [string]$wizPreCap.Error + ' max=' + $w.MaxDataBytes)
            Assert-True ((Invoke-BcWizardNext -Wizard $w) -eq $true -and $w.Step -eq 2) 'Next from step1 should reach step2'
            [void](Set-BcWizardCapacityText -Wizard $w -Text '0')
            Assert-True ($w.CapacityState.Valid -eq $false -and -not [string]::IsNullOrWhiteSpace([string]$w.CapacityError) -and (Invoke-BcWizardNext -Wizard $w) -eq $false) 'invalid capacity must block Next'
            [void](Invoke-BcWizardMaxCapacity -Wizard $w)
            Assert-True ($w.CapacityState.Valid -eq $true -and $w.CapacityState.IsMax -eq $true) 'max capacity should be valid'
            [void](Set-BcWizardCapacityText -Wizard $w -Text '32')
            Assert-True ($w.CapacityState.Valid -eq $true -and [int64]$w.CapacityState.DataBytes -eq [int64]34359738368) ('32 GiB parse mismatch: ' + [string]$w.CapacityState.Error)
            Assert-True ((Invoke-BcWizardNext -Wizard $w) -eq $true -and $w.Step -eq 3) 'Next from step2 should reach step3'
            $sum = Get-BcWizardSummaryText -Wizard $w
            Assert-True ($sum -like '*F:*' -and $sum -like '*磁盘 2*' -and $sum -like '*32.00 GiB*') ("summary mismatch: $sum")
            Assert-True (-not $w.WipeConsent -and $script:T6Jobs.Count -eq 0) 'wipe consent must start unchecked and no job yet'
            Assert-True ((Invoke-BcWizardSubmit -Wizard $w -SkipFinalConfirm) -eq $false -and $script:T6Jobs.Count -eq 0) 'unchecked wipe consent must block submit'
            Assert-True ((Invoke-BcWizardBack -Wizard $w) -eq $true -and $w.Step -eq 2) 'Back from step3 should go to step2'
            Assert-True ((Invoke-BcWizardNext -Wizard $w) -eq $true -and $w.Step -eq 3 -and -not $w.WipeConsent) 'Back/Next must reset wipe consent'
            [void](Set-BcWizardWipeConsent -Wizard $w -Checked $true)
            $script:BcWizardFinalConfirmHandler = { param($w) $script:T6FinalCalls = [int]$script:T6FinalCalls + 1; return $false }
            $script:BcWizardConsentHandler = { param($w, $ActionText) $script:T6ConsentCalls = [int]$script:T6ConsentCalls + 1; return $true }
            Assert-True ((Invoke-BcWizardSubmit -Wizard $w) -eq $false -and $w.FinalConfirmDeclined -eq $true -and $script:T6Jobs.Count -eq 0) 'final confirm cancel must create zero jobs'
            $script:BcWizardFinalConfirmHandler = { param($w) $script:T6FinalCalls = [int]$script:T6FinalCalls + 1; return $true }
            $script:BcWizardConsentHandler = { param($w, $ActionText) $script:T6ConsentCalls = [int]$script:T6ConsentCalls + 1; return $false }
            Assert-True ((Invoke-BcWizardSubmit -Wizard $w) -eq $false -and $w.ConsentDeclined -eq $true -and $script:T6Jobs.Count -eq 0) 'declined test-signing consent must create zero jobs'
            Assert-True ($script:T6FinalCalls -eq 2 -and $script:T6ConsentCalls -eq 1) ('final/test-signing confirmations must be invoked through hooks: final=' + [string]$script:T6FinalCalls + ' consent=' + [string]$script:T6ConsentCalls + ' status=' + [string]$w.Status + ' step=' + [string]$w.Step + ' consentFlag=' + [string]$w.WipeConsent + ' validation=' + [string]$w.ValidationError)
            $script:BcWizardConsentHandler = { param($w, $ActionText) $script:T6ConsentCalls = [int]$script:T6ConsentCalls + 1; return $true }
            $script:BcWizardJobStarter = { param($Kind, $Arguments) [void]$script:T6Jobs.Add([pscustomobject]@{ Id = 'job-t6-install-1'; Kind = $Kind; Script = 'install.ps1'; Arguments = @($Arguments); LogPath = 'C:\fake\t6-install.log'; AsyncState = [hashtable]::Synchronized(@{ Done = $false; Tail = '' }) }); return $script:T6Jobs[0] }
            Assert-True ((Invoke-BcWizardSubmit -Wizard $w) -eq $true -and $script:T6Jobs.Count -eq 1 -and $w.Status -eq 'running' -and $w.Step -eq 4) 'submitted install should start one job and enter progress'
            Assert-True ($script:T6FinalCalls -eq 3 -and $script:T6ConsentCalls -eq 2) 'successful submit must invoke final confirmation and consent hooks'
            Assert-True ($script:T6Jobs[0].Kind -eq 'install' -and (@($script:T6Jobs[0].Arguments) -join '|') -eq '-CacheDiskNumber|2|-TargetDriveLetter|F|-CacheBytes|34359738368') ('install job kind/args mismatch: ' + (@($script:T6Jobs[0].Arguments) -join '|'))
            $job = $script:T6Jobs[0]; $w.Job = $job
            $job.AsyncState['Done'] = $false; $job.AsyncState['Tail'] = "[1/4] 正在准备缓存盘`n[2/4] 正在格式化"
            [void](Invoke-BcWizardProgressTick -Wizard $w)
            Assert-True ($w.Status -eq 'running' -and $w.LogText -like '*正在格式化*' -and $w.LogText -like '*正在准备缓存盘*') ('progress tail missing: ' + $w.LogText)
            Assert-True ($script:T6CompleteCalls -eq 0) 'running job must not complete'
            $job.AsyncState['Done'] = $true; $job.AsyncState['Result'] = [pscustomobject]@{ ok = $true; type = 'install'; rebootRequired = $true; message = '安装完成，请重启电脑' }
            [void](Invoke-BcWizardProgressTick -Wizard $w)
            Assert-True ($w.Status -eq 'pending_reboot' -and $w.CanReboot -and $w.CanFinish -and $w.CanRetry -eq $false) ('install success should be pending_reboot: ' + [string]$w.Status + ' / ' + [string]$w.OutcomeText)
            Assert-True ($script:T6CompleteCalls -eq 1 -and [string]$w.OutcomeText -like '*重启*') 'completion hook/message mismatch'
            [void](Invoke-BcWizardProgressTick -Wizard $w)
            Assert-True ($script:T6CompleteCalls -eq 1) 'completion must be handled once'
            $plan = Get-BcWizardPlan -Wizard $w
            Assert-True ($null -ne $plan -and $plan.Submitted -eq $true -and $plan.RebootRequired -eq $true -and $plan.JobId -eq 'job-t6-install-1' -and [int64]$plan.CacheBytes -eq [int64]34359738368) 'submitted plan fields mismatch'
            [void](Invoke-BcWizardFinish -Wizard $w)
            Assert-True ($w.Status -eq 'closed' -and $w.CloseRequested -eq $true) 'finish should request close'
        } finally {
            Remove-Variable -Name T6Jobs,T6FinalCalls,T6ConsentCalls,T6CompleteCalls -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T6 wizard reconfigure, retry, cleanup and reboot flows' {
        $script:T6Jobs = New-Object System.Collections.ArrayList
        $script:T6CompleteCalls = 0; $script:T6CleanupCalls = 0; $script:T6RebootCalls = 0; $script:T6ConsentAction = ''
        $script:BcWizardJobStarter = { param($Kind, $Arguments) $j = [pscustomobject]@{ Id = ('job-t6-r-' + $script:T6Jobs.Count); Kind = $Kind; Script = 'install.ps1'; Arguments = @($Arguments); LogPath = 'C:\fake\t6-retry.log'; AsyncState = [hashtable]::Synchronized(@{ Done = $false; Tail = '' }) }; [void]$script:T6Jobs.Add($j); return $j }
        $script:BcWizardJobCompleter = { param($Job, $Result) $script:T6CompleteCalls = [int]$script:T6CompleteCalls + 1 }
        $script:BcWizardFinalConfirmHandler = { param($w) return $true }
        $script:BcWizardConsentHandler = { param($w, $ActionText) $script:T6ConsentAction = [string]$ActionText; return $true }
        $script:BcWizardRetryConfirmHandler = { param($w) return $true }
        $script:BcWizardCleanupHandler = { param($w) $script:T6CleanupCalls = [int]$script:T6CleanupCalls + 1 }
        $script:BcWizardRebootHandler = { param($w) $script:T6RebootCalls = [int]$script:T6RebootCalls + 1 }
        $origActive = $script:ActiveJob
        try {
            $prefill = [pscustomobject]@{ targetDriveLetter = 'F'; cacheDiskNumber = 2; cacheDataBytes = [int64]34359738368 }
            $w = Initialize-BcWizardModel -Mode 'reconfigure' -Prefill $prefill -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $true
            Assert-True ($w.SelectedTargetLetter -eq 'F' -and $w.SelectedCacheDisk -eq 2 -and $w.CapacityText -eq '32.00' -and $w.Step -eq 1) ('reconfigure prefill mismatch: ' + [string]$w.SelectedTargetLetter + '/' + [string]$w.CapacityText)
            Assert-True ((Invoke-BcWizardNext -Wizard $w) -eq $true -and $w.Step -eq 2) 'reconfigure Next to step2 failed'
            Assert-True ((Invoke-BcWizardNext -Wizard $w) -eq $true -and $w.Step -eq 3) 'reconfigure Next to step3 failed'
            [void](Set-BcWizardWipeConsent -Wizard $w -Checked $true)
            Assert-True ((Invoke-BcWizardSubmit -Wizard $w) -eq $true -and $script:T6Jobs.Count -eq 1) 'reconfigure submit failed'
            $exp = @('-Reconfigure','-CacheDiskNumber','2','-TargetDriveLetter','F','-CacheBytes','34359738368','-AllowTestSignedPhysical')
            Assert-True ($script:T6Jobs[0].Kind -eq 'reconfigure' -and (@($script:T6Jobs[0].Arguments) -join '|') -eq ($exp -join '|')) ('reconfigure args mismatch: ' + (@($script:T6Jobs[0].Arguments) -join '|'))
            Assert-True ($script:T6ConsentAction -like '*重新配置*') ('consent action text for reconfigure mismatch: ' + $script:T6ConsentAction)
            $script:T6Jobs[0].AsyncState['Done'] = $true; $script:T6Jobs[0].AsyncState['Result'] = [pscustomobject]@{ ok = $true; type = 'reconfigure'; rebootRequired = $true; message = '重新配置完成' }
            [void](Invoke-BcWizardProgressTick -Wizard $w)
            Assert-True ($w.Status -eq 'pending_reboot' -and [string]$w.OutcomeText -like '*重新配置完成*') 'reconfigure success should be pending_reboot'
            [void](Invoke-BcWizardRebootNow -Wizard $w)
            Assert-True ($script:T6RebootCalls -eq 1 -and $w.RebootRequested -eq $true) 'reboot hook not invoked'
            # second wizard: failure -> retry -> cleanup
            $w2 = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $w2 -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $w2)
            [void](Set-BcWizardCacheDisk -Wizard $w2 -DiskNumber 2); [void](Invoke-BcWizardNext -Wizard $w2); [void](Invoke-BcWizardNext -Wizard $w2)
            $w2ChosenBytes = [int64]$w2.CapacityState.DataBytes
            [void](Set-BcWizardWipeConsent -Wizard $w2 -Checked $true)
            Assert-True ((Invoke-BcWizardSubmit -Wizard $w2) -eq $true -and $script:T6Jobs.Count -eq 2) 'second job submit failed'
            $fjob = $script:T6Jobs[1]
            Assert-True ($fjob.Kind -eq 'install' -and (@($fjob.Arguments) -join '|') -notlike '*-AllowTestSignedPhysical*') 'PhysicalTestMode=false must not add test-signed flag'
            $fjob.AsyncState['Done'] = $true; $fjob.AsyncState['Result'] = [pscustomobject]@{ ok = $false; type = 'install'; message = '格式化失败' }
            [void](Invoke-BcWizardProgressTick -Wizard $w2)
            Assert-True ($w2.Status -eq 'failed' -and $w2.CanRetry -and $w2.CanCleanup -and [string]$w2.OutcomeText -like '*格式化失败*' -and [string]$w2.OutcomeText -like '*t6-retry.log*') ('failed state/message mismatch: ' + [string]$w2.OutcomeText)
            Assert-True ((Invoke-BcWizardFinish -Wizard $w2) -eq $false) 'finish must not succeed on failed status'
            Assert-True ((Invoke-BcWizardRetry -Wizard $w2) -eq $true -and $script:T6Jobs.Count -eq 3 -and $w2.Status -eq 'running') 'retry should start a new job'
            $rjob = $script:T6Jobs[2]
            Assert-True ($rjob.Kind -eq 'retry_install' -and (@($rjob.Arguments) -join '|') -eq ('-CacheDiskNumber|2|-TargetDriveLetter|F|-CacheBytes|' + $w2ChosenBytes) -and $w2.Job.Id -eq $rjob.Id) ('retry job mismatch: ' + $rjob.Kind + ' ' + (@($rjob.Arguments) -join '|'))
            $rjob.AsyncState['Done'] = $true; $rjob.AsyncState['Result'] = [pscustomobject]@{ ok = $true; type = 'install'; rebootRequired = $true; message = '重试完成' }
            [void](Invoke-BcWizardProgressTick -Wizard $w2)
            $t6RetryMsg = 'retry completion mismatch: status=' + [string]$w2.Status + ' calls=' + [string]$script:T6CompleteCalls + ' kind=' + [string]$rjob.Kind + ' handled=' + [string]$w2.CompletionHandled + ' msg=' + [string]$w2.OutcomeText
            # Three jobs completed in this check: reconfigure success, first install failure, retry success.
            Assert-True ($w2.Status -eq 'pending_reboot' -and $script:T6CompleteCalls -eq 3) $t6RetryMsg
            # Cleanup is offered for a failed job. Use a fresh failed wizard so the retry-success state above is untouched.
            $w3 = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $t6Settings -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $w3 -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $w3)
            [void](Set-BcWizardCacheDisk -Wizard $w3 -DiskNumber 2); [void](Invoke-BcWizardNext -Wizard $w3); [void](Invoke-BcWizardNext -Wizard $w3)
            [void](Set-BcWizardWipeConsent -Wizard $w3 -Checked $true)
            Assert-True ((Invoke-BcWizardSubmit -Wizard $w3) -eq $true) 'cleanup fixture submit failed'
            $w3.Job.AsyncState['Done'] = $true; $w3.Job.AsyncState['Result'] = [pscustomobject]@{ ok = $false; type = 'install'; message = '清理用例失败' }
            [void](Invoke-BcWizardProgressTick -Wizard $w3)
            Assert-True ($w3.Status -eq 'failed') 'cleanup fixture should be failed'
            $script:ActiveJob = [pscustomobject]@{ Id = $w3.Job.Id }
            [void](Invoke-BcWizardCleanup -Wizard $w3)
            Assert-True ($script:T6CleanupCalls -eq 1 -and $w3.CleanupRequested -eq $true -and $w3.CloseRequested -eq $true) 'cleanup hook/close request missing'
        } finally {
            $script:ActiveJob = $origActive
            Remove-Variable -Name T6Jobs,T6CompleteCalls,T6CleanupCalls,T6RebootCalls,T6ConsentAction -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T6 UI-thread safety: wizard/options UI functions avoid synchronous I/O and blocking waits' {
        $banned = @('Start-Sleep','WaitOne','Wait-Process','WaitForExit','.Wait(','EndInvoke','.Result','ReadAllText','ReadAllLines','ReadAllBytes','WriteAllText','WriteAllBytes','Write-BcJsonAtomic','Set-Content','Add-Content','Out-File','Get-Content','Test-Path','Get-ChildItem','Get-Item','Test-Connection','Get-CimInstance','Get-WmiObject','Get-Disk','Get-Volume','Get-BcDriverVersion')
        foreach ($pair in @(@($t6WizardPath, @('Show-BcTaskWizardDialog','Initialize-BcWizardModel','Attach-BcWizardWindow','Update-BcWizardUi','Invoke-BcWizardSubmit','Invoke-BcWizardProgressTick','Invoke-BcWizardRetry','Invoke-BcWizardCleanup','Invoke-BcWizardFinish')), @($t6OptionsPath, @('Show-BcOptionsDialog','Initialize-BcOptionsModel','Attach-BcOptionsWindow','Update-BcOptionsUi','Invoke-BcOptionsReset','Invoke-BcOptionsApply','Invoke-BcOptionsCopyLog','Invoke-BcOptionsOpenLogDir','Invoke-BcOptionsOpenLatestLog','Invoke-BcOptionsOpenDocs')))) {
            $tokens = $null; $errs = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($pair[0], [ref]$tokens, [ref]$errs)
            $fns = @{}
            $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { if (-not $fns.ContainsKey($_.Name)) { $fns[$_.Name] = $_.Extent.Text } }
            foreach ($fn in $pair[1]) {
                Assert-True ($fns.ContainsKey($fn)) "missing T6 function $fn"
                $body = [string]$fns[$fn]
                foreach ($bad in $banned) { Assert-True (-not $body.Contains($bad)) "$fn must not contain synchronous/blocking/disk-IO token $bad" }
            }
        }
        $wizText = [IO.File]::ReadAllText($t6WizardPath, [Text.Encoding]::UTF8)
        Assert-True ($wizText.Contains('Start-BcUiJob') -and $wizText.Contains('Get-BcWizardInstallArgs') -and $wizText.Contains('Add-BcTestSignedPhysicalArg') -and $wizText.Contains('Confirm-BcTestSigningConsent') -and $wizText.Contains('Get-BcCapacityEditState') -and $wizText.Contains('Get-BcCacheCandidates')) 'wizard missing required model/job integration tokens'
        $optText = [IO.File]::ReadAllText($t6OptionsPath, [Text.Encoding]::UTF8)
        Assert-True ($optText.Contains('Save-BcUiSettings') -and $optText.Contains('Merge-BcUiSettings') -and $optText.Contains('Get-BcDefaultUiSettings') -and $optText.Contains('Start-Process')) 'options missing settings/persistence/open integration tokens'
    }

    Check 'T6 options model: working copy, reset, apply/cancel, persistence failure, log/about actions' {
        Assert-True ($null -ne (Get-Command Initialize-BcOptionsModel -ErrorAction SilentlyContinue)) 'Initialize-BcOptionsModel missing'
        $script:T6Persist = New-Object System.Collections.ArrayList
        $script:T6Applied = New-Object System.Collections.ArrayList
        $script:T6Notices = New-Object System.Collections.ArrayList
        $script:T6Clip = ''; $script:T6Launches = New-Object System.Collections.ArrayList
        $script:BcOptionsPersistHandler = { param($Settings) [void]$script:T6Persist.Add($Settings) }
        $script:BcOptionsRuntimeApplyHandler = { param($Settings) [void]$script:T6Applied.Add($Settings) }
        $script:BcOptionsNotifyHandler = { param($Message) [void]$script:T6Notices.Add([string]$Message) }
        $script:BcOptionsClipboardHandler = { param($Text) $script:T6Clip = [string]$Text }
        $script:BcOptionsProcessStartHandler = { param($FilePath, $ArgumentList) [void]$script:T6Launches.Add([pscustomobject]@{ FilePath = [string]$FilePath; ArgumentList = [string]$ArgumentList }) }
        try {
            $meta = [pscustomobject]@{ Done = $true; Error = ''; LogDir = 'C:\fake\logs'; LatestLog = 'C:\fake\logs\latest.log'; ProductVersion = '1.0.2-test'; DocsPath = 'C:\fake\README.txt' }
            $m = Initialize-BcOptionsModel -Settings $t6Settings -Snapshot $t6Snap -AppRoot (Get-BcUiAppRoot) -Metadata $meta
            Assert-True (-not [object]::ReferenceEquals($m.Settings, $t6Settings) -and -not [object]::ReferenceEquals($m.Settings, $m.Original)) 'options must edit a copy'
            Assert-True ($m.LogDir -eq 'C:\fake\logs' -and $m.LatestLog -eq 'C:\fake\logs\latest.log' -and $m.DocsPath -eq 'C:\fake\README.txt') 'metadata fields not applied to model'
            $about = Get-BcOptionsAboutText -Options $m
            Assert-True ($about -like '*1.0.2-test*' -and $about -like '*1.2.3-test*' -and $about -like '*测试签名*') ("about text missing version/driver/test-signing: $about")
            [void](Invoke-BcOptionsReset -Options $m)
            Assert-True ($m.Settings.SampleIntervalMs -eq 1000 -and $m.Settings.ChartWindowSeconds -eq 120 -and $m.Settings.DefaultCapacityMode -eq 'max' -and $m.Settings.RememberWindow -eq $true) 'reset should restore defaults in working copy'
            Assert-True ($script:T6Persist.Count -eq 0 -and $m.Original.SampleIntervalMs -eq 1000) 'Reset must not persist or mutate original baseline'
            $m.Settings.DefaultCapacityMode = '32gib'; $m.Settings.SampleIntervalMs = 5000; $m.Settings.ChartWindowSeconds = 300; $m.Settings.RememberWindow = $false
            Assert-True ($m.Original.SampleIntervalMs -eq 1000) 'edits before Apply must stay in working copy'
            Assert-True ((Invoke-BcOptionsApply -Options $m) -eq $true -and $script:T6Persist.Count -eq 1 -and $script:T6Applied.Count -eq 1 -and $m.AppliedCount -eq 1) 'Apply should persist and invoke runtime handler once'
            $p = $script:T6Persist[0]
            Assert-True ($p.DefaultCapacityMode -eq '32gib' -and $p.SampleIntervalMs -eq 5000 -and $p.ChartWindowSeconds -eq 300 -and $p.RememberWindow -eq $false) 'persisted settings mismatch'
            Assert-True ($m.Original.SampleIntervalMs -eq 5000 -and $m.Result -eq $p) 'Apply should update baseline and Result'
            # invalid values normalize on apply
            $m.Settings.SampleIntervalMs = 1234; $m.Settings.ChartWindowSeconds = 777; $m.Settings.DefaultCapacityMode = 'bogus'
            Assert-True ((Invoke-BcOptionsApply -Options $m -Close) -eq $true -and $script:T6Persist.Count -eq 2) 'Apply -Close second call failed'
            $p2 = $script:T6Persist[1]
            Assert-True ($p2.SampleIntervalMs -eq 1000 -and $p2.ChartWindowSeconds -eq 120 -and $p2.DefaultCapacityMode -eq 'max' -and $m.CloseRequested -eq $true) ('normalized settings/close mismatch: ' + [string]$p2.SampleIntervalMs + '/' + [string]$p2.ChartWindowSeconds + '/' + [string]$p2.DefaultCapacityMode)
            # persistence failure: no runtime apply, no baseline update, not closed
            $beforeApplied = $script:T6Applied.Count
            $script:BcOptionsPersistHandler = { param($Settings) throw 'disk full' }
            $m.Settings.SampleIntervalMs = 2000
            $m.CloseRequested = $false
            Assert-True ((Invoke-BcOptionsApply -Options $m -Close) -eq $false -and $script:T6Applied.Count -eq $beforeApplied -and -not [string]::IsNullOrWhiteSpace([string]$m.PersistError) -and $m.CloseRequested -eq $false -and $m.Original.SampleIntervalMs -eq 1000) 'persistence failure must not apply or close'
            [void](Invoke-BcOptionsCancel -Options $m)
            Assert-True ($null -eq $m.Result -and $m.CancelRequested -eq $true -and $m.CloseRequested -eq $true) 'cancel must null result and request close'
            # actions
            [void](Invoke-BcOptionsCopyLog -Options $m)
            Assert-True ($script:T6Clip -eq 'C:\fake\logs' -and $script:T6Notices.Count -eq 1) 'copy log should set clipboard and notify'
            [void](Invoke-BcOptionsOpenLogDir -Options $m)
            Assert-True ($script:T6Launches.Count -eq 1 -and $script:T6Launches[0].FilePath -like '*explorer.exe' -and $script:T6Launches[0].ArgumentList -eq 'C:\fake\logs') 'open log dir launcher mismatch'
            [void](Invoke-BcOptionsOpenLatestLog -Options $m)
            Assert-True ($script:T6Launches.Count -eq 2 -and $script:T6Launches[1].FilePath -eq 'C:\fake\logs\latest.log') 'open latest log launcher mismatch'
            [void](Invoke-BcOptionsOpenDocs -Options $m)
            Assert-True ($script:T6Launches.Count -eq 3 -and $script:T6Launches[2].FilePath -eq 'C:\fake\README.txt') 'open docs launcher mismatch'
            $m2 = Initialize-BcOptionsModel -Settings $t6Settings -Snapshot $t6Snap -Metadata ([pscustomobject]@{ Done = $true; LogDir = 'C:\fake\logs'; LatestLog = ''; ProductVersion = '1.0.2'; DocsPath = '' })
            $nBefore = $script:T6Notices.Count; $lBefore = $script:T6Launches.Count
            [void](Invoke-BcOptionsOpenLatestLog -Options $m2); [void](Invoke-BcOptionsOpenDocs -Options $m2)
            Assert-True ($script:T6Launches.Count -eq $lBefore -and $script:T6Notices.Count -eq ($nBefore + 2)) 'missing latest log/docs must notify without launching'
        } finally {
            Remove-Variable -Name T6Persist,T6Applied,T6Notices,T6Clip,T6Launches -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T6 window geometry helpers: clamped restore/save with Test-BcRectVisible and RememberWindow (R2 I-1)' {
        $areas = @([pscustomobject]@{ Left = 0; Top = 0; Width = 1920; Height = 1080 })
        $s = Merge-BcUiSettings -Object ([pscustomobject]@{ RememberWindow = $true; Window = [pscustomobject]@{ Left = 120; Top = 90; Width = 1200; Height = 760 } })
        $fw = [pscustomobject]@{ WindowState = 'Normal'; ActualWidth = [double]1280; ActualHeight = [double]800; Left = [double]150; Top = [double]110; Width = [double]0; Height = [double]0; MinWidth = [double]0; MinHeight = [double]0; WindowStartupLocation = 'CenterScreen' }
        Assert-True ((Restore-BcUiWindowBounds -Window $fw -Settings $s -WorkAreas $areas) -eq $true -and $fw.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $fw.Left -eq 120 -and $fw.Top -eq 90 -and $fw.Width -eq 1200 -and $fw.Height -eq 760) 'visible saved bounds should restore unclamped'
        # Partially offscreen saved bounds clamp inside the same work area (1200x760 window => max Left 720, max Top 320).
        $partial = [pscustomobject]@{ RememberWindow = $true; Window = [pscustomobject]@{ Left = 1800; Top = 900; Width = 1200; Height = 760 } }
        $fw.WindowStartupLocation = 'Manual'
        Assert-True ((Restore-BcUiWindowBounds -Window $fw -Settings $partial -WorkAreas $areas) -eq $true -and $fw.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $fw.Left -eq 720 -and $fw.Top -eq 320 -and $fw.Width -eq 1200 -and $fw.Height -eq 760) ('partially offscreen bounds must clamp: ' + $fw.Left + ',' + $fw.Top + ' ' + $fw.Width + 'x' + $fw.Height)
        # Completely offscreen saved bounds must fall back to a centered, fully visible window rather than a negative/overhanging position.
        $bad = Merge-BcUiSettings -Object ([pscustomobject]@{ RememberWindow = $true; Window = [pscustomobject]@{ Left = 5000; Top = 90; Width = 1200; Height = 760 } })
        $fw.WindowStartupLocation = 'Manual'
        Assert-True ((Restore-BcUiWindowBounds -Window $fw -Settings $bad -WorkAreas $areas) -eq $true -and $fw.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $fw.Left -eq 360 -and $fw.Top -eq 160 -and $fw.Width -eq 1200 -and $fw.Height -eq 760) ('fully offscreen bounds must recenter: ' + $fw.Left + ',' + $fw.Top)
        Assert-True (Test-BcRectVisible -Rect ([pscustomobject]@{ Left = $fw.Left; Top = $fw.Top; Width = $fw.Width; Height = $fw.Height }) -WorkAreas $areas) 'offscreen fallback must be fully visible'
        # Below-minimum raw bounds are expanded to the minimum size at their clamped position.
        $small = [pscustomobject]@{ RememberWindow = $true; Window = [pscustomobject]@{ Left = 10; Top = 10; Width = 800; Height = 600 } }
        Assert-True ((Restore-BcUiWindowBounds -Window $fw -Settings $small -WorkAreas $areas) -eq $true -and $fw.Left -eq 10 -and $fw.Top -eq 10 -and $fw.Width -eq 1024 -and $fw.Height -eq 680) ('too-small bounds must clamp to minimum size: ' + $fw.Left + ',' + $fw.Top + ' ' + $fw.Width + 'x' + $fw.Height)
        # RememberWindow=false still centers the default 1200x760 window inside the work area.
        $sOff = [pscustomobject]@{ RememberWindow = $false; Window = [pscustomobject]@{ Left = 120; Top = 90; Width = 1200; Height = 760 } }
        Assert-True ((Restore-BcUiWindowBounds -Window $fw -Settings $sOff -WorkAreas $areas) -eq $true -and $fw.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::Manual -and $fw.Left -eq 360 -and $fw.Top -eq 160 -and $fw.Width -eq 1200 -and $fw.Height -eq 760) 'RememberWindow=false must still center inside the work area'
        # 1024x768 screen with a 40px taskbar => work area 1024x728. Default and stale-overhanging rects must fit fully.
        $wa1024 = @([pscustomobject]@{ Left = 0; Top = 0; Width = 1024; Height = 728 })
        $c1024 = Get-BcUiClampedWindowRect -RequestedRect $null -WorkAreas $wa1024
        Assert-True ($null -ne $c1024 -and $c1024.Left -eq 0 -and $c1024.Top -eq 0 -and $c1024.Width -eq 1024 -and $c1024.Height -eq 728 -and $c1024.ClampedSize) ('1024x768 default placement must be 0,0 1024x728: ' + (($c1024 | Out-String).Trim()))
        Assert-True (Test-BcRectVisible -Rect $c1024 -WorkAreas $wa1024) '1024x768 default placement must be fully visible'
        $stale = [pscustomobject]@{ Left = -88; Top = -16; Width = 1200; Height = 760 }
        $cStale = Get-BcUiClampedWindowRect -RequestedRect $stale -WorkAreas $wa1024
        Assert-True ($null -ne $cStale -and $cStale.Left -eq 0 -and $cStale.Top -eq 0 -and $cStale.Width -eq 1024 -and $cStale.Height -eq 728) ('stale -88,-16 overhanging rect must clamp to 0,0 1024x728: ' + (($cStale | Out-String).Trim()))
        Assert-True ($cStale.Left -ne -88 -and $cStale.Top -ne -16) 'window must never restore to negative overhanging origin -88,-16'
        Assert-True (Test-BcRectVisible -Rect $cStale -WorkAreas $wa1024) '1024x768 clamped saved placement must be fully visible'
        $fw.Left = [double]150; $fw.Top = [double]110
        Assert-True ((Restore-BcUiWindowBounds -Window $fw -Settings $s -WorkAreas $wa1024) -eq $true -and $fw.Width -eq 1024 -and $fw.Height -eq 728 -and $fw.Left -eq 0 -and $fw.Top -eq 0) ('Restore on 1024x768 work area must clamp: ' + $fw.Left + ',' + $fw.Top + ' ' + $fw.Width + 'x' + $fw.Height)
        # 1280x800 screen with a 40px taskbar => work area 1280x760. Default 1200x760 must be centered (40,0) without overflow.
        $wa1280 = @([pscustomobject]@{ Left = 0; Top = 0; Width = 1280; Height = 760 })
        $c1280 = Get-BcUiClampedWindowRect -RequestedRect $null -WorkAreas $wa1280
        Assert-True ($null -ne $c1280 -and $c1280.Left -eq 40 -and $c1280.Top -eq 0 -and $c1280.Width -eq 1200 -and $c1280.Height -eq 760) ('1280x800 default placement must be centered at 40,0 1200x760: ' + (($c1280 | Out-String).Trim()))
        Assert-True (Test-BcRectVisible -Rect $c1280 -WorkAreas $wa1280) '1280x800 default placement must be fully visible'
        $nearEdge = [pscustomobject]@{ Left = 1260; Top = 20; Width = 1200; Height = 760 }
        $cEdge = Get-BcUiClampedWindowRect -RequestedRect $nearEdge -WorkAreas $wa1280
        Assert-True ($cEdge.Left -eq 80 -and $cEdge.Top -eq 0 -and $cEdge.Width -eq 1200 -and $cEdge.Height -eq 760 -and (Test-BcRectVisible -Rect $cEdge -WorkAreas $wa1280)) ('1280x800 overhanging placement must clamp into 80,0: ' + (($cEdge | Out-String).Trim()))
        # Multi-monitor: a saved rect on the left secondary monitor stays there; a monitor-spanning rect clamps into the area with the larger overlap.
        $dual = @([pscustomobject]@{ Left = -1920; Top = 0; Width = 1920; Height = 1080 }, [pscustomobject]@{ Left = 0; Top = 0; Width = 1920; Height = 1080 })
        $cLeft = Get-BcUiClampedWindowRect -RequestedRect ([pscustomobject]@{ Left = -1700; Top = 100; Width = 1200; Height = 760 }) -WorkAreas $dual
        Assert-True ($cLeft.Left -eq -1700 -and $cLeft.Top -eq 100 -and (Test-BcRectVisible -Rect $cLeft -WorkAreas $dual)) ('left secondary monitor bounds must be preserved: ' + (($cLeft | Out-String).Trim()))
        $cSpan = Get-BcUiClampedWindowRect -RequestedRect ([pscustomobject]@{ Left = -700; Top = 100; Width = 1200; Height = 760 }) -WorkAreas $dual
        Assert-True ($cSpan.Left -eq -1200 -and $cSpan.Top -eq 100 -and $cSpan.Width -eq 1200 -and $cSpan.Height -eq 760 -and (Test-BcRectVisible -Rect $cSpan -WorkAreas $dual)) ('spanning bounds must clamp into the larger-overlap monitor: ' + (($cSpan | Out-String).Trim()))
        Assert-True ($null -ne (Get-BcUiClampedWindowRect -RequestedRect $null -WorkAreas @([pscustomobject]@{ Left = 0; Top = 0; Width = 1920; Height = 1080 })) -and $null -eq (Get-BcUiClampedWindowRect -RequestedRect $null -WorkAreas @([pscustomobject]@{ Left = 0; Top = 0; Width = 'wide'; Height = 1080 })) -and $null -eq (Get-BcUiClampedWindowRect -RequestedRect $null -WorkAreas @())) 'malformed or empty work areas must yield no placement'
        # With no usable work-area info Restore falls back to WPF CenterScreen instead of throwing.
        $fwNoArea = [pscustomobject]@{ WindowState = 'Normal'; WindowStartupLocation = 'Manual' }
        Assert-True ((Restore-BcUiWindowBounds -Window $fwNoArea -Settings $s -WorkAreas @()) -eq $false -and $fwNoArea.WindowStartupLocation -eq [System.Windows.WindowStartupLocation]::CenterScreen) 'missing work areas must fall back to CenterScreen'
        $script:T6SavedGeometry = $null
        $script:BcUiSaveSettingsHandler = { param($Settings) $script:T6SavedGeometry = $Settings.Window }
        try {
            $fw.Left = 150; $fw.Top = 110
            Assert-True ((Save-BcUiWindowBounds -Window $fw -Settings $s) -eq $true -and $script:T6SavedGeometry.Left -eq 150 -and $script:T6SavedGeometry.Width -eq 1280 -and $s.Window.Top -eq 110) 'save bounds mismatch'
            $savedWidth = [double]$s.Window.Width
            $s.RememberWindow = $false; $script:T6SavedGeometry = $null
            Assert-True ((Save-BcUiWindowBounds -Window $fw -Settings $s) -eq $false -and $null -eq $script:T6SavedGeometry -and $s.Window.Width -eq $savedWidth) 'RememberWindow=false must not save or alter geometry'
        } finally { Remove-Variable -Name T6SavedGeometry -Scope Script -ErrorAction SilentlyContinue }
    }

    Check 'T6 review fixes: persist chosen capacity, release ownership on cancel, keep retry cache size' {
        $persistHook = $script:BcWizardPersistHandler
        $origActive = $script:ActiveJob
        try {
            $persistLog = New-Object System.Collections.ArrayList
            $script:T6WizardPersist = $persistLog
            $script:BcWizardPersistHandler = { param($Settings) [void]$script:T6WizardPersist.Add($Settings) }
            $script:T6Jobs = New-Object System.Collections.ArrayList
            $script:BcWizardJobStarter = { param($Kind, $Arguments) $j = [pscustomobject]@{ Id = ('job-fix-' + $script:T6Jobs.Count); Kind = $Kind; Script = 'install.ps1'; Arguments = @($Arguments); LogPath = 'C:\fake\fix.log'; AsyncState = [hashtable]::Synchronized(@{ Done = $false; Tail = '' }) }; [void]$script:T6Jobs.Add($j); return $j }
            $script:BcWizardJobCompleter = { param($Job, $Result) }
            $script:BcWizardFinalConfirmHandler = { param($w) return $true }
            $script:BcWizardConsentHandler = { param($w, $ActionText) return $true }
            $script:BcWizardRetryConfirmHandler = { param($w) return $true }
            $seed = Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'last'; LastCapacityBytes = [int64]34359738368; SampleIntervalMs = 1000; ChartWindowSeconds = 120; RememberWindow = $true })
            $script:ActiveJob = $null
            $wf = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $seed -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $wf -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $wf)
            [void](Set-BcWizardCacheDisk -Wizard $wf -DiskNumber 2)
            [void](Set-BcWizardCapacityText -Wizard $wf -Text '40'); [void](Invoke-BcWizardNext -Wizard $wf); [void](Invoke-BcWizardNext -Wizard $wf)
            [void](Set-BcWizardWipeConsent -Wizard $wf -Checked $true)
            Assert-True ((Invoke-BcWizardSubmit -Wizard $wf) -eq $true) 'persistence fixture submit failed'
            $expected = [int64](40GB)
            Assert-True ([int64]$wf.Settings.LastCapacityBytes -eq $expected -and [int64]$seed.LastCapacityBytes -eq $expected -and $persistLog.Count -eq 1) ('wizard submit must record LastCapacityBytes in settings and persist once: wizard=' + [int64]$wf.Settings.LastCapacityBytes + ' seed=' + [int64]$seed.LastCapacityBytes + ' calls=' + $persistLog.Count)
            $reopen = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $seed -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $reopen -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $reopen); [void](Set-BcWizardCacheDisk -Wizard $reopen -DiskNumber 2)
            Assert-True ($null -ne $reopen.CapacityState -and [int64]$reopen.CapacityState.DataBytes -eq $expected) ('new wizard should default to last 40 GiB: ' + [string]$reopen.CapacityText + ' bytes=' + [string]$reopen.CapacityState.DataBytes)
            # Running wizard closed by user releases ownership so the main timer can reap the job.
            Invoke-BcWizardCancelRequest -Wizard $wf
            Assert-True ($wf.Status -eq 'running' -and $wf.ClosedWhileRunning -and $wf.CloseRequested -and [string]$script:BcUiWizardOwnedJobId -eq '') ('running cancel must release wizard job ownership: status=' + $wf.Status + ' owned=' + [string]$script:BcUiWizardOwnedJobId)
            Assert-True ($null -ne $script:ActiveJob -and $script:ActiveJob -eq $wf.Job) 'cancel must leave ActiveJob for main timer to reap, not drop it'
            # Retry must keep the chosen capacity bytes.
            $script:T6Jobs.Clear()
            $script:ActiveJob = $null
            $wr = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings (Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'max' })) -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $wr -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $wr); [void](Set-BcWizardCacheDisk -Wizard $wr -DiskNumber 2)
            [void](Set-BcWizardCapacityText -Wizard $wr -Text '40'); [void](Invoke-BcWizardNext -Wizard $wr); [void](Invoke-BcWizardNext -Wizard $wr)
            [void](Set-BcWizardWipeConsent -Wizard $wr -Checked $true)
            [void](Invoke-BcWizardSubmit -Wizard $wr)
            $wr.Job.AsyncState['Done'] = $true; $wr.Job.AsyncState['Result'] = [pscustomobject]@{ ok = $false; type = 'install'; message = 'simulated fail' }
            [void](Invoke-BcWizardProgressTick -Wizard $wr)
            Assert-True ((Invoke-BcWizardRetry -Wizard $wr) -eq $true -and $script:T6Jobs.Count -eq 2) 'retry fixture failed'
            Assert-True ((@($script:T6Jobs[1].Arguments) -join '|') -eq '-CacheDiskNumber|2|-TargetDriveLetter|F|-CacheBytes|42949672960') ('retry must retain 40 GiB: ' + (@($script:T6Jobs[1].Arguments) -join '|'))
        } finally {
            $script:BcWizardPersistHandler = $persistHook
            $script:ActiveJob = $origActive
            $script:BcUiWizardOwnedJobId = ''
            Remove-Variable -Name T6Jobs,T6WizardPersist -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T6 review fixes: options Apply keeps last capacity from snapshot and never mutates caller seed' {
        $origPersist = $script:BcOptionsPersistHandler
        $origApplied = $script:BcOptionsRuntimeApplyHandler
        try {
            $persistedList = New-Object System.Collections.ArrayList
            $script:BcOptionsPersistHandler = { param($Settings) [void]$persistedList.Add($Settings) }
            $script:BcOptionsRuntimeApplyHandler = $null
            $seed = Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'max'; LastCapacityBytes = [int64]0; SampleIntervalMs = 1000; ChartWindowSeconds = 120 })
            $snap40 = [pscustomobject]@{ State = [pscustomobject]@{ status = 'stopped'; cacheDiskNumber = 2; cacheDataBytes = [int64]40GB }; DriverVersion = '1.2.3'; TestSigning = $false }
            $om = Initialize-BcOptionsModel -Settings $seed -Snapshot $snap40 -Metadata ([pscustomobject]@{ Done = $true })
            $om.Settings.SampleIntervalMs = 2000
            Assert-True ((Invoke-BcOptionsApply -Options $om) -eq $true -and $persistedList.Count -eq 1) 'options apply fixture failed'
            Assert-True ([int64]$persistedList[0].LastCapacityBytes -eq [int64]40GB -and [int64]$om.Settings.LastCapacityBytes -eq [int64]40GB -and [int64]$om.Original.LastCapacityBytes -eq [int64]40GB) ('Apply must record snapshot last capacity into candidate/baseline: ' + [int64]$persistedList[0].LastCapacityBytes)
            Assert-True ([int64]$seed.LastCapacityBytes -eq [int64]0 -and $seed.DefaultCapacityMode -eq 'max') 'Apply must not mutate caller original settings'
        } finally {
            $script:BcOptionsPersistHandler = $origPersist
            $script:BcOptionsRuntimeApplyHandler = $origApplied
        }
    }

    Check 'T6 review fixes: metadata worker extracts single-line product version from packaged VERSION.txt' {
        $distApp = Join-Path $root 'dist\机械盘加速\app'
        if (-not (Test-Path -LiteralPath (Join-Path $distApp 'driver\VERSION.txt'))) {
            Write-Host 'SKIP  T6 metadata worker version extraction (dist artifacts not present in repo)'
            return
        }
        $om = $null
        try {
            $om = Initialize-BcOptionsModel -Settings $t6Settings -Snapshot $t6Snap -AppRoot $distApp -LogsDir ([IO.Path]::GetTempPath())
            Start-BcOptionsMetadataWorker -Options $om
            $deadline = [DateTime]::UtcNow.AddSeconds(8)
            while (-not [bool]$om.Metadata['Done'] -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
            [void](Sync-BcOptionsMetadata -Options $om)
            Assert-True ([bool]$om.Metadata['Done'] -and [string]$om.ProductVersion -eq '1.0.2' -and [string]$om.ProductVersion -notmatch '[\r\n]') ('worker must extract version=1.0.2 into a single line: [' + [string]$om.ProductVersion + ']')
            $about = Get-BcOptionsAboutText -Options $om
            Assert-True ($about.Contains('产品版本：1.0.2') -and $about -notmatch 'package=') 'About must show parsed version, not raw manifest'
        } finally { if ($null -ne $om) { try { Close-BcOptionsDialogWorker -Options $om } catch { } } }
    }

    Check 'T6 review fixes: New-BcL2File reuses existing cache file of identical size without recreate' {
        $r = & {
            $script:T6L2Remove = 0; $script:T6L2Create = 0
            function Test-Path { param([string]$LiteralPath) return $true }
            function Get-Item { param([string]$LiteralPath, [switch]$Force) return [pscustomobject]@{ Length = [int64]42949672960 } }
            function Remove-Item { param([string]$LiteralPath, [switch]$Force, $ErrorAction) $script:T6L2Remove = [int]$script:T6L2Remove + 1; throw 'must not remove' }
            function fsutil.exe { $script:T6L2Create = [int]$script:T6L2Create + 1; throw 'must not create' }
            . (Join-Path $lib 'cachefile.ps1')
            $ret = New-BcL2File -DriveLetter 'G:' -FileBytes ([int64]42949672960)
            return [pscustomobject]@{ Result = $ret; Removes = $script:T6L2Remove; Creates = $script:T6L2Create }
        }
        Assert-True ($r.Result -eq 'G:\blockcache.bin' -and $r.Removes -eq 0 -and $r.Creates -eq 0) ('same-size cache file must be reused unchanged: ' + ($r | ConvertTo-Json -Compress))
    }

    Check 'T6 rereview fixes: options Apply preserves newer saved LastCapacityBytes over a stale snapshot' {
        $origPersist = $script:BcOptionsPersistHandler
        $origApplied = $script:BcOptionsRuntimeApplyHandler
        try {
            $persistedList = New-Object System.Collections.ArrayList
            $script:BcOptionsPersistHandler = { param($Settings) [void]$persistedList.Add($Settings) }
            $script:BcOptionsRuntimeApplyHandler = $null
            $seedLast = Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'last'; LastCapacityBytes = [int64]40GB; SampleIntervalMs = 1000; ChartWindowSeconds = 120 })
            $staleSnap = [pscustomobject]@{ State = [pscustomobject]@{ status = 'stopped'; cacheDiskNumber = 2; cacheDataBytes = [int64]32GB }; DriverVersion = '1.2.3'; TestSigning = $false }
            $omKeep = Initialize-BcOptionsModel -Settings $seedLast -Snapshot $staleSnap -Metadata ([pscustomobject]@{ Done = $true })
            $omKeep.Settings.SampleIntervalMs = 2000
            Assert-True ((Invoke-BcOptionsApply -Options $omKeep) -eq $true -and $persistedList.Count -eq 1) 'rereview options Apply fixture failed'
            $kept = $persistedList[0]
            Assert-True ([int64]$kept.LastCapacityBytes -eq [int64]40GB -and [int64]$omKeep.Settings.LastCapacityBytes -eq [int64]40GB -and [int64]$omKeep.Original.LastCapacityBytes -eq [int64]40GB) ('newer saved LastCapacityBytes must win over stale snapshot 32 GiB: ' + [int64]$kept.LastCapacityBytes)
            Assert-True ($kept.SampleIntervalMs -eq 2000 -and [int64]$seedLast.LastCapacityBytes -eq [int64]40GB -and $seedLast.SampleIntervalMs -eq 1000) 'Apply must still save unrelated options without mutating caller seed'
            $reopenLast = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $kept -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $reopenLast -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $reopenLast); [void](Set-BcWizardCacheDisk -Wizard $reopenLast -DiskNumber 2)
            Assert-True ($null -ne $reopenLast.CapacityState -and [int64]$reopenLast.CapacityState.DataBytes -eq [int64]40GB) ('next wizard must keep saved 40 GiB after Options Apply: ' + [string]$reopenLast.CapacityState.DataBytes)
            # Bidirectional contract: a zero saved value still backfills from a valid snapshot.
            $seedZero = Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'max'; LastCapacityBytes = [int64]0; SampleIntervalMs = 1000; ChartWindowSeconds = 120 })
            $omZero = Initialize-BcOptionsModel -Settings $seedZero -Snapshot $staleSnap -Metadata ([pscustomobject]@{ Done = $true })
            $omZero.Settings.SampleIntervalMs = 2000
            Assert-True ((Invoke-BcOptionsApply -Options $omZero) -eq $true -and $persistedList.Count -eq 2) 'backfill options Apply fixture failed'
            Assert-True ([int64]$persistedList[1].LastCapacityBytes -eq [int64]32GB -and [int64]$omZero.Original.LastCapacityBytes -eq [int64]32GB -and [int64]$seedZero.LastCapacityBytes -eq [int64]0) ('zero LastCapacityBytes should backfill from snapshot 32 GiB: ' + [int64]$persistedList[1].LastCapacityBytes)
        } finally {
            $script:BcOptionsPersistHandler = $origPersist
            $script:BcOptionsRuntimeApplyHandler = $origApplied
        }
    }

    Check 'T6 rereview fixes: wizard persistence failure is visible during running and completion without cancelling the job' {
        $persistHook = $script:BcWizardPersistHandler
        $origActive = $script:ActiveJob
        $origStarter = $script:BcWizardJobStarter
        $origCompleter = $script:BcWizardJobCompleter
        $origFinal = $script:BcWizardFinalConfirmHandler
        $origConsent = $script:BcWizardConsentHandler
        try {
            $script:T6R2Jobs = New-Object System.Collections.ArrayList
            $script:BcWizardPersistHandler = { param($Settings) throw 'simulated disk-full persistence failure' }
            $script:BcWizardJobStarter = { param($Kind, $Arguments) $j = [pscustomobject]@{ Id = 'job-r2'; Kind = $Kind; Arguments = @($Arguments); LogPath = 'C:\fake\r2.log'; AsyncState = [hashtable]::Synchronized(@{ Done = $false; Tail = '' }) }; [void]$script:T6R2Jobs.Add($j); return $j }
            $script:BcWizardJobCompleter = { param($Job, $Result) }
            $script:BcWizardFinalConfirmHandler = { param($w) return $true }
            $script:BcWizardConsentHandler = { param($w, $ActionText) return $true }
            $script:ActiveJob = $null
            $seedR2 = Merge-BcUiSettings -Object ([pscustomobject]@{ DefaultCapacityMode = 'last'; LastCapacityBytes = [int64]0; SampleIntervalMs = 1000; ChartWindowSeconds = 120 })
            $wR2 = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $seedR2 -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $wR2 -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $wR2); [void](Set-BcWizardCacheDisk -Wizard $wR2 -DiskNumber 2)
            [void](Set-BcWizardCapacityText -Wizard $wR2 -Text '60'); [void](Invoke-BcWizardNext -Wizard $wR2); [void](Invoke-BcWizardNext -Wizard $wR2)
            [void](Set-BcWizardWipeConsent -Wizard $wR2 -Checked $true)
            $submittedR2 = Invoke-BcWizardSubmit -Wizard $wR2
            Assert-True ($submittedR2 -eq $true -and $wR2.Status -eq 'running' -and $script:T6R2Jobs.Count -eq 1 -and $wR2.Job -eq $script:T6R2Jobs[0] -and -not $wR2.CancelRequested -and -not $wR2.CloseRequested) 'persistence failure must not cancel or block task start'
            Assert-True ([string]$wR2.PersistError -like '*simulated disk-full*') ('PersistError should capture cause: ' + [string]$wR2.PersistError)
            $noticeR2 = [string]$wR2.PersistenceNotice
            Assert-True (-not [string]::IsNullOrWhiteSpace($noticeR2) -and $noticeR2 -like '*容量偏好未能保存*' -and $noticeR2 -like '*simulated disk-full*' -and $noticeR2 -like '*本次任务继续*') ('visible persistence notice missing: ' + $noticeR2)
            Assert-True ([string]$wR2.OutcomeText -like '*容量偏好未能保存*' -and $wR2.OutcomeText -like '*simulated disk-full*') ('running wizard outcome/status should expose warning: ' + [string]$wR2.OutcomeText)
            $wR2.Job.AsyncState['Done'] = $true; $wR2.Job.AsyncState['Result'] = [pscustomobject]@{ ok = $true; type = 'install'; rebootRequired = $true; message = '安装完成，重启电脑后生效。' }
            [void](Invoke-BcWizardProgressTick -Wizard $wR2)
            Assert-True ($wR2.Status -eq 'pending_reboot' -and [string]$wR2.PersistenceNotice -eq $noticeR2) 'persistence notice must survive completion'
            Assert-True ([string]$wR2.OutcomeText -like '*安装完成*' -and [string]$wR2.OutcomeText -like '*容量偏好未能保存*' -and [string]$wR2.OutcomeText -like '*simulated disk-full*') ('completion outcome must not overwrite persistence notice: ' + [string]$wR2.OutcomeText)
            # A second fixture checks the failed completion state also retains the notice next to the failure reason.
            $script:ActiveJob = $null
            $wR2F = Initialize-BcWizardModel -Mode 'install' -Snapshot $t6Snap -Settings $seedR2 -AppRoot (Get-BcUiAppRoot) -PhysicalTestMode $false
            [void](Set-BcWizardTarget -Wizard $wR2F -DriveLetter 'F'); [void](Invoke-BcWizardNext -Wizard $wR2F); [void](Set-BcWizardCacheDisk -Wizard $wR2F -DiskNumber 2)
            [void](Set-BcWizardCapacityText -Wizard $wR2F -Text '60'); [void](Invoke-BcWizardNext -Wizard $wR2F); [void](Invoke-BcWizardNext -Wizard $wR2F)
            [void](Set-BcWizardWipeConsent -Wizard $wR2F -Checked $true)
            [void](Invoke-BcWizardSubmit -Wizard $wR2F)
            $wR2F.Job.AsyncState['Done'] = $true; $wR2F.Job.AsyncState['Result'] = [pscustomobject]@{ ok = $false; type = 'install'; message = '模拟格式化失败' }
            [void](Invoke-BcWizardProgressTick -Wizard $wR2F)
            Assert-True ($wR2F.Status -eq 'failed' -and [string]$wR2F.OutcomeText -like '*模拟格式化失败*' -and [string]$wR2F.OutcomeText -like '*容量偏好未能保存*' -and [string]$wR2F.PersistenceNotice -eq $noticeR2) ('failed completion must keep failure reason and persistence notice: ' + [string]$wR2F.OutcomeText)
        } finally {
            $script:BcWizardPersistHandler = $persistHook
            $script:ActiveJob = $origActive
            $script:BcWizardJobStarter = $origStarter
            $script:BcWizardJobCompleter = $origCompleter
            $script:BcWizardFinalConfirmHandler = $origFinal
            $script:BcWizardConsentHandler = $origConsent
            Remove-Variable -Name T6R2Jobs -Scope Script -ErrorAction SilentlyContinue
        }
    }
    $script:BcWizardPersistHandler = $null
    Remove-Variable -Name T6WizardPersist -Scope Script -ErrorAction SilentlyContinue

    # ===== Task 7: old-driver banner/update job compatibility, capacity guards, packaging manifest =====
    Check 'T7: driver compatibility matrix distinguishes old, current, zero and unknown' {
        $old = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $false })
        Assert-True ($old.Known -eq $true -and $old.SupportsV3 -eq $false -and $old.UpdateAvailable -eq $true -and $old.CapacityBlocked -eq $true -and [uint64]$old.Version -eq [uint64]0x00020000) 'old v0.2 driver should be known/unsupported/blocked/update available'
        Assert-True ([string]$old.Message -like '*旧版*' -and [string]$old.Message -like '*容量自定义不可用*' -and [string]$old.Message -like '*更新驱动*' -and [string]$old.Message -like '*重启*') ('old driver message: ' + [string]$old.Message)

        $below = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0x0002FFFF; DriverSupportsV3 = $false })
        Assert-True ($below.UpdateAvailable -eq $true -and $below.CapacityBlocked -eq $true) '0x0002FFFF should still be old/blocked'

        $v3False = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0x00030000; DriverSupportsV3 = $false })
        Assert-True ($v3False.Known -eq $true -and $v3False.SupportsV3 -eq $false -and $v3False.UpdateAvailable -eq $false -and $v3False.CapacityBlocked -eq $true) 'explicit unsupported v3-version driver must block capacity without old-driver banner'
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$v3False.Message)) 'unsupported driver must carry a capacity reason'

        $v3 = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true })
        Assert-True ($v3.Known -eq $true -and $v3.SupportsV3 -eq $true -and $v3.UpdateAvailable -eq $false -and $v3.CapacityBlocked -eq $false -and [string]::IsNullOrEmpty([string]$v3.Message)) 'v3 capable driver must not be blocked or offered an update'

        $zero = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0; DriverSupportsV3 = $false })
        Assert-True ($zero.Known -eq $true -and $zero.SupportsV3 -eq $false -and $zero.UpdateAvailable -eq $false -and $zero.CapacityBlocked -eq $false -and [uint64]$zero.Version -eq [uint64]0) 'no driver installed (version 0) must hide update and not claim unsupported installed driver'

        $unknown = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0x00020000 })
        Assert-True ($unknown.Known -eq $false -and $unknown.SupportsV3 -eq $false -and $unknown.UpdateAvailable -eq $false -and $unknown.CapacityBlocked -eq $false) 'unknown DriverSupportsV3 must not pretend support or show old-driver update'
        $nullProp = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $null })
        Assert-True ($nullProp.Known -eq $false -and $nullProp.SupportsV3 -eq $false -and $nullProp.UpdateAvailable -eq $false -and $nullProp.CapacityBlocked -eq $false) 'null DriverSupportsV3 must be treated as unknown'
        $stringProp = Get-BcUiDriverCompat -Snapshot ([pscustomobject]@{ DriverVersion = [uint32]0x00020000; DriverSupportsV3 = 'False' })
        Assert-True ($stringProp.Known -eq $false -and $stringProp.SupportsV3 -eq $false -and $stringProp.UpdateAvailable -eq $false -and $stringProp.CapacityBlocked -eq $false) 'non-boolean DriverSupportsV3 must be treated as unknown'
        $nullSnap = Get-BcUiDriverCompat -Snapshot $null
        Assert-True ($nullSnap.Known -eq $false -and $nullSnap.SupportsV3 -eq $false -and $nullSnap.UpdateAvailable -eq $false -and $nullSnap.CapacityBlocked -eq $false -and [uint64]$nullSnap.Version -eq [uint64]0) 'null snapshot compat'
    }

    Check 'T7: capacity panel disables editing on old/unsupported driver and leaves unknown to backend guard' {
        $t7SavedActive = $script:ActiveJob
        $script:ActiveJob = $null
        try {
            $stateObj = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            $makeSnap = {
                param([string]$key, $st, [uint32]$ver, $supports)
                $snap = [pscustomobject]@{
                    Key = $key; State = $st; DriverVersion = $ver; DriverSupportsV3 = $supports
                    ResizeJournalInterrupted = $false; ResizeJournal = $null
                    TotalRamBytes = [int64]0; FreeRamBytes = [int64]0; UsedRamBytes = [int64]0
                    Disks = @(); CacheCandidates = @(); TargetCandidates = @(); L2 = $null; Admin = $true; AuxErrors = @(); TestSigning = $null
                }
                return $snap
            }
            $oldSnap = & $makeSnap 'running' $stateObj ([uint32]0x00020000) $false
            Reset-BcCapacityEditState
            $oldPanel = Update-BcCapacityPanel -Window $null -Snapshot $oldSnap -Sample $null -State (New-BcUiAppState)
            Assert-True ($oldPanel.Enabled -eq $false -and $oldPanel.CanApply -eq $false -and $oldPanel.CanCancel -eq $false -and $oldPanel.DriverBlocked -eq $true) 'old driver running must disable capacity editing and report DriverBlocked'
            Assert-True ([string]$oldPanel.Reason -like '*旧版*' -and [string]$oldPanel.Reason -like '*容量自定义不可用*' -and [string]$oldPanel.Reason -like '*更新驱动*' -and [string]$oldPanel.Reason -like '*重启*') ('old driver panel reason: ' + [string]$oldPanel.Reason)
            Assert-True ([string]$oldPanel.ErrorText -eq [string]$oldPanel.Reason -and [string]$oldPanel.HintText -eq [string]$oldPanel.Reason) 'old driver reason must be surfaced as error/hint'

            $stoppedState = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            Reset-BcCapacityEditState
            $oldStopped = Update-BcCapacityPanel -Window $null -Snapshot (& $makeSnap 'stopped' $stoppedState ([uint32]0x00020000) $false) -Sample $null -State (New-BcUiAppState)
            Assert-True ($oldStopped.Enabled -eq $false -and $oldStopped.DriverBlocked -eq $true) 'old driver stopped must also disable capacity editing/reconfigure'

            Reset-BcCapacityEditState
            $v3Panel = Update-BcCapacityPanel -Window $null -Snapshot (& $makeSnap 'running' $stateObj ([uint32]0x00030200) $true) -Sample $null -State (New-BcUiAppState)
            Assert-True ($v3Panel.Enabled -eq $true -and $v3Panel.DriverBlocked -eq $false -and [string]::IsNullOrEmpty([string]$v3Panel.Reason)) 'v3 driver running must keep capacity editing enabled'

            Reset-BcCapacityEditState
            $v3FalseSnap = & $makeSnap 'stopped' $stoppedState ([uint32]0x00030200) $false
            $v3FalsePanel = Update-BcCapacityPanel -Window $null -Snapshot $v3FalseSnap -Sample $null -State (New-BcUiAppState)
            Assert-True ($v3FalsePanel.Enabled -eq $false -and $v3FalsePanel.DriverBlocked -eq $true -and [string]$v3FalsePanel.Reason -like '*容量自定义不可用*') 'explicit unsupported driver with v3 version must stay blocked'

            Reset-BcCapacityEditState
            $unknownSnap = & $makeSnap 'running' $stateObj ([uint32]0x00020000) $true
            $unknownSnap.PSObject.Properties.Remove('DriverSupportsV3')
            $unknownPanel = Update-BcCapacityPanel -Window $null -Snapshot $unknownSnap -Sample $null -State (New-BcUiAppState)
            Assert-True ($unknownPanel.Enabled -eq $true -and $unknownPanel.DriverBlocked -eq $false) 'unknown DriverSupportsV3 must not be treated as an installed old driver in the panel'

            Reset-BcCapacityEditState
            $zeroPanel = Update-BcCapacityPanel -Window $null -Snapshot (& $makeSnap 'running' $stateObj ([uint32]0) $false) -Sample $null -State (New-BcUiAppState)
            Assert-True ($zeroPanel.Enabled -eq $true -and $zeroPanel.DriverBlocked -eq $false) 'DriverVersion=0 must not be blocked as an installed old driver in the panel'
        } finally {
            $script:ActiveJob = $t7SavedActive
            Reset-BcCapacityEditState
        }
    }

    Check 'T7: action gating uses snapshot driver compatibility while preserving legacy calls without snapshot' {
        $stateObj = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368 }
        $stoppedState = [pscustomobject]@{ status = 'stopped'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368 }
        $oldRunning = [pscustomobject]@{ Key = 'running'; State = $stateObj; DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $false }
        $oldStopped = [pscustomobject]@{ Key = 'stopped'; State = $stoppedState; DriverVersion = [uint32]0x00020000; DriverSupportsV3 = $false }
        $v3Running = [pscustomobject]@{ Key = 'running'; State = $stateObj; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true }
        $v3Stopped = [pscustomobject]@{ Key = 'stopped'; State = $stoppedState; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true }
        $zeroSnap = [pscustomobject]@{ Key = 'running'; State = $stateObj; DriverVersion = [uint32]0; DriverSupportsV3 = $false }
        $unknownSnap = [pscustomobject]@{ Key = 'running'; State = $stateObj; DriverVersion = [uint32]0x00020000 }

        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'running' -Snapshot $oldRunning) -eq $true) 'UpdateDriver allowed for old driver running'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'stopped' -Snapshot $oldStopped) -eq $true) 'UpdateDriver allowed for old driver stopped'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'running' -Snapshot $v3Running) -eq $false) 'UpdateDriver rejected when driver is already v3'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'running' -Snapshot $zeroSnap) -eq $false) 'UpdateDriver rejected when no driver installed'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'running' -Snapshot $unknownSnap) -eq $false) 'UpdateDriver rejected when driver compatibility is unknown'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'running') -eq $true) 'legacy UpdateDriver call without snapshot keeps previous non-busy behavior'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'installing') -eq $false) 'legacy UpdateDriver still respects busy status'
        # R2 M-1: failed/abnormal are limited to retry/cleanup; driver update must be rejected in those states.
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'failed' -Snapshot $oldRunning) -eq $false) 'UpdateDriver must be rejected in failed state (M-1)'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'abnormal' -Snapshot $oldRunning) -eq $false) 'UpdateDriver must be rejected in abnormal state (M-1)'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'failed' -Snapshot $v3Running) -eq $false) 'UpdateDriver stays rejected in failed state regardless of snapshot'
        Assert-True ((Test-BcUiActionAllowed -Action 'UpdateDriver' -Status 'abnormal' -Snapshot $unknownSnap) -eq $false) 'UpdateDriver stays rejected in abnormal state regardless of snapshot'

        Assert-True ((Test-BcUiActionAllowed -Action 'EditCapacity' -Status 'running' -Snapshot $oldRunning) -eq $false) 'old driver blocks EditCapacity'
        Assert-True ((Test-BcUiActionAllowed -Action 'ApplyCapacity' -Status 'running' -Snapshot $oldRunning) -eq $false) 'old driver blocks ApplyCapacity'
        Assert-True ((Test-BcUiActionAllowed -Action 'EditCapacity' -Status 'running' -Snapshot $v3Running) -eq $true) 'v3 driver allows EditCapacity'
        Assert-True ((Test-BcUiActionAllowed -Action 'ApplyCapacity' -Status 'running' -Snapshot $v3Running) -eq $true) 'v3 driver allows ApplyCapacity'
        Assert-True ((Test-BcUiActionAllowed -Action 'Reconfigure' -Status 'stopped' -Snapshot $oldStopped) -eq $false) 'old driver blocks Reconfigure even when stopped'
        Assert-True ((Test-BcUiActionAllowed -Action 'Reconfigure' -Status 'stopped' -Snapshot $v3Stopped) -eq $true) 'v3 driver allows Reconfigure when stopped'
        Assert-True ((Test-BcUiActionAllowed -Action 'Reconfigure' -Status 'stopped' -Snapshot $unknownSnap) -eq $true) 'unknown compatibility must not fabricate an old-driver block in action gating (backend guard applies)'
        Assert-True ((Test-BcUiActionAllowed -Action 'Stop' -Status 'running' -Snapshot $oldRunning) -eq $true) 'old driver must not block unrelated actions like Stop'
    }

    Check 'T7: Complete-BcUiJob update_driver reports pending reboot, failure log path and never marks failure as success' {
        $savedState = $script:UiState; $savedActive = $script:ActiveJob; $savedWindow = $script:UiWindow; $savedCompletion = $script:BcUiLastCompletion
        try {
            $script:UiWindow = $null
            $t7Ui = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState = $t7Ui
            $successJob = [pscustomobject]@{ Id = 't7success'; Kind = 'update_driver'; Operation = 'update_driver'; LogPath = 'C:\fake\update-driver.log'; AsyncTask = $null }
            $script:ActiveJob = $successJob
            $script:BcUiLastCompletion = $null
            Complete-BcUiJob -Job $successJob -Result ([pscustomobject]@{ ok = $true; message = '驱动已更新，需要重启电脑。'; rebootRequired = $true; version = 0x00030000 }) -NoMessageBox
            $done = $script:BcUiLastCompletion
            Assert-True ($null -ne $done -and $done.Ok -eq $true -and $done.Kind -eq 'update_driver' -and $done.RebootRequired -eq $true -and $done.Recover -eq $false) ('rebootRequired success completion fields: ' + (($done | Out-String).Trim()))
            Assert-True ([string]$done.Message -like '*重启*' -and [string]$done.Message -like '*立即重启*' -and [string]$done.Message -like '*稍后*' -and [string]$done.Message -notlike '*失败*') ('rebootRequired completion message: ' + [string]$done.Message)
            Assert-True ([string]$done.LogPath -eq 'C:\fake\update-driver.log' -and [string]$done.JobId -eq 't7success') 'completion should preserve log path and job id'
            Assert-True ([object]::ReferenceEquals($script:ActiveJob, $null) -and [bool]$script:UiState.PendingDriverUpdate -eq $true) 'successful update requiring reboot should set PendingDriverUpdate and clear ActiveJob'
            Assert-True ($script:UiState.HitPoints.Count -eq 0) 'update_driver completion must not corrupt chart state'

            $script:BcUiLastCompletion = $null
            $t7UiN = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState = $t7UiN
            $latestJob = [pscustomobject]@{ Id = 't7latest'; Kind = 'update_driver'; Operation = 'update_driver'; LogPath = 'C:\fake\latest.log'; AsyncTask = $null }
            $script:ActiveJob = $latestJob
            Complete-BcUiJob -Job $latestJob -Result ([pscustomobject]@{ ok = $true; message = '驱动已是最新，无需更新。'; rebootRequired = $false }) -NoMessageBox
            $doneN = $script:BcUiLastCompletion
            Assert-True ($null -ne $doneN -and $doneN.Ok -eq $true -and $doneN.Kind -eq 'update_driver' -and $doneN.RebootRequired -eq $false -and [bool]$script:UiState.PendingDriverUpdate -eq $false) 'already-up-to-date success must not enter pending reboot'
            Assert-True ([string]$doneN.Message -like '*已是最新*') ('already-up-to-date message: ' + [string]$doneN.Message)

            # R2 I-3: driver rollback failure requires reboot. It must stay failed
            # (Ok=false) while preserving rebootRequired, pending-reboot state and
            # an explicit reboot instruction; the UI must never reboot by itself.
            $script:BcUiLastCompletion = $null
            $t7UiF = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState = $t7UiF
            $script:T7UnitRebootCalls = 0
            $t7OrigRebootFn = $null
            try { $t7OrigRebootFn = (Get-Command Invoke-BcRebootNow -CommandType Function -ErrorAction Stop).ScriptBlock } catch { $t7OrigRebootFn = $null }
            Set-Item -Path Function:\Invoke-BcRebootNow -Value { $script:T7UnitRebootCalls = [int]$script:T7UnitRebootCalls + 1 }
            try {
                $failJob = [pscustomobject]@{ Id = 't7fail'; Kind = 'update_driver'; Operation = 'update_driver'; LogPath = 'C:\fake\update-driver-fail.log'; AsyncTask = $null }
                $script:ActiveJob = $failJob
                Complete-BcUiJob -Job $failJob -Result ([pscustomobject]@{ ok = $false; message = '模拟驱动更新失败'; rebootRequired = $true }) -NoMessageBox
                $doneF = $script:BcUiLastCompletion
                Assert-True ($null -ne $doneF -and $doneF.Ok -eq $false -and $doneF.Kind -eq 'update_driver' -and $doneF.RebootRequired -eq $true) ('failed update with rebootRequired must keep rebootRequired (I-3): ' + (($doneF | Out-String).Trim()))
                Assert-True ([string]$doneF.Message -like '*模拟驱动更新失败*' -and [string]$doneF.Message -like '*日志：C:\fake\update-driver-fail.log*') ('failed update message must include error and log path: ' + [string]$doneF.Message)
                Assert-True ([string]$doneF.Message -like '*重启*' -and [string]$doneF.Message -notlike '*更新完成*') ('failed update requiring reboot must explain reboot need: ' + [string]$doneF.Message)
                Assert-True ([string]$doneF.LogPath -eq 'C:\fake\update-driver-fail.log' -and [bool]$script:UiState.PendingDriverUpdate -eq $true) 'failed update with rebootRequired must keep LogPath and set PendingDriverUpdate (I-3)'
                Assert-True ([int]$script:T7UnitRebootCalls -eq 0) 'Complete-BcUiJob must never auto-reboot after a failed driver update'
                Assert-True ([string]$doneF.Message -like '*立即重启*' -and [string]$doneF.Message -like '*稍后*' -and [string]$doneF.Message -like '*清理*') ('failed update reboot guidance must mention reboot now/later and cleanup: ' + [string]$doneF.Message)
                # A failed update that does NOT require reboot still clears pending state.
                $script:BcUiLastCompletion = $null
                $t7UiF2 = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
                $script:UiState = $t7UiF2
                $failNoRebootJob = [pscustomobject]@{ Id = 't7fail2'; Kind = 'update_driver'; Operation = 'update_driver'; LogPath = 'C:\fake\update-driver-fail2.log'; AsyncTask = $null }
                $script:ActiveJob = $failNoRebootJob
                Complete-BcUiJob -Job $failNoRebootJob -Result ([pscustomobject]@{ ok = $false; message = '模拟签名校验失败'; rebootRequired = $false }) -NoMessageBox
                $doneF2 = $script:BcUiLastCompletion
                Assert-True ($null -ne $doneF2 -and $doneF2.Ok -eq $false -and $doneF2.RebootRequired -eq $false -and [bool]$script:UiState.PendingDriverUpdate -eq $false) 'failed update without rebootRequired must stay failed with PendingDriverUpdate=false'
                Assert-True ([string]$doneF2.Message -like '*模拟签名校验失败*' -and [string]$doneF2.Message -like '*日志：C:\fake\update-driver-fail2.log*') ('failed update without reboot message: ' + [string]$doneF2.Message)
                Assert-True ([int]$script:T7UnitRebootCalls -eq 0) 'failed update must not auto-reboot'
            } finally {
                if ($null -ne $t7OrigRebootFn) { Set-Item -Path Function:\Invoke-BcRebootNow -Value $t7OrigRebootFn }
                Remove-Variable -Name T7UnitRebootCalls -Scope Script -ErrorAction SilentlyContinue
            }
        } finally {
            $script:UiState = $savedState; $script:ActiveJob = $savedActive; $script:UiWindow = $savedWindow; $script:BcUiLastCompletion = $savedCompletion
            Reset-BcCapacityEditState
        }
    }

    Check 'T7: packaging manifest includes all UI runtime files and keeps driver/BOM safeguards' {
        $pkgPath = Join-Path $root 'tools\package.ps1'
        Assert-True (Test-Path -LiteralPath $pkgPath) 'missing tools\package.ps1'
        $pkgText = [IO.File]::ReadAllText($pkgPath)
        $requiredUi = @(
            'app\ui\styles.xaml','app\ui\main.xaml','app\ui\wizard.xaml','app\ui\options.xaml',
            'app\lib\ui-model.ps1','app\lib\ui-state.ps1','app\lib\ui-sampler.ps1','app\lib\ui-charts.ps1',
            'app\lib\ui-xaml.ps1','app\lib\ui-app.ps1','app\lib\ui-wizard.ps1','app\lib\ui-options.ps1'
        )
        foreach ($rel in $requiredUi) {
            Assert-True (Test-Path -LiteralPath (Join-Path (Join-Path $root 'product') $rel) -PathType Leaf) ('missing product UI file: ' + $rel)
            $count = [regex]::Matches($pkgText, [regex]::Escape($rel)).Count
            Assert-True ($count -ge 2) ('package.ps1 must reference ' + $rel + ' in both source-required and packaged verification lists (count=' + $count + ')')
        }
        Assert-True ($pkgText -match "Filter '\*\.ps1'") 'package.ps1 must keep BOM rewrite/check limited to *.ps1'
        Assert-True ($pkgText -notmatch "Filter '\*\.xaml'") 'package.ps1 must not require BOM on xaml files'
        Assert-True ($pkgText -like '*4B6A8BD1E008EC72734DE23F46A76877EE62576252EE9A843BF4D9318879785B*') 'package.ps1 driver SHA256 pin is missing'
        Assert-True ($pkgText -like '*Get-AuthenticodeSignature*' -and $pkgText -like '*BlockCache Test Driver*') 'package.ps1 driver signature verification is missing'
        Assert-True ($pkgText.Contains("'abcd1234'") -and $pkgText.Contains('[Environment]::UserName')) 'package.ps1 forbidden-content scan is missing'
    }

    Check 'T7 follow-up: cache-ops.ps1 exists with BOM/LF and its script contract is complete' {
        $cacheOps = Join-Path $root 'product\app\cache-ops.ps1'
        Assert-True (Test-Path -LiteralPath $cacheOps -PathType Leaf) 'missing product\app\cache-ops.ps1'
        $bytes = [IO.File]::ReadAllBytes($cacheOps)
        Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) 'cache-ops.ps1 must be UTF-8 with BOM'
        Assert-True (@($bytes | Where-Object { $_ -eq 0x0D }).Count -eq 0) 'cache-ops.ps1 must be LF-only'
        $tokens = $null; $errors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($cacheOps, [ref]$tokens, [ref]$errors)
        Assert-True (@($errors).Count -eq 0) ('cache-ops.ps1 parser errors: ' + (@($errors | ForEach-Object Message) -join '; '))
        $text = [IO.File]::ReadAllText($cacheOps, [Text.Encoding]::UTF8)
        foreach ($needle in @('Start-BcLog', 'Write-BcJobResult', 'Invoke-BcInvalidate', 'Invoke-BcResetStats', 'rebootRequired', 'Invalidate', 'ResetStats')) {
            Assert-True ($text.Contains($needle)) ('cache-ops.ps1 missing contract token: ' + $needle)
        }
        Assert-True ($text -notmatch 'Show-BcMessageBox' -and $text -notmatch 'Start-Process') 'cache-ops.ps1 must stay a background job script, not show UI or launch processes'
    }

    Check 'T7 follow-up: cache-ops main handles invalid input, success, failure and writes result every time' {
        $cacheOps = Join-Path $root 'product\app\cache-ops.ps1'
        Assert-True (Test-Path -LiteralPath $cacheOps -PathType Leaf) 'missing product\app\cache-ops.ps1'
        . $cacheOps
        Assert-True ($null -ne (Get-Command -Name 'Invoke-BcCacheOpsMain' -CommandType Function -ErrorAction SilentlyContinue)) 'cache-ops.ps1 must expose Invoke-BcCacheOpsMain when dot-sourced'
        $script:T7FCacheCalls = New-Object System.Collections.ArrayList
        $script:T7FCacheResults = New-Object System.Collections.ArrayList
        function Initialize-BcDirectories { }
        function Start-BcLog { param([string]$Name, [string]$JobId) [void]$script:T7FCacheCalls.Add(('log:' + $Name + ':' + $JobId)) }
        function Write-BcLog { param([string]$Message) [void]$script:T7FCacheCalls.Add(('msg:' + $Message)) }
        function Get-BcJobLogPath { param([string]$JobId) return ('C:\fake\' + $JobId + '.log') }
        function Write-BcJobResult { param([string]$JobId, $Result) [void]$script:T7FCacheResults.Add([pscustomobject]@{ JobId = $JobId; Result = $Result }) }
        function Invoke-BcInvalidate { param([int]$VolumeId) [void]$script:T7FCacheCalls.Add(('invalidate:' + $VolumeId)) }
        function Invoke-BcResetStats { param([int]$VolumeId) [void]$script:T7FCacheCalls.Add(('resetstats:' + $VolumeId)) }
        try {
            $code = Invoke-BcCacheOpsMain -Action 'Drop' -VolumeId 7 -JobId 't7bad'
            Assert-True ($code -eq 1 -and $script:T7FCacheResults.Count -eq 1) 'invalid action must fail and still write exactly one job result'
            $bad = $script:T7FCacheResults[0]
            Assert-True ($bad.JobId -eq 't7bad' -and $bad.Result.ok -eq $false -and $bad.Result.rebootRequired -eq $false -and [string]$bad.Result.message -like '*Invalidate*ResetStats*') ('invalid action result: ' + (($bad | Out-String).Trim()))
            Assert-True ([string]$bad.Result.logPath -eq 'C:\fake\t7bad.log' -and @($script:T7FCacheCalls | Where-Object { $_ -like 'invalidate:*' -or $_ -like 'resetstats:*' }).Count -eq 0) 'invalid action must not call driver and must report log path'
            Assert-True ($script:T7FCacheCalls -contains 'log:cache-ops:t7bad') 'cache-ops must start job log with Name=cache-ops and JobId'

            $script:T7FCacheResults.Clear(); $script:T7FCacheCalls.Clear()
            $code = Invoke-BcCacheOpsMain -Action 'Invalidate' -VolumeId -1 -JobId 't7neg'
            Assert-True ($code -eq 1 -and $script:T7FCacheResults.Count -eq 1 -and $script:T7FCacheResults[0].Result.ok -eq $false -and $script:T7FCacheResults[0].Result.rebootRequired -eq $false) 'invalid volume must fail with result'
            Assert-True ([string]$script:T7FCacheResults[0].Result.message -like '*卷号*' -and @($script:T7FCacheCalls | Where-Object { $_ -like 'invalidate:*' }).Count -eq 0) ('invalid volume message: ' + [string]$script:T7FCacheResults[0].Result.message)

            $script:T7FCacheResults.Clear(); $script:T7FCacheCalls.Clear()
            $code = Invoke-BcCacheOpsMain -Action 'Invalidate' -VolumeId 7 -JobId 't7clear'
            Assert-True ($code -eq 0 -and $script:T7FCacheResults.Count -eq 1) 'clear success must exit 0 and write result'
            $okClear = $script:T7FCacheResults[0].Result
            Assert-True ($okClear.ok -eq $true -and $okClear.action -eq 'Invalidate' -and $okClear.volumeId -eq 7 -and $okClear.rebootRequired -eq $false -and [string]$okClear.message -like '*清空*重新预热*命中率*') ('clear success result: ' + (($okClear | Out-String).Trim()))
            Assert-True ($script:T7FCacheCalls -contains 'invalidate:7' -and [string]$okClear.logPath -eq 'C:\fake\t7clear.log') 'clear success must call driver Invalidate(7) and report log path'

            $script:T7FCacheResults.Clear(); $script:T7FCacheCalls.Clear()
            $code = Invoke-BcCacheOpsMain -Action 'resetstats' -VolumeId 7 -JobId 't7stats'
            Assert-True ($code -eq 0 -and $script:T7FCacheResults.Count -eq 1) 'reset stats success must exit 0 and write result'
            $okStats = $script:T7FCacheResults[0].Result
            Assert-True ($okStats.ok -eq $true -and $okStats.action -eq 'ResetStats' -and $okStats.volumeId -eq 7 -and $okStats.rebootRequired -eq $false -and [string]$okStats.message -like '*统计已重置*曲线*重新开始*') ('reset stats success result: ' + (($okStats | Out-String).Trim()))
            Assert-True ($script:T7FCacheCalls -contains 'resetstats:7') 'reset stats success must call driver ResetStats(7)'

            function Invoke-BcInvalidate { param([int]$VolumeId) throw '模拟清空失败' }
            $script:T7FCacheResults.Clear(); $script:T7FCacheCalls.Clear()
            $code = Invoke-BcCacheOpsMain -Action 'Invalidate' -VolumeId 7 -JobId 't7fail'
            Assert-True ($code -eq 1 -and $script:T7FCacheResults.Count -eq 1) 'driver failure must exit 1 and still write result'
            $fail = $script:T7FCacheResults[0].Result
            Assert-True ($fail.ok -eq $false -and $fail.action -eq 'Invalidate' -and $fail.volumeId -eq 7 -and $fail.rebootRequired -eq $false -and [string]$fail.message -like '*清空缓存失败*模拟清空失败*' -and [string]$fail.logPath -eq 'C:\fake\t7fail.log') ('driver failure result: ' + (($fail | Out-String).Trim()))
        } finally {
            Remove-Variable -Name T7FCacheCalls,T7FCacheResults -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T7 follow-up: UI cache operation helpers gate on ready L2, confirmations and async cache-ops jobs' {
        $uiText = [IO.File]::ReadAllText((Join-Path $lib 'ui-app.ps1'), [Text.Encoding]::UTF8)
        Assert-True ($uiText -notmatch '将在下一步接入' -and $uiText -notmatch '当前未清空任何缓存数据' -and $uiText -notmatch '当前未重置任何统计数据') 'ui-app.ps1 must not leave cache action placeholders'
        Assert-True ($uiText.Contains('cache-ops.ps1') -and $uiText -notmatch 'Invoke-BcInvalidate\b' -and $uiText -notmatch 'Invoke-BcResetStats\b') 'ui-app.ps1 must launch cache-ops.ps1 instead of calling driver synchronously'
        Assert-True ($null -ne (Get-Command -Name 'Get-BcUiCacheOpsTarget' -CommandType Function -ErrorAction SilentlyContinue)) 'missing Get-BcUiCacheOpsTarget'
        Assert-True ((Get-BcUiJobTitle -Kind 'clear_cache') -like '*清空缓存*' -and (Get-BcUiJobTitle -Kind 'reset_stats') -like '*重置*统计*') 'cache job titles missing'

        $readyL2 = [pscustomobject]@{ VolumeId = 7; Ready = [uint32]1; TotalBytes = [int64]34359738368; UsedBytes = [int64]0; TotalBlocks = [int64]262144; BlockSize = 4096 }
        $makeSnap = {
            param($l2, $readyObj)
            return [pscustomobject]@{
                Key = 'running'; State = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDataBytes = [int64]34359738368 }
                L2 = $l2; Ready = $readyObj; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true; ResizeJournalInterrupted = $false
            }
        }
        $snapOk = & $makeSnap $readyL2 $null
        $target = Get-BcUiCacheOpsTarget -Snapshot $snapOk
        Assert-True ($target.Available -eq $true -and $target.VolumeId -eq 7 -and $target.TargetDrive -eq 'F') ('ready L2 target: ' + (($target | Out-String).Trim()))
        Assert-True ((Get-BcUiCacheOpsTarget -Snapshot (& $makeSnap $null $null)).Available -eq $false) 'missing L2/Ready must be unavailable'
        Assert-True ((Get-BcUiCacheOpsTarget -Snapshot (& $makeSnap $readyL2 $null | ForEach-Object { $_.L2 = [pscustomobject]@{ VolumeId = 7; Ready = [uint32]0 }; $_ })).Available -eq $false) 'L2 Ready=0 must be unavailable'
        Assert-True ((Get-BcUiCacheOpsTarget -Snapshot (& $makeSnap ([pscustomobject]@{ VolumeId = -1; Ready = [uint32]1 }) $null)).Available -eq $false) 'negative volume id must be unavailable'
        Assert-True ((Get-BcUiCacheOpsTarget -Snapshot (& $makeSnap ([pscustomobject]@{ VolumeId = 32; Ready = [uint32]1 }) $null)).Available -eq $false) 'out-of-range volume id must be unavailable'
        Assert-True ((Get-BcUiCacheOpsTarget -Snapshot (& $makeSnap ([pscustomobject]@{ Ready = [uint32]1 }) $null)).Available -eq $false) 'missing volume id must be unavailable'
        Assert-True ((Get-BcUiCacheOpsTarget -Snapshot (& $makeSnap $null $readyL2)).Available -eq $true) 'Ready fallback must be accepted when L2 is null'
        Assert-True ($null -ne (Get-Command -Name 'Test-BcUiCacheOpsExplicitlyNotReady' -CommandType Function -ErrorAction SilentlyContinue)) 'missing Test-BcUiCacheOpsExplicitlyNotReady'
        Assert-True ((Test-BcUiCacheOpsExplicitlyNotReady -Snapshot (& $makeSnap $null $null)) -eq $false) 'missing L2/Ready is unknown readiness, not explicit not-ready'
        Assert-True ((Test-BcUiCacheOpsExplicitlyNotReady -Snapshot $snapOk) -eq $false) 'ready L2 is not explicit not-ready'
        $readyNoVol = [pscustomobject]@{ Ready = $true; TotalBlocks = [int64]1048576; TotalBytes = [int64]4294967296; UsedBytes = [int64]1073741824 }
        Assert-True ((Test-BcUiCacheOpsExplicitlyNotReady -Snapshot (& $makeSnap $readyNoVol $readyNoVol)) -eq $false) 'legacy ready object without VolumeId must keep buttons enabled for compatibility'
        $unreadyL2 = [pscustomobject]@{ VolumeId = 7; Ready = [uint32]0 }
        Assert-True ((Test-BcUiCacheOpsExplicitlyNotReady -Snapshot (& $makeSnap $unreadyL2 $null)) -eq $true) 'explicit Ready=0 must disable buttons'
        Assert-True ((Test-BcUiCacheOpsExplicitlyNotReady -Snapshot (& $makeSnap $null ([pscustomobject]@{ Ready = $false }))) -eq $true) 'explicit Ready fallback false must disable buttons'
        Assert-True ((Test-BcUiCacheOpsExplicitlyNotReady -Snapshot $null) -eq $false) 'null snapshot must not be flagged as explicit not-ready'

        Assert-True ((Test-BcUiActionAllowed -Action 'ClearCache' -Status 'running' -Snapshot $snapOk) -eq $true) 'ready snapshot allows ClearCache while running'
        Assert-True ((Test-BcUiActionAllowed -Action 'ResetStats' -Status 'running' -Snapshot $snapOk) -eq $true) 'ready snapshot allows ResetStats while running'
        $snapNoL2 = & $makeSnap $null $null
        Assert-True ((Test-BcUiActionAllowed -Action 'ClearCache' -Status 'running' -Snapshot $snapNoL2) -eq $false) 'unready snapshot rejects ClearCache'
        Assert-True ((Test-BcUiActionAllowed -Action 'ResetStats' -Status 'running' -Snapshot $snapNoL2) -eq $false) 'unready snapshot rejects ResetStats'
        Assert-True ((Test-BcUiActionAllowed -Action 'ClearCache' -Status 'running') -eq $true -and (Test-BcUiActionAllowed -Action 'ResetStats' -Status 'running') -eq $true) 'legacy calls without snapshot keep status-matrix behavior'
        Assert-True ((Test-BcUiActionAllowed -Action 'ClearCache' -Status 'stopped' -Snapshot $snapOk) -eq $false) 'stopped status still rejects ClearCache'

        $savedState = $script:UiState; $savedActive = $script:ActiveJob; $savedWindow = $script:UiWindow; $savedCompletion = $script:BcUiLastCompletion
        $savedMsgBox = (Get-Command Show-BcMessageBox -CommandType Function).ScriptBlock
        $savedStartJob = (Get-Command Start-BcUiJob -CommandType Function).ScriptBlock
        $script:T7FBoxes = New-Object System.Collections.ArrayList
        $script:T7FJobs = New-Object System.Collections.ArrayList
        $script:T7FAnswers = New-Object System.Collections.Queue
        try {
            Set-Item -Path Function:\Show-BcMessageBox -Value {
                param([string]$Message, [string]$Title = '机械盘加速', [string]$Buttons = 'OK', [string]$Icon = 'Information')
                [void]$script:T7FBoxes.Add([pscustomobject]@{ Message = $Message; Title = $Title; Buttons = $Buttons; Icon = $Icon })
                if ($Buttons -eq 'YesNo' -and $script:T7FAnswers.Count -gt 0) { return [System.Windows.MessageBoxResult]$script:T7FAnswers.Dequeue() }
                if ($Buttons -eq 'YesNo') { return [System.Windows.MessageBoxResult]::Yes }
                return [System.Windows.MessageBoxResult]::OK
            }
            Set-Item -Path Function:\Start-BcUiJob -Value {
                param([string]$Kind, [string]$ScriptName, $Arguments = @())
                $o = [pscustomobject]@{ Kind = [string]$Kind; ScriptName = [string]$ScriptName; Arguments = @($Arguments) }
                [void]$script:T7FJobs.Add($o)
                return $o
            }
            $script:UiWindow = $null; $script:ActiveJob = $null; $script:BcUiLastCompletion = $null
            $script:UiState = New-BcUiAppState
            $script:UiState.LastSnapshot = $snapOk
            Reset-BcCapacityEditState

            $script:T7FAnswers.Enqueue([System.Windows.MessageBoxResult]::No)
            Invoke-BcUiAction -Action 'ClearCache'
            Assert-True ($script:T7FBoxes.Count -eq 1 -and $script:T7FJobs.Count -eq 0 -and $null -eq $script:BcUiLastCompletion) 'cancelled ClearCache must show one dialog and start no job'
            $box = $script:T7FBoxes[0]
            Assert-True ($box.Title -eq '清空缓存' -and $box.Buttons -eq 'YesNo' -and $box.Icon -eq 'Question' -and $box.Message -like '*只清空缓存内容与索引*不影响 F: 数据*命中率*下降*逐步回升*无需重启*') ('ClearCache confirmation: ' + [string]$box.Message)

            $script:T7FAnswers.Enqueue([System.Windows.MessageBoxResult]::Yes)
            Invoke-BcUiAction -Action 'ClearCache'
            Assert-True ($script:T7FJobs.Count -eq 1 -and $script:T7FBoxes.Count -eq 2) 'confirmed ClearCache must start one job'
            $job = $script:T7FJobs[0]
            Assert-True ($job.Kind -eq 'clear_cache' -and $job.ScriptName -eq 'cache-ops.ps1' -and @($job.Arguments).Count -eq 4 -and $job.Arguments[0] -eq '-Action' -and $job.Arguments[1] -eq 'Invalidate' -and $job.Arguments[2] -eq '-VolumeId' -and $job.Arguments[3] -eq '7') ('ClearCache job arguments: ' + (($job | Out-String).Trim()))

            $script:T7FAnswers.Enqueue([System.Windows.MessageBoxResult]::No)
            Invoke-BcUiAction -Action 'ResetStats'
            Assert-True ($script:T7FBoxes.Count -eq 3 -and $script:T7FJobs.Count -eq 1) 'cancelled ResetStats must start no job'
            $statsBox = $script:T7FBoxes[2]
            Assert-True ($statsBox.Title -eq '重置统计' -and $statsBox.Buttons -eq 'YesNo' -and $statsBox.Icon -eq 'Question' -and $statsBox.Message -like '*重置*统计*不会清空缓存内容*不影响 F: 数据*曲线*重新开始*') ('ResetStats confirmation: ' + [string]$statsBox.Message)

            $script:T7FAnswers.Enqueue([System.Windows.MessageBoxResult]::Yes)
            Invoke-BcUiAction -Action 'ResetStats'
            Assert-True ($script:T7FJobs.Count -eq 2 -and $script:T7FBoxes.Count -eq 4) 'confirmed ResetStats must start one job'
            $job2 = $script:T7FJobs[1]
            Assert-True ($job2.Kind -eq 'reset_stats' -and $job2.ScriptName -eq 'cache-ops.ps1' -and @($job2.Arguments).Count -eq 4 -and $job2.Arguments[0] -eq '-Action' -and $job2.Arguments[1] -eq 'ResetStats' -and $job2.Arguments[2] -eq '-VolumeId' -and $job2.Arguments[3] -eq '7') ('ResetStats job arguments: ' + (($job2 | Out-String).Trim()))

            $unreadyL2 = [pscustomobject]@{ VolumeId = 7; Ready = [uint32]0 }
            $script:UiState.LastSnapshot = & $makeSnap $unreadyL2 $null
            Invoke-BcUiAction -Action 'ClearCache'
            Assert-True ($script:T7FBoxes.Count -eq 5 -and $script:T7FJobs.Count -eq 2) 'unready ClearCache must not start a job'
            $warn = $script:T7FBoxes[4]
            Assert-True ($warn.Icon -eq 'Warning' -and $warn.Title -eq '机械盘加速' -and $warn.Message -like '*未就绪*' -and $warn.Message -like '*无法清空缓存*') ('unready ClearCache warning: ' + [string]$warn.Message)
            Invoke-BcUiAction -Action 'ResetStats'
            Assert-True ($script:T7FBoxes.Count -eq 6 -and $script:T7FJobs.Count -eq 2) 'unready ResetStats must not start a job'
            $warn2 = $script:T7FBoxes[5]
            Assert-True ($warn2.Icon -eq 'Warning' -and $warn2.Message -like '*未就绪*' -and $warn2.Message -like '*无法重置性能统计*') ('unready ResetStats warning: ' + [string]$warn2.Message)
        } finally {
            Set-Item -Path Function:\Show-BcMessageBox -Value $savedMsgBox
            Set-Item -Path Function:\Start-BcUiJob -Value $savedStartJob
            $script:UiState = $savedState; $script:ActiveJob = $savedActive; $script:UiWindow = $savedWindow; $script:BcUiLastCompletion = $savedCompletion
            Reset-BcCapacityEditState
            Remove-Variable -Name T7FBoxes,T7FJobs,T7FAnswers -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Check 'T7 follow-up: Complete-BcUiJob reports cache clear/reset stats results and resets chart state only on success' {
        $savedState = $script:UiState; $savedActive = $script:ActiveJob; $savedWindow = $script:UiWindow; $savedCompletion = $script:BcUiLastCompletion
        try {
            $script:UiWindow = $null
            $runState = [pscustomobject]@{ status = 'running'; targetDriveLetter = 'F'; cacheDriveLetter = 'G'; cacheDiskNumber = 1; cacheDataBytes = [int64]34359738368; cacheFilePath = 'G:\blockcache.bin' }
            $snap = [pscustomobject]@{ Key = 'running'; State = $runState; Title = '加速运行中'; L2 = $null; Ready = $null; DriverVersion = [uint32]0x00030200; DriverSupportsV3 = $true; ResizeJournalInterrupted = $false; TotalRamBytes = [int64]0; FreeRamBytes = [int64]0; UsedRamBytes = [int64]0 }

            $script:UiState = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState.LastSnapshot = $snap
            $script:UiState.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
            $script:BcUiLastCompletion = $null
            $jobClear = [pscustomobject]@{ Id = 't7clearok'; Kind = 'clear_cache'; Operation = 'clear_cache'; LogPath = 'C:\fake\t7clearok.log'; AsyncTask = $null }
            $script:ActiveJob = $jobClear
            Complete-BcUiJob -Job $jobClear -Result ([pscustomobject]@{ ok = $true; type = 'cache-ops'; action = 'Invalidate'; volumeId = 7; rebootRequired = $false; message = '缓存内容已清空'; logPath = $jobClear.LogPath }) -NoMessageBox
            $doneClear = $script:BcUiLastCompletion
            Assert-True ($null -ne $doneClear -and $doneClear.Ok -eq $true -and $doneClear.Kind -eq 'clear_cache' -and $doneClear.RebootRequired -eq $false -and $doneClear.Recover -eq $false) ('clear completion fields: ' + (($doneClear | Out-String).Trim()))
            Assert-True ([string]$doneClear.Message -like '*清空*重新预热*命中率*下降*逐步回升*F: 数据不受影响*' -and [string]$doneClear.Message -notlike '*失败*') ('clear completion message: ' + [string]$doneClear.Message)
            Assert-True ([string]$doneClear.LogPath -eq 'C:\fake\t7clearok.log' -and [string]$doneClear.JobId -eq 't7clearok' -and $null -eq $script:ActiveJob) 'clear completion must keep log path/job id and clear ActiveJob'

            $script:BcUiLastCompletion = $null
            $script:UiState = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState.LastSnapshot = $snap
            $script:UiState.LastProcessedSample = [pscustomobject]@{ Time = ([datetime]::Now.AddSeconds(-1)) }
            $script:UiState.LastChartSampleTime = [datetime]::Now.AddSeconds(-2)
            [void]$script:UiState.HitPoints.Add(50.0); [void]$script:UiState.HitPoints.Add(51.0)
            [void]$script:UiState.ReadPoints.Add(10.0); [void]$script:UiState.ReadPoints.Add(11.0)
            [void]$script:UiState.WritePoints.Add(5.0); [void]$script:UiState.WritePoints.Add(6.0)
            $freshSample = [pscustomobject]@{ Time = [datetime]::Now; Ready = $true; ReadHitCount = [int64]150; ReadCount = [int64]200; ReadHitRate = 0.75 }
            $script:UiState.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false; LatestSample = $freshSample }) }
            $jobStats = [pscustomobject]@{ Id = 't7statsok'; Kind = 'reset_stats'; Operation = 'reset_stats'; LogPath = 'C:\fake\t7statsok.log'; AsyncTask = $null }
            $script:ActiveJob = $jobStats
            Complete-BcUiJob -Job $jobStats -Result ([pscustomobject]@{ ok = $true; type = 'cache-ops'; action = 'ResetStats'; volumeId = 7; rebootRequired = $false; message = '统计已重置'; logPath = $jobStats.LogPath }) -NoMessageBox
            $doneStats = $script:BcUiLastCompletion
            Assert-True ($null -ne $doneStats -and $doneStats.Ok -eq $true -and $doneStats.Kind -eq 'reset_stats' -and $doneStats.RebootRequired -eq $false) ('reset stats completion fields: ' + (($doneStats | Out-String).Trim()))
            Assert-True ([string]$doneStats.Message -like '*性能统计已重置*曲线*重新开始采样*' -and [string]$doneStats.Message -notlike '*失败*') ('reset stats completion message: ' + [string]$doneStats.Message)
            Assert-True ([string]$doneStats.LogPath -eq 'C:\fake\t7statsok.log' -and $null -eq $script:ActiveJob) 'reset stats completion must keep log path and clear ActiveJob'
            Assert-True ($script:UiState.HitPoints.Count -eq 0 -and $script:UiState.ReadPoints.Count -eq 0 -and $script:UiState.WritePoints.Count -eq 0 -and $null -eq $script:UiState.LastProcessedSample -and $null -eq $script:UiState.LastDerived -and $null -eq $script:UiState.LastChartSampleTime) ('reset stats success must clear chart points and baseline: hit=' + $script:UiState.HitPoints.Count + ' sample=' + ($null -ne $script:UiState.LastProcessedSample))

            $script:BcUiLastCompletion = $null
            $script:UiState = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState.LastSnapshot = $snap
            $script:UiState.LastProcessedSample = [pscustomobject]@{ Time = ([datetime]::Now.AddSeconds(-1)) }
            [void]$script:UiState.HitPoints.Add(40.0); [void]$script:UiState.ReadPoints.Add(8.0); [void]$script:UiState.WritePoints.Add(4.0)
            $script:UiState.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
            $jobFail = [pscustomobject]@{ Id = 't7clearfail'; Kind = 'clear_cache'; Operation = 'clear_cache'; LogPath = 'C:\fake\t7clearfail.log'; AsyncTask = $null }
            $script:ActiveJob = $jobFail
            Complete-BcUiJob -Job $jobFail -Result ([pscustomobject]@{ ok = $false; type = 'cache-ops'; action = 'Invalidate'; volumeId = 7; rebootRequired = $false; message = '模拟清空失败'; logPath = $jobFail.LogPath }) -NoMessageBox
            $doneFail = $script:BcUiLastCompletion
            Assert-True ($null -ne $doneFail -and $doneFail.Ok -eq $false -and $doneFail.Kind -eq 'clear_cache' -and $doneFail.RebootRequired -eq $false -and $null -eq $script:ActiveJob) 'failed clear must stay failed and clear ActiveJob'
            Assert-True ([string]$doneFail.Message -like '*清空缓存失败*模拟清空失败*' -and [string]$doneFail.Message -like '*日志：C:\fake\t7clearfail.log*') ('failed clear message must include error and log path: ' + [string]$doneFail.Message)
            Assert-True ($script:UiState.HitPoints.Count -eq 1 -and $script:UiState.ReadPoints.Count -eq 1 -and $script:UiState.WritePoints.Count -eq 1) ('failed clear must preserve chart points: hit=' + $script:UiState.HitPoints.Count)

            $script:BcUiLastCompletion = $null
            $script:UiState = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState.LastSnapshot = $snap
            $script:UiState.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
            [void]$script:UiState.HitPoints.Add(40.0)
            $jobStatsFail = [pscustomobject]@{ Id = 't7statsfail'; Kind = 'reset_stats'; Operation = 'reset_stats'; LogPath = 'C:\fake\t7statsfail.log'; AsyncTask = $null }
            $script:ActiveJob = $jobStatsFail
            Complete-BcUiJob -Job $jobStatsFail -Result ([pscustomobject]@{ ok = $false; type = 'cache-ops'; action = 'ResetStats'; volumeId = 7; rebootRequired = $false; message = '模拟统计重置失败'; logPath = $jobStatsFail.LogPath }) -NoMessageBox
            $doneStatsFail = $script:BcUiLastCompletion
            Assert-True ($null -ne $doneStatsFail -and $doneStatsFail.Ok -eq $false -and $doneStatsFail.Kind -eq 'reset_stats' -and [string]$doneStatsFail.Message -like '*重置统计失败*模拟统计重置失败*日志：C:\fake\t7statsfail.log*') ('failed reset stats message: ' + [string]$doneStatsFail.Message)
            # R2 M-2: cache-ops.ps1 already prefixes its failure message; the UI must not add the prefix a second time.
            Assert-True (([regex]::Matches([string]$doneFail.Message, '清空缓存失败')).Count -eq 1) ('clear failure prefix must appear exactly once (raw without prefix): ' + [string]$doneFail.Message)
            Assert-True (([regex]::Matches([string]$doneFail.Message, '日志：')).Count -eq 1) ('clear failure log suffix must appear exactly once: ' + [string]$doneFail.Message)
            Assert-True (([regex]::Matches([string]$doneStatsFail.Message, '重置统计失败')).Count -eq 1) ('reset stats failure prefix must appear exactly once (raw without prefix): ' + [string]$doneStatsFail.Message)
            Assert-True (([regex]::Matches([string]$doneStatsFail.Message, '日志：')).Count -eq 1) ('reset stats failure log suffix must appear exactly once: ' + [string]$doneStatsFail.Message)

            $script:BcUiLastCompletion = $null
            $script:UiState = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState.LastSnapshot = $snap
            $script:UiState.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
            $jobFailPrefixed = [pscustomobject]@{ Id = 't7clearfailprefixed'; Kind = 'clear_cache'; Operation = 'clear_cache'; LogPath = 'C:\fake\t7clearfailprefixed.log'; AsyncTask = $null }
            $script:ActiveJob = $jobFailPrefixed
            Complete-BcUiJob -Job $jobFailPrefixed -Result ([pscustomobject]@{ ok = $false; type = 'cache-ops'; action = 'Invalidate'; volumeId = 7; rebootRequired = $false; message = '清空缓存失败：模拟已带前缀的清空失败'; logPath = $jobFailPrefixed.LogPath }) -NoMessageBox
            $doneFailPrefixed = $script:BcUiLastCompletion
            Assert-True ($null -ne $doneFailPrefixed -and $doneFailPrefixed.Ok -eq $false -and $doneFailPrefixed.Kind -eq 'clear_cache') 'prefixed clear failure must stay failed'
            Assert-True (([regex]::Matches([string]$doneFailPrefixed.Message, '清空缓存失败')).Count -eq 1) ('prefixed clear failure must not duplicate prefix (M-2): ' + [string]$doneFailPrefixed.Message)
            Assert-True ([string]$doneFailPrefixed.Message -like '*模拟已带前缀的清空失败*' -and [string]$doneFailPrefixed.Message -like '*日志：C:\fake\t7clearfailprefixed.log*' -and ([regex]::Matches([string]$doneFailPrefixed.Message, '日志：')).Count -eq 1) ('prefixed clear failure must keep raw message and one log suffix: ' + [string]$doneFailPrefixed.Message)

            $script:BcUiLastCompletion = $null
            $script:UiState = New-BcUiAppState -ChartWindowSeconds 120 -SampleIntervalMs 1000
            $script:UiState.LastSnapshot = $snap
            $script:UiState.Monitor = [pscustomobject]@{ Sync = [hashtable]::Synchronized(@{ RefreshRequested = $false }) }
            $jobStatsFailPrefixed = [pscustomobject]@{ Id = 't7statsfailprefixed'; Kind = 'reset_stats'; Operation = 'reset_stats'; LogPath = 'C:\fake\t7statsfailprefixed.log'; AsyncTask = $null }
            $script:ActiveJob = $jobStatsFailPrefixed
            Complete-BcUiJob -Job $jobStatsFailPrefixed -Result ([pscustomobject]@{ ok = $false; type = 'cache-ops'; action = 'ResetStats'; volumeId = 7; rebootRequired = $false; message = '重置统计失败：模拟已带前缀的统计失败'; logPath = $jobStatsFailPrefixed.LogPath }) -NoMessageBox
            $doneStatsFailPrefixed = $script:BcUiLastCompletion
            Assert-True ($null -ne $doneStatsFailPrefixed -and $doneStatsFailPrefixed.Ok -eq $false -and $doneStatsFailPrefixed.Kind -eq 'reset_stats') 'prefixed reset failure must stay failed'
            Assert-True (([regex]::Matches([string]$doneStatsFailPrefixed.Message, '重置统计失败')).Count -eq 1) ('prefixed reset failure must not duplicate prefix (M-2): ' + [string]$doneStatsFailPrefixed.Message)
            Assert-True ([string]$doneStatsFailPrefixed.Message -like '*模拟已带前缀的统计失败*' -and [string]$doneStatsFailPrefixed.Message -like '*日志：C:\fake\t7statsfailprefixed.log*' -and ([regex]::Matches([string]$doneStatsFailPrefixed.Message, '日志：')).Count -eq 1) ('prefixed reset failure must keep raw message and one log suffix: ' + [string]$doneStatsFailPrefixed.Message)
        } finally {
            $script:UiState = $savedState; $script:ActiveJob = $savedActive; $script:UiWindow = $savedWindow; $script:BcUiLastCompletion = $savedCompletion
            Reset-BcCapacityEditState
        }
    }

    Check 'T7 follow-up: packaging manifest includes cache-ops.ps1 and docs describe real cache operations' {
        $pkgText = [IO.File]::ReadAllText((Join-Path $root 'tools\package.ps1'), [Text.Encoding]::UTF8)
        Assert-True (([regex]::Matches($pkgText, [regex]::Escape('app\cache-ops.ps1'))).Count -ge 2) 'package.ps1 must include app\cache-ops.ps1 in both source-required and packaged verification lists'
        Assert-True ($pkgText -match '脚本不是 LF-only') 'package.ps1 must assert LF-only line endings for packaged PowerShell scripts'
        $readmeMain = [IO.File]::ReadAllText((Join-Path $root 'README.md'), [Text.Encoding]::UTF8)
        $readmeApp = [IO.File]::ReadAllText((Join-Path $root 'product\app\README.txt'), [Text.Encoding]::UTF8)
        foreach ($doc in @($readmeMain, $readmeApp)) {
            Assert-True ($doc -match '清空缓存' -and $doc -match '重置统计') 'README docs must document clear-cache and reset-stats operations'
            Assert-True ($doc -notmatch '将在下一步接入' -and $doc -notmatch '当前未清空任何缓存数据' -and $doc -notmatch '当前未重置任何统计数据') 'README docs must not describe cache operations as not-yet-implemented placeholders'
        }
        Assert-True ($readmeMain -match 'cache-ops\.ps1' -or $readmeMain -match '只清空缓存内容') 'README.md should explain what clear-cache actually does'
        Assert-True ($readmeApp -match 'cache-ops\.ps1' -or $readmeApp -match '只清空缓存内容') 'product README should explain what clear-cache actually does'
    }

if ($failed -gt 0) {
    Write-Host ("UNIT FAILED: $failed (task4)")
    exit 1
}
Write-Host 'TASK4 PASSED'
