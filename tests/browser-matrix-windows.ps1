# Windows PowerShell 5.1 / PowerShell 7。启动真实 Chromium，所有数据只写入本次临时目录。
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw '请在 Windows 运行本测试' }

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\chrome-args.ps1')

function Write-JsonUtf8([string]$Path, $Value) {
    $json = ConvertTo-Json -Depth 20 -InputObject $Value
    $utf8 = [Text.UTF8Encoding]::new($false)
    [IO.File]::WriteAllText($Path, $json, $utf8)
}

function Stop-Tree($Process) {
    if (!$Process) { return }
    $running = $false
    try {
        $running = !$Process.HasExited
        if ($running) { Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue }
    } catch {}
    try {
        # Chromium may leave renderer children after its browser parent exits.
        if ($running) { & taskkill.exe /PID $Process.Id /T /F 2>$null | Out-Null }
    } catch {}
    try { $Process.Dispose() } catch {}
}

function Get-FreePort {
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    try { $listener.Start(); return ([Net.IPEndPoint]$listener.LocalEndpoint).Port }
    finally { $listener.Stop() }
}

function Wait-JsonFile([string]$Path, [int]$TimeoutMs) {
    $until = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while (![IO.File]::Exists($Path) -and [DateTime]::UtcNow -lt $until) {
        Start-Sleep -Milliseconds 100
    }
    if (![IO.File]::Exists($Path)) { throw "等待文件超时：$Path" }
    return Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
}

function Wait-Cdp([int]$Port, [int]$TimeoutMs, $Process) {
    $until = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ([DateTime]::UtcNow -lt $until) {
        if ($Process.HasExited) { throw "Chromium 提前退出，退出码 $($Process.ExitCode)" }
        try {
            $version = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 2
            if ($version.webSocketDebuggerUrl) { return $version }
        } catch {}
        Start-Sleep -Milliseconds 150
    }
    throw "等待 Chromium CDP 端点超时（端口 $Port）"
}

function Start-MatrixBrowser([string]$Chrome, [string]$UserData, [int]$Port, [string]$Url,
    [string]$ExtensionPath, [switch]$Restore) {
    $arguments = @(
        "--user-data-dir=$UserData",
        '--remote-debugging-address=127.0.0.1',
        "--remote-debugging-port=$Port",
        '--remote-allow-origins=*',
        '--no-first-run', '--no-default-browser-check', '--disable-sync',
        '--disable-background-networking', '--disable-popup-blocking',
        '--disable-session-crashed-bubble', '--lang=en-US'
    )
    if ($ExtensionPath) {
        $arguments += "--disable-extensions-except=$ExtensionPath"
        $arguments += "--load-extension=$ExtensionPath"
    }
    if ($Restore) { $arguments += '--restore-last-session' }
    elseif ($Url) { $arguments += $Url }
    return Start-Process -FilePath $Chrome -ArgumentList (Join-WindowsArguments $arguments) `
        -WindowStyle Hidden -PassThru
}

function Invoke-Client([string]$Node, [string]$Client, [hashtable]$Options) {
    $arguments = @($Client)
    foreach ($key in $Options.Keys) {
        $arguments += "--$key"
        $arguments += [string]$Options[$key]
    }
    & $Node @arguments
    if ($LASTEXITCODE -ne 0) { throw "浏览器矩阵客户端失败，退出码 $LASTEXITCODE" }
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('chromium-browser-matrix-' + [guid]::NewGuid().ToString('N'))
$server = $null
$browser = $null
$exitCode = 0
try {
    $configPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.json'
    $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
    $chrome = [string]$config.chromeExe
    if ([string]::IsNullOrWhiteSpace($chrome) -or !(Test-Path -LiteralPath $chrome -PathType Leaf)) {
        Write-Host "[SKIP] browser：config.json chromeExe 找不到：$chrome"
        return
    }
    $nodeCommand = Get-Command node.exe -ErrorAction SilentlyContinue
    if (!$nodeCommand) {
        Write-Host '[SKIP] browser：找不到 node.exe，无法启动 CDP 代理客户端'
        return
    }
    $node = $nodeCommand.Source
    $client = Join-Path $PSScriptRoot 'browser-matrix-client.cjs'
    $serverScript = Join-Path $PSScriptRoot 'browser-matrix-server.cjs'
    if (!(Test-Path -LiteralPath $client) -or !(Test-Path -LiteralPath $serverScript)) {
        throw '缺少浏览器矩阵 Node 客户端或本地测试页面服务'
    }

    [void][IO.Directory]::CreateDirectory($tempRoot)
    $profileDir = Join-Path $tempRoot 'profile'
    $profileJson = Join-Path $tempRoot 'profile.json'
    $matrixConfigPath = Join-Path $tempRoot 'config.json'
    $payload = Join-Path $tempRoot 'payload.json'
    $report = Join-Path $tempRoot 'report.json'
    $serverInfoPath = Join-Path $tempRoot 'matrix-server.json'
    $countPath = Join-Path $tempRoot 'matrix-count.json'
    $allowedDir = Join-Path $tempRoot 'extensions\matrix-allowed'
    $blockedDir = Join-Path $tempRoot 'extensions\matrix-blocked'
    foreach ($dir in @($profileDir, $allowedDir, $blockedDir)) { [void][IO.Directory]::CreateDirectory($dir) }

    # 这两个扩展只写页面标记。真正传给 Chromium 的路径来自 allowlist，blocked 包不加载。
    $manifest = @{ manifest_version = 3; name = 'Matrix extension'; version = '1.0';
        content_scripts = @(@{ matches = @('http://127.0.0.1/*'); js = @('content.js'); run_at = 'document_start' }) }
    Write-JsonUtf8 (Join-Path $allowedDir 'manifest.json') $manifest
    $blockedManifest = $manifest.Clone()
    $blockedManifest.name = 'Blocked matrix extension'
    Write-JsonUtf8 (Join-Path $blockedDir 'manifest.json') $blockedManifest
    $allowedScript = "(function(){function mark(){if(document.documentElement)document.documentElement.setAttribute('data-matrix-allowed','1')}if(document.documentElement)mark();else document.addEventListener('DOMContentLoaded',mark);})();"
    $blockedScript = "(function(){function mark(){if(document.documentElement)document.documentElement.setAttribute('data-matrix-blocked','1')}if(document.documentElement)mark();else document.addEventListener('DOMContentLoaded',mark);})();"
    [IO.File]::WriteAllText((Join-Path $allowedDir 'content.js'), $allowedScript, [Text.UTF8Encoding]::new($false))
    [IO.File]::WriteAllText((Join-Path $blockedDir 'content.js'), $blockedScript, [Text.UTF8Encoding]::new($false))

    $allowlist = @('matrix-allowed')
    $candidates = @(Get-ChildItem -LiteralPath (Join-Path $tempRoot 'extensions') -Directory)
    $selected = @($candidates | Where-Object { $allowlist -contains $_.Name })
    if ($selected.Count -ne 1 -or $selected[0].Name -ne 'matrix-allowed') { throw '扩展 allowlist 选择结果不唯一' }
    $loadedExtension = $selected[0].FullName

    $matrixProfile = [ordered]@{
        schemaVersion = 1; name = 'browser-matrix'; userDataDir = $profileDir
        userAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
        uiLocale = 'en-US'; accepted = 'en-US,en'; lang = 'en-US'; region = 'US'
        timezone = 'America/Los_Angeles'; geoLat = 34.0522; geoLon = -118.2437; geoAccuracy = 30
        startUrl = ''; extensionIds = @('matrix-allowed', 'matrix-blocked')
    }
    Write-JsonUtf8 $profileJson $matrixProfile
    $testConfig = $config | ConvertTo-Json -Depth 30 | ConvertFrom-Json
    $testConfig.dataRoot = $tempRoot
    $testConfig.extensions.enabled = $true
    $testConfig.extensions.allowedExtensions = @('matrix-allowed')
    $testConfig.extensions.disabledExtensions = @()
    Write-JsonUtf8 $matrixConfigPath $testConfig

    # 本地 HTTP 页面提供恢复计数，避免把真实 dataRoot 或用户浏览器配置带入测试。
    $server = Start-Process -FilePath $node -ArgumentList (Join-WindowsArguments @($serverScript, $tempRoot)) `
        -WindowStyle Hidden -PassThru
    $serverInfo = Wait-JsonFile $serverInfoPath 10000
    $url = [string]$serverInfo.url

    # 第一轮覆盖 UA、语言、显式时区、地理位置、默认关闭角标、扩展 allowlist 和新标签初始化。
    $port = Get-FreePort
    $browser = Start-MatrixBrowser $chrome $profileDir $port $url $loadedExtension
    [void](Wait-Cdp $port 15000 $browser)
    $payloadDoc = $matrixProfile.Clone()
    $payloadDoc.runId = [guid]::NewGuid().ToString('N')
    $payloadDoc.port = $port; $payloadDoc.browserPid = $browser.Id
    $payloadDoc.deadlineUtcMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 30000
    $payloadDoc.commandTimeoutMs = 6000; $payloadDoc.acceptLanguage = $payloadDoc.accepted
    $payloadDoc.locale = $payloadDoc.lang; $payloadDoc.platform = 'Win32'
    $payloadDoc.fullVersion = '120.0.0.0'; $payloadDoc.majorVersion = '120'
    $payloadDoc.geolocation = @{ latitude = $matrixProfile.geoLat; longitude = $matrixProfile.geoLon; accuracy = $matrixProfile.geoAccuracy }
    $payloadDoc.badge = @{ enabled = $false; label = $matrixProfile.name }
    Write-JsonUtf8 $payload $payloadDoc
    Invoke-Client $node $client @{ mode = 'initial'; port = $port; 'browser-pid' = $browser.Id;
        payload = $payload; 'page-url' = $url; 'count-path' = $countPath; 'report-path' = $report; 'close-browser' = 'true' }
    Stop-Tree $browser; $browser = $null

    # 同一临时分身恢复标签页。请求总数应为初次访问 1 + 恢复 1，代理不额外 Page.reload。
    $port = Get-FreePort
    $browser = Start-MatrixBrowser $chrome $profileDir $port '' '' -Restore
    [void](Wait-Cdp $port 15000 $browser)
    $payloadDoc.runId = [guid]::NewGuid().ToString('N')
    $payloadDoc.port = $port; $payloadDoc.browserPid = $browser.Id
    $payloadDoc.deadlineUtcMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 30000
    Write-JsonUtf8 $payload $payloadDoc
    Invoke-Client $node $client @{ mode = 'restore'; port = $port; 'browser-pid' = $browser.Id;
        payload = $payload; 'page-url' = $url; 'count-path' = $countPath; 'expected-count' = 2; 'report-path' = $report; 'close-browser' = 'true' }
    Stop-Tree $browser; $browser = $null

    # 第二个临时分身不下发 timezone override，显式开启角标，验证两种时区语义和徽章开关。
    $profileB = Join-Path $tempRoot 'profile-b'
    [void][IO.Directory]::CreateDirectory($profileB)
    $port = Get-FreePort
    $browser = Start-MatrixBrowser $chrome $profileB $port $url ''
    [void](Wait-Cdp $port 15000 $browser)
    $payloadDoc.runId = [guid]::NewGuid().ToString('N')
    $payloadDoc.port = $port; $payloadDoc.browserPid = $browser.Id
    $payloadDoc.deadlineUtcMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 30000
    $payloadDoc.timezone = ''
    $payloadDoc.geolocation = $null
    $payloadDoc.badge = @{ enabled = $true; label = $matrixProfile.name; system = 'Windows / US / en-US'; showSystem = $true; position = 'top-left'; opacity = 0.85; fontSize = 13 }
    Write-JsonUtf8 $payload $payloadDoc
    Invoke-Client $node $client @{ mode = 'badge'; port = $port; 'browser-pid' = $browser.Id;
        payload = $payload; 'page-url' = $url; 'report-path' = $report; 'close-browser' = 'true' }
    Stop-Tree $browser; $browser = $null
    Write-Host '[PASS] browser：真实 Chromium 环境矩阵完成'
} catch {
    $exitCode = 1
    Write-Host "[FAIL] browser：$($_.Exception.Message)" -ForegroundColor Red
} finally {
    Stop-Tree $browser
    Stop-Tree $server
    if (Test-Path -LiteralPath $tempRoot) {
        for ($attempt = 0; $attempt -lt 5 -and (Test-Path -LiteralPath $tempRoot); $attempt++) {
            try { [IO.Directory]::Delete($tempRoot, $true) } catch {}
            if (Test-Path -LiteralPath $tempRoot) { Start-Sleep -Milliseconds 200 }
        }
        if (Test-Path -LiteralPath $tempRoot) {
            $exitCode = 1
            Write-Host "[FAIL] browser：临时目录清理失败：$tempRoot" -ForegroundColor Red
        }
    }
}
exit $exitCode
