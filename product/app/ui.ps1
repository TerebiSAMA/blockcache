[CmdletBinding()]
param([switch]$Elevated)

# BlockCache UI entry (Task 4): elevation / mutex / logging / WPF bootstrap only.
# All presentation, action routing and job logic lives in the UI application library.

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml

$AppDir = $PSScriptRoot
$script:AppDir = $AppDir
. (Join-Path $AppDir 'lib\common.ps1')
. (Join-Path $AppDir 'lib\disks.ps1')
. (Join-Path $AppDir 'lib\resize.ps1')
. (Join-Path $AppDir 'lib\driverctl.ps1')
. (Join-Path $AppDir 'lib\ui-model.ps1')
. (Join-Path $AppDir 'lib\ui-state.ps1')
. (Join-Path $AppDir 'lib\ui-xaml.ps1')
. (Join-Path $AppDir 'lib\ui-charts.ps1')
. (Join-Path $AppDir 'lib\ui-sampler.ps1')
. (Join-Path $AppDir 'lib\ui-app.ps1')
. (Join-Path $AppDir 'lib\ui-wizard.ps1')
. (Join-Path $AppDir 'lib\ui-options.ps1')

if (-not $Elevated -and -not (Test-BcAdministrator)) {
    try {
        $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arg = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "' + $PSCommandPath + '" -Elevated'
        Start-Process -FilePath $psExe -ArgumentList $arg -Verb RunAs -WindowStyle Hidden -ErrorAction Stop | Out-Null
    } catch {
        try {
            $denyMsg = '需要管理员权限才能打开机械盘加速。' + [Environment]::NewLine + $_.Exception.Message
            [void][System.Windows.MessageBox]::Show($denyMsg, '机械盘加速', 'OK', 'Warning')
        } catch { }
    }
    exit 0
}

Initialize-BcDirectories
$logPath = Start-BcLog -Name 'ui'
$script:UiLogPath = $logPath
Write-BcLog ("ui start elevated=$Elevated pid=$PID path=$PSCommandPath")

$script:IsVm = Get-BcIsHyperV
$script:TestMode = $false
try {
    $packageDrv = Join-Path $AppDir 'driver\blockcache.sys'
    $packageCer = Join-Path $AppDir 'driver\blockcache-test.cer'
    if (Test-Path -LiteralPath $packageDrv) {
        $script:TestMode = Get-BcDriverIsTestSigned -DriverPath $packageDrv -CertPath $packageCer
    }
} catch {
    Write-BcLog ("test-mode detection failed: " + $_.Exception.Message)
    $script:TestMode = $false
}
$script:PhysicalTestMode = ($script:TestMode -and -not $script:IsVm)
$script:WriteBlocked = $false
Write-BcLog ("gate: isVm=$($script:IsVm) testMode=$($script:TestMode) physicalTestMode=$($script:PhysicalTestMode) testSigningActive=$(Test-BcTestSigningActive)")

$script:UiMutex = $null
$created = $false
try {
    $script:UiMutex = New-Object System.Threading.Mutex($true, 'Global\BlockCacheUi', [ref]$created)
} catch {
    Write-BcLog ("mutex create failed: " + $_.Exception.Message)
    $created = $true
}
if (-not $created) {
    # The running instance may be hidden in the tray: ask it to restore its window.
    try {
        $activateEv = [System.Threading.EventWaitHandle]::OpenExisting('Global\BlockCacheUiActivate')
        try { [void]$activateEv.Set() } finally { $activateEv.Dispose() }
        Write-BcLog 'another UI instance is already running; signaled activation; exit'
    } catch {
        Write-BcLog ("another UI instance is already running; activation signal failed: " + $_.Exception.Message)
    }
    try { if ($null -ne $script:UiMutex) { $script:UiMutex.Dispose() } } catch { }
    exit 0
}

$exitCode = 0
try {
    Initialize-BcWpfApplication -StylesPath (Join-Path $AppDir 'ui\styles.xaml')
    $window = Read-BcXamlFile -Path (Join-Path $AppDir 'ui\main.xaml')
    $script:Window = $window
    $script:UiWindow = $window
    $script:UiLogPath = $logPath
    Write-BcLog ("ui window created; log=" + $logPath)
    Start-BcUiApp -Window $window
} catch {
    $exitCode = 1
    $fatalMsg = ''
    try { $fatalMsg = [string]$_.Exception.Message } catch { $fatalMsg = [string]$_ }
    try { Write-BcLog ("ui fatal: " + $fatalMsg) } catch { }
    try {
        $full = '机械盘加速界面启动失败：' + [Environment]::NewLine + $fatalMsg + [Environment]::NewLine + '日志：' + $logPath
        [void][System.Windows.MessageBox]::Show($full, '机械盘加速 - 错误', 'OK', 'Error')
    } catch { }
} finally {
    try { if ($null -ne $script:UiMutex) { [void]$script:UiMutex.ReleaseMutex() } } catch { }
    try { if ($null -ne $script:UiMutex) { $script:UiMutex.Dispose() } } catch { }
    try { Write-BcLog 'ui exit' } catch { }
}
if ($exitCode -ne 0) { exit 1 }
exit 0
