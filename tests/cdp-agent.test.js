'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

function exercise(t, scenario, extra = {}, prepare) {
  const dir = fs.mkdtempSync(path.join(__dirname, '.agent-test-'));
  t.after(() => fs.rmSync(dir, { force: true, recursive: true }));
  const payload = path.join(dir, 'run.json');
  const cfg = {
    scenario, port: 12345, browserPid: 8765, runId: 'unique-run',
    deadlineUtcMs: Date.now() + 2000, commandTimeoutMs: 300,
    userAgent: 'Fixture', locale: 'en-US', timezone: 'UTC', hardware: { cores: 4 },
    ...extra,
  };
  fs.writeFileSync(payload, JSON.stringify(cfg));
  const logPath = path.join(dir, 'agent.log');
  if (prepare) prepare(logPath);
  const result = spawnSync(process.execPath, [
    '--require', path.join(__dirname, 'mock-browser.cjs'),
    path.resolve(__dirname, '../src/cdp-agent.js'), payload,
  ], { timeout: 5000, encoding: 'utf8' });
  assert.ifError(result.error);
  assert.equal(result.stderr, '');
  const status = JSON.parse(fs.readFileSync(payload + '.status', 'utf8'));
  const log = fs.existsSync(logPath) ? fs.readFileSync(logPath, 'utf8') : '';
  const trace = fs.existsSync(payload + '.calls') ?
    fs.readFileSync(payload + '.calls', 'utf8').trim().split('\n').map(JSON.parse) : [];
  assert.equal(status.runId, cfg.runId);
  assert.equal(status.browserPid, cfg.browserPid);
  assert.equal(status.agentPid, result.pid);
  assert.equal(result.status, status.state === 'READY' ? 0 : 1);
  return { status, log, trace, calls: trace.map(entry => entry.method) };
}

test('legacy payload reports READY without routine diagnostic writes', t => {
  const { status, log } = exercise(t, 'normal');
  assert.equal(status.state, 'READY');
  assert.equal(log, '');
});

test('an empty profile timezone leaves the system timezone intact, even with a region', t => {
  const { status, calls } = exercise(t, 'paused', { region: 'US', timezone: '' });
  assert.equal(status.state, 'READY');
  assert.ok(calls.includes('Network.setUserAgentOverride'));
  assert.ok(!calls.includes('Emulation.setTimezoneOverride'));
});

test('warn records a recoverable fallback which error filters out', t => {
  const warning = exercise(t, 'list-unavailable');
  assert.equal(warning.status.state, 'READY');
  assert.match(warning.log, /\[warn\].*using Target\.getTargets/);
  assert.doesNotMatch(warning.log, /READY|CONNECTED/);
  const errors = exercise(t, 'list-unavailable', { logging: { level: 'error' } });
  assert.equal(errors.status.state, 'READY');
  assert.equal(errors.log, '');
});

test('debug diagnostics contain counts but never the start URL or configured geolocation', t => {
  const { status, log } = exercise(t, 'normal', {
    logging: { level: 'debug' }, startUrl: 'https://private.invalid/?token=secret',
    geolocation: { latitude: 12.3456, longitude: -98.7654, accuracy: 50 },
  });
  assert.equal(status.state, 'READY');
  assert.match(log, /\[debug\].*startup snapshot: 1 pages, 1 documents/);
  assert.match(log, /\[info\].*READY/);
  assert.doesNotMatch(log, /private|secret|12\.3456|98\.7654/);
});

for (const redactUrls of [true, false]) {
  test('sensitive CDP errors are cleaned in logs and status, redactUrls=' + redactUrls, t => {
    const { status, log } = exercise(t, 'Page.navigate', {
      startUrl: 'https://sample.invalid/',
      logging: { level: 'error', redactUrls },
      errorMessage: 'bad https://user:secret@private.invalid/path?key=token#frag\r\nlat=12.3456 lon=-98.7654',
    });
    assert.equal(status.state, 'FAILED');
    assert.match(log, /\[error\].*FAILED/);
    for (const message of [log.trim(), status.reason]) {
      assert.match(message, /Page\.navigate: bad/);
      assert.match(message, redactUrls ? /\[url\]/ : /https:\/\/private\.invalid/);
      if (redactUrls) assert.doesNotMatch(message, /private/);
      assert.doesNotMatch(message, /secret|user|path|token|frag|12\.3456|98\.7654|[\r\n]/);
    }
  });
}

test('an unavailable rotation destination cannot prevent READY or debugger release', t => {
  const { status, log, calls } = exercise(t, 'paused', {
    logging: { level: 'debug', maxFileSizeMB: 1, maxFiles: 2 },
  }, file => {
    fs.writeFileSync(file, 'x'.repeat(1024 * 1024));
    fs.mkdirSync(file + '.1');
  });
  assert.equal(status.state, 'READY');
  assert.ok(calls.includes('Runtime.runIfWaitingForDebugger'));
  assert.equal(log.length, 1024 * 1024);
});

for (const scenario of ['normal', 'paused']) {
  test('READY after page initialization: ' + scenario, t => {
    const { status, log, calls } = exercise(t, scenario, {
      logging: { level: 'info' },
      startUrl: scenario === 'paused' ? 'https://example.invalid/' : '',
    });
    assert.equal(status.state, 'READY');
    assert.deepEqual(log.match(/STARTING|CONNECTED|INITIALIZING|READY/g),
      ['STARTING', 'CONNECTED', 'INITIALIZING', 'READY']);
    assert.deepEqual(calls.slice(0, 4), [
      '127.0.0.1:12345/json/version', 'SystemInfo.getProcessInfo',
      '127.0.0.1:12345/json/list', 'Target.setAutoAttach',
    ]);
    assert.equal(calls.filter(x => x === 'Page.addScriptToEvaluateOnNewDocument').length, 1);
    assert.ok(!calls.includes('Page.reload'));
    assert.ok(!calls.includes('Target.attachToTarget'));
    if (scenario === 'paused') {
      assert.deepEqual(calls.slice(-3), ['Runtime.runIfWaitingForDebugger', 'Target.getTargetInfo', 'Page.navigate']);
    } else {
      assert.ok(!calls.includes('Page.navigate'));
    }
  });
}

for (const [scenario, message] of [
  ['redirect', /expected local browser/],
  ['wrong-pid', /PID mismatch/],
  ['disconnect', /WebSocket closed/],
  ['SystemInfo.getProcessInfo', /mock rejected/],
  ['Target.setAutoAttach', /mock rejected/],
  ['Network.setUserAgentOverride', /mock rejected/],
  ['Emulation.setTimezoneOverride', /mock rejected/],
  ['Emulation.setLocaleOverride', /mock rejected/],
  ['Emulation.setHardwareConcurrencyOverride', /mock rejected/],
  ['Page.addScriptToEvaluateOnNewDocument', /mock rejected/],
  ['no-script-id', /registration/],
  ['navigation-error', /navigation failure/],
  ['detached', /startup page detached/],
  ['stall', /timeout: Network\.setUserAgentOverride/],
  ['http-hang', /startup timeout/],
  ['no-page', /startup timeout/],
]) {
  test('FAILED without READY: ' + scenario, t => {
    const { status, calls, log } = exercise(t, scenario, {
      startUrl: 'https://example.invalid/',
      deadlineUtcMs: Date.now() + (['http-hang', 'no-page'].includes(scenario) ? 650 : 2000),
    });
    assert.equal(status.state, 'FAILED');
    assert.match(status.reason, message);
    assert.doesNotMatch(log, /READY/);
    if (scenario === 'redirect') assert.equal(calls.length, 1);
    if (['wrong-pid', 'SystemInfo.getProcessInfo'].includes(scenario)) {
      assert.deepEqual(calls.slice(1), ['SystemInfo.getProcessInfo']);
    }
    if (!['navigation-error', 'detached'].includes(scenario)) assert.ok(!calls.includes('Page.navigate'));
  });
}

const startUrl = 'https://example.invalid/';
const register = 'Page.addScriptToEvaluateOnNewDocument';
const resume = 'Runtime.runIfWaitingForDebugger';
const blank = { id: 'target1', type: 'page', url: 'about:blank' };
const restored = { ...blank, url: 'https://restored.invalid/form' };
const frame = { id: 'frame', type: 'iframe', url: 'https://child.invalid/' };
const matching = (trace, method) => trace.filter(call => call.method === method);
const actions = trace => trace.filter(call => ['Page.reload', 'Page.navigate'].includes(call.method));

for (const scenario of ['filtered', 'old-filter']) {
  test('only auto-attach subscribes to events, non-documents only resume if paused: ' + scenario, t => {
    const { status, trace, calls } = exercise(t, scenario, {
      snapshot: [blank, frame, { id: 'service', type: 'service_worker' }],
      auto: [
        { id: blank.id, sessionId: 'main' }, { id: frame.id, sessionId: 'child' },
        { id: 'service', sessionId: 'worker', paused: true },
        { id: 'background', type: 'background_page', sessionId: 'extension' },
        { id: 'tab', type: 'tab', sessionId: 'tab' },
      ],
    });
    assert.equal(status.state, 'READY');
    assert.deepEqual(calls.filter(m => m.endsWith('.enable') || m === 'Target.setDiscoverTargets'), []);
    const base = { autoAttach: true, waitForDebuggerOnStart: true, flatten: true };
    const expected = [{ ...base, filter: [{ type: 'page' }, { type: 'iframe' }, { exclude: true }] }];
    if (scenario === 'old-filter') expected.push(base);
    assert.deepEqual(matching(trace, 'Target.setAutoAttach').map(c => c.params), expected);
    assert.equal(matching(trace, 'Target.attachToTarget').length, 0);
    for (const id of ['main', 'child']) {
      assert.deepEqual(trace.filter(c => c.sessionId === id).map(c => c.method), [
        'Network.setUserAgentOverride', 'Emulation.setTimezoneOverride',
        'Emulation.setLocaleOverride', 'Emulation.setHardwareConcurrencyOverride', register,
      ]);
    }
    assert.deepEqual(trace.filter(c => ['worker', 'extension', 'tab'].includes(c.sessionId))
      .map(c => [c.sessionId, c.method]), [['worker', resume]]);
  });
}

for (const scenario of ['manual-only', 'manual-event-first', 'manual-late-event', 'manual-race', 'manual-race-error']) {
  test('one initialization across attach event and manual response: ' + scenario, t => {
    const { status, trace } = exercise(t, scenario, { auto: [], startUrl });
    assert.equal(status.state, 'READY');
    assert.deepEqual(matching(trace, 'Target.attachToTarget').map(c => c.params),
      [{ targetId: blank.id, flatten: true }]);
    const owner = scenario.startsWith('manual-race') ? 'auto-late' : 'manual-target1';
    for (const method of ['Network.setUserAgentOverride', 'Emulation.setTimezoneOverride',
      'Emulation.setLocaleOverride', 'Emulation.setHardwareConcurrencyOverride', register]) {
      assert.deepEqual(matching(trace, method).map(c => c.sessionId), [owner]);
    }
    assert.deepEqual(actions(trace).map(c => [c.method, c.sessionId, c.params.url]),
      [['Page.navigate', owner, startUrl]]);
    assert.equal(matching(trace, resume).length, owner === 'auto-late' ? 1 : 0);
  });
}

test('two sessions for one target share scripts and paused sessions wait for registration', t => {
  const { status, trace, calls } = exercise(t, 'two-sessions', {
    startUrl, badge: { enabled: true, label: 'test' },
    auto: [{ id: blank.id, sessionId: 'a', paused: true }, { id: blank.id, sessionId: 'b', paused: true }],
    afterReady: [{ id: blank.id, sessionId: 'c', paused: true }],
  });
  assert.equal(status.state, 'READY');
  assert.equal(matching(trace, 'Target.attachToTarget').length, 0);
  assert.deepEqual(matching(trace, 'Network.setUserAgentOverride').map(c => c.sessionId), ['a']);
  assert.deepEqual(matching(trace, register).map(c => c.sessionId), ['a', 'a']);
  assert.deepEqual(matching(trace, resume).map(c => c.sessionId), ['a', 'b', 'c']);
  assert.ok(calls.lastIndexOf(register) < calls.indexOf(resume));
  assert.deepEqual(actions(trace).map(c => c.sessionId), ['a']);
});

test('a late pause notification for the manual session is honored exactly once', t => {
  const { status, calls, trace } = exercise(t, 'manual-late-pause', {
    snapshot: [restored], auto: [], reloadRestoredPages: true,
  });
  assert.equal(status.state, 'READY');
  assert.deepEqual(matching(trace, resume).map(c => c.sessionId), ['manual-target1']);
  assert.ok(calls.indexOf(register) < calls.indexOf(resume));
  assert.deepEqual(actions(trace), []);
});

test('one failed resume cannot prevent other waiting sessions from being released', t => {
  const { status, trace } = exercise(t, 'resume-error', {
    auto: [{ id: blank.id, sessionId: 'resume-failure', paused: true },
      { id: blank.id, sessionId: 'second', paused: true }],
  });
  assert.equal(status.state, 'FAILED');
  assert.match(status.reason, /Runtime.runIfWaitingForDebugger/);
  assert.deepEqual(matching(trace, resume).map(c => c.sessionId), ['resume-failure', 'second']);
});

test('duplicate list entries are normalized and only the missing target gets a manual session', t => {
  const { status, trace } = exercise(t, 'mixed', {
    snapshot: [blank, blank, frame, frame], auto: [{ id: blank.id, sessionId: 'main' }], startUrl,
  });
  assert.equal(status.state, 'READY');
  assert.deepEqual(matching(trace, 'Target.attachToTarget').map(c => c.params.targetId), [frame.id]);
  assert.deepEqual(matching(trace, register).map(c => c.sessionId).sort(), ['main', 'manual-frame']);
  assert.deepEqual(actions(trace).map(c => [c.method, c.sessionId]), [['Page.navigate', 'main']]);
});

test('verified WebSocket supplies the startup snapshot when the HTTP list is unavailable', t => {
  const { status, trace } = exercise(t, 'list-unavailable', { startUrl });
  assert.equal(status.state, 'READY');
  assert.equal(matching(trace, 'Target.getTargets').length, 1);
  assert.equal(matching(trace, register).length, 1);
  assert.deepEqual(actions(trace).map(c => c.method), ['Page.navigate']);
});

for (const [name, extra] of [
  ['default config on restored HTTP page', { snapshot: [restored] }],
  ['explicitly disabled compatibility reload', { snapshot: [restored], reloadRestoredPages: false }],
  ['empty URL of a pending document', { snapshot: [{ ...blank, url: '' }] }],
  ['blank configured as start URL', { startUrl: 'about:blank' }],
  ['multiple blank pages', { snapshot: [blank, { ...blank, id: 'other' }] }],
  ['restored page and ambiguous blank', { snapshot: [restored, blank].map((p, i) => ({ ...p, id: 'p' + i })) }],
  ['blank with opener', { auto: [{ id: blank.id, sessionId: 'popup', openerId: 'other' }] }],
  ['URL changed before attach', { auto: [{ ...restored, sessionId: 'moved' }] }],
  ['URL changed during script registration', { current: { url: restored.url } }],
  ['opener visible only on recheck', { current: { openerFrameId: 'opener' } }],
  ['new blank after empty startup snapshot', { snapshot: [], auto: [{ ...blank, sessionId: 'later' }] }],
  ['paused restored page', { snapshot: [restored], reloadRestoredPages: true,
    auto: [{ id: restored.id, sessionId: 'paused', paused: true }] }],
  ['internal page', { snapshot: [{ ...blank, url: 'chrome://newtab/' }], reloadRestoredPages: true }],
  ['restored document changed', { snapshot: [restored], reloadRestoredPages: true, current: { url: startUrl } }],
  ['frame changed before reload', { snapshot: [restored], reloadRestoredPages: true, frame: { url: startUrl } }],
  ['no loader ID', { snapshot: [restored], reloadRestoredPages: true, frame: { loaderId: '' } }],
]) {
  test('no reload or navigation: ' + name, t => {
    const { status, trace } = exercise(t, 'no-action', { startUrl, ...extra });
    assert.equal(status.state, 'READY');
    assert.ok(matching(trace, register).length > 0);
    assert.deepEqual(actions(trace), []);
  });
}

test('new tabs, restored subframes, and non-page targets never claim the start URL or reload', t => {
  const { status, trace } = exercise(t, 'new-tabs', {
    startUrl, snapshot: [blank, frame], reloadRestoredPages: true,
    auto: [{ id: 'early', sessionId: 'new-before-ready' }, { id: blank.id, sessionId: 'launch' },
      { id: frame.id, sessionId: 'frame' }],
    afterReady: [
      { id: 'later', sessionId: 'new-blank', paused: true },
      { id: 'other', sessionId: 'new-http', url: restored.url },
      { id: 'later-frame', sessionId: 'new-frame', type: 'iframe', paused: true },
      { id: 'worker', sessionId: 'worker', type: 'service_worker', paused: true },
    ],
  });
  assert.equal(status.state, 'READY');
  assert.deepEqual(actions(trace).map(c => [c.method, c.sessionId]), [['Page.navigate', 'launch']]);
  assert.deepEqual(matching(trace, 'Target.getTargetInfo').map(c => c.sessionId), ['launch']);
  assert.deepEqual(matching(trace, register).map(c => c.sessionId).sort(),
    ['frame', 'launch', 'new-before-ready', 'new-blank', 'new-frame', 'new-http']);
  assert.deepEqual(matching(trace, resume).map(c => c.sessionId).sort(), ['new-blank', 'new-frame', 'worker']);
});

test('compatibility reload requires opt-in, an unchanged HTTP(S) document and a main-frame loader', t => {
  const { status, trace, calls } = exercise(t, 'opt-in', {
    startUrl, snapshot: [restored, frame], reloadRestoredPages: true,
    afterReady: [{ id: restored.id, sessionId: 'duplicate' }],
  });
  assert.equal(status.state, 'READY');
  assert.deepEqual(actions(trace).map(c => [c.method, c.sessionId, c.params]), [
    ['Page.reload', 'page1', { ignoreCache: false, loaderId: 'loader1', checkForRepost: true }],
  ]);
  assert.ok(calls.indexOf(register) < calls.indexOf('Page.reload'));
});

test('immediate execution on existing pages, retry only rejected optional parameters', t => {
  const { status, trace } = exercise(t, 'old-protocol', { snapshot: [restored] });
  assert.equal(status.state, 'READY');
  assert.deepEqual(matching(trace, register).map(c => c.params), [{ runImmediately: true }, {}]);
  assert.deepEqual(actions(trace), []);
});

test('owner detach or target destruction starts a fresh cycle without replaying the start URL', t => {
  const { status, trace } = exercise(t, 'new-cycle', {
    startUrl, afterReady: [
      { id: blank.id, sessionId: 'duplicate' }, { detach: 'duplicate' },
      { id: blank.id, sessionId: 'still-duplicate' }, { detach: 'page1' },
      { id: blank.id, sessionId: 'cycle-two' }, { detach: 'still-duplicate' },
      { destroy: blank.id }, { id: blank.id, sessionId: 'cycle-three' },
    ],
  });
  assert.equal(status.state, 'READY');
  assert.deepEqual(matching(trace, register).map(c => c.sessionId), ['page1', 'cycle-three']);
  assert.deepEqual(matching(trace, 'Network.setUserAgentOverride').map(c => c.sessionId),
    ['page1', 'cycle-two', 'cycle-three']);
  assert.deepEqual(actions(trace).map(c => c.sessionId), ['page1']);
});

test('old script response cannot advance a replacement session', t => {
  const { status, trace } = exercise(t, 'late-reply', {
    startUrl, badge: { enabled: true, label: 'test' },
    afterReady: [{ detach: 'page1' }, { id: blank.id, sessionId: 'interrupted' }],
  });
  assert.equal(status.state, 'READY');
  assert.deepEqual(matching(trace, register).map(c => c.sessionId),
    ['page1', 'page1', 'interrupted', 'replacement', 'replacement']);
  assert.deepEqual(actions(trace).map(c => c.sessionId), ['page1']);
});

test('a post-READY failure is logged for its target and releases the paused session', t => {
  const { status, trace, log } = exercise(t, 'late-failure', {
    afterReady: [{ id: 'bad', sessionId: 'failing', paused: true }, { id: 'bad', sessionId: 'duplicate' }],
  });
  assert.equal(status.state, 'READY');
  assert.match(log, /target bad initialization failed: .*mock rejected/);
  assert.deepEqual(matching(trace, register).map(c => c.sessionId), ['page1', 'failing']);
  assert.deepEqual(matching(trace, resume).map(c => c.sessionId), ['failing']);
});

test('a failed target can retry only after the failed session detaches', t => {
  const { status, trace, log } = exercise(t, 'retry', {
    afterReady: [{ id: 'bad', sessionId: 'failing' }],
  });
  assert.equal(status.state, 'READY');
  assert.match(log, /target bad initialization failed/);
  assert.deepEqual(matching(trace, register).map(c => c.sessionId), ['page1', 'failing', 'retry']);
  assert.deepEqual(actions(trace), []);
});

for (const [scenario, extra, error] of [
  ['Target.attachToTarget', { auto: [] }, /mock rejected/],
  ['manual-no-session', { auto: [] }, /session ID/],
  ['badge-failure', { badge: { enabled: true, label: 'test' } }, /registration/],
  ['Runtime.runIfWaitingForDebugger', { auto: [{ id: blank.id, sessionId: 'wait', paused: true }] }, /mock rejected/],
  ['Page.reload', { snapshot: [restored], reloadRestoredPages: true }, /mock rejected/],
  ['unexpected-target', { current: { targetId: 'unrelated' } }, /confirm page identity/],
  ['iframe-only', { snapshot: [frame], deadline: 700 }, /startup timeout/],
  ['child-only', { snapshot: [{ ...blank, parentFrameId: 'parent' }], deadline: 700 }, /startup timeout/],
  ['prerender-only', { snapshot: [{ ...blank, subtype: 'prerender' }], deadline: 700 }, /startup timeout/],
  ['second-page-failure', { snapshot: [blank, { ...restored, id: 'bad' }],
    auto: [{ id: blank.id, sessionId: 'good' }, { id: 'bad', sessionId: 'failing' }] }, /target bad.*mock rejected/],
]) {
  test('no premature READY: ' + scenario, t => {
    const { status, log, trace } = exercise(t, scenario, {
      startUrl, ...extra, deadlineUtcMs: Date.now() + (extra.deadline || 2000),
    });
    assert.equal(status.state, 'FAILED');
    assert.match(status.reason, error);
    assert.doesNotMatch(log, /READY/);
    if (scenario !== 'Page.reload') assert.deepEqual(actions(trace), []);
  });
}
