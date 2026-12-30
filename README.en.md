# Chromium Separate Profile Manager

<p align="center"><a href="README.md">简体中文</a> | <strong>English</strong></p>


A multi-environment fingerprint-isolation launcher based on [ungoogled-chromium](https://github.com/ungoogled-software/ungoogled-chromium-windows). Interactive creation, isolated caches, and fingerprints genuinely aligned via CDP.

**Current version v2.3.0** (2026-12-28): a resource-optimization and isolation-hardening round on top of v2.1 — global launch flags actually applied, instance registry and run locks, dynamic debug ports with ownership checks, CDP agent READY handshake, per-profile memory monitoring, clean extension templates; CDP init dedupe, no unconditional page reload, on-demand subscriptions, unified state cleanup, batch-start throttling, idle notification, extension allowlist, environment badge off by default, launcher auto-exit, and log levels/rotation/redaction. See [CHANGELOG.md](CHANGELOG.md).

> **Compliance statement**: This project is intended for personal privacy protection, multi-account environment isolation, and compatibility testing (for example, simulating different operating system / region / language environments on a single machine to verify how a page behaves). It only launches the browser locally and sets the browser's own parameters; it does not collect or upload any data, and it does not attack or interfere with any third-party service. When using it, please comply with the laws and regulations of your region, as well as the terms of service of the websites / services you visit. Any consequences arising from the use of this project are borne solely by the user; the author accepts no responsibility. This project is not affiliated with Google or the Chromium project.

```
launcher.bat            Double-click = interactive creation flow
config.json             Global config (browser path, data directory, toggles, launch flags)
schemas\                JSON Schemas for global and profile settings
presets\
  windows.json          OS preset: UA template / platform / CH / screen / WebGL / hardware
  macos.json
  linux.json
  android.json
  phone.json
  regions.json          Regions: language / Accept-Language / timezone
  languages.json        Language menu
src\
  fingerprint.ps1       Main program (interactive flow + flag assembly)
  config-validation.ps1 Validation and startup warnings
  config-migration.ps1  v0 backups and migration
  chrome-args.ps1       Flag merging and validation
  instance.ps1          Directory, lock, port and instance checks
  lifecycle.ps1         State transitions, events and stale record cleanup
  manage.ps1            List, inspect, stop and restart profiles
  extensions.ps1        Clean extension templates
  monitor.ps1           Shared process tree and memory sampling
  logging.ps1 / .js     Launcher, monitor and agent log levels, redaction and rotation
  profile-stats.ps1     Per-run statistics
  cdp-agent.js          Fingerprint alignment agent (DevTools protocol)
tests\
  cdp-agent.test.js     CDP agent mock regression tests (node --test)
  cdp-lifecycle.test.js Lifecycle and state-cleanup tests
  config-schema.test.js Schema and migration defaults tests
  config-validation-windows.ps1  Validation, migration and consistency tests
  logging.test.js       Log rotation and redaction tests
  mock-browser.cjs      Mock browser endpoint
  p0-windows.ps1        Windows no-browser regression script
  p1-resources-windows.ps1 Resource throttling and idle-policy regression script
  isolation-windows.ps1 Storage isolation, migration, and write-denial regression script
  lifecycle-windows.ps1 Browser-free lifecycle and management tests
  lifecycle.test.js / management.test.js State machine and command logic tests
  browser-matrix-windows.ps1 Real Chromium environment matrix (Windows)
  browser-matrix-client.cjs / browser-matrix-server.cjs Real-browser client and local test page
  browser-matrix-logic.cjs / browser-matrix.test.js Pure assertions and Linux tests
```

---

## Tests

### Run every suite with one command

From the repository root, use Windows PowerShell 5.1 or PowerShell 7:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all-windows.ps1
```

The entry point runs `p0`, `p1-resources`, `config-validation`, `isolation`, `lifecycle` and `browser` in that order, then prints pass, failure and skip totals with a failure list. The `lifecycle` suite tests transitions, queries, shutdown and restart with temporary records and stub processes. It needs no browser. Use `-Only` to run a single suite.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all-windows.ps1 -Only lifecycle
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run-all-windows.ps1 -Only browser
```

### Real-browser environment matrix

The `browser` suite reads `chromeExe` from `config.json`, creates a uniquely named temporary profile and local test page under `%TEMP%`, and starts real Chromium with the CDP agent. It never reads or modifies `config.json`'s `dataRoot`. Temporary browser processes, extensions, and directories are cleaned up on exit. If the browser file is missing or Node.js is unavailable, the suite prints `[SKIP] browser` with the reason and does not count it as a failure.

Prerequisites are:

- Windows PowerShell 5.1 or PowerShell 7.
- `config.json` `chromeExe` points to a runnable Chromium or Chrome executable.
- Node.js 22 or newer, because the CDP agent uses the built-in WebSocket implementation.
- Permission to create files in the system temporary directory and use loopback HTTP and CDP ports.

The matrix prints measured values for UA/profile consistency, `navigator.language` and `navigator.languages`, timezone override and no-override behavior, configured geolocation, the default-off and explicit-on environment badge, extension allowlist selection, one-time new-tab initialization, and restored-tab refresh count. Typical output looks like this:

```text
[PASS] UA/profile 一致: actual="..." expected="..."
[PASS] 时区: actual="America/Los_Angeles" expected="America/Los_Angeles"
[PASS] 扩展 allowlist 命中: actual=true expected=true
[PASS] 恢复标签页请求次数（无重复刷新）: actual=2 expected=2
BROWSER_MATRIX version=158/158.0.8123.12 date=2026-12-29 results=ua=PASS,language=PASS,...
矩阵汇总：通过 12，失败 0，总计 12
```

Paste the version line into a compatibility table and retain both the full and major browser versions:

| Date | Chrome major | Chrome full version | UA | Language | Timezone override / no override | Geolocation | Badge | Extension allowlist | Restored page / new tab | Result |
|---|---:|---|---|---|---|---|---|---|---|---|
| YYYY-MM-DD | 158 | 158.0.8123.12 | PASS | PASS | PASS / PASS | PASS | PASS | PASS | PASS / PASS | Pass |

Linux or CI can run the pure logic and existing regression tests without a browser:

```bash
node --test tests/*.test.js
```

---

## 1. Usage

### 1. Creating a profile

Double-click `launcher.bat` to enter the main menu, choose "New Profile" (新建分身), and go through 9 steps:

| Step | Item | Notes |
|---|---|---|
| 1 | Project name | Cache lives at `<dataRoot>\<name>\profile`; duplicate names are rejected |
| 2 | Profile mode | Custom / Random |
| 3 | Simulated OS | Windows / macOS / Linux / Android / Phone |
| **4** | **Simulated timezone** | **The key branch point — see below** |
| 5 | User-Agent | Auto-generated from the OS (major version auto-aligned with the real Chromium), or paste your own |
| 6 | Country / region | Determined automatically and skipped in IP mode |
| 7 | Language | Determined automatically and skipped in IP mode |
| 8 | Geolocation | Coordinates; defaults to following the IP or the region's representative city |
| 9 | Default start page | Blank page / custom URL |

### Why step 4 (timezone) was moved earlier

Timezone, region, language, and coordinates are the same set of evidence that anti-fraud systems cross-check. If timezone came last, the region/language chosen earlier would have no chance to be corrected, easily producing contradictions like "JP region + ja-JP language + Los Angeles timezone + Tokyo coordinates".

So timezone is moved up to step 4, where it acts as the branch point:

```
Step 4 / 9    Simulated timezone
  1) Auto-detect from IP   Looks up the egress IP and sets timezone + country/region
                           + language + coordinates in one go (easiest, most consistent)
  2) Custom timezone       Pick from the list, or type an IANA name manually
  3) Don't override        Follow the machine's real timezone
```

| Choice | What happens next |
|---|---|
| **1) Auto-detect from IP** | Prints IP / location / timezone / coordinates / language → **steps 6 and 7 are determined automatically and skipped**; step 8 defaults to the IP coordinates |
| 2) Custom timezone | Pick from the list or type one in (25 common IANA timezones, each showing its UTC offset) → **step 6 pre-selects the region matching that timezone as the default**; step 8 offers that country's representative-city coordinates |
| 3) Don't override | Choose the region and language as usual and keep the system timezone |

Tested example (egress IP located in Los Angeles, USA):

```
Step 4 / 9    Simulated timezone
  Selected: Auto-detect from IP

  [OK] Egress IP   203.0.113.42
       Location    US / Los Angeles
       Timezone    America/Los_Angeles   UTC-08:00
       Coordinates 34.0544, -118.244
       Language    en-US

Step 6 / 9    Simulated country / region
  [OK] Auto-determined as US from IP
Step 7 / 9    Simulated language
  [OK] Auto-determined as en-US from IP
Step 8 / 9    Geolocation
  1) Use default     34.0544, -118.244   Los Angeles   From egress IP   (default)
```

The result — `US / en-US / America/Los_Angeles / 34.0544,-118.244` — is internally consistent across all four values. Verified inside the browser:

| Check | Result |
|---|---|
| `Intl.DateTimeFormat().resolvedOptions().timeZone` | `America/Los_Angeles` |
| `new Date().getTimezoneOffset()` | `480` |
| `new Date().toString()` | `GMT-0800 (Pacific Standard Time)` |
| `navigator.language` | `en-US` |
| `navigator.geolocation.getCurrentPosition` | `34.0543, -118.2440` |

> In every menu, **pressing Enter directly = accept the default** (the item marked `(默认)`, i.e. "(default)"), and `0` = exit.

### 2. Launching again

After creation, a `<project-name>.lnk` shortcut is generated under `<dataRoot>\`. **Double-click it to launch** — no menu involved.

You can also launch directly from the command line:

```bat
launcher.bat --launch "project-name"
```

The launcher window closes automatically once a new, saved or shortcut-launched profile reports `READY`. The browser, agent and shared monitor keep running. Failed, degraded and duplicate launches display the reason and wait for a key. Use `-Debug` or set `logging.level` to `"debug"` to keep the window open. `resources.autoCloseLauncher` defaults to `true` even in older configs. Set it to `false` to restore the previous wait after success. Interactive launches wait for Enter and shortcuts wait one second.

Repeated launches report the current state and skip starting another agent. Older profiles receive a `.profile-id` file on first launch. Before copying or moving a profile, close its browser. Verify `name` and `userDataDir` in `profile.json`. The directory must be `<dataRoot>\<name>\profile`, with no junctions or symbolic links. A move keeps the ID. For an independent copy, remove **only the copy's** `.profile-id` to allocate a new one. A copied browser directory may still contain existing logins.

### 3. Changing configuration

- A single profile: edit `<dataRoot>\<name>\profile.json`
- Global defaults: edit `config.json`
- OS / region / language presets: edit `presets\*.json` (takes effect on the next creation)

Flags are merged in order from the launcher, `config.json` → `flags.common`, then `profile.json` → `extraFlags`. Use one flag per entry. Profile values override ordinary global switches and feature lists are combined. Conflicting values within a layer, opposing switches and conflicting feature settings cause an error. The launcher owns directory, debugging, UA, language and window switches. Review previously inactive global flags on upgrade, especially `--disable-component-update` in old configs.

---

## 2. How the fingerprint is aligned

There is one key fact to understand first:

| Item | Can command-line flags do it? | Actual result |
|---|---|---|
| `navigator.userAgent` | ✅ `--user-agent` | Changeable |
| `navigator.language` / `languages` | ✅ `--lang` + `--accept-lang` | Changeable (verified working) |
| `navigator.platform` | ❌ | **Always the host machine's `Win32`** |
| `Sec-CH-UA` / `userAgentData` | ❌ | **Always reports `Windows`** |
| Timezone | ❌ | Cannot be changed via flags |
| screen / DPR / WebGL / core count | ❌ | Cannot be changed via flags |

So the "just change the UA" approach shows the page this:

```
UA:       Macintosh / Mac OS X
platform: Win32          ← self-contradictory
CH:       Windows        ← self-contradictory
```

That kind of contradiction is easier to detect than not changing the UA at all. That is why this project defaults to **`cdp.enabled = true`**:

1. Chromium starts on a blank page. The launcher verifies the data directory and listener owner. The agent checks the browser PID over the actual connection.
2. The launcher waits for `READY` after startup page overrides, script registration and navigation or reload succeed. Verify the final page behavior separately.
3. Disabled CDP or a missing Node installation produces an explicit `DEGRADED` flags-only launch. Unverified endpoints, agent failures or timeouts stop initialization. Close that browser window before retrying.

### Tested output (macOS + JP preset, running on a Windows host)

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

It holds up across new tabs and cross-site navigations (the agent re-delivers, because cross-process navigation creates a new renderer).

### A special note on ungoogled-chromium

ungoogled-chromium's native `Sec-CH-UA` brand is `Chromium`, while the UA string says `Chrome/x.y.z`. That mismatch is an easy tell.

So `config.json` has a switch for it:

```json
"cdp": { "brandName": "Google Chrome" }
```

- `"Google Chrome"` (default) → CH reports `Google Chrome/158`, consistent with the UA
- `"Chromium"` → keeps the ungoogled look, but CH and UA will disagree

---

## 3. Extensions · Badge · Parallel running

### 3.1 Custom timezone

Timezone is set in **step 4**, with two entry points:

| Entry point | What it does |
|---|---|
| Auto-detect from IP | Queries `ip-api.com` (falls back to `ipwho.is` on failure) and sets **timezone + country/region + language** in one go, skipping steps 6/7 |
| Custom timezone | 25 common IANA timezones (with UTC offsets shown), or type any IANA name manually |

Choosing "Don't override" (不覆盖) keeps the timezone empty through region selection. Random profiles still use the regional timezone preset.

The timezone is delivered via `Emulation.setTimezoneOverride`, which takes effect at the rendering-engine level; it is not a JS-level disguise.

### 3.2 Clean extension templates

Templates are off by default. To use one, set `extensions.enabled` to `true`.

1. In Extension Management (扩展管理), open the unpacked directory. Place trusted packages under `<dataRoot>\_template\clean\base\unpacked\<package>\manifest.json`. Avoid commas in paths. `templateName` selects the `base` directory.
2. Generate or refresh the index in the menu. Set `refreshTemplate: true` to refresh before creating each profile. Leave `sourceProfile` empty for the default path or point it to a dedicated directory containing `unpacked`. Old personal browser paths are ignored. Existing data and old templates remain on disk.
3. Each new profile saves all package IDs from the index in `profile.json` under `extensionIds`. On every launch, only packages still available and allowed by the filters are passed to `--load-extension`. Changing the lists requires no profile rebuild and adds no new packages to existing profiles.
4. Profiles share extension code and keep their own state. Updating a package affects all profiles using its ID. Moving a package without a manifest key may change its ID. Check `chrome://extensions` as browser builds or policies may restrict command-line loading.

### 3.3 Extension allowlist and toolbar icons

Extension background tasks and content scripts can run in each profile. To reduce memory use, leave `extensions.enabled` set to `false` or allow only the packages you need. Hiding an icon leaves the extension running.

| Field under `extensions` | Default | Effect |
|---|---|---|
| `allowedExtensions` | `[]` | An omitted or empty list preserves the previous behavior. A nonempty list allows only matching template packages. |
| `disabledExtensions` | `[]` | Excludes packages by ID or folder name. Takes precedence over the allowlist. |
| `pinnedToToolbar` | `true` | Requests initial pins for eligible extensions when creating a profile. Loading and existing preferences are unaffected. |

Extension Management shows IDs and folder names in brackets. Both lists take arrays of strings and match whole values without wildcards. An allowlist entry of 32 letters in the range `a`–`p` matches only an actual ID to avoid selecting a different package with that folder name. The lists apply only to template packages. Manage manually installed extensions in the browser.

For example, set `allowedExtensions` to `["reader", "translate"]` and `disabledExtensions` to `["translate"]`. After restarting the launcher and profile, only `reader` will be requested if already present. Setting `pinnedToToolbar` to `false` gives the same selection.

### 3.4 Environment badge

**Off by default.** When `envBadge.enabled` is false or omitted, pages and iframes receive no badge script. The badge adds no DOM access, event listeners or timers. Other CDP features keep working.

To display the badge, enable CDP and set `envBadge.enabled` to the boolean `true`. Existing configurations that explicitly enable it still work. Websites can read the project name from the badge and, when `showSystem` is enabled, the OS, region and language.

```text
┌──────────────────────────────┐
│ fp_tz  windows / JP / ja-JP  │
└──────────────────────────────┘
```

The following settings are the defaults. The four positions are `top-left`, `top-right`, `bottom-left` and `bottom-right`.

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

### 3.4.1 Geolocation

Step 8 decides the profile's geographic coordinates, via three paths:

| Option | Source |
|---|---|
| Use default (沿用默认) | If timezone was set via IP mode → the IP's latitude/longitude; otherwise the selected region's representative city |
| Custom coordinates | Type `latitude,longitude` manually, or enter a place name for automatic lookup (OpenStreetMap Nominatim) |
| Don't override | Keep the browser's default behavior |

**The implementation is a pure JavaScript-level disguise**, unlike timezone, which goes through CDP:

```js
navigator.geolocation.getCurrentPosition = function getCurrentPosition(success) { ... }
```

Why this approach (tested on Chromium 158 + ungoogled):

| Approach | Result |
|---|---|
| `Emulation.setGeolocationOverride` forwarded via session | ❌ Reports `wasn't found`; needs a separate WebSocket per page |
| CDP override + `Browser.grantPermissions` | ⚠️ Only works on https/localhost, and once the grant is written, `permissions.query` becomes `granted` — a state a fresh browser shouldn't have |
| **JS-level rewrite (current approach)** | ✅ No permission needed, no prompt, works on http:// and about:blank too, doesn't alter `permissions` state |

Costs and mitigations:

- `getCurrentPosition.toString()` would expose it as non-native — already disguised with the same WeakSet + `toString` proxy used for the WebGL patch, outputting `function getCurrentPosition() { [native code] }`
- Coordinates jitter by ±20m on every call, avoiding identical values on every request
- `watchPosition` calls back every 5 seconds, simulating real GPS drift

Limitation: it does not withstand extreme detection that deep-validates the `Position` prototype. Geolocation carries low weight for the intended use, so this precision is sufficient.

### 3.5 Main menu

On launch you first enter the main menu:

| Option | What it does |
|---|---|
| New Profile (新建分身) | Enters the 9-step interactive flow |
| Launch Existing Profile (启动已有分身) | Lists all profiles; pick one to launch |
| Extension Management (扩展管理) | View / generate / refresh the extension template |
| Open Data Directory (打开数据目录) | Opens it in Explorer |
| Manage Running Profiles (管理运行中分身) | Option 5 lists profiles and lets you inspect, gracefully stop or restart one |

### 3.6 Running in parallel

Verified working:

| Scenario | Result |
|---|---|
| 2 profiles running | ✅ Independent windows, independent cookies |
| A profile + your everyday browser | ✅ No interference |
| Visiting the same site at the same time | ✅ Separate sessions each |

Batch launches are throttled: at most `resources.maxConcurrentStarts` profiles (default 2) initialize at once under the same `dataRoot`; extra launches queue (up to 120 seconds, Esc cancels), and already-running profiles don't consume slots. Idle management notifies by default: after `resources.idleTimeoutMinutes` minutes idle (default 30, 0 disables), one `IDLE_NOTIFY` is recorded in `memory.jsonl` and **the browser is never closed automatically**. Only with `resources.idleAction` explicitly set to `"close"` does it request one graceful close of a single minimized main window, never a force-quit. Detection is deliberately conservative and skips with a recorded reason when signals are insufficient.

Ports are reserved dynamically within `portBase` and `portSpan`, falling back to an OS-assigned port when full. Set `portBase` to `0` for OS allocation only. A listener PID mismatch or unverified endpoint stops initialization.

One monitor per data root samples every 15 seconds by default (`monitor.intervalSeconds`). Run this PowerShell command in the repository root to view per-run statistics. Omit `-Name` for all profiles.

```powershell
.\src\profile-stats.ps1 -Name "project-name" | Format-Table Profile, State, Samples, Missing, LastMiB, AvgMiB, PeakMiB, Seconds
```

`<dataRoot>\_runtime\<profile-id>\memory.jsonl` records lifecycle events and process trees. Working Set – Private totals include the browser tree and dedicated agent. The shared monitor is listed separately. Samples with missing counters have a null total and count toward `Missing`. Brief peaks between samples may be missed.

In `config.json`, `logging` controls each profile's `agent.log` and `memory.jsonl` as well as `_runtime\monitor.log`. Profile settings apply at launch. The shared log uses the settings in effect when the monitor starts.

- `level` accepts `debug`, `info`, `warn` and `error`. Only diagnostics at or above this threshold are written. With the default `warn`, a normal launch may produce no `agent.log`. Sampling, lifecycle and idle events are independent of this filter.
- `maxFileSizeMB` defaults to `5` per file, measured in UTF-8 bytes at 1,048,576 bytes per MB. `maxFiles` defaults to `3` per log, including the current file and archives `.1` and `.2`, newest first. Set it to `1` to keep only the current file. Oversized entries or writes blocked by a lock may be skipped. Statistics combine retained files and cover only the remaining samples after rotation.
- `redactUrls` defaults to `true` and hides URLs. Setting it to `false` allows only the scheme, host and port for HTTP(S) URLs. Error messages always mask geolocation coordinates. Existing logs are left unchanged.

### 3.7 Lifecycle and management commands

Choose option 5 in the main menu or run the command you need from the repository root. Replace `"Project A"` with the saved profile name. Keep the quotes around names containing spaces.

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 list
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 status "Project A"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 stop "Project A"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\src\manage.ps1 restart "Project A"
```

| Command | Behavior |
|---|---|
| `list` | Lists every saved profile, its state, browser PID and latest private working set total (MiB) for this run. Missing values appear as `-`. |
| `status <name>` | Adds the start time (UTC), debug port, agent PID, latest sample time and up to five recent events. Closed profiles retain exit history. |
| `stop <name>` | Requests a graceful main-window close and waits for the browser, agent and registration to clear. Reports `closed` if already stopped. |
| `restart <name>` | Stops gracefully and launches from the saved `profile.json` using the usual validation, migration and startup limits. Starts a closed profile directly. A stop timeout cancels the restart. |

**Save your work first.** Other windows or confirmation dialogs can keep the browser running. Graceful shutdown waits 10 seconds and reports a timeout with a nonzero exit code. Check any remaining windows first. Only an explicit `.\src\manage.ps1 stop "Project A" --force` rechecks identity after that timeout, forcibly ends the browser's main process and waits up to 5 more seconds. This can lose unsaved data. The menu and `restart` never force termination.

Each launch gets a new `runId` and moves from `created` to `starting`. A successful handshake leads to `ready`, limited functionality to `degraded` and startup failure to `failed`. An idle notification enters `idle`. Activity restores the previous running state. Shutdown passes through `closing` and `closed`, logged as `EXITING` and `EXITED` in `memory.jsonl`. The list reads the tails of the current log and the previous archive. Status searches both files for recent events. See 3.6 for longer-term statistics.

Commands locate `instance.json` by profile ID and check both PID and start time. Closing also checks the run ID and ownership of the user data directory. On acquiring `instance.lock`, the command reclaims stale registrations before reporting. A process that reused an old PID receives no close request. While the monitor owns the lock it handles exit records. Retry shortly if a launch or exit is still in progress.

---

## 4. ⚠ A serious conflict with timezone extensions (must read)

Extensions like "Change Timezone for Google Chrome" (example ID `cejckpjfigehbeecbbfhangbknpidcnh`) conflict with CDP, **and their own implementation is seriously flawed**. Their tested output:

```
Intl.DateTimeFormat().resolvedOptions().timeZone  →  America/Los_Angeles
Date.prototype.getTimezoneOffset()                →  480        (UTC-8, Los Angeles)
new Date().toString()                             →  GMT+0900 (日本標準時)
```

**The three values contradict each other.** The reason: this extension only patches `Intl.DateTimeFormat` and `Date.prototype.toString` separately at the JS level, without changing the underlying `getTimezoneOffset()`. Worse, it rewrites the source of `Intl.DateTimeFormat` into:

```js
function (locales, options = {}) { Object.assign(options, { timeZone: Date.prefs[0] }); ... }
```

Source that isn't `[native code]` like this can be spotted at a glance by any site doing basic detection.

**Conclusion: this extension's disguise quality is worse than doing nothing.** Add the corresponding template ID to `disabledExtensions`. Disable manually installed copies in the browser.

If you need "match the timezone to the IP automatically", the right way is to let CDP handle the timezone and configure `timezone` in `presets\regions.json` to match your actual node region.

---

## 5. Screen and maximization

"Maximization" in this project means "launch maximized", not F11 fullscreen. How it's implemented:

- `maximized: true` → uses `--start-maximized` and does **not** pass `--window-size` (when the two conflict, window-size wins)
- `maximized: false` → uses `--window-size` + `--window-position` (used by the Android / Phone presets to simulate a phone window)

### A hard limit you must know about

Once maximized, the window's physical size **equals your host monitor's size**. If `screen` reports a smaller value (say the preset is 1728×1117 but the window is 1936×1048), you get the contradiction of "a window wider than the screen".

The program converges automatically:

```
Preset screen > host screen  →  fall back to the host's real resolution, DPR back to 1
```

The confirmation page marks this as "(capped at host resolution to avoid a window larger than the screen)" (已限制为本机分辨率，避免窗口大于屏幕). This is **deliberate non-disguise** — better to change one fewer item than to create a contradiction visible at a glance.

> Note this only applies to `maximized: true`. The Android / Phone presets run in windowed mode (`maximized: false`), are not subject to this limit, and open at the preset's small size.

To escape this limit entirely, set `screen` in `presets\*.json` to common values no larger than your host resolution. For a 1920×1080 (Windows, DPR=1) machine, for example:

| Preset | Recommended screen |
|---|---|
| windows | 1920×1080 @1x (the current value, fits the host exactly) |
| macos | 1440×900 @2x or 1280×800 @2x |
| linux | 1920×1080 @1x |
| android | 412×915 @2.625x (windowed mode, not limited) |
| phone | 390×844 @3x (windowed mode, not limited) |

---

## 6. config.json reference

### P2-03 validation and migration (unreleased)

The launcher checks the global configuration on startup and each profile when it is selected for launch or saved for the first time. [config.schema.json](schemas/config.schema.json) requires `chromeExe` and `dataRoot`. [profile.schema.json](schemas/profile.schema.json) requires `name`, `userDataDir`, `userAgent`, `uiLocale` and `accepted`.

- **Blocking errors** include invalid JSON, missing required fields, invalid types or values, and unsupported schema versions. Field errors identify the path and expected value. Unknown fields produce warnings. Keys starting with `_comment` are silent.
- **One-time migration** applies to files with no `schemaVersion` or an integer value of `0`. The current format is `"schemaVersion": 1`. After validation, the launcher copies the original to `<filename>.bak-<UTC timestamp>` in the same directory, adding a numeric suffix on collision. It fills missing schema defaults recursively and preserves explicit values such as `false`, `0`, empty strings, arrays and custom fields. It revalidates a temporary file before atomically replacing the original. A failure stops the launch and leaves the original intact. Check write permissions and file locks. Subsequent v1 launches skip backup and rewriting.
- **Region and timezone** use `US` for the United States. Migration converts the legacy `USA` alias in `defaults.region` and profile `region`. For v1 files the conversion happens only in memory. Choosing **Don't override** saves `"timezone": ""` and skips the CDP timezone command. Existing nonempty timezones are preserved. Clear the field to follow the system timezone.
- **Advisory warnings** appear when the current Chrome/Chromium major version differs from the creation version by **3 or more** in either direction. New profiles record `chromeMajor` and `chromeFull`. The launcher can extract the major version from the full version and skips comparison if neither is available. It preserves the recorded values. The launcher also flags clear conflicts between a language tag's region, the profile region and the country associated with a known timezone. Empty and unlisted timezones are skipped. These warnings allow startup to continue.

### Configuration example

The example includes inline comments. In the JSON file, remove the `//` comments or use `_comment` keys.

```jsonc
{
  "schemaVersion": 1,
  "chromeExe": "D:\\Ungoogled Chromium\\chrome.exe",
  "dataRoot":  "E:\\Chromium-Separate-Profile",
  "systemOrder": ["windows", "macos", "linux", "android", "phone"],

  "cdp": {
    "enabled": true,          // turning it off degrades to flags-only (platform/CH/timezone/screen all stop working)
    "nodeExe": "",            // empty = find node on PATH
    "portBase": 9300,         // preferred port range start, 0 for OS allocation
    "portSpan": 100,
    "startupTimeoutMs": 20000,
    "commandTimeoutMs": 6000,
    "reloadRestoredPages": false,  // legacy Chromium compat; restored pages are not reloaded by default
    "brandName": "Google Chrome"
  },

  "monitor": { "intervalSeconds": 15 },   // shared monitor sampling interval (seconds)

  "resources": {
    "maxConcurrentStarts": 2,     // batch-start concurrency limit; extras queue
    "idleTimeoutMinutes": 30,     // idle notification threshold (minutes), 0 disables
    "idleAction": "notify",       // notify only; close must be opted into
    "autoCloseLauncher": true     // launcher window exits once READY
  },

  "logging": {
    "level": "warn",              // debug / info / warn / error
    "maxFileSizeMB": 5,           // per-file cap with rotation
    "maxFiles": 3,                // 3 files total including current
    "redactUrls": true            // hide URLs and coordinates in logs
  },

  "extensions": {
    "enabled": false,             // clean extension template, off by default
    "allowedExtensions": [],      // allowlist; non-empty loads only matches
    "disabledExtensions": [],     // denylist, wins over the allowlist
    "pinnedToToolbar": true       // request pinning only at creation time
  },

  "envBadge": { "enabled": false },  // environment badge off by default

  "defaults": {               // default choice at each step
    "system": "Windows",
    "region": "US",
    "language": "",
    "startPage": "blank",
    "maximized": true
  },

  "flags": {
    "common": [],             // flags appended on every launch
    "optional": {}            // commonly useful but off by default; copy into common to enable
  }
}
```

### Default flags.common switches

| Flag | Purpose |
|---|---|
| `--no-first-run` | Skips the first-run wizard |
| `--no-default-browser-check` | Doesn't prompt to set as default browser |
| `--disable-sync` | Doesn't sync your real account |
| `--disable-background-networking` | Reduces background probing requests |
| `--force-color-profile=srgb` | `color-gamut` answers sRGB, close to an ordinary Windows machine |
| `--disable-blink-features=AutomationControlled` | Ensures `navigator.webdriver === false` |
| `--disable-features=PrivacySandboxSettings4,ChromeWhatsNewUI` | Removes extra prompts |

### Kept ready in flags.optional (move into common to enable)

| Group | Contents | Notes |
|---|---|---|
| `webrtc_no_leak` | `--force-webrtc-ip-handling-policy=disable_non_proxied_udp` | Prevents WebRTC from bypassing the proxy and exposing your real IP. Usually unnecessary behind a soft router, but harmless |
| `no_tracking` | `--disable-domain-reliability` and 3 more | Turns off more background requests |
| `fake_media` | `--use-fake-device-for-media-stream` | Fakes having no camera/microphone |
| `touch` | `--touch-events=enabled`, etc. | Only meaningful paired with a phone UA; values vary by version, needs testing |
| `devtools_friendly` | `--auto-open-devtools-for-tabs` | For debugging |

### Explicitly marked high-risk (not recommended)

| Flag | Why |
|---|---|
| `--disable-3d-apis` | Disables WebGL — effectively announcing a low-end device |
| `--disable-gpu` | Software rendering; WebGL becomes SwiftShader, a classic bot trait |
| `--disable-features=UserAgentClientHint` | Hides CH. A normal Chromium in 2026 would not lack CH, so this becomes an anomaly instead |
| `--incognito` | Incognito mode; cleared on exit, can't stay logged in |

---

## 7. Known limitations

These are things it **honestly cannot do** — don't treat the project as a silver bullet:

1. **Canvas fingerprint** — no noise injection. All profiles on the same machine produce identical canvas results; if a site correlates by canvas hash, this is a hole.
2. **Font list** — reports the host machine's real fonts. A macOS preset listing Windows fonts can be caught by careful detection.
3. **Audio fingerprint (AudioContext)** — not handled; identical on the same machine.
4. **TCP / TLS fingerprint** — determined entirely by the network stack; CDP cannot change it.
5. **`navigator.userAgentData` on newer versions may require HTTPS to return high-entropy values**; verified working locally.
6. **The CDP port listens in plaintext locally** — other processes on the same machine can connect to it. Fine for single-user use; be careful on a machine shared by multiple users.
7. **A timezone override is not the same as "really being in Tokyo"** — what sites actually judge is whether "timezone ↔ IP location" is consistent. The egress IP is determined by your soft router / proxy node, so make sure each profile's node matches its selected region.
8. **Each profile is a full Chromium process group plus a Node agent** — the isolation price of independent user data directories; memory grows roughly linearly with profile count. Measure per-profile private working set with the monitor and `profile-stats.ps1` (section 3.6) before deciding how many to run at once; start throttling and idle notification shave peaks and reclaim idle instances but cannot remove the per-instance base cost.
9. **Geolocation is a JS-level disguise** — it doesn't change the `navigator.permissions` state or the browser's underlying geolocation implementation. Sites doing deep prototype validation can see through it; geolocation carries low weight for the intended use, so this precision is enough.

---

## 8. Troubleshooting

**Fingerprint doesn't change after launching a profile**

1. Check `cdp.enabled`, the launcher status and built-in `WebSocket` support in Node.js (22 or later recommended).
2. Check `<dataRoot>\_runtime\<profile-id>\agent.log` and the active `instance.json`. To see every handshake phase, set `logging.level` to `"info"` and relaunch the profile. Before `CONNECTED`, check browser startup, listener ownership and Node. At `INITIALIZING`, check page and command errors. The default startup timeout is 20 seconds and each command defaults to 6 seconds.

**Error "Project already exists" (项目已存在)**
Duplicate names are rejected by design. Use a different name, or manually delete the `<dataRoot>\<name>` directory first.

**"node.exe not found" prompt**
Install Node.js, or write its absolute path into `cdp.nodeExe` in `config.json`.

**Garbled Chinese text**
`src\fingerprint.ps1` must be kept as UTF-8 **with BOM**. In VS Code, choose "UTF-8 with BOM" when saving. `launcher.bat` is ASCII-only — don't add Chinese to it.

**Launch queues and waits**
Simultaneously initializing profiles have hit `resources.maxConcurrentStarts` (default 2). It continues automatically once earlier profiles are READY; Esc cancels this launch. Raising the limit raises the batch-start memory peak.

**No agent.log to be found**
`logging.level` defaults to `warn`, so a normal launch writes no diagnostics. Set it to `"info"` or `"debug"` and relaunch the profile when troubleshooting.

**Idle notification / profile asked to close**
The default `idleAction` is `notify`: it only records `IDLE_NOTIFY` in `memory.jsonl` and never closes the browser. If a profile was asked to close, `"close"` was set explicitly in config; switch back to `notify` or set `idleTimeoutMinutes` to 0.

**Restoring pure command-line mode**
`"cdp": { "enabled": false }`. UA and language still take effect, but platform / CH / timezone / screen revert to real values — for a profile whose OS is set to macOS, this immediately creates contradictions, so it's only recommended when the OS is set to Windows.

---

## 9. Design decisions log

- **No built-in `--proxy-server`**: suited to networks where the proxy lives at the gateway layer (e.g. a soft router); the browser side neither needs nor should set one again. If your proxy is configured on the browser side, add it to `extraFlags` in `profile.json`.
- **Timezone selection** follows step 4 of the wizard. Region presets supply timezones for random profiles and menu suggestions.
- **Reject duplicates instead of overwriting**: avoids accidentally deleting an existing profile's login state.
- **A separate `.lnk` per profile**: satisfies "double-click to launch"; `WindowStyle = 7` keeps the black console window from flashing.
- **No `--single-process` / `--no-sandbox` memory tricks**: the first breaks multi-process fault isolation, the second weakens browser security. Resource work happens through throttling, idle reclamation and CDP slimming, not by moving the security boundary.
- **Idle means notify-only and the badge is off by default**: auto-closing a browser can lose unsaved data, and the badge exposes the profile name to web pages; both now require explicit opt-in.
- **Maximized rather than fullscreen**: maximized is closer to everyday use and doesn't hide the address bar, which would cause abnormal behavior.

## Contact

Questions and feedback via the Telegram two-way bot: [@Drzo_Talk_Bot](https://t.me/Drzo_Talk_Bot)
(Messages are forwarded to me personally; never send passwords, tokens, or other secrets. Replies are best-effort.)

## Disclaimer

This project is not affiliated with Google, Chromium, or ungoogled-chromium. Fingerprint isolation and multi-environment launching are for personal learning and research only; do not use it to violate site terms or local law. Use at your own risk; the author is not liable for account or data loss.

## License

[MITNC-1.1](LICENSE) (MIT + No Capture License, source-available, not an OSI open-source license).
