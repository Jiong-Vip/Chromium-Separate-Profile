# Windows PowerShell 5.1 / PowerShell 7。临时注册表，真实锁与日志，进程启动用替身。
$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne 'Win32NT') { throw '请在 Windows 运行本测试' }
$src = Join-Path (Split-Path -Parent $PSScriptRoot) 'src'
. (Join-Path $src 'fingerprint.ps1')
. (Join-Path $src 'manage.ps1')
$script:RuntimeRoot = Join-Path ([IO.Path]::GetTempPath()) ('生命周期 ' + [guid]::NewGuid().ToString('N'))
. (Join-Path $src 'monitor.ps1') -RuntimeRoot $script:RuntimeRoot -IntervalSeconds 15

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
function New-TestRuntime {
    $dir = Join-Path $script:RuntimeRoot ([guid]::NewGuid().ToString('N'))
    [void][IO.Directory]::CreateDirectory($dir)
    return $dir
}
function Read-Events([string]$Dir) {
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $Dir 'memory.jsonl'))) { $line | ConvertFrom-Json }
}

function Test-LifecycleRules($Cases) {
    $states = $Cases.transitions.PSObject.Properties.Name
    Assert-Result ($states.Count -eq 8 -and $script:InstanceTransitions.Count -eq 8) '八个统一状态'
    foreach ($from in $states) {
        foreach ($to in ($states + 'unknown')) {
            Assert-Result ((Test-InstanceTransition $from $to) -eq ($to -in $Cases.transitions.$from)) "$from -> $to"
        }
    }
    Assert-Result (!(Test-InstanceTransition 'unknown' 'ready')) '未知源状态'
    Assert-Result ((Get-InstanceState @{}) -ceq 'closed') '旧登记无状态'
    Assert-Result ((Get-InstanceState @{ state = 'EXITING' }) -ceq 'closing') '旧退出状态'
    foreach ($case in $Cases.staleCases) {
        $run = @{ state = $case.state }
        if (!$case.unregistered) {
            $run.browserPid = $Cases.browser.pid
            $run.browserStarted = $Cases.browser.started
        }
        Assert-Result ((Test-InstanceStale $run $case.observed) -eq $case.stale) $case.name
    }
}

function Test-RegistryAndIdle($Cases) {
    $dir = New-TestRuntime
    $record = Join-Path $dir 'instance.json'
    $lock = Open-InstanceLock (Join-Path $dir 'instance.lock')
    try {
        $run = [ordered]@{
            name = '测试 A'; runId = 'one'; profileId = Split-Path $dir -Leaf
            browserPid = 10001; browserStarted = [string][datetime]::UtcNow.Ticks; port = 9123
        }
        foreach ($state in 'created','starting','ready') {
            Set-InstanceState $run $dir $state
            Assert-Result ((Read-InstanceJson $record).state -ceq $state) "原子登记 $state"
        }
        $original = [IO.File]::ReadAllText($record)
        Assert-Rejected { Set-InstanceState $run $dir 'closed' 'https://example.invalid/secret' } 'ready -> closed'
        $other = Read-InstanceJson $record
        $other.runId = 'other'
        Assert-Rejected { Set-InstanceState $other $dir 'closing' } '非法实例状态迁移'
        Assert-Result ([IO.File]::ReadAllText($record) -ceq $original -and $run.state -ceq 'ready') '拒绝不改登记'
        $invalid = @(Read-Events $dir | Where-Object { $_.event -eq 'INVALID_TRANSITION' })
        Assert-Result ($invalid.Count -eq 2 -and $invalid[0].from -ceq 'ready' -and $invalid[0].to -ceq 'closed' -and
            $invalid[0].reason -match '非法' -and $invalid[0].reason -notmatch 'secret') '拒绝原因与脱敏'

        # 从实际 monitor 入口调用。只替换桌面信号，沿用原计时器、通知和恢复判定。
        function Get-DesktopActivity { return @{} }
        function Get-IdleObservation { return $signal.value }
        $signal = @{ value = 'unchanged' }
        $entry = @{ run = Read-InstanceJson $record; path = $dir; policy = Get-ResourcePolicy @{ idleTimeoutMinutes = 1 } }
        $script:MonitorClock = @{ ElapsedMilliseconds = 0L }
        foreach ($ms in 0,15000,30000,45000,60000,75000) {
            $script:MonitorClock.ElapsedMilliseconds = $ms
            Update-InstanceIdle $entry @() @{} $true $true
        }
        Assert-Result ((Read-InstanceJson $record).state -ceq 'idle') '超时进入空闲'
        $script:MonitorClock.ElapsedMilliseconds = 150000
        Update-InstanceIdle $entry @() @{} $true $true
        Assert-Result ($entry.run.state -ceq 'idle') '采样停顿不是活动'
        $signal.value = 'new input'
        Update-InstanceIdle $entry @() @{} $true $true
        Assert-Result ((Read-InstanceJson $record).state -ceq 'ready') '活动恢复'
        Set-InstanceState $entry.run $dir 'EXITING' '等待本次代理退出'
        Set-InstanceState $entry.run $dir 'EXITING' '等待本次代理退出'
        Complete-Instance $entry.run $dir
        Assert-Result ($entry.run.state -ceq 'closed' -and ![IO.File]::Exists($record)) '退出清理活动登记'
        $rows = @(Read-Events $dir | Where-Object { $_.event -ne 'INVALID_TRANSITION' -and $_.event -ne 'IDLE_NOTIFY' })
        Assert-Result (($rows.to -join ',') -ceq 'created,starting,ready,idle,ready,closing,closed') '正常序列，无重复退出'
        $from = 'closed'
        foreach ($row in $rows) {
            $to = $row.to
            Assert-Result ($row.profile -ceq '测试 A' -and $row.runId -ceq 'one' -and $row.utc -and $row.reason -and
                $row.from -ceq $from -and $row.event -ceq $Cases.events.$to) "事件 $from -> $to"
            $from = $to
        }
        Assert-Result ($null -ne $rows[-1].durationSeconds) '旧统计可读取退出时长'
    } finally { $lock.Dispose() }
}

function Test-Recovery {
    $dir = New-TestRuntime
    $record = Join-Path $dir 'instance.json'
    $path = Join-Path $dir 'instance.lock'
    $ticks = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    $run = @{ name = '回收'; runId = 'old'; browserPid = $PID; browserStarted = $ticks; state = 'READY' }
    Write-AtomicJson $record $run
    $lock = Open-InstanceLock $path
    try {
        Assert-Result ([IO.File]::Exists($record)) '真实 PID 和启动时间一致，保留记录'
        $run.browserStarted = [string]([long]$ticks - 1)
        Write-AtomicJson $record $run
        Assert-Result (!(Open-InstanceLock $path) -and [IO.File]::Exists($record)) '拿不到锁不回收'
    } finally { $lock.Dispose() }
    $run.agentPid = $PID
    $run.agentStarted = $ticks
    Write-AtomicJson $record $run
    $lock = Open-InstanceLock $path
    try { Assert-Result ([IO.File]::Exists($record)) '旧代理未退出，保留登记' } finally { $lock.Dispose() }
    $run.agentPid = $null
    foreach ($state in 'READY','starting') {
        $run.state = $state
        Write-AtomicJson $record $run
        $lock = Open-InstanceLock $path
        try {
            Assert-Result (![IO.File]::Exists($record)) "回收 $state"
            $rows = @(Read-Events $dir)
            Assert-Result ($rows[-2].from -eq $state -and $rows[-2].to -ceq 'closing' -and
                $rows[-1].to -ceq 'closed' -and $rows[-1].reason -match 'stale') "记录 $state 的残留原因"
        } finally { $lock.Dispose() }
    }
    $run.Remove('state')
    Write-AtomicJson $record $run
    $lock = Open-InstanceLock $path
    try { Assert-Result (![IO.File]::Exists($record)) '旧无状态登记可回收' } finally { $lock.Dispose() }
    [IO.File]::WriteAllText($record, '{')
    Assert-Rejected { Open-InstanceLock $path } '.'
    [IO.File]::Delete($record)
    $lock = Open-InstanceLock $path
    try { Assert-Result ($null -ne $lock) '回收异常不泄漏锁' } finally { $lock.Dispose() }
}

function Test-LaunchPath([string]$Scenario) {
    # 保留 Start-Fingerprint 和 Invoke-CdpPatch，用替身生成本次 runId 的代理回执。
    $caseDir = New-TestRuntime
    $caseRecord = Join-Path $caseDir 'instance.json'
    $script:UseCdp = $Scenario -ne 'degraded'
    $script:ChromeExe = 'fake-browser'
    $script:Resources = Get-ResourcePolicy $null
    $script:Logging = Get-LoggingPolicy $null
    $script:Cfg = @{ cdp = @{} }
    if ($Scenario -eq 'timeout') { $script:Cfg.cdp.startupTimeoutMs = 1000 }
    $testProfile = @{ name = '启动路径'; userDataDir = Join-Path $caseDir 'profile' }
    $fake = @{ started = $false; killed = $false }
    function Resolve-ProfileInstance { return $caseDir }
    function Write-ProfileWarnings {}
    function Get-EnabledExtensions {}
    function New-ChromeArgs { return '--test' }
    function Get-NodePath { return 'fake-agent' }
    function Get-BrowserOwners { if ($fake.started) { return @{ ProcessId = 10101 } } }
    function Start-ProfileMonitor { if ($Scenario -eq 'monitorError') { throw '模拟监控不可用' } }
    function Wait-DebugListener {}
    function Get-DebugPort {
        $stub = [pscustomobject]@{}
        $stub | Add-Member ScriptMethod Stop { return }
        $stub | Add-Member ScriptMethod ReleaseMutex { return }
        $stub | Add-Member ScriptMethod Dispose { return }
        return @{ port = 9123; listener = $stub; guard = $stub }
    }
    function Start-Process($FilePath, $ArgumentList, $WindowStyle, [switch]$PassThru) {
        $registered = Read-InstanceJson $caseRecord
        Assert-Result ($registered.state -ceq 'starting') "启动 $FilePath 前已登记"
        $child = [pscustomobject]@{ Id = 10101; StartTime = [datetime]::UtcNow; HasExited = $false }
        $child | Add-Member ScriptMethod Dispose { return }
        $child | Add-Member ScriptMethod Kill { $fake.killed = $true }
        $child | Add-Member ScriptMethod WaitForExit { return $true }
        if ($FilePath -eq 'fake-browser') {
            if ($Scenario -eq 'spawnError') { throw '模拟进程创建失败' }
            $fake.started = $true
        } else {
            Assert-Result ($FilePath -eq 'fake-agent' -and $registered.browserPid -eq 10101) '代理启动前已登记浏览器'
            $child.Id = 10102
            $status = Join-Path $caseDir "$($registered.runId).json.status"
            $phase = 'READY'
            if ($Scenario -eq 'failed') { $phase = 'FAILED' }
            if ($Scenario -eq 'timeout') { $phase = 'INITIALIZING' }
            Write-AtomicJson $status @{
                runId = $registered.runId; state = $phase; browserPid = 10101; agentPid = $child.Id
                reason = '模拟握手失败'
            }
        }
        return $child
    }

    if ($Scenario -in 'failed','timeout','spawnError') {
        $pattern = @{ failed = '模拟握手失败'; timeout = '超时'; spawnError = '模拟进程创建失败' }
        Assert-Rejected { Start-Fingerprint $testProfile $testProfile.name } $pattern[$Scenario]
        Assert-Result ($fake.killed -eq ($Scenario -ne 'spawnError')) '只取消本次失败的代理'
    } else {
        $result = Start-Fingerprint $testProfile $testProfile.name
        Assert-Result ($result -is [bool] -and $result -eq ($Scenario -eq 'ready')) "自动关闭条件 $Scenario"
    }
    $rows = @(Read-Events $caseDir)
    Assert-Result ($rows[0].to -ceq 'created' -and $rows[1].to -ceq 'starting') "启动登记 $Scenario"
    if ($Scenario -eq 'spawnError') {
        Assert-Result (($rows.to -join ',') -ceq 'created,starting,failed,closing,closed' -and
            ![IO.File]::Exists($caseRecord)) '进程启动失败不残留无 PID 登记'
        return
    }
    $expected = 'ready'
    if ($Scenario -eq 'degraded') { $expected = 'degraded' }
    if ($Scenario -in 'failed','timeout') { $expected = 'failed' }
    $saved = Read-InstanceJson $caseRecord
    Assert-Result ($rows.Count -eq 3 -and $rows[-1].to -ceq $expected -and $saved.state -ceq $expected -and
        $saved.browserPid -eq 10101 -and ($saved.agentPid -eq 10102) -eq $script:UseCdp) "握手登记 $Scenario"
}

function Test-ManagementRules($Cases) {
    foreach ($case in $Cases.valid) {
        $request = ConvertFrom-ManagementArgs $case.args
        Assert-Result ($request.command -ceq $case.command -and $request.name -ceq $case.name -and
            $request.force -eq $case.force) "命令参数 $($case.args)"
    }
    foreach ($bad in $Cases.invalid) {
        Assert-Rejected { ConvertFrom-ManagementArgs $bad } '用法|名称无效'
    }
    foreach ($case in $Cases.summary) {
        $line = Format-ManagedSummary $case.name $case.state $case.pid $case.mib
        Assert-Result ($line -ceq $case.line) "列表格式 $line"
    }
    foreach ($case in $Cases.pending) {
        $decision = Get-StopDecision $case.browser $case.ms $case.limit $case.force
        Assert-Result ($decision -ceq $case.decision) "关闭超时判定 $($case.ms)"
    }
}

function Test-ManagementRegistry {
    function Send-ManagedClose { throw '不得对真实进程发送关闭请求' }
    $script:DataRoot = Join-Path $script:RuntimeRoot '分身目录'
    foreach ($project in '测试 A','从未启动','_template','_runtime') {
        $dir = Join-Path $script:DataRoot $project
        $data = Join-Path $dir 'profile'
        [void][IO.Directory]::CreateDirectory($data)
        Write-AtomicJson (Join-Path $dir 'profile.json') @{
            schemaVersion = 1; name = $project; userDataDir = $data; userAgent = 'test'; uiLocale = 'en'; accepted = 'en'
        }
    }
    $profile = Read-InstanceJson (Join-Path $script:DataRoot '测试 A\profile.json')
    $runtime = Resolve-ProfileInstance $profile $profile.name
    $record = Join-Path $runtime 'instance.json'
    $lock = Open-InstanceLock (Join-Path $runtime 'instance.lock')
    $ticks = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
    $run = @{
        name = $profile.name; userDataDir = $profile.userDataDir; runId = 'live'; profileId = Split-Path $runtime -Leaf
        browserPid = $PID; browserStarted = $ticks; agentPid = $PID; agentStarted = $ticks; port = 9123
    }
    try {
        foreach ($state in 'created','starting','ready') { Set-InstanceState $run $runtime $state }
        Write-InstanceEvent $run $runtime 'SAMPLE' @{ privateWorkingSetMiB = 123.5 }
        $log = Join-Path $runtime 'memory.jsonl'
        # 最近状态事件位于列表读取的 64 KiB 尾部之前。
        $sampleLine = [IO.File]::ReadAllLines($log)[-1] + [char]10
        [IO.File]::AppendAllText($log, ($sampleLine * 500))
        [IO.File]::Move($log, "$log.1")
        $other = $run.Clone()
        $other.runId = 'other'
        Write-InstanceEvent $other $runtime 'SAMPLE' @{ privateWorkingSetMiB = 999 }
        [IO.File]::AppendAllText($log, '{' + [char]10)
        $before = [IO.File]::ReadAllText($record)
        $lines = @(Invoke-ManagementCommand @('list'))
        Assert-Result ($lines.Count -eq 2 -and $lines -contains "测试 A    ready    PID=$PID    123.50 MiB" -and
            $lines -contains '从未启动    closed    PID=-    -') '持锁列表、归档内存、排除非分身目录'
        Assert-Result (![IO.File]::Exists((Join-Path $script:DataRoot '从未启动\.profile-id'))) '查看不生成分身 ID'
        $detail = (Invoke-ManagementCommand @('status', '测试 A')) -join ' '
        $stamp = [datetime]::new([long]$ticks, [DateTimeKind]::Utc).ToString('u')
        Assert-Result ($detail.Contains($stamp) -and $detail.Contains("PID=$PID") -and $detail.Contains('调试端口=9123') -and
            $detail -match 'READY.*STARTING.*CREATED' -and $detail -notmatch '999.00 MiB') '状态详情、启动时间与最近事件顺序'
        Assert-Result ([IO.File]::ReadAllText($record) -ceq $before) '读取不覆盖监控中的登记'
        [IO.File]::WriteAllText($log, '')
    } finally { $lock.Dispose() }

    # 真实 PID 差一个 tick，即便显式 --force 也必须仅回收旧登记。
    $run.browserStarted = [string]([long]$ticks - 1)
    $run.agentPid = $null
    foreach ($action in 'stop','status','list') {
        Write-AtomicJson $record $run
        $tokens = @($action)
        if ($action -ne 'list') { $tokens += $run.name }
        if ($action -eq 'stop') { $tokens += '--force' }
        $result = (Invoke-ManagementCommand $tokens) -join ' '
        $rows = @(Read-Events $runtime)
        Assert-Result ($result -match '测试 A.*closed' -and ![IO.File]::Exists($record) -and
            $rows[-2].to -ceq 'closing' -and $rows[-1].to -ceq 'closed' -and $rows[-1].reason -match 'stale') "$action 先回收再报告"
    }
}

function Test-ManagementClose([string]$Scenario) {
    # 使用上面临时分身和真实锁。仅替换进程、计时边界及重新拉起浏览器的动作。
    $target = Get-ManagedProfile '测试 A'
    $run = @{
        name = $target.name; userDataDir = $target.userDataDir; profileId = $target.id; runId = $Scenario
        browserPid = 10101; browserStarted = '638710000000000001'; state = 'degraded'; port = 0
    }
    if ($Scenario -eq 'agentWaiting') {
        $run.agentPid = 10102
        $run.agentStarted = '638710000000000002'
    }
    $fake = [pscustomobject]@{
        Id = 10101; StartTime = [datetime]::new([long]$run.browserStarted, [DateTimeKind]::Utc)
        Handle = 1; HasExited = $false; Requested = 0; Killed = 0; Launched = 0
        Scenario = $Scenario; Owner = $null; Snapshot = $run; Runtime = $target.runtime
    }
    $fake | Add-Member ScriptMethod Dispose { return }
    $fake | Add-Member ScriptMethod CloseMainWindow {
        $this.Requested++
        if ($this.Scenario -in 'graceful','agentWaiting') { $this.HasExited = $true }
        if ($this.Scenario -eq 'monitored') {
            $this.HasExited = $true
            Complete-Instance $this.Snapshot $this.Runtime '模拟监控器清理'
            $this.Owner.Dispose()
        }
        return $true
    }
    $fake | Add-Member ScriptMethod Kill { $this.Killed++; $this.HasExited = $true }
    function Get-InstanceProcessIdentity($ProcessId) {
        if ($ProcessId -eq 10102) { return @{ pid = 10102; started = '638710000000000002' } }
        if ($ProcessId -eq $fake.Id -and !$fake.HasExited) {
            return @{ pid = $fake.Id; started = [string]$fake.StartTime.Ticks }
        }
    }
    function Get-Process { return $fake }
    function Get-BrowserOwners {
        if ($Scenario -eq 'reused' -and $fake.Requested) { $fake.StartTime = $fake.StartTime.AddTicks(1) }
        if ($Scenario -eq 'replaced' -and $fake.Requested) {
            $replacement = Read-InstanceJson $target.record
            $replacement.runId = 'another'
            Write-AtomicJson $target.record $replacement
        }
        if ($Scenario -eq 'otherOwner') { return @{ ProcessId = 9999 } }
        return @{ ProcessId = $fake.Id }
    }
    function Get-StopDecision($BrowserRunning, $ElapsedMs, $TimeoutMs, $Force) {
        if ($BrowserRunning -and $Force) { return 'force' }
        return 'timeout'
    }
    function Start-Fingerprint($P, [string]$ProjectName) {
        $held = Open-InstanceLock $target.lockPath
        try {
            Assert-Result ($held -and ![IO.File]::Exists($target.record) -and
                $ProjectName -eq '测试 A' -and $P.userAgent -eq 'test') '先释放旧锁再按保存配置启动'
            $fake.Launched++
            return $true
        } finally { if ($held) { $held.Dispose() } }
    }
    Write-AtomicJson $target.record $run
    if ($Scenario -eq 'replaced') {
        $fake.Owner = Open-InstanceLock $target.lockPath
        try {
            Assert-Rejected { Invoke-ManagementCommand @('stop', '测试 A', '--force') } '登记已变化'
            Assert-Result ($fake.Requested -eq 1 -and !$fake.Killed -and
                (Read-InstanceJson $target.record).runId -eq 'another') '等待期间换 runId 不强杀、不清除新登记'
        } finally { $fake.Owner.Dispose() }
    } elseif ($Scenario -eq 'agentWaiting') {
        Assert-Rejected { Invoke-ManagementCommand @('stop', '测试 A', '--force') } '等待代理退出'
        Assert-Result ($fake.Requested -eq 1 -and !$fake.Killed -and
            (Read-InstanceJson $target.record).state -eq 'closing') '代理存活时即使显式强制也只等待并保留登记'
    } elseif ($Scenario -eq 'otherOwner') {
        Assert-Rejected { Invoke-ManagementCommand @('stop', '测试 A', '--force') } '目录归属'
        Assert-Result (!$fake.Requested -and !$fake.Killed) '目录归属不符不关闭'
    } elseif ($Scenario -eq 'timeout') {
        Assert-Rejected { Invoke-ManagementCommand @('restart', '测试 A') } '正常关闭超时'
        Assert-Result ($fake.Requested -eq 1 -and !$fake.Killed -and !$fake.Launched -and
            (Read-InstanceJson $target.record).state -eq 'degraded') '超时不强杀、不重启、不提前写 closed'
    } else {
        if ($Scenario -eq 'graceful') {
            Invoke-ManagementCommand @('restart', '测试 A') | Out-Null
            Assert-Result ($fake.Launched -eq 1 -and !$fake.Killed) '正常关闭后重启一次'
        } elseif ($Scenario -eq 'monitored') {
            $fake.Owner = Open-InstanceLock $target.lockPath
            try { Invoke-ManagementCommand @('stop', '测试 A') | Out-Null } finally { $fake.Owner.Dispose() }
            Assert-Result (!$fake.Killed) '监控器持锁期间只发窗口关闭请求'
        } else {
            Invoke-ManagementCommand @('stop', '测试 A', '--force') | Out-Null
            Assert-Result ($fake.Killed -eq [int]($Scenario -eq 'force')) '强制前再次核对启动时间'
        }
        $rows = @(Read-Events $target.runtime | Where-Object { $_.runId -eq $Scenario })
        Assert-Result ($fake.Requested -eq 1 -and ![IO.File]::Exists($target.record) -and
            ($rows.to -join ',') -ceq 'closing,closed') "正常请求与合法清理 $Scenario"
    }
}

try {
    $cases = Read-JsonFile (Join-Path $PSScriptRoot 'lifecycle-cases.json')
    Test-LifecycleRules $cases
    Test-RegistryAndIdle $cases
    Test-Recovery
    foreach ($scenario in 'ready','degraded','failed','timeout','monitorError','spawnError') {
        Test-LaunchPath $scenario
    }
    Write-Ok 'P2-04a 生命周期、启动握手、空闲恢复、残留回收验证完成'
    Test-ManagementRules (Read-JsonFile (Join-Path $PSScriptRoot 'management-cases.json'))
    Test-ManagementRegistry
    foreach ($scenario in 'graceful','monitored','timeout','force','reused','replaced','agentWaiting','otherOwner') {
        Test-ManagementClose $scenario
    }
    Write-Ok 'P2-04b 管理参数、列表、详情和安全关闭验证完成'
} finally {
    if ([IO.Directory]::Exists($script:RuntimeRoot)) { [IO.Directory]::Delete($script:RuntimeRoot, $true) }
}
