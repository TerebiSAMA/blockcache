<#
    load-unload.ps1 - M1 验收项：反复 start/stop blockcache，确认每次都能起来、也能干净停掉。

    必须 ELEVATED（sc start/stop 需要管理员）。

    用法：
      powershell -NoProfile -ExecutionPolicy Bypass -File tests\load-unload.ps1
      ... -Cycles 20            # 调试时先跑少量循环
      ... -Cycles 100 -Verbose  # 每轮打印

    通过标准：所有轮次 start 后 STATE=RUNNING、stop 后 STATE=STOPPED，
    且结束后控制设备 \\.\BlockCacheCtrl 仍可打开。
    全过输出 "RESULT: ALL PASS"，否则 "RESULT: N FAILURE(S)" 并 exit 1。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 1000)]
    [int]$Cycles = 100,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 60000)]
    [int]$SettleMs = 300
)

$ErrorActionPreference = 'Stop'
$svc = 'blockcache'

function Get-SvcState {
    $out = (& sc.exe query $svc 2>&1 | Out-String)
    if ($out -match 'STATE\s+:\s+\d+\s+(\w+)') { return $Matches[1] }
    return 'UNKNOWN'
}

function Start-BlockCache {
    $out = (& sc.exe start $svc 2>&1 | Out-String)
    for ($i = 0; $i -lt 50; $i++) {
        $st = Get-SvcState
        if ($st -eq 'RUNNING') { return $true }
        if ($st -eq 'STOPPED' -or $st -eq 'UNKNOWN') { break }
        Start-Sleep -Milliseconds 100
    }
    $script:lastStartOutput = $out.Trim()
    return $false
}

function Stop-BlockCache {
    $out = (& sc.exe stop $svc 2>&1 | Out-String)
    for ($i = 0; $i -lt 100; $i++) {
        $st = Get-SvcState
        if ($st -eq 'STOPPED') { return $true }
        Start-Sleep -Milliseconds 100
    }
    $script:lastStopOutput = $out.Trim()
    return $false
}

# ---- 前置检查 ----
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) { throw 'not elevated: 需要管理员运行 (sc start/stop)' }

$initial = Get-SvcState
Write-Host "=== blockcache load/unload: $Cycles cycle(s) ===" -ForegroundColor Cyan
Write-Host "initial state: $initial"

if ($initial -ne 'STOPPED') {
    Write-Host "service not STOPPED, stopping first..." -ForegroundColor Yellow
    if (-not (Stop-BlockCache)) { throw "cannot stop service (state=$(Get-SvcState))" }
}

# 起不来时直接失败，不进入循环
if (-not (Start-BlockCache)) {
    Write-Host "first start failed: $script:lastStartOutput" -ForegroundColor Red
    Write-Host "RESULT: 1 FAILURE(S)" -ForegroundColor Red
    exit 1
}
if (-not (Stop-BlockCache)) {
    Write-Host "first stop failed: $script:lastStopOutput" -ForegroundColor Red
    Write-Host "RESULT: 1 FAILURE(S)" -ForegroundColor Red
    exit 1
}

# ---- 主循环 ----
$fail = 0
$sw = [Diagnostics.Stopwatch]::StartNew()
for ($i = 1; $i -le $Cycles; $i++) {
    if (-not (Start-BlockCache)) {
        $fail++
        Write-Host ("[{0}/{1}] START FAILED state={2} :: {3}" -f $i, $Cycles, (Get-SvcState), $script:lastStartOutput) -ForegroundColor Red
    }
    elseif ($VerbosePreference -eq 'Continue') {
        Write-Host ("[{0}/{1}] started" -f $i, $Cycles)
    }

    if ($SettleMs -gt 0) { Start-Sleep -Milliseconds $SettleMs }

    if (-not (Stop-BlockCache)) {
        $fail++
        Write-Host ("[{0}/{1}] STOP FAILED state={2} :: {3}" -f $i, $Cycles, (Get-SvcState), $script:lastStopOutput) -ForegroundColor Red
    }
    elseif ($VerbosePreference -eq 'Continue') {
        Write-Host ("[{0}/{1}] stopped" -f $i, $Cycles)
    }

    if (($i % 10) -eq 0 -and $fail -eq 0) {
        Write-Host ("  ... {0}/{1} cycles ok ({2:N1}s)" -f $i, $Cycles, $sw.Elapsed.TotalSeconds)
    }
    if ($fail -ge 5) {
        Write-Host 'too many failures, aborting' -ForegroundColor Red
        break
    }
}
$sw.Stop()

# ---- 收尾：控制设备仍应可用 ----
$ctl = $false
try {
    $h = [System.IO.File]::Open('\\.\BlockCacheCtrl', 'Open', 'ReadWrite', 'ReadWrite')
    $h.Close()
    $ctl = $true
}
catch { $ctl = $false }

Write-Host ""
Write-Host ("cycles={0} failures={1} elapsed={2:N1}s control_device={3}" -f $Cycles, $fail, $sw.Elapsed.TotalSeconds, $ctl)
if ($fail -eq 0 -and $ctl) {
    Write-Host 'RESULT: ALL PASS' -ForegroundColor Green
    exit 0
}
Write-Host "RESULT: $([Math]::Max($fail, 1)) FAILURE(S)" -ForegroundColor Red
exit 1