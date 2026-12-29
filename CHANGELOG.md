# 更新日志

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [未发布]

### 新增

- **P2-03a** 为 `config.json` 和 `profile.json` 新增 JSON Schema。启动器在载入配置和保存新分身前检查必填项、类型、范围和枚举，错误时停止并提示字段路径和期望值。未知字段只警告，`_comment` 开头的注释不提示。v1 文件缺少可选项时沿用代码默认值。
- **P2-03b** 启动时将缺少 `schemaVersion` 或值为 `0` 的全局配置和选中的分身迁移到 v1。先生成同目录 `.bak-<时间戳>` 备份，再补齐 Schema 默认值，复检后原子替换。备份不覆盖，失败保留原文件。拒绝不受支持的版本。
- **P2-03b** 创建时记录浏览器版本。与当前浏览器相差至少 3 个主版本，或语言、地区、已知时区明显冲突时，发出警告并继续启动。
- **P2-05a** 新增无浏览器测试入口 `tests\run-all-windows.ps1`，依次运行四个套件，汇总通过、失败、跳过数和失败清单。可用 `-Only isolation` 单跑隔离套件。新增双分身存储与 ID、目录复制、迁移幂等、校验拦截、目录写入被拒和迁移锁超时测试，Node 与 Windows 共用路径及汇总用例。
- **P2-05b** 新增真实 Chromium 浏览器环境矩阵。`tests\browser-matrix-windows.ps1` 在临时分身中通过 CDP 验证 UA、语言、时区覆盖与不覆盖、地理位置、环境角标、扩展 allowlist、恢复标签页不重复刷新和新标签页初始化去重，并输出可粘贴的版本记录。`run-all-windows.ps1` 默认包含 browser 套件，找不到配置中的浏览器时记录跳过。Node 测试覆盖矩阵比对与版本记录格式化。
- **P2-04a** 在原有 `instance.lock` 和 `instance.json` 上统一实例生命周期（`created`、`starting`、`ready`、`degraded`、`idle`、`closing`、`closed`、`failed`）。`memory.jsonl` 记录迁移前后状态和原因，非法迁移记为 `INVALID_TRANSITION` 并报错。空闲通知后恢复活动会回到原有就绪或降级状态。接管实例锁时核对 PID 和启动时间，回收已失效的启动中或就绪登记并记录 `stale`。退出后仍清除活动登记。新增无浏览器 Windows 套件，可用 `tests\run-all-windows.ps1 -Only lifecycle` 单跑。
- **P2-04b** 新增 `src\manage.ps1` 的 `list`、`status`、`stop`、`restart` 命令和主菜单第 5 项「管理运行中分身」。支持查看本次内存采样与最近事件，回收失效登记，按 PID、启动时间、运行批次和数据目录核对关闭目标。正常关闭等待 10 秒，只有 `stop <名称> --force` 才可在超时后强制退出。重启沿用保存的配置，关闭超时不启动新实例。补充 Node 纯逻辑与 Windows 无浏览器回归测试。

### 修复

- **P2-03b** 美国地区代码统一为 `US`，兼容旧配置和分身中的 `USA`。自定义分身选择「不覆盖」后保留系统时区，随机分身仍使用地区时区。

## [2.3.0] - 2026-12-28

### 修复

- **P0-01** 启动器按实例、`flags.common`、`extraFlags` 顺序合并开关，去重并拒绝冲突或覆盖实例归属参数。默认配置移除了 `--disable-component-update`，升级时请检查旧配置中此前未生效的全局开关。
- **P0-02** 分身新增独立 ID、目录校验、运行锁与实例记录。重复启动会报告状态，复制或迁移后的目录、名称及 ID 不符时会停止。
- **P0-03** 动态预留回环端口，首选范围耗尽后使用系统端口。核对用户目录、监听进程和 WebSocket 对端的浏览器 PID，校验失败时拒绝挂接。
- **P0-04** 代理逐阶段回报状态，启动器收到 `READY` 才显示就绪。初始化失败或超时会取消本次代理，纯命令行模式标记为 `DEGRADED`。
- **P1-01** CDP 自动挂载与启动时补挂共用按 Target 去重的初始化流程。重复会话不会重复注册脚本，断开重挂后可重新初始化。启动时脚本注册、调试器放行或必要页面操作失败均不会上报 `READY`。
- **P1-04** 连接断开、会话分离或目标销毁时取消相关命令并释放计时器。单目标初始化总时限为 `commandTimeoutMs` 的 3 倍，启动截止时间仍有效。每个连接最多等待 256 条命令，其中 16 个名额预留给调试器放行。普通命令超限时拒绝发送，放行名额也耗尽时断开代理以解除暂停。定位监听支持取消首次回调、离页清理和缓存页恢复，角标不再无限轮询。

### 新增

- **P0-05** 每个数据根目录共用一个监控进程，默认每 15 秒采集分身进程树与私有驻留内存。运行历史保存在 `_runtime\<分身ID>\memory.jsonl`，使用 `src\profile-stats.ps1` 查看汇总。
- **P1-05** 同一 `dataRoot` 下的启动器共用 `resources.maxConcurrentStarts` 个启动名额（默认 2）。超额时显示排队提示，按 Esc 可取消，等待 120 秒后超时。初始化结束即释放名额，不限制已运行的分身数。
- **P1-06** `resources.idleTimeoutMinutes` 默认 30，设为 0 关闭。监控器仅在分身持续不在前台、会话无新输入、进程树及渲染和网络活动计数保持不变时判为空闲。默认 `resources.idleAction` 为 `notify`，每段空闲仅在分身的 `memory.jsonl` 记录一次 `IDLE_NOTIFY`。信号不足会重置计时并记录 `IDLE_SKIPPED` 和原因。显式设为 `close` 时，仅在复核归属和活动后对唯一且最小化的主窗口请求一次正常关闭（`IDLE_CLOSE_REQUESTED`），不强制退出。空闲配置按分身启动时的值生效。
- **P1-07** 新增模板扩展白名单 `extensions.allowedExtensions`。缺省或 `[]` 时沿用旧行为，非空时仅加载命中的分身已有模板包。`disabledExtensions` 优先，`pinnedToToolbar` 仅控制新建时的初始固定列表。

### 变更

- **P0-06** 扩展模板改为专用解压包清单，不再复制个人浏览器状态。禁用列表与工具栏固定分开处理。旧模板不会自动导入或删除，请按 README 3.2 准备扩展包。
- **P1-02** 默认不刷新页面。启动 URL 仅用于启动快照中唯一且复核后仍为空白的主页面。新标签和 iframe 不会被代理导航或刷新。旧版 Chromium 如需兼容，可设置 `cdp.reloadRestoredPages: true`，仅允许刷新启动时未暂停且地址未变的 HTTP(S) 恢复页，默认关闭。
- **P1-03** 移除无事件消费者的 `Network.enable` 和 `Page.enable`。仅保留 `Target.setAutoAttach`，用挂载事件初始化页面和 iframe，用分离事件回收会话。旧协议不支持类型过滤时在代理侧筛选，其他目标仅在等待调试器时放行。
- **P1-08** `envBadge.enabled` 默认改为 `false`。关闭时页面和 iframe 不注册角标脚本，无角标 DOM、监听器或定时器开销。旧配置中显式设为 `true` 且 CDP 开启时继续显示。
- **P1-09** `resources.autoCloseLauncher` 默认为 `true`，旧配置同样生效。本次启动就绪后自动退出启动窗口。失败、降级、重复请求和调试时保留窗口并显示原因。显式设为 `false` 恢复原有等待方式。
- **P1-10** `logging` 默认仅记录 `warn` 及以上诊断，隐藏网址和定位坐标。`agent.log`、`monitor.log` 和 `memory.jsonl` 分别按大小轮转，默认单份 5 MB、含当前文件共 3 份。代理自行轮转，日志写入失败不中断代理。内存与空闲事件独立于诊断级别，离线统计合并保留的归档。

## [2.1.0] - 2026-12-13

### 新增

- **时区步骤提前至步骤 4**，作为地区 / 语言 / 时区的统一分叉点
- **按 IP 自动获取时区**：查询 `ip-api.com`（失败回退 `ipwho.is`），一次确定时区、国家地区、语言，并自动跳过步骤 6 / 7
- **自定义时区**：25 个常用 IANA 时区（显示 UTC 偏移），支持手输任意 IANA 名
- **扩展同步**：从指定 profile 复制扩展，实测需同时复制 8 项内容（详见 README 3.2）
- **扩展固定到工具栏**：写入 `pinned_extensions`
- **扩展禁用列表**：`disabledExtensions`，用于排除与 CDP 冲突的扩展
- **环境标记角标**：页面左上角显示项目名，CDP 注入实现，不产生扩展 ID
- **主菜单**：新建 / 启动已有 / 扩展管理 / 打开数据目录
- 使用 `maximized` 替代 `fullscreen`，改为最大化启动

### 修复

- `Page.addScriptToEvaluateOnNewDocument` 只对新文档生效，导致空白页漏出真实 GPU —— 现在会 reload 一次
- 跨进程导航会重建 renderer，`navigator.platform` 悄悄变回真实值 —— 现在每次 attach 都重发 overrides
- 对非页面目标（service_worker / browser_ui）调用 `Page.reload` 产生大量报错
- 最大化与 `--window-size` 冲突，导致窗口未最大化
- 预设屏幕大于本机屏幕时，"窗口比屏幕还宽"的破绽 —— 现在自动收敛为本机分辨率
- PowerShell 5.1 的 `Set-Content -Encoding UTF8` 写入 BOM，导致 Node `JSON.parse` 失败

### 已知限制

- canvas / AudioContext 指纹未做处理，同机分身一致
- 字体列表为本机真实值
- 时区覆盖不改变 TCP / TLS 指纹

## [2.0.0] - 2026-12-12

### 变更

- 架构改为**以 CDP 为主**：命令行参数仅作首屏兜底，指纹由 DevTools 协议下发
- 配置文件外部化：`config.json` + `presets\*.json`
- 支持自定义预设，无需改动脚本

## [1.0.0] - 2026-12-12

### 新增

- 初版：基于 `--user-agent` / `--lang` / `--user-data-dir` 的多环境启动器
- 交互式 7 步创建流程
- 每个分身生成独立 `.lnk` 快捷方式
