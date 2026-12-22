#requires -Version 5.1
# Task 6: real "new task / reconfigure" wizard (model + WPF dialog adapter).
# All validation, selection and capacity logic lives in the wizard model so the unit
# tests can exercise it without WPF, while Attach-BcWizardWindow only reflects state.

# Standalone harnesses may dot-source the UI modules without disks.ps1; the wizard's
# candidate/capacity validation needs that shared library. Production ui.ps1 already
# loads disks.ps1 first, so this is a no-op there.
if ($null -eq (Get-Command -Name 'Get-BcTargetCandidates' -ErrorAction SilentlyContinue)) {
    $bcWizardDisksLib = Join-Path $PSScriptRoot 'disks.ps1'
    if (Test-Path -LiteralPath $bcWizardDisksLib) { . $bcWizardDisksLib }
}

$script:BcWizardActiveDialog = $null
$script:BcWizardJobStarter = $null
$script:BcWizardJobCompleter = $null
$script:BcWizardFinalConfirmHandler = $null
$script:BcWizardConsentHandler = $null
$script:BcWizardRetryConfirmHandler = $null
$script:BcWizardCleanupHandler = $null
$script:BcWizardRebootHandler = $null
$script:BcWizardNotifyHandler = $null
$script:BcWizardPersistHandler = $null
$script:BcWizardXamlText = $null
$script:BcWizardXamlAsync = $null

function Get-BcWizardHook {
    param([string]$Name)
    $v = Get-Variable -Name $Name -Scope Script -ErrorAction SilentlyContinue
    if ($null -eq $v) { return $null }
    return $v.Value
}

function Get-BcWizardDiskLabel {
    param($Disk)
    if ($null -eq $Disk) { return '' }
    $num = [string](Get-BcUiProp -Object $Disk -Name 'Number' -Default '')
    $name = [string](Get-BcUiProp -Object $Disk -Name 'FriendlyName' -Default '')
    if ([string]::IsNullOrWhiteSpace($name)) { return ('磁盘 ' + $num) }
    return ('磁盘 ' + $num + '（' + $name + '）')
}

function Get-BcWizardSizeText {
    param([int64]$Bytes)
    if ($Bytes -ge 1099511627776) { return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2} TB', ($Bytes / 1099511627776.0))) }
    if ($Bytes -ge 1073741824) { return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2} GB', ($Bytes / 1073741824.0))) }
    if ($Bytes -ge 1048576) { return ([string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F1} MB', ($Bytes / 1048576.0))) }
    return ([string]$Bytes + ' B')
}

# Disk records come from different callers (inventory, snapshots, tests). Under
# Set-StrictMode some optional volume fields (for example DriveType) may be absent;
# normalize into complete plain objects before calling the shared disk helpers.
function Get-BcWizardSafeDisks {
    param($Disks)
    $safe = @()
    foreach ($d in @($Disks)) {
        if ($null -eq $d) { continue }
        $vols = @()
        foreach ($v in @(Get-BcUiProp -Object $d -Name 'Volumes' -Default @())) {
            if ($null -eq $v) { continue }
            $vols += [pscustomobject]@{
                DriveLetter = [string](Get-BcUiProp -Object $v -Name 'DriveLetter' -Default '')
                Label = [string](Get-BcUiProp -Object $v -Name 'Label' -Default '')
                Size = [int64](Get-BcUiProp -Object $v -Name 'Size' -Default 0)
                FileSystem = [string](Get-BcUiProp -Object $v -Name 'FileSystem' -Default '')
                DriveType = [string](Get-BcUiProp -Object $v -Name 'DriveType' -Default 'Fixed')
            }
        }
        $safe += [pscustomobject]@{
            Number = [int](Get-BcUiProp -Object $d -Name 'Number' -Default -1)
            FriendlyName = [string](Get-BcUiProp -Object $d -Name 'FriendlyName' -Default '')
            BusType = [string](Get-BcUiProp -Object $d -Name 'BusType' -Default '')
            Size = [int64](Get-BcUiProp -Object $d -Name 'Size' -Default 0)
            IsSystem = [bool](Get-BcUiProp -Object $d -Name 'IsSystem' -Default $false)
            IsBoot = [bool](Get-BcUiProp -Object $d -Name 'IsBoot' -Default $false)
            IsOffline = [bool](Get-BcUiProp -Object $d -Name 'IsOffline' -Default $false)
            IsReadOnly = [bool](Get-BcUiProp -Object $d -Name 'IsReadOnly' -Default $false)
            PartitionStyle = [string](Get-BcUiProp -Object $d -Name 'PartitionStyle' -Default '')
            Volumes = @($vols)
        }
    }
    return @($safe)
}

function Initialize-BcWizardModel {
    param(
        $Mode = 'install',
        $Window = $null,
        $Prefill = $null,
        $Snapshot = $null,
        $Settings = $null,
        [string]$AppRoot = '',
        [bool]$PhysicalTestMode = $false
    )
    $normalized = ''
    if ($null -ne $Mode) { $normalized = ([string]$Mode).Trim().ToLowerInvariant() }
    if ($normalized -ne 'reconfigure') { $normalized = 'install' }
    $settingsObj = $null
    if ($null -ne $Settings) { $settingsObj = Merge-BcUiSettings -Object $Settings } else { $settingsObj = Get-BcDefaultUiSettings }
    if ([string]::IsNullOrWhiteSpace($AppRoot)) {
        try { if (Get-Command Get-BcUiAppRoot -ErrorAction SilentlyContinue) { $AppRoot = [string](Get-BcUiAppRoot) } } catch { $AppRoot = '' }
    }
    $physical = [bool]$PhysicalTestMode
    if (-not $PSBoundParameters.ContainsKey('PhysicalTestMode')) {
        try { $physical = [bool]$script:PhysicalTestMode } catch { $physical = $false }
    }
    $title = '创建加速任务'
    if ($normalized -eq 'reconfigure') { $title = '重新配置缓存任务' }
    $wizard = [pscustomobject]@{
        Window = $Window
        Owner = $null
        Mode = $normalized
        Title = $title
        Step = 1
        Targets = @()
        Disks = @()
        CacheCandidates = @()
        SelectedTarget = $null
        SelectedCache = $null
        SelectedTargetLetter = ''
        SelectedCacheDisk = $null
        MaxDataBytes = [int64]0
        CapacityText = ''
        CapacityState = $null
        CapacityError = ''
        ValidationError = ''
        WipeConsent = $false
        Status = 'editing'
        Job = $null
        JobOwnedId = ''
        CompletionHandled = $false
        OutcomeText = ''
        LogText = ''
        LastTail = ''
        LastResult = $null
        CanGoNext = $false
        CanGoBack = $false
        CanSubmit = $false
        CanRetry = $false
        CanCleanup = $false
        CanReboot = $false
        CanFinish = $false
        Snapshot = $Snapshot
        Settings = $settingsObj
        SettingsSource = $Settings
        PersistError = ''
        PersistenceNotice = ''
        AppRoot = $AppRoot
        PhysicalTestMode = $physical
        Syncing = $false
        AllowClose = $false
        ClosedWhileRunning = $false
        CloseRequested = $false
        CancelRequested = $false
        CleanupRequested = $false
        RebootRequested = $false
        FinalConfirmDeclined = $false
        ConsentDeclined = $false
        MonitorStarted = $false
        UiControls = @{}
    }
    if ($null -eq $Snapshot) { return $wizard }
    $rawDisks = Get-BcUiProp -Object $Snapshot -Name 'Disks' -Default @()
    $wizard.Disks = @(Get-BcWizardSafeDisks -Disks $rawDisks)
    $targets = Get-BcUiProp -Object $Snapshot -Name 'TargetCandidates' -Default $null
    if ($null -eq $targets) {
        $excludeCacheDisk = -1
        $snapState = Get-BcUiProp -Object $Snapshot -Name 'State' -Default $null
        if ($null -ne $snapState) {
            $stateCacheDisk = Get-BcUiProp -Object $snapState -Name 'cacheDiskNumber' -Default $null
            if ($null -ne $stateCacheDisk -and [string]$stateCacheDisk -ne '') { $excludeCacheDisk = [int]$stateCacheDisk }
        }
        if ($normalized -eq 'reconfigure' -and $null -ne $Prefill) {
            $prefillCacheDisk = Get-BcUiProp -Object $Prefill -Name 'cacheDiskNumber' -Default $null
            if ($null -ne $prefillCacheDisk -and [string]$prefillCacheDisk -ne '') { $excludeCacheDisk = [int]$prefillCacheDisk }
        }
        try { $targets = @(Get-BcTargetCandidates -Disks $wizard.Disks -CacheDiskNumber $excludeCacheDisk) } catch { $targets = @() }
    }
    $wizard.Targets = @($targets)
    if ($normalized -eq 'reconfigure' -and $null -ne $Prefill) {
        $letter = [string](Get-BcUiProp -Object $Prefill -Name 'targetDriveLetter' -Default '')
        if ([string]::IsNullOrWhiteSpace($letter)) { $letter = [string](Get-BcUiProp -Object $Prefill -Name 'TargetDriveLetter' -Default '') }
        $diskNo = Get-BcUiProp -Object $Prefill -Name 'cacheDiskNumber' -Default $null
        if ($null -eq $diskNo) { $diskNo = Get-BcUiProp -Object $Prefill -Name 'CacheDiskNumber' -Default $null }
        $bytes = Get-BcUiProp -Object $Prefill -Name 'cacheDataBytes' -Default $null
        if ($null -eq $bytes) { $bytes = Get-BcUiProp -Object $Prefill -Name 'CacheDataBytes' -Default $null }
        if (-not [string]::IsNullOrWhiteSpace($letter)) {
            [void](Set-BcWizardTarget -Wizard $wizard -DriveLetter $letter)
        }
        if ($null -ne $diskNo) {
            [void](Set-BcWizardCacheDisk -Wizard $wizard -DiskNumber ([int]$diskNo) -SkipCapacityRefresh)
            if ($null -ne $bytes -and [int64]$bytes -gt 0 -and [int64]$wizard.MaxDataBytes -gt 0) {
                $wizard.CapacityText = [string](ConvertTo-BcGiBText -Bytes ([int64]$bytes))
                Update-BcWizardCapacity -Wizard $wizard
            }
        }
    }
    return $wizard
}

function Update-BcWizardCapacity {
    param($Wizard)
    if ($null -eq $Wizard) { return }
    $enabled = ($null -ne $Wizard.SelectedCache -and [int64]$Wizard.MaxDataBytes -gt 0)
    if (-not $enabled) {
        $Wizard.CapacityState = $null
        $Wizard.CapacityError = ''
        return
    }
    $state = $null
    try {
        $state = Get-BcCapacityEditState -Text ([string]$Wizard.CapacityText) -MaxDataBytes ([int64]$Wizard.MaxDataBytes) -CurrentBytes ([int64]0) -Enabled $true
    } catch {
        $state = $null
    }
    $Wizard.CapacityState = $state
    if ($null -eq $state) { $Wizard.CapacityError = '无法计算缓存容量。'; return }
    if ([bool](Get-BcUiProp -Object $state -Name 'Valid' -Default $false)) {
        $Wizard.CapacityError = ''
        $Wizard.ValidationError = ''
    }
    else { $Wizard.CapacityError = [string](Get-BcUiProp -Object $state -Name 'Error' -Default '缓存容量无效。') }
}

function Get-BcWizardComputedNext {
    param($Wizard)
    if ($Wizard.Status -ne 'editing') { return $false }
    if ($Wizard.Step -eq 1) {
        if ($null -eq $Wizard.SelectedTarget -or [string]::IsNullOrWhiteSpace([string]$Wizard.SelectedTargetLetter)) { return $false }
        if (-not [string]::IsNullOrWhiteSpace([string]$Wizard.ValidationError)) { return $false }
        return $true
    }
    if ($Wizard.Step -eq 2) {
        if ($null -eq $Wizard.SelectedCache -or [int64]$Wizard.MaxDataBytes -le 0) { return $false }
        if (-not [string]::IsNullOrWhiteSpace([string]$Wizard.ValidationError)) { return $false }
        if ($null -eq $Wizard.CapacityState) { return $false }
        return [bool](Get-BcUiProp -Object $Wizard.CapacityState -Name 'Valid' -Default $false)
    }
    return $false
}

function Get-BcWizardComputedSubmit {
    param($Wizard)
    if ($Wizard.Status -ne 'editing' -or $Wizard.Step -ne 3) { return $false }
    if (-not [bool]$Wizard.WipeConsent) { return $false }
    if ($null -eq $Wizard.SelectedTarget -or $null -eq $Wizard.SelectedCache) { return $false }
    if (-not [string]::IsNullOrWhiteSpace([string]$Wizard.ValidationError)) { return $false }
    if ($null -eq $Wizard.CapacityState) { return $false }
    return [bool](Get-BcUiProp -Object $Wizard.CapacityState -Name 'Valid' -Default $false)
}

function Set-BcWizardTarget {
    param($Wizard, [string]$DriveLetter)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'editing') { return $false }
    $letter = ''
    if ($null -ne $DriveLetter) { $letter = $DriveLetter.Trim().TrimEnd(':').ToUpperInvariant() }
    $found = $null
    foreach ($t in @($Wizard.Targets)) {
        if ($null -eq $t) { continue }
        $l = [string](Get-BcUiProp -Object $t -Name 'DriveLetter' -Default '')
        if ($l.Trim().TrimEnd(':').ToUpperInvariant() -eq $letter -and -not [string]::IsNullOrWhiteSpace($letter)) { $found = $t; break }
    }
    if ($null -eq $found) {
        $Wizard.ValidationError = ('未找到目标卷 ' + $DriveLetter + '。')
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $Wizard.SelectedTarget = $found
    $Wizard.SelectedTargetLetter = $letter
    $Wizard.ValidationError = ''
    $Wizard.WipeConsent = $false
    $Wizard.SelectedCache = $null
    $Wizard.SelectedCacheDisk = $null
    $Wizard.MaxDataBytes = [int64]0
    $Wizard.CapacityText = ''
    $Wizard.CapacityState = $null
    $Wizard.CapacityError = ''
    $diskNo = [int](Get-BcUiProp -Object $found -Name 'DiskNumber' -Default 0)
    $candidates = @()
    try { $candidates = @(Get-BcCacheCandidates -Disks $Wizard.Disks -TargetDiskNumber $diskNo) } catch { $candidates = @() }
    $Wizard.CacheCandidates = $candidates
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Set-BcWizardCacheDisk {
    param($Wizard, [int]$DiskNumber, [switch]$SkipCapacityRefresh)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'editing') { return $false }
    $found = $null
    foreach ($c in @($Wizard.CacheCandidates)) {
        if ($null -eq $c) { continue }
        if ([int](Get-BcUiProp -Object $c -Name 'Number' -Default -1) -eq $DiskNumber) { $found = $c; break }
    }
    if ($null -eq $found) {
        $Wizard.ValidationError = ('未找到缓存盘 ' + $DiskNumber + '。')
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $Wizard.SelectedCacheDisk = $DiskNumber
    $Wizard.WipeConsent = $false
    $Wizard.CapacityText = ''
    $Wizard.CapacityState = $null
    $Wizard.CapacityError = ''
    $Wizard.ValidationError = ''
    $Wizard.MaxDataBytes = [int64]0
    $offline = [bool](Get-BcUiProp -Object $found -Name 'IsOffline' -Default $false)
    $readonly = [bool](Get-BcUiProp -Object $found -Name 'IsReadOnly' -Default $false)
    if ($offline) {
        $Wizard.SelectedCache = $null
        $Wizard.ValidationError = ('缓存盘 ' + $DiskNumber + ' 当前离线，无法格式化。请联机后重试。')
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    if ($readonly) {
        $Wizard.SelectedCache = $null
        $Wizard.ValidationError = ('缓存盘 ' + $DiskNumber + ' 当前为只读，无法格式化。请检查写保护或联机状态。')
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $diskBytes = [int64](Get-BcUiProp -Object $found -Name 'Size' -Default 0)
    $maxDisk = $null
    try {
        # Match install.ps1 preflight: validate the maximum against the
        # formatted-volume lower bound, not the raw physical disk size, so the
        # wizard cannot offer a value the installer rejects after formatting.
        $formattedBudget = Get-BcFormattedDiskFreeLowerBound -DiskBytes $diskBytes
        $maxDisk = Get-BcMaxDataBytesForDisk -DiskBytes $formattedBudget
    } catch { $maxDisk = $null }
    $maxMem = $null
    try { $maxMem = Estimate-MaxCacheByMemory -TotalRamBytes ([int64](Get-BcUiProp -Object $Wizard.Snapshot -Name 'TotalRamBytes' -Default 0)) } catch { $maxMem = $null }
    $max = [int64]0
    if ($null -ne $maxDisk -and [int64]$maxDisk -gt 0) { $max = [int64]$maxDisk }
    if ($null -ne $maxMem -and [int64]$maxMem -gt 0 -and ($max -le 0 -or [int64]$maxMem -lt $max)) { $max = [int64]$maxMem }
    if ($max -gt 1099511627776) { $max = [int64]1099511627776 }
    if ($max -le 0) {
        $Wizard.SelectedCache = $null
        $Wizard.ValidationError = '缓存盘容量不足，无法创建缓存。'
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $Wizard.SelectedCache = $found
    $Wizard.MaxDataBytes = $max
    $Wizard.ValidationError = ''
    if (-not $SkipCapacityRefresh) {
        # The saved "last" capacity is the most recent user choice. It takes
        # precedence over a possibly older snapshot allocation; snapshot state is
        # only a fallback when no last value has been recorded yet.
        $lastBytes = [int64](Get-BcUiProp -Object $Wizard.Settings -Name 'LastCapacityBytes' -Default 0)
        if ($lastBytes -le 0) {
            try { $state = Get-BcUiProp -Object $Wizard.Snapshot -Name 'State' -Default $null; if ($null -ne $state) { $lastBytes = [int64](Get-BcUiProp -Object $state -Name 'cacheDataBytes' -Default 0) } } catch { $lastBytes = [int64]0 }
        }
        $mode = [string](Get-BcUiProp -Object $Wizard.Settings -Name 'DefaultCapacityMode' -Default 'max')
        $defaultBytes = Get-BcWizardDefaultCapacityBytes -Mode $mode -LastCapacityBytes $lastBytes -MaxDataBytes $max
        $Wizard.CapacityText = [string](ConvertTo-BcGiBText -Bytes ([int64]$defaultBytes))
        Update-BcWizardCapacity -Wizard $Wizard
    }
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Set-BcWizardCapacityText {
    param($Wizard, [string]$Text)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'editing') { return $false }
    $Wizard.CapacityText = [string]$Text
    $Wizard.WipeConsent = $false
    if ($null -ne $Wizard.SelectedCache) {
        Update-BcWizardCapacity -Wizard $Wizard
    }
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Invoke-BcWizardMaxCapacity {
    param($Wizard)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'editing') { return $false }
    if ($null -eq $Wizard.SelectedCache -or [int64]$Wizard.MaxDataBytes -le 0) { return $false }
    $text = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', ([int64]$Wizard.MaxDataBytes / 1073741824.0))
    return (Set-BcWizardCapacityText -Wizard $Wizard -Text $text)
}

function Set-BcWizardWipeConsent {
    param($Wizard, [bool]$Checked)
    if ($null -eq $Wizard) { return $false }
    if ($Wizard.Status -ne 'editing' -or $Wizard.Step -ne 3) { $Wizard.WipeConsent = $false; return $false }
    $Wizard.WipeConsent = [bool]$Checked
    if ($Wizard.WipeConsent) { $Wizard.ValidationError = '' }
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Invoke-BcWizardNext {
    param($Wizard)
    if ($null -eq $Wizard) { return $false }
    if (-not (Get-BcWizardComputedNext -Wizard $Wizard)) {
        if ($Wizard.Status -eq 'editing') {
            if ($Wizard.Step -eq 1 -and $null -eq $Wizard.SelectedTarget -and [string]::IsNullOrWhiteSpace([string]$Wizard.ValidationError)) {
                $Wizard.ValidationError = '请选择要加速的目标卷。'
            } elseif ($Wizard.Step -eq 1 -and $null -ne $Wizard.SelectedTarget -and $null -eq $Wizard.SelectedCache -and [string]::IsNullOrWhiteSpace([string]$Wizard.ValidationError)) {
                $Wizard.ValidationError = '请选择要作为缓存盘的磁盘。'
            } elseif ($Wizard.Step -eq 2 -and $null -ne $Wizard.CapacityState -and -not [bool](Get-BcUiProp -Object $Wizard.CapacityState -Name 'Valid' -Default $false) -and [string]::IsNullOrWhiteSpace([string]$Wizard.ValidationError)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$Wizard.CapacityError)) { $Wizard.ValidationError = [string]$Wizard.CapacityError }
                else { $Wizard.ValidationError = '请填写有效的缓存容量。' }
            }
        }
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    if ($Wizard.Step -eq 1) {
        $Wizard.Step = 2
        $Wizard.WipeConsent = $false
        $Wizard.ValidationError = ''
        Update-BcWizardUi -Wizard $Wizard
        return $true
    }
    if ($Wizard.Step -eq 2) {
        $Wizard.Step = 3
        $Wizard.WipeConsent = $false
        $Wizard.ValidationError = ''
        Update-BcWizardUi -Wizard $Wizard
        return $true
    }
    return $false
}

function Invoke-BcWizardBack {
    param($Wizard)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'editing' -or $Wizard.Step -le 1) { return $false }
    if ($Wizard.Step -eq 3) { $Wizard.WipeConsent = $false }
    $Wizard.ValidationError = ''
    $Wizard.Step = [int]$Wizard.Step - 1
    if ($Wizard.Step -lt 1) { $Wizard.Step = 1 }
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Get-BcWizardSummaryText {
    param($Wizard)
    if ($null -eq $Wizard -or $null -eq $Wizard.SelectedTarget -or $null -eq $Wizard.SelectedCache) { return '' }
    $t = $Wizard.SelectedTarget
    $c = $Wizard.SelectedCache
    $targetLabel = [string](Get-BcUiProp -Object $t -Name 'Label' -Default '')
    $targetDiskNo = [int](Get-BcUiProp -Object $t -Name 'DiskNumber' -Default -1)
    $targetName = [string](Get-BcUiProp -Object $t -Name 'FriendlyName' -Default '')
    $targetSize = [int64](Get-BcUiProp -Object $t -Name 'Size' -Default 0)
    $cacheNo = [int](Get-BcUiProp -Object $c -Name 'Number' -Default $Wizard.SelectedCacheDisk)
    $cacheName = [string](Get-BcUiProp -Object $c -Name 'FriendlyName' -Default '')
    $cacheSize = [int64](Get-BcUiProp -Object $c -Name 'Size' -Default 0)
    $gib = 0.0
    $bytes = [int64]0
    if ($null -ne $Wizard.CapacityState) { $bytes = [int64](Get-BcUiProp -Object $Wizard.CapacityState -Name 'DataBytes' -Default 0) }
    $gib = $bytes / 1073741824.0
    $gibText = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2} GiB', $gib)
    $lines = @()
    if ($Wizard.Mode -eq 'reconfigure') { $lines += '请核对以下重新配置方案：' } else { $lines += '请核对以下安装方案：' }
    $targetLine = '目标卷：' + $Wizard.SelectedTargetLetter + ':'
    if (-not [string]::IsNullOrWhiteSpace($targetLabel)) { $targetLine += '（' + $targetLabel + '）' }
    if ([int64]$targetSize -gt 0) { $targetLine += '，' + (Get-BcWizardSizeText -Bytes $targetSize) }
    if ($targetDiskNo -ge 0) { $targetLine += '，所在磁盘 ' + $targetDiskNo }
    if (-not [string]::IsNullOrWhiteSpace($targetName)) { $targetLine += '（' + $targetName + '）' }
    $lines += $targetLine
    $cacheLine = '缓存盘：磁盘 ' + $cacheNo + '（' + $cacheName + '，' + (Get-BcWizardSizeText -Bytes $cacheSize) + '）'
    $lines += $cacheLine
    $lines += ('缓存容量：' + $gibText + '（将建立整盘块缓存；清空缓存盘上的全部分区和数据）')
    if ($null -ne $Wizard.CapacityState -and $null -ne (Get-BcUiProp -Object $Wizard.CapacityState -Name 'Layout' -Default $null)) {
        $layout = $Wizard.CapacityState.Layout
        $lines += ('缓存文件大小：' + (Get-BcWizardSizeText -Bytes ([int64](Get-BcUiProp -Object $layout -Name 'FileBytes' -Default 0))) + '；块数量：' + [string](Get-BcUiProp -Object $layout -Name 'Blocks' -Default '') + '；索引常驻内存：' + (Get-BcWizardSizeText -Bytes ([int64](Get-BcUiProp -Object $layout -Name 'IndexMemoryBytes' -Default 0))))
    }
    if ($Wizard.Mode -eq 'reconfigure') { $lines += '重新配置不会重新安装驱动；完成并重启后新容量生效。' } else { $lines += '安装将写入驱动并配置缓存；完成后需要重启电脑。' }
    return ($lines -join "`r`n")
}

function Update-BcWizardUi {
    param($Wizard)
    if ($null -eq $Wizard) { return }
    $Wizard.CanGoNext = Get-BcWizardComputedNext -Wizard $Wizard
    $Wizard.CanGoBack = ($Wizard.Status -eq 'editing' -and $Wizard.Step -gt 1)
    $Wizard.CanSubmit = Get-BcWizardComputedSubmit -Wizard $Wizard
    $Wizard.CanRetry = ($Wizard.Status -eq 'failed')
    $Wizard.CanCleanup = ($Wizard.Status -eq 'failed')
    $Wizard.CanReboot = ($Wizard.Status -eq 'pending_reboot')
    $Wizard.CanFinish = ($Wizard.Status -eq 'pending_reboot' -or $Wizard.Status -eq 'succeeded')
    $win = $Wizard.Window
    if ($null -eq $win) { return }
    if ([bool]$Wizard.Syncing) { return }
    $Wizard.Syncing = $true
    try {
        $c = $Wizard.UiControls
        $find = { param($n) if ($c.ContainsKey($n)) { return $c[$n] }; return $win.FindName($n) }
        $status = [string]$Wizard.Status
        $isEditing = ($status -eq 'editing')
        $pageTarget = & $find 'WizardPageTarget'; $pageCache = & $find 'WizardPageCache'; $pageConfirm = & $find 'WizardPageConfirm'; $pageProgress = & $find 'WizardPageProgress'
        $showTarget = ($isEditing -and $Wizard.Step -eq 1)
        $showCache = ($isEditing -and $Wizard.Step -eq 2)
        $showConfirm = ($isEditing -and $Wizard.Step -eq 3)
        $showProgress = (-not $isEditing -and $Wizard.Step -eq 4)
        if ($null -ne $pageTarget) { $pageTarget.Visibility = if ($showTarget) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($null -ne $pageCache) { $pageCache.Visibility = if ($showCache) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($null -ne $pageConfirm) { $pageConfirm.Visibility = if ($showConfirm) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        if ($null -ne $pageProgress) { $pageProgress.Visibility = if ($showProgress) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed } }
        $lstSteps = & $find 'LstWizardSteps'
        if ($null -ne $lstSteps) {
            $desiredStep = [int]$Wizard.Step - 1
            if ($desiredStep -lt 0) { $desiredStep = 0 }
            if ($lstSteps.SelectedIndex -ne $desiredStep) { $lstSteps.SelectedIndex = $desiredStep }
        }
        $cmbTarget = & $find 'CmbWizardTarget'
        if ($null -ne $cmbTarget) {
            $cmbTarget.Items.Clear()
            $targetIndex = -1
            $idx = 0
            foreach ($t in @($Wizard.Targets)) {
                if ($null -eq $t) { continue }
                $letter = [string](Get-BcUiProp -Object $t -Name 'DriveLetter' -Default '')
                $display = [string](Get-BcUiProp -Object $t -Name 'Display' -Default '')
                if ([string]::IsNullOrWhiteSpace($display)) { $display = $letter + ': ' + [string](Get-BcUiProp -Object $t -Name 'FriendlyName' -Default '') }
                $item = New-Object System.Windows.Controls.ComboBoxItem
                $item.Content = $display
                $item.Tag = $t
                [System.Windows.Automation.AutomationProperties]::SetName($item, ('目标卷 ' + $letter))
                $item.ToolTip = $display
                [void]$cmbTarget.Items.Add($item)
                if ($Wizard.SelectedTargetLetter -ne '' -and $letter.Trim().TrimEnd(':').ToUpperInvariant() -eq ([string]$Wizard.SelectedTargetLetter).ToUpperInvariant()) { $targetIndex = $idx }
                $idx++
            }
            $cmbTarget.SelectedIndex = $targetIndex
        }
        $note = & $find 'TxtWizardTargetNote'
        if ($null -ne $note) {
            if ($null -ne $Wizard.SelectedTarget) {
                $t = $Wizard.SelectedTarget
                $label = [string](Get-BcUiProp -Object $t -Name 'Label' -Default '')
                $size = [int64](Get-BcUiProp -Object $t -Name 'Size' -Default 0)
                $diskNo = [int](Get-BcUiProp -Object $t -Name 'DiskNumber' -Default -1)
                $dname = [string](Get-BcUiProp -Object $t -Name 'FriendlyName' -Default '')
                $text = '目标卷 ' + $Wizard.SelectedTargetLetter + ':'
                if (-not [string]::IsNullOrWhiteSpace($label)) { $text += '（' + $label + '）' }
                if ($size -gt 0) { $text += '，容量 ' + (Get-BcWizardSizeText -Bytes $size) }
                if ($diskNo -ge 0) { $text += '，位于磁盘 ' + $diskNo + '（' + $dname + '）' }
                $text += '。将保留目标卷数据并仅在此卷启用块缓存加速。'
                $note.Text = $text
            } else { $note.Text = '请选择一个已就绪的非系统卷作为加速目标；系统盘和启动盘不会出现在列表中。' }
        }
        $lstCache = & $find 'LstWizardCacheDisks'
        if ($null -ne $lstCache) {
            $lstCache.Items.Clear()
            $cacheIndex = -1
            $idx = 0
            foreach ($cc in @($Wizard.CacheCandidates)) {
                if ($null -eq $cc) { continue }
                $num = [int](Get-BcUiProp -Object $cc -Name 'Number' -Default -1)
                $display = [string](Get-BcUiProp -Object $cc -Name 'Display' -Default '')
                if ([string]::IsNullOrWhiteSpace($display)) {
                    $display = '磁盘 ' + $num + '：' + [string](Get-BcUiProp -Object $cc -Name 'FriendlyName' -Default '') + '，' + (Get-BcWizardSizeText -Bytes ([int64](Get-BcUiProp -Object $cc -Name 'Size' -Default 0)))
                }
                $item = New-Object System.Windows.Controls.ListBoxItem
                $item.Content = $display
                $item.Tag = $cc
                [System.Windows.Automation.AutomationProperties]::SetName($item, ('缓存盘 磁盘 ' + $num))
                $item.ToolTip = '选择磁盘 ' + $num + ' 作为缓存盘；提交后将清空该盘全部分区和数据。'
                [void]$lstCache.Items.Add($item)
                if ($null -ne $Wizard.SelectedCacheDisk -and $num -eq [int]$Wizard.SelectedCacheDisk) { $cacheIndex = $idx }
                $idx++
            }
            $lstCache.SelectedIndex = $cacheIndex
        }
        $txtCap = & $find 'TxtWizardCapacity'; $slider = & $find 'SliderWizardCapacity'; $btnMax = & $find 'BtnWizardMax'; $txtRange = & $find 'TxtWizardRange'; $txtDetail = & $find 'TxtWizardDetail'
        $hasCache = ($null -ne $Wizard.SelectedCache)
        if ($null -ne $txtCap) {
            if ($txtCap.Text -ne [string]$Wizard.CapacityText) { $txtCap.Text = [string]$Wizard.CapacityText }
            $txtCap.IsEnabled = $hasCache
        }
        $gibValue = 0.0; $parsedValid = $false
        if ($null -ne $Wizard.CapacityState) {
            $parsedValid = [bool](Get-BcUiProp -Object $Wizard.CapacityState -Name 'Valid' -Default $false)
            if ($parsedValid) {
                $db = [int64](Get-BcUiProp -Object $Wizard.CapacityState -Name 'DataBytes' -Default 0)
                $gibValue = $db / 1073741824.0
            }
        }
        if ($null -ne $slider) {
            $slider.IsEnabled = ($hasCache -and [int64]$Wizard.MaxDataBytes -gt 0)
            if ($hasCache -and [int64]$Wizard.MaxDataBytes -gt 0) {
                $minGb = 0.25
                $maxGb = [Math]::Round(([int64]$Wizard.MaxDataBytes / 1073741824.0), 2)
                if ($maxGb -lt $minGb) { $maxGb = $minGb }
                $slider.Minimum = $minGb
                $slider.Maximum = $maxGb
                if ($parsedValid) { $slider.Value = $gibValue }
            }
        }
        if ($null -ne $btnMax) { $btnMax.IsEnabled = ($hasCache -and [int64]$Wizard.MaxDataBytes -gt 0 -and $isEditing) }
        if ($null -ne $txtRange) {
            if ($null -ne $Wizard.CapacityState) { $txtRange.Text = [string](Get-BcUiProp -Object $Wizard.CapacityState -Name 'RangeText' -Default ('0.25 GiB ～ ' + [Math]::Round(([int64]$Wizard.MaxDataBytes / 1073741824.0), 2) + ' GiB')) }
            elseif ($hasCache) { $txtRange.Text = ('0.25 GiB ～ ' + [Math]::Round(([int64]$Wizard.MaxDataBytes / 1073741824.0), 2) + ' GiB') }
            else { $txtRange.Text = '请先选择缓存盘。' }
        }
        if ($null -ne $txtDetail) {
            if ($null -ne $Wizard.CapacityState) {
                $detailValue = [string](Get-BcUiProp -Object $Wizard.CapacityState -Name 'DetailText' -Default '')
                if (-not [bool](Get-BcUiProp -Object $Wizard.CapacityState -Name 'Valid' -Default $false)) {
                    $stateError = [string](Get-BcUiProp -Object $Wizard.CapacityState -Name 'Error' -Default '')
                    if (-not [string]::IsNullOrWhiteSpace($stateError)) { $detailValue = $stateError }
                }
                $txtDetail.Text = $detailValue
            }
            elseif ($hasCache) { $txtDetail.Text = '请输入缓存容量（GiB）。' }
            else { $txtDetail.Text = '选择缓存盘后设置缓存容量。' }
        }
        $txtError = & $find 'TxtWizardError'
        if ($null -ne $txtError) {
            $errText = [string]$Wizard.ValidationError
            if ([string]::IsNullOrWhiteSpace($errText) -and $Wizard.Step -eq 2) { $errText = [string]$Wizard.CapacityError }
            if ([string]::IsNullOrWhiteSpace($errText) -and $Wizard.Status -eq 'failed') { $errText = [string]$Wizard.OutcomeText }
            $txtError.Text = $errText
        }
        $chkWipe = & $find 'ChkWipeConsent'
        if ($null -ne $chkWipe) {
            $desired = [bool]$Wizard.WipeConsent
            if ([bool]$chkWipe.IsChecked -ne $desired) { $chkWipe.IsChecked = $desired }
            if ($null -ne $Wizard.SelectedCacheDisk) { $chkWipe.Content = ('我已知晓并同意清空磁盘 ' + [string]$Wizard.SelectedCacheDisk + ' 上的全部分区和数据') }
        }
        $txtSummary = & $find 'TxtWizardSummary'
        if ($null -ne $txtSummary) { $txtSummary.Text = Get-BcWizardSummaryText -Wizard $Wizard }
        $txtWarn = & $find 'TxtWizardWipeWarning'
        if ($null -ne $txtWarn -and $null -ne $Wizard.SelectedCacheDisk) {
            $txtWarn.Text = ('警告：继续操作将永久清空缓存盘 磁盘 ' + [string]$Wizard.SelectedCacheDisk + ' 上的所有分区、卷和数据，且无法恢复。请勿选择仍含重要数据的磁盘。')
        }
        $btnBack = & $find 'BtnWizardBack'; $btnNext = & $find 'BtnWizardNext'; $btnSubmit = & $find 'BtnWizardSubmit'; $btnCancel = & $find 'BtnWizardCancel'
        if ($null -ne $btnBack) { $btnBack.IsEnabled = [bool]$Wizard.CanGoBack }
        if ($null -ne $btnNext) { $btnNext.IsEnabled = [bool]$Wizard.CanGoNext }
        if ($null -ne $btnSubmit) { $btnSubmit.IsEnabled = [bool]$Wizard.CanSubmit }
        if ($null -ne $btnCancel) { $btnCancel.IsEnabled = $true }
        $txtLog = & $find 'TxtWizardLog'
        if ($null -ne $txtLog) {
            if (-not [string]::IsNullOrEmpty([string]$Wizard.LogText)) { $txtLog.Text = [string]$Wizard.LogText }
            $txtLog.ScrollToEnd()
        }
        $heading = $c['TxtWizardProgressHeading']; $pstate = $c['TxtWizardProgressState']
        if ($null -ne $heading -or $null -ne $pstate) {
            $h = ''; $s = ''
            if ($status -eq 'running') { $h = '正在执行任务'; $s = Add-BcWizardPersistenceNotice -Wizard $Wizard -Text '任务进行中：正在处理，请勿关闭窗口或断开设备。' }
            elseif ($status -eq 'pending_reboot') { $h = '任务完成，需要重启'; $s = Add-BcWizardPersistenceNotice -Wizard $Wizard -Text ([string]$Wizard.OutcomeText + ' 请重启电脑使配置生效。') }
            elseif ($status -eq 'succeeded') { $h = '任务已完成'; $s = Add-BcWizardPersistenceNotice -Wizard $Wizard -Text ([string]$Wizard.OutcomeText) }
            elseif ($status -eq 'failed') { $h = '任务失败'; $s = Add-BcWizardPersistenceNotice -Wizard $Wizard -Text ('任务失败：' + [string]$Wizard.OutcomeText) }
            if ($null -ne $heading) { $heading.Text = $h }
            if ($null -ne $pstate) { $pstate.Text = $s }
        }
        foreach ($pair in @(@('BtnWizardRetry', [bool]$Wizard.CanRetry), @('BtnWizardCleanup', [bool]$Wizard.CanCleanup), @('BtnWizardRebootNow', [bool]$Wizard.CanReboot), @('BtnWizardFinish', [bool]$Wizard.CanFinish))) {
            $b = $c[$pair[0]]
            if ($null -ne $b) { $b.IsEnabled = [bool]$pair[1] }
        }
        $logsBtn = $c['BtnWizardLogs']
        if ($null -ne $logsBtn) {
            $hasLog = ($null -ne $Wizard.Job -and -not [string]::IsNullOrWhiteSpace([string](Get-BcUiProp -Object $Wizard.Job -Name 'LogPath' -Default '')))
            $logsBtn.IsEnabled = ($hasLog -and $status -in @('pending_reboot', 'succeeded', 'failed'))
        }
    } finally {
        $Wizard.Syncing = $false
    }
}

function New-BcWizardDynamicControl {
    param([string]$Type, [string]$Name, [string]$Text, [string]$AutomationName, [string]$ToolTip, [int]$TabIndex, [double]$MarginTop = 8)
    $ctrl = New-Object ("System.Windows.Controls." + $Type)
    $ctrl.Name = $Name
    if ($Type -eq 'Button') { $ctrl.Content = $Text } else { $ctrl.Text = $Text }
    [System.Windows.Automation.AutomationProperties]::SetName($ctrl, $AutomationName)
    $ctrl.ToolTip = $ToolTip
    if ($Type -eq 'Button') { $ctrl.TabIndex = $TabIndex }
    $ctrl.Margin = New-Object System.Windows.Thickness(0, $MarginTop, 0, 0)
    if ($Type -eq 'TextBlock') { $ctrl.TextWrapping = [System.Windows.TextWrapping]::Wrap; $ctrl.IsEnabled = $true }
    return $ctrl
}

function Initialize-BcWizardDynamicControls {
    param($Window)
    if ($null -eq $Window) { return @{} }
    $existing = $Window.FindName('TxtWizardProgressState')
    if ($null -ne $existing) {
        $map = @{}
        $map['TxtWizardProgressState'] = $existing
        $map['TxtWizardProgressHeading'] = $Window.FindName('TxtWizardProgressHeading')
        foreach ($dn in @('BtnWizardRetry', 'BtnWizardCleanup', 'BtnWizardRebootNow', 'BtnWizardFinish', 'BtnWizardLogs')) { $map[$dn] = $Window.FindName($dn) }
        return $map
    }
    $page = $Window.FindName('WizardPageProgress')
    $grid = $null
    if ($page -is [System.Windows.Controls.Border]) { $grid = $page.Child }
    elseif ($page -is [System.Windows.Controls.Grid]) { $grid = $page }
    $map = @{}
    if ($null -eq $grid) { return $map }
    $row = New-Object System.Windows.Controls.RowDefinition
    $row.Height = [System.Windows.GridLength]::Auto
    [void]$grid.RowDefinitions.Add($row)
    $logBox = $Window.FindName('TxtWizardLog')
    if ($null -ne $logBox) { [System.Windows.Controls.Grid]::SetRow($logBox, 5) }
    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = New-Object System.Windows.Thickness(24, 8, 24, 8)
    [System.Windows.Controls.Grid]::SetRow($panel, 4)
    [void]$grid.Children.Add($panel)
    $heading = New-BcWizardDynamicControl -Type 'TextBlock' -Name 'TxtWizardProgressHeading' -Text '' -AutomationName '任务进度标题' -ToolTip '当前任务阶段标题' -TabIndex 0 -MarginTop 0
    $heading.FontSize = 16; $heading.FontWeight = [System.Windows.FontWeights]::SemiBold
    $pstate = New-BcWizardDynamicControl -Type 'TextBlock' -Name 'TxtWizardProgressState' -Text '' -AutomationName '任务进度状态' -ToolTip '当前任务结果与提示' -TabIndex 1
    [void]$panel.Children.Add($heading); [void]$panel.Children.Add($pstate)
    $buttons = New-Object System.Windows.Controls.WrapPanel
    $buttons.Margin = New-Object System.Windows.Thickness(0, 10, 0, 0)
    [void]$panel.Children.Add($buttons)
    $defs = @(
        @('BtnWizardRetry', '重试安装', '重试失败的安装任务', '对同一缓存盘和目标卷重新启动安装（保留缓存配置）', 2),
        @('BtnWizardCleanup', '清理失败现场', '清理安装失败后的残留', '卸载已安装的驱动并清理失败现场', 3),
        @('BtnWizardRebootNow', '立即重启', '立即重启电脑', '立即重启电脑使新的缓存配置生效', 4),
        @('BtnWizardFinish', '完成', '完成并关闭向导', '关闭向导弹窗，稍后可在主界面查看状态', 5),
        @('BtnWizardLogs', '打开日志', '打开任务日志位置', '在文件资源管理器中显示最近一次任务日志', 6)
    )
    foreach ($def in $defs) {
        $b = New-BcWizardDynamicControl -Type 'Button' -Name $def[0] -Text $def[1] -AutomationName $def[2] -ToolTip $def[3] -TabIndex ([int]$def[4]) -MarginTop 0
        $b.MinWidth = 112; $b.Padding = New-Object System.Windows.Thickness(12, 5, 12, 5); $b.Margin = New-Object System.Windows.Thickness(0, 0, 8, 0)
        $b.IsEnabled = $false
        [void]$buttons.Children.Add($b)
        $map[$def[0]] = $b
    }
    $map['TxtWizardProgressHeading'] = $heading
    $map['TxtWizardProgressState'] = $pstate
    return $map
}

function Attach-BcWizardWindow {
    param($Wizard, $Window)
    if ($null -eq $Wizard -or $null -eq $Window) { return }
    $script:BcWizardActiveDialog = $Wizard
    $Wizard.Window = $Window
    $Wizard.UiControls = Initialize-BcWizardDynamicControls -Window $Window
    $c = $Wizard.UiControls
    $find = { param($n) if ($c.ContainsKey($n) -and $null -ne $c[$n]) { return $c[$n] }; return $Window.FindName($n) }
    $Window.Title = [string]$Wizard.Title
    if ($Wizard.Mode -eq 'reconfigure') {
        try {
            $queue = New-Object System.Collections.Queue
            $queue.Enqueue($Window)
            while ($queue.Count -gt 0) {
                $node = $queue.Dequeue()
                if ($node -is [System.Windows.Controls.TextBlock]) {
                    if ($node.Text -eq '创建加速任务') { $node.Text = '重新配置缓存任务' }
                    elseif ($node.Text -like '*按步骤完成缓存盘与容量配置*') { $node.Text = '重新配置缓存容量与缓存盘，不会重新安装驱动' }
                }
                $count = [System.Windows.Media.VisualTreeHelper]::GetChildrenCount($node)
                for ($i = 0; $i -lt $count; $i++) { $queue.Enqueue([System.Windows.Media.VisualTreeHelper]::GetChild($node, $i)) }
            }
        } catch { }
    }
    $cmb = & $find 'CmbWizardTarget'
    if ($null -ne $cmb) {
        $cmb.Add_SelectionChanged({
            $w = $script:BcWizardActiveDialog
            if ($null -eq $w -or [bool]$w.Syncing) { return }
            $cb = $script:BcWizardActiveDialog.Window.FindName('CmbWizardTarget')
            if ($null -eq $cb -or $null -eq $cb.SelectedItem) { return }
            $tag = $cb.SelectedItem.Tag
            if ($null -eq $tag) { return }
            $letter = [string](Get-BcUiProp -Object $tag -Name 'DriveLetter' -Default '')
            if (-not [string]::IsNullOrWhiteSpace($letter)) { [void](Set-BcWizardTarget -Wizard $w -DriveLetter $letter) }
        })
    }
    $lst = & $find 'LstWizardCacheDisks'
    if ($null -ne $lst) {
        $lst.Add_SelectionChanged({
            $w = $script:BcWizardActiveDialog
            if ($null -eq $w -or [bool]$w.Syncing) { return }
            $lb = $script:BcWizardActiveDialog.Window.FindName('LstWizardCacheDisks')
            if ($null -eq $lb -or $null -eq $lb.SelectedItem) { return }
            $tag = $lb.SelectedItem.Tag
            if ($null -eq $tag) { return }
            [void](Set-BcWizardCacheDisk -Wizard $w -DiskNumber ([int](Get-BcUiProp -Object $tag -Name 'Number' -Default -1)))
        })
    }
    $txtCap = & $find 'TxtWizardCapacity'
    if ($null -ne $txtCap) {
        $txtCap.Add_TextChanged({
            $w = $script:BcWizardActiveDialog
            if ($null -eq $w -or [bool]$w.Syncing) { return }
            $tb = $script:BcWizardActiveDialog.Window.FindName('TxtWizardCapacity')
            if ($null -ne $tb) { [void](Set-BcWizardCapacityText -Wizard $w -Text ([string]$tb.Text)) }
        })
    }
    $slider = & $find 'SliderWizardCapacity'
    if ($null -ne $slider) {
        $slider.Add_ValueChanged({
            param($s, $e)
            $w = $script:BcWizardActiveDialog
            if ($null -eq $w -or [bool]$w.Syncing) { return }
            $sl = $script:BcWizardActiveDialog.Window.FindName('SliderWizardCapacity')
            if ($null -eq $sl) { return }
            $text = [string]::Format([System.Globalization.CultureInfo]::InvariantCulture, '{0:F2}', [double]$sl.Value)
            [void](Set-BcWizardCapacityText -Wizard $w -Text $text)
        })
    }
    $btnMax = & $find 'BtnWizardMax'
    if ($null -ne $btnMax) { $btnMax.Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { [void](Invoke-BcWizardMaxCapacity -Wizard $w) } }) }
    $chk = & $find 'ChkWipeConsent'
    if ($null -ne $chk) {
        $wipHandler = { param($s, $e) $w = $script:BcWizardActiveDialog; if ($null -eq $w -or [bool]$w.Syncing) { return }; $c = $script:BcWizardActiveDialog.Window.FindName('ChkWipeConsent'); if ($null -ne $c) { [void](Set-BcWizardWipeConsent -Wizard $w -Checked ([bool]$c.IsChecked)) } }
        $chk.Add_Checked($wipHandler); $chk.Add_Unchecked($wipHandler)
    }
    $btnNext = & $find 'BtnWizardNext'
    if ($null -ne $btnNext) { $btnNext.Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { [void](Invoke-BcWizardNext -Wizard $w) } }) }
    $btnBack = & $find 'BtnWizardBack'
    if ($null -ne $btnBack) { $btnBack.Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { [void](Invoke-BcWizardBack -Wizard $w) } }) }
    $btnSubmit = & $find 'BtnWizardSubmit'
    if ($null -ne $btnSubmit) { $btnSubmit.Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { [void](Invoke-BcWizardSubmit -Wizard $w) } }) }
    $btnCancel = & $find 'BtnWizardCancel'
    if ($null -ne $btnCancel) { $btnCancel.Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { Invoke-BcWizardCancelRequest -Wizard $w } }) }
    if ($null -ne $c['BtnWizardRetry']) { $c['BtnWizardRetry'].Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { [void](Invoke-BcWizardRetry -Wizard $w) } }) }
    if ($null -ne $c['BtnWizardCleanup']) { $c['BtnWizardCleanup'].Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { Invoke-BcWizardCleanup -Wizard $w } }) }
    if ($null -ne $c['BtnWizardRebootNow']) { $c['BtnWizardRebootNow'].Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { Invoke-BcWizardRebootNow -Wizard $w } }) }
    if ($null -ne $c['BtnWizardFinish']) { $c['BtnWizardFinish'].Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { Invoke-BcWizardFinish -Wizard $w } }) }
    if ($null -ne $c['BtnWizardLogs']) { $c['BtnWizardLogs'].Add_Click({ $w = $script:BcWizardActiveDialog; if ($null -ne $w) { Invoke-BcWizardOpenLogs -Wizard $w } }) }
    $Window.Add_Closing({
        param($s, $e)
        $w = $script:BcWizardActiveDialog
        if ($null -eq $w) { return }
        if (-not [bool]$w.CloseRequested) {
            Invoke-BcWizardCancelRequest -Wizard $w
            if (-not [bool]$w.CloseRequested) { $e.Cancel = $true }
        }
    })
    Update-BcWizardUi -Wizard $Wizard
}

function Invoke-BcWizardCancelRequest {
    param($Wizard)
    if ($null -eq $Wizard) { return }
    $Wizard.CancelRequested = $true
    if ($Wizard.Status -eq 'running') {
        $Wizard.ClosedWhileRunning = $true
        try {
            $owned = [string]$script:BcUiWizardOwnedJobId
            if ([string]::IsNullOrWhiteSpace([string]$Wizard.JobOwnedId) -or $owned -eq [string]$Wizard.JobOwnedId) {
                $script:BcUiWizardOwnedJobId = ''
            }
        } catch { }
    } else {
        $Wizard.Status = 'closed'
    }
    $Wizard.CloseRequested = $true
    $Wizard.AllowClose = $true
    Update-BcWizardUi -Wizard $Wizard
}

function Save-BcWizardChosenCapacity {
    param($Wizard)
    if ($null -eq $Wizard -or $null -eq $Wizard.CapacityState) { return $false }
    $bytes = [int64]0
    try { $bytes = [int64]$Wizard.CapacityState.DataBytes } catch { return $false }
    if ($bytes -le 0) { return $false }
    if ($null -ne $Wizard.Settings) { try { $Wizard.Settings.LastCapacityBytes = $bytes } catch { } }
    $source = Get-BcUiProp -Object $Wizard -Name 'SettingsSource' -Default $null
    if ($null -ne $source) { try { $source.LastCapacityBytes = $bytes } catch { } }
    $hook = Get-BcWizardHook -Name 'BcWizardPersistHandler'
    try {
        if ($null -ne $hook) { & $hook $Wizard.Settings }
        elseif (Get-Command Save-BcUiSettings -ErrorAction SilentlyContinue) { Save-BcUiSettings -Settings $Wizard.Settings }
        $Wizard.PersistError = ''
        $Wizard.PersistenceNotice = ''
        return $true
    } catch {
        $reason = [string]$_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($reason)) { $reason = '未知错误' }
        $Wizard.PersistError = $reason
        $Wizard.PersistenceNotice = ('容量偏好未能保存（' + $reason + '），本次任务继续。')
        if ($Wizard.Status -eq 'running') { $Wizard.OutcomeText = [string]$Wizard.PersistenceNotice }
        return $false
    }
}

function Add-BcWizardPersistenceNotice {
    param($Wizard, [string]$Text)
    $notice = ''
    if ($null -ne $Wizard) { $notice = [string](Get-BcUiProp -Object $Wizard -Name 'PersistenceNotice' -Default '') }
    if ([string]::IsNullOrWhiteSpace($notice)) { return $Text }
    if ([string]::IsNullOrWhiteSpace($Text)) { return $notice }
    if ($Text.IndexOf($notice, [System.StringComparison]::Ordinal) -ge 0) { return $Text }
    return ($Text + ' ' + $notice)
}

function Get-BcWizardSignedArguments {
    param($Wizard, [string[]]$Arguments)
    $oldVar = Get-Variable -Name 'PhysicalTestMode' -Scope Script -ErrorAction SilentlyContinue
    $old = $false
    if ($null -ne $oldVar) { $old = [bool]$oldVar.Value }
    try {
        $script:PhysicalTestMode = [bool]$Wizard.PhysicalTestMode
        return @(Add-BcTestSignedPhysicalArg -Arguments $Arguments)
    } finally {
        try { $script:PhysicalTestMode = $old } catch { }
    }
}

function Invoke-BcWizardSubmit {
    param($Wizard, [switch]$SkipFinalConfirm)
    if ($null -eq $Wizard) { return $false }
    if ($Wizard.Status -ne 'editing' -or $Wizard.Step -ne 3) { return $false }
    if (-not (Get-BcWizardComputedSubmit -Wizard $Wizard)) {
        if (-not [bool]$Wizard.WipeConsent) { $Wizard.ValidationError = '请先勾选“我已知晓并同意清空缓存盘”后再提交。' }
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $Wizard.ValidationError = ''
    $Wizard.FinalConfirmDeclined = $false
    $Wizard.ConsentDeclined = $false
    if (-not $SkipFinalConfirm) {
        $hook = Get-BcWizardHook -Name 'BcWizardFinalConfirmHandler'
        $answer = $false
        if ($null -ne $hook) {
            $answer = [bool](& $hook $Wizard)
        } else {
            $msg = "即将开始执行以下操作：`r`n`r`n" + (Get-BcWizardSummaryText -Wizard $Wizard) + "`r`n`r`n此操作会永久清空缓存盘上的所有数据，且可能格式化磁盘。是否继续？"
            $result = Show-BcMessageBox -Message $msg -Title '最终确认 - 机械盘加速' -Buttons 'YesNo' -Icon 'Warning'
            $answer = ([string]$result -eq 'Yes')
        }
        if (-not $answer) {
            $Wizard.FinalConfirmDeclined = $true
            $Wizard.CloseRequested = $false
            Update-BcWizardUi -Wizard $Wizard
            return $false
        }
    }
    $actionText = '创建加速任务'
    if ($Wizard.Mode -eq 'reconfigure') { $actionText = '重新配置缓存任务' }
    $consentHook = Get-BcWizardHook -Name 'BcWizardConsentHandler'
    $consented = $false
    if ($null -ne $consentHook) {
        $consented = [bool](& $consentHook $Wizard $actionText)
    } else {
        try { $consented = [bool](Confirm-BcTestSigningConsent -ActionText $actionText) } catch { $consented = $false }
    }
    if (-not $consented) {
        $Wizard.ConsentDeclined = $true
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    try {
        $args = @(Get-BcWizardInstallArgs -Mode $Wizard.Mode -CacheDiskNumber ([int]$Wizard.SelectedCacheDisk) -TargetDriveLetter ([string]$Wizard.SelectedTargetLetter) -CacheBytes ([int64]$Wizard.CapacityState.DataBytes))
        $args = @(Get-BcWizardSignedArguments -Wizard $Wizard -Arguments $args)
    } catch {
        $Wizard.ValidationError = ('无法构建任务参数：' + [string]$_.Exception.Message)
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $job = $null
    try {
        $starter = Get-BcWizardHook -Name 'BcWizardJobStarter'
        $jobKind = 'install'
        if ([string]$Wizard.Mode -eq 'reconfigure') { $jobKind = 'reconfigure' }
        if ($null -ne $starter) { $job = & $starter $jobKind $args }
        else { $job = Start-BcUiJob -Kind $jobKind -ScriptName 'install.ps1' -Arguments $args }
    } catch {
        $job = $null
        $Wizard.OutcomeText = ('启动任务失败：' + [string]$_.Exception.Message)
    }
    if ($null -eq $job) {
        $Wizard.Step = 4
        $Wizard.Status = 'failed'
        if ([string]::IsNullOrWhiteSpace([string]$Wizard.OutcomeText)) { $Wizard.OutcomeText = '无法启动安装任务，请稍后重试或查看日志。' }
        $Wizard.CompletionHandled = $true
        $Wizard.CanCleanup = $false
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $Wizard.Job = $job
    $Wizard.JobOwnedId = [string](Get-BcUiProp -Object $job -Name 'Id' -Default '')
    $Wizard.CompletionHandled = $false
    $Wizard.Step = 4
    $Wizard.Status = 'running'
    $Wizard.LastTail = ''
    $Wizard.OutcomeText = ''
    $Wizard.LogText = '正在启动任务，请稍候…'
    $script:BcUiWizardOwnedJobId = [string]$Wizard.JobOwnedId
    if ($null -eq (Get-Variable -Name 'ActiveJob' -Scope Script -ErrorAction SilentlyContinue)) { $script:ActiveJob = $job } elseif ($null -eq $script:ActiveJob) { $script:ActiveJob = $job }
    [void](Save-BcWizardChosenCapacity -Wizard $Wizard)
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Complete-BcWizardJob {
    param($Wizard, $Result)
    if ($null -eq $Wizard -or [bool]$Wizard.CompletionHandled) { return }
    $job = $Wizard.Job
    $res = $Result
    if ($null -eq $res -and $null -ne $job) {
        $async = Get-BcUiProp -Object $job -Name 'AsyncState' -Default $null
        if ($null -ne $async -and $async -is [System.Collections.IDictionary] -and $async.Contains('Result')) { $res = $async['Result'] }
    }
    $Wizard.CompletionHandled = $true
    $Wizard.LastResult = $res
    $completer = Get-BcWizardHook -Name 'BcWizardJobCompleter'
    if ($null -ne $completer) { & $completer $job $res }
    else {
        try { Complete-BcUiJob -Job $job -Result $res -NoMessageBox } catch { }
    }
    $ok = [bool](Get-BcUiProp -Object $res -Name 'ok' -Default $false)
    $msg = [string](Get-BcUiProp -Object $res -Name 'message' -Default '')
    $resultType = [string](Get-BcUiProp -Object $res -Name 'type' -Default '')
    $jobKind = ''
    if ($null -ne $job) { $jobKind = [string](Get-BcUiProp -Object $job -Name 'Kind' -Default '') }
    $logPath = ''
    if ($null -ne $job) { $logPath = [string](Get-BcUiProp -Object $job -Name 'LogPath' -Default '') }
    if ($ok) {
        $isReconfigure = ($Wizard.Mode -eq 'reconfigure' -or $resultType -eq 'reconfigure' -or $jobKind -eq 'reconfigure')
        $reboot = [bool](Get-BcUiProp -Object $res -Name 'rebootRequired' -Default $false)
        if ($isReconfigure -or $reboot -or $jobKind -eq 'retry_install') {
            $Wizard.Status = 'pending_reboot'
            if ([string]::IsNullOrWhiteSpace($msg)) {
                if ($isReconfigure) { $msg = '重新配置完成，重启电脑后生效。' } else { $msg = '安装完成，重启电脑后生效。' }
            }
            $Wizard.OutcomeText = $msg
        } else {
            $Wizard.Status = 'succeeded'
            if ([string]::IsNullOrWhiteSpace($msg)) { $msg = '操作已完成。' }
            $Wizard.OutcomeText = $msg
        }
    } else {
        $Wizard.Status = 'failed'
        if ([string]::IsNullOrWhiteSpace($msg)) { $msg = '任务失败，请查看日志。' }
        $Wizard.OutcomeText = $msg
        $Wizard.LastTail = [string]$Wizard.LogText
    }
    if ($Wizard.Status -eq 'failed' -and -not [string]::IsNullOrWhiteSpace($logPath) -and $Wizard.OutcomeText -notlike ('*' + $logPath + '*')) {
        $Wizard.OutcomeText = $Wizard.OutcomeText + (' 日志：' + $logPath)
    }
    $Wizard.OutcomeText = Add-BcWizardPersistenceNotice -Wizard $Wizard -Text ([string]$Wizard.OutcomeText)
    Update-BcWizardUi -Wizard $Wizard
}

function Invoke-BcWizardProgressTick {
    param($Wizard)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'running') { return $false }
    $job = $Wizard.Job
    if ($null -eq $job) { return $false }
    $async = Get-BcUiProp -Object $job -Name 'AsyncState' -Default $null
    if ($null -eq $async -and -not [bool]$Wizard.MonitorStarted) {
        $Wizard.MonitorStarted = $true
        try {
            if (Get-Command Start-BcJobMonitorAsync -ErrorAction SilentlyContinue) { Start-BcJobMonitorAsync -Job $job | Out-Null }
        } catch { }
        $async = Get-BcUiProp -Object $job -Name 'AsyncState' -Default $null
    }
    if ($null -eq $async -or -not ($async -is [System.Collections.IDictionary])) { return $false }
    $changed = $false
    if ($async.Contains('Tail')) {
        $tail = [string]$async['Tail']
        if ($tail -ne [string]$Wizard.LastTail) {
            $Wizard.LastTail = $tail
            if (-not [string]::IsNullOrEmpty($tail)) { $Wizard.LogText = $tail; $changed = $true }
        }
    }
    $done = $false
    if ($async.Contains('Done')) { $done = [bool]$async['Done'] }
    if ($done) {
        $res = $null
        if ($async.Contains('Result')) { $res = $async['Result'] }
        Complete-BcWizardJob -Wizard $Wizard -Result $res
        return $true
    }
    if ($changed) { Update-BcWizardUi -Wizard $Wizard }
    return $changed
}

function Invoke-BcWizardRetry {
    param($Wizard)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'failed') { return $false }
    $answer = $true
    $confirmHook = Get-BcWizardHook -Name 'BcWizardRetryConfirmHandler'
    if ($null -ne $confirmHook) { $answer = [bool](& $confirmHook $Wizard) }
    else {
        $r = Show-BcMessageBox -Message '上次任务失败。是否保留当前缓存盘与目标卷设置并重新尝试安装？' -Title '重试任务 - 机械盘加速' -Buttons 'YesNo' -Icon 'Warning'
        $answer = ([string]$r -eq 'Yes')
    }
    if (-not $answer) { return $false }
    $consentHook = Get-BcWizardHook -Name 'BcWizardConsentHandler'
    $consented = $false
    if ($null -ne $consentHook) { $consented = [bool](& $consentHook $Wizard '重试安装任务') }
    else { try { $consented = [bool](Confirm-BcTestSigningConsent -ActionText '重试安装任务') } catch { $consented = $false } }
    if (-not $consented) { $Wizard.ConsentDeclined = $true; Update-BcWizardUi -Wizard $Wizard; return $false }
    if ($null -eq $Wizard.SelectedCache -or $null -eq $Wizard.SelectedTarget) { return $false }
    try {
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $retryBytes = [int64]$Wizard.CapacityState.DataBytes
        $args = @('-CacheDiskNumber', [string]([int]$Wizard.SelectedCacheDisk).ToString($inv), '-TargetDriveLetter', [string]$Wizard.SelectedTargetLetter, '-CacheBytes', $retryBytes.ToString($inv))
        $args = @(Get-BcWizardSignedArguments -Wizard $Wizard -Arguments $args)
    } catch {
        $Wizard.OutcomeText = ('无法构建重试参数：' + [string]$_.Exception.Message)
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $job = $null
    try {
        $starter = Get-BcWizardHook -Name 'BcWizardJobStarter'
        if ($null -ne $starter) { $job = & $starter 'retry_install' $args }
        else { $job = Start-BcUiJob -Kind 'retry_install' -ScriptName 'install.ps1' -Arguments $args }
    } catch {
        $Wizard.OutcomeText = ('启动重试任务失败：' + [string]$_.Exception.Message)
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    if ($null -eq $job) {
        $Wizard.OutcomeText = '无法启动重试任务，请查看日志。'
        Update-BcWizardUi -Wizard $Wizard
        return $false
    }
    $Wizard.Job = $job
    $Wizard.JobOwnedId = [string](Get-BcUiProp -Object $job -Name 'Id' -Default '')
    $Wizard.CompletionHandled = $false
    $Wizard.MonitorStarted = $false
    $Wizard.Status = 'running'
    $Wizard.Step = 4
    $Wizard.OutcomeText = Add-BcWizardPersistenceNotice -Wizard $Wizard -Text ''
    $Wizard.LastTail = ''
    $Wizard.LogText = '正在重新启动任务，请稍候…'
    $script:BcUiWizardOwnedJobId = [string]$Wizard.JobOwnedId
    try { $script:ActiveJob = $job } catch { }
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Invoke-BcWizardCleanup {
    param($Wizard)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'failed') { return $false }
    $Wizard.CleanupRequested = $true
    $hook = Get-BcWizardHook -Name 'BcWizardCleanupHandler'
    if ($null -ne $hook) { & $hook $Wizard }
    else {
        try { if (Get-Command Invoke-BcUninstallFlow -ErrorAction SilentlyContinue) { Invoke-BcUninstallFlow } else { [void](Start-BcUiJob -Kind 'uninstall' -ScriptName 'uninstall.ps1' -Arguments @()) } } catch { }
    }
    $active = $null
    try { $active = $script:ActiveJob } catch { $active = $null }
    if ($null -ne $active -or $null -ne $hook) { $Wizard.CloseRequested = $true; $Wizard.AllowClose = $true; $Wizard.Status = 'closed' }
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Invoke-BcWizardRebootNow {
    param($Wizard)
    if ($null -eq $Wizard -or $Wizard.Status -ne 'pending_reboot') { return $false }
    $hook = Get-BcWizardHook -Name 'BcWizardRebootHandler'
    if ($null -ne $hook) { & $hook $Wizard }
    else { try { if (Get-Command Invoke-BcRebootNow -ErrorAction SilentlyContinue) { Invoke-BcRebootNow } } catch { } }
    $Wizard.RebootRequested = $true
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Invoke-BcWizardFinish {
    param($Wizard)
    if ($null -eq $Wizard -or ($Wizard.Status -ne 'pending_reboot' -and $Wizard.Status -ne 'succeeded')) { return $false }
    $Wizard.Status = 'closed'
    $Wizard.CloseRequested = $true
    $Wizard.AllowClose = $true
    if ($null -ne (Get-Command Request-BcUiRefresh -ErrorAction SilentlyContinue)) { try { Request-BcUiRefresh } catch { } }
    Update-BcWizardUi -Wizard $Wizard
    return $true
}

function Invoke-BcWizardOpenLogs {
    param($Wizard)
    if ($null -eq $Wizard -or $null -eq $Wizard.Job) { return $false }
    $logPath = [string](Get-BcUiProp -Object $Wizard.Job -Name 'LogPath' -Default '')
    $targetDir = ''
    if (-not [string]::IsNullOrWhiteSpace($logPath)) {
        try { $targetDir = [System.IO.Path]::GetDirectoryName($logPath) } catch { $targetDir = '' }
    }
    $hook = Get-BcWizardHook -Name 'BcOptionsProcessStartHandler'
    try {
        if ($null -ne $hook) {
            if (-not [string]::IsNullOrWhiteSpace($logPath)) { & $hook 'explorer.exe' ('/select,"' + $logPath + '"') }
            else { & $hook 'explorer.exe' $targetDir }
        } elseif (-not [string]::IsNullOrWhiteSpace($logPath)) {
            Start-Process -FilePath 'explorer.exe' -ArgumentList ('/select,"' + $logPath + '"')
        } else {
            Start-Process -FilePath 'explorer.exe' -ArgumentList $targetDir
        }
        return $true
    } catch { return $false }
}

function Invoke-BcWizardLogs {
    param($Wizard)
    return (Invoke-BcWizardOpenLogs -Wizard $Wizard)
}

function Get-BcWizardPlan {
    param($Wizard)
    if ($null -eq $Wizard) { return $null }
    $submitted = ($Wizard.Status -ne 'editing' -and $Wizard.Status -ne 'closed' -and $null -ne $Wizard.Job -or ($Wizard.Status -eq 'closed' -and $null -ne $Wizard.Job))
    if ($Wizard.Status -eq 'editing') { return $null }
    if ($null -eq $Wizard.SelectedTarget -or $null -eq $Wizard.SelectedCache -or $null -eq $Wizard.CapacityState) { return $null }
    if (-not [bool](Get-BcUiProp -Object $Wizard.CapacityState -Name 'Valid' -Default $false)) { return $null }
    $bytes = [int64](Get-BcUiProp -Object $Wizard.CapacityState -Name 'DataBytes' -Default 0)
    $jobId = ''
    if ($null -ne $Wizard.Job) { $jobId = [string](Get-BcUiProp -Object $Wizard.Job -Name 'Id' -Default '') }
    return [pscustomobject]@{
        Mode = [string]$Wizard.Mode
        TargetDriveLetter = [string]$Wizard.SelectedTargetLetter
        CacheDiskNumber = [int]$Wizard.SelectedCacheDisk
        CacheBytes = [int64]$bytes
        Layout = $Wizard.CapacityState.Layout
        Submitted = [bool]($Wizard.Status -ne 'closed' -or $null -ne $Wizard.Job)
        Status = [string]$Wizard.Status
        OutcomeText = [string]$Wizard.OutcomeText
        PersistenceNotice = [string]$Wizard.PersistenceNotice
        JobId = $jobId
        RebootRequired = ($Wizard.Status -eq 'pending_reboot')
    }
}

function Start-BcWizardXamlPreload {
    if ($null -ne $script:BcWizardXamlAsync) { return }
    $path = ''
    try { $path = Join-Path (Get-BcUiAppRoot) 'ui\wizard.xaml' } catch { $path = '' }
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    try {
        $ps = [powershell]::Create()
        [void]$ps.AddScript('param($p) [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)').AddArgument($path)
        $script:BcWizardXamlAsync = [pscustomobject]@{ PowerShell = $ps; Async = $ps.BeginInvoke(); Text = $null }
    } catch { $script:BcWizardXamlAsync = $null }
}

function Get-BcWizardXamlText {
    $cached = $script:BcWizardXamlText
    if (-not [string]::IsNullOrWhiteSpace([string]$cached)) { return [string]$cached }
    $a = $script:BcWizardXamlAsync
    if ($null -eq $a) { Start-BcWizardXamlPreload; return $null }
    try {
        if (-not $a.Async.IsCompleted) { return $null }
        $text = [string]($a.PowerShell.EndInvoke($a.Async) | Select-Object -First 1)
        $script:BcWizardXamlText = $text
        return $text
    } catch { $script:BcWizardXamlAsync = $null; return $null }
}

function Show-BcTaskWizardDialog {
    param(
        $OwnerWindow = $null,
        [string]$Mode = 'install',
        $Prefill = $null,
        $Snapshot = $null,
        $Settings = $null,
        [string]$AppRoot = '',
        [bool]$PhysicalTestMode = $false
    )
    if ($null -eq $Snapshot) { return $null }
    if ($null -ne $script:BcWizardActiveDialog -and $null -ne $script:BcWizardActiveDialog.Window -and $script:BcWizardActiveDialog.Status -ne 'closed') { return $null }
    $text = Get-BcWizardXamlText
    if ([string]::IsNullOrWhiteSpace([string]$text)) {
        $n = Get-BcWizardHook -Name 'BcWizardNotifyHandler'
        if ($null -ne $n) { & $n '向导界面资源正在加载，请稍后重试。' } else { try { [void](Show-BcMessageBox -Message '向导界面资源正在加载，请稍后重试。' -Title '机械盘加速') } catch { } }
        return $null
    }
    $win = $null
    try {
        Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
        Add-Type -AssemblyName PresentationCore -ErrorAction SilentlyContinue
        Add-Type -AssemblyName WindowsBase -ErrorAction SilentlyContinue
        $win = [System.Windows.Markup.XamlReader]::Parse([string]$text)
    } catch { $win = $null }
    if ($null -eq $win) { return $null }
    $wizard = Initialize-BcWizardModel -Mode $Mode -Window $win -Prefill $Prefill -Snapshot $Snapshot -Settings $Settings -AppRoot $AppRoot -PhysicalTestMode:$PhysicalTestMode
    Attach-BcWizardWindow -Wizard $wizard -Window $win
    if ($null -ne $OwnerWindow) { try { if ($OwnerWindow -is [System.Windows.Window]) { $win.Owner = $OwnerWindow } } catch { } }
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromMilliseconds(200)
    $timer.Add_Tick({
        $w = $script:BcWizardActiveDialog
        if ($null -eq $w) { return }
        if ($w.Status -eq 'running') { try { [void](Invoke-BcWizardProgressTick -Wizard $w) } catch { } }
        if ([bool]$w.CloseRequested -and $null -ne $w.Window) {
            $tm = $w.Window.Tag
            $w.Window.Close()
        }
    })
    $win.Tag = $timer
    $win.Add_Loaded({ param($s, $e) $ww = $script:BcWizardActiveDialog; if ($null -ne $ww -and $null -ne $ww.Window -and $null -ne $ww.Window.Tag) { $ww.Window.Tag.Start() } })
    try { [void]$win.ShowDialog() } catch { }
    try { $timer.Stop() } catch { }
    $plan = $null
    if ($wizard.Status -ne 'editing' -and $wizard.Status -ne 'closed') { $plan = Get-BcWizardPlan -Wizard $wizard }
    elseif ($wizard.Status -eq 'closed' -and $null -ne $wizard.Job) { $plan = Get-BcWizardPlan -Wizard $wizard }
    $wizard.Window = $null
    $wizard.Status = if ($null -ne $plan) { [string]$plan.Status } else { 'closed' }
    return $plan
}

function Register-BcTaskWizardDialog {
    $script:BcTaskWizardHandler = {
        param($ctx)
        $mode = [string](Get-BcUiProp -Object $ctx -Name 'Mode' -Default 'install')
        $prefill = Get-BcUiProp -Object $ctx -Name 'PrefillState' -Default $null
        if ($null -eq $prefill) { $prefill = Get-BcUiProp -Object $ctx -Name 'Prefill' -Default $null }
        $snapshot = Get-BcUiProp -Object $ctx -Name 'Snapshot' -Default $null
        $settings = Get-BcUiProp -Object $ctx -Name 'Settings' -Default $null
        if ($null -eq $settings -and $null -ne $script:BcUiSettings) { $settings = $script:BcUiSettings }
        $appRoot = [string](Get-BcUiProp -Object $ctx -Name 'AppRoot' -Default '')
        $flags = @{}
        if ([bool](Get-BcUiProp -Object $ctx -Name 'PhysicalTestMode' -Default $false)) { $flags['PhysicalTestMode'] = $true }
        return Show-BcTaskWizardDialog -OwnerWindow $script:UiWindow -Mode $mode -Prefill $prefill -Snapshot $snapshot -Settings $settings -AppRoot $appRoot @flags
    }
}
