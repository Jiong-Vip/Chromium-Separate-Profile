'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const cases = require('./management-cases.json');

const source = name => fs.readFileSync(path.join(__dirname, '../src', name), 'utf8');
const manage = source('manage.ps1');
const launcher = source('fingerprint.ps1');

// Independent model. The Windows suite passes the same fixtures directly to
// the PowerShell functions, including the launcher's existing name validator.
function parse([verb, name, ...options]) {
  const command = verb?.toLowerCase();
  if (command === 'list' && name === undefined) return { command, name: null, force: false };
  if (!['status', 'stop', 'restart'].includes(command)) return null;
  if (!name || name.length > 64 || /^--|^[. ]|[. ]$|[\\/:*?"<>|\x00-\x1f]/.test(name)) return null;
  if (/^(?:_template|_runtime)$|^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i.test(name)) return null;
  const force = command === 'stop' && options.length === 1 && options[0] === '--force';
  return !options.length || force ? { command, name, force } : null;
}

for (const { args, ...expected } of cases.valid) {
  test('management accepts ' + JSON.stringify(args), () => assert.deepEqual(parse(args), expected));
}
for (const args of cases.invalid) {
  test('management rejects ' + JSON.stringify(args), () => assert.equal(parse(args), null));
}

for (const { name, state, pid, mib, line } of cases.summary) {
  test('management summary for ' + state, () => {
    const memory = mib === null ? '-' : mib.toFixed(2) + ' MiB';
    assert.equal([name, state, 'PID=' + (pid ?? '-'), memory].join('    '), line);
  });
}

for (const { browser, ms, limit, force, decision } of cases.pending) {
  test('pending stop at ' + ms + '/' + limit + 'ms, browser=' + browser + ', force=' + force, () => {
    const result = ms < limit ? 'wait' : browser && force ? 'force' : 'timeout';
    assert.equal(result, decision);
  });
}

test('PowerShell restricts force to one exact stop argument and waits before escalating', () => {
  assert.match(manage, /\$command -eq 'stop' -and \$Tokens.Count -eq 3 -and \$Tokens\[2\] -ceq '--force'/);
  assert.match(manage, /if \(\$ElapsedMs -lt \$TimeoutMs\) \{ return 'wait' \}\s+if \(\$BrowserRunning -and \$Force\)/);
  assert.match(manage, /Send-ManagedClose \$Target \$Run \$false[\s\S]*\$timeout = 10000[\s\S]*Get-StopDecision [^\n]*\$Force/);
  assert.match(manage, /if \(\$decision -eq 'force'\)[\s\S]*Send-ManagedClose \$Target \$Run \$true\s+\$Force = \$false/);
  assert.doesNotMatch(manage, /Stop-Process|taskkill|Invoke-Expression/i);
});

test('both close modes pin the process and check directory, start ticks and registration again', () => {
  const send = manage.slice(manage.indexOf('function Send-ManagedClose'), manage.indexOf('function Stop-ManagedProfile'));
  assert.match(send, /Get-BrowserOwners \$Target.userDataDir[\s\S]*\$browser.Handle[\s\S]*StartTime.ToUniversalTime\(\).Ticks/);
  assert.match(send, /Test-InstanceIdentity \$Run.browserPid \$Run.browserStarted[\s\S]*\$owners\[0\].ProcessId -ne \$browser.Id/);
  assert.match(send, /\$current.runId -ne \$Run.runId[\s\S]*Test-InstanceIdentity \$current.browserPid \$current.browserStarted[\s\S]*if \(\$Force\) \{\s+\$browser.Kill\(\)[\s\S]*\$browser.CloseMainWindow\(\)/);
  assert.equal(manage.match(/\.Kill\(/g).length, 1);
});

test('management reuses locked recovery, closes via lifecycle, releases lock before saved launch', () => {
  assert.match(manage, /Open-InstanceLock \$target.lockPath[\s\S]*Read-ManagedRun \$target[\s\S]*Stop-ManagedProfile \$target[\s\S]*\$lock.Dispose\(\)[\s\S]*Start-FromSaved \$ProjectName/);
  assert.match(manage, /if \(!\$browserRunning\) \{\s+if \(\$Lock\)[\s\S]*Set-InstanceState [^\n]*'closing'[\s\S]*Test-InstanceProcess \$Run.agentPid \$Run.agentStarted[\s\S]*Complete-Instance/);
  assert.doesNotMatch(manage, /Write-AtomicJson|Start-Process|Complete-Launch/);
});

test('launcher appends management after the four existing choices and keeps creation as default', () => {
  const menu = launcher.slice(launcher.indexOf('function Show-MainMenu'), launcher.indexOf('function Show-ExtMenu'));
  assert.match(menu, /新建分身[\s\S]*启动已有分身[\s\S]*扩展管理[\s\S]*打开数据目录[\s\S]*管理运行中分身[\s\S]*-Default 0/);
  assert.match(launcher, /3 \{ Start-Process explorer.exe [^\n]+\s+4 \{[\s\S]*'manage.ps1'[\s\S]*Show-ManagementMenu\s+return/);
});
