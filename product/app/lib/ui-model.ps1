# BlockCache UI pure-function model.
# This library is dot-sourced by the WPF UI and by unit tests.  Functions here
# do not touch the driver, disks, registry, or UI controls.  Only the settings
# persistence helpers read/write %ProgramData%\BlockCache\ui-settings.json.

function Get-BcUiProp {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object -or $null -eq $Name) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $Default
    }
    try {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -ne $prop) { return $prop.Value }
    } catch { }
    return $Default
}

function ConvertTo-BcUiInt64 {
    param($Value, [ref]$Result)
    $Result.Value = [int64]0
    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string]) { return $false }
    try {
        if ($Value -is [double] -or $Value -is [single]) {
            $d = [double]$Value
            if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $false }
            if ($d -ne [math]::Truncate($d)) { return $false }
            if ($d -lt -9.007199254740992E15 -or $d -gt 9.007199254740992E15) { return $false }
            $Result.Value = [int64]$d
            return $true
        }
        if ($Value -is [decimal]) {
            $m = [decimal]$Value
            if ($m -ne [decimal]::Truncate($m)) { return $false }
            $Result.Value = [int64]$m
            return $true
        }
        if ($Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int32] -or $Value -is [uint32] -or $Value -is [int64]) {
            $Result.Value = [int64]$Value
            return $true
        }
        if ($Value -is [uint64]) {
            $u = [uint64]$Value
            if ($u -gt [uint64][int64]::MaxValue) { return $false }
            $Result.Value = [int64]$u
            return $true
        }
    } catch { return $false }
    return $false
}

function ConvertTo-BcUiDouble {
    param($Value, [ref]$Result)
    $Result.Value = [double]0
    if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string]) { return $false }
    try {
        if ($Value -is [double] -or $Value -is [single] -or $Value -is [decimal] -or $Value -is [byte] -or $Value -is [sbyte] -or $Value -is [int16] -or $Value -is [uint16] -or $Value -is [int32] -or $Value -is [uint32] -or $Value -is [int64] -or $Value -is [uint64]) {
            $d = [double]$Value
            if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $false }
            $Result.Value = $d
            return $true
        }
    } catch { return $false }
    return $false
}

function ConvertTo-BcUiInt64OrDefault {
    param($Value, [int64]$Default = 0)
    $n = [int64]0
    if (ConvertTo-BcUiInt64 -Value $Value -Result ([ref]$n)) { return $n }
    return $Default
}

function ConvertTo-BcUiDoubleOrDefault {
    param($Value, [double]$Default = 0)
    $d = [double]0
    if (ConvertTo-BcUiDouble -Value $Value -Result ([ref]$d)) { return $d }
    return $Default
}

# ---------------------------------------------------------------------------
# GiB text conversion (always invariant culture; up to two decimal places).
# ---------------------------------------------------------------------------

function ConvertTo-BcGiBText {
    param([int64]$Bytes)
    $gib = [double]$Bytes / 1073741824.0
    return [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', $gib)
}

function ConvertFrom-BcGiBText {
    param([AllowNull()][AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { return $null }
    $t = $Text.Trim()
    if ($t.Length -eq 0) { return $null }
    if ($t -notmatch '^[0-9]+(\.[0-9]{1,2})?$') { return $null }
    $d = [double]0
    if (-not [double]::TryParse($t, [System.Globalization.NumberStyles]::AllowDecimalPoint, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $null }
    if ([double]::IsNaN($d) -or [double]::IsInfinity($d)) { return $null }
    return $d
}

# ---------------------------------------------------------------------------
# Capacity dialog edit state.
# ---------------------------------------------------------------------------

function Get-BcCapacityEditState {
    param(
        [AllowNull()][AllowEmptyString()][string]$Text,
        [int64]$MaxDataBytes,
        [int64]$CurrentBytes,
        [bool]$Enabled = $true
    )
    $minBytes = [int64]268435456
    $oneTiB = [int64]1099511627776
    # Normalize the caller-provided maximum to the supported editable range so
    # the displayed range, validation, and IsMax can never disagree.
    $effectiveMaxBytes = [int64]$MaxDataBytes
    if ($effectiveMaxBytes -lt $minBytes) { $effectiveMaxBytes = $minBytes }
    elseif ($effectiveMaxBytes -gt $oneTiB) { $effectiveMaxBytes = $oneTiB }
    $maxGiBText = ConvertTo-BcGiBText -Bytes $effectiveMaxBytes
    $rangeText = '可用范围 0.25 – 最大 ' + $maxGiBText + ' GiB'
    $state = [ordered]@{
        Valid = $false
        Error = ''
        DataBytes = [int64]0
        Layout = $null
        Dirty = $false
        MaxGiBText = $maxGiBText
        ActualGiBText = ''
        RangeText = $rangeText
        DetailText = ''
        IsMax = $false
    }

    $gib = ConvertFrom-BcGiBText -Text $Text
    if ($null -eq $gib) {
        $state.Error = '容量格式无效：请输入不小于 0.25 的数字，最多两位小数（单位 GiB）。'
        return [pscustomobject]$state
    }

    # Reject absurdly large finite doubles before converting to Int64; otherwise
    # a numeric string such as thirty 9s would overflow the cast and throw.
    if ($gib -gt 1024.0) {
        $overMaxNote = ''
        if (($gib * 1073741824.0) -gt [double]$effectiveMaxBytes) { $overMaxNote = '，且超过当前可用上限 ' + $maxGiBText + ' GiB' }
        $state.Error = '容量过大：最大支持 1 TiB（1024 GiB）' + $overMaxNote + '，请减小容量。'
        return [pscustomobject]$state
    }
    $dataBytes = [int64][math]::Floor($gib * 1073741824.0)
    if ($dataBytes -lt $minBytes) {
        $state.Error = '容量过小：最小可用容量为 0.25 GiB，请增大容量。'
        return [pscustomobject]$state
    }
    if ($dataBytes -gt $oneTiB) {
        $state.Error = '容量过大：最大支持 1 TiB（1024 GiB），请减小容量。'
        return [pscustomobject]$state
    }

    $maxGiB = ConvertFrom-BcGiBText -Text $maxGiBText
    $maxTextBytes = [int64]0
    # The text is rounded to two decimals.  Only values inside the editable
    # 0..1TiB range can ever equal an accepted input; larger maxima would also
    # overflow the Int64 cast and are outside the supported capacity anyway.
    if ($null -ne $maxGiB -and $maxGiB -ge 0 -and $maxGiB -le 1024.0) {
        $maxTextBytes = [int64][math]::Floor($maxGiB * 1073741824.0)
    }
    $isMaxText = ($dataBytes -eq $maxTextBytes)
    if ($dataBytes -gt $effectiveMaxBytes) {
        # If the two-decimal display of the maximum rounds up above the real
        # maximum, clicking the displayed maximum must still be accepted and
        # clamped to the real maximum so later scripts never see too many bytes.
        if ($isMaxText -and $maxTextBytes -gt $effectiveMaxBytes) {
            $dataBytes = [int64]$effectiveMaxBytes
        } else {
            $state.Error = '容量超过最大可用容量 ' + $maxGiBText + ' GiB，请减小容量或选择更大的缓存盘。'
            return [pscustomobject]$state
        }
    }

    $layout = Get-BcLayoutForDataBytes -DataBytes $dataBytes
    $actualGiBText = ConvertTo-BcGiBText -Bytes $layout.DataBytes
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $indexGiBText = [string]::Format($inv, '{0:F2}', ([double]$layout.IndexMemoryBytes / 1073741824.0))
    $peakGiBText = [string]::Format($inv, '{0:F2}', ([double]$layout.PeakMemoryBytes / 1073741824.0))
    $blocksText = ([int64]$layout.Blocks).ToString($inv)
    $state.DataBytes = [int64]$dataBytes
    $state.Layout = $layout
    $state.Dirty = [bool]($layout.DataBytes -ne $CurrentBytes)
    $state.ActualGiBText = $actualGiBText
    $state.DetailText = '实际容量 ' + $actualGiBText + ' GiB · 块数 ' + $blocksText + ' · 索引常驻约 ' + $indexGiBText + ' GiB（峰值约 ' + $peakGiBText + ' GiB）'
    $state.IsMax = [bool]($isMaxText -or ($dataBytes -ge $effectiveMaxBytes))
    $state.Valid = [bool]($Enabled -and $true)
    $state.Error = ''
    return [pscustomobject]$state
}

# ---------------------------------------------------------------------------
# Status badge / summary metadata and the status x action matrix.
# ---------------------------------------------------------------------------

function Get-BcStatusMeta {
    param([AllowNull()][AllowEmptyString()][string]$Status)
    $key = ''
    if ($null -ne $Status) { $key = $Status.Trim().ToLowerInvariant() }
    $meta = @{
        Title = '异常'
        Tone = 'danger'
        Message = '缓存未就绪或服务异常。可点击“重试启动缓存”，或清理并卸载后重新安装。'
        IsRebootPending = $false
        IsBusy = $false
        IsResidual = $false
    }
    switch ($key) {
        'unconfigured' {
            $meta.Title = '未配置'
            $meta.Tone = 'neutral'
            $meta.Message = '尚未创建缓存任务。请点击“新建任务”，选择目标卷和缓存盘。'
        }
        'residual' {
            $meta.Title = '检测到残留驱动'
            $meta.Tone = 'danger'
            $meta.Message = '检测到 bcok3 驱动或卷过滤器的残留，但缺少有效的缓存状态。请点击“清理并卸载”清除残留后重新安装。'
            $meta.IsResidual = $true
        }
        'installing' {
            $meta.Title = '安装中'
            $meta.Tone = 'accent'
            $meta.Message = '后台安装任务正在运行，请勿关闭窗口或断电。'
            $meta.IsBusy = $true
        }
        'failed' {
            $meta.Title = '部分安装失败'
            $meta.Tone = 'danger'
            $meta.Message = '安装未完成。可重试安装，或清理并卸载后重新开始。'
        }
        'pending_reboot' {
            $meta.Title = '等待重启'
            $meta.Tone = 'warning'
            $meta.Message = '配置已完成，重启电脑后生效。请立即重启或稍后重启；重启前请勿使用加速。'
            $meta.IsRebootPending = $true
        }
        'initializing' {
            $meta.Title = '初始化中'
            $meta.Tone = 'accent'
            $meta.Message = '正在初始化缓存，通常约需 30–60 秒，请稍候。'
            $meta.IsBusy = $true
        }
        'running' {
            $meta.Title = '加速运行中'
            $meta.Tone = 'success'
            $meta.Message = '缓存加速已生效。关闭窗口不会停止缓存，内核驱动会在下次开机自动恢复。'
        }
        'stopped_pending_reboot' {
            $meta.Title = '已停止，待重启'
            $meta.Tone = 'warning'
            $meta.Message = '禁用配置已写入。请重启电脑以完全停止缓存；重启前请勿删除缓存文件。'
            $meta.IsRebootPending = $true
        }
        'stopped' {
            $meta.Title = '已停止'
            $meta.Tone = 'neutral'
            $meta.Message = '加速已停止。可以恢复上次配置、修改容量或重新配置缓存盘。'
        }
        'abnormal' {
            # Keep the pre-filled abnormal metadata.
        }
    }
    return [pscustomobject]$meta
}

function Get-BcAllowedActions {
    param([AllowNull()][AllowEmptyString()][string]$Status)
    $key = ''
    if ($null -ne $Status) { $key = $Status.Trim().ToLowerInvariant() }
    $actions = @{
        New = $false
        EditCapacity = $false
        Delete = $false
        Cleanup = $false
        StartResume = $false
        Stop = $false
        ClearCache = $false
        ResetStats = $false
        Reconfigure = $false
        RebootNow = $false
        RebootLater = $false
        RetryInstall = $false
        RetryStart = $false
        Refresh = $true
        Logs = $true
        Options = $true
    }
    switch ($key) {
        'unconfigured' { $actions.New = $true }
        'residual' { $actions.Cleanup = $true }
        'installing' { }
        'failed' { $actions.Cleanup = $true; $actions.RetryInstall = $true }
        'pending_reboot' { $actions.Delete = $true; $actions.RebootNow = $true; $actions.RebootLater = $true }
        'initializing' { }
        'running' {
            $actions.EditCapacity = $true
            $actions.Delete = $true
            $actions.Stop = $true
            $actions.ClearCache = $true
            $actions.ResetStats = $true
        }
        'stopped_pending_reboot' { $actions.Delete = $true; $actions.RebootNow = $true; $actions.RebootLater = $true }
        'stopped' {
            $actions.EditCapacity = $true
            $actions.Delete = $true
            $actions.StartResume = $true
            $actions.Reconfigure = $true
        }
        'abnormal' { $actions.Delete = $true; $actions.RetryStart = $true }
        default { $actions.Delete = $true; $actions.RetryStart = $true }
    }
    return $actions
}

function Get-BcActionDisabledReason {
    param([AllowNull()][AllowEmptyString()][string]$Status, [AllowNull()][AllowEmptyString()][string]$Action)
    $key = ''
    if ($null -ne $Status) { $key = $Status.Trim().ToLowerInvariant() }
    $actionName = ''
    if ($null -ne $Action) { $actionName = $Action.Trim() }
    $actions = Get-BcAllowedActions -Status $key
    $canonical = $null
    foreach ($candidate in @($actions.Keys)) {
        if ([string]::Equals([string]$candidate, $actionName, [System.StringComparison]::OrdinalIgnoreCase)) {
            $canonical = [string]$candidate
            break
        }
    }
    if ($null -eq $canonical) { return ('未知操作：' + $actionName) }
    if ([bool]$actions[$canonical]) { return '' }

    $title = '当前状态'
    try { $title = (Get-BcStatusMeta -Status $key).Title } catch { }

    switch ($canonical) {
        'New' {
            switch ($key) {
                'residual' { return '检测到残留驱动，请先清理并卸载，再新建缓存任务。' }
                'installing' { return '安装任务正在进行，请等待任务结束后再新建缓存任务。' }
                'initializing' { return '缓存正在初始化，请稍候再新建缓存任务。' }
                'failed' { return '上次安装尚未完成，请先重试安装或清理并卸载，再新建缓存任务。' }
                'pending_reboot' { return '当前任务正在等待重启生效，请先完成重启或删除现有任务后再新建。' }
                'stopped_pending_reboot' { return '当前任务正在等待重启完成停止，请先完成重启或删除现有任务后再新建。' }
                'abnormal' { return '当前任务状态异常，请先重试启动缓存或删除现有任务后再新建。' }
            }
            return '当前版本仅支持一个缓存任务；请先删除现有任务后再新建。'
        }
        'EditCapacity' {
            switch ($key) {
                'unconfigured' { return '尚未创建缓存任务，请先新建缓存任务。' }
                'residual' { return '检测到残留驱动，请先清理并卸载后再修改缓存容量。' }
                'installing' { return '安装任务正在进行，暂不能修改缓存容量。' }
                'initializing' { return '缓存正在初始化，请稍候再修改缓存容量。' }
                'failed' { return '上次安装尚未完成，请先重试安装或清理并卸载。' }
                'pending_reboot' { return '任务正在等待重启生效；请先完成重启后再修改缓存容量。' }
                'stopped_pending_reboot' { return '停止操作正在等待重启完成；请先完成重启后再修改缓存容量。' }
                'abnormal' { return '缓存未就绪或状态异常，请先重试启动缓存。' }
            }
            return '当前状态（' + $title + '）下不能修改缓存容量。'
        }
        'Delete' {
            switch ($key) {
                'unconfigured' { return '尚未创建缓存任务，没有可删除的任务。' }
                'residual' { return '检测到残留驱动，请使用“清理并卸载”。' }
                'installing' { return '安装任务正在进行，请等待任务结束后再处理。' }
                'initializing' { return '缓存正在初始化，请稍候再处理任务。' }
                'failed' { return '上次安装未完成，请先重试安装或使用“清理并卸载”。' }
            }
            return '当前状态（' + $title + '）下不能删除任务。'
        }
        'Cleanup' {
            switch ($key) {
                'unconfigured' { return '没有检测到残留驱动，无需清理。' }
                'running' { return '缓存任务正在运行，请先停止并重启，或使用“删除任务”卸载。' }
                'stopped' { return '没有检测到残留驱动；如需卸载请使用“删除任务”。' }
                'pending_reboot' { return '当前任务正在等待重启生效；如需卸载请使用“删除任务”。' }
                'stopped_pending_reboot' { return '停止操作正在等待重启完成；如需卸载请稍候使用“删除任务”。' }
                'abnormal' { return '仅在检测到残留驱动或安装失败时才能清理并卸载。' }
            }
            return '当前状态（' + $title + '）下不能清理。'
        }
        'StartResume' {
            switch ($key) {
                'unconfigured' { return '尚未创建缓存任务，请先新建缓存任务。' }
                'residual' { return '检测到残留驱动，请先清理并卸载。' }
                'installing' { return '安装任务正在进行，暂不能启动加速。' }
                'initializing' { return '缓存正在初始化，无需重复启动。' }
                'failed' { return '安装尚未完成，请先重试安装或清理并卸载。' }
                'pending_reboot' { return '任务正在等待重启生效，暂不能启动加速。' }
                'stopped_pending_reboot' { return '停止操作正在等待重启完成，暂不能启动加速。' }
                'running' { return '缓存加速已在运行，无需重复启动。' }
                'abnormal' { return '缓存启动异常，请使用“重试启动缓存”。' }
            }
            return '当前状态（' + $title + '）下不能启动加速。'
        }
        'Stop' {
            switch ($key) {
                'unconfigured' { return '尚未创建缓存任务，没有正在运行的加速。' }
                'residual' { return '检测到残留驱动，没有正在运行的缓存任务。' }
                'installing' { return '安装任务正在进行，暂不能停止加速。' }
                'initializing' { return '缓存正在初始化，暂不能停止加速。' }
                'failed' { return '安装尚未完成，没有正在运行的缓存加速。' }
                'pending_reboot' { return '缓存尚未启动，无需停止。' }
                'stopped' { return '缓存加速已停止，无需重复停止。' }
                'stopped_pending_reboot' { return '停止操作已完成，请重启电脑使其完全生效。' }
                'abnormal' { return '缓存未运行或未就绪，无需停止。' }
            }
            return '当前状态（' + $title + '）下不能停止加速。'
        }
        'ClearCache' { return '仅在缓存加速运行时可以清空缓存。' }
        'ResetStats' { return '仅在缓存加速运行时可以重置统计。' }
        'Reconfigure' {
            switch ($key) {
                'unconfigured' { return '尚未创建缓存任务，请先新建缓存任务。' }
                'residual' { return '检测到残留驱动，请先清理并卸载。' }
                'installing' { return '安装任务正在进行，暂不能重新配置任务。' }
                'initializing' { return '缓存正在初始化，请稍候再重新配置任务。' }
                'failed' { return '上次安装尚未完成，请先重试安装或清理并卸载。' }
                'pending_reboot' { return '任务正在等待重启生效，暂不能重新配置。' }
                'stopped_pending_reboot' { return '停止操作正在等待重启完成，请先完成重启再重新配置任务。' }
                'running' { return '缓存加速正在运行；请先停止加速并重启，之后才能重新配置任务。' }
                'abnormal' { return '当前状态异常，请先重试启动缓存或清理并卸载。' }
            }
            return '当前状态（' + $title + '）下不能重新配置任务。'
        }
        'RebootNow' { return '当前没有等待重启生效的操作，无需重启。' }
        'RebootLater' { return '当前没有等待重启生效的操作，无需重启。' }
        'RetryInstall' { return '仅在部分安装失败时可以重试安装。' }
        'RetryStart' { return '仅在缓存启动异常时可以重试启动。' }
    }
    return '当前状态（' + $title + '）下不能执行此操作。'
}

# ---------------------------------------------------------------------------
# Telemetry sample derivation.  Rates are in MiB/s, percentages in 0..100.
# ---------------------------------------------------------------------------

function Get-BcSampleDerived {
    param($Prev, $Cur, [double]$ElapsedSeconds = 0)
    $gap = $false
    $prevReady = $false
    $curReady = $false
    if ($null -ne $Prev) { $prevReady = [bool](Get-BcUiProp -Object $Prev -Name 'Ready' -Default $false) }
    if ($null -ne $Cur) { $curReady = [bool](Get-BcUiProp -Object $Cur -Name 'Ready' -Default $false) }
    if ($null -eq $Prev -or -not $prevReady -or $null -eq $Cur -or -not $curReady) { $gap = $true }

    $capacity = [int64]0
    $used = [int64]0
    $hitRate = $null
    $occupancy = $null
    if ($null -ne $Cur) {
        $totalBlocks = ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Cur -Name 'TotalBlocks' -Default 0) -Default 0
        if ($totalBlocks -gt 0) {
            try { $capacity = [int64]($totalBlocks * [int64]4096) } catch { $capacity = [int64]0 }
        }
        $usedRaw = ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Cur -Name 'UsedBytes' -Default 0) -Default 0
        if ($usedRaw -gt 0) { $used = [int64]$usedRaw }
        if ($curReady) {
            $rc = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Cur -Name 'ReadCount' -Default 0) -Default 0
            $rh = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Cur -Name 'ReadHitCount' -Default 0) -Default 0
            if ($rc -gt 0) { $hitRate = ConvertTo-BcUiPercent -Value (100.0 * $rh / $rc) }
        }
        if ($capacity -gt 0) { $occupancy = ConvertTo-BcUiPercent -Value (100.0 * [double]$used / [double]$capacity) }
    }

    if (-not $gap) {
        $prevVol = ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Prev -Name 'VolumeId' -Default 0) -Default 0
        $curVol = ConvertTo-BcUiInt64OrDefault -Value (Get-BcUiProp -Object $Cur -Name 'VolumeId' -Default 0) -Default 0
        if ($prevVol -ne $curVol) { $gap = $true }
    }
    if (-not $gap) {
        foreach ($counter in @('ReadCount','ReadHitCount','L2ReadCount','L2WriteCount')) {
            $prevValue = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Prev -Name $counter -Default 0) -Default 0
            $curValue = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Cur -Name $counter -Default 0) -Default 0
            if ($curValue -lt $prevValue) { $gap = $true; break }
        }
    }

    $intervalHitRate = $null
    $l2ReadMiBps = $null
    $l2WriteMiBps = $null
    if (-not $gap) {
        $prevRead = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Prev -Name 'ReadCount' -Default 0) -Default 0
        $curRead = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Cur -Name 'ReadCount' -Default 0) -Default 0
        $prevHit = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Prev -Name 'ReadHitCount' -Default 0) -Default 0
        $curHit = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Cur -Name 'ReadHitCount' -Default 0) -Default 0
        $deltaRead = $curRead - $prevRead
        if ($deltaRead -gt 0) { $intervalHitRate = ConvertTo-BcUiPercent -Value (100.0 * ($curHit - $prevHit) / $deltaRead) }
        if (-not [double]::IsNaN($ElapsedSeconds) -and -not [double]::IsInfinity($ElapsedSeconds) -and $ElapsedSeconds -gt 0) {
            $prevL2Read = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Prev -Name 'L2ReadCount' -Default 0) -Default 0
            $curL2Read = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Cur -Name 'L2ReadCount' -Default 0) -Default 0
            $prevL2Write = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Prev -Name 'L2WriteCount' -Default 0) -Default 0
            $curL2Write = ConvertTo-BcUiDoubleOrDefault -Value (Get-BcUiProp -Object $Cur -Name 'L2WriteCount' -Default 0) -Default 0
            $l2ReadMiBps = ($curL2Read - $prevL2Read) * 4096.0 / $ElapsedSeconds / 1048576.0
            $l2WriteMiBps = ($curL2Write - $prevL2Write) * 4096.0 / $ElapsedSeconds / 1048576.0
        }
    }

    return [pscustomobject]@{
        Gap = [bool]$gap
        HitRatePct = $hitRate
        IntervalHitRatePct = $intervalHitRate
        L2ReadMiBps = $l2ReadMiBps
        L2WriteMiBps = $l2WriteMiBps
        OccupancyPct = $occupancy
        CapacityBytes = [int64]$capacity
        UsedBytes = [int64]$used
    }
}

# ---------------------------------------------------------------------------
# Window placement validity.
# ---------------------------------------------------------------------------

function Test-BcRectVisible {
    param($Rect, $WorkAreas)
    if ($null -eq $Rect -or $null -eq $WorkAreas) { return $false }
    $rLeft = $null; $rTop = $null; $rWidth = $null; $rHeight = $null
    if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $Rect -Name 'Left' -Default $null) -Result ([ref]$rLeft))) { return $false }
    if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $Rect -Name 'Top' -Default $null) -Result ([ref]$rTop))) { return $false }
    if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $Rect -Name 'Width' -Default $null) -Result ([ref]$rWidth))) { return $false }
    if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $Rect -Name 'Height' -Default $null) -Result ([ref]$rHeight))) { return $false }
    if ($rWidth -lt 1024 -or $rHeight -lt 680) { return $false }
    foreach ($area in @($WorkAreas)) {
        if ($null -eq $area) { continue }
        $aLeft = $null; $aTop = $null; $aWidth = $null; $aHeight = $null
        if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $area -Name 'Left' -Default $null) -Result ([ref]$aLeft))) { continue }
        if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $area -Name 'Top' -Default $null) -Result ([ref]$aTop))) { continue }
        if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $area -Name 'Width' -Default $null) -Result ([ref]$aWidth))) { continue }
        if (-not (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $area -Name 'Height' -Default $null) -Result ([ref]$aHeight))) { continue }
        if ($aWidth -le 0 -or $aHeight -le 0) { continue }
        if ($rLeft -ge $aLeft -and $rTop -ge $aTop -and ($rLeft + $rWidth) -le ($aLeft + $aWidth) -and ($rTop + $rHeight) -le ($aTop + $aHeight)) {
            return $true
        }
    }
    return $false
}

# ---------------------------------------------------------------------------
# Argument builders for setup.ps1 (wizard) and resize.ps1.
# ---------------------------------------------------------------------------

function Get-BcWizardInstallArgs {
    param(
        [string]$Mode,
        [int]$CacheDiskNumber,
        [string]$TargetDriveLetter,
        [int64]$CacheBytes
    )
    $normalized = ''
    if ($null -ne $Mode) { $normalized = $Mode.Trim().ToLowerInvariant() }
    if ($normalized -ne 'install' -and $normalized -ne 'reconfigure') { throw ('未知的向导模式：' + $Mode) }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $list = New-Object 'System.Collections.Generic.List[string]'
    if ($normalized -eq 'reconfigure') { $list.Add('-Reconfigure') }
    $list.Add('-CacheDiskNumber')
    $list.Add($CacheDiskNumber.ToString($inv))
    $list.Add('-TargetDriveLetter')
    $list.Add([string]$TargetDriveLetter)
    $list.Add('-CacheBytes')
    $list.Add($CacheBytes.ToString($inv))
    return $list.ToArray()
}

function Get-BcResizeJobArgs {
    param([int64]$CacheBytes, [string]$JobId)
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    return [string[]]@('-CacheBytes', $CacheBytes.ToString($inv), '-JobId', [string]$JobId)
}

function Get-BcWizardDefaultCapacityBytes {
    param([string]$Mode, [int64]$LastCapacityBytes, [int64]$MaxDataBytes)
    $normalized = ''
    if ($null -ne $Mode) { $normalized = $Mode.Trim().ToLowerInvariant() }
    $max = [int64]$MaxDataBytes
    if ($normalized -eq '32gib') {
        $preferred = [int64]34359738368
        if ($max -lt $preferred) { return [int64]$max }
        return [int64]$preferred
    }
    if ($normalized -eq 'last') {
        if ($LastCapacityBytes -gt 0) {
            if ($LastCapacityBytes -lt $max) { return [int64]$LastCapacityBytes }
            return [int64]$max
        }
        return [int64]$max
    }
    return [int64]$max
}

# ---------------------------------------------------------------------------
# UI settings: defaults, sanitizing merge, atomic save and safe read.
# ---------------------------------------------------------------------------

function Get-BcUiSettingsPath {
    return (Join-Path (Get-BcRoot) 'ui-settings.json')
}

function Get-BcDefaultUiSettings {
    return [pscustomobject]@{
        Version = 1
        DefaultCapacityMode = 'max'
        LastCapacityBytes = [int64]0
        RememberWindow = $true
        Window = [pscustomobject]@{
            Left = $null
            Top = $null
            Width = [double]1200
            Height = [double]760
        }
        SampleIntervalMs = 1000
        ChartWindowSeconds = 120
    }
}

function Merge-BcUiSettings {
    param($Object)
    $settings = Get-BcDefaultUiSettings
    if ($null -eq $Object) { return $settings }

    $modeRaw = Get-BcUiProp -Object $Object -Name 'DefaultCapacityMode' -Default $null
    if ($modeRaw -is [string]) {
        $mode = $modeRaw.Trim().ToLowerInvariant()
        if ($mode -eq 'max' -or $mode -eq '32gib' -or $mode -eq 'last') { $settings.DefaultCapacityMode = $mode }
    }

    $lastValue = [int64]0
    $lastRaw = Get-BcUiProp -Object $Object -Name 'LastCapacityBytes' -Default $null
    if (ConvertTo-BcUiInt64 -Value $lastRaw -Result ([ref]$lastValue)) {
        if ($lastValue -ge 0 -and $lastValue -le [int64]1099511627776) { $settings.LastCapacityBytes = [int64]$lastValue }
    }

    $rememberRaw = Get-BcUiProp -Object $Object -Name 'RememberWindow' -Default $null
    if ($rememberRaw -is [bool]) { $settings.RememberWindow = [bool]$rememberRaw }

    $windowRaw = Get-BcUiProp -Object $Object -Name 'Window' -Default $null
    if ($null -ne $windowRaw) {
        $leftValue = $null
        if (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $windowRaw -Name 'Left' -Default $null) -Result ([ref]$leftValue)) { $settings.Window.Left = [double]$leftValue }
        $topValue = $null
        if (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $windowRaw -Name 'Top' -Default $null) -Result ([ref]$topValue)) { $settings.Window.Top = [double]$topValue }
        $widthValue = $null
        if (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $windowRaw -Name 'Width' -Default $null) -Result ([ref]$widthValue)) {
            if ($widthValue -ge 1024 -and $widthValue -le 4000) { $settings.Window.Width = [double]$widthValue }
        }
        $heightValue = $null
        if (ConvertTo-BcUiDouble -Value (Get-BcUiProp -Object $windowRaw -Name 'Height' -Default $null) -Result ([ref]$heightValue)) {
            if ($heightValue -ge 680 -and $heightValue -le 3000) { $settings.Window.Height = [double]$heightValue }
        }
    }

    $intervalValue = [int64]0
    if (ConvertTo-BcUiInt64 -Value (Get-BcUiProp -Object $Object -Name 'SampleIntervalMs' -Default $null) -Result ([ref]$intervalValue)) {
        if ($intervalValue -eq 1000 -or $intervalValue -eq 2000 -or $intervalValue -eq 5000) { $settings.SampleIntervalMs = [int]$intervalValue }
    }
    $chartValue = [int64]0
    if (ConvertTo-BcUiInt64 -Value (Get-BcUiProp -Object $Object -Name 'ChartWindowSeconds' -Default $null) -Result ([ref]$chartValue)) {
        if ($chartValue -eq 60 -or $chartValue -eq 120 -or $chartValue -eq 300) { $settings.ChartWindowSeconds = [int]$chartValue }
    }

    return $settings
}

function Write-BcUiModelLog {
    param([string]$Message)
    $line = 'ui-settings: ' + $Message
    try {
        if (-not (Get-Command Write-BcLog -ErrorAction SilentlyContinue)) { return }
        if ($null -ne $script:BcLogFile -and [string]$script:BcLogFile -ne '') {
            Write-BcLog $line
            return
        }
        Initialize-BcDirectories
        $file = Join-Path (Get-BcLogsDir) ('ui-settings-' + (Get-Date -Format 'yyyyMMdd') + '.log')
        $previous = $script:BcLogFile
        try {
            $script:BcLogFile = $file
            Write-BcLog $line
        } finally {
            $script:BcLogFile = $previous
        }
    } catch { }
}

function Read-BcUiSettings {
    $path = Get-BcUiSettingsPath
    if (-not (Test-Path -LiteralPath $path)) {
        Write-BcUiModelLog ('设置文件不存在，使用默认设置：' + $path)
        return Get-BcDefaultUiSettings
    }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
        if ($null -eq $raw -or [string]::IsNullOrWhiteSpace([string]$raw)) {
            Write-BcUiModelLog ('设置文件为空或损坏，已回落默认设置：' + $path)
            return Get-BcDefaultUiSettings
        }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        $isSettingsObject = $false
        if ($null -ne $parsed) {
            # In Windows PowerShell 5.1 every non-null value passes
            # "-is [pscustomobject]", so inspect the real runtime base type.
            $base = $parsed.PSObject.BaseObject
            if ($null -ne $base) {
                if ($base -is [System.Collections.IDictionary]) {
                    $isSettingsObject = $true
                } elseif ($base.GetType().FullName -eq 'System.Management.Automation.PSCustomObject') {
                    $isSettingsObject = $true
                }
            }
        }
        if (-not $isSettingsObject) {
            Write-BcUiModelLog ('设置文件内容无法识别，已回落默认设置：' + $path)
            return Get-BcDefaultUiSettings
        }
        return Merge-BcUiSettings -Object $parsed
    } catch {
        Write-BcUiModelLog ('设置文件损坏，已回落默认设置：' + $path + '；原因：' + $_.Exception.Message)
        return Get-BcDefaultUiSettings
    }
}

function Save-BcUiSettings {
    param($Settings)
    $clean = Merge-BcUiSettings -Object $Settings
    Write-BcJsonAtomic -Path (Get-BcUiSettingsPath) -Object $clean -Depth 8
}

function ConvertTo-BcUiPercent {
    param([double]$Value)
    if ([double]::IsNaN($Value) -or $Value -le 0.0) { return [double]0.0 }
    if ($Value -ge 100.0) { return [double]100.0 }
    return [double]$Value
}
