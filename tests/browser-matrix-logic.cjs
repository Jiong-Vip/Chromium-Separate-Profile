'use strict';

// Browser-matrix assertions are deliberately dependency-free so Linux CI can
// exercise the comparison and reporting contract without starting Chromium.

function display(value) {
  if (typeof value === 'string') return JSON.stringify(value);
  if (value === undefined) return '<undefined>';
  try { return JSON.stringify(value); } catch (_) { return String(value); }
}

function compare(actual, expected, label, options = {}) {
  const equal = options.equals || ((left, right) => Object.is(left, right));
  const ok = equal(actual, expected);
  return {
    label,
    ok,
    actual,
    expected,
    detail: `${label}: actual=${display(actual)} expected=${display(expected)}`,
  };
}

function compareArray(actual, expected, label) {
  return compare(actual, expected, label, {
    equals: (left, right) => Array.isArray(left) && Array.isArray(right) &&
      left.length === right.length && left.every((item, index) => Object.is(item, right[index])),
  });
}

function compareRange(actual, expected, label, tolerance = 0) {
  const number = typeof actual === 'number' && Number.isFinite(actual);
  const target = typeof expected === 'number' && Number.isFinite(expected);
  const ok = number && target && Math.abs(actual - expected) <= tolerance;
  return {
    label,
    ok,
    actual,
    expected,
    detail: `${label}: actual=${display(actual)} expected=${display(expected)} tolerance=${tolerance}`,
  };
}

function compareOptional(actual, expected, label) {
  const expectedAbsent = expected === null || expected === undefined;
  const ok = expectedAbsent ? actual === null || actual === undefined : Object.is(actual, expected);
  return {
    label,
    ok,
    actual,
    expected,
    detail: `${label}: actual=${display(actual)} expected=${display(expected)}`,
  };
}

function summarize(results) {
  const passed = results.filter(item => item.ok).length;
  const failed = results.length - passed;
  return { passed, failed, total: results.length, ok: failed === 0 };
}

function formatVersionRecord({ fullVersion, majorVersion, date, results }) {
  const full = String(fullVersion || 'unknown');
  const major = String(majorVersion || full.split('.')[0] || 'unknown');
  const day = String(date || '').slice(0, 10) || new Date().toISOString().slice(0, 10);
  const summary = Array.isArray(results)
    ? results.map(item => `${item.key || item.label}=${item.ok ? 'PASS' : 'FAIL'}`).join(',')
    : String(results || 'none');
  return `BROWSER_MATRIX version=${major}/${full} date=${day} results=${summary}`;
}

function parseBrowserVersion(browser) {
  const text = String(browser || '');
  const match = text.match(/(?:Chrome|Chromium)\/(\d+\.\d+\.\d+\.\d+)/i);
  if (!match) return { full: 'unknown', major: 'unknown' };
  return { full: match[1], major: match[1].split('.')[0] };
}

module.exports = {
  compare,
  compareArray,
  compareRange,
  compareOptional,
  summarize,
  formatVersionRecord,
  parseBrowserVersion,
};
