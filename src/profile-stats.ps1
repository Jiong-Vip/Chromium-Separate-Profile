# 只读离线统计。可用 -Name 限定分身，或将结果管道到 Export-Csv。
[CmdletBinding()]
param([string]$Name)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'logging.ps1')
$root = Split-Path -Parent $PSScriptRoot
$config = Get-Content -Raw -LiteralPath (Join-Path $root 'config.json') -Encoding UTF8 | ConvertFrom-Json
$dataRoot = $config.dataRoot
if (![IO.Path]::IsPathRooted($dataRoot)) { $dataRoot = Join-Path $root $dataRoot }
$runtime = Join-Path $dataRoot '_runtime'
if (!(Test-Path -LiteralPath $runtime)) { Write-Warning '还没有运行记录'; return }

foreach ($dir in Get-ChildItem -LiteralPath $runtime -Directory) {
    $current = Join-Path $dir.FullName 'memory.jsonl'
    $runs = [ordered]@{}
    # 从最旧的归档读到当前文件，同一 runId 跨轮转连续汇总。
    $files = @(foreach ($n in Get-LogArchiveNumbers $current) { "$current.$n" }) + $current
    foreach ($file in $files) {
        if (![IO.File]::Exists($file)) { continue }
        try {
            $stream = [IO.File]::Open($file, 'Open', 'Read', 'ReadWrite, Delete')
        } catch [IO.FileNotFoundException] { continue } # 恰好被轮转
        $reader = [IO.StreamReader]::new($stream, [Text.Encoding]::UTF8)
        try {
            while ($null -ne ($line = $reader.ReadLine())) {
                try { $row = $line | ConvertFrom-Json } catch { Write-Warning "跳过不完整的记录：$file"; continue }
                if ($Name -and $Name -ne $row.profile) { continue }
                $id = [string]$row.runId
                if (!$runs.Contains($id)) {
                    $runs[$id] = @{
                        profile = $row.profile; first = $row.utc; samples = 0; missing = 0
                        total = 0.0; peak = $null; last = $null
                    }
                }
                $run = $runs[$id]
                if ($row.event -ne 'SAMPLE') {
                    $run.state = $row.event
                    if ($row.event -eq 'EXITED') { $run.duration = $row.durationSeconds }
                    continue
                }
                $run.last = $row.privateWorkingSetMiB
                if ($null -eq $run.last) { $run.missing++; continue }
                $run.samples++
                $run.total += $run.last
                if ($null -eq $run.peak -or $run.last -gt $run.peak) { $run.peak = $run.last }
            }
        } finally { $reader.Dispose() }
    }
    foreach ($id in $runs.Keys) {
        $run = $runs[$id]
        [pscustomobject]@{
            Profile = $run.profile
            Started = $run.first
            State = $run.state
            Samples = $run.samples
            Missing = $run.missing
            LastMiB = $run.last
            AvgMiB = if ($run.samples) { [math]::Round($run.total / $run.samples, 2) }
            PeakMiB = $run.peak
            Seconds = $run.duration
            RunId = $id
        }
    }
}
