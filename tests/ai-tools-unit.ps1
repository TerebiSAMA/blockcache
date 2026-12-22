# ai-tools-unit.ps1 - local regression checks for the public feedback helpers.
# Read-only for the product and GitHub: fake gh captures the reviewed body locally.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$report = Join-Path $root 'tools\ai-report.ps1'
$diagnose = Join-Path $root 'tools\ai-diagnose.ps1'
. (Join-Path $root 'tools\lib\ai-redact.ps1')

$script:failed = 0
function Check([bool]$Condition, [string]$Name) {
    if ($Condition) { Write-Host ('[PASS] ' + $Name) }
    else { Write-Host ('[FAIL] ' + $Name); $script:failed++ }
}
function Hide([string]$Text) { Protect-BcAiText -Text $Text }

# Credentials can contain spaces or quotes; common provider-specific names matter too.
$leaks = @(
    @{ Name = 'unquoted password phrase'; Forbidden = @('correct', 'horse', 'battery', 'staple'); Text = 'password=correct horse battery staple' },
    @{ Name = 'quoted password phrase'; Forbidden = @('alpha', 'beta', 'gamma', 'delta'); Text = 'password="alpha beta, gamma delta" tail' },
    @{ Name = 'client secret'; Forbidden = @('client_secret_value_123'); Text = 'client_secret=client_secret_value_123' },
    @{ Name = 'refresh token'; Forbidden = @('refresh_token_value_456'); Text = 'refresh_token=refresh_token_value_456' },
    @{ Name = 'AWS secret access key'; Forbidden = @('aws_secret_value_789'); Text = 'AWS_SECRET_ACCESS_KEY=aws_secret_value_789' },
    @{ Name = 'AWS access key id'; Forbidden = @('AKIAEXAMPLE123456789'); Text = 'AWS_ACCESS_KEY_ID=AKIAEXAMPLE123456789' },
    @{ Name = 'Azure storage AccountKey base64'; Forbidden = @('YWJjZGVmZ2hpamtsbW5vcA'); Text = 'AccountKey=YWJjZGVmZ2hpamtsbW5vcA==' },
    @{ Name = 'JSON credential field with spaces'; Forbidden = @('correct', 'horse', 'battery', 'staple'); Text = '{"user":"alice","password":"correct horse battery staple","role":"admin"}' },
    @{ Name = 'credential with escaped quote'; Forbidden = @('alpha', 'beta', 'gamma', 'delta'); Text = 'password="alpha \"beta\" gamma delta"' },
    @{ Name = 'query access token'; Forbidden = @('query_secret_value'); Text = 'https://example.test/cb?token=query_secret_value&page=2' }
)
foreach ($case in $leaks) {
    $safe = Hide $case.Text
    $leaked = @($case.Forbidden | Where-Object { $safe.Contains($_) })
    Check ($leaked.Count -eq 0) ('redacts ' + $case.Name)
}
$unc = 'Open \\fileserver\team share\reports private\budget final.txt now'
$safeUnc = Hide $unc
Check (-not ($safeUnc -match 'fileserver|team share|reports private|budget final')) 'redacts UNC path containing spaces'
Check ((Hide 'token count: 12') -eq 'token count: 12') 'keeps ordinary non-credential text'

$temp = Join-Path ([IO.Path]::GetTempPath()) ('bc-ai-unit-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp -Force | Out-Null
$oldPath = $env:PATH
$oldCaptureBody = $env:BC_TEST_CAPTURE_BODY
$oldCaptureArgs = $env:BC_TEST_CAPTURE_ARGS
$oldGhToken = $env:GH_TOKEN
$oldGithubToken = $env:GITHUB_TOKEN
$oldGhConfigDir = $env:GH_CONFIG_DIR
try {
    $draft = Join-Path $temp 'reviewed.md'
    $generated = @(& $report -Title 'Sentinel title' -Symptom 'ORIGINAL_SYMPTOM_SENTINEL' -OutputPath $draft -NoLogs 2>&1)
    Check ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $draft -PathType Leaf)) 'generates a local draft without submitting'
    $draftText = [IO.File]::ReadAllText($draft, [Text.Encoding]::UTF8)
    $firstLine = ($draftText -split "`r?`n")[0]
    Check ($firstLine.StartsWith('# ') -and $firstLine.Contains('[AI]') -and $firstLine.Contains('Sentinel title')) 'draft heading shows the complete issue title'

    $fakeDir = Join-Path $temp 'fake-bin'
    New-Item -ItemType Directory -Path $fakeDir -Force | Out-Null
    # The reporter searches for gh.exe first. A fake .ps1 does not hide a real installed gh.exe,
    # so compile a tiny stand-in executable, restrict PATH, and verify that it is the selected one
    # before any submission test runs. This test must never create a real public issue.
    $fakeExe = Join-Path $fakeDir 'gh.exe'
    $fakeSource = @'
using System;
using System.IO;
public static class FakeGh {
    public static int Main(string[] args) {
        string body = null;
        for (int i = 0; i + 1 < args.Length; i++) {
            if (args[i] == "--body-file") body = args[i + 1];
        }
        string captureBody = Environment.GetEnvironmentVariable("BC_TEST_CAPTURE_BODY");
        if (!String.IsNullOrEmpty(body) && !String.IsNullOrEmpty(captureBody) && File.Exists(body)) {
            File.Copy(body, captureBody, true);
        }
        string captureArgs = Environment.GetEnvironmentVariable("BC_TEST_CAPTURE_ARGS");
        if (!String.IsNullOrEmpty(captureArgs)) File.WriteAllText(captureArgs, String.Join("\n", args));
        Console.WriteLine("https://github.com/TerebiSAMA/blockcache/issues/999999");
        return 0;
    }
}
'@
    Add-Type -TypeDefinition $fakeSource -OutputAssembly $fakeExe -OutputType ConsoleApplication
    $captureBody = Join-Path $temp 'captured-body.md'
    $captureArgs = Join-Path $temp 'captured-args.txt'
    # Do not retain any real GitHub CLI location on PATH. System32 keeps the Windows PowerShell host usable.
    $env:PATH = $fakeDir + ';' + (Join-Path $env:SystemRoot 'System32')
    $env:GH_CONFIG_DIR = Join-Path $temp 'empty-gh-config'
    $env:BC_TEST_CAPTURE_BODY = $captureBody
    $env:BC_TEST_CAPTURE_ARGS = $captureArgs
    Remove-Item Env:\GH_TOKEN -ErrorAction SilentlyContinue
    Remove-Item Env:\GITHUB_TOKEN -ErrorAction SilentlyContinue
    $selectedGh = Get-Command 'gh.exe' -ErrorAction SilentlyContinue
    $selectedIsFake = ($null -ne $selectedGh) -and ([IO.Path]::GetFullPath($selectedGh.Source) -ieq [IO.Path]::GetFullPath($fakeExe))
    if (-not $selectedIsFake) { throw ('测试隔离失败：ai-report 会选中真实 gh 而不是假命令，已中止提交测试。source=' + $(if ($selectedGh) { $selectedGh.Source } else { 'none' })) }
    Check $selectedIsFake 'uses isolated fake gh.exe instead of any real GitHub CLI'
    Check (-not (Test-Path -LiteralPath $captureBody)) 'draft generation never invokes the submitter'

    # The reviewed file is deliberately edited after generation. Submission must send it byte-for-byte.
    $reviewedText = $draftText.Replace('ORIGINAL_SYMPTOM_SENTINEL', 'REVIEWED_BODY_SENTINEL')
    [IO.File]::WriteAllText($draft, $reviewedText, (New-Object Text.UTF8Encoding($false)))
    $reviewedHash = (Get-FileHash -LiteralPath $draft -Algorithm SHA256).Hash
    $submitted = @()
    $submissionThrew = $false
    try { $submitted = @(& $report -Submit -DraftPath $draft 2>&1) } catch { $submissionThrew = $true }
    Check (-not $submissionThrew -and $LASTEXITCODE -eq 0 -and (($submitted -join "`n") -match 'SUBMITTED_URL=https://github\.com/TerebiSAMA/blockcache/issues/999999')) 'submits the reviewed draft through gh'
    Check ((Test-Path -LiteralPath $captureBody -PathType Leaf) -and ((Get-FileHash -LiteralPath $captureBody -Algorithm SHA256).Hash -eq $reviewedHash)) 'submitted body is byte-for-byte the reviewed file'
    $keptEdit = $false
    if (Test-Path -LiteralPath $captureBody -PathType Leaf) {
        $keptEdit = (Get-Content -LiteralPath $captureBody -Raw -Encoding UTF8).Contains('REVIEWED_BODY_SENTINEL')
    }
    Check $keptEdit 'submitted body keeps the reviewer edit'

    Remove-Item -LiteralPath $captureBody -ErrorAction SilentlyContinue
    $rejected = $false
    try { $null = & $report -Title 'No review' -Symptom 'Must not submit' -NoLogs -Submit 2>&1; if ($LASTEXITCODE -ne 0) { $rejected = $true } }
    catch { $rejected = $true }
    Check ($rejected -and -not (Test-Path -LiteralPath $captureBody)) 'refuses fresh unreviewed submission'

    $notDraft = Join-Path $temp 'not-a-draft.txt'
    [IO.File]::WriteAllText($notDraft, 'arbitrary private text', (New-Object Text.UTF8Encoding($false)))
    $rejected = $false
    try { $null = & $report -Submit -DraftPath $notDraft 2>&1; if ($LASTEXITCODE -ne 0) { $rejected = $true } }
    catch { $rejected = $true }
    Check ($rejected -and -not (Test-Path -LiteralPath $captureBody)) 'refuses a file that is not a generated report draft'

    # Diagnostic staging: a tiny dummy file lets us test hash reporting without touching the real driver.
    $diagRoot = Join-Path $temp 'diag-stage'
    New-Item -ItemType Directory -Path (Join-Path $diagRoot 'tools\lib'), (Join-Path $diagRoot 'app\driver') -Force | Out-Null
    Copy-Item -LiteralPath $diagnose -Destination (Join-Path $diagRoot 'tools\ai-diagnose.ps1')
    Copy-Item -LiteralPath (Join-Path $root 'tools\lib\ai-redact.ps1') -Destination (Join-Path $diagRoot 'tools\lib\ai-redact.ps1')
    $dummy = Join-Path $diagRoot 'app\driver\blockcache.sys'
    [IO.File]::WriteAllText($dummy, 'diagnostic hash fixture', (New-Object Text.UTF8Encoding($false)))
    $dummyHash = (Get-FileHash -LiteralPath $dummy -Algorithm SHA256).Hash
    # Deliberately wrong expected value: seeing the actual fixture hash proves it was computed, not echoed.
    $versionText = ("driver_sha256=" + ('0' * 64) + "`nversion=test-fixture`n")
    [IO.File]::WriteAllText((Join-Path $diagRoot 'app\driver\VERSION.txt'), $versionText, (New-Object Text.UTF8Encoding($false)))
    $diagText = (@(& (Join-Path $diagRoot 'tools\ai-diagnose.ps1') -NoLogs 2>&1) | Out-String)
    Check ($diagText.Contains($dummyHash)) 'diagnostic prints actual bundled driver hash'
    Check ($diagText.Contains('随包与已安装驱动哈希')) 'diagnostic compares bundled and installed driver hashes'
} finally {
    $env:PATH = $oldPath
    if ($null -eq $oldCaptureBody) { Remove-Item Env:\BC_TEST_CAPTURE_BODY -ErrorAction SilentlyContinue } else { $env:BC_TEST_CAPTURE_BODY = $oldCaptureBody }
    if ($null -eq $oldCaptureArgs) { Remove-Item Env:\BC_TEST_CAPTURE_ARGS -ErrorAction SilentlyContinue } else { $env:BC_TEST_CAPTURE_ARGS = $oldCaptureArgs }
    if ($null -eq $oldGhToken) { Remove-Item Env:\GH_TOKEN -ErrorAction SilentlyContinue } else { $env:GH_TOKEN = $oldGhToken }
    if ($null -eq $oldGithubToken) { Remove-Item Env:\GITHUB_TOKEN -ErrorAction SilentlyContinue } else { $env:GITHUB_TOKEN = $oldGithubToken }
    if ($null -eq $oldGhConfigDir) { Remove-Item Env:\GH_CONFIG_DIR -ErrorAction SilentlyContinue } else { $env:GH_CONFIG_DIR = $oldGhConfigDir }
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed -gt 0) { Write-Host ("FAILED: $($script:failed) checks"); exit 1 }
Write-Host 'ALL_AI_TOOL_CHECKS_PASSED'
exit 0
