# 每项都是一个原始 argv 元素。Start-Process 会将 ArgumentList 用空格拼接，
# 所以只在最后一个边界统一加引号，并处理引号前的反斜杠。
function Join-WindowsArguments([string[]]$Arguments) {
    $quoted = foreach ($value in $Arguments) {
        if ($value -match '["\x00-\x1f]') { throw '启动参数不能包含双引号或控制字符' }
        '"' + ($value -replace '(\\+)$', '$1$1') + '"'
    }
    $line = $quoted -join ' '
    if ($line.Length -gt 32000) { throw '启动参数过长，请减少开关或扩展数量' }
    return $line
}

function New-ChromeArgs($P, [int]$DebugPort = 0, [string[]]$ExtensionPaths = @()) {
    $argsByKey = [ordered]@{
        'user-data-dir' = "--user-data-dir=$($P.userDataDir)"
        'user-agent'    = "--user-agent=$($P.userAgent)"
        'lang'          = "--lang=$($P.uiLocale)"
        'accept-lang'   = "--accept-lang=$($P.accepted)"
    }
    if ($DebugPort) {
        $argsByKey['remote-debugging-address'] = '--remote-debugging-address=127.0.0.1'
        $argsByKey['remote-debugging-port'] = "--remote-debugging-port=$DebugPort"
    }
    if ($P.maximized) {
        $argsByKey['start-maximized'] = '--start-maximized'
    } else {
        $argsByKey['window-size'] = "--window-size=$($P.windowSize)"
        $argsByKey['window-position'] = "--window-position=$($P.windowPos)"
    }
    if ($ExtensionPaths.Count) {
        $argsByKey['load-extension'] = '--load-extension=' + ($ExtensionPaths -join ',')
    }

    # 未启用 CDP 时也保留这些开关，防止绕过实例与端点校验。
    $reserved = @($argsByKey.Keys) + @(
        'profile-directory', 'remote-allow-origins', 'disk-cache-dir', 'type',
        'start-maximized', 'window-size', 'window-position'
    )
    if ($script:ExtEnabled) { $reserved += 'load-extension','disable-extensions-except' }
    $features = @{}
    foreach ($group in @(
        @{ source = 'flags.common'; flags = $script:Cfg.flags.common }
        @{ source = 'extraFlags'; flags = $P.extraFlags }
    )) {
        $seen = @{}
        foreach ($raw in @($group.flags)) {
            if ($null -eq $raw) { continue }
            if ($raw -isnot [string]) { throw "$($group.source) 必须是字符串开关列表" }
            $flag = $raw.Trim()
            if (!$flag) { continue }
            # 兼容旧 extraFlags 中 --key="value with spaces" 的写法。
            $flag = $flag -replace '^(--[a-z0-9_-]+=)"([^"]*)"$', '$1$2'
            $match = [regex]::Match($flag, '^--([a-zA-Z0-9][a-zA-Z0-9_-]*)(?:=([^"\x00-\x1f]*))?$')
            if (!$match.Success -or $flag -match '\s+(?:--|//)') {
                throw "$($group.source) 每项应为一个 --开关 或 --开关=值，不能混写开关或注释"
            }
            $key = $match.Groups[1].Value.ToLowerInvariant()
            $value = $match.Groups[2].Value
            if ($reserved -contains $key -or $key -like 'remote-debugging-*') {
                throw "$($group.source) 不可覆盖实例参数 --$key"
            }
            if ($key -match '^(enable|disable)-((?:blink-)?features)$') {
                $family = $Matches[2]
                $action = $Matches[1]
                if (!$features.ContainsKey($key)) { $features[$key] = [ordered]@{} }
                foreach ($item in ($value -split ',')) {
                    $item = $item.Trim()
                    $name = ($item -split '[<:]', 2)[0].TrimStart('*')
                    if (!$name) { throw "--$key 包含空功能名" }
                    $opposite = if ($action -eq 'enable') { "disable-$family" } else { "enable-$family" }
                    if ($features[$opposite] -and $features[$opposite].Contains($name)) {
                        throw "功能 $name 同时出现在 --$key 和 --$opposite"
                    }
                    if ($features[$key].Contains($name) -and $features[$key][$name] -cne $item) {
                        throw "--$key 中 $name 的参数冲突"
                    }
                    $features[$key][$name] = $item
                }
                $argsByKey[$key] = "--$key=" + ($features[$key].PSBase.Values -join ',')
                continue
            }
            if ($key -match '^(enable|disable)-(.+)$') {
                $opposite = if ($Matches[1] -eq 'enable') { "disable-$($Matches[2])" } else { "enable-$($Matches[2])" }
                if ($argsByKey.Contains($opposite)) { throw "--$key 与 --$opposite 冲突" }
            }
            if ($seen.ContainsKey($key) -and $seen[$key] -cne $flag) {
                throw "$($group.source) 中 --$key 有不同的值"
            }
            $seen[$key] = $flag
            # 普通同名开关允许分身覆盖全局，同一层重复值只保留一次。
            $argsByKey[$key] = $flag
        }
    }
    if ($argsByKey.Contains('load-extension') -and $argsByKey.Contains('disable-extensions')) {
        throw '--disable-extensions 与扩展加载冲突'
    }
    if ($argsByKey.Contains('no-proxy-server') -and
        ($argsByKey.Contains('proxy-server') -or $argsByKey.Contains('proxy-pac-url') -or $argsByKey.Contains('proxy-auto-detect'))) {
        throw '--no-proxy-server 与代理配置冲突'
    }
    if ($P.startUrl -and $P.startUrl -notmatch '^(?:https?://[^\s"]+|about:blank)$') {
        throw '启动页必须是 http(s) URL 或 about:blank'
    }
    $argsByKey.PSBase.Values
    if ($DebugPort) { 'about:blank' } elseif ($P.startUrl) { [string]$P.startUrl }
}
