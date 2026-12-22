#requires -Version 5.1
# ui-state.ps1 — UI 只读状态快照（Task 3）
# 从 ui.ps1 迁移 Convert-BcUtcString / Get-BcScState / Test-BcJobLooksActive / Get-BcUiSnapshot，
# 保留全部旧字段语义，并追加驱动版本、测试签名、内存、磁盘清单、候选盘、容量调整 journal、L2 别名与管理员标记。
# 每个新增 helper 单独 try/catch；任一 helper 失败只记录到 AuxErrors 并回退安全默认值，不向调用方抛出。
# 可由 ui.ps1 / 后台采样 runspace 独立 dot-source；不自带 UI 消息框、不写状态文件（legacy stopped 转换除外）。

function Get-BcUiStateProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
    return $prop.Value
}
function Convert-BcUtcString {
    param([string]$Value)
    if (-not $Value) { return $null }
    try {
        return [datetime]::Parse($Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
    } catch { return $null }
}

function Get-BcScState {
    try {
        $out = (& sc.exe query bcok3 2>&1 | Out-String)
        if ($out -match '(?im)^\s*STATE\s*:\s*\d+\s+(\S+)') { return $Matches[1].Trim() }
    } catch { }
    return 'UNKNOWN'
}

function Test-BcJobLooksActive {
    param([string]$JobId)
    if (-not $JobId) { return $false }
    if (Test-Path -LiteralPath (Get-BcJobResultPath $JobId)) { return $false }
    $log = Get-BcJobLogPath $JobId
    if (-not (Test-Path -LiteralPath $log)) { return $false }
    try {
        $age = ((Get-Date) - (Get-Item -LiteralPath $log).LastWriteTime).TotalSeconds
        return ($age -lt 20)
    } catch { return $false }
}

function Get-BcUiSnapshot {
    # ---------- 新增只读辅助字段：每个 helper 独立容错 ----------
    $auxErrors = New-Object 'System.Collections.Generic.List[string]'

    $driverVersion = [uint32]0
    $versionOk = $false
    try {
        $driverVersion = [uint32](Get-BcCtrlVersion)
        $versionOk = $true
    } catch {
        $auxErrors.Add('DriverVersion: ' + $_.Exception.Message)
    }

    $driverSupportsV3 = $false
    try {
        $driverSupportsV3 = [bool](Test-BcDriverSupportsV3 -Version $driverVersion)
    } catch {
        $driverSupportsV3 = $false
        $auxErrors.Add('DriverSupportsV3: ' + $_.Exception.Message)
    }

    $testSigning = $false
    try {
        $testSigning = [bool](Test-BcTestSigningActive)
    } catch {
        $testSigning = $false
        $auxErrors.Add('TestSigning: ' + $_.Exception.Message)
    }

    $totalRamBytes = [int64]0
    $freeRamBytes = [int64]0
    $usedRamBytes = [int64]0
    try {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($null -ne $os) {
            $totalKb = [int64]$os.TotalVisibleMemorySize
            $freeKb = [int64]$os.FreePhysicalMemory
            if ($totalKb -gt 0) { $totalRamBytes = [int64]($totalKb * 1024) }
            if ($freeKb -gt 0) { $freeRamBytes = [int64]($freeKb * 1024) }
            $usedRamBytes = [int64]($totalRamBytes - $freeRamBytes)
            if ($usedRamBytes -lt 0) { $usedRamBytes = [int64]0 }
        } else {
            $auxErrors.Add('Memory: 空结果')
        }
    } catch {
        $totalRamBytes = [int64]0
        $freeRamBytes = [int64]0
        $usedRamBytes = [int64]0
        $auxErrors.Add('Memory: ' + $_.Exception.Message)
    }

    $disks = @()
    try {
        $disks = @((Get-BcDiskInventory) | Where-Object { $null -ne $_ })
    } catch {
        $disks = @()
        $auxErrors.Add('Disks: ' + $_.Exception.Message)
    }

    $cacheCandidates = @()
    try {
        $cacheCandidates = @((Get-BcCacheCandidates -Disks $disks) | Where-Object { $null -ne $_ })
    } catch {
        $cacheCandidates = @()
        $auxErrors.Add('CacheCandidates: ' + $_.Exception.Message)
    }

    $targetCandidates = @()
    try {
        $targetCandidates = @((Get-BcTargetCandidates -Disks $disks) | Where-Object { $null -ne $_ })
    } catch {
        $targetCandidates = @()
        $auxErrors.Add('TargetCandidates: ' + $_.Exception.Message)
    }

    $resizeJournalInterrupted = $false
    try {
        $resizeJournalInterrupted = [bool](Test-BcResizeJournalInterrupted)
    } catch {
        $resizeJournalInterrupted = $false
        $auxErrors.Add('ResizeJournalInterrupted: ' + $_.Exception.Message)
    }

    $resizeJournal = $null
    try {
        $resizeJournal = Read-BcResizeJournal
    } catch {
        $resizeJournal = $null
        $auxErrors.Add('ResizeJournal: ' + $_.Exception.Message)
    }

    $admin = $false
    try {
        $admin = [bool](Test-BcAdministrator)
    } catch {
        $admin = $false
        $auxErrors.Add('Admin: ' + $_.Exception.Message)
    }

    $ready = $null
    if ($versionOk) {
        try {
            $ready = Find-BcReadyL2Volume
        } catch {
            $ready = $null
            $auxErrors.Add('L2: ' + $_.Exception.Message)
        }
    }

    # ---------- 以下为 ui.ps1 原有快照逻辑（旧字段语义保持不变） ----------
    $state = Get-BcState
    $hasState = ($null -ne $state -and $state.PSObject.Properties['status'])
    $hasService = Test-BcServiceExists
    $hasFilter = Test-BcFilterRegistered
    $params = Get-BcParameters
    $bootNow = $null
    $uptime = 0
    try { $bootNow = Get-BcCurrentBootTimeUtc; $uptime = (Get-Date).ToUniversalTime() - $bootNow; $uptime = $uptime.TotalSeconds } catch { $uptime = 0 }
    $serviceState = Get-BcScState

    $targetLetter = ''
    $cacheLetter = ''
    $capacity = [int64]0
    if ($hasState) {
        $targetLetter = [string](Get-BcUiStateProp $state 'targetDriveLetter' '')
        $cacheLetter = [string](Get-BcUiStateProp $state 'cacheDriveLetter' '')
        try { $capacity = [int64](Get-BcUiStateProp $state 'cacheDataBytes' ([int64]0)) } catch { $capacity = 0 }
    }
    $paramTarget = [string](Get-BcUiStateProp $params 'TargetVolume' '')
    $paramL2 = [string](Get-BcUiStateProp $params 'AutoL2Path' '')
    if (-not $targetLetter -and $paramTarget) {
        if ($paramTarget -match '([A-Za-z]):') { $targetLetter = $Matches[1].ToUpperInvariant() }
    }
    if (-not $cacheLetter -and $paramL2) {
        if ($paramL2 -match '([A-Za-z]):\\') { $cacheLetter = $Matches[1].ToUpperInvariant() }
    }
    if ($ready -and $ready.TotalBytes -gt 0) { $capacity = [int64]$ready.TotalBytes }

    $detail = '目标盘：' + $(if ($targetLetter) { $targetLetter + ':' } else { '—' })
    $detail += '    缓存盘：' + $(if ($cacheLetter) { $cacheLetter + ':' } else { '—' })
    if ($capacity -gt 0) { $detail += '    缓存容量：' + (Format-BcBytes $capacity) }

    $statsText = ''
    if ($ready) {
        try {
            $st = Get-BcVolumeStats -VolumeId ([int]$ready.VolumeId)
            $reads = [double]$st.ReadCount
            $hits = [double]$st.ReadHitCount
            $pct = if ($reads -gt 0) { 100.0 * $hits / $reads } else { 0.0 }
            $statsText = ('读取命中：{0:N0} / {1:N0}（{2:N1}%）；读取总量：{3}；L2 读取：{4:N0}' -f $hits, $reads, $pct, (Format-BcBytes ([double]$st.ReadBytes)), [double]$st.L2ReadCount)
        } catch { $statsText = '' }
    }

    $snap = [ordered]@{
        Key = 'unconfigured'; Title = '未配置'; Detail = $detail; Stats = $statsText
        Message = ''; IsError = $false; State = $state; Ready = $ready; BusyTitle = ''; BusyLog = ''
        DriverVersion = $driverVersion; DriverSupportsV3 = $driverSupportsV3; TestSigning = $testSigning
        TotalRamBytes = $totalRamBytes; FreeRamBytes = $freeRamBytes; UsedRamBytes = $usedRamBytes
        Disks = $disks; CacheCandidates = $cacheCandidates; TargetCandidates = $targetCandidates
        ResizeJournalInterrupted = $resizeJournalInterrupted; ResizeJournal = $resizeJournal
        L2 = $ready; Admin = $admin; AuxErrors = [string[]]$auxErrors.ToArray()
    }

    if (-not $hasState -and -not $hasService -and -not $hasFilter) {
        $snap.Key = 'unconfigured'
        $snap.Title = '未配置'
        $snap.Message = '选择一块空盘做缓存，为数据盘提供只读加速。'
        return [pscustomobject]$snap
    }
    if (-not $hasState) {
        $snap.Key = 'residual'
        $snap.Title = '检测到残留驱动'
        $snap.Message = '检测到 bcok3 服务或卷过滤器，但缺少有效的配置状态。请点击“清理并卸载”删除残留后重新安装。'
        $snap.IsError = $true
        return [pscustomobject]$snap
    }

    $status = [string]$state.status
    $stateJobId = [string](Get-BcUiStateProp $state 'jobId' '')
    $stateLastError = [string](Get-BcUiStateProp $state 'lastError' '')
    $bootAtInstall = Convert-BcUtcString ([string](Get-BcUiStateProp $state 'bootTimeAtInstall' ''))
    $sameBootAsPending = ($bootAtInstall -and $bootNow -and ([Math]::Abs(($bootNow - $bootAtInstall).TotalSeconds) -le 120))
    $failStatus = 0
    try {
        $rawFailStatus = Get-BcUiStateProp $params 'AutoAttachFailStatus' $null
        if ($null -ne $rawFailStatus) { $failStatus = [uint32]$rawFailStatus }
    } catch { $failStatus = 0 }
    $autoFailText = ''
    if ($failStatus -ne 0) {
        $autoFailText = ('开机自动挂载失败状态：0x{0:X8}，尝试次数：{1}。' -f $failStatus, [string](Get-BcUiStateProp $params 'AutoAttachAttempts' ''))
    }

    if ($status -eq 'installing') {
        if (Test-BcJobLooksActive $stateJobId) {
            $snap.Key = 'installing'; $snap.Title = '安装中'
            $snap.Message = '后台安装任务仍在运行，请勿关闭窗口或断电。'
            $snap.BusyTitle = '正在安装并配置缓存…'
            $snap.BusyLog = (Get-BcLogTail -JobId $stateJobId -Lines 2)
            return [pscustomobject]$snap
        }
        $snap.Key = 'partial_failed'; $snap.Title = '部分安装失败'
        $snap.Message = '上次安装任务没有正常完成。' + $(if ($stateLastError) { ' 错误：' + $stateLastError } else { '' })
        $snap.IsError = $true
        return [pscustomobject]$snap
    }
    if ($status -eq 'failed') {
        $snap.Key = 'partial_failed'; $snap.Title = '部分安装失败'
        $snap.Message = '安装未完成。' + $(if ($stateLastError) { ' 错误：' + $stateLastError } else { '' }) + ' 可重试安装或清理并卸载。'
        $snap.IsError = $true
        return [pscustomobject]$snap
    }
    if ($status -eq 'uninstalling') {
        if (Test-BcJobLooksActive $stateJobId) {
            $snap.Key = 'installing'; $snap.Title = '正在卸载'
            $snap.Message = '后台卸载任务仍在运行。'
            $snap.BusyTitle = '正在卸载…'
            $snap.BusyLog = (Get-BcLogTail -JobId $stateJobId -Lines 2)
            return [pscustomobject]$snap
        }
        $snap.Key = 'partial_failed'; $snap.Title = '卸载未完成'
        $snap.Message = '上次卸载没有正常结束，请点击“清理并卸载”重试。'
        $snap.IsError = $true
        return [pscustomobject]$snap
    }
    if ($status -eq 'pending_reboot' -and $sameBootAsPending) {
        $snap.Key = 'pending_reboot'; $snap.Title = '配置完成，等待重启'
        $snap.Message = '重启后会自动启用缓存，无需再次打开本工具。'
        return [pscustomobject]$snap
    }
    if ($status -eq 'stopped_pending_reboot') {
        $updated = Convert-BcUtcString ([string](Get-BcUiStateProp $state 'updatedAt' ''))
        $rebooted = ($updated -and $bootNow -and ($bootNow -gt $updated))
        if (-not $rebooted) {
            $snap.Key = 'stopped_pending_reboot'; $snap.Title = '已停止（等待重启）'
            $snap.Message = '已写入禁用配置。请重启电脑完全停止缓存；重启前请勿删除缓存文件。'
            return [pscustomobject]$snap
        }
        if ($ready) {
            $snap.Key = 'running'; $snap.Title = '加速运行中'
            $snap.Message = '关闭窗口不会停止缓存；内核驱动会在下次开机自动恢复。'
            return [pscustomobject]$snap
        }
        try {
            if ($hasService -or $hasFilter) {
                $state.status = 'stopped'
                Set-BcState $state
                $snap.Key = 'stopped'; $snap.Title = '已停止'
                $snap.Message = '加速已停止。可以恢复上次配置，或重新配置缓存盘。'
                return [pscustomobject]$snap
            }
        } catch { Write-BcLog ("update stopped state failed: " + $_.Exception.Message) }
        $snap.Key = 'residual'; $snap.Title = '检测到残留配置'
        $snap.Message = '状态文件存在但驱动服务与过滤器都不存在，请清理并卸载。'
        $snap.IsError = $true
        return [pscustomobject]$snap
    }
    if ($status -eq 'pending_reboot' -or $status -eq 'running') {
        if ($ready) {
            if ($status -ne 'running') {
                try { $state.status = 'running'; Set-BcState $state } catch { }
            }
            $snap.Key = 'running'; $snap.Title = '加速运行中'
            $snap.Message = '关闭窗口不会停止缓存；内核驱动会在下次开机自动恢复。'
            return [pscustomobject]$snap
        }
        if ($failStatus -ne 0) {
            $snap.Key = 'abnormal'; $snap.Title = '异常'
            $snap.Message = $autoFailText + '服务状态：' + $serviceState + '。可点击“重试启动缓存”，或卸载驱动。'
            $snap.IsError = $true
            return [pscustomobject]$snap
        }
        if ($status -eq 'pending_reboot' -and -not $sameBootAsPending -and $uptime -lt 130) {
            $snap.Key = 'initializing'; $snap.Title = '正在初始化缓存'
            $snap.Message = '开机自动挂载缓存中，通常约需 30–60 秒；请稍候。'
            $snap.BusyTitle = '正在初始化缓存…'
            $snap.BusyLog = '驱动正在开机自动附加目标盘并打开缓存文件，无需登录或打开本界面。'
            return [pscustomobject]$snap
        }
        if ($status -eq 'running' -and $uptime -lt 130) {
            $snap.Key = 'initializing'; $snap.Title = '正在初始化缓存'
            $snap.Message = '开机自动挂载缓存中，通常约需 30–60 秒；请稍候。'
            $snap.BusyTitle = '正在初始化缓存…'
            $snap.BusyLog = '驱动正在开机自动附加目标盘并打开缓存文件，无需登录或打开本界面。'
            return [pscustomobject]$snap
        }
        $snap.Key = 'abnormal'; $snap.Title = '异常'
        $snap.Message = '服务与驱动状态：' + $serviceState + '；未检测到就绪的缓存卷。可点击“重试启动缓存”，或卸载驱动。'
        $snap.IsError = $true
        return [pscustomobject]$snap
    }
    if ($status -eq 'stopped') {
        if ($ready) {
            $snap.Key = 'running'; $snap.Title = '加速运行中'
            $snap.Message = '检测到缓存卷已经就绪。'
            return [pscustomobject]$snap
        }
        if (-not $hasService -and -not $hasFilter) {
            $snap.Key = 'residual'; $snap.Title = '检测到残留配置'
            $snap.Message = '状态文件存在但驱动服务与过滤器都不存在，请清理并卸载。'
            $snap.IsError = $true
            return [pscustomobject]$snap
        }
        $snap.Key = 'stopped'; $snap.Title = '已停止'
        $snap.Message = '加速已停止。可以恢复上次配置，或重新配置缓存盘。'
        return [pscustomobject]$snap
    }

    $snap.Key = 'residual'; $snap.Title = '配置状态异常'
    $snap.Message = '无法识别配置状态：' + $status + '。请清理并卸载后重新安装。'
    $snap.IsError = $true
    return [pscustomobject]$snap
}

# 兼容嵌套作用域 dot-source：公开函数同时发布到 script 作用域。
# ui.ps1 / 采样 worker 在脚本作用域 dot-source 时行为不变；在被 & 调用的子作用域里 dot-source 后，
# 其他同级 Check/调用方仍可解析到这些公开函数（不污染 global 作用域）。
foreach ($__bcUiStatePublic in @('Get-BcUiStateProp', 'Convert-BcUtcString', 'Get-BcScState', 'Test-BcJobLooksActive', 'Get-BcUiSnapshot')) {
    $__bcUiStateCmd = Get-Command -Name $__bcUiStatePublic -CommandType Function -ErrorAction SilentlyContinue
    if ($null -ne $__bcUiStateCmd) {
        Set-Item -Path ('function:script:' + $__bcUiStatePublic) -Value $__bcUiStateCmd.ScriptBlock
    }
}
Remove-Variable -Name __bcUiStatePublic, __bcUiStateCmd -ErrorAction SilentlyContinue
