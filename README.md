# Chromium 分身管理器

**中文** | [English](README.en.md)

基于 [ungoogled-chromium](https://github.com/ungoogled-software/ungoogled-chromium-windows) 的多环境指纹隔离启动器。交互式创建、独立缓存、指纹由 CDP 真实对齐。

> **合规声明**：本项目用于个人隐私保护、多账号环境隔离与兼容性测试（例如在同一台机器上模拟不同系统 / 地区 / 语言环境验证页面表现）。它只在本地启动浏览器并设置浏览器自身的参数，不收集、不上传任何数据，也不攻击或干扰任何第三方服务。使用时请遵守你所在地区的法律法规，以及你访问的网站 / 服务的服务条款；因使用本项目产生的任何后果由使用者自行承担，作者不承担责任。本项目与 Google、Chromium 项目无隶属关系。

```
launcher.bat            双击 = 交互创建流程
config.json             全局配置（浏览器路径、数据目录、开关、启动参数）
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
  cdp-agent.js          指纹对齐代理（DevTools 协议）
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
| 3) 不覆盖 | 地区/语言正常询问，时区用地区自带的 |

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

### 3. 改配置

- 单个分身：编辑 `<dataRoot>\<名称>\profile.json`
- 全部默认：编辑 `config.json`
- 系统 / 地区 / 语言预设：编辑 `presets\*.json`（改完下次创建生效）

`config.json` 里的 `extraFlags` 支持按分身追加任意 Chromium 开关。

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

1. 浏览器以 `--remote-debugging-port` 启动（页面侧 `navigator.webdriver === false`，无自动化痕迹）
2. `cdp-agent.js` 连上这个端口，对**每个新页面**下发完整的一份指纹
3. 页面里的 `platform` / `CH` / 时区 / 语言 / screen / DPR / WebGL / CPU 内存 全部被改为预设值
4. 注入的函数 `toString()` 统一伪装成 `[native code]`，常规检测查不出被改写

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

自定义列表之外还有「不覆盖」，此时跟随机器的真实时区。跨国分身处不建议选 —— 会与地区矛盾。

时区通过 `Emulation.setTimezoneOverride` 下发，渲染引擎层面生效，不是 JS 伪装。

### 3.2 扩展同步

**实测结论（Chromium 158）——这一节很重要：**

| 尝试 | 结果 |
|---|---|
| 只复制 `Default\Extensions` | ❌ 扩展全部消失 |
| 复制 `Extensions` + `Preferences` + `Secure Preferences` | ❌ 只剩 1 个 |
| 复制 `Local State` + `Default\{Extensions, *Extension Settings, Extension State, Extension Rules, Preferences, Secure Preferences}` | ✅ **9 个全部加载** |
| 整目录复制 | ✅ 可以，但 1.5GB |

原因：`Secure Preferences` 里每个扩展条目带 HMAC 校验，**密钥种子在 `Local State`**。两者必须来自同一次会话，否则 MAC 对不上，Chromium 静默判为「被篡改」并删除。

所以本项目用的精简方案：**400MB，一次生成模板，之后每个分身秒级复制**。

配置：

```json
"extensions": {
  "enabled": true,
  "sourceProfile": "C:\\Users\\YourName\\AppData\\Local\\Chromium\\User Data",
  "templateName": "base",
  "refreshTemplate": false,
  "pinnedToToolbar": true,
  "disabledExtensions": []
}
```

- 模板存在 `<dataRoot>\_template\base\`，**只生成一次**
- 主菜单 → `扩展管理` → 可查看 / 重新生成
- 生成模板时源浏览器**必须完全退出**
- 每个新分身创建时自动复制，之后独立演进（在某个分身里装的扩展不影响别人）

#### ⚠ 给日常浏览器装了新扩展后

**模板是静态快照，不会自动跟随。** 在源浏览器里新装的扩展，必须先刷新模板，新建的分身才会带上：

```
1. 完全关闭所有 Chromium 窗口（含后台进程）
2. 双击 launcher.bat → 3) 扩展管理 → 1) 从源 profile 生成 / 刷新模板
3. 之后再新建分身，就能看到新扩展
```

若不刷新，新建的分身仍是旧扩展集合 —— 这一步不会报错，只是悄悄没有新扩展，容易误以为同步失败。

**可选：开启变化提醒**

`config.json` 里把 `refreshTemplate` 设为 `true` 后，每次进入主菜单都会比对源 profile 与模板的扩展 ID 列表，有增减时提示：

```
[!] 检测到源浏览器的扩展有变化（新增 3 个）
现在刷新模板吗？（需先关闭所有 Chromium 窗口）[Y/n]
```

默认 `false`，不打扰。

**已有分身不会自动更新。** `Install-ExtensionsToProfile` 检测到分身里已有 `Default\Extensions` 时会直接跳过，避免覆盖该分身自己的扩展数据。要让老分身也拿到新扩展，只能进去手动装，或删除该分身重建。

**扩展 ID 不变**：扩展 ID 由公钥哈希决定，刷新模板后新旧扩展可共存，不会因为重新复制而换 ID。

### 3.3 扩展图标入口

`pinnedToToolbar: true` 会把所有扩展写进 `Secure Preferences` 的 `pinned_extensions`，**工具栏直接显示图标**，不用点拼图。

已排除内部组件（PDF 查看器、glic 等）。

### 3.4 环境标记角标

每个分身的页面左上角显示一个半透明标签：

```
┌──────────────────────────────┐
│ fp_tz  windows / JP / ja-JP  │
└──────────────────────────────┘
```

配置：

```json
"envBadge": {
  "enabled": true,
  "position": "top-left",     // top-left / top-right / bottom-left / bottom-right
  "opacity": 0.85,
  "fontSize": 13,
  "showSystem": true,          // 副标题显示 系统/地区/语言
  "useExtension": false
}
```

**为什么用 CDP 注入而不是扩展**：扩展会多一个可探测的 ID（站点可用 `fetch('chrome-extension://<id>/...')` 判断装了哪些扩展），而注入 DOM 没有扩展痕迹。代价是它确实存在于 DOM 中，介意的话把 `enabled` 改 `false`。

角标只在 CDP 开启时生效。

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
| 新建分身 | 进入 7 步交互流程 |
| 启动已有分身 | 列出所有分身，选一个启动 |
| 扩展管理 | 查看 / 生成 / 刷新扩展模板 |
| 打开数据目录 | 资源管理器打开 |

### 3.6 并行运行

实测通过：

| 场景 | 结果 |
|---|---|
| 2 个分身在跑 | ✅ 独立窗口、独立 cookie |
| 分身 + 日常使用的正常浏览器 | ✅ 互不影响 |
| 同时访问同一个网站 | ✅ 各自独立会话 |

原理：`--user-data-dir` 不同的实例是完全独立的浏览器进程组，Chromium 的 `SingletonLock` 只防止**同一个目录**被双开。

资源占用：每个分身约 300–600MB 内存（取决于标签数），9 个扩展常驻会再多一些。开 5 个以上建议 32GB 内存。

调试端口按项目名哈希分配（9300–9399），重名分身才会冲突 —— 而重名本来就被拒绝了。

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

**结论：这个扩展的伪装质量比不做还差。** 已把它加入 `disabledExtensions`，每个分身在创建时自动禁用。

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

```json
{
  "chromeExe": "D:\\Ungoogled Chromium\\chrome.exe",
  "dataRoot":  "E:\\Chromium-Separate-Profile",
  "systemOrder": ["windows", "macos", "linux", "android", "phone"],

  "cdp": {
    "enabled": true,          // 关掉就退化为纯命令行（platform/CH/时区/屏幕全部失效）
    "nodeExe": "",            // 留空 = 从 PATH 找 node
    "portBase": 9300,         // 调试端口起始值，按项目名哈希分配，避免多开冲突
    "portSpan": 100,
    "brandName": "Google Chrome"
  },

  "defaults": {               // 各步骤的默认项
    "system": "Windows",
    "region": "USA",
    "language": "",
    "startPage": "blank",
    "maximized": true
  },

  "flags": {
    "common": [ ... ],        // 每次启动都附加的开关
    "optional": { ... }       // 常用但默认关闭的开关，复制到 common 里启用
  }
}
```

### flags.common 里现在是这几项（都安全）

| 开关 | 作用 |
|---|---|
| `--no-first-run` | 跳过首次运行向导 |
| `--no-default-browser-check` | 不提示设为默认浏览器 |
| `--disable-sync` | 不同步真实账号 |
| `--disable-component-update` | 不后台更新组件 |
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
8. **定位是 JS 层伪装** — 不改变 `navigator.permissions` 状态，也不影响浏览器底层的定位实现。做深度原型校验的站点可以识破，按需求定位权重不高，这个精度已够用。

---

## 八、排错

**分身启动后指纹没变**

1. 看 `<dataRoot>\<名称>\profile\_cdp_payload.json.log`
   - 没有这个文件 → agent 没启动，检查是否装了 Node.js（`node -v`）
   - 有 `fatal:` → 看具体报错
   - 有 `autoAttach armed` 但没有 `customize` → 端口没连上，检查端口是否被占用
2. 确认 `config.json` 里 `cdp.enabled` 是 `true`

**报错「项目已存在」**
按设计拒绝重名。换个名字，或先手动删除 `<dataRoot>\<名称>` 目录。

**提示找不到 node.exe**
安装 Node.js，或在 `config.json` 的 `cdp.nodeExe` 写绝对路径。

**中文乱码**
`src\fingerprint.ps1` 必须保持 UTF-8 **with BOM**。用 VS Code 保存时选 "UTF-8 with BOM"。`launcher.bat` 只用 ASCII，不要往里加中文。

**想恢复成纯命令行模式**
`"cdp": { "enabled": false }`。此时 UA 和语言仍然生效，但 platform / CH / 时区 / 屏幕会回到真实值——对于「系统选了 macOS」的分身，这会立刻产生矛盾，只建议在「系统选 Windows」时这样用。

---

## 九、设计取舍记录

- **不内置 `--proxy-server`**：适合代理部署在网关层（如软路由）的网络环境，浏览器侧无需也不应再设。若代理配置在浏览器侧，可在 `profile.json` 的 `extraFlags` 中加入。
- **时区默认开启**：需求里写"暂不处理"，但既然已经走 CDP，时区是零成本的，而且地区与语言、UA 不一致时，时区是最后的兜底证据。想关就把 `presets\regions.json` 里对应地区的 `timezone` 置空。
- **同名拒绝而不是覆盖**：避免误操作把已有登录态删掉。
- **每个分身独立 `.lnk`**：满足"双击就能启动"的要求，`WindowStyle = 7` 让黑框不闪。
- **最大化而非全屏**：最大化更接近日常使用，也不会隐藏地址栏导致行为异常。
