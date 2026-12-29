# 分身管理入口。保留原始参数，--force 必须是 stop 的第三个独立参数。
function ConvertFrom-ManagementArgs([string[]]$Tokens) {
    $usage = '用法：manage.ps1 list | status <名称> | stop <名称> [--force] | restart <名称>'
    if (!$Tokens.Count) { throw $usage }
    $command = $Tokens[0].ToLowerInvariant()
    $force = $command -eq 'stop' -and $Tokens.Count -eq 3 -and $Tokens[2] -ceq '--force'
    if ($command -eq 'list') {
        if ($Tokens.Count -ne 1) { throw $usage }
    } else {
        if ($command -notin 'status','stop','restart' -or
            (!$force -and $Tokens.Count -ne 2) -or $Tokens[1] -like '--*') { throw $usage }
        $invalid = Test-ProjectName $Tokens[1]
        if ($invalid) { throw "分身名称无效：$invalid" }
    }
    return @{ command = $command; name = $Tokens[1]; force = $force }
}

function Get-ManagedNames {
    if (![IO.Directory]::Exists($script:DataRoot)) { return }
    foreach ($dir in Get-ChildItem -LiteralPath $script:DataRoot -Directory -Force | Sort-Object Name) {
        if ($dir.Name -notin '_template','_runtime' -and
            [IO.File]::Exists((Join-Path $dir.FullName 'profile.json'))) { $dir.Name }
    }
}

# 未启动过的分身没有 .profile-id，查看状态不生成 ID，也不迁移配置。
function Get-ManagedProfile([string]$ProjectName) {
    $dir = Get-ProfileDirectory $ProjectName
    $profile = Join-Path $dir 'profile.json'
    if (![IO.File]::Exists($profile)) { throw "缺少分身配置：$profile" }
    $target = @{ name = $ProjectName; profile = $profile; userDataDir = Join-Path $dir 'profile' }
    $idPath = Join-Path $dir '.profile-id'
    if (![IO.File]::Exists($idPath)) { return $target }
    $id = [IO.File]::ReadAllText($idPath).Trim()
    if ($id -notmatch '^[a-f0-9]{32}$') { throw "分身 ID 损坏：$idPath" }
    $runtime = Join-Path $script:RuntimeRoot $id
    if ([IO.Directory]::Exists($runtime)) {
        Assert-PlainDirectory $script:RuntimeRoot
        Assert-PlainDirectory $runtime
        $target.id = $id
        $target.runtime = $runtime
        $target.record = Join-Path $runtime 'instance.json'
        $target.lockPath = Join-Path $runtime 'instance.lock'
    }
    return $target
}

function Read-ManagedRun($Target) {
    if (!$Target.record -or ![IO.File]::Exists($Target.record)) { return }
    try { $run = Read-InstanceJson $Target.record } catch [IO.FileNotFoundException] { return }
    if (!$run.runId -or $run.profileId -ne $Target.id -or $run.name -ne $Target.name -or
        $run.userDataDir -ne $Target.userDataDir) {
        throw '实例登记与分身名称、目录或 ID 不符'
    }
    if (!$script:InstanceTransitions.ContainsKey((Get-InstanceState $run))) { throw '无法识别实例状态' }
    return $run
}

# 列表只读尾部。详情流式读取最近两份日志，避免大量 SAMPLE 挤掉状态事件。
function Get-ManagedHistory($Target, $Run, [bool]$Details) {
    $history = @{ events = @() }
    if (!$Target.runtime -or (!$Run -and !$Details)) { return $history }
    $path = Join-Path $Target.runtime 'memory.jsonl'
    foreach ($file in $path, "$path.1") {
        if (![IO.File]::Exists($file)) { continue }
        $events = @()
        $sampleLine = $null
        try {
            $stream = [IO.File]::Open($file, 'Open', 'Read', 'ReadWrite, Delete')
            try {
                if (!$Details -and $stream.Length -gt 65536) { [void]$stream.Seek(-65536, 'End') }
                $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
                try {
                    while ($null -ne ($line = $reader.ReadLine())) {
                        if (!$line.StartsWith('{') -or !$line.EndsWith('}')) { continue }
                        if ($Run -and !$line.Contains($Run.runId)) { continue }
                        if ($line -match '"event"\s*:\s*"SAMPLE"') {
                            if ($Run -and !$history.sample) { $sampleLine = $line }
                            continue
                        }
                        if (!$Details) { continue }
                        try { $row = ConvertFrom-Json -InputObject $line -ErrorAction Stop } catch { continue }
                        if (!$row.event -or $row.profile -ne $Target.name -or ($Run -and $row.runId -ne $Run.runId)) { continue }
                        $events = @($row) + $events
                        if ($events.Count -gt 5) { $events = $events[0..4] }
                    }
                } finally { $reader.Dispose() }
            } finally { $stream.Dispose() }
        } catch [IO.FileNotFoundException] { continue }
        $history.events = @(($history.events + $events) | Select-Object -First 5)
        if ($sampleLine) {
            try { $sample = ConvertFrom-Json -InputObject $sampleLine -ErrorAction Stop } catch { $sample = $null }
            if ($sample.runId -eq $Run.runId -and $sample.profile -eq $Target.name) { $history.sample = $sample }
        }
        if ((!$Run -or $history.sample) -and (!$Details -or $history.events.Count -eq 5)) { break }
    }
    return $history
}

function Format-ManagedSummary([string]$ProjectName, [string]$State, $BrowserId, $MiB) {
    $id = if ($BrowserId) { $BrowserId } else { '-' }
    $memory = if ($null -ne $MiB) { ([double]$MiB).ToString('0.00', [cultureinfo]::InvariantCulture) + ' MiB' } else { '-' }
    return "$ProjectName    $State    PID=$id    $memory"
}

function Show-ManagedProfile($Target, $Run, [bool]$Details) {
    $state = Get-InstanceState $Run
    $browserId = $agentId = $null
    $started = $port = '-'
    if ($Run) {
        if (Test-InstanceProcess $Run.agentPid $Run.agentStarted) { $agentId = $Run.agentPid }
        if (Test-InstanceProcess $Run.browserPid $Run.browserStarted) {
            $browserId = $Run.browserPid
            $started = [datetime]::new([long]$Run.browserStarted, [DateTimeKind]::Utc).ToString('u')
            if ($Run.port) { $port = $Run.port }
            if (!$agentId -and (Get-InstanceAvailability $Run) -eq 'ready') { $state = 'degraded' }
        } elseif ($agentId) {
            $state = 'closing'
        } elseif ($state -notin 'created','starting') {
            throw '正在回收旧登记，请稍后重试'
        }
    }
    $history = Get-ManagedHistory $Target $Run $Details
    $memory = if ($browserId) { $history.sample.privateWorkingSetMiB }
    Format-ManagedSummary $Target.name $state $browserId $memory
    if (!$Details) { return }
    if (!$agentId) { $agentId = '-' }
    "启动时间 (UTC)=$started    调试端口=$port    代理 PID=$agentId"
    if ($Run.reason) { "原因：$($Run.reason)" }
    if ($history.sample) { "最近采样：$($history.sample.utc)" }
    '最近事件（新到旧）'
    if (!$history.events.Count) { '  -' }
    foreach ($eventRow in $history.events) {
        "  $($eventRow.utc)  $($eventRow.event)  $($eventRow.reason)"
    }
}

function Get-StopDecision([bool]$BrowserRunning, [long]$ElapsedMs, [long]$TimeoutMs, [bool]$Force) {
    if ($ElapsedMs -lt $TimeoutMs) { return 'wait' }
    if ($BrowserRunning -and $Force) { return 'force' }
    return 'timeout'
}

# 正常关闭和强制退出各自重新核对。先打开句柄再取启动时间，操作始终使用同一进程对象。
function Send-ManagedClose($Target, $Run, [bool]$Force) {
    $profile = Read-ValidatedJson $Target.profile 'profile'
    if ((Resolve-ProfileInstance $profile $Target.name) -ne $Target.runtime) { throw '分身 ID 已变化' }
    $owners = @(Get-BrowserOwners $Target.userDataDir)
    $browser = Get-Process -Id $Run.browserPid -ErrorAction SilentlyContinue
    if (!$browser) { return }
    try {
        [void]$browser.Handle
        if ($browser.HasExited) { return }
        $observed = @{ pid = $browser.Id; started = [string]$browser.StartTime.ToUniversalTime().Ticks }
        if (!(Test-InstanceIdentity $Run.browserPid $Run.browserStarted $observed)) { return }
        if ($owners.Count -ne 1 -or $owners[0].ProcessId -ne $browser.Id) { throw '无法确认分身目录归属，取消关闭' }
        $current = Read-ManagedRun $Target
        if ($current.runId -ne $Run.runId -or
            !(Test-InstanceIdentity $current.browserPid $current.browserStarted $observed)) {
            throw '关闭前实例登记已变化，取消操作'
        }
        if ($browser.HasExited) { return }
        if ($Force) {
            $browser.Kill()
        } elseif (!$browser.CloseMainWindow()) {
            Write-Warning '主窗口未接受正常关闭请求，请检查其他窗口或确认对话框。'
        }
    } finally { $browser.Dispose() }
}

function Stop-ManagedProfile($Target, $Run, $Lock, [bool]$Force) {
    if (!$Run) {
        "「$($Target.name)」已关闭 (closed)"
        return
    }
    if ((Get-InstanceState $Run) -eq 'closed') { throw '已关闭的登记仍关联进程，拒绝操作' }
    if (!$Lock -and (Get-InstanceState $Run) -in 'created','starting') {
        throw '分身正在启动，请稍后重试'
    }
    if (Test-InstanceProcess $Run.browserPid $Run.browserStarted) {
        Send-ManagedClose $Target $Run $false
    }

    # 用户可能取消关闭。直到浏览器真正退出才进入 closing，不伪造 closed 或非法回退。
    # 监控器正常运行时由它持锁写 EXITING/EXITED；若它已退出则在同一实例锁内接管。
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $timeout = 10000
    while ($true) {
        $browserRunning = Test-InstanceProcess $Run.browserPid $Run.browserStarted
        if (!$browserRunning) {
            if ($Lock) {
                if ((Get-InstanceState $Run) -ne 'closing') {
                    Set-InstanceState $Run $Target.runtime 'closing' '管理命令：浏览器已退出'
                }
                if (!(Test-InstanceProcess $Run.agentPid $Run.agentStarted)) {
                    Complete-Instance $Run $Target.runtime '管理命令：浏览器与代理已退出'
                    break
                }
            } else {
                $handover = Open-InstanceLock $Target.lockPath
                try {
                    $current = Read-ManagedRun $Target
                    if ($current -and $current.runId -ne $Run.runId) { throw '已有另一轮启动，取消操作' }
                    if ($handover -and !$current -and !(Test-InstanceProcess $Run.agentPid $Run.agentStarted)) { break }
                } finally { if ($handover) { $handover.Dispose() } }
            }
        }
        $decision = Get-StopDecision $browserRunning $timer.ElapsedMilliseconds $timeout $Force
        if ($decision -eq 'timeout') {
            if (!$browserRunning) { throw '等待代理退出或回收登记超时，未启动新分身，请稍后重试' }
            if ($timeout -eq 5000) { throw '强制退出后等待超时，未启动新分身' }
            throw '正常关闭超时（10 秒），未强制退出。请检查窗口或对话框，确认后可显式使用 stop <名称> --force。'
        }
        if ($decision -eq 'force') {
            Write-Warning '正常关闭超时，按 --force 请求强制退出浏览器。'
            Send-ManagedClose $Target $Run $true
            $Force = $false
            $timeout = 5000
            $timer.Restart()
        }
        Start-Sleep -Milliseconds 150
    }
    "「$($Target.name)」已关闭 (closed)"
}

function Invoke-ManagedAction([ValidateSet('list','status','stop','restart')][string]$Command, [string]$ProjectName, [bool]$Force) {
    if ($Force -and $Command -ne 'stop') { throw '只有 stop 支持 --force' }
    $target = Get-ManagedProfile $ProjectName
    if ($Command -eq 'restart') {
        # 先校验保存的分身，避免明显损坏时先关闭窗口。
        $saved = Read-ValidatedJson $target.profile 'profile'
        $runtime = Resolve-ProfileInstance $saved $ProjectName
        if (!$target.runtime) { $target = Get-ManagedProfile $ProjectName }
        if ($runtime -ne $target.runtime) { throw '分身 ID 已变化' }
    }
    $lock = $null
    try {
        # Open-InstanceLock 在读登记之前回收 stale。取不到锁时只能观察持锁方的原子快照。
        if ($target.runtime) { $lock = Open-InstanceLock $target.lockPath }
        $run = Read-ManagedRun $target
        if ($target.runtime -and !$lock -and !$run) { throw '分身正在启动或退出，请稍后重试' }
        if ($Command -in 'list','status') {
            Show-ManagedProfile $target $run ($Command -eq 'status')
            return
        }
        Stop-ManagedProfile $target $run $lock $Force
    } finally {
        if ($lock) { $lock.Dispose() }
    }
    if ($Command -eq 'restart') {
        # 启动器重新取得实例锁，复用校验、迁移、并发名额和握手路径。这里不等待键盘输入。
        $latest = Get-ManagedProfile $ProjectName
        if ($latest.id -ne $target.id -or (Read-ManagedRun $latest)) { throw '分身登记已变化，取消重启' }
        $ready = Start-FromSaved $ProjectName
        if (!$ready) {
            $current = Read-ManagedRun (Get-ManagedProfile $ProjectName)
            if (!$current -or (Get-InstanceState $current) -notin 'ready','degraded','idle' -or
                !(Test-InstanceProcess $current.browserPid $current.browserStarted)) {
                throw '未确认分身重新启动，请用 status 检查'
            }
        }
    }
}

function Invoke-ManagementCommand([string[]]$Tokens, [switch]$FromCli) {
    $request = ConvertFrom-ManagementArgs $Tokens
    if ($FromCli) {
        if ($request.command -eq 'restart') {
            Import-Config
        } else {
            # 列表、详情和关闭无需浏览器文件或预设，也不迁移 config.json。
            $config = Read-ValidatedJson $script:CfgPath 'config'
            if ([string]::IsNullOrWhiteSpace($config.dataRoot)) { throw 'config.json 里的 dataRoot 为空' }
            $script:DataRoot = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($config.dataRoot)
            $script:RuntimeRoot = Join-Path $script:DataRoot '_runtime'
        }
    }
    if ($request.command -eq 'list') {
        $names = @(Get-ManagedNames)
        if (!$names.Count) { '还没有任何分身'; return }
        foreach ($project in $names) {
            try { Invoke-ManagedAction 'list' $project $false } catch { "$project    [!] $($_.Exception.Message)" }
        }
    } else {
        Invoke-ManagedAction $request.command $request.name $request.force
    }
}

function Show-ManagementMenu {
    while ($true) {
        Write-Title '管理运行中分身'
        Invoke-ManagementCommand @('list') | Out-Host
        $choice = Read-Menu -Prompt '请选择' -Items @('查看详情', '正常关闭', '按原配置重启', '刷新列表')
        if ($choice -lt 0) { return }
        if ($choice -eq 3) { continue }
        $project = Read-Line '  分身名称（留空返回）'
        if (!$project) { continue }
        $action = @('status','stop','restart')[$choice]
        if ($choice -gt 0 -and !(Read-YesNo "确认对「$project」执行 $action？" $false)) { continue }
        try { Invoke-ManagementCommand @($action, $project) | Out-Host } catch { Write-Err2 $_.Exception.Message }
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }
$tokens = @($args)
try {
    . (Join-Path $PSScriptRoot 'fingerprint.ps1')
    Push-Location -LiteralPath $script:Root
    try { Invoke-ManagementCommand $tokens -FromCli } finally { Pop-Location }
} catch {
    Write-Error $_.Exception.Message -ErrorAction Continue
    exit 1
}
