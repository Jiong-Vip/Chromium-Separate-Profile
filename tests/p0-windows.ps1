# 在 Windows PowerShell 5.1 或 PowerShell 7 下运行，不启动浏览器或读取实际分身数据。
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw '请在 Windows 运行本测试' }
$src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
. (Join-Path $src 'fingerprint.ps1')
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("分身 test " + [guid]::NewGuid().ToString('N'))
$script:DataRoot = $testRoot
$script:RuntimeRoot = Join-Path $script:DataRoot '_runtime'
. (Join-Path $src 'monitor.ps1') -RuntimeRoot $script:RuntimeRoot

function Assert-Result([bool]$Ok, [string]$Label) {
    if (!$Ok) { throw "未通过：$Label" }
}
function Assert-Rejected([scriptblock]$Action, [string]$Pattern) {
    try { & $Action | Out-Null } catch {
        if ($_.Exception.Message -match $Pattern) { return }
        throw
    }
    throw "应当拒绝：$Pattern"
}

$script:Cfg = @{
    cdp = @{ enabled = $true; portBase = 0 }
    flags = @{ common = @('--no-first-run', '--force-color-profile=srgb', '--disable-features=A,B') }
    extensions = @{ enabled = $true; templateName = 'base'; pinnedToToolbar = $false }
}
$script:ExtEnabled = $true
$dir = Join-Path $script:DataRoot 'Aa'
$p = [ordered]@{
    name = 'Aa'; userDataDir = Join-Path $dir 'profile'; userAgent = 'Example UA'
    uiLocale = 'en'; accepted = 'en-US,en'; maximized = $true; startUrl = 'https://example.invalid/'
    extraFlags = @('--no-first-run', '--force-color-profile=display-p3', '--disable-features=B,C')
}
try {
    $flags = @(New-ChromeArgs $p 9512)
    Assert-Result ($flags[-1] -eq 'about:blank') 'CDP 空白启动页'
    Assert-Result (@($flags -eq '--no-first-run').Count -eq 1) '重复开关'
    Assert-Result ($flags -contains '--disable-features=A,B,C') '功能合并'
    Assert-Result ($flags -contains '--force-color-profile=display-p3' -and
        $flags -notcontains '--force-color-profile=srgb') '分身覆盖'
    Assert-Result ((Join-WindowsArguments $flags).Contains('"--user-agent=Example UA"')) '带空格参数'
    foreach ($bad in @('--User-Data-Dir=D:\other', '--remote-debugging-port=1234',
            '--remote-debugging-pipe', '--profile-directory=Other', '--remote-allow-origins=*')) {
        $p.extraFlags = @($bad)
        Assert-Rejected { New-ChromeArgs $p 0 } '不可覆盖'
    }
    $p.extraFlags = @('--enable-features=B')
    Assert-Rejected { New-ChromeArgs $p 0 } '同时出现在'
    $p.extraFlags = @('--foo=x', '--foo=y')
    Assert-Rejected { New-ChromeArgs $p 0 } '不同的值'
    $p.extraFlags = @('--foo=x --user-data-dir=D:\other')
    Assert-Rejected { New-ChromeArgs $p 0 } '每项应为'
    $p.extraFlags = @()
    Assert-Result (@(New-ChromeArgs $p)[-1] -eq $p.startUrl) '降级启动页'

    [void][IO.Directory]::CreateDirectory($p.userDataDir)
    $runtime = Resolve-ProfileInstance $p 'Aa'
    $copyDir = Join-Path $script:DataRoot 'BB'
    $copy = @{ name = 'BB'; userDataDir = $p.userDataDir }
    [void][IO.Directory]::CreateDirectory((Join-Path $copyDir 'profile'))
    Assert-Rejected { Resolve-ProfileInstance $copy 'BB' } '目录不符'
    $copy.userDataDir = Join-Path $copyDir 'profile'
    [IO.File]::Copy((Join-Path $dir '.profile-id'), (Join-Path $copyDir '.profile-id'))
    Assert-Rejected { Resolve-ProfileInstance $copy 'BB' } 'ID 重复'
    [IO.File]::Delete((Join-Path $copyDir '.profile-id'))
    Assert-Result ((Resolve-ProfileInstance $copy 'BB') -ne $runtime) '副本分配独立 ID'
    $lockPath = Join-Path $runtime 'instance.lock'
    $lock = Open-InstanceLock $lockPath
    try { Assert-Result ($null -eq (Open-InstanceLock $lockPath)) '运行锁排他' } finally { $lock.Dispose() }
    $ticks = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    Assert-Result (Test-InstanceProcess $PID $ticks) '进程身份'
    Assert-Result (!(Test-InstanceProcess $PID '1')) '过期的 PID 记录'

    $first = Get-DebugPort
    try {
        $script:Cfg.cdp.portBase = $first.port
        $script:Cfg.cdp.portSpan = 1
        $second = Get-DebugPort
        try { Assert-Result ($first.port -ne $second.port) '首选范围被占用后由系统分配' }
        finally { $second.listener.Stop(); $second.guard.ReleaseMutex(); $second.guard.Dispose() }
    } finally { $first.listener.Stop(); $first.guard.ReleaseMutex(); $first.guard.Dispose() }

    $now = [datetime]::UtcNow
    $rootRow = @{ ProcessId = 10; ParentProcessId = 1; CreationDate = $now; Name = 'browser' }
    $child = @{ ProcessId = 11; ParentProcessId = 10; CreationDate = $now.AddSeconds(1); Name = 'renderer' }
    $unrelated = @{ ProcessId = 12; ParentProcessId = 10; CreationDate = $now.AddSeconds(-1); Name = 'old' }
    $rows = @{ 10 = $rootRow; 11 = $child; 12 = $unrelated }
    $tree = @(Get-ProcessTree @{ browserPid = 10 } $rows @{ 10 = @($child,$unrelated) } @{ 10 = 123 } $false)
    Assert-Result ($tree.Count -eq 2 -and $tree.pid -notcontains 12) '父 PID 复用过滤'
    Assert-Result ($tree[0].privateWorkingSetBytes -eq 123 -and
        $null -eq $tree[1].privateWorkingSetBytes) '缺失计数器保留 null'

    $script:Cfg.extensions.sourceProfile = Join-Path $script:DataRoot 'old'
    [void][IO.Directory]::CreateDirectory((Join-Path $script:Cfg.extensions.sourceProfile 'Default'))
    $source = Get-ExtSource
    Assert-Result ($source -eq (Join-Path $script:DataRoot '_template\clean\base\unpacked')) '旧模板隔离'
    $script:Cfg.extensions.sourceProfile = ''
    foreach ($folder in 'allowed','blocked') {
        $path = Join-Path $source $folder
        [void][IO.Directory]::CreateDirectory($path)
        Write-AtomicJson (Join-Path $path 'manifest.json') @{ name = $folder; version = '1'; manifest_version = 3 }
    }
    New-ExtTemplate
    New-ExtTemplate  # 覆盖已有清单，验证原子替换。
    $p.extensionIds = @(Get-ProfileExtensionIds)
    Assert-Result ($p.extensionIds.Count -eq 2) '模板索引'
    Assert-Result (@(Get-EnabledExtensions $p).Count -eq 2) '旧配置无白名单时加载全部候选包'
    $ext = $script:Cfg.extensions
    $ext.allowedExtensions = @()
    Assert-Result (@(Get-EnabledExtensions $p).Count -eq 2) '空白名单兼容旧配置'
    $ext.allowedExtensions = @('blocked')
    $selected = @(Get-EnabledExtensions $p)
    Assert-Result ($selected.Count -eq 1 -and $selected[0].id -eq $p.extensionIds[1]) '按包目录名选择'
    Assert-Result (@(Get-ProfileExtensionIds).Count -eq 2) '筛选不缩减创建时的 ID 快照'
    $old = @{ extensionIds = @($p.extensionIds[0]) }
    Assert-Result (@(Get-EnabledExtensions $old).Count -eq 0) '白名单不向旧分身追加扩展'
    $ext.allowedExtensions = @('*')
    Assert-Result (@(Get-EnabledExtensions $p).Count -eq 0) '不作通配符匹配'
    $ext.allowedExtensions = 'allowed'
    Assert-Rejected { Get-EnabledExtensions $p } 'allowedExtensions'
    $ext.allowedExtensions = @(' ')
    Assert-Rejected { Get-EnabledExtensions $p } 'allowedExtensions'

    foreach ($pin in $false,$true) {
        $ext.pinnedToToolbar = $pin
        $ext.allowedExtensions = @($p.extensionIds[0])
        $ext.disabledExtensions = @()
        $selected = @(Get-EnabledExtensions $p)
        $path = Join-Path $source 'allowed'
        Assert-Result ($selected.Count -eq 1 -and $selected[0].path -eq $path) "按 ID 选择，固定=$pin"
        $argsList = @(New-ChromeArgs $p 0 @($selected.path))
        Assert-Result (@($argsList -like '--load-extension=*').Count -eq 1 -and
            $argsList -contains "--load-extension=$path") "只传入允许的路径，固定=$pin"
        $ext.disabledExtensions = @('allowed')
        $none = @(Get-EnabledExtensions $p)
        Assert-Result ($none.Count -eq 0) "按目录名禁用优先于白名单，固定=$pin"
        Initialize-ToolbarPins $p $none
        Assert-Result (!(Test-Path -LiteralPath (Join-Path $p.userDataDir 'Default'))) '无加载项不写固定偏好'
        $ext.allowedExtensions = @('blocked')
        $ext.disabledExtensions = @($p.extensionIds[1])
        Assert-Result (@(Get-EnabledExtensions $p).Count -eq 0) "按 ID 禁用优先于白名单，固定=$pin"
    }
    $ext.allowedExtensions = @()
    $ext.pinnedToToolbar = $false
    $script:Cfg.extensions.disabledExtensions = @($p.extensionIds[1])
    $enabled = @(Get-EnabledExtensions $p)
    Assert-Result ($enabled.Count -eq 1 -and $enabled[0].id -eq $p.extensionIds[0]) '不固定时仍执行禁用策略'
    Initialize-ToolbarPins $p $enabled
    $prefs = Join-Path $p.userDataDir 'Default\Preferences'
    Assert-Result (![IO.File]::Exists($prefs)) '不固定时不写偏好'
    $script:Cfg.extensions.pinnedToToolbar = $true
    $enabled = @(Get-EnabledExtensions $p)
    Initialize-ToolbarPins $p $enabled
    $pins = (Read-JsonFile $prefs).extensions.pinned_extensions
    Assert-Result ($pins.Count -eq 1 -and $pins[0] -eq $p.extensionIds[0]) '只固定已允许扩展'
    $ext.disabledExtensions = @()
    $ext.allowedExtensions = @('blocked')
    Initialize-ToolbarPins $p @(Get-EnabledExtensions $p)
    Assert-Result ((Read-JsonFile $prefs).extensions.pinned_extensions[0] -eq $pins[0]) '调整名单不覆盖已有偏好'

    # 第三个包的目录名与第一个包的 ID 相同，实际 ID 不同。
    $collision = Join-Path $source $p.extensionIds[0]
    [void][IO.Directory]::CreateDirectory($collision)
    Write-AtomicJson (Join-Path $collision 'manifest.json') @{ name = 'other'; version = '1'; manifest_version = 3 }
    New-ExtTemplate
    $ext.allowedExtensions = @($p.extensionIds[0])
    $fresh = @{
        name = 'Cc'; userDataDir = Join-Path $script:DataRoot 'Cc\profile'
        userAgent = $p.userAgent; uiLocale = $p.uiLocale; accepted = $p.accepted
    }
    Save-Profile $fresh
    $selected = @(Get-EnabledExtensions $fresh)
    Assert-Result ($fresh.extensionIds.Count -eq 3 -and $selected.Count -eq 1 -and
        $selected[0].id -eq $p.extensionIds[0]) '白名单中的 ID 不允许同名目录冒用'
    $newPins = (Read-JsonFile (Join-Path $fresh.userDataDir 'Default\Preferences')).extensions.pinned_extensions
    Assert-Result ($newPins.Count -eq 1 -and $newPins[0] -eq $selected[0].id) '新建固定列表与启动加载列表一致'
    Write-Ok 'P0 无浏览器回归检查完成'
} finally {
    if ([IO.Directory]::Exists($testRoot)) { [IO.Directory]::Delete($testRoot, $true) }
}
