# instance.ps1 载入本文件。写入方须从读取 instance.json 到完成迁移一直持有同一把
# instance.lock（启动器或 Watch-Instances）。缺记录表示 closed，下一次启动换 runId。
$script:InstanceTransitions = @{
    closed   = @('created')
    created  = @('starting', 'failed', 'closing')
    starting = @('ready', 'degraded', 'failed', 'closing')
    ready    = @('degraded', 'idle', 'closing')
    degraded = @('idle', 'closing')
    idle     = @('ready', 'degraded', 'closing')
    failed   = @('closing')
    closing  = @('closed')
}

function Get-InstanceState($Run) {
    if (!$Run.state) { return 'closed' }
    if ($Run.state -eq 'EXITING') { return 'closing' }
    return ([string]$Run.state).ToLowerInvariant()
}

function Test-InstanceTransition([string]$From, [string]$To) {
    return $script:InstanceTransitions.ContainsKey($From) -and $To -in $script:InstanceTransitions[$From]
}

# 纯判定。启动时间是字符串形式的 UTC ticks，不能转成浮点数比较。
function Test-InstanceIdentity($ProcessId, $Started, $Observed) {
    return $ProcessId -and $Started -and $Observed -and
        [string]$Observed.pid -eq [string]$ProcessId -and [string]$Observed.started -ceq [string]$Started
}

function Test-InstanceStale($Run, $ObservedBrowser) {
    return (Get-InstanceState $Run) -in 'starting','ready' -and
        !(Test-InstanceIdentity $Run.browserPid $Run.browserStarted $ObservedBrowser)
}

# idle 不改变代理能力。只有纯命令行模式（port=0）可从 degraded 进入空闲计时。
function Get-InstanceAvailability($Run) {
    $state = Get-InstanceState $Run
    if ($state -ne 'idle') { return $state }
    if ($Run.port) { return 'ready' }
    return 'degraded'
}

function Set-InstanceState($Run, [string]$Runtime, [string]$State, [string]$Reason = '') {
    $record = Join-Path $Runtime 'instance.json'
    $current = if ([IO.File]::Exists($record)) { Read-InstanceJson $record }
    $from = Get-InstanceState $current
    $to = $State.ToLowerInvariant()
    # 旧监控器在浏览器已退出、代理仍在退出时会重复发送 EXITING。
    if ($to -eq 'exiting') {
        if ($from -in 'closing','closed') { return }
        $to = 'closing'
    }
    if (($current -and $current.runId -ne $Run.runId) -or $from -ne (Get-InstanceState $Run) -or
        !(Test-InstanceTransition $from $to)) {
        $errorText = "非法实例状态迁移 $from -> $to（$($Run.name)，runId=$($Run.runId)）"
        Write-InstanceEvent $Run $Runtime 'INVALID_TRANSITION' @{
            from = $from; to = $to; reason = "$errorText $Reason"
        }
        throw $errorText
    }

    # 保留历史事件名、端口及退出时长，供 profile-stats.ps1 和已有日志消费者使用。
    $eventName = $to.ToUpperInvariant()
    $details = @{ from = $from; to = $to; port = $Run.port; reason = $Reason }
    if (!$Reason) { $details.reason = "$from -> $to" }
    if ($to -eq 'closing') { $eventName = 'EXITING' }
    if ($to -eq 'closed') {
        $eventName = 'EXITED'
        if ($Run.browserStarted) {
            $elapsed = [datetime]::UtcNow - [datetime]::new([long]$Run.browserStarted, [DateTimeKind]::Utc)
            $details.durationSeconds = [math]::Round($elapsed.TotalSeconds, 1)
        }
    }

    # 只在原子替换成功后更新调用方的快照。reason 仍用于重复启动时显示原来的降级/失败提示。
    $next = [ordered]@{}
    if ($Run -is [Collections.IDictionary]) {
        foreach ($key in $Run.Keys) { $next[$key] = $Run[$key] }
    } else {
        foreach ($field in $Run.PSObject.Properties) { $next[$field.Name] = $field.Value }
    }
    $next.state = $to
    if ($to -in 'failed','closing','closed' -or ($to -eq 'degraded' -and ($from -ne 'idle' -or $Run.port))) {
        $next.reason = Protect-LogMessage $Reason (Get-InstanceLogging $Run).redactUrls
    } elseif ($to -in 'created','starting','ready') {
        $next.reason = ''
    }
    Write-AtomicJson $record $next
    if ($Run -is [Collections.IDictionary]) {
        $Run.state = $to
        $Run.reason = $next.reason
    } else {
        $Run | Add-Member -NotePropertyName state -NotePropertyValue $to -Force
        $Run | Add-Member -NotePropertyName reason -NotePropertyValue $next.reason -Force
    }
    Write-InstanceEvent $Run $Runtime $eventName $details
}

function Complete-Instance($Run, [string]$Runtime, [string]$Reason = '浏览器与代理已退出') {
    $state = Get-InstanceState $Run
    if ($state -ne 'closed') {
        if ($state -ne 'closing') { Set-InstanceState $Run $Runtime 'closing' $Reason }
        Set-InstanceState $Run $Runtime 'closed' $Reason
    }
    # 监控器按 instance.json 的存在性判断是否还有工作。closed 已写入历史，释放活动登记。
    [IO.File]::Delete((Join-Path $Runtime 'instance.json'))
}

# 接管 instance.lock 后调用。仅回收旧登记，不向任何 PID 发送退出请求。
function Repair-StaleInstance([string]$Runtime) {
    $record = Join-Path $Runtime 'instance.json'
    if (![IO.File]::Exists($record)) { return }
    $run = Read-InstanceJson $record
    if ($run.profileId -and $run.profileId -ne [IO.Path]::GetFileName($Runtime)) {
        throw '实例记录缺少进程身份或 ID 不符'
    }
    $browser = Get-InstanceProcessIdentity $Run.browserPid
    if (Test-InstanceIdentity $run.browserPid $run.browserStarted $browser) { return }
    if (Test-InstanceProcess $run.agentPid $run.agentStarted) { return }
    if (Test-InstanceStale $run $browser) {
        Complete-Instance $run $Runtime 'stale：浏览器已不存在或 PID 启动时间不符'
    } else {
        Complete-Instance $run $Runtime
    }
}

# monitor.ps1 没有单独的恢复事件。在同一个采样周期前后比对它的空闲计时器，
# 不重复读取桌面或进程树。作用域别名指向本包装，function: 显式调用原实现。
function Update-LifecycleIdle($Entry, $Tree, $ById, [bool]$Complete, [bool]$AgentRunning, [string]$ActivityError = '') {
    $run = $Entry.run
    $state = Get-InstanceState $run
    if ($state -eq 'idle' -and $run.port -and !$AgentRunning) {
        Set-InstanceState $run $Entry.path 'degraded' '启动器中断或代理已退出，请关闭浏览器后重启'
        $state = 'degraded'
    }
    $reported = $Entry.idle.reported
    $notify = $Entry.policy.idleAction -ne 'close' -or $run.idleCloseAttempted
    try {
        if ($state -eq 'idle') {
            # 旧采样器只接受 READY / DEGRADED。只投影给本次判定，不改变登记状态。
            $Entry.run = $run.PSObject.Copy()
            $Entry.run.state = Get-InstanceAvailability $run
        }
        & ${function:Update-InstanceIdle} @PSBoundParameters
    } finally {
        $Entry.run = $run
    }
    if (!$Entry.policy.idleTimeoutMinutes -or $Entry.unavailable) { return }
    if ($state -eq 'idle') {
        # 前台或活动信号变化才算恢复。缺样、停顿和监控器重启均不假报活动。
        if (!$Entry.idle -or ($Entry.lastIdleObservation -and
            $Entry.lastIdleObservation -cne $Entry.idle.observation)) {
            Set-InstanceState $run $Entry.path (Get-InstanceAvailability $run) '检测到活动恢复'
            $Entry.lastIdleObservation = $null
        } else {
            $Entry.lastIdleObservation = $Entry.idle.observation
        }
    } elseif ($notify -and !$reported -and $Entry.idle.reported) {
        Set-InstanceState $run $Entry.path 'idle' '已发出空闲通知'
        $Entry.lastIdleObservation = $Entry.idle.observation
    }
}
