'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const {
  compare,
  compareArray,
  compareRange,
  summarize,
  formatVersionRecord,
  parseBrowserVersion,
} = require('./browser-matrix-logic.cjs');

const args = process.argv.slice(2);
function option(name, fallback = '') {
  const index = args.indexOf('--' + name);
  return index >= 0 && index + 1 < args.length ? args[index + 1] : fallback;
}

const mode = option('mode', 'initial');
const port = Number(option('port'));
const browserPid = Number(option('browser-pid'));
const payloadPath = path.resolve(option('payload'));
const pageUrl = option('page-url');
const countPath = option('count-path');
const expectedCount = Number(option('expected-count', '0'));
const reportPath = option('report-path');
const closeBrowser = option('close-browser', 'false') === 'true';
const sourceRoot = path.resolve(__dirname, '..');
const agentPath = path.join(sourceRoot, 'src', 'cdp-agent.js');
const payload = JSON.parse(fs.readFileSync(payloadPath, 'utf8').replace(/^\uFEFF/, ''));

if (!Number.isInteger(port) || port < 1 || port > 65535 ||
    !Number.isInteger(browserPid) || browserPid <= 0 || !pageUrl) {
  console.error('browser matrix client: invalid port, browser PID, or page URL');
  process.exit(2);
}

function readJson(file, fallback) {
  try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch (_) { return fallback; }
}

async function httpJson(pathname) {
  const response = await fetch(`http://127.0.0.1:${port}${pathname}`, { signal: AbortSignal.timeout(5000) });
  if (!response.ok) throw new Error(`CDP HTTP ${response.status} ${pathname}`);
  return response.json();
}

class BrowserConnection {
  constructor(endpoint) {
    this.endpoint = endpoint;
    this.socket = null;
    this.sequence = 0;
    this.pending = new Map();
  }

  async open() {
    this.socket = new WebSocket(this.endpoint);
    this.socket.addEventListener('message', event => {
      let message;
      try { message = JSON.parse(event.data); } catch (_) { return; }
      const item = this.pending.get(message.id);
      if (!item) return;
      this.pending.delete(message.id);
      if (message.error) item.reject(new Error(message.error.message || 'CDP error'));
      else item.resolve(message.result || {});
    });
    this.socket.addEventListener('error', event => {
      const error = new Error('CDP WebSocket error');
      for (const item of this.pending.values()) item.reject(error);
      this.pending.clear();
    });
    await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error('CDP WebSocket open timeout')), 5000);
      this.socket.addEventListener('open', () => { clearTimeout(timer); resolve(); }, { once: true });
    });
  }

  send(method, params = {}, sessionId) {
    const id = ++this.sequence;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP command timeout: ${method}`));
      }, 8000);
      this.pending.set(id, {
        resolve: value => { clearTimeout(timer); resolve(value); },
        reject: error => { clearTimeout(timer); reject(error); },
      });
      try { this.socket.send(JSON.stringify({ id, method, params, sessionId })); }
      catch (error) { this.pending.delete(id); reject(error); }
    });
  }

  async close() {
    if (!this.socket) return;
    try { this.socket.close(); } catch (_) {}
    this.socket = null;
  }
}

async function waitFor(predicate, timeout, label) {
  const until = Date.now() + timeout;
  let last;
  while (Date.now() < until) {
    try {
      last = await predicate();
      if (last) return last;
    } catch (error) { last = error; }
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  throw new Error(`${label} timeout${last instanceof Error ? `: ${last.message}` : ''}`);
}

async function startAgent() {
  try { fs.rmSync(payloadPath + '.status', { force: true }); } catch (_) {}
  const child = spawn(process.execPath, [agentPath, payloadPath], {
    cwd: sourceRoot,
    windowsHide: true,
    stdio: 'ignore',
  });
  try {
    const status = await waitFor(() => {
      const value = readJson(payloadPath + '.status', null);
      if (!value) return null;
      if (value.state === 'FAILED') throw new Error(`CDP agent failed: ${value.reason || 'unknown reason'}`);
      return value.state === 'READY' ? value : null;
    }, Math.max(5000, Number(payload.commandTimeoutMs || 6000) * 5), 'CDP agent READY');
    return { child, status };
  } catch (error) {
    if (child.exitCode === null && !child.killed) child.kill();
    if (child.exitCode === null) await new Promise(resolve => child.once('exit', resolve));
    throw error;
  }
}

async function connectBrowser() {
  const version = await httpJson('/json/version');
  if (typeof version.webSocketDebuggerUrl !== 'string') throw new Error('missing browser WebSocket endpoint');
  const connection = new BrowserConnection(version.webSocketDebuggerUrl);
  await connection.open();
  return { connection, version };
}

async function pageTarget(urlPart = pageUrl) {
  const targets = await httpJson('/json/list');
  return targets.find(item => item.type === 'page' && (!urlPart || item.url.includes(urlPart))) || null;
}

async function attachPage(connection, target) {
  const attached = await connection.send('Target.attachToTarget', { targetId: target.id, flatten: true });
  if (!attached.sessionId) throw new Error(`cannot attach page ${target.id}`);
  return attached.sessionId;
}

async function evaluate(connection, sessionId, expression) {
  const result = await connection.send('Runtime.evaluate', {
    expression,
    awaitPromise: true,
    returnByValue: true,
    userGesture: true,
  }, sessionId);
  if (result.exceptionDetails) throw new Error(result.exceptionDetails.text || 'page evaluation failed');
  return result.result?.value;
}

async function inspectPage(connection, sessionId, includeGeo) {
  const geo = includeGeo ? `await new Promise(resolve => {
    if (!navigator.geolocation) return resolve(null);
    const timer = setTimeout(() => resolve(null), 2500);
    navigator.geolocation.getCurrentPosition(position => {
      clearTimeout(timer);
      resolve({ latitude: position.coords.latitude, longitude: position.coords.longitude,
        accuracy: position.coords.accuracy });
    }, () => { clearTimeout(timer); resolve(null); }, { timeout: 2000 });
  })` : 'null';
  return evaluate(connection, sessionId, `(async () => ({
    ua: navigator.userAgent,
    language: navigator.language,
    languages: Array.from(navigator.languages || []),
    timezone: Intl.DateTimeFormat().resolvedOptions().timeZone,
    geo: ${geo},
    badgeHostCount: document.querySelectorAll('#__fp_badge_host').length,
    badgeText: document.getElementById('__fp_badge_host')?.textContent || '',
    allowedExtension: document.documentElement?.getAttribute('data-matrix-allowed') === '1',
    blockedExtension: document.documentElement?.getAttribute('data-matrix-blocked') === '1',
  }))()`);
}

function expectedLanguages() {
  return String(payload.acceptLanguage || '').split(',')
    .map(item => item.trim().split(';', 1)[0]).filter(Boolean);
}

function addResult(results, key, result) {
  results.push({ key, ...result });
  console.log(`[${result.ok ? 'PASS' : 'FAIL'}] ${result.detail}`);
}

function checkProfile(results, observed, expectedTimezone, includeGeo, badge, extension) {
  addResult(results, 'ua', compare(observed.ua, payload.userAgent, 'UA/profile 一致'));
  addResult(results, 'language', compare(observed.language, payload.locale, 'navigator.language'));
  addResult(results, 'languages', compareArray(observed.languages, expectedLanguages(), 'navigator.languages'));
  addResult(results, 'timezone', compare(observed.timezone, expectedTimezone, '时区'));
  if (includeGeo) {
    const expectedLat = Number(payload.geolocation.latitude);
    const expectedLon = Number(payload.geolocation.longitude);
    addResult(results, 'geo-latitude', compareRange(observed.geo?.latitude, expectedLat, '地理纬度', 0.002));
    addResult(results, 'geo-longitude', compareRange(observed.geo?.longitude, expectedLon, '地理经度', 0.002));
    addResult(results, 'geo-accuracy', compare(observed.geo?.accuracy, Number(payload.geolocation.accuracy), '地理精度'));
  }
  const badgeCountExpected = badge ? 1 : 0;
  addResult(results, 'badge', compare(observed.badgeHostCount, badgeCountExpected,
    badge ? '环境徽章显式开启' : '环境徽章默认关闭'));
  if (badge) addResult(results, 'badge-label', compare(observed.badgeText.includes(String(payload.badge.label)), true, '环境徽章项目名'));
  if (extension) {
    addResult(results, 'extension-allow', compare(observed.allowedExtension, true, '扩展 allowlist 命中'));
    addResult(results, 'extension-deny', compare(observed.blockedExtension, false, '扩展 allowlist 排除'));
  }
}

async function testNewTab(connection, results, badge, extension) {
  const target = await connection.send('Target.createTarget', { url: `${pageUrl}?matrix-new-tab=1` });
  const tab = await waitFor(() => pageTarget('matrix-new-tab=1'), 10000, 'new tab');
  const sessionId = await attachPage(connection, tab);
  try {
    const observed = await waitFor(async () => {
        const value = await inspectPage(connection, sessionId, false);
      return value?.ua && value.badgeHostCount === (badge ? 1 : 0) &&
        (!extension || value.allowedExtension) ? value : null;
    }, 10000, 'new tab initialization');
    addResult(results, 'new-tab-ua', compare(observed.ua, payload.userAgent, '新标签页 UA 已初始化'));
    addResult(results, 'new-tab-language', compare(observed.language, payload.locale, '新标签页语言已初始化'));
    addResult(results, 'new-tab-init-once', compare(observed.badgeHostCount, badge ? 1 : 0,
      '新标签页只初始化一次（单一徽章挂载）'));
    if (extension) {
      addResult(results, 'new-tab-extension-allow', compare(observed.allowedExtension, true,
        '新标签页扩展 allowlist 命中'));
      addResult(results, 'new-tab-extension-deny', compare(observed.blockedExtension, false,
        '新标签页扩展 allowlist 排除'));
    }
    await connection.send('Target.closeTarget', { targetId: target.targetId || tab.id });
  } finally {
    try { await connection.send('Target.detachFromTarget', { sessionId }); } catch (_) {}
  }
}

async function run() {
  const results = [];
  const agent = await startAgent();
  let browser;
  try {
    browser = await connectBrowser();
    const parsedVersion = parseBrowserVersion(browser.version.Browser);
    const target = await waitFor(() => pageTarget(), 10000, 'matrix page');
    const sessionId = await attachPage(browser.connection, target);
    try {
      const systemTimezone = Intl.DateTimeFormat().resolvedOptions().timeZone;
      if (mode === 'restore') {
        const count = Number(readJson(countPath, { matrixRequests: 0 }).matrixRequests || 0);
        addResult(results, 'restore-refresh', compare(count, expectedCount, '恢复标签页请求次数（无重复刷新）'));
        const observed = await inspectPage(browser.connection, sessionId, false);
        addResult(results, 'restore-ua', compare(observed.ua, payload.userAgent, '恢复标签页 UA 已保持'));
      } else {
        const expectedTimezone = payload.timezone || systemTimezone;
        const includeGeo = Boolean(payload.geolocation);
        const badge = payload.badge?.enabled === true;
        const extension = mode === 'initial';
        const observed = await waitFor(async () => {
          const value = await inspectPage(browser.connection, sessionId, includeGeo);
          return value?.ua && value.badgeHostCount === (badge ? 1 : 0) &&
            (!extension || value.allowedExtension) ? value : null;
        }, 5000, '页面环境注入');
        checkProfile(results, observed, expectedTimezone, includeGeo, badge, extension);
        await testNewTab(browser.connection, results, badge, extension);
        if (countPath && mode === 'initial') {
          const count = Number(readJson(countPath, { matrixRequests: 0 }).matrixRequests || 0);
          addResult(results, 'server', compare(count >= 1, true, '测试页面已由真实 Chromium 访问'));
        }
      }
      const summary = summarize(results);
      const record = formatVersionRecord({
        fullVersion: parsedVersion.full,
        majorVersion: parsedVersion.major,
        date: new Date().toISOString(),
        results,
      });
      console.log(record);
      console.log(`矩阵汇总：通过 ${summary.passed}，失败 ${summary.failed}，总计 ${summary.total}`);
      if (reportPath) fs.writeFileSync(reportPath, JSON.stringify({ mode, summary, results, record }, null, 2));
      if (!summary.ok) process.exitCode = 1;
    } finally {
      try { await browser.connection.send('Target.detachFromTarget', { sessionId }); } catch (_) {}
    }
  } finally {
    if (closeBrowser && browser) {
      try { await browser.connection.send('Browser.close'); } catch (_) {}
    }
    if (browser) await browser.connection.close();
    if (agent.child && agent.child.exitCode === null && !agent.child.killed) {
      agent.child.kill();
      await new Promise(resolve => agent.child.once('exit', resolve));
    }
  }
}

run().catch(error => {
  console.error(`[FAIL] 浏览器矩阵客户端：${error.message}`);
  process.exitCode = 1;
});
