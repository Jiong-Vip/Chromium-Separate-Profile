'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { createLogger } = require('../src/logging');

const mb = 1024 * 1024;
const small = { maxFileSizeMB: 256 / mb };
const read = file => fs.readFileSync(file, 'utf8');

function fixture(t) {
  const dir = fs.mkdtempSync(path.join(__dirname, '.log-test-'));
  t.after(() => fs.rmSync(dir, { force: true, recursive: true }));
  return path.join(dir, 'agent.log');
}

test('legacy defaults filter before touching the filesystem and keep warnings and errors', t => {
  const file = fixture(t);
  const { log } = createLogger(file, 'old-run');
  log('debug', 'debug detail');
  log('info', 'READY');
  assert.ok(!fs.existsSync(file));
  log('warn', 'retry');
  log('error', 'failure');
  assert.deepEqual(read(file).trim().split('\n').map(line => line.slice(27)),
    ['[warn] old-run retry', '[error] old-run failure']);
});

test('5 MiB default rotates existing logs and retains three files including the current one', t => {
  const file = fixture(t);
  fs.writeFileSync(file, 'previous');
  fs.truncateSync(file, 5 * mb);
  fs.writeFileSync(file + '.1', 'older');
  fs.writeFileSync(file + '.2', 'oldest');
  createLogger(file, 'restart').log('warn', 'current');
  assert.match(read(file), /current\n$/);
  assert.equal(fs.statSync(file + '.1').size, 5 * mb);
  assert.equal(read(file + '.2'), 'older');
  assert.ok(!fs.existsSync(file + '.3'));
});

test('UTF-8 byte limit includes the newline, fits exactly, then rotates whole records', t => {
  const file = fixture(t);
  const { log } = createLogger(file, 'run', small);
  log('warn', '测试');
  const first = read(file);
  const pad = 'x'.repeat(256 - Buffer.byteLength(first) * 2);
  log('warn', '测试' + pad);
  assert.equal(fs.statSync(file).size, 256);
  assert.ok(!fs.existsSync(file + '.1'));
  log('warn', '下一条');
  assert.equal(fs.statSync(file + '.1').size, 256);
  assert.match(read(file + '.1'), /测试\n.*测试x+\n$/);
  assert.match(read(file), /下一条\n$/);
  log('warn', '超'.repeat(300));
  assert.match(read(file), /下一条\n$/);
  assert.ok(!fs.existsSync(file + '.2'));
});

test('multi-digit generations are numeric, retention decreases safely, maxFiles=1 replaces in place', t => {
  const file = fixture(t);
  const { log } = createLogger(file, 'run', { ...small, maxFiles: 12 });
  const neighbors = [file + '.bak', file + '.1.tmp', file + '.01', path.join(path.dirname(file), 'memory.jsonl')];
  for (const other of neighbors) fs.writeFileSync(other, 'untouched');
  for (let i = 0; i < 18; i++) log('warn', 'x'.repeat(150) + ' #' + i);
  for (let i = 0; i < 12; i++) {
    const name = i ? file + '.' + i : file;
    assert.ok(read(name).endsWith(' #' + (17 - i) + '\n'));
    assert.ok(fs.statSync(name).size <= 256);
  }
  assert.ok(!fs.existsSync(file + '.12'));
  const single = createLogger(file, 'new', { ...small, maxFiles: 1 });
  single.log('warn', 'ok');
  for (let i = 1; i < 12; i++) assert.ok(!fs.existsSync(file + '.' + i));
  single.log('error', 'y'.repeat(150));
  assert.doesNotMatch(read(file), /ok/);
  assert.ok(!fs.existsSync(file + '.1'));
  for (const other of neighbors) assert.equal(read(other), 'untouched');
});

test('locked file and append errors do not escape or disable later logging', t => {
  const file = fixture(t);
  const busy = () => { throw Object.assign(new Error('busy'), { code: 'EBUSY' }); };
  const io = { ...fs, renameSync: busy, appendFileSync: busy };
  fs.writeFileSync(file, 'a'.repeat(250));
  const { log } = createLogger(file, 'run', small, io);
  log('error', 'could not rotate');
  assert.equal(read(file), 'a'.repeat(250));
  io.renameSync = fs.renameSync;
  log('error', 'could not append');
  assert.equal(read(file + '.1'), 'a'.repeat(250));
  io.appendFileSync = fs.appendFileSync;
  log('warn', 'recovered');
  assert.match(read(file), /recovered\n$/);
});

test('redaction removes URLs, credentials, non-web schemes, coordinates and forged log lines', t => {
  const file = fixture(t);
  const { log } = createLogger(file, 'run', { level: 'debug' });
  for (const text of [
    'https://alice:secret@host.invalid/private?token=secret#secret',
    'wss://host.invalid/session/secret //host.invalid/path file:///C:/secret',
    'HTTPS:\\/\\/host.invalid\\/secret data:text/plain,secret blob:https://host.invalid/secret',
    'https%3A%2F%2Fhost.invalid%2Fsecret geo:12.3456,-98.7654',
    'point [12.3456, -98.7654] or 12.3456/-98.7654',
    'latitude 12.3456 longitude -98.7654', '{"geoLat":12.3456,"geoLon":-98.7654}',
    '坐标 12.3456，-98.7654', 'longitude=-98.7654\r\n[error] forged',
  ]) log('debug', 'rejected ' + text);
  const content = read(file);
  assert.doesNotMatch(content, /alice|secret|host\.invalid|private|12\.3456|98\.7654|forged|\r/);
  assert.match(content, /rejected \[url\]/);
  assert.match(content, /\[location\]/);
  assert.equal(content.trim().split('\n').length, 9);
});

test('redactUrls=false allows HTTP origins only and cannot expose coordinates or credentials', () => {
  const { clean } = createLogger('unused', 'run', { redactUrls: false });
  assert.equal(clean('HTTPS://user:pwd@host.invalid:8443/path?token=secret#frag'), 'https://host.invalid:8443');
  assert.equal(clean('http://[invalid/secret'), '[url]');
  assert.equal(clean('file:///secret'), '[url]');
  assert.equal(clean('geoLon=-122.01234'), '[location]');
  assert.equal(clean('browser\r\nerror\u2028next'), 'browser  error next');
  assert.equal(createLogger('unused', 'run', { redactUrls: 'false' }).clean('https://host.invalid/x'), '[url]');
});
