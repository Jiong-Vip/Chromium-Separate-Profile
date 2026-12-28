# 启动器与共享监控器使用相同的日志默认值。代理只写自己的 agent.log。
function Get-LoggingPolicy($Logging) {
    $policy = @{ level = 'warn'; maxFileSizeMB = 5; maxFiles = 3; redactUrls = $true }
    if ($null -eq $Logging) { return $policy }
    if ($Logging -isnot [Collections.IDictionary] -and $Logging -isnot [pscustomobject]) {
        throw 'logging 必须是配置对象'
    }
    if ($null -ne $Logging.level) {
        if ($Logging.level -isnot [string] -or $Logging.level -cnotin 'debug','info','warn','error') {
            throw 'logging.level 必须是 debug、info、warn 或 error'
        }
        $policy.level = $Logging.level
    }
    $size = $Logging.maxFileSizeMB
    if ($null -ne $size) {
        if (($size -isnot [int] -and $size -isnot [long] -and $size -isnot [double]) -or
            $size -lt (1 / 1MB) -or $size -gt ([long]::MaxValue / 1MB) -or [double]::IsNaN($size)) {
            throw 'logging.maxFileSizeMB 必须为正数且至少容纳一个字节'
        }
        $policy.maxFileSizeMB = $size
    }
    $count = $Logging.maxFiles
    if ($null -ne $count) {
        if (($count -isnot [int] -and $count -isnot [long]) -or $count -lt 1 -or $count -gt [int]::MaxValue) {
            throw 'logging.maxFiles 必须为正的 32 位整数'
        }
        $policy.maxFiles = [int]$count
    }
    if ($null -ne $Logging.redactUrls) {
        if ($Logging.redactUrls -isnot [bool]) { throw 'logging.redactUrls 必须是布尔值' }
        $policy.redactUrls = $Logging.redactUrls
    }
    return $policy
}

function Protect-LogMessage([string]$Text, [bool]$RedactUrls = $true) {
    $text = $Text.Replace('\/', '/') -replace '[\x00-\x1f\x7f\u2028\u2029]', ' '
    $url = '(?i)(?:\b[a-z][\w+.-]{0,31}(?:://|%3a%2f%2f)|//|\b(?:about|blob|data|file|javascript|mailto|geo):)\S*'
    $text = [regex]::Replace($text, $url, [Text.RegularExpressions.MatchEvaluator]{
        param($match)
        if (!$RedactUrls -and $match.Value -match '^https?://') {
            $uri = $null
            if ([uri]::TryCreate($match.Value, [UriKind]::Absolute, [ref]$uri)) {
                return $uri.Scheme + '://' + $uri.Authority
            }
        }
        return '[url]'
    })
    $text = $text -replace '(?:\b(?:geo)?(?:lat(?:itude)?|lon(?:gitude)?|lng|coords?|coordinates?)\b|\bgeolocation\b|经度|纬度|坐标|定位).*', '[location]'
    $text = $text -replace '[+-]?\d{1,3}(?:\.\d+)?(?:\s*[,，;/]\s*|\s+)[+-]?\d{1,3}(?:\.\d+)?(?!\d)', '[location]'
    return $text.Substring(0, [math]::Min($text.Length, 2048))
}

# 数字后缀越大越旧。清理仅限同名日志，统计也按这个顺序读取。
function Get-LogArchiveNumbers([string]$Path) {
    $prefix = [IO.Path]::GetFileName($Path) + '.'
    $numbers = foreach ($file in [IO.Directory]::EnumerateFiles([IO.Path]::GetDirectoryName($Path), "$prefix*")) {
        $name = [IO.Path]::GetFileName($file)
        if (!$name.StartsWith($prefix)) { continue }
        $suffix = $name.Substring($prefix.Length)
        $n = 0
        if ($suffix -cmatch '^[1-9][0-9]*$' -and [int]::TryParse($suffix, [ref]$n)) { $n }
    }
    $numbers | Sort-Object -Descending
}

# memory.jsonl 由 instance.lock 的持有者写入，monitor.log 由 monitor.lock 的持有者写入。
# 结构化采样和空闲事件不按诊断级别丢弃，也不截断 JSON 行。
function Write-LogLine([string]$Path, [string]$Text, $Policy, [string]$Level = '', [switch]$Prune) {
    try {
        if ($Level) {
            $levels = @{ debug = 0; info = 1; warn = 2; error = 3 }
            if ($levels[$Level] -lt $levels[$Policy.level]) { return }
            $Text = "[$([datetime]::UtcNow.ToString('o'))] [$Level] $(Protect-LogMessage $Text $Policy.redactUrls)"
        }
        $line = $Text + [char]10
        $utf8 = [Text.UTF8Encoding]::new($false)
        $bytes = $utf8.GetByteCount($line)
        $limit = [math]::Floor([double]$Policy.maxFileSizeMB * 1MB)
        if ($bytes -gt $limit) { return }
        $current = [IO.FileInfo]::new($Path)
        $rotate = $current.Exists -and ($current.Length + $bytes -gt $limit)
        if ($rotate -or $Prune) {
            foreach ($n in Get-LogArchiveNumbers $Path) {
                if ($n + [int]$rotate -ge $Policy.maxFiles) { [IO.File]::Delete("$Path.$n") }
                elseif ($rotate) { [IO.File]::Move("$Path.$n", "$Path.$($n + 1)") }
            }
        }
        if ($rotate -and $Policy.maxFiles -eq 1) {
            [IO.File]::WriteAllText($Path, $line, $utf8)
        } else {
            if ($rotate) { [IO.File]::Move($Path, "$Path.1") }
            [IO.File]::AppendAllText($Path, $line, $utf8)
        }
    } catch {
        Write-Warning "本次日志未写入：$Path"
    }
}
