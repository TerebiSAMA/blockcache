# ai-redact.ps1 — 公开 Issue 文本脱敏（兼容 Windows PowerShell 5.1）。
# 只做文本变换，不读取文件、不联网、不修改系统。宁可多隐去，也不把隐私发到公开仓库。

function Protect-BcAiText {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowNull()]
        [string]$Text
    )

    if ([string]::IsNullOrEmpty($Text)) { return '' }
    $s = $Text

    # 先替换当前机器已知的账户/主机/配置目录，避免用户名或计算机名混入公开文本。
    $known = @($env:USERPROFILE, $env:APPDATA, $env:LOCALAPPDATA, $env:TEMP, $env:TMP,
               $env:USERNAME, $env:COMPUTERNAME, $env:HOME) |
             Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and $_.Length -ge 3 } |
             Sort-Object Length -Descending -Unique
    foreach ($value in $known) {
        $escaped = [regex]::Escape([string]$value)
        $pattern = '(?<![A-Za-z0-9_])' + $escaped + '(?![A-Za-z0-9_])'
        $s = [regex]::Replace($s, $pattern, '<本机信息>', [Text.RegularExpressions.RegexOptions]::IgnoreCase)
    }

    # 去掉终端控制字符，保留普通换行与制表符供描述正文使用。
    $s = [regex]::Replace($s, '[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]', '')

    $rules = @(
        @{ Pattern = '(?is)-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?-----END [A-Z0-9 ]*PRIVATE KEY-----'; Replacement = '<私钥已隐去>' },
        @{ Pattern = '(?i)\bgithub_pat_[A-Za-z0-9_]{20,}\b'; Replacement = '<GitHub令牌>' },
        @{ Pattern = '(?i)\bgh[pousr]_[A-Za-z0-9]{20,}\b'; Replacement = '<GitHub令牌>' },
        @{ Pattern = '(?i)\bsk-[A-Za-z0-9_-]{16,}\b'; Replacement = '<API密钥>' },
        @{ Pattern = '(?i)\beyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\b'; Replacement = '<令牌>' },
        @{ Pattern = '(?i)\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=-]{12,}'; Replacement = '<认证信息>' },
        @{ Pattern = '(?i)([?&](?:token|access_token|key|apikey|api_key|sig|signature|password)=)[^&\s]+'; Replacement = '${1}<已隐去>' },
        # 凭据值可能带空格、引号或转义引号；为避免只隐去第一个词，命中键名后隐去该行剩余内容。
        # 同时覆盖常见的组合键名，大小写不敏感，允许键名前有下划线/连字符前缀。
        @{ Pattern = '(?i)(?<![A-Za-z0-9])(?:client[_-]?secret|refresh[_-]?token|access[_-]?token|auth[_-]?token|id[_-]?token|session[_-]?token|secret[_-]?access[_-]?key|aws[_-]?session[_-]?token|(?:aws[_-]?)?access[_-]?key(?:[_-]?id)?|password|passwd|pwd|passphrase|api[_-]?key|apikey|private[_-]?key|secret(?:[_-]?key)?|token|accountkey|sharedaccesskey|sig|signature)["'']?\s*[:=：]\s*[^\r\n]+'; Replacement = '<凭据字段已隐去>' },
        @{ Pattern = '(?:密码|口令|密钥|令牌)["'']?\s*(?:[:=：]|是|为)\s*[^\r\n]+'; Replacement = '<凭据字段已隐去>' },
        @{ Pattern = '(?i)\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b'; Replacement = '<邮箱>' },
        @{ Pattern = '(?<![\d.])(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}(?![\d.])'; Replacement = '<IP地址>' }
    )
    foreach ($rule in $rules) {
        $s = [regex]::Replace($s, $rule.Pattern, $rule.Replacement)
    }

    # UNC 路径允许空格和常见文件名标点；为避免只隐藏到第一个空格，遇换行、引号、控制符或中文句读才结束（可能多隐去同行后半段）。
    $s = [regex]::Replace($s, '(?<![\\])\\\\[A-Za-z0-9._$-]+\\[^\r\n"''<>|，。；、）】]+', '<网络路径>')
    $drivePath = '(?i)(?<![A-Za-z0-9_])[A-Z]:\\(?:[^\\\r\n"''<>|:*?，。；、）】]+\\)*[^\\\r\n"''<>|:*?，。；、）】]*'
    $s = [regex]::Replace($s, $drivePath, '<本地路径>')

    return $s
}
