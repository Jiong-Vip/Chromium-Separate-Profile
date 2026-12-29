# Windows PowerShell 5.1 没有 Test-Json。只解释本项目两份 Schema 使用的关键字，
# 不依赖 Node，也不把用户值转换成目标类型。
function Get-SchemaValueType($Value) {
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [bool]) { return 'boolean' }
    if ($Value -is [string]) { return 'string' }
    if ($Value -is [int] -or $Value -is [long]) { return 'integer' }
    if ($Value -is [double] -or $Value -is [decimal]) { return 'number' }
    if ($Value -is [array]) { return 'array' }
    if ($Value -is [Collections.IDictionary] -or $Value -is [System.Management.Automation.PSCustomObject]) {
        return 'object'
    }
    return 'unknown'
}

function Assert-SchemaValue($Value, $Rule, [string]$Path) {
    $type = Get-SchemaValueType $Value
    if ($type -notin $Rule.type -and !($type -eq 'integer' -and 'number' -in $Rule.type)) {
        throw "$Path 应为 $($Rule.type -join ' / ')"
    }
    if ($type -eq 'object') {
        # 新建分身为有序字典，磁盘配置经 ConvertFrom-Json 后为 PSCustomObject。
        if ($Value -is [Collections.IDictionary]) { $names = $Value.psbase.Keys }
        else { $names = $Value.PSObject.Properties.Name }
        foreach ($key in $Rule.required) {
            if ($key -notin $names) { throw "$Path.$key 为必填字段" }
        }
        foreach ($key in $names) {
            if ($key -clike '_comment*') { continue }
            # 与启动器的属性访问一致，字段名不区分大小写，枚举值严格区分。
            $property = $Rule.properties.PSObject.Properties[$key]
            if ($null -eq $property) {
                Write-Warning "$Path.$key 为未知字段"
                continue
            }
            Assert-SchemaValue $Value.$key $property.Value "$Path.$key"
        }
    } elseif ($type -eq 'array') {
        for ($i = 0; $i -lt $Value.Length; $i++) {
            Assert-SchemaValue $Value[$i] $Rule.items "$Path[$i]"
        }
    } elseif ($type -eq 'string') {
        if ($Rule.enum -and $Rule.enum -cnotcontains $Value) {
            throw "$Path 应为 $($Rule.enum -join ' / ')"
        }
        if ($Rule.pattern -and $Value -cnotmatch $Rule.pattern) {
            throw "$Path 应包含非空白字符"
        }
        if ($null -ne $Rule.maxLength -and $Value.Length -gt $Rule.maxLength) {
            throw "$Path 应最多包含 $($Rule.maxLength) 个字符"
        }
    } elseif ($type -in 'number','integer') {
        if ([double]::IsNaN($Value) -or [double]::IsInfinity($Value)) {
            throw "$Path 应为有限数值"
        }
        if ($null -ne $Rule.exclusiveMinimum -and $Value -le $Rule.exclusiveMinimum) {
            throw "$Path 应大于 $($Rule.exclusiveMinimum)"
        }
        if (($null -ne $Rule.minimum -and [double]$Value -lt $Rule.minimum) -or
            ($null -ne $Rule.maximum -and [double]$Value -gt $Rule.maximum)) {
            throw "$Path 应在 $($Rule.minimum) 至 $($Rule.maximum) 之间"
        }
    }
}

function Get-LauncherSchema([ValidateSet('config','profile')][string]$Kind) {
    $schemaPath = Join-Path (Split-Path -Parent $PSScriptRoot) "schemas\$Kind.schema.json"
    Get-Content -LiteralPath $schemaPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
}

function Assert-LauncherDocument($Value, [ValidateSet('config','profile')][string]$Kind) {
    Assert-SchemaValue $Value (Get-LauncherSchema $Kind) "$Kind.json"
}

function Read-ValidatedJson {
    [CmdletBinding()]
    param([string]$Path, [ValidateSet('config','profile')][string]$Kind, [switch]$Migrate)
    # 遇到非法 UTF-8 字节时终止，防止迁移把替换字符写回原文件。
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    $text = [IO.File]::ReadAllText($Path, $utf8)
    # ConvertFrom-Json 在部分版本会展开顶层数组，不能让 [ { ... } ] 变成合法对象。
    if ($text -notmatch '^\s*\{') { throw "$Kind.json 根节点应为 object" }
    try {
        $document = ConvertFrom-Json -InputObject $text -ErrorAction Stop
    } catch {
        throw "$Kind.json 应为有效的 JSON 对象，请检查文件语法"
    }
    $rule = Get-LauncherSchema $Kind
    Assert-SchemaValue $document $rule "$Kind.json"
    if ($Migrate) {
        if ($null -eq $document.schemaVersion -or $document.schemaVersion -eq 0) {
            $document = Update-LauncherDocument $Path $Kind $document $rule $text
        }
        # v1 中手工保留的旧代码仅在内存中兼容，不触发写盘。
        Set-CanonicalRegion $document $Kind
    }
    return $document
}

function Get-TimezoneRegion([string]$Timezone) {
    if (!$Timezone) { return }
    foreach ($zone in $script:TimezonePresets) {
        if ($zone.id -eq $Timezone) { return (Resolve-RegionCode $zone.region) }
    }
}

# 只根据显式的语言地区子标签和已知时区判断，不从语言名或 UTC 偏移猜国家。
function Write-ProfileWarnings($P) {
    $region = Resolve-RegionCode $P.region
    if ($region -notmatch '^[a-z]{2}$') { $region = '' }
    $zoneRegion = Get-TimezoneRegion $P.timezone
    # lang 和首选 Accept-Language 都会实际下发。只提示一次语言冲突。
    $primary = (([string]$P.accepted -split ',')[0]).Trim()
    foreach ($language in $P.lang, $primary, $P.uiLocale) {
        if (!$language -or $language -notmatch '^[a-z]{2,3}(?:[-_][a-z]{4})?[-_]([a-z]{2})(?:[-_]|$)') { continue }
        $languageRegion = $Matches[1]
        if ($region -and $languageRegion -ne $region) {
            Write-Warning "profile.json 语言 $language 与地区 $region 不匹配，请核对。"
            break
        }
        if (!$region -and $zoneRegion -and $languageRegion -ne $zoneRegion) {
            Write-Warning "profile.json 时区 $($P.timezone) 与语言 $language 不匹配，请核对。"
            break
        }
    }
    if ($zoneRegion -and $region -and $zoneRegion -ne $region) {
        Write-Warning "profile.json 时区 $($P.timezone) 与地区 $region 不匹配，请核对。"
    }

    # 旧分身可能只记了完整版本。缺少创建版本时，不能拿当前版本冒充。
    $major = [string]$P.chromeMajor
    if ($major -notmatch '^[1-9][0-9]*$') {
        if ($P.chromeFull -notmatch '^([1-9][0-9]*)\.') { return }
        $major = $Matches[1]
    }
    $created = $major -as [int]
    if (!$created) { return }
    try {
        $current = (Get-ChromeVersion -FileOnly).Major -as [int]
    } catch {
        $current = $null
    }
    if (!$current) {
        Write-Warning '无法读取当前浏览器文件的版本，已跳过兼容性比较。'
    } elseif ([Math]::Abs($current - $created) -ge 3) {
        Write-Warning "profile.json 创建时的 Chrome/Chromium 主版本为 $created，当前为 $current，相差至少 3 个主版本，请检查兼容性。"
    }
}
