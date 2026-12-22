function RoundUp-Bc([int64]$Value, [int64]$Unit) {
    return ([int64]([Math]::Ceiling([double]$Value / [double]$Unit) * $Unit))
}

function Get-BcMinCacheBytes {
    return [int64]268435456
}

function Get-BcMaxCacheBytes {
    return [int64]1099511627776
}

function Get-BcV3FileBytesForBlocks {
    param([int64]$Blocks)
    $indexBytes = [int64]($Blocks * 8)
    $indexAligned = [int64](RoundUp-Bc $indexBytes 4096)
    return [int64](4096 + $indexAligned + ($Blocks * 4096))
}

function Get-BcLayoutForDataBytes {
    param([int64]$DataBytes)
    $minBlocks = [int64]65536
    $maxBlocks = [int64]268435456
    $blocks = [int64][Math]::Floor([double]$DataBytes / 4096.0)
    if ($blocks -lt $minBlocks) {
        $blocks = $minBlocks
    } elseif ($blocks -gt $maxBlocks) {
        $blocks = $maxBlocks
    }
    $dataBytes = [int64]($blocks * 4096)
    $indexBytes = [int64]($blocks * 8)
    $indexAligned = [int64](RoundUp-Bc $indexBytes 4096)
    $dataOffset = [int64](4096 + $indexAligned)
    $fileBytes = [int64]($dataOffset + $dataBytes)
    return [pscustomobject]@{
        Blocks = [int64]$blocks
        DataBytes = [int64]$dataBytes
        IndexBytes = [int64]$indexBytes
        IndexAligned = [int64]$indexAligned
        DataOffset = [int64]$dataOffset
        FileBytes = [int64]$fileBytes
        CapacityBytes = [int64]$dataBytes
        IndexMemoryBytes = [int64]($blocks * 16)
        PeakMemoryBytes = [int64]($blocks * 24)
    }
}

function Get-BcMaxDataBytesForDisk {
    param(
        [int64]$DiskBytes,
        [int64]$ReserveBytes = 16777216
    )
    $budget = [int64]($DiskBytes - $ReserveBytes)
    $lo = [int64]65536
    $maxBlocks = [int64]268435456
    $hiByDisk = [int64][Math]::Floor([double]$budget / 4096.0)
    if ($hiByDisk -gt $maxBlocks) {
        $hi = $maxBlocks
    } else {
        $hi = $hiByDisk
    }
    if ($hi -lt $lo) { return $null }
    $best = [int64]0
    while ($lo -le $hi) {
        $mid = [int64][Math]::Floor(([double]$lo + [double]$hi) / 2.0)
        if ((Get-BcV3FileBytesForBlocks $mid) -le $budget) {
            $best = $mid
            $lo = $mid + 1
        } else {
            $hi = $mid - 1
        }
    }
    if ($best -lt [int64]65536) { return $null }
    return [int64]($best * 4096)
}

function Get-BcFormattedDiskFreeLowerBound {
    param([int64]$DiskBytes)
    if ($DiskBytes -le 0) { return [int64]0 }
    $gptLoss = [int64](4MB)
    $ntfsLoss = [int64][Math]::Ceiling([double]$DiskBytes * 0.002)
    if ($ntfsLoss -lt [int64](8MB)) { $ntfsLoss = [int64](8MB) }
    $bound = [int64]($DiskBytes - $gptLoss - $ntfsLoss)
    if ($bound -lt 0) { return [int64]0 }
    return [int64]$bound
}

function Get-BcLayoutForBytes {
    param(
        [Alias('Bytes')]
        [int64]$DiskBytes
    )
    $maxData = Get-BcMaxDataBytesForDisk -DiskBytes $DiskBytes
    if ($null -eq $maxData) { return $null }
    return (Get-BcLayoutForDataBytes -DataBytes $maxData)
}

function Estimate-MaxCacheByMemory {
    param([int64]$TotalRamBytes)
    $halfRam = [int64][Math]::Floor([double]$TotalRamBytes * 0.5)
    $keepFourGB = [int64]($TotalRamBytes - [int64](4GB))
    $limit = $halfRam
    if ($keepFourGB -lt $limit) { $limit = $keepFourGB }
    if ($limit -lt [int64]0) { $limit = [int64]0 }
    $maxBlocksByMem = [int64][Math]::Floor([double]$limit / 24.0)
    $maxBlocks = [int64]268435456
    $blocks = $maxBlocksByMem
    if ($blocks -gt $maxBlocks) { $blocks = $maxBlocks }
    if ($blocks -lt [int64]65536) { return [int64]0 }
    return [int64]($blocks * 4096)
}

function Test-BcCapacityRequest {
    param(
        [int64]$DataBytes,
        [int64]$DiskBytes,
        [int64]$TotalRamBytes
    )
    $min = Get-BcMinCacheBytes
    $max = Get-BcMaxCacheBytes
    if (($DataBytes -lt $min) -or ($DataBytes -gt $max)) {
        return @{
            Ok = $false
            Layout = $null
            Error = '容量必须在 0.25 GiB 到 1 TiB 之间'
        }
    }
    $layout = Get-BcLayoutForDataBytes -DataBytes $DataBytes
    $reserve = [int64](16MB)
    if ($layout.FileBytes -gt ($DiskBytes - $reserve)) {
        return @{
            Ok = $false
            Layout = $layout
            Error = '容量超过缓存盘可容纳空间'
        }
    }
    $memoryCap = Estimate-MaxCacheByMemory -TotalRamBytes $TotalRamBytes
    if ($layout.DataBytes -gt $memoryCap) {
        return @{
            Ok = $false
            Layout = $layout
            Error = '容量超过本机内存安全上限'
        }
    }
    return @{
        Ok = $true
        Layout = $layout
        Error = ''
    }
}

function Get-BcDiskInventory {
    $out = New-Object System.Collections.Generic.List[object]
    $disks = @(Get-Disk | Sort-Object Number)
    foreach ($d in $disks) {
        $vols = New-Object System.Collections.Generic.List[object]
        $letters = New-Object System.Collections.Generic.List[string]
        $parts = @()
        try { $parts = @(Get-Partition -DiskNumber $d.Number -ErrorAction Stop) } catch { $parts = @() }
        foreach ($p in $parts) {
            if (-not $p.DriveLetter) { continue }
            $letter = [string]$p.DriveLetter
            $label = ''
            $vsize = [int64]0
            $vfree = [int64]0
            $fs = ''
            $driveType = ''
            try {
                $v = Get-Volume -DriveLetter $letter -ErrorAction Stop
                $label = [string]$v.FileSystemLabel
                if ($v.Size) { $vsize = [int64]$v.Size }
                if ($v.SizeRemaining) { $vfree = [int64]$v.SizeRemaining }
                $fs = [string]$v.FileSystem
                $driveType = [string]$v.DriveType
            } catch { }
            if ($driveType -eq 'CD-ROM') { continue }
            $letters.Add($letter)
            $vols.Add([pscustomobject]@{
                DriveLetter = $letter
                Label = $label
                Size = $vsize
                SizeRemaining = $vfree
                FileSystem = $fs
                DriveType = $driveType
            })
        }
        $out.Add([pscustomobject]@{
            Number = [int]$d.Number
            FriendlyName = [string]$d.FriendlyName
            BusType = [string]$d.BusType
            Size = [int64]$d.Size
            IsSystem = [bool]$d.IsSystem
            IsBoot = [bool]$d.IsBoot
            IsOffline = [bool]$d.IsOffline
            IsReadOnly = [bool]$d.IsReadOnly
            PartitionStyle = [string]$d.PartitionStyle
            DriveLetters = [string[]]$letters.ToArray()
            Volumes = [object[]]$vols.ToArray()
        })
    }
    return [object[]]$out.ToArray()
}

function Get-BcCacheCandidates {
    param($Disks, [int]$TargetDiskNumber = -1)
    $res = New-Object System.Collections.Generic.List[object]
    foreach ($d in @($Disks)) {
        if ($d.IsSystem -or $d.IsBoot) { continue }
        if ($d.Number -eq $TargetDiskNumber) { continue }
        if ($d.BusType -match 'CDROM|ODD') { continue }
        $layout = Get-BcLayoutForBytes -Bytes ([int64]$d.Size)
        if ($null -eq $layout) { continue }
        $tags = @()
        if ($d.IsOffline) { $tags += '离线' }
        if ($d.IsReadOnly) { $tags += '只读' }
        $suffix = ''
        if ($tags.Count -gt 0) { $suffix = ' [' + ($tags -join '，') + ']' }
        $disp = ('磁盘 {0}：{1}，{2}（缓存容量 {3}）{4}' -f $d.Number, $d.FriendlyName, (Format-BcBytes $d.Size), (Format-BcBytes $layout.CapacityBytes), $suffix)
        $res.Add([pscustomobject]@{
            Number = [int]$d.Number
            FriendlyName = [string]$d.FriendlyName
            BusType = [string]$d.BusType
            Size = [int64]$d.Size
            IsOffline = [bool]$d.IsOffline
            IsReadOnly = [bool]$d.IsReadOnly
            Layout = $layout
            Display = $disp
        })
    }
    return [object[]]$res.ToArray()
}

function Get-BcTargetCandidates {
    param($Disks, [int]$CacheDiskNumber = -1)
    $res = New-Object System.Collections.Generic.List[object]
    $sysDrive = $env:SystemDrive
    if ($sysDrive) { $sysDrive = $sysDrive.TrimEnd(':').ToUpperInvariant() } else { $sysDrive = 'C' }
    foreach ($d in @($Disks)) {
        if ($d.IsSystem -or $d.IsBoot) { continue }
        if ($d.Number -eq $CacheDiskNumber) { continue }
        if ($d.BusType -match 'CDROM|ODD') { continue }
        if ($d.IsOffline -or $d.IsReadOnly) { continue }
        foreach ($v in @($d.Volumes)) {
            if (-not $v.DriveLetter) { continue }
            $l = ([string]$v.DriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
            if ($l -eq $sysDrive) { continue }
            if ($v.DriveType -and $v.DriveType -ne 'Fixed') { continue }
            $label = $v.Label
            if (-not $label) { $label = '本地磁盘' }
            $disp = ('{0}: [{1}] {2}，{3}' -f $l, $label, $d.FriendlyName, (Format-BcBytes $v.Size))
            $res.Add([pscustomobject]@{
                DriveLetter = $l
                Label = $label
                Size = [int64]$v.Size
                DiskNumber = [int]$d.Number
                FriendlyName = [string]$d.FriendlyName
                Display = $disp
            })
        }
    }
    return [object[]]$res.ToArray()
}

function Get-BcDrivePhysicalDisk {
    param([string]$DriveLetter)
    $l = ([string]$DriveLetter).Trim().TrimEnd(':').ToUpperInvariant()
    if ($l -notmatch '^[A-Z]$') { return $null }
    try {
        $p = Get-Partition -DriveLetter $l -ErrorAction Stop | Select-Object -First 1
        return [int]$p.DiskNumber
    } catch { return $null }
}
