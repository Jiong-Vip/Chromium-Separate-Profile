'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { projects, bindings, reports } = require('./isolation-cases.json');

// Independent Windows path model. isolation-windows.ps1 feeds the same
// bindings to Resolve-ProfileInstance on real temporary directories.
const win = path.win32;
const root = 'D:\\临时 分身\\data';
function belongsTo(project, name, dir) {
  const expected = win.join(root, project, 'profile');
  return name.toLowerCase() === project.toLowerCase() && win.isAbsolute(dir) &&
    win.normalize(dir).replace(/\\+$/, '').toLowerCase() === expected.toLowerCase();
}

for (const { name = projects[0], dir, relative, valid } of bindings) {
  test('profile binding ' + (valid ? 'accepts ' : 'rejects ') + name + ' / ' +
      (relative ? 'relative ' : '') + dir, () => {
    const actual = relative ? dir : root + '\\' + dir;
    assert.equal(belongsTo(projects[0], name, actual), valid);
  });
}

function runtimeFor(id, peerIds) {
  id = id.trim().toLowerCase();
  if (!/^[a-f0-9]{32}$/.test(id)) throw new Error('invalid id');
  if (peerIds.some(peer => peer.trim().toLowerCase() === id)) throw new Error('duplicate id');
  return win.join(root, '_runtime', id);
}

const first = 'a'.repeat(32);
const second = 'a'.repeat(31) + 'b';
test('distinct profile IDs cannot share a runtime or an instance record', () => {
  const a = runtimeFor(first, [second]);
  const b = runtimeFor(second, [first]);
  assert.notEqual(a, b);
  assert.equal(runtimeFor(first + '\r\n', [second]), a);
  assert.notEqual(win.join(a, 'instance.json'), win.join(b, 'instance.json'));
});

test('retargeting a copy still requires an independent profile ID', () => {
  const copy = projects[1];
  assert.equal(belongsTo(copy, copy, win.join(root, projects[0], 'profile')), false);
  assert.equal(belongsTo(copy, copy, win.join(root, copy, 'profile')), true);
  assert.throws(() => runtimeFor(first, [first.toUpperCase()]), /duplicate id/);
  for (const bad of ['', first.slice(1), first + '0', first.slice(1) + 'z', '..\\other']) {
    assert.throws(() => runtimeFor(bad, [first]), /invalid id/);
  }
});

// The Windows suite exercises the actual runner with temporary scripts.
// Here the same scenarios check selection and totals without parsing logs.
const suites = ['p0', 'p1-resources', 'config-validation', 'isolation', 'lifecycle', 'browser'];
test('Windows runner exposes each suite exactly once and in execution order', () => {
  const runner = fs.readFileSync(path.join(__dirname, 'run-all-windows.ps1'), 'utf8');
  const values = list => [...list.matchAll(/'([^']+)'/g)].map(match => match[1]);
  assert.deepEqual(values(runner.match(/ValidateSet\(([^)]+)\)/)[1]), suites);
  assert.deepEqual(values(runner.match(/foreach \(\$suite in ([^)]+)\)/)[1]), suites);
  for (const suite of suites) {
    const file = suite === 'browser' ? 'browser-matrix-windows.ps1' : suite + '-windows.ps1';
    assert.ok(fs.statSync(path.join(__dirname, file)).isFile());
  }
});

for (const [index, scenario] of reports.entries()) {
  test('Windows suite selection and failure list, scenario ' + (index + 1), () => {
    const { only, issues = {}, passed, failed, skipped } = scenario;
    const selected = suites.filter(name => !only || name === only);
    const failures = selected.filter(name => Object.hasOwn(issues, name));
    assert.deepEqual(failures, failed);
    assert.equal(selected.length - failures.length, passed);
    assert.equal(suites.length - selected.length, skipped);
    assert.equal(passed + failed.length + skipped, suites.length);
  });
}
