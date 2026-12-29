# 启动器和共享监控器使用同一份进程身份、文件锁与注册表格式。
. (Join-Path $PSScriptRoot 'logging.ps1')
. (Join-Path $PSScriptRoot 'lifecycle.ps1')

# 仅在监控器作用域包装空闲判定。保留原函数，仍由它做采样、复核和通知。
if ($MyInvocation.ScriptName -eq (Join-Path $PSScriptRoot 'monitor.ps1')) {
    Set-Alias -Scope Local -Name Update-InstanceIdle -Value Update-LifecycleIdle
}

function Write-AtomicJson([string]$Path, $Value) {
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [IO.File]::WriteAllText($tmp, (ConvertTo-Json -InputObject $Value -Depth 12 -Compress),
            [Text.UTF8Encoding]::new($false))
        if ([IO.File]::Exists($Path)) {
            [IO.File]::Replace($tmp, $Path, [NullString]::Value)
        } else {
            [IO.File]::Move($tmp, $Path)
        }
    } finally {
        if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) }
    }
}

function Read-InstanceJson([string]$Path) {
    # 允许另一个进程在读取旧版本期间原子替换文件。
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite, Delete')
    try {
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        try { $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Open-InstanceLock([string]$Path, [switch]$Temporary) {
    try {
        if ($Temporary) {
            return [IO.FileStream]::new($Path, 'OpenOrCreate', 'ReadWrite', 'None', 1, [IO.FileOptions]::DeleteOnClose)
        }
        $handle = [IO.File]::Open($Path, 'OpenOrCreate', 'ReadWrite', 'None')
    } catch [IO.IOException] {
        if (($_.Exception.GetBaseException().HResult -band 0xffff) -in 32,33) { return $null }
        throw
    }
    # 只有接管实例锁时才检查残留，避免把监控中的正常退出归为 stale。
    # 启动器、监控器和后续管理入口都在同一锁内重新读取并核对身份。
    try {
        if ([IO.Path]::GetFileName($Path) -eq 'instance.lock') {
            Repair-StaleInstance ([IO.Path]::GetDirectoryName($Path))
        }
        return $handle
    } catch {
        $handle.Dispose()
        throw
    }
}

function Get-ResourcePolicy($Resources) {
    $policy = @{ maxConcurrentStarts = 2; idleTimeoutMinutes = 30; idleAction = 'notify'; autoCloseLauncher = $true }
    foreach ($field in 'maxConcurrentStarts', 'idleTimeoutMinutes') {
        $value = $Resources.$field
        if ($null -eq $value) { continue }
        $min = if ($field -eq 'maxConcurrentStarts') { 1 } else { 0 }
        if (($value -isnot [int] -and $value -isnot [long]) -or $value -lt $min -or $value -gt [int]::MaxValue) {
            throw "resources.$field 必须是大于等于 $min 的 32 位整数"
        }
        $policy[$field] = [int]$value
    }
    if ($null -ne $Resources.autoCloseLauncher) {
        if ($Resources.autoCloseLauncher -isnot [bool]) { throw 'resources.autoCloseLauncher 必须是布尔值' }
        $policy.autoCloseLauncher = $Resources.autoCloseLauncher
    }
    if ($null -ne $Resources.idleAction) {
        if ($Resources.idleAction -isnot [string] -or $Resources.idleAction -cnotin 'notify','close') {
            throw 'resources.idleAction 必须是 notify 或 close'
        }
        $policy.idleAction = $Resources.idleAction
    }
    return $policy
}

function Test-StartCancelled {
    try {
        return ![Console]::IsInputRedirected -and [Console]::KeyAvailable -and
            [Console]::ReadKey($true).Key -eq [ConsoleKey]::Escape
    } catch {
        # 非交互式宿主仍受排队超时限制。
        return $false
    }
}

function Enter-StartSlot([string]$ProjectName, [int]$Limit, [int]$TimeoutMs = 120000) {
    # 只有启动阶段持有编号锁。排队者按时间戳排序，先到者先尝试取锁；
    # 即使时钟回拨或同时入队，实际并发上限也由排他锁保证。
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $ticket = $null
    try {
        while ($true) {
            if ($ticket) {
                if (Test-StartCancelled) { throw "已取消「$ProjectName」的启动排队" }
                if ($clock.ElapsedMilliseconds -ge $TimeoutMs) { throw "「$ProjectName」启动排队超时，未启动浏览器" }
            }
            $first = [IO.Directory]::GetFiles($script:RuntimeRoot, 'start-*.wait') |
                Where-Object { [IO.Path]::GetFileName($_) -cmatch '^start-[0-9]{18}-[a-f0-9]{32}\.wait$' } |
                Sort-Object | Select-Object -First 1
            if (!$first -or ($ticket -and $ticket.Name -eq $first)) {
                for ($i = 0; $i -lt $Limit; $i++) {
                    $slot = Open-InstanceLock (Join-Path $script:RuntimeRoot "start.$i.lock")
                    if ($slot) { return $slot }
                }
            } else {
                # 异常断电留下的旧票没有持有者，重新打开后随句柄删除。
                $stale = Open-InstanceLock $first -Temporary
                if ($stale) { $stale.Dispose(); continue }
            }
            if (!$ticket) {
                $name = 'start-{0:D18}-{1:N}.wait' -f [datetime]::UtcNow.Ticks, [guid]::NewGuid()
                $ticket = Open-InstanceLock (Join-Path $script:RuntimeRoot $name) -Temporary
                if (!$ticket) { throw '无法登记启动排队' }
                Write-Warn2 "「$ProjectName」正在排队（最多同时启动 $Limit 个，等待上限 $($TimeoutMs / 1000) 秒，按 Esc 取消）"
            }
            Start-Sleep -Milliseconds 200
        }
    } finally {
        if ($ticket) { $ticket.Dispose() }
    }
}

function Get-InstanceProcessIdentity($ProcessId) {
    if (!$ProcessId) { return }
    $proc = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (!$proc) { return }
    try {
        if (!$proc.HasExited) {
            return @{ pid = $proc.Id; started = [string]$proc.StartTime.ToUniversalTime().Ticks }
        }
    } catch [InvalidOperationException] {
        # 进程在查询和读取 StartTime 之间退出。
        return
    } finally { $proc.Dispose() }
}

function Test-InstanceProcess($ProcessId, $Started) {
    if (!$ProcessId -or !$Started) { return $false }
    return Test-InstanceIdentity $ProcessId $Started (Get-InstanceProcessIdentity $ProcessId)
}

function Assert-PlainDirectory([string]$Path) {
    $item = Get-Item -LiteralPath $Path -Force
    if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "目录不能是文件、符号链接或联接点：$Path"
    }
}

function Get-ProfileDirectory([string]$ProjectName) {
    $invalid = Test-ProjectName $ProjectName
    if ($invalid) { throw "分身名称无效：$invalid" }
    $dir = Join-Path $script:DataRoot $ProjectName
    Assert-PlainDirectory $dir
    # 拒绝将 8.3 短文件名当作第二个项目名。
    if ((Get-Item -LiteralPath $dir -Force).Name -ne $ProjectName) { throw "请使用目录原名：$dir" }
    return $dir
}

function Resolve-ProfileInstance($P, [string]$ProjectName) {
    $dir = Get-ProfileDirectory $ProjectName
    $expected = Join-Path $dir 'profile'
    if ($P.name -ne $ProjectName -or !$P.userDataDir -or
        ![IO.Path]::IsPathRooted($P.userDataDir) -or
        [IO.Path]::GetFullPath($P.userDataDir).TrimEnd('\') -ne $expected) {
        throw "分身与目录不符，已停止。复制或迁移后请核对 profile.json：name 应为 $ProjectName，userDataDir 应为 $expected。"
    }
    if (!(Test-Path -LiteralPath $expected)) {
        throw "缺少分身数据目录：$expected。请先检查迁移是否完整。"
    }
    Assert-PlainDirectory $expected
    $defaultDir = Join-Path $expected 'Default'
    if (Test-Path -LiteralPath $defaultDir) { Assert-PlainDirectory $defaultDir }
    $P.userDataDir = $expected

    # 旧分身首次运行时补 ID，不重写用户的 profile.json。先写临时文件再原子改名，避免并发读取半个 ID。
    $idPath = Join-Path $dir '.profile-id'
    if (![IO.File]::Exists($idPath)) {
        $newId = [guid]::NewGuid().ToString('N')
        $tmp = "$idPath.$newId.tmp"
        try {
            [IO.File]::WriteAllText($tmp, $newId, [Text.Encoding]::ASCII)
            [IO.File]::Move($tmp, $idPath)
        } catch [IO.IOException] {
            if (![IO.File]::Exists($idPath)) { throw }
        } finally { [IO.File]::Delete($tmp) }
    }
    $id = [IO.File]::ReadAllText($idPath).Trim()
    if ($id -notmatch '^[a-f0-9]{32}$') { throw "分身 ID 损坏：$idPath" }
    foreach ($peer in Get-ChildItem -LiteralPath $script:DataRoot -Directory -Force) {
        if ($peer.Name -in @($ProjectName, '_template', '_runtime') -or
            ($peer.Attributes -band [IO.FileAttributes]::ReparsePoint)) { continue }
        $peerId = Join-Path $peer.FullName '.profile-id'
        if ([IO.File]::Exists($peerId) -and [IO.File]::ReadAllText($peerId).Trim() -eq $id) {
            throw "分身 ID 重复：$ProjectName 和 $($peer.Name)。确认是独立副本后，仅移除副本的 .profile-id 再启动。"
        }
    }

    $runtime = Join-Path $script:RuntimeRoot $id
    [void][IO.Directory]::CreateDirectory($runtime)
    Assert-PlainDirectory $runtime
    return $runtime
}

function Get-BrowserOwners([string]$UserDataDir) {
    # 同时识别旧版启动器或外部启动的进程，不能只信任注册表。用 Windows 原生分词规则
    # 区分 "--user-data-dir=D:\A B"、--user-data-dir="D:\A B" 以及相似的目录前缀。
    if (!('ProfileCommandLine' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ProfileCommandLine {
    [DllImport("shell32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
    static extern IntPtr CommandLineToArgvW(string text, out int count);
    [DllImport("kernel32.dll")] static extern IntPtr LocalFree(IntPtr ptr);
    public static string[] Split(string text) {
        int count;
        var ptr = CommandLineToArgvW(text, out count);
        if (ptr == IntPtr.Zero) throw new System.ComponentModel.Win32Exception();
        try {
            var result = new string[count];
            for (int i = 0; i < count; i++)
                result[i] = Marshal.PtrToStringUni(Marshal.ReadIntPtr(ptr, i * IntPtr.Size));
            return result;
        } finally { LocalFree(ptr); }
    }
}
'@
    }
    $rows = Get-CimInstance Win32_Process -Filter "CommandLine LIKE '%user-data-dir%'" -OperationTimeoutSec 3
    foreach ($row in $rows) {
        if (!$row.CommandLine) { continue }
        $argv = [ProfileCommandLine]::Split($row.CommandLine)
        if ($argv -match '^(?:--?|/)type=') { continue }
        foreach ($part in $argv) {
            if ($part -notmatch '^(?:--?|/)user-data-dir=(.+)$') { continue }
            $path = $Matches[1]
            if (![IO.Path]::IsPathRooted($path)) { continue }
            if ([IO.Path]::GetFullPath($path).TrimEnd('\') -eq $UserDataDir) {
                $row
                break
            }
        }
    }
}

function Enter-PortReservation([int]$Port) {
    $guard = [Threading.Mutex]::new($false, "Local\ChromiumSeparateProfile.Port.$Port")
    try {
        if ($guard.WaitOne(0)) { return $guard }
    } catch [Threading.AbandonedMutexException] { return $guard }
    $guard.Dispose()
}

function Get-DebugPort {
    # 旧配置中的范围仍然优先。系统临时端口不受 portSpan 限制。
    $base = [int]$script:Cfg.cdp.portBase
    $span = [int]$script:Cfg.cdp.portSpan
    if ($span -le 0) { $span = 100 }
    if ($base -lt 0 -or $base -gt 65535 -or ($base -and $span -gt (65536 - $base))) {
        throw 'cdp.portBase / portSpan 范围超出有效 TCP 端口'
    }
    if (!$base) { $span = 0 }
    $first = if ($span) { Get-Random -Maximum $span } else { 0 }
    for ($i = 0; $i -lt $span + 8; $i++) {
        $port = if ($i -ge $span) { 0 } else { $base + (($first + $i) % $span) }
        # Chromium 绑定前必须关闭套接字。互斥量覆盖跨启动器竞争，外部抢占仍由 PID 校验处理。
        $guard = $null
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $port)
        $reserved = $false
        try {
            if ($port) {
                $guard = Enter-PortReservation $port
                if (!$guard) { continue }
            }
            $listener.ExclusiveAddressUse = $true
            $listener.Start()
            if (!$port) {
                $guard = Enter-PortReservation $listener.LocalEndpoint.Port
                if (!$guard) { continue }
                if ($span) { Write-Warn2 '首选端口范围已占用，改用系统分配的端口' }
            }
            $reserved = $true
            return @{ listener = $listener; guard = $guard; port = $listener.LocalEndpoint.Port }
        } catch [Net.Sockets.SocketException] {
            if (!$port) { throw '无法分配本机调试端口' }
        } finally {
            if (!$reserved) {
                $listener.Stop()
                if ($guard) { $guard.ReleaseMutex(); $guard.Dispose() }
            }
        }
    }
    throw '没有可供本次启动独占的调试端口'
}

function Wait-DebugListener($Browser, [int]$Port, [datetime]$Deadline) {
    do {
        if ($Browser.HasExited) { throw '新浏览器已退出，拒绝复用其他进程的调试端点' }
        $listeners = @(Get-CimInstance -Namespace root/StandardCimv2 -ClassName MSFT_NetTCPConnection `
            -Filter "LocalPort = $Port AND State = 2" -OperationTimeoutSec 2)
        foreach ($tcp in $listeners) {
            if ($tcp.LocalAddress -notin '127.0.0.1','::1' -or $tcp.OwningProcess -ne $Browser.Id) {
                throw "端口 $Port 冲突或非回环监听（PID $($tcp.OwningProcess)），已停止初始化"
            }
        }
        if ($listeners.LocalAddress -contains '127.0.0.1' -and !$Browser.HasExited) { return }
        Start-Sleep -Milliseconds 150
    } while ([datetime]::UtcNow -lt $Deadline)
    throw "无法确认调试端口 $Port 归属（等待超时），已停止初始化"
}

function Get-InstanceLogging($Run) {
    # 旧记录没有策略，损坏的策略也不能阻断监控或实例回收。
    try { Get-LoggingPolicy $Run.logging } catch { Get-LoggingPolicy $null }
}

function Write-InstanceEvent($Run, [string]$Runtime, [string]$EventName, $Details = @{}) {
    $policy = Get-InstanceLogging $Run
    $row = [ordered]@{
        utc = [datetime]::UtcNow.ToString('o')
        profile = $Run.name
        runId = $Run.runId
        event = $EventName
        browserPid = $Run.browserPid
        agentPid = $Run.agentPid
    }
    foreach ($key in $Details.Keys) {
        $row[$key] = $Details[$key]
        if ($key -in 'error','reason' -and $Details[$key]) {
            $row[$key] = Protect-LogMessage $Details[$key] $policy.redactUrls
        }
    }
    $json = ConvertTo-Json -InputObject $row -Depth 6 -Compress
    Write-LogLine (Join-Path $Runtime 'memory.jsonl') $json $policy -Prune:($EventName -eq 'STARTING')
}
