# 更新日志

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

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
