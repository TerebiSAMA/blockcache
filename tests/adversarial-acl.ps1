# adversarial-acl.ps1 - check whether a non-admin standard user can open the control device
$ErrorActionPreference = 'Continue'
$probe = @'
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class AclProbe {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern IntPtr CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(IntPtr h, uint code, byte[] inBuf, int inLen, byte[] outBuf, int outLen, out int ret, IntPtr ov);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);
    public static string Run() {
        IntPtr h = CreateFileW(@"\\.\BlockCacheCtrl", 0xC0000000u, 0, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h == new IntPtr(-1)) return "OPEN_FAIL err=" + Marshal.GetLastWin32Error();
        int ret; byte[] outb = new byte[4];
        bool ok = DeviceIoControl(h, (0x22u << 16) | (6u << 2), null, 0, outb, 4, out ret, IntPtr.Zero);
        int err = ok ? 0 : Marshal.GetLastWin32Error();
        int ver = ok ? BitConverter.ToInt32(outb, 0) : 0;
        CloseHandle(h);
        return string.Format("OPEN_OK ioctl={0} err={1} version=0x{2:X8}", ok, err, ver);
    }
}
"@
[AclProbe]::Run() | Set-Content 'C:\Users\Public\bc-acl-result.txt' -Encoding ASCII
'@
Set-Content -Path 'C:\bc\adv-acl-probe.ps1' -Value $probe -Encoding ASCII
Remove-Item 'C:\Users\Public\bc-acl-result.txt' -ErrorAction SilentlyContinue
$user = 'bcstd'
$pass = 'BcAdv!2026'
& net.exe user $user /delete 2>$null | Out-Null
$out = & net.exe user $user $pass /add 2>&1 | Out-String
"add user: " + ($out.Trim())
$task = 'bc-acl-probe'
& schtasks.exe /delete /tn $task /f 2>$null | Out-Null
$sid = (New-Object System.Security.Principal.NTAccount($user)).Translate([System.Security.Principal.SecurityIdentifier]).Value
$before = 'C:\bc\secpol-before.inf'
$add = 'C:\bc\secpol-add.inf'
& secedit.exe /export /cfg $before /areas USER_RIGHTS 2>&1 | Out-Null
$txt = Get-Content -Raw $before
if ($txt -match '(?m)^SeBatchLogonRight\s*=.*$') {
    $txt = [regex]::Replace($txt, '(?m)^SeBatchLogonRight\s*=.*$', "SeBatchLogonRight = *$sid")
} else {
    $txt += "`r`nSeBatchLogonRight = *$sid`r`n"
}
Set-Content -Path $add -Value $txt -Encoding Unicode
& secedit.exe /configure /db 'C:\bc\secedit.sdb' /cfg $add /areas USER_RIGHTS 2>&1 | Out-Null
"granted batch logon to $sid"
$tr = 'powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\bc\adv-acl-probe.ps1'
$c = & schtasks.exe /create /tn $task /tr $tr /sc once /st 23:59 /ru "$env:COMPUTERNAME\$user" /rp $pass /rl LIMITED /f 2>&1 | Out-String
"create: " + (($c -replace "`r?`n",' ') -replace '\s+',' ')
$r = & schtasks.exe /run /tn $task 2>&1 | Out-String
"run: " + (($r -replace "`r?`n",' ') -replace '\s+',' ')
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 500
    if (Test-Path 'C:\Users\Public\bc-acl-result.txt') { break }
}
$q = & schtasks.exe /query /tn $task /v /fo LIST 2>&1 | Out-String
$q -split "`r?`n" | Where-Object { $_ -match 'Status|Last Run Result|Last Result|状态|结果|Logon Mode|Run As User' } | ForEach-Object { "Q: " + $_.Trim() }
if (Test-Path 'C:\Users\Public\bc-acl-result.txt') {
    "RESULT " + (Get-Content 'C:\Users\Public\bc-acl-result.txt' -Raw).Trim()
} else {
    "RESULT no-output"
}
& schtasks.exe /delete /tn $task /f 2>$null | Out-Null
& net.exe user $user /delete 2>$null | Out-Null
& secedit.exe /configure /db 'C:\bc\secedit.sdb' /cfg $before /areas USER_RIGHTS 2>&1 | Out-Null
"rights restored"
