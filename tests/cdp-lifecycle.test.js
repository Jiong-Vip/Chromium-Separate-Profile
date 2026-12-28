'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { EventEmitter } = require('node:events');
const { PassThrough } = require('node:stream');
const { createLogger } = require('../src/logging');

const filename = path.resolve(__dirname, '../src/cdp-agent.js');
const agent = new vm.Script(fs.readFileSync(filename, 'utf8'), { filename });
const flush = () => new Promise(resolve => setImmediate(resolve));
const resume = 'Runtime.runIfWaitingForDebugger';
const register = 'Page.addScriptToEvaluateOnNewDocument';

// A separate clock for each agent or page. Inspect live timers even after mock process.exit.
function clock() {
  const timers = new Map();
  let now = 0;
  let seq = 0;
  function setTimeout(fn, ms) {
    timers.set(++seq, { fn, at: now + ms });
    return seq;
  }
  function tick(ms) {
    const end = now + ms;
    while (timers.size) {
      const [id, next] = [...timers].sort((a, b) => a[1].at - b[1].at)[0];
      if (next.at > end) break;
      timers.delete(id);
      now = next.at;
      next.fn();
    }
    now = end;
  }
  return { timers, tick, setTimeout, clearTimeout: id => timers.delete(id) };
}

// Unlike the child-process tests, hold each CDP reply until explicitly delivered.
// Read the agent's own state in its VM without adding diagnostics to production.
async function boot(cfg = {}, snapshot = []) {
  const time = clock();
  const calls = [];
  const reports = [];
  const logs = [];
  const exits = [];
  const payload = {
    browserPid: 1234, port: 12345, runId: 'vm', userAgent: 'Fixture',
    deadlineUtcMs: Date.now() + 20000, commandTimeoutMs: 100, ...cfg,
  };
  const files = {
    readFileSync: () => JSON.stringify(payload),
    lstatSync: () => undefined,
    readdirSync: () => [],
    writeFileSync: (_, data) => reports.push(JSON.parse(data)),
    appendFileSync: (_, data) => logs.push(data),
    renameSync() {},
  };
  const logging = { createLogger: (...args) => createLogger(...args, files) };
  const http = {
    get(options, handle) {
      const res = new PassThrough();
      res.statusCode = 200;
      handle(res);
      res.end(JSON.stringify(options.path === '/json/list' ? snapshot :
        { webSocketDebuggerUrl: 'ws://127.0.0.1:12345/devtools/browser/mock' }));
      return Object.assign(new EventEmitter(), { setTimeout() {} });
    },
  };
  class WebSocket extends EventTarget {
    constructor() {
      super();
      queueMicrotask(() => this.dispatchEvent(new Event('open')));
    }
    send(data) { calls.push(JSON.parse(data)); }
  }
  const context = vm.createContext({
    ...time, WebSocket, AbortController, DOMException,
    process: { argv: ['node', filename, 'payload.json'], pid: 1, exit: code => exits.push(code), on() {} },
    require: name => ({ fs: files, http, path, './logging': logging })[name],
  });
  agent.runInContext(context);
  await flush();
  const state = vm.runInContext('({ ws, targets, sessions, pending, send, buildInitScript, buildBadgeScript })', context);
  const message = data => state.ws.dispatchEvent(new MessageEvent('message', { data: JSON.stringify(data) }));
  const reply = (result = {}, cmd = calls.at(-1)) => message({ id: cmd.id, result });
  const event = (method, params) => message({ method: 'Target.' + method, params });
  const attach = (targetId, sessionId, paused = false, type = 'page') =>
    event('attachedToTarget', { sessionId, waitingForDebugger: paused, targetInfo: { targetId, type } });
  const detach = sessionId => event('detachedFromTarget', { sessionId });
  const destroy = targetId => event('targetDestroyed', { targetId });
  const close = (type = 'close') => state.ws.dispatchEvent(new Event(type));
  const counts = () => [state.targets.size, state.sessions.size, state.pending.size, time.timers.size];
  assert.equal(calls.at(-1).method, 'SystemInfo.getProcessInfo');
  reply({ processInfo: [{ type: 'browser', id: payload.browserPid }] });
  await flush();
  assert.equal(calls.at(-1).method, 'Target.setAutoAttach');
  return { ...state, ...time, calls, reports, logs, exits, counts, reply, attach, detach, destroy, close };
}

async function ready(cfg) {
  const a = await boot(cfg);
  a.reply();
  a.attach('main', 'owner');
  await flush();
  while (a.pending.size) {
    assert.equal(a.pending.size, 1);
    assert.ok(a.calls.length < 12, 'unexpected initialization loop');
    a.reply({ identifier: 'script' });
    await flush();
  }
  assert.equal(a.reports.at(-1).state, 'READY');
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  return a;
}

for (const type of ['close', 'error']) {
  test('disconnect cancels all commands, timers and records: ' + type, async () => {
    const started = type === 'close';
    const a = started ? await ready() : await boot();
    a.attach('new', 'a', true);
    a.attach('new', 'b', true);
    a.attach('child', 'frame', false, 'iframe');
    const target = a.targets.get('new');
    const rejected = assert.rejects(a.send('Target.getTargets'), /WebSocket/);
    assert.deepEqual(a.counts(), started ? [3, 4, 3, 5] : [2, 3, 4, 7]);
    const sent = a.calls.length;
    a.close(type);
    assert.deepEqual(a.counts(), [0, 0, 0, 0]);
    assert.equal(target.sessionIds.size + target.paused.size, 0);
    assert.equal(target.initTimer, undefined);
    a.reply();
    a.attach('late', 'stale');
    a.close();
    await rejected;
    await flush();
    assert.equal(a.calls.length, sent);
    assert.deepEqual(a.exits, [started ? 0 : 1]);
    assert.equal(a.reports.at(-1).state, started ? 'READY' : 'FAILED');
  });
}

test('secondary detach cancels just that resume and cannot hold READY open', async () => {
  const a = await boot();
  a.reply();
  a.attach('main', 'owner', true);
  a.attach('main', 'side', true);
  a.reply();
  await flush();
  assert.equal(a.calls.at(-1).method, register);
  a.reply({ identifier: 'script' });
  await flush();
  const resumes = a.calls.filter(c => c.method === resume);
  assert.deepEqual(resumes.map(c => c.sessionId), ['owner', 'side']);
  a.detach('side');
  assert.deepEqual(a.counts(), [1, 1, 1, 3]);
  assert.ok(a.pending.has(resumes[0].id));
  a.reply({}, resumes[0]);
  await flush();
  assert.equal(a.reports.at(-1).state, 'READY');
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  a.close();
});

test('destroying an iframe cancels a browser-level manual attach and ignores its late reply', async () => {
  const a = await boot({}, [{ id: 'child', type: 'iframe' }]);
  a.reply();
  a.attach('main', 'owner');
  await flush();
  const manual = a.calls.at(-1);
  assert.equal(manual.method, 'Target.attachToTarget');
  a.destroy('child');
  assert.equal(a.pending.has(manual.id), false);
  a.reply({ sessionId: 'late' }, manual);
  a.reply({}, a.calls.find(c => c.sessionId === 'owner'));
  await flush();
  a.reply({ identifier: 'script' });
  await flush();
  assert.equal(a.reports.at(-1).state, 'READY');
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  assert.ok(!a.calls.some(c => c.sessionId === 'late'));
  a.close();
});

test('manual reply after a secondary detach does not restore that session', async () => {
  const a = await boot({}, [{ id: 'main', type: 'page' }]);
  a.reply();
  await flush();
  const manual = a.calls.at(-1);
  assert.equal(manual.method, 'Target.attachToTarget');
  a.attach('main', 'owner');
  a.attach('main', 'secondary', true);
  a.detach('secondary');
  a.reply({ sessionId: 'secondary' }, manual);
  await flush();
  assert.deepEqual([...a.sessions.keys()], ['owner']);
  assert.deepEqual([...a.targets.get('main').sessionIds], ['owner']);
  a.reply();
  await flush();
  a.reply({ identifier: 'script' });
  await flush();
  assert.equal(a.reports.at(-1).state, 'READY');
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  a.close();
});

test('owner detach releases waiting siblings, destruction sends nothing to a dead target', async () => {
  const a = await ready();
  a.attach('extra', 'a', true);
  a.attach('extra', 'b', true);
  a.detach('a');
  assert.equal(a.calls.at(-1).method, resume);
  assert.equal(a.calls.at(-1).sessionId, 'b');
  assert.deepEqual(a.counts(), [1, 1, 1, 1]);
  a.detach('b');
  a.attach('extra', 'c', true);
  a.attach('extra', 'd', true);
  a.destroy('extra');
  a.attach('background', 'worker', true, 'worker');
  a.destroy('background');
  await flush();
  assert.deepEqual(a.calls.filter(c => c.method === resume).map(c => c.sessionId), ['b', 'worker']);
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  assert.ok(!a.logs.join('').includes('failed'));
  a.close();
});

test('repeated detach and destroy during initialization retain no timers, commands or sessions', async () => {
  const a = await ready();
  for (let i = 0; i < 1000; i++) {
    a.attach('extra', 's' + i);
    if (i % 2) a.detach('s' + i);
    else a.destroy('extra');
    a.reply();
    if (i % 50 === 0) await flush();
  }
  await flush();
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  assert.equal(a.calls.filter(c => c.method === register).length, 1);
  assert.equal(a.exits.length, 0);
  a.close();
});

test('mixed batches return to baseline after success, registration failure and duplicate attaches', async () => {
  const a = await ready();
  const ids = Array.from({ length: 40 }, (_, i) => 'batch-' + i);
  for (let round = 0; round < 10; round++) {
    const first = a.calls.length;
    ids.forEach((id, i) => {
      const type = i % 3 ? 'page' : 'iframe';
      a.attach(id, id, i % 2 === 0, type);
      a.attach(id, id, i % 2 === 0, type);
    });
    const overrides = a.calls.slice(first);
    assert.equal(overrides.length, ids.length);
    for (const cmd of overrides.reverse()) a.reply({}, cmd);
    await flush();
    const scripts = a.calls.slice(first).filter(c => c.method === register);
    assert.equal(scripts.length, ids.length);
    scripts.forEach((cmd, i) => a.reply(i % 5 ? { identifier: 'script' } : {}, cmd));
    await flush();
    const resumes = a.calls.slice(first).filter(c => c.method === resume);
    assert.equal(resumes.length, 20);
    for (const cmd of resumes) a.reply({}, cmd);
    await flush();
    assert.deepEqual(a.counts(), [41, 41, 0, 0]);
    assert.equal([...a.targets.values()].filter(t => t.phase === 'failed').length, 8);
    ids.forEach((id, i) => i % 2 ? a.detach(id) : a.destroy(id));
    assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  }
  assert.equal(a.reports.filter(r => r.state === 'READY').length, 1);
  assert.ok(!a.calls.some(c => c.method === 'Page.navigate' || c.method === 'Page.reload'));
  a.close();
});

test('pending limit rejects excess work, reserves resumes and recovers capacity immediately', async () => {
  const a = await ready();
  for (let i = 0; i < 240; i++) a.attach('p' + i, 's' + i);
  assert.deepEqual(a.counts(), [241, 241, 240, 480]);
  a.attach('excess', 'over', true);
  await flush();
  assert.deepEqual(a.calls.filter(c => c.sessionId === 'over').map(c => c.method), [resume]);
  a.reply();
  await flush();
  assert.match(a.logs.join(''), /target excess initialization failed: CDP pending limit/);
  a.destroy('excess');
  assert.deepEqual(a.counts(), [241, 241, 240, 480]);
  a.detach('s0');
  a.attach('replacement', 'next');
  assert.equal(a.calls.at(-1).sessionId, 'next');
  for (let i = 0; i < 16; i++) a.attach('w' + i, 'worker' + i, true, 'worker');
  assert.deepEqual(a.counts(), [241, 241, 256, 496]);
  // If even a debugger resume cannot be sent, closing the connection releases the browser.
  const sent = a.calls.length;
  a.attach('last', 'last', true, 'worker');
  await flush();
  assert.equal(a.calls.length, sent);
  assert.match(a.logs.join(''), /disconnected: CDP pending limit 256/);
  assert.deepEqual(a.counts(), [0, 0, 0, 0]);
  assert.deepEqual(a.exits, [0]);
});

test('pending limit during startup fails the handshake and clears all in-flight work', async () => {
  const a = await boot();
  for (let i = 0; i < 240; i++) a.attach('p' + i, 's' + i);
  await flush();
  assert.equal(a.reports.at(-1).state, 'FAILED');
  assert.match(a.reports.at(-1).reason, /CDP pending limit/);
  assert.deepEqual(a.counts(), [0, 0, 0, 0]);
});

test('command timeout and synchronous send failure both release their pending slot and timer', async () => {
  const a = await ready();
  const timeout = assert.rejects(a.send('Target.getTargets'), /timeout: Target.getTargets/);
  a.tick(100);
  await timeout;
  a.reply();
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  a.ws.send = () => { throw new Error('send failed'); };
  await assert.rejects(a.send('Target.getTargets'), /send failed/);
  assert.deepEqual(a.counts(), [1, 1, 0, 0]);
  a.close();
});

for (const started of [false, true]) {
  test('total initialization deadline cancels slow progress ' + (started ? 'after READY' : 'at startup'), async () => {
    const cfg = { timezone: 'UTC', locale: 'en-US', hardware: { cores: 4 } };
    const a = started ? await ready(cfg) : await boot(cfg);
    if (!started) a.reply();
    a.attach('slow', 'paused', true);
    for (let i = 0; i < 3; i++) {
      a.tick(80); // Every response arrives before the 100 ms command timeout.
      a.reply();
      await flush();
    }
    const late = a.calls.at(-1);
    assert.equal(late.method, 'Emulation.setHardwareConcurrencyOverride');
    a.tick(60);
    await flush();
    assert.ok(!a.pending.has(late.id));
    a.reply({}, late);
    await flush();
    assert.match(a.logs.join(''), /target slow initialization failed: initialization timeout/);
    const commands = a.calls.filter(c => c.sessionId === 'paused').map(c => c.method);
    assert.ok(!commands.includes(register));
    if (!started) {
      assert.equal(a.reports.at(-1).state, 'FAILED');
      assert.deepEqual(a.counts(), [0, 0, 0, 0]);
      return;
    }
    assert.equal(a.reports.at(-1).state, 'READY');
    assert.equal(commands.at(-1), resume);
    a.reply();
    await flush();
    assert.deepEqual(a.counts(), [2, 2, 0, 0]);
    a.detach('paused');
    assert.deepEqual(a.counts(), [1, 1, 0, 0]);
    a.close();
  });
}

// Evaluate the actual scripts sent over the mock socket in an isolated document.
async function page() {
  const a = await ready({
    geolocation: { latitude: 1, longitude: 2 }, badge: { enabled: true, label: 'Test' },
  });
  const [init, badge] = a.calls.filter(c => c.method === register).map(c => c.params.source);
  a.close();
  const time = clock();
  const window = new EventTarget();
  const document = new EventTarget();
  const geolocation = {};
  const context = vm.createContext({ ...time, window, document, navigator: { geolocation } });
  const run = script => vm.runInContext(script, context);
  const show = (type, persisted = false) => window.dispatchEvent(Object.assign(new Event(type), { persisted }));
  return { ...time, document, geolocation, show, init: () => run(init), badge: () => run(badge) };
}

test('clearWatch cancels the initial delay, repeats and watches from a previous attachment', async () => {
  const p = await page();
  p.init();
  const geo = p.geolocation;
  let calls = 0;
  const id = geo.watchPosition(() => calls++);
  const stale = [...p.timers.values()][0].fn;
  p.init();
  geo.clearWatch(id);
  stale();
  assert.equal(calls, 0);
  assert.equal(p.timers.size, 0);
  const recurring = geo.watchPosition(() => calls++);
  p.tick(300);
  assert.equal(calls, 1);
  assert.equal(p.timers.size, 1);
  p.tick(5000);
  assert.equal(calls, 2);
  geo.clearWatch(recurring);
  const once = geo.watchPosition(() => { calls++; geo.clearWatch(once); });
  p.tick(10000);
  assert.equal(calls, 3);
  assert.equal(p.timers.size, 0);
});

test('position callbacks receive only the position and cannot access internal timer state via this', async () => {
  const p = await page();
  p.init();
  const receivers = [];
  function success(position) { receivers.push(this); }
  p.geolocation.getCurrentPosition(success);
  const watch = p.geolocation.watchPosition(success);
  p.tick(300);
  p.geolocation.clearWatch(watch);
  assert.deepEqual(receivers, [undefined, undefined]);
  assert.equal(p.timers.size, 0);
});

test('pagehide cancels one-shots and watches, pageshow restores only live cached watches once', async () => {
  const p = await page();
  p.init();
  const geo = p.geolocation;
  const calls = [];
  geo.getCurrentPosition(() => calls.push('one'));
  const cleared = geo.watchPosition(() => calls.push('clear'));
  geo.watchPosition(() => calls.push('live'));
  const stale = [...p.timers.values()].map(t => t.fn);
  p.show('pagehide', true);
  assert.equal(p.timers.size, 0);
  assert.equal(geo.watchPosition(() => calls.push('inactive')), 0);
  geo.clearWatch(cleared);
  p.show('pageshow', true);
  p.show('pageshow', true);
  for (const callback of stale) callback();
  assert.deepEqual(calls, []);
  assert.equal(p.timers.size, 1);
  p.tick(5000);
  assert.deepEqual(calls, ['live']);
  geo.getCurrentPosition(() => calls.push('late'));
  p.show('pagehide');
  assert.equal(p.timers.size, 0);
  p.tick(10000);
  assert.deepEqual(calls, ['live']);
});

for (const [scenario, badge] of [
  ['omitted', undefined],
  ['null launcher payload', null],
  ['missing enabled', { label: 'Private profile' }],
  ['explicitly disabled', { enabled: false, label: 'Private profile' }],
  ['non-boolean flag', { enabled: 'false', label: 'Private profile' }],
]) {
  test('no badge script or page work when ' + scenario, async () => {
    const a = await ready({ badge });
    a.attach('child', 'frame', true, 'iframe');
    a.reply();
    await flush();
    assert.equal(a.calls.at(-1).method, register);
    a.reply({ identifier: 'init' });
    await flush();
    assert.equal(a.calls.at(-1).method, resume);
    a.reply();
    await flush();
    const scripts = a.calls.filter(c => c.method === register);
    assert.deepEqual(scripts.map(c => c.sessionId), ['owner', 'frame']);
    a.close();

    // Exercise both the current document and the paused iframe, without geolocation.
    for (const { params: { source } } of scripts) {
      assert.doesNotMatch(source, /Private profile|__fpBadgeInstalled|__fp_badge_host/);
      const effects = [];
      const window = { addEventListener: type => effects.push(type) };
      const document = new Proxy({}, { get: (_, key) => effects.push(key) });
      const timer = () => effects.push('timer');
      vm.runInNewContext(source, { window, document, setTimeout: timer, setInterval: timer });
      assert.deepEqual(effects, []);
      assert.ok(!('__fpBadgeInstalled' in window));
    }
  });
}

test('disabling the badge keeps the geolocation script unchanged', async () => {
  const geolocation = { latitude: 1, longitude: 2 };
  const sources = async enabled => {
    const a = await ready({ geolocation, badge: { enabled, label: 'Private profile' } });
    a.close();
    return a.calls.filter(c => c.method === register).map(c => c.params.source);
  };
  const [init, badge] = await sources(true);
  assert.match(badge, /Private profile/);
  assert.doesNotMatch(init, /Private profile/);
  assert.deepEqual(await sources(false), [init]);
});

for (const outcome of ['DOMContentLoaded', 'pagehide', 'no root', 'fallback']) {
  test('badge schedules at most one fallback and stops on ' + outcome, async () => {
    const p = await page();
    let mounts = 0;
    Object.assign(p.document, {
      readyState: 'loading',
      body: outcome === 'no root' ? null : { appendChild() { mounts++; } },
      getElementById: () => null,
      createElement: () => ({ setAttribute() {} }),
    });
    p.badge();
    p.badge();
    assert.equal(p.timers.size, 1);
    if (outcome === 'DOMContentLoaded') p.document.dispatchEvent(new Event('DOMContentLoaded'));
    else if (outcome === 'pagehide') p.show('pagehide');
    else p.tick(800);
    assert.equal(p.timers.size, 0);
    p.document.dispatchEvent(new Event('DOMContentLoaded'));
    p.tick(5000);
    assert.equal(mounts, ['pagehide', 'no root'].includes(outcome) ? 0 : 1);
  });
}
