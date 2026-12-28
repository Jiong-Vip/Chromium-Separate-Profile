'use strict';

const path = require('node:path');

const levels = ['debug', 'info', 'warn', 'error'];
const urlPattern = /(?:\b[a-z][\w+.-]{0,31}(?::\/\/|%3a%2f%2f)|\/\/|\b(?:about|blob|data|file|javascript|mailto|geo):)\S*/gi;
const locationField = /(?:\b(?:geo)?(?:lat(?:itude)?|lon(?:gitude)?|lng|coords?|coordinates?)\b|\bgeolocation\b|经度|纬度|坐标|定位).*/i;
const point = /[+-]?\d{1,3}(?:\.\d+)?(?:\s*[,，;/]\s*|\s+)[+-]?\d{1,3}(?:\.\d+)?(?!\d)/g;

// CDP 错误会回显页面输入。回执与日志共用同一规则，避免经 instance.json 再次落盘。
function cleanMessage(value, redactUrls = true) {
  return String(value).replace(/[\x00-\x1f\x7f\u2028\u2029]/g, ' ')
    .replace(/\\\//g, '/')
    .replace(urlPattern, url => {
      if (!redactUrls && /^https?:\/\//i.test(url)) {
        try { return new URL(url).origin; } catch { /* 地址无效时全部隐藏 */ }
      }
      return '[url]';
    })
    .replace(locationField, '[location]')
    .replace(point, '[location]')
    .slice(0, 2048);
}

// 每个分身只有本次代理写 agent.log。只在首次写入或轮转时检查自己的数字后缀，
// 不持有长期文件句柄，也不由启动器或监控器整理其他代理的日志。
function maintainFiles(fs, file, maxFiles, rotate) {
  const base = path.basename(file) + '.';
  const archives = fs.readdirSync(path.dirname(file), { withFileTypes: true })
    .filter(entry => entry.isFile())
    .map(entry => entry.name)
    .filter(name => name.startsWith(base) && /^[1-9]\d*$/.test(name.slice(base.length)))
    .map(name => Number(name.slice(base.length)))
    .filter(Number.isSafeInteger)
    .sort((a, b) => b - a);
  for (const n of archives) {
    if (n + Number(rotate) >= maxFiles) fs.unlinkSync(file + '.' + n);
    else if (rotate) fs.renameSync(file + '.' + n, file + '.' + (n + 1));
  }
  if (rotate && maxFiles > 1) fs.renameSync(file, file + '.1');
}

function createLogger(file, runId, config, fs = require('node:fs')) {
  const { level, maxFileSizeMB, maxFiles, redactUrls } = config ?? {};
  const threshold = levels.indexOf(levels.includes(level) ? level : 'warn');
  const bytes = Math.floor(maxFileSizeMB * 1024 * 1024);
  const limit = Number.isFinite(maxFileSizeMB) && bytes >= 1 ? bytes : 5 * 1024 * 1024;
  const count = Number.isSafeInteger(maxFiles) && maxFiles > 0 ? maxFiles : 3;
  const clean = text => cleanMessage(text, redactUrls !== false);
  const id = clean(runId);
  let first = true;
  function log(severity, message) {
    if (levels.indexOf(severity) < threshold) return;
    try {
      const line = '[' + new Date().toISOString() + '] [' + severity + '] ' + id + ' ' + clean(message) + '\n';
      const length = Buffer.byteLength(line);
      if (length > limit) return;
      const current = fs.lstatSync(file, { throwIfNoEntry: false });
      if (current && !current.isFile()) return;
      const rotate = !!current && current.size + length > limit;
      if (first || rotate) maintainFiles(fs, file, count, rotate);
      first = false;
      if (rotate && count === 1) fs.writeFileSync(file, line);
      else fs.appendFileSync(file, line);
    } catch {
      // 文件占用、无权限或磁盘已满时放弃本条，下条重试；不能阻断握手、放行或回收。
    }
  }
  return { log, clean };
}

module.exports = { createLogger };
