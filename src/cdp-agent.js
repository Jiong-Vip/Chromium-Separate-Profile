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
//  时序（关键：addScriptToEvaluateOnNewDocument 只对新文档生效）：
//      1. attach 到页面 session
//      2. 立刻下发 UA / CH / Timezone / Locale（这些命令即时生效）
//      3. 注册注入脚本（screen / webgl / hardware）
//      4. reload 一次，让页面运行在注入脚本之下
//      5. 如果是空白页且配置了 startUrl，reload 后导航到目标页
//
//  用法：node cdp-agent.js <payload.json>
// =====================================================================

'use strict';

const http = require('http');
const fs = require('fs');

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
} catch (e) {
  console.error('bad payload: ' + e.message);
  process.exit(2);
}

const PORT = String(cfg.port);
const LOG_PATH = payloadPath + '.log';

function log(msg) {
  try {
    fs.appendFileSync(LOG_PATH, `[${new Date().toISOString()}] ${msg}\n`);
  } catch (_) {}
}

function httpGet(path) {
  return new Promise((resolve, reject) => {
    const req = http.get({ host: '127.0.0.1', port: PORT, path }, (res) => {
      let d = '';
      res.on('data', (c) => (d += c));
      res.on('end', () => {
        try { resolve(JSON.parse(d)); } catch (e) { reject(e); }
      });
    });
    req.on('error', reject);
    req.setTimeout(3000, () => req.destroy(new Error('http timeout')));
  });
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
//  为什么用注入而不是扩展：
//    - 扩展会多一个可探测的 ID（站点可 fetch chrome-extension://<id>/...）
//    - 扩展图标本身也让各分身外观一致度变高
//  用 CDP 注入 DOM 元素，页面侧看不到扩展痕迹。
//  但它确实会出现在 DOM 里，所以可以一键关闭。
// ---------------------------------------------------------------------
function buildBadgeScript() {
  const b = cfg.badge;
  if (!b || !b.enabled) return '';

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
  // 注意：这个脚本会在 document_start 执行，此时 document.body 还不存在。
  // 所以不能在这里设标记就返回——必须等 DOM 就绪后再挂载并设标记。
  if (window.__fpBadgeInstalled) return;

  const LABEL = ${JSON.stringify(label)};
  const SUB   = ${JSON.stringify(sub)};
  if (!LABEL) return;

  function mount() {
    if (document.getElementById('__fp_badge_host')) {
      window.__fpBadgeInstalled = true;
      return;
    }
    const host = document.documentElement;
    const parent = document.body || host;
    if (!parent) {
      // 极端情况下两者都没有，等下一个 tick
      setTimeout(mount, 30);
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

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', mount, { once: true });
    // 兜底：DOMContentLoaded 在极端 SPA 情况下可能不触发
    setTimeout(mount, 800);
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

      const watchTimers = new Map();
      let watchSeq = 0;

      // 用具名函数表达式 + 显式 name，让 toString 的头部看起来正常
      const getCurrentPosition = function getCurrentPosition(success, error, options) {
        if (typeof success !== 'function') return;
        const delay = 50 + Math.floor(Math.random() * 250);
        setTimeout(() => {
          try { success(makePosition()); } catch (_) {}
        }, delay);
      };

      const watchPosition = function watchPosition(success, error, options) {
        if (typeof success !== 'function') return 0;
        getCurrentPosition(success, error, options);
        const id = --watchSeq;          // 负数，与真实实现的计数器区分
        const timer = setInterval(() => {
          try { success(makePosition()); } catch (_) {}
        }, 5000);
        watchTimers.set(id, timer);
        return id;
      };

      const clearWatch = function clearWatch(id) {
        const t = watchTimers.get(id);
        if (t !== undefined) { clearInterval(t); watchTimers.delete(id); }
      };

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
    } catch (_) {}
  }
})();`;
}

// ---------------------------------------------------------------------
//  主流程
// ---------------------------------------------------------------------
async function main() {
  const ver = await httpGet('/json/version');
  const wsUrl = ver.webSocketDebuggerUrl;
  log('browser=' + ver.Browser + ' ws=' + wsUrl);

  const ws = new WebSocket(wsUrl);
  await new Promise((resolve, reject) => {
    ws.addEventListener('open', resolve, { once: true });
    ws.addEventListener('error', () => reject(new Error('ws connect failed')), { once: true });
  });

  let nextId = 0;
  const pending = new Map();

  function send(method, params, sessionId) {
    return new Promise((resolve, reject) => {
      const id = ++nextId;
      const timer = setTimeout(() => {
        if (pending.has(id)) {
          pending.delete(id);
          reject(new Error('timeout: ' + method));
        }
      }, 6000);
      pending.set(id, { resolve, reject, timer });
      const msg = { id, method, params: params || {} };
      if (sessionId) msg.sessionId = sessionId;
      try {
        ws.send(JSON.stringify(msg));
      } catch (e) {
        clearTimeout(timer);
        pending.delete(id);
        reject(e);
      }
    });
  }

  const metadata = buildMetadata();
  const initScript = buildInitScript();
  const badgeScript = buildBadgeScript();
  // 副作用（导航到启动页 / reload）每个 target 只做一次。
  // 但 overrides 每次 attach、每次主框架导航都要重发：跨进程导航会建新 renderer，
  // 旧的 setUserAgentOverride 不会自动跟过去，platform 会悄悄变回真实值。
  const sideEffectDone = new Set();
  const injectedSessions = new Set();
  const sessionTarget = new Map();   // sessionId -> targetId

  // 幂等：可能被反复调用，重复调无害
  async function applyOverrides(sessionId) {
    await send('Network.setUserAgentOverride', {
      userAgent: cfg.userAgent,
      acceptLanguage: cfg.acceptLanguage,
      platform: cfg.platform,
      userAgentMetadata: metadata,
    }, sessionId).catch((e) => log('  UA fail: ' + e.message));

    if (cfg.timezone) {
      await send('Emulation.setTimezoneOverride', { timezoneId: cfg.timezone }, sessionId)
        .catch((e) => log('  tz fail: ' + e.message));
    }
    if (cfg.locale) {
      await send('Emulation.setLocaleOverride', { locale: cfg.locale }, sessionId)
        .catch((e) => {
          if (!/already in effect/.test(e.message)) log('  locale fail: ' + e.message);
        });
    }
    if (cfg.hardware && cfg.hardware.cores) {
      await send('Emulation.setHardwareConcurrencyOverride', {
        hardwareConcurrency: cfg.hardware.cores,
      }, sessionId).catch(() => {});
    }
  }

  // ------------------------------------------------------------------
  //  定位：见 buildInitScript 里的“定位”段。
  //  采用页面脚本层伪装，不需要权限、不需要安全源、不改变
  //  navigator.permissions 的状态，http:// 与 about:blank 同样生效。
  // ------------------------------------------------------------------


  // 对一个会话：先即时下发，再注册注入，然后让注入生效
  async function customize(sessionId, info) {
    const type = info ? info.type : '?';
    const url = (info && info.url) || '';
    // Target.attachedToTarget 给的是 targetId；/json/list 给的是 id
    const targetId = (info && (info.targetId || info.id)) || '';
    if (targetId) sessionTarget.set(sessionId, targetId);

    // 只处理页面类目标。service_worker / browser_ui 不做页面注入
    const isPage = type === 'page' || type === 'iframe';
    log(`customize ${type} ${url}`);

    await send('Network.enable', {}, sessionId).catch(() => {});
    await send('Page.enable', {}, sessionId).catch(() => {});

    // --- 即时命令，幂等，每次 attach 都发 ---
    await applyOverrides(sessionId);

    if (!isPage) return;

    // --- 注入脚本：每个 session 注册一次即可（对之后的新文档生效）---
    if (!injectedSessions.has(sessionId)) {
      injectedSessions.add(sessionId);
      await send('Page.addScriptToEvaluateOnNewDocument', { source: initScript }, sessionId)
        .catch((e) => log('  inject fail: ' + e.message));
      if (badgeScript) {
        await send('Page.addScriptToEvaluateOnNewDocument', { source: badgeScript }, sessionId)
          .catch((e) => log('  badge inject fail: ' + e.message));
      }
    }
  }

  // 副作用：只对“页面”执行一次
  async function doSideEffect(sessionId, url) {
    const targetId = sessionTarget.get(sessionId) || sessionId;
    if (sideEffectDone.has(targetId)) return;
    // 只有真正注册过注入脚本的页面会话才需要 reload/navigate。
    // service_worker / browser_ui / other 没有 Page 域，调用会直接报
    // "Page.reload wasn't found"，之前日志里刷了 11 次就是这个原因。
    if (!injectedSessions.has(sessionId)) return;
    sideEffectDone.add(targetId);

    const isBlank = url === '' || url === 'about:blank';

    // 情况 1：配置了启动页，且当前还是空白页 → 直接导航。
    // navigate 会创建新文档，注入脚本对新文档生效。
    if (cfg.startUrl && isBlank) {
      await send('Page.navigate', { url: cfg.startUrl }, sessionId)
        .catch((e) => log('  nav fail: ' + e.message));
      log('  navigated -> ' + cfg.startUrl);
      return;
    }

    // 情况 2：其余所有情况都必须 reload 一次。
    // 原因：addScriptToEvaluateOnNewDocument 只对之后创建的文档生效，
    // 当前这个已存在的文档里还没有 WebGL / screen 补丁。
    // 不 reload 的话，WebGL 会漏出本机真实的 GPU（这是实测发现的漏洞）。
    // 包含：空白页、会话恢复出来的旧标签页。
    try {
      await send('Page.reload', { ignoreCache: false }, sessionId);
      log('  reloaded (' + (url || 'blank') + ') to apply injection');
    } catch (e) {
      log('  reload fail: ' + e.message);
    }
  }

  ws.addEventListener('message', (ev) => {
    let msg;
    try { msg = JSON.parse(ev.data); } catch (_) { return; }

    if (msg.id && pending.has(msg.id)) {
      const p = pending.get(msg.id);
      pending.delete(msg.id);
      clearTimeout(p.timer);
      if (msg.error) p.reject(new Error(msg.error.message));
      else p.resolve(msg.result);
      return;
    }

    if (msg.method === 'Target.targetDestroyed') {
      sideEffectDone.delete(msg.params.targetId);
    } else if (msg.method === 'Target.attachedToTarget') {
      const { sessionId, targetInfo } = msg.params;
      customize(sessionId, targetInfo)
        .then(() => doSideEffect(sessionId, (targetInfo && targetInfo.url) || ''))
        .then(() => send('Runtime.runIfWaitingForDebugger', {}, sessionId).catch(() => {}))
        .catch((e) => log('customize err: ' + e.message));
    } else if (msg.method === 'Target.detachedFromTarget') {
      injectedSessions.delete(msg.params.sessionId);
      sessionTarget.delete(msg.params.sessionId);
    }
  });

  // 浏览器级自动挂载：之后每个页面都会先被暂停、定制、再放行
  await send('Target.setAutoAttach', {
    autoAttach: true,
    waitForDebuggerOnStart: true,
    flatten: true,
  });
  log('autoAttach armed');

  // 定位由页面注入脚本处理，这里无需再做 browser 级操作
  // 已存在的页面（首页通常在挂载前就已创建）
  try {
    const list = await httpGet('/json/list');
    for (const t of list) {
      if (t.type !== 'page' && t.type !== 'iframe') continue;
      await send('Target.attachToTarget', { targetId: t.id, flatten: true })
        .then(async (r) => {
          if (!r || !r.sessionId) return;
          if (injectedSessions.has(r.sessionId)) return;
          injectedSessions.add(r.sessionId);
          sessionTarget.set(r.sessionId, t.id);
          await send('Network.enable', {}, r.sessionId).catch(() => {});
          await send('Page.enable', {}, r.sessionId).catch(() => {});
          await applyOverrides(r.sessionId);
          await send('Page.addScriptToEvaluateOnNewDocument', { source: initScript }, r.sessionId)
            .catch((e) => log('  inject fail: ' + e.message));
          if (badgeScript) {
            await send('Page.addScriptToEvaluateOnNewDocument', { source: badgeScript }, r.sessionId)
              .catch((e) => log('  badge inject fail: ' + e.message));
          }
          await doSideEffect(r.sessionId, t.url || '');
        })
        .catch(() => {});
    }
  } catch (e) {
    log('initial list fail: ' + e.message);
  }

  process.on('uncaughtException', (e) => log('uncaught: ' + e.message));
  process.on('unhandledRejection', (e) => log('unhandled: ' + (e && e.message)));

  ws.addEventListener('close', () => {
    log('browser closed, agent exit');
    process.exit(0);
  });

  log('ready');
}

main().catch((e) => {
  log('fatal: ' + e.message);
  process.exit(1);
});
