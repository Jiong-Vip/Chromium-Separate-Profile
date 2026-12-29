# Windows PowerShell 5.1 / PowerShell 7。仅操作本次生成的临时目录。
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw '请在 Windows 运行本测试' }
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'src\fingerprint.ps1')

# 保留 Start-FromSaved 的实际加载、迁移及目录归属检查，到启动边界即返回。
function Start-Fingerprint($P, [string]$ProjectName) { Resolve-ProfileInstance $P $ProjectName }
function Start-Process { throw '隔离测试禁止启动外部程序' }

function Assert-Result([bool]$Ok, [string]$Label) {
    if (!$Ok) { throw "未通过：$Label" }
}

function Assert-Rejected([scriptblock]$Action, [string]$Expected, [string]$Detail) {
    try { & $Action | Out-Null } catch {
        $message = $_.Exception.Message
        if ($message.Contains($Expected) -and (!$Detail -or $message.Contains($Detail))) { return }
        throw "期望错误包含 $Expected $Detail，实际为 $message"
    }
    throw "应当拒绝：$Expected"
}

function Get-Snapshot([string]$Path) {
    [Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))
}

function Assert-Unchanged([string]$Path, [string]$Before) {
    $dir = [IO.Path]::GetDirectoryName($Path)
    $leaf = [IO.Path]::GetFileName($Path)
    Assert-Result ((Get-Snapshot $Path) -ceq $Before) "原文应保持不变 $Path"
    foreach ($suffix in '.bak-*', '.*.tmp', '.migrate.lock') {
        Assert-Result (![IO.Directory]::GetFiles($dir, "$leaf$suffix").Length) "不应产生 $Path$suffix"
    }
}

function Assert-MigratesOnce([string]$Path, [scriptblock]$Load) {
    $before = Get-Snapshot $Path
    $dir = [IO.Path]::GetDirectoryName($Path)
    $leaf = [IO.Path]::GetFileName($Path)
    $null = & $Load
    $copies = [IO.Directory]::GetFiles($dir, "$leaf.bak-*")
    Assert-Result ($copies.Length -eq 1 -and (Get-Snapshot $copies[0]) -ceq $before) "$leaf 逐字节备份 v0"
    $doc = Read-JsonFile $Path
    Assert-Result ($doc.schemaVersion -eq 1) "$leaf 写入 v1"
    $after = Get-Snapshot $Path
    # 只共享读取，即使尝试原样重写 v1 也应使测试失败。
    $reader = [IO.File]::Open($Path, 'Open', 'Read', 'Read')
    try { $null = & $Load } finally { $reader.Dispose() }
    Assert-Result ((Get-Snapshot $Path) -ceq $after -and
        [IO.Directory]::GetFiles($dir, "$leaf.bak-*").Length -eq 1 -and
        (Get-Snapshot $copies[0]) -ceq $before) "$leaf 二次读取不写回、不重复备份"
    return $doc
}

function Test-ConfigMigration {
    $cfg = @{
        schemaVersion = 0; chromeExe = $PSCommandPath; dataRoot = $script:DataRoot
        defaults = @{ region = 'USA' }; resources = @{ maxConcurrentStarts = 0; idleTimeoutMinutes = 0 }
    }
    $path = $script:CfgPath
    Write-AtomicJson $path $cfg
    $before = Get-Snapshot $path
    Assert-Rejected { Import-Config } 'config.json.resources.maxConcurrentStarts' '应在'
    Assert-Unchanged $path $before
    Assert-Result (![IO.Directory]::Exists($cfg.dataRoot)) '无效配置不创建数据根目录'

    $cfg.resources.Remove('maxConcurrentStarts')
    Write-AtomicJson $path $cfg
    $before = Get-Snapshot $path
    $lock = Open-InstanceLock "$path.migrate.lock" -Temporary
    Assert-Result ($null -ne $lock) '持有迁移锁'
    try {
        Assert-Rejected { Import-Config } "config.json 从 v0 迁移到 v1 失败（$path）" '等待迁移锁超时'
    } finally { $lock.Dispose() }
    Assert-Unchanged $path $before
    Assert-Result (![IO.Directory]::Exists($cfg.dataRoot)) '锁超时不初始化目录'

    $doc = Assert-MigratesOnce $path { Import-Config }
    Assert-Result ($script:DataRoot -eq $cfg.dataRoot -and $doc.defaults.region -ceq 'US' -and
        $doc.resources.maxConcurrentStarts -eq 2 -and $doc.resources.idleTimeoutMinutes -eq 0) '解锁后补缺、保留显式零值'
}

function Test-ProfileMigration {
    $dir = Join-Path $script:DataRoot '旧分身'
    $path = Join-Path $dir 'profile.json'
    $old = @{
        name = '旧分身'; userDataDir = Join-Path $dir 'profile'; userAgent = 'Example UA'
        uiLocale = 'en'; accepted = 'en-US,en'; region = 'USA'; extraFlags = @('--ok', 42)
    }
    [void][IO.Directory]::CreateDirectory($old.userDataDir)
    Write-AtomicJson $path $old
    $before = Get-Snapshot $path
    Assert-Rejected { Start-FromSaved $old.name } 'profile.json.extraFlags[1]' 'string'
    Assert-Unchanged $path $before
    Assert-Result (![IO.File]::Exists((Join-Path $dir '.profile-id'))) '无效分身不分配 ID'

    $old.Remove('extraFlags')
    Write-AtomicJson $path $old
    $before = Get-Snapshot $path
    $other = $old.Clone()
    $other.name = '未选中的旧分身'
    $otherDir = Join-Path $script:DataRoot $other.name
    $other.userDataDir = Join-Path $otherDir 'profile'
    [void][IO.Directory]::CreateDirectory($other.userDataDir)
    $otherPath = Join-Path $otherDir 'profile.json'
    Write-AtomicJson $otherPath $other
    $untouched = Get-Snapshot $otherPath

    # Windows 目录的只读属性不能阻止新建文件。仅对这个临时目录拒绝当前用户创建文件，不继承到子目录。
    $original = Get-Acl -LiteralPath $dir
    $denied = Get-Acl -LiteralPath $dir
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $sid = $identity.User } finally { $identity.Dispose() }
    $denied.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $sid, [Security.AccessControl.FileSystemRights]::CreateFiles, 'Deny'))
    try {
        Set-Acl -LiteralPath $dir -AclObject $denied
        # 用实际被拒的路径取得当前系统语言的错误文本，避免写死中英文系统消息。
        $reason = $null
        try { [IO.File]::WriteAllText("$path.migrate.lock", 'probe') }
        catch [UnauthorizedAccessException] { $reason = $_.Exception.GetBaseException().Message }
        Assert-Result (![string]::IsNullOrWhiteSpace($reason)) '临时目录确实拒绝新建文件'
        Assert-Rejected { Start-FromSaved $old.name } "profile.json 从 v0 迁移到 v1 失败（$path）" $reason
    } finally {
        Set-Acl -LiteralPath $dir -AclObject $original
    }
    Assert-Unchanged $path $before
    Assert-Result (![IO.File]::Exists((Join-Path $dir '.profile-id'))) '权限拒绝不分配 ID'

    $doc = Assert-MigratesOnce $path { Start-FromSaved $old.name }
    Assert-Result ($doc.region -ceq 'US' -and $doc.extraFlags -is [array] -and !$doc.extraFlags.Length -and
        $doc.userDataDir -eq $old.userDataDir -and [IO.File]::Exists((Join-Path $dir '.profile-id'))) '权限恢复后迁移旧分身'
    Assert-Unchanged $otherPath $untouched
    Assert-Result (![IO.File]::Exists((Join-Path $otherDir '.profile-id'))) '未选中的旧分身不分配 ID'
}

function New-TestProfile([string]$Project) {
    $dir = Join-Path $script:DataRoot $Project
    $document = @{
        schemaVersion = 1; name = $Project; userDataDir = Join-Path $dir 'profile'
        userAgent = 'Example UA'; uiLocale = 'en'; accepted = 'en-US,en'
    }
    Save-Profile $document
    $path = Join-Path $dir 'profile.json'
    $before = Get-Snapshot $path
    $runtime = Start-FromSaved $Project
    $id = [IO.File]::ReadAllText((Join-Path $dir '.profile-id'))
    Assert-Result ($id -cmatch '^[a-f0-9]{32}$' -and $runtime -eq (Join-Path $script:RuntimeRoot $id) -and
        [IO.Directory]::Exists($runtime)) "$Project ID 与运行目录对应"
    Assert-Result ((Start-FromSaved $Project) -eq $runtime -and (Get-Snapshot $path) -ceq $before) "$Project 重入保持 ID 和配置"
    return [pscustomobject]@{
        name = $Project; dir = $dir; path = $path; id = $id; runtime = $runtime; data = $document.userDataDir
    }
}

function Test-Storage($Cases) {
    $a = New-TestProfile $Cases.projects[0]
    $b = New-TestProfile $Cases.projects[1]
    Assert-Result ($a.id -ne $b.id -and $a.data -ne $b.data -and $a.runtime -ne $b.runtime) '相似名称的分身相互独立'

    # 只写哨兵，验证同名存储互不覆盖、独有文件和运行记录不串用。
    $files = 'Default\Preferences', 'Default\Network\Cookies', 'Default\Local Storage\leveldb\CURRENT', 'Default\IndexedDB\test\CURRENT'
    foreach ($item in $a, $b) {
        foreach ($file in $files) {
            $path = Join-Path $item.data $file
            [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
            [IO.File]::WriteAllText($path, $item.id)
        }
        [IO.File]::WriteAllText((Join-Path $item.data "Default\$($item.name).only"), $item.id)
        Write-AtomicJson (Join-Path $item.runtime 'instance.json') @{ name = $item.name }
    }
    foreach ($item in $a, $b) {
        $peer = if ($item.id -eq $a.id) { $b } else { $a }
        $data = (Read-ValidatedJson $item.path 'profile').userDataDir
        foreach ($file in $files) {
            Assert-Result ([IO.File]::ReadAllText((Join-Path $data $file)) -ceq $item.id) "$($item.name) 独立 $file"
        }
        Assert-Result (![IO.File]::Exists((Join-Path $data "Default\$($peer.name).only"))) '看不到另一分身独有文件'
        $runtime = Start-FromSaved $item.name
        Assert-Result ((Read-InstanceJson (Join-Path $runtime 'instance.json')).name -ceq $item.name) '只读到自己的运行记录'
    }

    foreach ($case in $Cases.bindings) {
        $p = Read-JsonFile $a.path
        if ($case.name) { $p.name = $case.name }
        $p.userDataDir = $case.dir
        if (!$case.relative) { $p.userDataDir = [IO.Path]::Combine($script:DataRoot, $case.dir) }
        if ($case.valid) {
            Assert-Result ((Resolve-ProfileInstance $p $a.name) -eq $a.runtime -and
                $p.userDataDir -ceq $a.data) "规范化同一目录 $($case.dir)"
        } else {
            Assert-Rejected { Resolve-ProfileInstance $p $a.name } '分身与目录不符' $a.data
        }
    }

    $copy = Join-Path $script:DataRoot '副本'
    Copy-Item -LiteralPath $a.dir -Destination $copy -Recurse -Force
    $path = Join-Path $copy 'profile.json'
    $idPath = Join-Path $copy '.profile-id'
    Assert-Rejected { Start-FromSaved '副本' } '分身与目录不符' '副本'
    $p = Read-JsonFile $path
    $p.name = '副本'
    $p.userDataDir = Join-Path $copy 'profile'
    Write-AtomicJson $path $p
    Assert-Rejected { Start-FromSaved '副本' } '分身 ID 重复' $a.name
    Assert-Result ([IO.File]::ReadAllText($idPath) -ceq $a.id) '拒绝副本后不擅自重置 ID'
    [IO.File]::WriteAllText($idPath, $a.id.ToUpperInvariant() + "`r`n")
    Assert-Rejected { Start-FromSaved '副本' } '分身 ID 重复' $a.name
    [IO.File]::WriteAllText($idPath, 'broken')
    Assert-Rejected { Start-FromSaved '副本' } '分身 ID 损坏' $idPath
    [IO.File]::Delete($idPath)
    $fresh = Start-FromSaved '副本'
    Assert-Result ([IO.Directory]::Exists($fresh) -and $fresh -ne $a.runtime -and $fresh -ne $b.runtime -and
        (Start-FromSaved $a.name) -eq $a.runtime) '只移除副本 ID 后分配新目录，原分身不变'
}

function Test-Runner([string]$Dir, $Reports) {
    # 在临时目录用小脚本模拟套件，检查实际入口的顺序、退出码和失败清单，不递归运行真套件。
    $index = 0
    foreach ($case in $Reports) {
        $index++
        $work = Join-Path $Dir "runner-$index"
        [void][IO.Directory]::CreateDirectory($work)
        $runner = Join-Path $work 'run-all-windows.ps1'
        [IO.File]::Copy((Join-Path $PSScriptRoot 'run-all-windows.ps1'), $runner)
        $expected = @()
        foreach ($suite in 'p0', 'p1-resources', 'config-validation', 'isolation', 'lifecycle', 'browser') {
            $issue = $case.issues.$suite
            if ($issue -eq 'missing') { continue }
            $stub = "'called $suite'"
            if ($issue -eq 'throw') { $stub += "; throw 'fixture error'" }
            if ($issue -eq 'exit') { $stub += '; exit 9' }
            $fileName = if ($suite -eq 'browser') { 'browser-matrix-windows.ps1' } else { "$suite-windows.ps1" }
            [IO.File]::WriteAllText((Join-Path $work $fileName), $stub)
            if (!$case.only -or $case.only -eq $suite) { $expected += "called $suite" }
        }
        $options = @{}
        if ($case.only) { $options.Only = $case.only }
        $lines = @(& $runner @options 6>&1)
        $code = $LASTEXITCODE
        $text = $lines -join "`n"
        $calls = @($lines | Where-Object { $_ -like 'called *' })
        Assert-Result (($calls -join ',') -ceq ($expected -join ',')) "入口 $index 选跑及顺序"
        Assert-Result ($code -eq [int]($case.failed.Count -gt 0)) "入口 $index 退出码"
        $summary = "通过 $($case.passed)，失败 $($case.failed.Count)，跳过 $($case.skipped)"
        Assert-Result ($text.Contains($summary)) "入口 $index 应汇总 $summary，实际为 $text"
        foreach ($failed in $case.failed) {
            Assert-Result ($text.Contains('失败清单') -and $text.Contains("$failed - ")) "入口 $index 列出失败 $failed"
        }
    }
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('分身 isolation ' + [guid]::NewGuid().ToString('N'))
$script:CfgPath = Join-Path $testRoot 'config.json'
$script:DataRoot = Join-Path $testRoot 'data'
[void][IO.Directory]::CreateDirectory($testRoot)
try {
    $cases = Read-JsonFile (Join-Path $PSScriptRoot 'isolation-cases.json')
    Test-ConfigMigration
    Test-ProfileMigration
    Test-Storage $cases
    Test-Runner $testRoot $cases.reports
    foreach ($pattern in '*.tmp', '*.migrate.lock') {
        Assert-Result (![IO.Directory]::GetFiles($testRoot, $pattern, 'AllDirectories').Length) "无残留 $pattern"
    }
    Write-Ok '存储隔离、迁移校验、拒绝写入与套件汇总检查完成'
} finally {
    [IO.Directory]::Delete($testRoot, $true)
}
# Test-Runner 最后一个故障样例的退出码不应传给调用者。
exit 0
