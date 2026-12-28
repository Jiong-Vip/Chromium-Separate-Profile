// =====================================================================
//  cdp-agent.js —— 指纹对齐代理
//
//  由 fingerprint.ps1 在 cdp.enabled = true 时以隐藏窗口启动一次，
//  生命周期跟随浏览器（浏览器退出后 agent 自行结束）。
//
//  对齐项：
//      User-Agent / Accept-Language / navigator.platform
//      Sec-CH-UA 与 high-entropy（platformVersion / architecture / model …）
//      Timezone / Locale
//      Screen（width/height/avail*/colorDepth）+ devicePixelRatio
//      WebGL vendor / renderer
//      hardwareConcurrency / deviceMemory
//
//  只在浏览器 PID 校验通过后挂载。启动目标初始化成功且有主页面后才回报 READY。
//  用法：node cdp-agent.js <payload.json>
// =====================================================================

'use strict';

const http = require('http');
const fs = require('fs');
const path = require('path');
const { createLogger } = require('./logging');

const payloadPath = process.argv[2];
if (!payloadPath) {
  console.error('usage: node cdp-agent.js <payload.json>');
  process.exit(2);
}

let cfg;
try {
  // 去掉可能的 BOM，PS 5.1 的 Set-Content -Encoding UTF8 会加
  const raw = fs.readFileSync(payloadPath, 'utf8').replace(/^﻿/, '');
  cfg = JSON.parse(raw);
} catch {
  // JSON 语法错误可能包含原始启动 URL 或定位片段。
  console.error('bad payload');
  process.exit(2);
}

const statusPath = payloadPath + '.status';
const { log, clean } = createLogger(path.join(path.dirname(payloadPath), 'agent.log'), cfg.runId, cfg.logging);
let state;
let startupTimer;
let ws;
let nextId = 0;
const connection = new AbortController();
const targets = new Map();
const sessions = new Map();
const pending = new Map();
// 给已暂停的目标留出放行余量，避免普通初始化命令占满所有名额。
const MAX_PENDING = 256;
const RESUME_SLOTS = 16;
const RESUME = 'Runtime.runIfWaitingForDebugger';

function report(next, reason = '') {
  // 运行标识、浏览器和代理 PID 三者必须与本次启动一致。
  const data = {
    runId: cfg.runId, browserPid: cfg.browserPid, agentPid: process.pid,
    state: next, reason: clean(reason), utc: new Date().toISOString(),
  };
  fs.writeFileSync(statusPath + '.tmp', JSON.stringify(data));
  fs.renameSync(statusPath + '.tmp', statusPath);
  state = next;
  log(next === 'FAILED' ? 'error' : 'info', next + (reason ? ' ' + reason : ''));
}

// 回包、发送失败、超时和主动取消都只结算一次，迟到的回包直接忽略。
function settle(id, error, result) {
  const item = pending.get(id);
  if (!item) return;
  pending.delete(id);
  clearTimeout(item.timer);
  if (error) item.reject(error);
  else item.resolve(result);
}

function cancelPending(matches, error) {
  for (const [id, item] of pending) {
    if (matches(item)) settle(id, error);
  }
}

function endInitialization(target) {
  clearTimeout(target.initTimer);
  target.initTimer = undefined;
}

function forgetTarget(target) {
  endInitialization(target);
  target.phase = 'detached';
  targets.delete(target.id);
  for (const id of target.sessionIds) sessions.delete(id);
  target.sessionIds.clear();
  target.paused.clear();
}

function stop(error) {
  if (connection.signal.aborted) return;
  connection.abort(error);
  clearTimeout(startupTimer);
  startupTimer = undefined;
  for (const target of targets.values()) forgetTarget(target);
  cancelPending(() => true, error);
  if (state !== 'READY') {
    try { report('FAILED', error.message); } catch (e) { log('error', 'status: ' + e.message); }
  } else {
    log(error.message === 'browser WebSocket closed' ? 'info' : 'warn', 'disconnected: ' + error.message);
  }
  // 结束当前连接会让 Chromium 放行仍在等待调试器的目标。
  process.exit(state === 'READY' ? 0 : 1);
}

function checkDeadline() {
  if (state !== 'READY' && Date.now() >= cfg.deadlineUtcMs) {
    throw new Error('CDP startup timeout');
  }
}

function getJson(path, limit) {
  return new Promise((resolve, reject) => {
    const req = http.get({
      host: '127.0.0.1', port: cfg.port, path, agent: false, signal: connection.signal,
    }, (res) => {
      let data = '';
      res.setEncoding('utf8');
      res.on('error', reject);
      res.on('data', (chunk) => {
        data += chunk;
        if (data.length > limit) req.destroy(new Error('invalid endpoint response: ' + path));
      });
      res.on('end', () => {
        try {
          if (res.statusCode !== 200) throw new Error('CDP HTTP ' + res.statusCode);
          resolve(JSON.parse(data));
        } catch (e) { reject(e); }
      });
    });
    req.on('error', reject);
    req.setTimeout(cfg.commandTimeoutMs, () => req.destroy(new Error('CDP HTTP timeout')));
  });
}

function send(method, params = {}, sessionId, targetId = params.targetId) {
  return new Promise((resolve, reject) => {
    connection.signal.throwIfAborted();
    checkDeadline();
    const limit = method === RESUME ? MAX_PENDING : MAX_PENDING - RESUME_SLOTS;
    if (pending.size >= limit) {
      const error = new Error('CDP pending limit ' + limit + ': ' + method);
      // 连放行命令也无法发送时，断开连接让浏览器解除暂停。
      if (method === RESUME) stop(error);
      throw error;
    }
    const id = ++nextId;
    const timer = setTimeout(() => settle(id, new Error('timeout: ' + method)), cfg.commandTimeoutMs);
    pending.set(id, { resolve, reject, timer, method, sessionId, targetId });
    try {
      ws.send(JSON.stringify({ id, method, params, sessionId }));
    } catch (e) {
      settle(id, e);
    }
  });
}

async function getEndpoint() {
  const { webSocketDebuggerUrl: url } = await getJson('/json/version', 65536);
  const prefix = `ws://127.0.0.1:${cfg.port}/devtools/browser/`;
  if (typeof url !== 'string' || !url.startsWith(prefix) ||
      !/^[a-z0-9-]+$/i.test(url.slice(prefix.length))) {
    throw new Error('CDP endpoint is not the expected local browser');
  }
  return url;
}

// ---------------------------------------------------------------------
//  Client Hints 元数据
//
//  注意 ungoogled-chromium / 纯 Chromium 的默认品牌是 "Chromium"，
//  而真实 Google Chrome 报的是 "Google Chrome"。
//  UA 写的是 Chrome/x.y.z，若 CH 报 Chromium，即为自相矛盾，
//  检测脚本一眼可见。所以这里默认按 UA 声称的身份输出品牌。
// ---------------------------------------------------------------------
function buildMetadata() {
  const major = String(cfg.majorVersion || String(cfg.fullVersion || '0').split('.')[0]);
  const full = String(cfg.fullVersion || `${major}.0.0.0`);
  const brand = cfg.brandName || 'Google Chrome';

  const shortList = [
    { brand: 'Not.A/Brand', version: '24' },
    { brand: 'Chromium', version: major },
  ];
  const fullList = [
    { brand: 'Not.A/Brand', version: '24.0.0.0' },
    { brand: 'Chromium', version: full },
  ];
  // 纯 Chromium 构建只有一个品牌；声称是 Chrome 时补上 Google Chrome
  if (brand && brand !== 'Chromium') {
    shortList.push({ brand, version: major });
    fullList.push({ brand, version: full });
  }

  return {
    brands: shortList,
    fullVersionList: fullList,
    fullVersion: full,
    platform: cfg.chPlatform || 'Windows',
    platformVersion: cfg.chPlatformVersion || '19.0.0',
    architecture: cfg.architecture || 'x86',
    model: cfg.mobile ? (cfg.model || '') : '',
    mobile: !!cfg.mobile,
    bitness: cfg.bitness || '64',
    wow64: false,
  };
}

// ---------------------------------------------------------------------
//  环境标记角标
//
//  角标内容对网页可见。只有显式开启时才生成脚本。
// ---------------------------------------------------------------------
function buildBadgeScript() {
  const b = cfg.badge;
  if (b?.enabled !== true) return '';

  const pos = b.position || 'top-left';
  const posCss = {
    'top-left': 'top:0;left:0;border-radius:0 0 6px 0;',
    'top-right': 'top:0;right:0;border-radius:0 0 0 6px;',
    'bottom-left': 'bottom:0;left:0;border-radius:0 6px 0 0;',
    'bottom-right': 'bottom:0;right:0;border-radius:6px 0 0 0;',
  }[pos] || 'top:0;left:0;border-radius:0 0 6px 0;';

  const label = b.label || '';
  const sub = b.showSystem && b.system ? b.system : '';
  const fs = Number(b.fontSize) || 13;
  const op = Number(b.opacity);
  const opacity = Number.isFinite(op) ? op : 0.85;

  return `(() => {
  if (window.__fpBadgeInstalled) return;

  const LABEL = ${JSON.stringify(label)};
  const SUB   = ${JSON.stringify(sub)};
  if (!LABEL) return;

  let fallback;
  let active = true;
  function cancelMount() {
    active = false;
    window.__fpBadgeInstalled = false;
    clearTimeout(fallback);
    document.removeEventListener('DOMContentLoaded', mount);
    window.removeEventListener('pagehide', cancelMount);
  }

  function mount() {
    if (!active) return;
    const parent = document.body || document.documentElement;
    if (!parent) {
      if (document.readyState !== 'loading') cancelMount();
      return;
    }
    cancelMount();
    if (document.getElementById('__fp_badge_host')) {
      window.__fpBadgeInstalled = true;
      return;
    }

    const box = document.createElement('div');
    box.id = '__fp_badge_host';
    box.setAttribute('style',
      'position:fixed;z-index:2147483647;pointer-events:none;' +
      ${JSON.stringify(posCss)} +
      'padding:5px 10px;background:rgba(17,24,39,${opacity});color:#fff;' +
      'font:600 ${fs}px/1.35 -apple-system,"Segoe UI",Roboto,sans-serif;' +
      'letter-spacing:.2px;box-shadow:0 2px 8px rgba(0,0,0,.35);' +
      'max-width:40vw;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;' +
      'user-select:none;');
    box.textContent = LABEL;
    if (SUB) {
      const s = document.createElement('span');
      s.setAttribute('style', 'opacity:.6;font-weight:400;margin-left:8px;font-size:' + (${fs} - 2) + 'px;');
      s.textContent = SUB;
      box.appendChild(s);
    }
    parent.appendChild(box);
    window.__fpBadgeInstalled = true;
  }

  // 重挂时复用本次挂载。只兜底一次，不在缺少根节点的文档中不断轮询。
  window.__fpBadgeInstalled = true;
  if (document.readyState === 'loading' || !(document.body || document.documentElement)) {
    document.addEventListener('DOMContentLoaded', mount, { once: true });
    window.addEventListener('pagehide', cancelMount, { once: true });
    fallback = setTimeout(mount, 800);
  } else {
    mount();
  }
})();`;
}

// ---------------------------------------------------------------------
//  页面级注入脚本
//  DPR 用 window.devicePixelRatio 定义在 window 上；Screen 属性定义在 Screen.prototype
//  所有替换函数登记进 WeakSet，toString 统一返回 [native code]
// ---------------------------------------------------------------------
function buildInitScript() {
  const C = {
    sw: (cfg.screen && cfg.screen.width) || 0,
    sh: (cfg.screen && cfg.screen.height) || 0,
    dpr: (cfg.screen && cfg.screen.dpr) || 0,
    depth: (cfg.screen && cfg.screen.colorDepth) || 0,
    gpuVendor: (cfg.webgl && cfg.webgl.vendor) || '',
    gpuRenderer: (cfg.webgl && cfg.webgl.renderer) || '',
    cores: (cfg.hardware && cfg.hardware.cores) || 0,
    memory: (cfg.hardware && cfg.hardware.memory) || 0,
    // 定位：null 表示不伪装
    geo: cfg.geolocation
      ? {
          lat: Number(cfg.geolocation.latitude),
          lon: Number(cfg.geolocation.longitude),
          acc: Number(cfg.geolocation.accuracy) || 30,
        }
      : null,
  };

  return `(() => {
  const CFG = ${JSON.stringify(C)};
  const patched = new WeakSet();
  const nativeToString = Function.prototype.toString;

  const fakeToString = new Proxy(nativeToString, {
    apply(target, thisArg, args) {
      if (patched.has(thisArg)) {
        return 'function ' + (thisArg.name || '') + '() { [native code] }';
      }
      return Reflect.apply(target, thisArg, args);
    },
  });
  try {
    Object.defineProperty(Function.prototype, 'toString', {
      configurable: true, writable: true, enumerable: false, value: fakeToString,
    });
  } catch (_) {}

  function defGetter(target, prop, getter) {
    try {
      Object.defineProperty(target, prop, {
        configurable: true, enumerable: true, get: getter,
      });
    } catch (_) {}
  }

  // ---------- screen / DPR ----------
  if (CFG.sw > 0 && CFG.sh > 0 && typeof Screen !== 'undefined') {
    // avail 比整体略小：桌面系统扣掉任务栏，手机扣掉状态栏
    const isMobile = CFG.dpr >= 2 && CFG.sw < 800;
    const availH = CFG.sh - (isMobile ? 48 : 40);
    const availW = CFG.sw;

    defGetter(Screen.prototype, 'width',  function () { return CFG.sw; });
    defGetter(Screen.prototype, 'height', function () { return CFG.sh; });
    defGetter(Screen.prototype, 'availWidth',  function () { return availW; });
    defGetter(Screen.prototype, 'availHeight', function () { return availH; });
    defGetter(Screen.prototype, 'availLeft',   function () { return 0; });
    defGetter(Screen.prototype, 'availTop',    function () { return 0; });
    if (CFG.depth > 0) {
      defGetter(Screen.prototype, 'colorDepth', function () { return CFG.depth; });
      defGetter(Screen.prototype, 'pixelDepth', function () { return CFG.depth; });
    }
    if (CFG.dpr > 0) {
      defGetter(window, 'devicePixelRatio', function () { return CFG.dpr; });
    }
  }

  // ---------- WebGL ----------
  const VENDOR = 37445;
  const RENDERER = 37446;
  function patchGL(proto) {
    if (!proto || typeof proto.getParameter !== 'function') return;
    const orig = proto.getParameter;
    const fn = function getParameter(p) {
      if (p === VENDOR && CFG.gpuVendor) return CFG.gpuVendor;
      if (p === RENDERER && CFG.gpuRenderer) return CFG.gpuRenderer;
      return orig.apply(this, arguments);
    };
    patched.add(fn);
    try {
      Object.defineProperty(proto, 'getParameter', {
        configurable: true, writable: true, enumerable: false, value: fn,
      });
    } catch (_) {}
  }
  if (typeof WebGLRenderingContext !== 'undefined') patchGL(WebGLRenderingContext.prototype);
  if (typeof WebGL2RenderingContext !== 'undefined') patchGL(WebGL2RenderingContext.prototype);

  // ---------- 硬件 ----------
  if (CFG.cores > 0) {
    defGetter(Navigator.prototype, 'hardwareConcurrency', function () { return CFG.cores; });
  }
  if (CFG.memory > 0) {
    defGetter(Navigator.prototype, 'deviceMemory', function () { return CFG.memory; });
  }

  // ---------- 定位 ----------
  // 不碰权限、不需要安全源，直接给出预设坐标。
  // 目的只是“位置信息看起来合理”，不追求通过深度检测。
  if (CFG.geo && typeof navigator !== 'undefined' && navigator.geolocation) {
    const G = CFG.geo;
    // 同一文档重挂时复用原实现，否则新的 clearWatch 无法取消旧的监听。
    const installed = Symbol.for('cdp-agent.geolocation');
    if (navigator.geolocation[installed]) return;

    // 用 IIFE 定义，让函数有原生风格的名字，避免 toString 暴露 "fake" 字样
    const makeGeolocation = (G) => {
      // 每次调用生成新的 Position，避免站点发现同一对象被复用
      const makePosition = () => {
        const jitter = 0.0002;   // 约 ±20m，避免每次坐标完全一致
        const lat = G.lat + (Math.random() - 0.5) * jitter;
        const lon = G.lon + (Math.random() - 0.5) * jitter;
        const coords = {
          latitude: lat,
          longitude: lon,
          accuracy: G.acc,
          altitude: null,
          altitudeAccuracy: null,
          heading: null,
          speed: null,
        };
        return { coords, timestamp: Date.now() };
      };

      const requests = new Map();
      let watchSeq = 0;
      let active = true;

      function schedule(id, request, delay) {
        const timer = setTimeout(() => {
          if (!active || request.timer !== timer || !requests.has(id)) return;
          if (!request.repeat) requests.delete(id);
          const { success } = request;
          try { success(makePosition()); } catch (_) {}
          // 回调本身也可能 clearWatch 或离开页面。每个监听最多只有一个计时器。
          if (active && request.timer === timer && requests.has(id)) schedule(id, request, 5000);
        }, delay);
        request.timer = timer;
      }

      function start(success, repeat) {
        if (!active || typeof success !== 'function') return 0;
        const id = repeat ? --watchSeq : Symbol();
        const request = { success, repeat };
        requests.set(id, request);
        schedule(id, request, 50 + Math.floor(Math.random() * 250));
        return id;
      }

      // 用具名函数表达式 + 显式 name，让 toString 的头部看起来正常
      const getCurrentPosition = function getCurrentPosition(success, error, options) {
        start(success, false);
      };

      const watchPosition = function watchPosition(success, error, options) {
        return start(success, true);
      };

      const clearWatch = function clearWatch(id) {
        const request = requests.get(id);
        if (!request) return;
        clearTimeout(request.timer);
        requests.delete(id);
      };

      window.addEventListener('pagehide', event => {
        active = false;
        for (const [id, request] of requests) {
          clearTimeout(request.timer);
          request.timer = undefined;
          if (!event.persisted || !request.repeat) requests.delete(id);
        }
      });
      // 进入前进后退缓存时只保留监听及其 ID，恢复后再计时。
      window.addEventListener('pageshow', event => {
        if (active || !event.persisted) return;
        active = true;
        for (const [id, request] of requests) schedule(id, request, 5000);
      });

      return { getCurrentPosition, watchPosition, clearWatch };
    };

    const impl = makeGeolocation(G);
    patched.add(impl.getCurrentPosition);
    patched.add(impl.watchPosition);
    patched.add(impl.clearWatch);

    try {
      Object.defineProperty(navigator.geolocation, 'getCurrentPosition', {
        configurable: true, writable: true, enumerable: true,
        value: impl.getCurrentPosition,
      });
      Object.defineProperty(navigator.geolocation, 'watchPosition', {
        configurable: true, writable: true, enumerable: true,
        value: impl.watchPosition,
      });
      Object.defineProperty(navigator.geolocation, 'clearWatch', {
        configurable: true, writable: true, enumerable: true,
        value: impl.clearWatch,
      });
      Object.defineProperty(navigator.geolocation, installed, { value: true });
    } catch (_) {}
  }
})();`;
}

// ---------------------------------------------------------------------
//  主流程
// ---------------------------------------------------------------------
function isDocument(info) {
  return info.type === 'page' || info.type === 'iframe';
}

function isTopLevelPage(info) {
  return info.type === 'page' && !info.subtype && !info.parentFrameId && !info.parentId;
}

function isStandalonePage(info) {
  return isTopLevelPage(info) && !info.openerId && !info.openerFrameId;
}

async function main() {
  report('STARTING');
  if (!Number.isInteger(cfg.browserPid) || cfg.browserPid <= 0 ||
      !Number.isInteger(cfg.port) || cfg.port < 1 || cfg.port > 65535 ||
      !cfg.runId || !Number.isSafeInteger(cfg.deadlineUtcMs) ||
      !Number.isInteger(cfg.commandTimeoutMs) || cfg.commandTimeoutMs <= 0) {
    throw new Error('missing or invalid instance identity / timeout');
  }
  if (typeof WebSocket !== 'function') throw new Error('Node.js lacks WebSocket support');
  checkDeadline();
  startupTimer = setTimeout(() => stop(new Error('CDP startup timeout: ' + state)),
    cfg.deadlineUtcMs - Date.now());
  const endpoint = await getEndpoint();
  checkDeadline();
  ws = new WebSocket(endpoint);
  const { signal } = connection;
  ws.addEventListener('close', () => stop(new Error('browser WebSocket closed')), { signal });
  ws.addEventListener('error', () => stop(new Error('browser WebSocket error')), { signal });
  await new Promise((resolve) => ws.addEventListener('open', resolve, { once: true, signal }));
  report('CONNECTED');

  const metadata = buildMetadata();
  // 连接建立时确定注册列表。关闭角标时页面和 iframe 只收到基础脚本。
  const scripts = [buildInitScript(), buildBadgeScript()].filter(Boolean);
  let attachmentsComplete = false;

  // /json/list 使用 id，附加事件使用 targetId。每次断开后重挂都创建新记录，
  // 旧命令的回包不能推进新周期，更不能对新会话执行导航。
  function discover(info) {
    const id = info.targetId || info.id;
    if (!id) throw new Error('missing CDP target ID');
    if (!targets.has(id)) {
      targets.set(id, {
        id, info, phase: 'discovered', role: info.type === 'iframe' ? 'iframe' : 'new',
        sessionIds: new Set(), paused: new Set(), resuming: 0,
      });
    }
    return targets.get(id);
  }

  function checkReady() {
    if (!attachmentsComplete || state !== 'INITIALIZING') return;
    let hasPage = false;
    for (const target of targets.values()) {
      if (target.phase !== 'ready' || target.resuming) return;
      if (isTopLevelPage(target.info)) hasPage = true;
    }
    if (!hasPage) return;
    checkDeadline();
    report('READY');
    clearTimeout(startupTimer);
    startupTimer = undefined;
  }

  function releaseDebugger(sessionId, targetId) {
    for (const item of pending.values()) {
      if (item.sessionId === sessionId && item.method === RESUME) return;
    }
    send(RESUME, {}, sessionId, targetId).catch(e => {
      if (e.name !== 'AbortError') log('warn', e.message);
    });
  }

  function releaseTarget(targetId, ownerDetached = false) {
    // 补挂命令没有 sessionId，非文档目标没有本地记录，两者仍须按 targetId 取消。
    if (!targetId) return;
    cancelPending(item => item.targetId === targetId, new DOMException('target released', 'AbortError'));
    const target = targets.get(targetId);
    if (!target) return;
    // 仅主会话断开时，其他会话可能还在等注册。目标已销毁时不再发送命令。
    if (ownerDetached && !target.registrationEnded) {
      for (const id of target.paused) {
        if (id !== target.sessionId) releaseDebugger(id, targetId);
      }
    }
    forgetTarget(target);
    if (state !== 'READY' && (target.role === 'launch' || target.role === 'restored')) {
      return stop(new Error('startup page detached during initialization: ' + target.id));
    }
    checkReady();
  }

  function detach(sessionId) {
    if (!sessionId) return;
    const target = sessions.get(sessionId);
    if (target?.sessionId === sessionId) return releaseTarget(target.id, true);
    sessions.delete(sessionId);
    target?.sessionIds.delete(sessionId);
    target?.paused.delete(sessionId);
    cancelPending(item => item.sessionId === sessionId, new DOMException('session detached', 'AbortError'));
  }

  function fail(target, reason) {
    if (target.phase === 'detached' || target.phase === 'failed') return;
    endInitialization(target);
    // 活着的失败会话仍需去重。分离前不重试，也不保留未完成的初始化命令。
    target.phase = 'failed';
    cancelPending(item => item.targetId === target.id, reason);
    const error = new Error('target ' + target.id + ' initialization failed: ' + reason.message);
    if (state !== 'READY') stop(error);
    else log('error', error.message);
  }

  async function resume(target, sessionId) {
    target.resuming++;
    try {
      await send(RESUME, {}, sessionId, target.id);
    } catch (e) {
      if (sessions.get(sessionId) === target) throw e;
    } finally {
      target.resuming--;
    }
  }

  function command(target, method, params) {
    if (target.phase !== 'initializing') throw new Error('target detached: ' + target.id);
    return send(method, params, target.sessionId, target.id);
  }

  async function registerScripts(target) {
    for (const source of scripts) {
      const method = 'Page.addScriptToEvaluateOnNewDocument';
      // 已有文档尽量立即执行，新文档仍使用同一份注册。暂停中的页面先注册再放行。
      const params = target.paused.size ? { source } : { source, runImmediately: true };
      let result;
      try {
        result = await command(target, method, params);
      } catch (e) {
        // 旧协议明确拒绝可选参数时才重试，超时或未返回标识时不能猜测注册失败。
        if (!params.runImmediately || e.code !== -32602) throw e;
        result = await command(target, method, { source });
      }
      if (typeof result?.identifier !== 'string' || !result.identifier) {
        throw new Error('script registration was not confirmed');
      }
    }
  }

  async function applyPageAction(target) {
    const { role, info, initialUrl, paused } = target;
    if (!isStandalonePage(info) || info.url !== initialUrl) return;
    const navigate = role === 'launch' && cfg.startUrl && cfg.startUrl !== 'about:blank';
    const reload = role === 'restored' && cfg.reloadRestoredPages === true &&
      !paused.size && /^https?:\/\//i.test(initialUrl);
    if (!navigate && !reload) return;

    // 快照之后可能发生用户导航。手动挂载的返回值也可能不含 opener 等信息。
    const { targetInfo } = await command(target, 'Target.getTargetInfo', { targetId: target.id });
    if (targetInfo?.targetId !== target.id) throw new Error('could not confirm page identity');
    if (!isStandalonePage(targetInfo) || targetInfo.url !== initialUrl) return;
    if (navigate) {
      const result = await command(target, 'Page.navigate', { url: cfg.startUrl });
      if (result.errorText) throw new Error('Page.navigate: ' + result.errorText);
    } else {
      const { frameTree } = await command(target, 'Page.getFrameTree');
      const frame = frameTree?.frame;
      if (paused.size || !frame?.loaderId || frame.parentId || frame.url !== initialUrl) return;
      await command(target, 'Page.reload', {
        ignoreCache: false, loaderId: frame.loaderId, checkForRepost: true,
      });
    }
  }

  async function initialize(target) {
    try {
      // 只消费命令回包，不订阅 Network / Page / Runtime 的事件流。
      await command(target, 'Network.setUserAgentOverride', {
        userAgent: cfg.userAgent,
        acceptLanguage: cfg.acceptLanguage,
        platform: cfg.platform,
        userAgentMetadata: metadata,
      });
      if (cfg.timezone) {
        await command(target, 'Emulation.setTimezoneOverride', { timezoneId: cfg.timezone });
      }
      if (cfg.locale) {
        await command(target, 'Emulation.setLocaleOverride', { locale: cfg.locale });
      }
      if (cfg.hardware && cfg.hardware.cores) {
        await command(target, 'Emulation.setHardwareConcurrencyOverride', {
          hardwareConcurrency: cfg.hardware.cores,
        });
      }
      await registerScripts(target);
    } finally {
      // 重复挂载也可能暂停目标。在所有注册命令结束前不允许副会话抢先放行。
      target.registrationEnded = true;
      // 总超时会取消正在等待的命令，仍需放行尚存的暂停会话。
      if (target.phase !== 'detached') {
        await Promise.all(Array.from(target.paused, id => resume(target, id)));
      }
    }
    if (target.phase !== 'initializing') return;
    if (target.role === 'launch' || target.role === 'restored') await applyPageAction(target);
    if (target.phase !== 'initializing') return;
    endInitialization(target);
    target.phase = 'ready';
    checkReady();
  }

  function attach(info, sessionId, waitingForDebugger) {
    if (!sessionId) throw new Error('missing CDP session ID');
    if (!isDocument(info)) {
      if (waitingForDebugger) releaseDebugger(sessionId, info.targetId);
      return;
    }
    const target = sessions.get(sessionId) || discover(info);
    sessions.set(sessionId, target);
    target.sessionIds.add(sessionId);
    if (target.sessionId === sessionId && info.targetId) target.info = info;
    // 手动挂载回包不含暂停状态。同一 session 的通知可能在回包之后才到。
    if (waitingForDebugger && !target.paused.has(sessionId)) {
      target.paused.add(sessionId);
      if (target.registrationEnded) {
        resume(target, sessionId).then(checkReady, e => fail(target, e));
      }
    }
    if (target.phase !== 'discovered') return;
    target.info = info;
    target.sessionId = sessionId;
    target.phase = 'initializing';
    // READY 后新标签也有整个初始化流程的时限，逐条回包不能无限延长它。
    target.initTimer = setTimeout(() => fail(target, new Error('initialization timeout')),
      3 * cfg.commandTimeoutMs);
    initialize(target).catch(e => fail(target, e));
  }

  let verified = false;
  ws.addEventListener('message', (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch (_) { return; }
    if (msg.id !== undefined) {
      const item = pending.get(msg.id);
      if (!item) return;
      if (msg.error) {
        const error = new Error(item.method + ': ' + msg.error.message);
        error.code = msg.error.code;
        settle(msg.id, error);
      } else settle(msg.id, null, msg.result);
      return;
    }
    if (!verified) return;
    if (msg.method === 'Target.attachedToTarget') {
      const { sessionId, targetInfo, waitingForDebugger } = msg.params;
      attach(targetInfo, sessionId, waitingForDebugger);
    } else if (msg.method === 'Target.detachedFromTarget') {
      detach(msg.params.sessionId);
    } else if (msg.method === 'Target.targetDestroyed') {
      releaseTarget(msg.params.targetId);
    }
  }, { signal });

  // 在实际 WebSocket 上复核归属，防止探测后端口被另一个浏览器接管。
  const { processInfo } = await send('SystemInfo.getProcessInfo');
  const browsers = processInfo.filter(p => p.type === 'browser');
  if (browsers.length !== 1 || browsers[0].id !== cfg.browserPid) {
    throw new Error('CDP browser PID mismatch, refusing to attach');
  }
  report('INITIALIZING');
  // 在启用自动挂载前固定启动快照。之后出现的空白标签没有启动页资格。
  let list;
  try {
    list = await getJson('/json/list', 4 * 1024 * 1024);
    if (!Array.isArray(list)) throw new Error('invalid CDP target list');
  } catch (e) {
    log('warn', '/json/list failed, using Target.getTargets: ' + e.message);
    list = (await send('Target.getTargets')).targetInfos;
  }
  for (const info of list) {
    if (isDocument(info)) discover(info);
  }
  const pages = [...targets.values()].filter(t => t.info.type === 'page');
  log('debug', 'startup snapshot: ' + pages.length + ' pages, ' + targets.size + ' documents');
  for (const target of pages) {
    target.initialUrl = target.info.url;
    target.role = pages.length === 1 && isStandalonePage(target.info) && target.initialUrl === 'about:blank'
      ? 'launch' : 'restored';
  }
  verified = true;
  // 唯一订阅：挂载事件用于初始化新文档，分离事件用于回收。若收到销毁通知
  // 也按目标回收，无需开启 Target.setDiscoverTargets 订阅所有目标的变化。
  const autoAttach = { autoAttach: true, waitForDebuggerOnStart: true, flatten: true };
  try {
    await send('Target.setAutoAttach', {
      ...autoAttach, filter: [{ type: 'page' }, { type: 'iframe' }, { exclude: true }],
    });
  } catch (e) {
    if (e.code !== -32602) throw e;
    // 旧版不接受 filter 时沿用原参数，attach 仍会先检查类型。
    await send('Target.setAutoAttach', autoAttach);
  }
  // 只补挂快照中遗漏的目标。事件与命令回包无论先后，都走同一个入口。
  await Promise.all([...targets.values()].filter(t => t.phase === 'discovered').map(async target => {
    let result;
    try {
      result = await send('Target.attachToTarget', { targetId: target.id, flatten: true });
    } catch (e) {
      if (target.phase !== 'discovered') return; // 等待期间可能已自动挂载或断开。
      throw e;
    }
    // 已收到挂载事件时以事件为准，避免迟到的回包重新登记已分离的副会话。
    if (target.phase === 'discovered') attach(target.info, result?.sessionId, false);
  }));
  attachmentsComplete = true;
  checkReady();
}

process.on('uncaughtException', stop);
process.on('unhandledRejection', stop);
main().catch(stop);
