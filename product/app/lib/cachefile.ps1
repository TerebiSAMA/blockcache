function New-BcL2File {
    param(
        [string]$DriveLetter,
        [int64]$FileBytes
    )
    $letter = ([string]$DriveLetter).Trim().TrimEnd(':')
    if (-not $letter) { throw '缓存文件所在盘符为空' }
    if ($FileBytes -le 0) { throw '缓存文件大小必须大于 0' }
    $winFile = ('{0}:\blockcache.bin' -f $letter)
    if (Test-Path -LiteralPath $winFile) {
        $existing = [int64](Get-Item -LiteralPath $winFile -Force).Length
        if ($existing -eq $FileBytes) {
            return $winFile
        }
        try {
            Remove-Item -LiteralPath $winFile -Force -ErrorAction Stop
        } catch {
            throw ('无法删除旧的缓存文件（可能仍被占用）：' + $_.Exception.Message)
        }
    }
    $fsOut = & fsutil.exe file createnew "$winFile" "$FileBytes" 2>&1
    if ($LASTEXITCODE -ne 0) {
        $detail = (($fsOut | Out-String).Trim())
        throw ('创建缓存文件失败：' + $detail)
    }
    if (-not (Test-Path -LiteralPath $winFile)) {
        throw '创建缓存文件后未找到文件'
    }
    $actual = [int64](Get-Item -LiteralPath $winFile -Force).Length
    if ($actual -ne $FileBytes) {
        throw ('缓存文件长度校验失败：期望 ' + $FileBytes + '，实际 ' + $actual)
    }
    return $winFile
}

function Wait-BcL2Ready {
    param(
        [int]$VolumeId,
        [object]$Layout,
        [int]$TimeoutMs = 10000
    )
    if ($null -eq $Layout) { throw '缺少用于校验缓存的布局' }
    $expectedBlocks = [int64]$Layout.Blocks
    $timeout = [Math]::Max(0, $TimeoutMs)
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $lastError = ''
    while ($true) {
        try {
            $l2 = Get-BcL2State -VolumeId $VolumeId
            if ($null -ne $l2) {
                if (([int]$l2.Ready -eq 1) -and ([int64]$l2.TotalBlocks -eq $expectedBlocks) -and ([int]$l2.BlockSize -eq 4096)) {
                    return $true
                }
            }
        } catch {
            $lastError = $_.Exception.Message
        }
        $remaining = [int64]($timeout - $watch.ElapsedMilliseconds)
        if ($remaining -le 0) {
            if ($lastError -and (Get-Command Write-BcLog -ErrorAction SilentlyContinue)) {
                Write-BcLog ('wait L2 ready timeout volumeId=' + $VolumeId + ' lastError=' + $lastError)
            }
            return $false
        }
        $sleepMs = [int][Math]::Min([int64]200, $remaining)
        if ($sleepMs -lt 1) { $sleepMs = 1 }
        Start-Sleep -Milliseconds $sleepMs
    }
}

function Stop-BcL2ViaChild {
    param(
        [int]$VolumeId,
        [int]$TimeoutMs = 10000
    )
    $hasLog = [bool](Get-Command Write-BcLog -ErrorAction SilentlyContinue)
    if ($VolumeId -lt 0) {
        if ($hasLog) { Write-BcLog 'stop L2 helper rejected invalid volumeId' }
        return $false
    }
    $appDir = Split-Path -Parent $PSScriptRoot
    $stopScript = Join-Path $appDir 'stop.ps1'
    if (-not (Test-Path -LiteralPath $stopScript)) {
        if ($hasLog) { Write-BcLog ('stop L2 helper missing script: ' + $stopScript) }
        return $false
    }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) {
        if ($hasLog) { Write-BcLog ('stop L2 helper missing powershell.exe: ' + $psExe) }
        return $false
    }
    $childJobId = 'close-' + [guid]::NewGuid().ToString('N')
    $childLog = $null
    if (Get-Command Get-BcJobLogPath -ErrorAction SilentlyContinue) {
        $childLog = Get-BcJobLogPath $childJobId
    }
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $stopScript + '" -CloseOnly -VolumeId ' + $VolumeId + ' -JobId ' + $childJobId
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WindowStyle = [System.Diagnostics.ProcessWindowStyle]::Hidden
    $proc = $null
    try {
        if ($hasLog) {
            Write-BcLog ('stop L2 via child volumeId=' + $VolumeId + ' job=' + $childJobId + ' timeoutMs=' + $TimeoutMs + ' log=' + $childLog)
        }
        $proc = [System.Diagnostics.Process]::Start($psi)
        if ($null -eq $proc) {
            if ($hasLog) { Write-BcLog 'stop L2 helper failed to start' }
            return $false
        }
        $waitMs = [Math]::Max(0, $TimeoutMs)
        if (-not $proc.WaitForExit($waitMs)) {
            try {
                if (-not $proc.HasExited) { $proc.Kill() }
            } catch { }
            try { [void]$proc.WaitForExit(1000) } catch { }
            if ($hasLog) {
                Write-BcLog ('CLOSE_L2 helper timeout after ' + $TimeoutMs + 'ms volumeId=' + $VolumeId + ' job=' + $childJobId + ' log=' + $childLog)
            }
            return $false
        }
        $exitCode = $proc.ExitCode
        if ($exitCode -eq 0) {
            if ($hasLog) { Write-BcLog ('CLOSE_L2 helper OK volumeId=' + $VolumeId + ' job=' + $childJobId) }
            return $true
        }
        if ($hasLog) {
            Write-BcLog ('CLOSE_L2 helper failed exit=' + $exitCode + ' volumeId=' + $VolumeId + ' job=' + $childJobId + ' log=' + $childLog)
        }
        return $false
    } catch {
        if ($hasLog) { Write-BcLog ('CLOSE_L2 helper error: ' + $_.Exception.Message) }
        return $false
    } finally {
        if ($null -ne $proc) {
            try { $proc.Dispose() } catch { }
        }
    }
}
