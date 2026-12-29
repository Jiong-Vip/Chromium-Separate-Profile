# Windows PowerShell 5.1 / PowerShell 7。按套件计数，-Only 未选中的套件计为跳过。
# 示例：.\tests\run-all-windows.ps1 -Only isolation
param(
    [ValidateSet('p0', 'p1-resources', 'config-validation', 'isolation', 'lifecycle', 'browser')]
    [string]$Only
)

$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw '请在 Windows 运行本测试' }

$passed = 0
$skipped = 0
$failures = @()
foreach ($suite in 'p0', 'p1-resources', 'config-validation', 'isolation', 'lifecycle', 'browser') {
    if ($Only -and $Only -ne $suite) {
        Write-Host "[SKIP] $suite"
        $skipped++
        continue
    }

    if ($suite -eq 'browser') {
        # 浏览器矩阵缺少真实 Chromium 或 Node 时按跳过处理，不把环境缺口算失败。
        try {
            $configPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.json'
            $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
            $chrome = [string]$config.chromeExe
            $node = Get-Command node.exe -ErrorAction SilentlyContinue
            if ([string]::IsNullOrWhiteSpace($chrome) -or !(Test-Path -LiteralPath $chrome -PathType Leaf)) {
                Write-Host "[SKIP] browser：config.json chromeExe 找不到：$chrome"
                $skipped++
                continue
            }
            if (!$node) {
                Write-Host '[SKIP] browser：找不到 node.exe，无法启动 CDP 代理客户端'
                $skipped++
                continue
            }
        } catch {
            # 配置语法错误应由浏览器套件报告失败，不能伪装成环境跳过。
        }
    }

    Write-Host "[RUN]  $suite"
    try {
        # 用独立脚本作用域隔开各套件的 $script: 变量和函数替身。缺文件也算失败。
        $fileName = if ($suite -eq 'browser') { 'browser-matrix-windows.ps1' } else { "$suite-windows.ps1" }
        $file = Join-Path $PSScriptRoot $fileName
        & $file
        if (!$?) { throw "退出码 $LASTEXITCODE" }
        $passed++
        Write-Host "[PASS] $suite" -ForegroundColor Green
    } catch {
        $failures += "$suite - $($_.Exception.Message)"
        Write-Host "[FAIL] $suite" -ForegroundColor Red
        Write-Host $_.ScriptStackTrace
    }
}

Write-Host "套件汇总：通过 $passed，失败 $($failures.Count)，跳过 $skipped"
if ($failures.Count) {
    Write-Host '失败清单：' -ForegroundColor Red
    foreach ($failure in $failures) { Write-Host "  $failure" }
    exit 1
}
exit 0
