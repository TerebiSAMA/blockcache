#requires -Version 5.1
param(
    [string]$Drive = 'H:',
    [string]$Fio = 'C:\bc\bench\fio.exe',
    [string]$L2File = 'C:\bc\bench-l2.bin',
    [string]$L2Obj = '\??\C:\bc\bench-l2.bin',
    [int]$RuntimeSec = 20,
    [int]$RampSec = 3,
    [int]$SizeMB = 64
)

$ErrorActionPreference = 'Stop'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$runDir = "C:\bc\bench\results-$stamp"
New-Item -ItemType Directory -Force -Path $runDir | Out-Null
$script:Summary = New-Object System.Collections.Generic.List[string]
function S([string]$t) { $script:Summary.Add($t); Write-Host $t }

function Get-BCStatsLine([int]$vid) {
    $parts = @()
    foreach ($c in (Get-BCStats -VolumeId $vid)) { $parts += ("{0}={1}" -f $c.Counter, $c.Value) }
    return ($parts -join ' ')
}

function Invoke-FioJob {
    param([string]$Name, [string[]]$ExtraArgs)
    $json = Join-Path $runDir "$Name.json"
    $txt  = Join-Path $runDir "$Name.txt"
    $fioArgs = @(
        "--name=$Name",
        "--filename=$DataFileName",
        "--direct=1", "--ioengine=windowsaio", "--thread=1", "--group_reporting=1",
        "--output-format=json", "--output=$json"
    ) + $ExtraArgs
    & $Fio @fioArgs *> $txt
    $exit = $LASTEXITCODE
    if ($exit -ne 0) { throw "fio $Name failed exit=$exit (see $txt)" }
    if (-not (Test-Path $json)) { throw "fio $Name produced no json (see $txt)" }
    $j = Get-Content -LiteralPath $json -Raw | ConvertFrom-Json
    $r = $j.jobs[0].read
    $iops = [double]$r.iops
    $bw = [double]$r.bw
    $lat = [double]$r.clat_ns.mean / 1000000.0
    $ios = [int64]$r.total_ios
    $line = ("FIO name={0} IOPS={1:n1} BW_KiB_s={2:n1} clat_avg_ms={3:n3} total_ios={4}" -f $Name, $iops, $bw, $lat, $ios)
    S $line
    return $j
}

try {
    S ("=== bench-fio start stamp={0} drive={1} runtime={2}s ramp={3}s size={4}MB ===" -f $stamp, $Drive, $RuntimeSec, $RampSec, $SizeMB)
    $svc = (& sc.exe query bcok3 | Out-String)
    S ("SVC " + (($svc -split "`r?`n" | Where-Object { $_ -match 'STATE|SERVICE_NAME' }) -join ' | '))
    S ("FIO version: " + (& $Fio --version))
    . C:\bc\cachectl.ps1
    $DataFileName = 'fio-bench.bin'
    $DataFile = Join-Path $Drive $DataFileName
    Set-Location ($Drive + '\')
    $needSize = [int64]$SizeMB * 1MB
    if ((Test-Path -LiteralPath $DataFile) -and ((Get-Item -LiteralPath $DataFile).Length -ne $needSize)) {
        Remove-Item -LiteralPath $DataFile -Force
    }
    if (-not (Test-Path -LiteralPath $L2File)) {
        & fsutil.exe file createnew $L2File 1073741824 | Out-Null
        S ("created L2 file $L2File")
    }
    $volPath = '\??\' + $Drive
    $vid = Attach-BCVolume -Path $volPath
    S ("attached {0} -> VolumeId={1}" -f $volPath, $vid)

    # Create / prefill the 64 MB test file once, unbuffered sequential write.
    if (-not (Test-Path -LiteralPath $DataFile)) {
        $prefill = @(
            "--name=prefill", "--filename=$DataFileName", "--rw=write", "--bs=1M", "--iodepth=1",
            "--numjobs=1", "--direct=1", "--ioengine=windowsaio", "--thread=1", "--group_reporting=1",
            "--size=${SizeMB}M", "--end_fsync=1", "--output-format=json",
            "--output=$(Join-Path $runDir 'prefill.json')"
        )
        & $Fio @prefill *> (Join-Path $runDir 'prefill.txt')
        if ($LASTEXITCODE -ne 0) { throw "fio prefill failed exit=$LASTEXITCODE" }
        S ("prefilled {0} size={1}" -f $DataFile, (Get-Item -LiteralPath $DataFile).Length)
    } else {
        S ("reuse data file {0} size={1}" -f $DataFile, (Get-Item -LiteralPath $DataFile).Length)
    }

    $randArgs = @(
        "--rw=randread", "--bs=4k", "--iodepth=32", "--numjobs=1",
        "--time_based=1", "--ramp_time=$RampSec", "--runtime=$RuntimeSec",
        "--size=${SizeMB}M", "--randrepeat=1"
    )

    # ---- Baseline: caching disabled ----
    S ("--- baseline (cache disabled) ---")
    Disable-BC -VolumeId $vid | Out-Null
    Reset-BCStats -VolumeId $vid | Out-Null
    [void](Invoke-FioJob -Name 'baseline1' -ExtraArgs $randArgs)
    [void](Invoke-FioJob -Name 'baseline2' -ExtraArgs $randArgs)
    $statsBase = Get-BCStatsLine $vid
    S ("STATS_BASELINE " + $statsBase)

    # ---- Cache enabled: enable target, open L2, warm with sequential 4K reads ----
    # OPEN_L2 locates the target via BcFindTargetVolume() (first volume with
    # CacheEnabled=TRUE), so Enable-BC must come before Open-BCL2 here.
    S ("--- cache enabled: open L2 + warmup ---")
    Enable-BC -VolumeId $vid | Out-Null
    try { Close-BCL2 -VolumeId $vid | Out-Null } catch {}
    Open-BCL2 -Path $L2Obj -VolumeId $vid | Out-Null
    $info0 = Get-BCL2Info -VolumeId $vid
    S ("L2INFO_INITIAL TotalBytes={0} UsedBytes={1} TotalBlocks={2} BlockSize={3} Ready={4}" -f $info0.TotalBytes,$info0.UsedBytes,$info0.TotalBlocks,$info0.BlockSize,$info0.Ready)
    Reset-BCStats -VolumeId $vid | Out-Null
    $warmArgs = @(
        "--rw=read", "--bs=4k", "--iodepth=32", "--numjobs=1",
        "--size=${SizeMB}M", "--randrepeat=1"
    )
    [void](Invoke-FioJob -Name 'warm' -ExtraArgs $warmArgs)
    Start-Sleep -Seconds 5
    S ("STATS_AFTER_WARM " + (Get-BCStatsLine $vid))
    $info1 = Get-BCL2Info -VolumeId $vid
    S ("L2INFO_AFTER_WARM UsedBytes={0} Ready={1}" -f $info1.UsedBytes,$info1.Ready)

    # ---- Cached runs (stats reset before each to get per-run hit ratio) ----
    foreach ($n in @('cached1','cached2')) {
        Reset-BCStats -VolumeId $vid | Out-Null
        [void](Invoke-FioJob -Name $n -ExtraArgs $randArgs)
        S ("STATS_{0} {1}" -f $n.ToUpper(), (Get-BCStatsLine $vid))
    }
    $info2 = Get-BCL2Info -VolumeId $vid
    S ("L2INFO_FINAL UsedBytes={0} Ready={1}" -f $info2.UsedBytes,$info2.Ready)
    S ("SERVICE_FINAL " + ((& sc.exe query bcok3 | Out-String) -replace "`r?`n", ' '))
    S '=== bench-fio done ==='
    [System.IO.File]::WriteAllLines((Join-Path $runDir 'summary.txt'), $script:Summary, (New-Object System.Text.UTF8Encoding($false)))
} catch {
    S ("ERROR: " + $_.Exception.Message)
    S $_.ScriptStackTrace
    [System.IO.File]::WriteAllLines((Join-Path $runDir 'summary.txt'), $script:Summary, (New-Object System.Text.UTF8Encoding($false)))
    exit 1
}
Write-Host ("RESULT_DIR=" + $runDir)
