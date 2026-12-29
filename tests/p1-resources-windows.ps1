# Windows PowerShell 5.1 / PowerShell 7。仅使用临时目录和测试子进程，不启动浏览器。
param([string]$WorkerRoot)
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw '请在 Windows 运行本测试' }
$src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
. (Join-Path $src 'fingerprint.ps1')

if ($WorkerRoot) {
    $script:RuntimeRoot = $WorkerRoot
    $workerSlot = Enter-StartSlot '子进程' 2 15000
    try {
        [IO.File]::WriteAllText((Join-Path $WorkerRoot 'entered'), [string]$PID)
    } finally { $workerSlot.Dispose() }
    exit 0
}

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

$script:DataRoot = Join-Path ([IO.Path]::GetTempPath()) ("资源测试 " + [guid]::NewGuid().ToString('N'))
$script:RuntimeRoot = Join-Path $script:DataRoot '_runtime'
. (Join-Path $src 'monitor.ps1') -RuntimeRoot $script:RuntimeRoot -IntervalSeconds 15

function Test-StartQueue {
    $first = $second = $worker = $null
    $entered = Join-Path $script:RuntimeRoot 'entered'
    try {
        $orphan = Join-Path $script:RuntimeRoot 'start-000000000000000001-00000000000000000000000000000001.wait'
        [IO.File]::WriteAllText($orphan, '')
        $first = Enter-StartSlot '甲' 2
        Assert-Result (![IO.File]::Exists($orphan)) '异常退出遗留的无主排队文件不挡住单次启动'
        $second = Enter-StartSlot '乙' 2
        Assert-Result ($first.Name -ne $second.Name) '两个不同的启动名额'
        $line = Join-WindowsArguments @(
            '-NoLogo','-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass',
            '-File',$PSCommandPath,'-WorkerRoot',$script:RuntimeRoot
        )
        $worker = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList $line -PassThru -WindowStyle Hidden
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.Directory]::GetFiles($script:RuntimeRoot, 'start-*.wait').Length) {
            if ($worker.HasExited -or $clock.ElapsedMilliseconds -gt 10000) { throw '子进程没有进入队列' }
            Start-Sleep -Milliseconds 50
        }

        function Test-StartCancelled { return $false }
        Assert-Rejected { Enter-StartSlot '超时' 2 300 } '排队超时'
        function Test-StartCancelled { return $true }
        Assert-Rejected { Enter-StartSlot '取消' 2 } '已取消'
        Assert-Result ([IO.Directory]::GetFiles($script:RuntimeRoot, 'start-*.wait').Length -eq 1) '超时和取消均撤票'
        Assert-Result (![IO.File]::Exists($entered)) '跨启动器排队，不能提前进入'
        $second.Dispose()
        $second = $null
        Assert-Result ($worker.WaitForExit(10000) -and $worker.ExitCode -eq 0) '释放一个名额后子进程进入'
        Assert-Result ([IO.File]::ReadAllText($entered) -eq [string]$worker.Id) '由独立进程获取名额'
        Assert-Result (![IO.Directory]::GetFiles($script:RuntimeRoot, 'start-*.wait').Length) '入场后撤票'
        $second = Enter-StartSlot '复用' 2
    } finally {
        if ($first) { $first.Dispose() }
        if ($second) { $second.Dispose() }
        if ($worker) { [void]$worker.WaitForExit(16000); $worker.Dispose() }
    }

    # 启动准备失败必须归还名额和分身锁。替身阻断真实进程创建。
    function Start-Process { throw '禁止启动浏览器' }
    function Get-BrowserOwners { throw '模拟启动准备失败' }
    $script:Resources = Get-ResourcePolicy @{ maxConcurrentStarts = 1 }
    $testProfile = @{ name = '测试甲'; userDataDir = Join-Path $script:DataRoot '测试甲\profile' }
    [void][IO.Directory]::CreateDirectory($testProfile.userDataDir)
    Assert-Rejected { Start-Fingerprint $testProfile $testProfile.name } '模拟启动准备失败'
    $slot = Enter-StartSlot '回收' 1 300
    try {
        $path = Resolve-ProfileInstance $testProfile $testProfile.name
        $lock = Open-InstanceLock (Join-Path $path 'instance.lock')
        Assert-Result ($null -ne $lock) '准备失败时释放分身锁'
        try { Start-Fingerprint $testProfile $testProfile.name } finally { $lock.Dispose() }
        Assert-Result (![IO.File]::Exists((Join-Path $path 'instance.json'))) '重复启动不排队、不登记假实例'
    } finally { $slot.Dispose() }
}

function Test-MemoryFallback {
    $path = Join-Path $script:RuntimeRoot 'fallback'
    [void][IO.Directory]::CreateDirectory($path)
    $entry = @{
        path = $path; policy = Get-ResourcePolicy $null
        run = @{ name = '测试乙'; runId = 'two'; browserPid = 100001; state = 'DEGRADED'; port = 0 }
    }
    function Test-InstanceProcess($ProcessId) { return $ProcessId -eq 100001 }
    function Get-CimInstance($ClassName, $Property, $OperationTimeoutSec) {
        if ($ClassName -eq 'Win32_Process') {
            if ($Property -contains 'CommandLine') { throw '模拟查询失败' }
            return [pscustomobject]@{ ProcessId = 100001; ParentProcessId = 1; CreationDate = [datetime]::UtcNow; Name = 'test' }
        }
        return [pscustomobject]@{ IDProcess = 100001; WorkingSetPrivate = 2MB }
    }
    Write-MemorySamples @{ sample = $entry }
    $events = @([IO.File]::ReadAllLines((Join-Path $path 'memory.jsonl')) | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-Result ($events[0].event -eq 'SAMPLE' -and $events[0].privateWorkingSetMiB -eq 2) '扩展查询失败仍采集 P0 内存'
    Assert-Result ($events[1].event -eq 'IDLE_SKIPPED' -and $events[1].reason -match '模拟查询失败') '回退后禁止空闲动作'
}

function Test-IdleManagement {
    $now = [datetime]::UtcNow
    $run = [pscustomobject]@{
        name = '测试甲'; runId = 'one'; state = 'DEGRADED'; port = 0
        browserPid = 100001; browserStarted = [string]$now.Ticks
        userDataDir = 'test'; resources = [pscustomobject]@{ idleTimeoutMinutes = 1; idleAction = 'notify' }
    }
    $root = @{ ProcessId = 100001; SessionId = 7; CreationDate = $now; Name = 'browser' }
    $page = @{
        ProcessId = 100002; ParentProcessId = 100001; CreationDate = $now; Name = 'renderer'
        CommandLine = 'test --type=renderer --flag'; KernelModeTime = 0; UserModeTime = 10
        ReadTransferCount = 1; WriteTransferCount = 2
    }
    $rows = @{ 100001 = $root; 100002 = $page }
    $rows[[int]$PID] = @{ SessionId = 7 }
    $tree = @(Get-ProcessTree $run $rows @{ 100001 = @($page) } @{} $false)
    $desktop = @{ foregroundPid = 100003; lastInput = 42 }
    $entry = @{ run = $run; path = $script:RuntimeRoot; policy = Get-ResourcePolicy $run.resources }
    $sample = Get-IdleObservation $run $tree $rows $desktop
    Assert-Result (![string]::IsNullOrEmpty($sample)) '无焦点且信号完整'
    Assert-Rejected { Get-IdleObservation $run $tree $rows $null } '信号不可用'
    Assert-Rejected { Get-IdleObservation $run @($tree[0]) $rows $desktop } '渲染进程'
    $root.SessionId = 8
    Assert-Rejected { Get-IdleObservation $run $tree $rows $desktop } '会话'
    $root.SessionId = 7
    foreach ($field in 'UserModeTime','KernelModeTime','ReadTransferCount','WriteTransferCount') {
        $before = $page[$field]
        $page[$field]++
        Assert-Result ((Get-IdleObservation $run $tree $rows $desktop) -cne $sample) "页面活动 $field"
        $page[$field] = $null
        Assert-Rejected { Get-IdleObservation $run $tree $rows $desktop } '数据缺失'
        $page[$field] = $before
    }
    $desktop.lastInput++
    Assert-Result ((Get-IdleObservation $run $tree $rows $desktop) -cne $sample) '其他窗口键鼠输入也会重置'
    $desktop.foregroundPid = $run.browserPid
    Assert-Result ($null -eq (Get-IdleObservation $run $tree $rows $desktop)) '前台实例不计时'
    $desktop.foregroundPid = 100003
    Assert-Result (!(Test-IdleTimeout $entry $sample 0 15)) '首个样本不能触发'
    Assert-Result (!(Test-IdleTimeout $entry $sample 60000 15)) '采样中断后重新计时'
    Assert-Result (!(Test-IdleTimeout $entry 'changed' 80000 15)) '活动变化后重新计时'
    Assert-Result (!(Test-IdleTimeout $entry 'changed' 110000 15)) '未满阈值'
    Assert-Result (Test-IdleTimeout $entry 'changed' 140000 15) '恰到阈值'
    Assert-Result (!(Test-IdleTimeout $entry 'changed' 155000 15)) '同一段空闲只提醒一次'
    Assert-Result (!(Test-IdleTimeout $entry $null 170000 15) -and !$entry.idle) '前台清零'

    # 只模拟系统边界，使用真实计时、事件写入和正常关闭分支。
    function Get-DesktopActivity { return $desktop }
    function Get-BrowserOwners { [pscustomobject]@{ ProcessId = $ownerId } }
    function Get-ProcessSnapshot($ById, $Children) {
        foreach ($key in $rows.Keys) { $ById[$key] = $rows[$key] }
        $Children[100001] = @($page)
    }
    function Test-IdleCloseWindow { return $safeWindow }
    function Get-Process { return $fakeBrowser }
    $fakeBrowser = [pscustomobject]@{ Id = $run.browserPid; StartTime = $now; HasExited = $false; calls = 0 }
    $fakeBrowser | Add-Member ScriptMethod Dispose { return }
    $fakeBrowser | Add-Member ScriptMethod CloseMainWindow { $this.calls++; return $true }
    $ownerId = $run.browserPid
    $safeWindow = $true
    $script:MonitorClock = @{ ElapsedMilliseconds = 0L }
    $log = Join-Path $entry.path 'memory.jsonl'
    function Read-TestEvents {
        foreach ($line in [IO.File]::ReadAllLines($log)) { $line | ConvertFrom-Json }
    }
    $entry.policy.idleTimeoutMinutes = 0
    Update-InstanceIdle $entry $tree $rows $true $false
    Assert-Result (!$entry.idle -and ![IO.File]::Exists($log)) '0 关闭空闲管理'
    Write-AtomicJson (Join-Path $entry.path 'instance.json') $run
    $entry.policy.idleTimeoutMinutes = 1
    foreach ($ms in 0,15000,30000,45000,60000,75000) {
        $script:MonitorClock.ElapsedMilliseconds = $ms
        Update-InstanceIdle $entry $tree $rows $true $false
    }
    $events = @(Read-TestEvents)
    Assert-Result ($events.Count -eq 2 -and $events[0].event -eq 'IDLE_NOTIFY' -and
        $events[1].event -eq 'IDLE' -and $run.state -ceq 'idle' -and $fakeBrowser.calls -eq 0) '默认仅提醒一次'
    Update-InstanceIdle $entry $tree $rows $false $false
    Update-InstanceIdle $entry $tree $rows $false $false
    $events = @(Read-TestEvents)
    Assert-Result (!$entry.idle -and $events.Count -eq 3 -and $events[2].event -eq 'IDLE_SKIPPED' -and
        $events[2].reason -and $run.state -ceq 'idle') '缺失样本不假报恢复，连续失败只记一次原因'
    $desktop.foregroundPid = $run.browserPid
    Update-InstanceIdle $entry $tree $rows $true $false
    Assert-Result ($run.state -ceq 'degraded') '纯命令行模式恢复活动后仍为降级'
    $desktop.foregroundPid = 100003

    Assert-Rejected { Request-IdleClose $entry $sample } '未授权'
    $run.resources.idleAction = 'close'
    $entry.policy = Get-ResourcePolicy $run.resources
    $ownerId++
    Assert-Rejected { Request-IdleClose $entry $sample } '目录归属'
    $ownerId = $run.browserPid
    $fakeBrowser.StartTime = $now.AddSeconds(1)
    Assert-Rejected { Request-IdleClose $entry $sample } '进程身份'
    $fakeBrowser.StartTime = $now
    $safeWindow = $false
    Assert-Rejected { Request-IdleClose $entry $sample } '最小化'
    $safeWindow = $true
    Assert-Rejected { Request-IdleClose $entry $sample } '活动变化'
    Assert-Result ($fakeBrowser.calls -eq 0) '保护检查失败不请求关闭'
    foreach ($ms in 90000,105000,120000,135000,150000,165000) {
        $script:MonitorClock.ElapsedMilliseconds = $ms
        Update-InstanceIdle $entry $tree $rows $true $false
    }
    $events = @(Read-TestEvents)
    Assert-Result ($fakeBrowser.calls -eq 1 -and $events[-1].event -eq 'IDLE_CLOSE_REQUESTED') '只请求正常关闭，不假报退出'
    $entry.run = Read-InstanceJson (Join-Path $entry.path 'instance.json')
    Assert-Rejected { Request-IdleClose $entry $sample } '已请求过'
    Assert-Result ($fakeBrowser.calls -eq 1) '监控重启也不重复请求'
}

function Test-LaunchCompletion {
    $waits = @{ prompts = 0; seconds = 0 }
    function Read-Host { $waits.prompts++ }
    function Start-Sleep([int]$Seconds) { $waits.seconds += $Seconds }
    $script:Resources = Get-ResourcePolicy $null
    $script:Logging = Get-LoggingPolicy $null
    $script:LauncherDebug = $false
    Complete-Launch $true
    Complete-Launch $true -Shortcut
    Assert-Result (!$waits.prompts -and !$waits.seconds) '旧配置和快捷方式就绪后立即退出'
    Complete-Launch $false
    Complete-Launch $false -Shortcut
    Assert-Result ($waits.prompts -eq 2) '未就绪时保留窗口'
    $script:LauncherDebug = $true
    Complete-Launch $true -Shortcut
    $script:LauncherDebug = $false
    $script:Logging = Get-LoggingPolicy @{ level = 'debug' }
    Complete-Launch $true
    Assert-Result ($waits.prompts -eq 4) '两种调试模式均保留窗口'
    $script:Logging = Get-LoggingPolicy $null
    $script:Resources = Get-ResourcePolicy @{ autoCloseLauncher = $false }
    Complete-Launch $true
    Complete-Launch $true -Shortcut
    Assert-Result ($waits.prompts -eq 5 -and $waits.seconds -eq 1) '显式 false 恢复旧等待方式'
}

function Test-Logging {
    $policy = Get-LoggingPolicy $null
    Assert-Result ($policy.level -eq 'warn' -and $policy.maxFileSizeMB -eq 5 -and
        $policy.maxFiles -eq 3 -and $policy.redactUrls) '旧配置日志默认值'
    Assert-Rejected { Get-LoggingPolicy @{ level = 'trace' } } 'level'
    Assert-Rejected { Get-LoggingPolicy @{ maxFileSizeMB = 0 } } 'maxFileSizeMB'
    Assert-Rejected { Get-LoggingPolicy @{ maxFiles = 1.5 } } 'maxFiles'
    Assert-Rejected { Get-LoggingPolicy @{ redactUrls = 'false' } } 'redactUrls'
    $path = Join-Path $script:RuntimeRoot 'logs'
    [void][IO.Directory]::CreateDirectory($path)
    $log = Join-Path $path 'monitor.log'
    $url = 'https://user:pwd@host.invalid:8443/private?key=secret#part'
    $sensitive = "$url latitude=12.3456 longitude=-98.7654"
    Write-LogLine $log 'info' $policy 'info'
    Assert-Result (![IO.File]::Exists($log)) '默认过滤 info'
    Write-LogLine $log $sensitive $policy 'warn'
    Assert-Result ([IO.File]::ReadAllText($log) -notmatch 'host|pwd|secret|12\.3456|98\.7654') '监控日志脱敏'
    Assert-Result ((Protect-LogMessage $url $false) -eq 'https://host.invalid:8443') '最多保留来源'
    Assert-Result ((Protect-LogMessage '12.3456, -98.7654' $false) -eq '[location]') '坐标始终隐藏'

    $run = @{ name = '测试日志'; runId = 'rotate'; browserPid = 1
        logging = Get-LoggingPolicy @{ level = 'error'; maxFileSizeMB = (1KB / 1MB) } }
    Set-InstanceState $run $path 'created'
    Set-InstanceState $run $path 'starting'
    Set-InstanceState $run $path 'FAILED' $sensitive
    $memory = Join-Path $path 'memory.jsonl'
    foreach ($file in $memory, (Join-Path $path 'instance.json')) {
        Assert-Result ([IO.File]::ReadAllText($file) -notmatch 'host|pwd|secret|12\.3456|98\.7654') '失败原因脱敏'
    }
    foreach ($i in 1..4) {
        Write-InstanceEvent $run $path 'SAMPLE' @{ privateWorkingSetMiB = $i; padding = 'x' * 570 }
    }
    Assert-Result (((Get-LogArchiveNumbers $memory) -join ',') -eq '2,1') '当前文件和两份归档'
    foreach ($file in $memory, "$memory.1", "$memory.2") {
        Assert-Result ([IO.FileInfo]::new($file).Length -le 1024) '按字节轮转'
    }
    # 用隔离的配置运行离线统计，避免读取真实分身。
    $tempSrc = Join-Path $script:DataRoot 'src'
    [void][IO.Directory]::CreateDirectory($tempSrc)
    foreach ($file in 'logging.ps1','profile-stats.ps1') {
        [IO.File]::Copy((Join-Path $src $file), (Join-Path $tempSrc $file))
    }
    Write-AtomicJson (Join-Path $script:DataRoot 'config.json') @{ dataRoot = $script:DataRoot }
    $summary = & (Join-Path $tempSrc 'profile-stats.ps1') -Name $run.name
    Assert-Result ($summary.Samples -eq 3 -and $summary.AvgMiB -eq 3 -and $summary.LastMiB -eq 4) '跨归档连续统计'
    $run.logging.maxFiles = 1
    Write-InstanceEvent $run $path 'SAMPLE' @{ privateWorkingSetMiB = 5; padding = 'x' * 570 }
    Assert-Result (!(Get-LogArchiveNumbers $memory) -and
        (Read-InstanceJson $memory).privateWorkingSetMiB -eq 5) '仅保留当前文件'
}

try {
    [void][IO.Directory]::CreateDirectory($script:RuntimeRoot)
    $defaults = Get-ResourcePolicy $null
    Assert-Result ($defaults.maxConcurrentStarts -eq 2 -and $defaults.idleTimeoutMinutes -eq 30 -and
        $defaults.idleAction -ceq 'notify' -and $defaults.autoCloseLauncher) '旧配置的代码默认值'
    Assert-Rejected { Get-ResourcePolicy @{ autoCloseLauncher = 'false' } } 'autoCloseLauncher'
    Assert-Rejected { Get-ResourcePolicy @{ maxConcurrentStarts = 0 } } 'maxConcurrentStarts'
    Assert-Rejected { Get-ResourcePolicy @{ maxConcurrentStarts = 1.5 } } 'maxConcurrentStarts'
    Assert-Rejected { Get-ResourcePolicy @{ idleTimeoutMinutes = -1 } } 'idleTimeoutMinutes'
    Assert-Rejected { Get-ResourcePolicy @{ idleAction = 'kill' } } 'idleAction'
    Test-StartQueue
    Test-MemoryFallback
    Test-IdleManagement
    Test-LaunchCompletion
    Test-Logging
    Write-Ok 'P1-05 / P1-06 / P1-09 / P1-10 无浏览器回归检查完成'
} finally {
    if ([IO.Directory]::Exists($script:DataRoot)) { [IO.Directory]::Delete($script:DataRoot, $true) }
}
