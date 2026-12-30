# Chromium 分身管理器

<p align="center"><strong>简体中文</strong> | <a href="README.en.md">English</a></p>


基于 [ungoogled-chromium](https://github.com/ungoogled-software/ungoogled-chromium-windows) 的多环境指纹隔离启动器。交互式创建、独立缓存、指纹由 CDP 真实对齐。

**当前版本 v2.3.0**（2026-12-28）：在 v2.1 基础上完成一轮资源优化与隔离加固——全局启动参数真正生效、实例注册与运行锁、调试端口动态分配并校验归属、CDP 代理 READY 握手、每分身内存监控、干净扩展模板；CDP 初始化去重、默认不刷新页面、按需订阅、状态统一回收、批量启动限流、空闲提醒、扩展白名单、环境角标默认关闭、启动窗口自动退出、日志分级轮转与脱敏。详见 [CHANGELOG.md](CHANGELOG.md)。

> **合规声明**：本项目用于个人隐私保护、多账号环境隔离与兼容性测试（例如在同一台机器上模拟不同系统 / 地区 / 语言环境验证页面表现）。它只在本地启动浏览器并设置浏览器自身的参数，不收集、不上传任何数据，也不攻击或干扰任何第三方服务。使用时请遵守你所在地区的法律法规，以及你访问的网站 / 服务的服务条款；因使用本项目产生的任何后果由使用者自行承担，作者不承担责任。本项目与 Google、Chromium 项目无隶属关系。

```
launcher.bat            双击 = 交互创建流程
config.json             全局配置（浏览器路径、数据目录、开关、启动参数）
schemas\                全局配置和分身的 JSON Schema
presets\
  windows.json          系统预设：UA 模板 / platform / CH / 屏幕 / WebGL / 硬件
  macos.json
  linux.json
  android.json
  phone.json
  regions.json          地区：语言 / Accept-Language / 时区
  languages.json        语言菜单
src\
  fingerprint.ps1       主程序（交互流程 + 参数组装）
  config-validation.ps1 配置校验与启动警告
  config-migration.ps1  v0 备份与迁移
  chrome-args.ps1       启动参数合并与校验
  instance.ps1          目录、运行锁、端口和实例记录
  lifecycle.ps1         状态迁移、事件和残留登记回收
  manage.ps1            分身列表、详情、关闭和重启
  extensions.ps1        干净扩展模板
  cdp-agent.js          指纹对齐代理（DevTools 协议）
  monitor.ps1           共享进程树和内存采样
  logging.ps1 / .js     启动器、监控器和代理的日志分级、脱敏与轮转
  profile-stats.ps1     查看分身统计
tests\
  cdp-agent.test.js     CDP 代理模拟回归测试（node --test）
  cdp-lifecycle.test.js 生命周期与状态回收测试
  config-schema.test.js 配置规则和迁移默认值测试
  config-validation-windows.ps1  校验、迁移和一致性回归测试
  logging.test.js       日志轮转与脱敏测试
  mock-browser.cjs      模拟浏览器端点
  p0-windows.ps1        Windows 无浏览器回归脚本
  p1-resources-windows.ps1 资源限流与空闲策略回归脚本
  isolation-windows.ps1 存储隔离、迁移和拒绝写入回归脚本
  lifecycle-windows.ps1 无浏览器生命周期和管理命令测试
  lifecycle.test.js / management.test.js 状态机与管理命令纯逻辑测试
  browser-matrix-windows.ps1 真实 Chromium 环境矩阵（Windows）
  browser-matrix-client.cjs / browser-matrix-server.cjs 真机客户端与本地测试页
  browser-matrix-logic.cjs / browser-matrix.test.js 纯逻辑断言与 Linux 测试
```

---

## 测试

### 一条命令运行全部套件

在 Windows PowerShell 5.1 或 PowerShell 7 中，从仓库根目录运行：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all-windows.ps1
```

入口按顺序运行 `p0`、`p1-resources`、`config-validation`、`isolation`、`lifecycle`、`browser`，最后打印通过、失败、跳过数量和失败清单。`lifecycle` 用临时登记和进程替身验证状态迁移、查询、关闭和重启，无需浏览器。只跑一个套件时使用 `-Only`，例如：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all-windows.ps1 -Only lifecycle
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all-windows.ps1 -Only browser
```

### 真机浏览器矩阵

`browser` 套件会读取 `config.json` 的 `chromeExe`，在 `%TEMP%` 新建带唯一名称的临时分身和本地测试页面，启动真实 Chromium 及 CDP 代理。它不读取或修改 `config.json` 的 `dataRoot`，退出时清理临时进程、扩展和目录。浏览器文件不存在或 Node.js 不可用时输出 `[SKIP] browser` 及原因，并且不算失败。

运行前需要满足以下条件：

- Windows PowerShell 5.1 或 PowerShell 7。
- `config.json` 的 `chromeExe` 指向可启动的 Chromium/Chrome 文件。
- Node.js 22 或更新版本，CDP 代理需要内置 WebSocket 支持。
- 当前用户可以在系统临时目录创建文件，并允许回环 HTTP 和 CDP 端口。

矩阵会逐项输出实测值，覆盖 UA 与分身配置一致、`navigator.language` 和 `navigator.languages`、显式时区与不覆盖时区、配置地理位置、默认关闭和显式开启的环境角标、扩展 allowlist、新标签页只初始化一次，以及恢复标签页不重复刷新。典型输出如下：

```text
[PASS] UA/profile 一致: actual="..." expected="..."
[PASS] 时区: actual="America/Los_Angeles" expected="America/Los_Angeles"
[PASS] 扩展 allowlist 命中: actual=true expected=true
[PASS] 恢复标签页请求次数（无重复刷新）: actual=2 expected=2
BROWSER_MATRIX version=158/158.0.8123.12 date=2026-12-29 results=ua=PASS,language=PASS,...
矩阵汇总：通过 12，失败 0，总计 12
```

版本记录可以直接粘贴到兼容性表，建议同时保留完整版本和主版本：

| 日期 | Chrome 主版本 | Chrome 完整版本 | UA | 语言 | 时区覆盖 / 不覆盖 | 地理位置 | 角标 | 扩展 allowlist | 恢复页 / 新标签 | 结果 |
|---|---:|---|---|---|---|---|---|---|---|---|
| YYYY-MM-DD | 158 | 158.0.8123.12 | PASS | PASS | PASS / PASS | PASS | PASS | PASS | PASS / PASS | 通过 |

Linux 或 CI 无需浏览器即可运行纯逻辑和现有回归测试：

```bash
node --test tests/*.test.js
```

---

## 一、使用

### 1. 创建分身

双击 `launcher.bat`，先进入主菜单，选「新建分身」后走 9 步：

| 步骤 | 内容 | 备注 |
|---|---|---|
| 1 | 项目名称 | 缓存落在 `<dataRoot>\<名称>\profile`，重名会被拒绝 |
| 2 | 分身模式 | 自定义 / 随机 |
| 3 | 模拟系统 | Windows / macOS / Linux / Android / Phone |
| **4** | **模拟时区** | **关键分叉，见下** |
| 5 | User-Agent | 按系统自动生成（主版本自动对齐真实 Chromium），或手动粘贴 |
| 6 | 国家地区 | IP 模式下自动确定并跳过 |
| 7 | 语言 | IP 模式下自动确定并跳过 |
| 8 | 位置定位 | 坐标，默认跟随 IP 或地区代表城市 |
| 9 | 默认启动页 | 空白页 / 自定义 URL |

### 步骤 4 为什么提前了

时区、地区、语言、坐标是风控交叉验证的同一组证据。如果把时区放在最后，前面已经选好的地区/语言就没有机会被纠正，很容易出现「JP 地区 + ja-JP 语言 + 洛杉矶时区 + 东京坐标」这类矛盾。

所以时区提到步骤 4，作为分叉点：

```
步骤 4 / 9    模拟时区
  1) 根据 IP 自动获取   查出口 IP，自动定 时区 + 国家地区 + 语言 + 坐标（最省事、最自洽）
  2) 自定义时区         从列表选，或手动输入 IANA 名
  3) 不覆盖             跟随机器的真实时区
```

| 选择 | 后续行为 |
|---|---|
| **1) 根据 IP 自动获取** | 打印 IP / 位置 / 时区 / 坐标 / 语言 → **步骤 6、7 自动确定并跳过**，步骤 8 默认沿用 IP 坐标 |
| 2) 自定义时区 | 列表里选或手输（25 个常用 IANA 时区，每个显示 UTC 偏移）→ **步骤 6 会把匹配该时区的地区设为默认项**，步骤 8 给该国代表城市坐标 |
| 3) 不覆盖 | 照常选择地区和语言，保持系统时区 |

实测样例（出口 IP 位于美国洛杉矶）：

```
步骤 4 / 9    模拟时区
  选择：根据 IP 自动获取

  [OK] 出口 IP  203.0.113.42
       位置     US / Los Angeles
       时区     America/Los_Angeles   UTC-08:00
       坐标     34.0544, -118.244
       语言     en-US

步骤 6 / 9    模拟国家地区
  [OK] 已按 IP 自动确定为 US
步骤 7 / 9    模拟语言
  [OK] 已按 IP 自动确定为 en-US
步骤 8 / 9    位置定位
  1) 沿用默认     34.0544, -118.244   Los Angeles   来自出口 IP   (默认)
```

最终 `US / en-US / America/Los_Angeles / 34.0544,-118.244` 四项自洽。浏览器内验证：

| 检查项 | 结果 |
|---|---|
| `Intl.DateTimeFormat().resolvedOptions().timeZone` | `America/Los_Angeles` |
| `new Date().getTimezoneOffset()` | `480` |
| `new Date().toString()` | `GMT-0800 (Pacific Standard Time)` |
| `navigator.language` | `en-US` |
| `navigator.geolocation.getCurrentPosition` | `34.0543, -118.2440` |

> 所有菜单都支持 **直接回车 = 采用默认项**（带 `(默认)` 标记的那一项），`0` = 退出。

### 2. 再次启动

创建完成后会在 `<dataRoot>\` 下生成 `<项目名>.lnk`，**双击即启动**，不再进入菜单。

也可以命令行直接启动：

```bat
launcher.bat --launch "项目名"
```

新建、菜单启动和快捷方式启动均在本次启动收到 `READY` 后自动退出启动窗口。浏览器、代理和共享监控继续运行。失败、降级、重复请求或调试时会显示原因并等待按键。可用 `-Debug` 或 `logging.level` 设为 `"debug"` 保留窗口。`resources.autoCloseLauncher` 缺省为 `true`。设为 `false` 后，新建和菜单启动成功时等待回车，快捷方式成功时停留 1 秒。

同一分身正在启动或运行时，重复请求会提示当前状态，不会新开代理。旧分身首次启动会在项目目录生成 `.profile-id`。复制或迁移后，请先关闭原实例，核对 `profile.json` 的 `name` 和 `userDataDir`，后者必须对应 `<dataRoot>\<名称>\profile`，不支持目录联接或符号链接。迁移保留 ID，独立副本仅移除**副本**的 `.profile-id` 以分配新 ID。复制浏览器数据仍会带上原有登录态。

### 3. 改配置

- 单个分身：编辑 `<dataRoot>\<名称>\profile.json`
- 全部默认：编辑 `config.json`
- 系统 / 地区 / 语言预设：编辑 `presets\*.json`（改完下次创建生效）

启动参数依次来自实例、`config.json` 的 `flags.common` 和 `profile.json` 的 `extraFlags`。每项一个开关，普通同名项由分身覆盖全局。功能列表合并去重，同一层的不同值、相反开关和同一功能的启用/禁用冲突会报错。目录、调试端点、UA、语言和窗口参数由启动器管理。升级时请检查以前未生效的 `common`，特别是旧配置里的 `--disable-component-update`。

---

## 二、指纹是怎么对齐的

这里有一个关键事实，先看清楚：

| 项 | 命令行参数能做到 | 实际结果 |
|---|---|---|
| `navigator.userAgent` | ✅ `--user-agent` | 能改 |
| `navigator.language` / `languages` | ✅ `--lang` + `--accept-lang` | 能改（实测有效） |
| `navigator.platform` | ❌ | **永远是本机的 `Win32`** |
| `Sec-CH-UA` / `userAgentData` | ❌ | **永远报 `Windows`** |
| 时区 | ❌ | 无法用参数改 |
| screen / DPR / WebGL / 核心数 | ❌ | 无法用参数改 |

所以"只改 UA"的做法，会让页面看到：

```
UA:       Macintosh / Mac OS X
platform: Win32          ← 自相矛盾
CH:       Windows        ← 自相矛盾
```

这种矛盾比不改 UA 更容易被识别。因此本项目默认 **`cdp.enabled = true`**：

1. 浏览器从空白页启动，启动器核对用户目录与本机监听进程，代理再核对浏览器 PID。
2. 代理连接后进入初始化，等待启动页覆盖命令、脚本注册及导航或刷新成功，启动器收到 `READY` 才显示就绪。这只确认初始化命令成功，页面的最终表现仍需实测。
3. 关闭 CDP 或找不到 Node 时明确显示 `DEGRADED`，只用命令行参数。端点归属不明、代理失败或超时会停止初始化，请关闭该窗口后重试。

### 实测输出（macOS + JP 预设，在本机 Windows 上运行）

```json
{
  "ua":        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) ... Chrome/158.0.8127.88 ...",
  "platform":  "MacIntel",
  "lang":      "ja-JP",
  "langs":     ["ja-JP", "ja"],
  "chBrands":  ["Not.A/Brand/24", "Chromium/158", "Google Chrome/158"],
  "chPlatform":"macOS",
  "tz":        "Asia/Tokyo",
  "offset":    -540,
  "screen":    [1920, 1080, 1920, 1040],
  "dpr":       1,
  "webgl":     ["Google Inc. (Apple)", "ANGLE (Apple, ANGLE Metal Renderer: Apple M2, ...)"],
  "cores":     8,
  "memory":    8,
  "webdriver": false
}
```

新开标签页、跨站跳转后依然保持（agent 会重新下发，因为跨进程导航会建新 renderer）。

### ungoogled-chromium 的特别注意

ungoogled-chromium 原生的 `Sec-CH-UA` 品牌是 `Chromium`，而 UA 字符串写的是 `Chrome/x.y.z`。这两者不一致，是很容易被识别的破绽。

因此 `config.json` 里有一个开关：

```json
"cdp": { "brandName": "Google Chrome" }
```

- `"Google Chrome"`（默认）→ CH 报 `Google Chrome/158`，与 UA 自洽
- `"Chromium"` → 保留 ungoogled 原貌，但 CH 与 UA 会不一致

---

## 三、扩展 · 角标 · 并行

### 3.1 自定义时区

时区在**步骤 4**，两个入口：

| 入口 | 作用 |
|---|---|
| 根据 IP 自动获取 | 查 `ip-api.com`（失败退 `ipwho.is`），一次定下 **时区 + 国家地区 + 语言**，跳过步骤 6/7 |
| 自定义时区 | 25 个常用 IANA 时区（显示 UTC 偏移），或手输任意 IANA 名 |

选择「不覆盖」会保留空时区，后续选择地区不会改变它。随机分身仍使用地区预设的时区。

时区通过 `Emulation.setTimezoneOverride` 下发，渲染引擎层面生效，不是 JS 伪装。

### 3.2 干净扩展模板

默认关闭。将 `extensions.enabled` 设为 `true` 后，按以下方式准备模板。

1. 在「扩展管理 → 打开解压扩展目录」放入可信的扩展包，每个包应有 `<dataRoot>\_template\clean\base\unpacked\<包名>\manifest.json`。路径不能含逗号。`templateName` 控制 `base` 这一层。
2. 在「扩展管理」生成或刷新清单。设 `refreshTemplate: true` 可在每次创建分身前刷新。`sourceProfile` 留空使用上述路径，也可指向含 `unpacked` 的专用目录。旧个人浏览器路径会被忽略。旧模板和已有分身数据不会自动清除。
3. 新分身把创建时的完整清单 ID 存入 `profile.json` 的 `extensionIds`。每次启动只将其中仍可用且通过筛选的包交给 `--load-extension`。改名单无需重建分身，也不会给旧分身追加新包。
4. 各分身共享扩展代码，单独保存状态。更新同一 ID 的代码会影响所有使用它的分身，没有 `key` 的包移动后 ID 可能变化。浏览器版本或策略可能限制命令行加载，请在 `chrome://extensions` 核对。

### 3.3 扩展白名单与工具栏图标

每个分身都可能运行扩展的后台任务和页面内容脚本。为减少常驻开销，建议保持 `extensions.enabled` 为 `false`，需要扩展时只允许必需的包。隐藏图标不会停止扩展运行。

| `extensions` 下的字段 | 默认值 | 作用 |
|---|---|---|
| `allowedExtensions` | `[]` | 省略或留空时沿用旧行为，不额外限制。非空时只加载命中的模板包。 |
| `disabledExtensions` | `[]` | 按扩展 ID 或包目录名排除，优先于白名单。 |
| `pinnedToToolbar` | `true` | 仅在新建分身时请求固定通过筛选的图标，不影响加载，也不覆盖已有偏好。 |

在「扩展管理」查看 ID 和方括号里的包目录名。两份名单都用字符串数组，按完整值匹配，不支持通配符。白名单中由 32 个 `a` 到 `p` 的字母组成的值只匹配实际 ID，防止误选同名目录。名单只管模板包，手动安装的扩展请在浏览器里管理。

例如，把 `allowedExtensions` 设为 `["reader", "translate"]`，把 `disabledExtensions` 设为 `["translate"]`，重启启动器和分身后只会请求加载已有的 `reader` 包。即使 `pinnedToToolbar` 为 `false`，筛选结果也相同。

### 3.4 环境标记角标

**默认关闭**。关闭或省略 `envBadge.enabled` 时，页面和 iframe 都不注册角标脚本，不会为角标访问 DOM、添加监听器或启动定时器。其他 CDP 功能照常工作。

要显示角标，请在开启 CDP 的情况下将 `envBadge.enabled` 设为布尔值 `true`。旧配置中显式开启的设置继续生效。网页可以读取角标中的项目名，`showSystem` 开启时还可读取系统、地区和语言。

```text
┌──────────────────────────────┐
│ fp_tz  windows / JP / ja-JP  │
└──────────────────────────────┘
```

默认配置如下。`position` 可选 `top-left`、`top-right`、`bottom-left` 或 `bottom-right`。

```json
{
  "envBadge": {
    "enabled": false,
    "position": "top-left",
    "opacity": 0.85,
    "fontSize": 13,
    "showSystem": true,
    "useExtension": false
  }
}
```

### 3.4.1 位置定位

步骤 8 决定分身的地理坐标，三条路径：

| 选项 | 来源 |
|---|---|
| 沿用默认 | 时区选了 IP 模式 → 用 IP 经纬度；否则用所选地区的代表城市 |
| 自定义坐标 | 手输 `纬度,经度`，或输入地名自动查询（OpenStreetMap Nominatim） |
| 不覆盖 | 保持浏览器默认行为 |

**实现方式是纯 JavaScript 层伪装**，不同于时区走 CDP：

```js
navigator.geolocation.getCurrentPosition = function getCurrentPosition(success) { ... }
```

选这个方案的原因（实测 Chromium 158 + ungoogled）：

| 方案 | 结果 |
|---|---|
| `Emulation.setGeolocationOverride` 经 session 转发 | ❌ 报 `wasn't found`，需为每页单开 WebSocket |
| CDP override + `Browser.grantPermissions` | ⚠️ 仅对 https/localhost 生效，且授权写入后 `permissions.query` 变 `granted`，新浏览器不该有这状态 |
| **JS 层重写（当前做法）** | ✅ 无需权限、不弹框、http:// 与 about:blank 同样生效、不改动 `permissions` 状态 |

代价与缓解：

- `getCurrentPosition.toString()` 会暴露非原生 —— 已用与 WebGL 补丁相同的 WeakSet + `toString` 代理伪装，输出 `function getCurrentPosition() { [native code] }`
- 每次调用坐标有 ±20m 抖动，避免所有请求返回完全相同的值
- `watchPosition` 每 5 秒回调一次，模拟真实 GPS 漂移

局限：不支持对 `Position` 原型做深度校验的极端检测。按需求定位权重不高，这个精度足够。

### 3.5 主菜单

启动后先进入主菜单：

| 选项 | 作用 |
|---|---|
| 新建分身 | 进入 9 步交互流程 |
| 启动已有分身 | 列出所有分身，选一个启动 |
| 扩展管理 | 查看 / 生成 / 刷新扩展模板 |
| 打开数据目录 | 资源管理器打开 |
| 管理运行中分身 | 第 5 项，列出分身、查看详情、正常关闭或重启 |

### 3.6 并行运行

实测通过：

| 场景 | 结果 |
|---|---|
| 2 个分身在跑 | ✅ 独立窗口、独立 cookie |
| 分身 + 日常使用的正常浏览器 | ✅ 互不影响 |
| 同时访问同一个网站 | ✅ 各自独立会话 |

批量启动有并发上限：同一 `dataRoot` 下最多同时初始化 `resources.maxConcurrentStarts` 个分身（默认 2），超出的排队等待（最长 120 秒，按 Esc 取消），已运行的分身不占名额。空闲管理默认开启提醒：分身连续空闲 `resources.idleTimeoutMinutes` 分钟（默认 30，设 0 关闭）后在 `memory.jsonl` 记录一次 `IDLE_NOTIFY`，**默认绝不自动关闭**；只有显式把 `resources.idleAction` 设为 `"close"` 时，才会对唯一且已最小化的主窗口请求一次正常关闭，不强制退出。判定刻意保守，信号不足时跳过并记录原因。

调试端口优先在 `portBase` 和 `portSpan` 指定的范围内动态预留，耗尽后由系统分配。将 `portBase` 设为 `0` 可直接使用系统分配。若监听 PID 不符或端点校验失败，启动器拒绝挂接。

每个数据根目录共用一个监控进程。默认每 15 秒采样，可设置 `monitor.intervalSeconds`。在仓库根目录运行以下 PowerShell 命令查看分身每次运行的采样数、平均值和峰值，去掉 `-Name` 可查看全部。

```powershell
.\src\profile-stats.ps1 -Name "项目名" | Format-Table Profile, State, Samples, Missing, LastMiB, AvgMiB, PeakMiB, Seconds
```

`<dataRoot>\_runtime\<分身ID>\memory.jsonl` 记录生命周期、进程树和私有驻留内存（Working Set – Private）。合计包含浏览器树和该分身的代理，共享监控器单独记录。缺计数器的样本总量留空，计入 `Missing`。短于采样间隔的峰值可能未捕获。

`config.json` 中的 `logging` 控制分身目录内的 `agent.log`、`memory.jsonl` 和 `_runtime\monitor.log`。分身使用本次启动时的配置，共享日志使用监控器启动时的配置。

- `level` 可选 `debug`、`info`、`warn`、`error`，仅写入所选级别及更严重的诊断。默认 `warn`，正常启动可能没有 `agent.log`。采样、生命周期和空闲事件始终保留，不按级别过滤。
- `maxFileSizeMB` 默认 `5`，每份按 UTF-8 字节数计，1 MB 按 1,048,576 字节计算。`maxFiles` 默认 `3`，每种日志保留当前文件和 `.1`、`.2` 两份归档，`.1` 最新。设为 `1` 时只留当前文件。单条超过上限或文件被占用时可能跳过该条。统计脚本合并现存归档，早期样本轮出后，汇总仅覆盖保留时段。
- `redactUrls` 默认 `true`，隐藏网址。设为 `false` 最多保留 HTTP(S) 协议、主机和端口。错误信息中的定位坐标始终隐藏。既有日志不会被回写脱敏。

### 3.7 生命周期与管理命令

从主菜单第 5 项进入管理子菜单，或在仓库根目录按需运行下面的命令。把 `"项目 A"` 换成实际分身名，名称含空格时保留引号。

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 list
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 status "项目 A"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 stop "项目 A"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 restart "项目 A"
```

| 命令 | 行为 |
|---|---|
| `list` | 列出所有保存的分身、状态、浏览器 PID 和本次运行最近一次私有驻留内存合计（MiB）。缺少数据时显示 `-`。 |
| `status <名称>` | 另显示启动时间（UTC）、调试端口、代理 PID、最近采样时间和最多 5 条近期事件。已关闭的分身可查看退出记录。 |
| `stop <名称>` | 请求主窗口正常关闭，等待浏览器、代理退出并释放登记。已关闭时直接报告 `closed`。 |
| `restart <名称>` | 正常关闭后用原有 `profile.json` 启动，沿用启动器的校验、迁移和并发限制。已关闭时直接启动。关闭超时会停止重启。 |

**关闭前请保存工作。** 若有多个窗口或确认对话框，主窗口关闭后浏览器可能仍在运行。正常关闭等待 10 秒，超时会提示并返回非零退出码。先处理剩余窗口。只有明确执行 `.\src\manage.ps1 stop "项目 A" --force` 才会在正常关闭超时后再次核对身份，强制结束该浏览器主进程，再等待最多 5 秒。此操作可能丢失未保存的数据。菜单和 `restart` 均不会强制结束进程。

每次启动生成新的 `runId`，从 `created` 进入 `starting`。握手成功进入 `ready`，能力受限时为 `degraded`，启动失败记为 `failed`。收到空闲通知后进入 `idle`，恢复活动时回到原来的运行状态。退出经过 `closing` 和 `closed`，在 `memory.jsonl` 中对应 `EXITING` 和 `EXITED`。列表从当前日志和上一个归档的末尾取样，详情会从这两份日志中查找近期事件。长期统计见 3.6。

管理命令按分身 ID 查找 `instance.json`，同时核对 PID 和启动时间。关闭前还会核对运行批次和用户数据目录归属。取得 `instance.lock` 时先回收失效登记（`stale`），不会向复用旧 PID 的进程发送请求。监控器持锁期间由它完成退出登记。若仍在启动或退出，请稍后重试。

---

## 四、⚠ 时区扩展的重大冲突（必读）

「更改 Google Chrome 的时区」这类扩展（示例 ID `cejckpjfigehbeecbbfhangbknpidcnh`）与 CDP 冲突，**而且它自己的实现有严重缺陷**。实测它的输出：

```
Intl.DateTimeFormat().resolvedOptions().timeZone  →  America/Los_Angeles
Date.prototype.getTimezoneOffset()                →  480        (UTC-8，洛杉矶)
new Date().toString()                             →  GMT+0900 (日本標準時)
```

**三个值互相矛盾。** 原因：这个扩展只在 JS 层分别 patch 了 `Intl.DateTimeFormat` 和 `Date.prototype.toString`，没有改底层 `getTimezoneOffset()`。而且它把 `Intl.DateTimeFormat` 的源码改成了：

```js
function (locales, options = {}) { Object.assign(options, { timeZone: Date.prefs[0] }); ... }
```

这种非 `[native code]` 的源码，任何做基础检测的站点都能一眼看穿。

**结论：这个扩展的伪装质量比不做还差。** 建议把模板中对应的 ID 加入 `disabledExtensions`。已有手动安装的扩展请在浏览器里禁用。

如果需要「按 IP 自动匹配时区」的能力，正确做法是让 CDP 承担时区，把 `presets\regions.json` 里的 `timezone` 按实际节点地区配置即可。

---

## 五、屏幕与最大化


本项目的最大化指"最大化启动"，不是 F11 全屏。实现方式：

- `maximized: true` → 使用 `--start-maximized`，**不传** `--window-size`（两者冲突时 window-size 会赢）
- `maximized: false` → 使用 `--window-size` + `--window-position`（Android / Phone 预设用这个，模拟手机窗口）

### 一个必须知道的硬限制

窗口最大化后的物理尺寸**等于本机显示器尺寸**。如果 `screen` 报一个比它更小的值（比如预设 1728×1117，窗口却是 1936×1048），就出现"窗口比屏幕还宽"的矛盾。

程序会做自动收敛：

```
预设屏幕 > 本机屏幕  →  退回本机真实分辨率，DPR 归 1
```

确认页会标注 `(已限制为本机分辨率，避免窗口大于屏幕)`。这是**故意的不伪装**——宁可少改一项，也不制造一眼可见的矛盾。

> 注意这条只对 `maximized: true` 生效。Android / Phone 预设是窗口模式（`maximized: false`），不受此限制，会按预设的小尺寸开窗。

想彻底摆脱这个限制，把 `presets\*.json` 里的 `screen` 改成不超过本机分辨率的常见值。以 1920×1080（Windows，DPR=1）的机器为例：

| 预设 | 建议 screen |
|---|---|
| windows | 1920×1080 @1x（当前值，正好贴合本机） |
| macos | 1440×900 @2x 或 1280×800 @2x |
| linux | 1920×1080 @1x |
| android | 412×915 @2.625x（窗口模式，不受限制） |
| phone | 390×844 @3x（窗口模式，不受限制） |

---

## 六、config.json 说明

### P2-03 配置校验与迁移（未发布）

启动器读取全局配置、启动选中的分身或保存新分身时，会按 [config.schema.json](schemas/config.schema.json) 和 [profile.schema.json](schemas/profile.schema.json) 校验。全局配置必填 `chromeExe`、`dataRoot`，分身必填 `name`、`userDataDir`、`userAgent`、`uiLocale`、`accepted`。

- **停止启动**　JSON 无法解析、缺少必填项、类型或取值不合法、版本超出支持范围时，启动器报错。字段错误会给出路径和期望值。未知字段只警告，`_comment` 开头的字段不提示。
- **首次迁移**　当前为 `"schemaVersion": 1`。缺少版本号或值为整数 `0` 的文件视为 v0。启动时处理 `config.json`，仅在启动相应分身时处理其 `profile.json`。校验通过后，先在同目录备份为 `原文件名.bak-时间戳`（UTC，同名追加序号），再按 Schema 递归补齐缺少的默认值，保留已有的 `false`、`0`、空字符串、数组及自定义字段。临时文件通过复检后才原子替换原文件。失败时停止并保留原文件，请检查目录写权限和文件占用。v1 不重复备份或改写。
- **地区和时区**　美国代码统一为 `US`。迁移时将 `defaults.region` 和分身的 `region` 中的 `USA` 转为 `US`，v1 中的旧别名仅在内存中转换。自定义分身选择「不覆盖」后保存 `"timezone": ""`，CDP 跳过时区覆盖。旧分身已保存的非空时区会保留，如需改回系统时区，请将其置空。
- **仅警告**　新分身记录创建时的 `chromeMajor` 和 `chromeFull`。启动时优先比较主版本，必要时从完整版本提取。与当前浏览器相差至少 **3 个主版本**（升级或降级）时提醒，不改写创建版本。旧分身没有版本记录时跳过比较。语言标签中的地区、分身地区和常用时区表中的国家明显冲突时也会提醒。空时区或未收录的时区不参与时区判断。

### 配置示例

下面的示例带有行尾注释。实际文件使用 JSON，请删除 `//` 注释或改用 `_comment` 字段。

```jsonc
{
  "schemaVersion": 1,
  "chromeExe": "D:\\Ungoogled Chromium\\chrome.exe",
  "dataRoot":  "E:\\Chromium-Separate-Profile",
  "systemOrder": ["windows", "macos", "linux", "android", "phone"],

  "cdp": {
    "enabled": true,          // 关掉就退化为纯命令行（platform/CH/时区/屏幕全部失效）
    "nodeExe": "",            // 留空 = 从 PATH 找 node
    "portBase": 9300,         // 首选调试端口范围起点，0 为系统分配
    "portSpan": 100,
    "startupTimeoutMs": 20000,
    "commandTimeoutMs": 6000,
    "reloadRestoredPages": false,  // 旧版 Chromium 兼容开关，默认不刷新恢复页
    "brandName": "Google Chrome"
  },

  "monitor": { "intervalSeconds": 15 },   // 共享监控采样间隔（秒）

  "resources": {
    "maxConcurrentStarts": 2,     // 批量启动并发上限，超出排队
    "idleTimeoutMinutes": 30,     // 空闲提醒阈值（分钟），0 关闭
    "idleAction": "notify",       // notify 只提醒；close 需显式开启
    "autoCloseLauncher": true     // 启动就绪后自动退出启动窗口
  },

  "logging": {
    "level": "warn",              // debug / info / warn / error
    "maxFileSizeMB": 5,           // 单文件上限，轮转保留
    "maxFiles": 3,                // 含当前文件共 3 份
    "redactUrls": true            // 日志隐藏网址与坐标
  },

  "extensions": {
    "enabled": false,             // 干净扩展模板，默认关闭
    "allowedExtensions": [],      // 白名单，非空时只加载命中包
    "disabledExtensions": [],     // 黑名单，优先于白名单
    "pinnedToToolbar": true       // 仅新建时请求固定图标
  },

  "envBadge": { "enabled": false },  // 环境角标默认关闭

  "defaults": {               // 各步骤的默认项
    "system": "Windows",
    "region": "US",
    "language": "",
    "startPage": "blank",
    "maximized": true
  },

  "flags": {
    "common": [],             // 每次启动都附加的开关
    "optional": {}            // 常用但默认关闭的开关，复制到 common 里启用
  }
}
```

### flags.common 默认开关

| 开关 | 作用 |
|---|---|
| `--no-first-run` | 跳过首次运行向导 |
| `--no-default-browser-check` | 不提示设为默认浏览器 |
| `--disable-sync` | 不同步真实账号 |
| `--disable-background-networking` | 减少后台探测请求 |
| `--force-color-profile=srgb` | `color-gamut` 回答 sRGB，贴近普通 Windows 机 |
| `--disable-blink-features=AutomationControlled` | 确保 `navigator.webdriver === false` |
| `--disable-features=PrivacySandboxSettings4,ChromeWhatsNewUI` | 去掉多余提示 |

### flags.optional 里备着的（想开就搬进 common）

| 组 | 内容 | 说明 |
|---|---|---|
| `webrtc_no_leak` | `--force-webrtc-ip-handling-policy=disable_non_proxied_udp` | 防 WebRTC 绕过代理暴露真实 IP。走软路由时通常不需要，但无害 |
| `no_tracking` | `--disable-domain-reliability` 等 4 项 | 关掉更多后台请求 |
| `fake_media` | `--use-fake-device-for-media-stream` | 伪装无摄像头/麦克风 |
| `touch` | `--touch-events=enabled` 等 | 配合手机 UA 才有意义，取值随版本变，需实测 |
| `devtools_friendly` | `--auto-open-devtools-for-tabs` | 调试用 |

### 明确标注为高风险的（不建议开）

| 开关 | 为什么 |
|---|---|
| `--disable-3d-apis` | 关 WebGL，等于自报低端设备 |
| `--disable-gpu` | 软件渲染，WebGL 变 SwiftShader，是典型机器人特征 |
| `--disable-features=UserAgentClientHint` | 隐藏 CH。2026 年的正常 Chromium 不会没有 CH，反成异常 |
| `--incognito` | 无痕模式，退出即清，无法保持登录 |

---

## 七、已知边界

这些是**诚实地做不到**的，不要把项目当成万能：

1. **canvas 指纹** — 未做噪声注入。同一台机器上所有分身 canvas 结果一致，如果站点拿 canvas 哈希做关联，这是漏洞。
2. **字体列表** — 报的是本机真实字体。macOS 预设却列出 Windows 字体，细心检测能发现。
3. **音频指纹（AudioContext）** — 未处理，同机一致。
4. **TCP / TLS 指纹** — 完全由网络栈决定，CDP 改不了。
5. **`navigator.userAgentData` 在高版本可能要求 HTTPS 才返回 high-entropy**，已实测本地可用。
6. **CDP 端口是本地明文监听的** — 同一台机器上的其它进程可以连上去。单人使用问题不大，多用户共用一台机器要注意。
7. **时区覆盖不等于"真的在东京"** — 站点真正的判据是「时区 ↔ IP 归属」是否自洽。出口 IP 由软路由 / 代理节点决定，需确保每个分身所用节点与所选地区匹配。
8. **每个分身都是完整的 Chromium 进程组加一个 Node 代理** — 这是独立用户数据目录换来的隔离代价，内存随分身数近似线性增长。用 3.6 的监控与 `profile-stats.ps1` 实测每分身私有驻留内存，再决定同时开几个；批量启动限流与空闲提醒只能削峰和回收闲置，不能消除单实例基础成本。
9. **定位是 JS 层伪装** — 不改变 `navigator.permissions` 状态，也不影响浏览器底层的定位实现。做深度原型校验的站点可以识破，按需求定位权重不高，这个精度已够用。

---

## 八、排错

**分身启动后指纹没变**

1. 确认 `cdp.enabled` 开启且 Node.js 提供内置 `WebSocket`（建议 Node.js 22 或更高）。查看启动器显示的状态与错误。
2. 查看 `<dataRoot>\_runtime\<分身ID>\agent.log` 和运行期间的 `instance.json`。需要完整握手阶段时，将 `logging.level` 设为 `"info"` 后重新启动分身。若未进入 `CONNECTED`，检查浏览器启动、端口归属与 Node 环境。若停在 `INITIALIZING`，检查启动页和命令错误。握手默认总超时 20 秒，单个命令默认 6 秒。

**报错「项目已存在」**
按设计拒绝重名。换个名字，或先手动删除 `<dataRoot>\<名称>` 目录。

**提示找不到 node.exe**
安装 Node.js，或在 `config.json` 的 `cdp.nodeExe` 写绝对路径。

**中文乱码**
`src\fingerprint.ps1` 必须保持 UTF-8 **with BOM**。用 VS Code 保存时选 "UTF-8 with BOM"。`launcher.bat` 只用 ASCII，不要往里加中文。

**启动时提示排队等待**
同时初始化的分身已达 `resources.maxConcurrentStarts`（默认 2）。等前面的分身就绪会自动继续，按 Esc 可取消本次启动；调大该值会抬高批量启动的内存峰值。

**找不到 agent.log**
`logging.level` 默认 `warn`，正常启动不写诊断日志。排查时改成 `"info"` 或 `"debug"` 后重新启动分身。

**收到空闲提醒 / 分身被请求关闭**
默认 `idleAction` 为 `notify`，只在 `memory.jsonl` 记录 `IDLE_NOTIFY`，不会关浏览器。若分身被请求关闭，说明配置里显式设了 `"close"`；改回 `notify` 或把 `idleTimeoutMinutes` 设为 0 即可。

**想恢复成纯命令行模式**
`"cdp": { "enabled": false }`。此时 UA 和语言仍然生效，但 platform / CH / 时区 / 屏幕会回到真实值——对于「系统选了 macOS」的分身，这会立刻产生矛盾，只建议在「系统选 Windows」时这样用。

---

## 九、设计取舍记录

- **不内置 `--proxy-server`**：适合代理部署在网关层（如软路由）的网络环境，浏览器侧无需也不应再设。若代理配置在浏览器侧，可在 `profile.json` 的 `extraFlags` 中加入。
- **时区选择**由向导第 4 步决定。地区预设为随机分身提供时区，也用于菜单推荐。
- **同名拒绝而不是覆盖**：避免误操作把已有登录态删掉。
- **每个分身独立 `.lnk`**：满足"双击就能启动"的要求，`WindowStyle = 7` 让黑框不闪。
- **不用 `--single-process` / `--no-sandbox` 省内存**：前者破坏多进程故障隔离，后者降低浏览器安全性；资源优化走限流、空闲回收与 CDP 精简，不动安全边界。
- **空闲默认只提醒不关闭、角标默认关闭**：自动关浏览器可能丢未保存数据，角标会把项目名暴露给网页；两者都改为显式开启才生效。
- **最大化而非全屏**：最大化更接近日常使用，也不会隐藏地址栏导致行为异常。

## 联系方式

问题与反馈可通过 Telegram 双向机器人联系：[@Drzo_Talk_Bot](https://t.me/Drzo_Talk_Bot)
（消息会转发给我本人；请勿发送密码、Token 等敏感信息。回复不保证时效。）

## 免责声明

本项目与 Google、Chromium 及 ungoogled-chromium 项目无任何关联。指纹隔离与多环境启动仅供个人学习与研究，请勿用于违反网站服务条款或当地法律的用途；使用风险自负，作者不对账号、数据损失负责。

## 许可

[MITNC-1.1](LICENSE)（MIT + No Capture License，source-available，非 OSI 开源许可）。
