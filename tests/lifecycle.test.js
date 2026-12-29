'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { transitions, browser, staleCases, events } = require('./lifecycle-cases.json');

const source = file => fs.readFileSync(path.join(__dirname, '../src', file), 'utf8');
const lifecycle = source('lifecycle.ps1');
const registry = source('instance.ps1');
const launcher = source('fingerprint.ps1');
const monitor = source('monitor.ps1');

// Exercise the actual data table on Linux. The Windows suite feeds these same
// expectations to the PowerShell predicate, registry writer and monitor.
const body = lifecycle.match(/\$script:InstanceTransitions = @\{([^}]+)\}/)[1];
const table = new Map(body.trim().split(/\r?\n/).map(line => {
  const [, from, list] = line.match(/^\s*(\w+)\s*=\s*@\((.*)\)$/);
  return [from, list.split(',').map(item => item.trim().match(/^'([a-z]+)'$/)[1])];
}));
const legal = (from, to) => table.get(from)?.includes(to) ?? false;

test('exactly eight lifecycle states and no unknown or duplicate targets', () => {
  assert.equal(table.size, 8);
  assert.deepEqual([...table.keys()].sort(), Object.keys(transitions).sort());
  for (const next of table.values()) {
    assert.equal(new Set(next).size, next.length);
    assert.ok(next.every(state => table.has(state)));
  }
  assert.equal(legal('unknown', 'ready'), false);
});

for (const [from, expected] of Object.entries(transitions)) {
  test('all legal and illegal transitions from ' + from, () => {
    for (const to of [...table.keys(), 'unknown', '']) {
      assert.equal(legal(from, to), expected.includes(to), from + ' -> ' + to);
    }
  });
}

function trace(states) {
  let from = 'closed';
  return states.split(' ').map(to => {
    if (!legal(from, to)) throw new Error(from + ' -> ' + to);
    const event = { from, to, event: events[to] };
    from = to;
    return event;
  });
}

test('normal exit and relaunch preserve the legacy event names', () => {
  const rows = trace('created starting ready idle ready closing closed created starting degraded idle degraded closing closed');
  assert.deepEqual(rows.map(row => row.event), [
    'CREATED', 'STARTING', 'READY', 'IDLE', 'READY', 'EXITING', 'EXITED',
    'CREATED', 'STARTING', 'DEGRADED', 'IDLE', 'DEGRADED', 'EXITING', 'EXITED'
  ]);
  assert.equal(trace('created starting failed closing closed')[2].event, 'FAILED');
  assert.throws(() => trace('created ready'), /created -> ready/);
  assert.throws(() => trace('created starting failed ready'), /failed -> ready/);
  assert.throws(() => trace('created starting ready closed'), /ready -> closed/);
});

// Independent identity model for the shared Windows fixtures. Adjacent UTC
// ticks can be equal as JS Numbers, so process start times must stay strings.
for (const { name, state, unregistered, observed, stale } of staleCases) {
  test('stale identity: ' + name, () => {
    const current = state?.toLowerCase() ?? 'closed';
    const alive = !unregistered && observed?.pid === browser.pid && observed.started === browser.started;
    assert.equal(['starting', 'ready'].includes(current) && !alive, stale);
  });
}

test('stale check is pure and recovery runs under the instance lock', () => {
  const pure = lifecycle.slice(lifecycle.indexOf('function Test-InstanceIdentity'), lifecycle.indexOf('function Get-InstanceAvailability'));
  assert.doesNotMatch(pure, /Get-Process|Get-InstanceProcessIdentity|Write-|\[IO\./);
  assert.match(pure, /\$Observed\.pid -eq \[string\]\$ProcessId/);
  assert.match(pure, /\$Observed\.started -ceq \[string\]\$Started/);
  assert.match(pure, /'starting','ready' -and\s+!\(Test-InstanceIdentity/);
  assert.match(registry, /\$handle = \[IO\.File\]::Open\(.*'None'\)[\s\S]*'instance\.lock'\) \{\s+Repair-StaleInstance[\s\S]*return \$handle/);
  assert.match(lifecycle, /Test-InstanceProcess \$run\.agentPid.*return[\s\S]*Test-InstanceStale \$run \$browser[\s\S]*'stale/);
});

test('transition rows use the existing timestamp, profile, run, redaction and JSONL channel', () => {
  const writer = registry.slice(registry.indexOf('function Write-InstanceEvent'));
  assert.match(writer, /utc = \[datetime\]::UtcNow\.ToString\('o'\)/);
  assert.match(writer, /profile = \$Run\.name\s+runId = \$Run\.runId\s+event = \$EventName/);
  assert.match(writer, /'reason'[\s\S]*Protect-LogMessage[\s\S]*ConvertTo-Json.*-Compress[\s\S]*'memory\.jsonl'/);
  assert.match(lifecycle, /from = \$from; to = \$to; port = \$Run\.port; reason = \$Reason/);
  assert.match(lifecycle, /\$eventName = \$to\.ToUpperInvariant\(\)/);
  assert.match(lifecycle, /'closing'\) \{ \$eventName = 'EXITING'/);
  assert.match(lifecycle, /'closed'\) \{\s+\$eventName = 'EXITED'[\s\S]*\$details\.durationSeconds/);
  assert.match(lifecycle, /Write-AtomicJson \$record \$next[\s\S]*Write-InstanceEvent \$Run \$Runtime \$eventName \$details/);
});

test('rejected transition records from/to and reason, then throws before writing state', () => {
  const setter = lifecycle.slice(lifecycle.indexOf('function Set-InstanceState'), lifecycle.indexOf('function Complete-Instance'));
  assert.match(setter, /Test-InstanceTransition \$from \$to[\s\S]*'INVALID_TRANSITION' @\{\s+from = \$from; to = \$to; reason = [^\n]+\s+\}\s+throw /);
  assert.ok(setter.indexOf('throw ') < setter.indexOf('Write-AtomicJson'));
});

test('launcher registers before spawning, gates readiness on handshake and preserves auto-close', () => {
  assert.match(launcher, /Set-InstanceState .*'created'.*\s+Set-InstanceState .*'starting'[\s\S]*Start-Process -FilePath \$script:ChromeExe/);
  assert.match(launcher, /\$phase -eq 'READY'[\s\S]*-lt \$Deadline\) \{\s+Set-InstanceState .*'ready'/);
  assert.match(launcher, /Set-InstanceState .*'degraded' \$reason[\s\S]*-eq 'ready' -and \$monitorReady[\s\S]*Set-InstanceState .*'failed' \$_\.Exception\.Message/);
  assert.match(launcher, /\$Ready -is \[bool\] -and \$Ready\) \{\s+if \(\$script:Resources.autoCloseLauncher\) \{ return \}/);
});

test('monitor idle adapter delegates to the original timer and respects unavailable observations', () => {
  assert.match(registry, /'monitor\.ps1'\)\) \{\s+Set-Alias -Scope Local -Name Update-InstanceIdle -Value Update-LifecycleIdle/);
  assert.match(monitor, /function Update-InstanceIdle\([^)]+\)[\s\S]*Test-IdleTimeout \$Entry[\s\S]*'IDLE_NOTIFY'/);
  assert.match(lifecycle, /& \$\{function:Update-InstanceIdle\} @PSBoundParameters/);
  assert.match(lifecycle, /\$Entry\.unavailable\) \{ return \}[\s\S]*lastIdleObservation -cne \$Entry\.idle\.observation/);
});
