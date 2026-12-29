# 只迁移通过校验的 v0 文件。默认值与校验共用同一份 Schema。
function Resolve-RegionCode([string]$Code) {
    if ($Code -eq 'USA') { return 'US' }
    return $Code
}

function Set-CanonicalRegion($Document, [string]$Kind) {
    $owner = $Document
    if ($Kind -eq 'config') { $owner = $Document.defaults }
    if ($owner.region) { $owner.region = Resolve-RegionCode $owner.region }
}

function Add-SchemaDefaults($Document, $Schema) {
    foreach ($property in $Schema.properties.PSObject.Properties) {
        $key = $property.Name
        $rule = $property.Value
        # 判断属性是否存在，保留 0、false、空数组、空字符串和允许的 null。
        if ($null -eq $Document.PSObject.Properties[$key]) {
            if ($null -eq $rule.PSObject.Properties['default']) { continue }
            Add-Member -InputObject $Document -NotePropertyName $key -NotePropertyValue $rule.default
        }
        if ($rule.type -eq 'object') {
            Add-SchemaDefaults $Document.$key $rule
        }
    }
}

function New-LauncherBackup([string]$Path, [string]$Stamp = [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmssfff')) {
    $prefix = "$Path.bak-$Stamp"
    $backup = $prefix
    for ($n = 1; [IO.File]::Exists($backup); $n++) { $backup = "$prefix-$n" }
    # 即使其他程序抢占了同名文件，Copy 也不会覆盖它。
    [IO.File]::Copy($Path, $backup, $false)
    return $backup
}

function Update-LauncherDocument([string]$Path, [string]$Kind, $Document, $Schema, [string]$Original) {
    $lock = $null
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $utf8 = [Text.UTF8Encoding]::new($false, $true)
    try {
        # 多个快捷方式可能同时首次启动。等待前一个启动器完成，再检查读到的快照。
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while (!$lock) {
            $lock = Open-InstanceLock "$Path.migrate.lock" -Temporary
            if ($lock) { break }
            if ($timer.ElapsedMilliseconds -ge 5000) { throw '等待迁移锁超时，请稍后重试' }
            Start-Sleep -Milliseconds 50
        }
        if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) {
            throw '不能自动替换符号链接，请先检查文件路径'
        }
        if (![string]::Equals([IO.File]::ReadAllText($Path, $utf8), $Original)) {
            $current = Read-ValidatedJson $Path $Kind
            if ($current.schemaVersion -eq 1) { return $current }
            throw '读取后文件已变更，请重试'
        }

        $backup = New-LauncherBackup $Path
        if (![string]::Equals([IO.File]::ReadAllText($backup, $utf8), $Original)) {
            throw '备份与原始内容不一致，请检查文件是否被其他程序修改'
        }

        Add-SchemaDefaults $Document $Schema
        $Document.schemaVersion = 1
        Set-CanonicalRegion $Document $Kind
        $json = ConvertTo-Json -InputObject $Document -Depth 100 -WarningAction Stop
        [IO.File]::WriteAllText($tmp, $json, $utf8)
        # 重新读取并校验实际要提交的内容。未知字段已提示过一次。
        $candidate = Read-ValidatedJson $tmp $Kind -WarningAction SilentlyContinue
        if ($candidate.schemaVersion -ne 1) { throw '迁移结果缺少 schemaVersion 1' }
        if (![string]::Equals([IO.File]::ReadAllText($Path, $utf8), $Original)) {
            throw '迁移期间文件已变更，请重试'
        }
        [IO.File]::Replace($tmp, $Path, [NullString]::Value)
        return $candidate
    } catch {
        throw "$Kind.json 从 v0 迁移到 v1 失败（$Path）：$($_.Exception.Message)"
    } finally {
        if ($lock) { $lock.Dispose() }
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
    }
}
