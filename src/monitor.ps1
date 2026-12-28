# 每个 dataRoot 共用一个隐藏的采样进程，最后一个实例退出后结束。
[CmdletBinding()]
param([Parameter(Mandatory)][string]$RuntimeRoot, [int]$IntervalSeconds = 15)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'instance.ps1')
$script:MonitorClock = [Diagnostics.Stopwatch]::StartNew()

function Get-DesktopActivity {
    if (!('ProfileDesktop' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class ProfileDesktop {
    [StructLayout(LayoutKind.Sequential)]
    struct LastInputInfo { public uint size, time; }
    delegate bool WindowCallback(IntPtr hwnd, IntPtr param);
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LastInputInfo input);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll")] static extern bool EnumWindows(WindowCallback callback, IntPtr param);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr hwnd);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hwnd);

    public uint ForegroundPid, LastInput;
    public static ProfileDesktop Read() {
        uint pid;
        var input = new LastInputInfo { size = (uint)Marshal.SizeOf(typeof(LastInputInfo)) };
        if (GetWindowThreadProcessId(GetForegroundWindow(), out pid) == 0 || pid == 0 ||
            !GetLastInputInfo(ref input)) return null;
        return new ProfileDesktop { ForegroundPid = pid, LastInput = input.time };
    }

    public static bool IsSingleMinimizedWindow(uint pid, IntPtr main) {
        if (main == IntPtr.Zero) return false;
        bool found = false;
        bool complete = EnumWindows(delegate(IntPtr hwnd, IntPtr param) {
            if (!IsWindowVisible(hwnd)) return true;
            uint owner;
            if (GetWindowThreadProcessId(hwnd, out owner) == 0) return false;
            if (owner != pid) return true;
            if (hwnd != main) return false;
            found = true;
            return true;
        }, IntPtr.Zero);
        return complete && found && IsWindowEnabled(main) && IsIconic(main);
    }
}
'@
    }
    return [ProfileDesktop]::Read()
}

function Get-ProcessSnapshot($ById, $Children, [bool]$IncludeActivity) {
    $fields = @('ProcessId','ParentProcessId','CreationDate','Name')
    if ($IncludeActivity) {
        # 只在内存中识别渲染和网络进程，不将命令行、页面内容或输入写入日志。
        $fields += 'SessionId','CommandLine','KernelModeTime','UserModeTime','ReadTransferCount','WriteTransferCount'
    }
    foreach ($row in Get-CimInstance Win32_Process -Property $fields -OperationTimeoutSec 5) {
        if (!$row.CreationDate) { continue }
        $ById[[int]$row.ProcessId] = $row
        $parent = [int]$row.ParentProcessId
        if (!$Children[$parent]) { $Children[$parent] = [Collections.ArrayList]::new() }
        [void]$Children[$parent].Add($row)
    }
}

function Get-ProcessTree($Run, $ById, $Children, $Memory, [bool]$AgentRunning) {
    $queue = [Collections.Queue]::new()
    $queue.Enqueue([int]$Run.browserPid)
    if ($AgentRunning) { $queue.Enqueue([int]$Run.agentPid) }
    $seen = @{}
    while ($queue.Count) {
        $processId = $queue.Dequeue()
        $row = $ById[$processId]
        if (!$row -or $seen.ContainsKey($processId)) { continue }
        $seen[$processId] = $true
        [pscustomobject]@{
            pid = $processId
            parentPid = $row.ParentProcessId
            executable = $row.Name
            createdUtc = $row.CreationDate.ToUniversalTime().ToString('o')
            privateWorkingSetBytes = $Memory[$processId]
        }
        foreach ($child in $Children[$processId]) {
            # 拒绝父 PID 已重用的旧进程。
            if ($child.CreationDate -ge $row.CreationDate) { $queue.Enqueue([int]$child.ProcessId) }
        }
    }
}

function Get-IdleObservation($Run, $Tree, $ById, $Desktop) {
    if (!$Desktop.foregroundPid -or $null -eq $Desktop.lastInput -or
        $null -eq $ById[[int]$PID].SessionId -or
        $ById[[int]$Run.browserPid].SessionId -ne $ById[[int]$PID].SessionId) {
        throw '前台窗口、会话或键鼠输入信号不可用'
    }
    if ($Tree.pid -contains $Desktop.foregroundPid) { return $null }

    # 保守代理信号：进程树身份、整个会话最后一次输入、渲染进程 CPU 和 I/O、
    # 网络服务 I/O 都必须保持不变。不能从内存大小或启动时长推断空闲。
    $hasRenderer = $false
    $parts = foreach ($item in $Tree | Sort-Object pid) {
        $row = $ById[[int]$item.pid]
        "$($item.pid)/$($item.createdUtc)"
        if ($item.pid -in $Run.browserPid,$Run.agentPid) { continue }
        if (!$row.CommandLine) { throw '无法识别子进程类型' }
        $renderer = $row.CommandLine -match '(?:^|\s)"?--type=renderer"?(?:\s|$)'
        if ($renderer) {
            $hasRenderer = $true
            if ($null -eq $row.KernelModeTime -or $null -eq $row.UserModeTime) { throw '渲染进程 CPU 数据缺失' }
            "$($row.KernelModeTime)/$($row.UserModeTime)"
        }
        if ($renderer -or $row.CommandLine -match '--utility-sub-type=network\.mojom\.NetworkService') {
            if ($null -eq $row.ReadTransferCount -or $null -eq $row.WriteTransferCount) { throw '页面 I/O 数据缺失' }
            "$($row.ReadTransferCount)/$($row.WriteTransferCount)"
        }
    }
    if (!$hasRenderer) { throw '无可确认活动的页面渲染进程' }
    return "$($Desktop.lastInput)|$($parts -join '|')"
}

function Test-IdleTimeout($Entry, $Observation, [long]$NowMs, [int]$IntervalSeconds) {
    if (!$Observation -or !$Entry.policy.idleTimeoutMinutes) {
        $Entry.idle = $null
        return $false
    }
    $idle = $Entry.idle
    # 睡眠恢复、监控停顿或活动变化后从新的完整样本重新计时。
    if (!$idle -or $idle.observation -cne $Observation -or $NowMs -lt $idle.lastMs -or
        $NowMs - $idle.lastMs -gt (2 * $IntervalSeconds + 2) * 1000) {
        $Entry.idle = @{ observation = $Observation; sinceMs = $NowMs; lastMs = $NowMs; reported = $false }
        return $false
    }
    $idle.lastMs = $NowMs
    if ($idle.reported -or $NowMs - $idle.sinceMs -lt 60000L * $Entry.policy.idleTimeoutMinutes) { return $false }
    $idle.reported = $true
    return $true
}

function Test-IdleCloseWindow($Browser) {
    return [ProfileDesktop]::IsSingleMinimizedWindow($Browser.Id, $Browser.MainWindowHandle)
}

function Request-IdleClose($Entry, [string]$Observation) {
    $run = $Entry.run
    if ($run.resources.idleAction -cne 'close' -or $run.idleCloseAttempted) { throw '未授权或已请求过关闭' }
    $owners = @(Get-BrowserOwners $run.userDataDir)
    if ($owners.Count -ne 1 -or $owners[0].ProcessId -ne $run.browserPid) { throw '无法确认分身目录归属' }

    # 采样与执行之间可能已切换窗口、收到输入或出现新页面，重新采集并核对。
    $byId = @{}
    $children = @{}
    Get-ProcessSnapshot $byId $children $true
    $agentRunning = Test-InstanceProcess $run.agentPid $run.agentStarted
    if ($run.state -eq 'READY' -and !$agentRunning) { throw '代理已退出' }
    $tree = @(Get-ProcessTree $run $byId $children @{} $agentRunning)
    $browser = Get-Process -Id $run.browserPid
    try {
        if ([string]$browser.StartTime.ToUniversalTime().Ticks -ne $run.browserStarted -or $browser.HasExited) {
            throw '浏览器进程身份已变更'
        }
        if (!(Test-IdleCloseWindow $browser)) {
            throw '仅允许关闭唯一且已最小化的主窗口，存在对话框时跳过'
        }
        $current = Get-IdleObservation $run $tree $byId (Get-DesktopActivity)
        if (!$current -or $current -cne $Observation) { throw '关闭前复核发现活动变化' }

        # 持有实例锁时先登记，用户取消关闭、窗口无响应或监控重启后都不重复请求。
        $run | Add-Member -NotePropertyName idleCloseAttempted -NotePropertyValue $true -Force
        Write-AtomicJson (Join-Path $Entry.path 'instance.json') $run
        if ($browser.HasExited -or !(Test-IdleCloseWindow $browser) -or
            (Get-IdleObservation $run $tree $byId (Get-DesktopActivity)) -cne $Observation) {
            throw '登记关闭请求期间检测到窗口或活动变化'
        }
        if (!$browser.CloseMainWindow()) { throw '主窗口未接受正常关闭请求' }
    } finally { $browser.Dispose() }
}

function Update-InstanceIdle($Entry, $Tree, $ById, [bool]$Complete, [bool]$AgentRunning, [string]$ActivityError = '') {
    if (!$Entry.policy.idleTimeoutMinutes) { return }
    $run = $Entry.run
    try {
        if ($ActivityError) { throw $ActivityError }
        if (!$Complete) { throw '进程树或内存计数器不完整' }
        if (($run.state -ne 'READY' -or !$AgentRunning) -and
            ($run.state -ne 'DEGRADED' -or $run.port)) { throw '实例或代理状态异常' }
        $observation = Get-IdleObservation $run $Tree $ById (Get-DesktopActivity)
        $Entry.unavailable = $false
    } catch {
        $Entry.idle = $null
        if (!$Entry.unavailable) {
            Write-InstanceEvent $run $Entry.path 'IDLE_SKIPPED' @{ reason = $_.Exception.Message }
            $Entry.unavailable = $true
        }
        return
    }
    if (!(Test-IdleTimeout $Entry $observation $script:MonitorClock.ElapsedMilliseconds $IntervalSeconds)) { return }
    $minutes = $Entry.policy.idleTimeoutMinutes
    if ($Entry.policy.idleAction -ceq 'close' -and !$run.idleCloseAttempted) {
        try {
            Request-IdleClose $Entry $observation
            Write-InstanceEvent $run $Entry.path 'IDLE_CLOSE_REQUESTED' @{ idleMinutes = $minutes }
        } catch {
            Write-InstanceEvent $run $Entry.path 'IDLE_SKIPPED' @{ idleMinutes = $minutes; reason = $_.Exception.Message }
        }
    } else {
        Write-InstanceEvent $run $Entry.path 'IDLE_NOTIFY' @{
            idleMinutes = $minutes; reason = "连续 $minutes 分钟未检测到活动，请检查是否需要关闭分身。"
        }
    }
}

function Write-MemorySamples($Active) {
    $byId = @{}
    $children = @{}
    $memory = @{}
    $details = ''
    $activityError = ''
    $includeActivity = $false
    foreach ($entry in $Active.Values) {
        if ($entry.policy.idleTimeoutMinutes) { $includeActivity = $true; break }
    }
    try {
        try {
            Get-ProcessSnapshot $byId $children $includeActivity
        } catch {
            if (!$includeActivity) { throw }
            # 额外字段不可用时仍按 P0 原有字段采样，不使用第一次查询的残缺结果。
            $activityError = "活动计数器查询失败，已回退到内存采样：$($_.Exception.Message)"
            $byId.Clear()
            $children.Clear()
            Get-ProcessSnapshot $byId $children $false
        }
        # WorkingSetPrivate = 私有驻留字节。缺失时保留 null，不能用 WorkingSet 或 PrivateBytes 顶替。
        foreach ($counter in Get-CimInstance Win32_PerfRawData_PerfProc_Process -Property IDProcess,WorkingSetPrivate -OperationTimeoutSec 5) {
            if ($counter.IDProcess -and $null -ne $counter.WorkingSetPrivate) {
                $memory[[int]$counter.IDProcess] = [long]$counter.WorkingSetPrivate
            }
        }
    } catch { $details = $_.Exception.Message }
    foreach ($entry in $Active.Values) {
        $run = $entry.run
        if (!(Test-InstanceProcess $run.browserPid $run.browserStarted)) { continue }
        $agentRunning = Test-InstanceProcess $run.agentPid $run.agentStarted
        $tree = @(Get-ProcessTree $run $byId $children $memory $agentRunning)
        $missing = @($tree | Where-Object { $null -eq $_.privateWorkingSetBytes })
        $complete = !$details -and !$missing.Count -and ($tree.pid -contains $run.browserPid) -and
            (!$agentRunning -or ($tree.pid -contains $run.agentPid))
        $total = $null
        if ($complete) {
            $total = [math]::Round(($tree | Measure-Object privateWorkingSetBytes -Sum).Sum / 1MB, 2)
        }
        Write-InstanceEvent $run $entry.path 'SAMPLE' @{
            privateWorkingSetMiB = $total; processCount = $tree.Count; processes = $tree
            missingCounters = $missing.Count; error = $details; agentRunning = $agentRunning
            monitorPrivateWorkingSetBytes = $memory[[int]$PID]
        }
        Update-InstanceIdle $entry $tree $byId $complete $agentRunning $activityError
    }
}

function Write-MonitorError([string]$Id, [string]$Reason) {
    $script:ignored[$Id] = $true
    Write-LogLine (Join-Path $RuntimeRoot 'monitor.log') "$Id $Reason" $script:MonitorLogging 'error' -Prune
}

function Watch-Instances {
    $active = @{}
    $nextSample = [datetime]::MinValue
    try {
        do {
            $waiting = $false
            foreach ($dir in Get-ChildItem -LiteralPath $RuntimeRoot -Directory) {
                if ($dir.Name -notmatch '^[0-9a-f]{32}$' -or $active.ContainsKey($dir.Name) -or
                    $script:ignored.ContainsKey($dir.Name)) { continue }
                $lock = $null
                try {
                    $record = Join-Path $dir.FullName 'instance.json'
                    if (![IO.File]::Exists($record)) { continue }
                    Assert-PlainDirectory $dir.FullName
                    $lock = Open-InstanceLock (Join-Path $dir.FullName 'instance.lock')
                    if (!$lock) { $waiting = $true; continue }
                    if (![IO.File]::Exists($record)) { continue }
                    $run = Read-InstanceJson $record
                    if ($run.profileId -ne $dir.Name -or !$run.browserPid -or !$run.browserStarted) {
                        throw '实例记录缺少进程身份或 ID 不符'
                    }
                    try { $policy = Get-ResourcePolicy $run.resources } catch {
                        # 损坏的空闲策略不能影响 P0 采样和实例清理。
                        $policy = @{ idleTimeoutMinutes = 0 }
                        Write-InstanceEvent $run $dir.FullName 'IDLE_SKIPPED' @{ reason = $_.Exception.Message }
                    }
                    $active[$dir.Name] = @{ run = $run; path = $dir.FullName; handle = $lock; policy = $policy }
                    $lock = $null
                    $nextSample = [datetime]::MinValue
                } catch {
                    Write-MonitorError $dir.Name $_.Exception.Message
                } finally { if ($lock) { $lock.Dispose() } }
            }
            foreach ($key in @($active.Keys)) {
                $entry = $active[$key]
                $run = $entry.run
                try {
                    if (Test-InstanceProcess $run.browserPid $run.browserStarted) {
                        if ($run.state -eq 'STARTING' -or
                            ($run.state -eq 'READY' -and !(Test-InstanceProcess $run.agentPid $run.agentStarted))) {
                            Set-InstanceState $run $entry.path 'DEGRADED' '启动器中断或代理已退出，请关闭浏览器后重启'
                        }
                        continue
                    }
                    # 浏览器先退出时继续持锁，避免上一轮代理与新一轮重叠。
                    if (Test-InstanceProcess $run.agentPid $run.agentStarted) {
                        if ($run.state -ne 'EXITING') {
                            Set-InstanceState $run $entry.path 'EXITING' '等待本次代理退出'
                        }
                        continue
                    }
                    Complete-Instance $run $entry.path
                } catch {
                    Write-MonitorError $key $_.Exception.Message
                }
                $entry.handle.Dispose()
                $active.Remove($key)
            }
            if ($active.Count -and [datetime]::UtcNow -ge $nextSample) {
                Write-MemorySamples $active
                $nextSample = [datetime]::UtcNow.AddSeconds($IntervalSeconds)
            }
            if (!$active.Count -and !$waiting) { return }
            Start-Sleep -Milliseconds 750
        } while ($true)
    } finally {
        foreach ($entry in $active.Values) { $entry.handle.Dispose() }
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }

# 共享日志采用监控器启动时的配置，各分身的采样日志按 instance.json 中的策略写入。
try {
    $configPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'config.json'
    $script:MonitorLogging = Get-LoggingPolicy (Read-InstanceJson $configPath).logging
} catch { $script:MonitorLogging = Get-LoggingPolicy $null }

# 释放全局锁后再检查一次，覆盖“最后一个退出”和“下一个注册”同时发生的窗口。
$script:ignored = @{}
do {
    $owner = Open-InstanceLock (Join-Path $RuntimeRoot 'monitor.lock')
    if (!$owner) { break }
    try {
        Write-LogLine (Join-Path $RuntimeRoot 'monitor.log') '开始监控' $script:MonitorLogging 'info' -Prune
        Watch-Instances
    } finally { $owner.Dispose() }
} while (Get-ChildItem -LiteralPath $RuntimeRoot -Directory | Where-Object {
    $_.Name -match '^[0-9a-f]{32}$' -and !$script:ignored.ContainsKey($_.Name) -and
        [IO.File]::Exists((Join-Path $_.FullName 'instance.json'))
})
