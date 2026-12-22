# ai-report.ps1 — 为 BlockCache 生成可公开提交的结构化 Issue，并可在机主审阅后提交给仓库维护者。
# 默认只写草稿到本机临时目录，不联网、不发布。提交必须用 -Submit -DraftPath 指定已经审阅的草稿文件，原样发送；不会重新采集或改写正文。
# 本脚本属于用户侧工具：不会安装、停止或修改缓存驱动。Windows PowerShell 5.1+ / PowerShell 7 可用。

[CmdletBinding(DefaultParameterSetName = 'CreateDraft')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'CreateDraft')][string]$Title,
    [Parameter(Mandatory = $true, ParameterSetName = 'CreateDraft')][string]$Symptom,
    [Parameter(ParameterSetName = 'CreateDraft')][string]$Steps = '',
    [Parameter(ParameterSetName = 'CreateDraft')][string]$Expected = '',
    [Parameter(ParameterSetName = 'CreateDraft')][string]$Tried = '',
    [Parameter(ParameterSetName = 'CreateDraft')][ValidateSet('bug', 'compatibility', 'suggestion', 'other')][string]$Kind = 'bug',
    [Parameter(ParameterSetName = 'CreateDraft')][string]$OutputPath = '',
    [Parameter(ParameterSetName = 'CreateDraft')][switch]$NoLogs,
    [Parameter(Mandatory = $true, ParameterSetName = 'SubmitReviewed')][string]$DraftPath,
    [Parameter(Mandatory = $true, ParameterSetName = 'SubmitReviewed')][switch]$Submit
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\ai-redact.ps1')

$repo = 'TerebiSAMA/blockcache'
$kindNames = @{ bug = '故障'; compatibility = '兼容性'; suggestion = '建议'; other = '其他' }
$issueMarker = '[用户反馈][AI]'

function Format-PublicText([AllowNull()][string]$Value, [int]$MaxLength, [switch]$OneLine) {
    if ([string]::IsNullOrEmpty($Value)) { return '' }
    $clean = Protect-BcAiText -Text $Value
    $clean = $clean.Replace("`r`n", "`n").Replace("`r", "`n")
    if ($OneLine) {
        $clean = ($clean -replace '\s+', ' ').Trim()
    } else {
        $clean = ($clean -replace "`n{4,}", "`n`n`n").Trim()
    }
    if ($clean.Length -gt $MaxLength) { $clean = $clean.Substring(0, $MaxLength) + '…（内容过长，已截断）' }
    return $clean
}

$cleanTitle = Format-PublicText $Title 140 -OneLine
$cleanSymptom = Format-PublicText $Symptom 6000
$cleanSteps = Format-PublicText $Steps 4000
$cleanExpected = Format-PublicText $Expected 1200
$cleanTried = Format-PublicText $Tried 2500

$draftFooterMarker = '提交工具：BlockCache ai-report.ps1'
if ($PSCmdlet.ParameterSetName -eq 'SubmitReviewed') {
    # 发布只发送机主已审阅的指定文件：不重新格式化、不重新采集，也不覆盖它。
    if ([string]::IsNullOrWhiteSpace($DraftPath)) { throw 'DraftPath 不能为空：请指定已经审阅的草稿文件。' }
    if ([IO.Path]::IsPathRooted($DraftPath)) { $fullPath = [IO.Path]::GetFullPath($DraftPath) }
    else { $fullPath = [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $DraftPath)) }
    if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) { throw ('找不到已审阅的草稿：' + $fullPath) }
    $body = [IO.File]::ReadAllText($fullPath, [Text.Encoding]::UTF8)
    if (-not $body.Contains($draftFooterMarker)) { throw '指定文件不是 ai-report.ps1 生成的反馈草稿，拒绝提交。' }
    $firstLine = (($body -split "`r?`n", 2)[0]).TrimStart([char]0xFEFF)
    if ($firstLine -notmatch '^# (\[用户反馈\]\[AI\]\[[^\]]+\] .+)$') { throw '草稿首行缺少完整的反馈标题；请保留生成的标题格式并重新审阅。' }
    $issueTitle = $Matches[1].Trim()
    if ($issueTitle.Length -gt 230) { throw '草稿标题超过 230 个字符；请先缩短并重新审阅。' }
    Write-Output ('DRAFT=' + $fullPath)
    Write-Output ('TITLE=' + $issueTitle)
    Write-Output ('REPO=' + $repo)
} else {
    if ([string]::IsNullOrWhiteSpace($cleanTitle)) { throw 'Title 不能为空（只包含空白或被脱敏替换后仍须有可读标题）。' }
    if ([string]::IsNullOrWhiteSpace($cleanSymptom)) { throw 'Symptom 不能为空：请写清实际现象、报错文本和发生时间/操作。' }

    $kindName = $kindNames[$Kind]
    $issueTitle = $issueMarker + '[' + $kindName + '] ' + $cleanTitle
    if ($issueTitle.Length -gt 230) { $issueTitle = $issueTitle.Substring(0, 230) }

    # 调用只读诊断并收集输出；诊断失败也保留用户描述，绝不假装采集成功。
    $diagText = ''
    try {
        $diagPath = Join-Path $PSScriptRoot 'ai-diagnose.ps1'
        # Windows PowerShell 5.1 的数组 splatting 不会把 '-NoLogs' 当具名开关；用具名参数表。
        $diagParams = @{}
        if ($NoLogs) { $diagParams['NoLogs'] = $true }
        $diagLines = @(& $diagPath @diagParams)
        $diagText = (($diagLines | ForEach-Object { [string]$_ }) -join "`n").Trim()
        if ([string]::IsNullOrWhiteSpace($diagText)) { $diagText = '（诊断脚本没有返回内容，请手动补充系统版本和错误截图。）' }
    } catch {
        $diagText = '（自动诊断执行失败：' + (Protect-BcAiText -Text ([string]$_.Exception.Message)) + '。请手动补充 Windows 版本、错误文本和复现步骤。）'
    }

    # 用 List 逐行组装；不要把带字符串拼接的逗号表达式塞进 @(...)，PowerShell 的运算符优先级会把它折成单个字符串并丢失分段换行。
    $bodyLines = New-Object 'System.Collections.Generic.List[string]'
    # 标题行就是最终将提交的完整 Issue 标题，审阅者可在同一份草稿里同时核对标题和正文。
    [void]$bodyLines.Add('# ' + $issueTitle)
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('> 这是一条通过 BlockCache 的 AI 反馈工具整理的公开 Issue。提交者已授权公开；请维护者按标题前缀 [' + $issueMarker + '] 筛选 AI 协助提交的反馈。')
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('## 反馈类型')
    [void]$bodyLines.Add($kindName)
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('## 实际现象或建议')
    [void]$bodyLines.Add($cleanSymptom)
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('## 复现步骤')
    [void]$bodyLines.Add($(if ($cleanSteps) { $cleanSteps } else { '未提供（可由维护者按现象继续询问）。' }))
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('## 期望结果')
    [void]$bodyLines.Add($(if ($cleanExpected) { $cleanExpected } else { '未提供。' }))
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('## 已尝试的排查或修改')
    [void]$bodyLines.Add($(if ($cleanTried) { $cleanTried } else { '未提供。' }))
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('---')
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add($diagText)
    [void]$bodyLines.Add('')
    [void]$bodyLines.Add('---')
    [void]$bodyLines.Add($draftFooterMarker + '（反馈正文与环境快照已做自动脱敏，仍建议人工复核）。')
    $body = [string]::Join("`n", $bodyLines.ToArray()) + "`n"

    if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        $dir = Join-Path ([IO.Path]::GetTempPath()) 'BlockCache-feedback'
        $stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss', [Globalization.CultureInfo]::InvariantCulture)
        $fullPath = Join-Path $dir ('blockcache-issue-' + $stamp + '.md')
    } elseif ([IO.Path]::IsPathRooted($OutputPath)) {
        $fullPath = [IO.Path]::GetFullPath($OutputPath)
    } else {
        $fullPath = [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $OutputPath))
    }
    $parentDir = Split-Path -Parent $fullPath
    if (-not (Test-Path -LiteralPath $parentDir -PathType Container)) { New-Item -ItemType Directory -Path $parentDir -Force | Out-Null }
    [IO.File]::WriteAllText($fullPath, $body, (New-Object Text.UTF8Encoding($false)))

    Write-Output ('DRAFT=' + $fullPath)
    Write-Output ('TITLE=' + $issueTitle)
    Write-Output ('REPO=' + $repo)
    Write-Output '仅生成草稿，未发布到网络。请先复核标题和正文；获准公开后，用 -Submit -DraftPath 原样提交这份草稿（不要用原参数重新生成后直接提交）。'
    exit 0
}

$submittedUrl = ''
$failureNotes = New-Object 'System.Collections.Generic.List[string]'

# 首选 GitHub CLI：使用用户自己的 gh 登录态，不读取/打印令牌。
$gh = Get-Command 'gh.exe' -ErrorAction SilentlyContinue
if ($null -eq $gh) { $gh = Get-Command 'gh' -ErrorAction SilentlyContinue }
if ($null -ne $gh) {
    $oldPrompt = $env:GH_PROMPT_DISABLED
    try {
        $env:GH_PROMPT_DISABLED = '1'
        $ghOutput = @(& $gh.Source issue create --repo $repo --title $issueTitle --body-file $fullPath 2>&1)
        $ghCode = $LASTEXITCODE
        $ghText = (($ghOutput | ForEach-Object { [string]$_ }) -join "`n")
        if ($ghCode -eq 0 -and $ghText -match 'https://github\.com/[^/\s]+/[^/\s]+/issues/\d+') {
            $submittedUrl = $Matches[0]
        } else {
            [void]$failureNotes.Add('GitHub CLI 未能提交（可能尚未登录、缺少权限或网络不可用）。')
        }
    } catch {
        [void]$failureNotes.Add('GitHub CLI 调用失败：' + (Protect-BcAiText -Text ([string]$_.Exception.Message)))
    } finally {
        if ($null -eq $oldPrompt) { Remove-Item Env:\GH_PROMPT_DISABLED -ErrorAction SilentlyContinue } else { $env:GH_PROMPT_DISABLED = $oldPrompt }
    }
} else {
    [void]$failureNotes.Add('未安装 GitHub CLI。')
}

# 备选：调用者自己提供的 GH_TOKEN / GITHUB_TOKEN，经 GitHub REST API 创建 Issue。仅从环境变量读取。
if (-not $submittedUrl) {
    $token = $env:GH_TOKEN
    if ([string]::IsNullOrWhiteSpace($token)) { $token = $env:GITHUB_TOKEN }
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        try {
            try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
            $payload = @{ title = $issueTitle; body = $body } | ConvertTo-Json -Depth 4 -Compress
            $payloadBytes = [Text.Encoding]::UTF8.GetBytes($payload)
            $headers = @{
                Authorization = 'Bearer ' + $token
                Accept = 'application/vnd.github+json'
                'X-GitHub-Api-Version' = '2022-11-28'
                'User-Agent' = 'BlockCache-ai-report'
            }
            $response = Invoke-RestMethod -Method Post -Uri ('https://api.github.com/repos/' + $repo + '/issues') -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $payloadBytes -ErrorAction Stop
            if ($null -ne $response -and [string]$response.html_url -match '^https://github\.com/[^/\s]+/[^/\s]+/issues/\d+$') { $submittedUrl = [string]$response.html_url }
            else { [void]$failureNotes.Add('GitHub API 返回成功但没有可识别的 Issue 链接。') }
        } catch {
            [void]$failureNotes.Add('GitHub API 提交失败：' + (Protect-BcAiText -Text ([string]$_.Exception.Message)))
        }
    } else {
        [void]$failureNotes.Add('未在环境中找到 GH_TOKEN 或 GITHUB_TOKEN。')
    }
}

if ($submittedUrl) {
    Write-Output ('SUBMITTED_URL=' + $submittedUrl)
    Write-Output '已提交为公开 GitHub Issue，维护者将按仓库通知设置收到提醒。'
    exit 0
}

Write-Output '提交未完成；草稿已保留在上面的 DRAFT 路径，没有丢失。'
foreach ($note in $failureNotes) { Write-Output ('- ' + $note) }
Write-Output '请让用户在浏览器登录 GitHub 后手动粘贴草稿，或自行安装/登录 gh（gh auth login），或用仅授权本仓库 issues:write 的凭据设置 GH_TOKEN 后重试 -Submit。不要把令牌粘贴到聊天、Issue 或代码里。'
exit 1
