'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const {
  compare,
  compareArray,
  compareRange,
  compareOptional,
  summarize,
  formatVersionRecord,
  parseBrowserVersion,
} = require('./browser-matrix-logic.cjs');

test('matrix comparisons preserve measured values and strict labels', () => {
  const pass = compare('en-US', 'en-US', 'navigator.language');
  const fail = compare('en', 'en-US', 'navigator.language');
  assert.deepEqual(pass, {
    label: 'navigator.language', ok: true, actual: 'en-US', expected: 'en-US',
    detail: 'navigator.language: actual="en-US" expected="en-US"',
  });
  assert.equal(fail.ok, false);
  assert.equal(fail.actual, 'en');
  assert.equal(fail.expected, 'en-US');
});

test('array comparison is ordered and does not mutate measurements', () => {
  const actual = ['en-US', 'en'];
  const expected = ['en-US', 'en'];
  assert.equal(compareArray(actual, expected, 'navigator.languages').ok, true);
  assert.equal(compareArray(['en', 'en-US'], expected, 'navigator.languages').ok, false);
  assert.deepEqual(actual, ['en-US', 'en']);
});

test('numeric comparison accepts only finite values within tolerance', () => {
  assert.equal(compareRange(40.0001, 40, 'latitude', 0.001).ok, true);
  assert.equal(compareRange(40.01, 40, 'latitude', 0.001).ok, false);
  assert.equal(compareRange(Number.NaN, 40, 'latitude', 0.001).ok, false);
});

test('optional comparison treats null and undefined as an absent expectation', () => {
  assert.equal(compareOptional(undefined, null, 'geolocation').ok, true);
  assert.equal(compareOptional({ latitude: 1 }, null, 'geolocation').ok, false);
  assert.equal(compareOptional('America/New_York', 'America/New_York', 'timezone').ok, true);
});

test('summary counts every result exactly once', () => {
  assert.deepEqual(summarize([{ ok: true }, { ok: false }, { ok: true }]), {
    passed: 2, failed: 1, total: 3, ok: false,
  });
});

test('browser version parser extracts complete and major versions', () => {
  assert.deepEqual(parseBrowserVersion('Chrome/158.0.8123.12 Windows'), {
    full: '158.0.8123.12', major: '158',
  });
  assert.deepEqual(parseBrowserVersion('Chromium/120.1.2.3'), {
    full: '120.1.2.3', major: '120',
  });
  assert.deepEqual(parseBrowserVersion('unknown'), { full: 'unknown', major: 'unknown' });
});

test('version record is one pasteable line with stable result order', () => {
  const line = formatVersionRecord({
    fullVersion: '158.0.8123.12', majorVersion: '158', date: '2026-12-29T08:00:00Z',
    results: [{ key: 'ua', ok: true }, { key: 'timezone', ok: false }],
  });
  assert.equal(line, 'BROWSER_MATRIX version=158/158.0.8123.12 date=2026-12-29 results=ua=PASS,timezone=FAIL');
  assert.equal(line.includes('\n'), false);
});
