# Windows PowerShell 5.1 / PowerShell 7。只在临时目录写入测试数据，不启动浏览器。
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw '请在 Windows 运行本测试' }
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'src\fingerprint.ps1')

function Assert-Result([bool]$Ok, [string]$Label) {
    if (!$Ok) { throw "未通过：$Label" }
}
function Assert-Rejected([scriptblock]$Action, [string]$Field, [string]$Expected) {
    try { & $Action | Out-Null } catch {
        $message = $_.Exception.Message
        if ($message.Contains($Field) -and $message.Contains($Expected)) { return }
        throw "期望错误包含 $Field 和 $Expected，实际为 $message"
    }
    throw "应当拒绝 $Field"
}

function Get-FileSnapshot([string]$Path) {
    [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))
}

function Assert-Defaults($Actual, $Expected, [string]$Path) {
    foreach ($field in $Expected.PSObject.Properties) {
        $key = $field.Name
        Assert-Result ($null -ne $Actual.PSObject.Properties[$key]) "$Path.$key 已落盘"
        if ((Get-SchemaValueType $field.Value) -eq 'object') {
            Assert-Defaults $Actual.$key $field.Value "$Path.$key"
        } else {
            $a = ConvertTo-Json -InputObject $Actual.$key -Compress
            $b = ConvertTo-Json -InputObject $field.Value -Compress
            Assert-Result ($a -ceq $b) "$Path.$key 默认值应为 $b"
        }
    }
}

function Test-Migration([string]$Dir, $Examples) {
    foreach ($kind in 'config','profile') {
        foreach ($version in 'missing','zero') {
            $path = Join-Path $Dir "$kind-$version.json"
            $doc = [ordered]@{}
            foreach ($field in $Examples.$kind.PSObject.Properties) { $doc[$field.Name] = $field.Value }
            if ($version -eq 'zero') { $doc.schemaVersion = 0 }
            $doc._comment_keep = @('测试', 'comment')
            $doc.future = @{ flag = $false; values = @(1, 2) }
            # 带 BOM 的旧文件也要逐字节备份。
            [IO.File]::WriteAllText($path, (ConvertTo-Json -InputObject $doc -Depth 8), [Text.Encoding]::UTF8)
            $before = Get-FileSnapshot $path
            $events = @(Read-ValidatedJson $path $kind -Migrate 3>&1)
            Assert-Result ($events.Count -eq 2 -and $events[0].Message -eq "$kind.json.future 为未知字段" -and
                $events[-1].schemaVersion -eq 1) "$kind $version 只警告一次，返回 v1"
            $copies = [IO.Directory]::GetFiles($Dir, "$kind-$version.json.bak-*")
            Assert-Result ($copies.Length -eq 1 -and (Get-FileSnapshot $copies[0]) -ceq $before) "$kind 完整备份"
            $disk = Read-JsonFile $path
            Assert-Defaults $disk $Examples.v1Defaults.$kind $kind
            Assert-Result ($disk.future.values[1] -eq 2 -and $disk.future.flag -eq $false -and
                $disk._comment_keep[0] -ceq '测试') "$kind 保留未知字段和注释"
            Assert-Result (!$disk.chromeMajor -and !$disk.chromeFull) '不猜测创建版本'
            $after = Get-FileSnapshot $path
            $null = Read-ValidatedJson $path $kind -Migrate -WarningAction SilentlyContinue
            Assert-Result ((Get-FileSnapshot $path) -ceq $after -and
                [IO.Directory]::GetFiles($Dir, "$kind-$version.json.bak-*").Length -eq 1) 'v1 不写回、不重复备份'
        }
    }

    $path = Join-Path $Dir 'collision.json'
    [IO.File]::WriteAllText($path, 'first')
    $first = New-LauncherBackup $path '20261229-010203000'
    [IO.File]::WriteAllText($path, 'second')
    $second = New-LauncherBackup $path '20261229-010203000'
    Assert-Result ($first -ne $second -and [IO.File]::ReadAllText($first) -ceq 'first' -and
        [IO.File]::ReadAllText($second) -ceq 'second') '同毫秒备份不覆盖'

    # 使用局部替身模拟无法创建备份，不能继续写入候选文件。
    $path = Join-Path $Dir 'backup-failure.json'
    Write-AtomicJson $path $Examples.config
    $before = Get-FileSnapshot $path
    & {
        function New-LauncherBackup { throw '模拟无法备份' }
        Assert-Rejected { Read-ValidatedJson $path 'config' -Migrate } 'config.json' '模拟无法备份'
    }
    Assert-Result ((Get-FileSnapshot $path) -ceq $before -and
        ![IO.Directory]::GetFiles($Dir, 'backup-failure.json.bak-*').Length) '备份失败不改原文件'

    $path = Join-Path $Dir 'blocked.json'
    Write-AtomicJson $path $Examples.profile
    $before = Get-FileSnapshot $path
    # 允许读取和备份，拒绝替换。在真正提交处失败时旧文件和备份都必须完好。
    $reader = [IO.File]::Open($path, 'Open', 'Read', 'Read')
    try {
        Assert-Rejected { Read-ValidatedJson $path 'profile' -Migrate } 'profile.json' '迁移到 v1 失败'
    } finally { $reader.Dispose() }
    $copies = [IO.Directory]::GetFiles($Dir, 'blocked.json.bak-*')
    Assert-Result ($copies.Length -eq 1 -and (Get-FileSnapshot $path) -ceq $before -and
        (Get-FileSnapshot $copies[0]) -ceq $before) '替换失败保留原文件和备份'
    Assert-Result (![IO.Directory]::GetFiles($Dir, '*.tmp').Length -and
        ![IO.Directory]::GetFiles($Dir, '*.migrate.lock').Length) '失败回收临时文件和锁'

    $path = Join-Path $Dir 'v1.json'
    foreach ($kind in 'config','profile') {
        $doc = [ordered]@{ schemaVersion = 1 }
        foreach ($field in $Examples.$kind.PSObject.Properties) { $doc[$field.Name] = $field.Value }
        if ($kind -eq 'config') { $doc.defaults = @{ region = 'USA' } } else { $doc.region = 'USA' }
        Write-AtomicJson $path $doc
        $before = Get-FileSnapshot $path
        $read = Read-ValidatedJson $path $kind -Migrate
        $code = if ($kind -eq 'config') { $read.defaults.region } else { $read.region }
        Assert-Result ($code -ceq 'US' -and (Get-FileSnapshot $path) -ceq $before -and
            ![IO.Directory]::GetFiles($Dir, 'v1.json.bak-*').Length) "$kind v1 仅在内存兼容 USA"
    }
}

function Assert-ProfileWarnings($Profile, [string[]]$Expected) {
    $events = @(Write-ProfileWarnings $Profile 3>&1)
    Assert-Result ($events.Count -eq $Expected.Count) "预期警告 $Expected，实际 $events"
    for ($i = 0; $i -lt $events.Count; $i++) {
        Assert-Result ($events[$i] -is [System.Management.Automation.WarningRecord] -and
            $events[$i].Message.Contains($Expected[$i])) "仅发出警告 $($Expected[$i])"
    }
}

# 替身只返回要启动的分身，测试期间不调用浏览器。
function Start-Fingerprint($P, [string]$ProjectName) { return $P }
function Get-ChromeVersion([switch]$FileOnly) {
    if ($script:VersionError) { throw '模拟版本读取失败' }
    @{ Full = '120.0.0.0'; Major = '120' }
}
function Get-HostScreen { @{ width = 1920; height = 1080 } }

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('分身 schema ' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($testRoot)
try {
    $shipped = @(Read-ValidatedJson $script:CfgPath 'config' 3>&1)
    Assert-Result ($shipped.Count -eq 1 -and $shipped[0].chromeExe) '仓库配置无警告'

    $examples = Read-JsonFile (Join-Path $PSScriptRoot 'schema-cases.json')
    Test-Migration $testRoot $examples
    $file = Join-Path $testRoot 'case.json'
    foreach ($case in $examples.cases) {
        $kind = $case.kind
        $doc = [ordered]@{}
        foreach ($source in $examples.$kind, $case.set) {
            foreach ($entry in $source.PSObject.Properties) { $doc[$entry.Name] = $entry.Value }
        }
        if ($case.omit) { $doc.Remove($case.omit) }
        Write-AtomicJson $file $doc
        if ($case.error) {
            $before = Get-FileSnapshot $file
            Assert-Rejected { Read-ValidatedJson $file $kind -Migrate } "$kind.json.$($case.error)" $case.expect
            Assert-Result ((Get-FileSnapshot $file) -ceq $before -and
                ![IO.Directory]::GetFiles($testRoot, 'case.json.bak-*').Length) '校验失败不备份、不写入'
            continue
        }
        $events = @(Read-ValidatedJson $file $kind 3>&1)
        $warnings = @(foreach ($event in $events) {
            if ($event -is [System.Management.Automation.WarningRecord]) { $event.Message }
        })
        $expected = @(foreach ($field in $case.warnings) { "$kind.json.$field 为未知字段" })
        Assert-Result (($warnings -join '|') -ceq ($expected -join '|')) "警告路径 $expected"
        Assert-Result ($events.Count -eq ($warnings.Count + 1) -and
            $events[-1] -is [System.Management.Automation.PSCustomObject]) '仅返回配置对象'
    }

    foreach ($bad in '', 'null', '[]', '[{"chromeExe":"x","dataRoot":"y"}]') {
        [IO.File]::WriteAllText($file, $bad)
        Assert-Rejected { Read-ValidatedJson $file 'config' } 'config.json' 'object'
    }
    [IO.File]::WriteAllText($file, '{"name":')
    Assert-Rejected { Read-ValidatedJson $file 'profile' -Migrate } 'profile.json' 'JSON'

    # 直接经过 Import-Config，模拟一个没有 systemOrder、resources、logging 等字段的旧配置。
    $script:CfgPath = Join-Path $testRoot 'config.json'
    $old = @{ chromeExe = $PSCommandPath; dataRoot = Join-Path $testRoot 'data' }
    $old.cdp = @{ commandTimeoutMs = '6000' }
    Write-AtomicJson $script:CfgPath $old
    Assert-Rejected { Import-Config } 'config.json.cdp.commandTimeoutMs' 'integer'
    Assert-Result (![IO.Directory]::Exists($old.dataRoot)) '无效配置不创建数据目录'
    $old.Remove('cdp')
    $old.defaults = @{ region = 'USA' }
    $old.resources = @{ idleTimeoutMinutes = 0 }
    $old.logging = @{ redactUrls = $false }
    $old.extensions = @{ allowedExtensions = @('one') }
    Write-AtomicJson $script:CfgPath $old
    $before = Get-FileSnapshot $script:CfgPath
    Import-Config
    Assert-Result ($script:SystemOrder.Count -gt 0 -and $script:Resources.autoCloseLauncher -and
        $script:Resources.idleAction -eq 'notify' -and $script:Logging.level -eq 'warn' -and
        !$script:BadgeEnabled -and (Get-TimeoutMs 'commandTimeoutMs' 6000) -eq 6000) '旧配置沿用默认值'
    $copies = [IO.Directory]::GetFiles($testRoot, 'config.json.bak-*')
    $disk = Read-JsonFile $script:CfgPath
    Assert-Result ($copies.Length -eq 1 -and (Get-FileSnapshot $copies[0]) -ceq $before -and
        $disk.schemaVersion -eq 1 -and $disk.defaults.region -ceq 'US' -and $disk.resources.idleTimeoutMinutes -eq 0 -and
        $disk.logging.redactUrls -eq $false -and $disk.extensions.allowedExtensions[0] -ceq 'one' -and
        $disk.extensions.disabledExtensions -is [array]) '全局配置先备份，递归补缺并保留显式值'
    # 保留旧版 regions.json 的用户仍能选美国。菜单从已有地区提取可用时区。
    $originalPresets = $script:PresetDir
    $script:PresetDir = Join-Path $testRoot 'presets'
    [void][IO.Directory]::CreateDirectory($script:PresetDir)
    foreach ($fileName in 'windows.json','languages.json') {
        [IO.File]::Copy((Join-Path $originalPresets $fileName), (Join-Path $script:PresetDir $fileName))
    }
    Write-AtomicJson (Join-Path $script:PresetDir 'regions.json') @{ regions = @{ USA = $script:Regions.US } }
    try {
        Import-Config
        Assert-Result ($script:Regions.US -and !$script:Regions.USA -and
            (Get-TimezoneRegion 'America/New_York') -ceq 'US') '旧地区预设可识别'
    } finally {
        $script:PresetDir = $originalPresets
        Import-Config
    }
    Assert-ProfileWarnings @{ region = 'USA'; lang = 'en-US'; timezone = 'America/Los_Angeles'; chromeMajor = '118' } @()
    Assert-ProfileWarnings @{ region = 'US'; lang = 'en-US'; accepted = 'ja-JP,ja'; timezone = '' } @('语言')
    Assert-ProfileWarnings @{ region = 'US'; lang = 'en'; timezone = ''; chromeMajor = '122' } @()
    Assert-ProfileWarnings @{ region = 'JP'; lang = 'en-US'; timezone = 'America/Los_Angeles'; chromeMajor = '117' } @('语言','时区','主版本')
    Assert-ProfileWarnings @{ region = 'US'; accepted = 'ja-JP,ja'; timezone = 'Etc/UTC'; chromeFull = '123.0.0.0' } @('语言','主版本')
    Assert-ProfileWarnings @{ lang = 'zh-Hant-TW'; timezone = 'Asia/Tokyo' } @('时区')
    Assert-ProfileWarnings @{ chromeMajor = 'invalid'; chromeFull = 'invalid' } @()
    $script:VersionError = $true
    Assert-ProfileWarnings @{ chromeMajor = '120' } @('跳过')
    $script:VersionError = $false

    # 覆盖真实的有序字典构造、保存和启动已有分身三个入口。
    $params = @{
        ProjectName = '测试'; UserAgent = 'Example UA'; UaAuto = $true; Mode = 'custom'
        RegionKey = 'USA'; RegionDef = $script:Regions.US
        Language = @{ lang = 'en-US'; uiLocale = 'en'; accepted = 'en-US,en' }; StartUrl = ''
    }
    foreach ($system in $script:SystemOrder) {
        $p = New-FingerprintProfile @params -SystemId $system -Timezone ''
        Assert-Result ($p.schemaVersion -eq 1 -and $p.chromeMajor -ceq '120' -and $p.chromeFull -ceq '120.0.0.0' -and
            $p.region -ceq 'US' -and $p.timezone -ceq '') '记录创建版本，不覆盖时区不回填纽约'
        Assert-LauncherDocument $p 'profile' 3>&1 | ForEach-Object { throw "意外的诊断：$_" }
    }
    $explicit = New-FingerprintProfile @params -SystemId $script:SystemOrder[0] -Timezone 'America/Chicago'
    Assert-Result ($explicit.timezone -ceq 'America/Chicago') '显式时区优先'
    $random = New-RandomProfile '随机测试'
    $region = $random.region
    Assert-Result ($random.timezone -and $random.timezone -ceq $script:Regions.$region.timezone) '随机分身用地区时区'
    $p.ch.mobile = 'false'
    Assert-Rejected { Save-Profile $p } 'profile.json.ch.mobile' 'boolean'
    $dir = Join-Path $script:DataRoot $p.name
    Assert-Result (![IO.Directory]::Exists($dir)) '无效新分身未写盘'
    $p.ch.mobile = $false
    Save-Profile $p
    $saved = Join-Path $dir 'profile.json'
    $p = Read-ValidatedJson $saved 'profile'
    $p.schemaVersion = 0
    $p.region = 'USA'
    $p.PSObject.Properties.Remove('extensionIds')
    Write-AtomicJson $saved $p
    $before = Get-FileSnapshot $saved
    $selected = Start-FromSaved $p.name
    $disk = Read-JsonFile $saved
    $copies = [IO.Directory]::GetFiles($dir, 'profile.json.bak-*')
    Assert-Result ($copies.Length -eq 1 -and (Get-FileSnapshot $copies[0]) -ceq $before -and
        $selected.region -ceq 'US' -and $selected.timezone -ceq '' -and $disk.schemaVersion -eq 1 -and
        $disk.region -ceq 'US' -and $disk.extensionIds -is [array] -and !$disk.extensionIds.Length -and
        $disk.chromeMajor -ceq '120') '启动已有分身迁移 USA，保留创建版本和空时区'
    $p.extraFlags = @('--ok', 42)
    Write-AtomicJson $saved $p
    Assert-Rejected { Start-FromSaved $p.name } 'profile.json.extraFlags[1]' 'string'
    Write-Ok "配置校验通过，共 $($examples.cases.Count) 组共享用例及启动入口检查"
} finally {
    [IO.Directory]::Delete($testRoot, $true)
}
