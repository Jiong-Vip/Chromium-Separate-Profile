# Chromium Separate Profile Manager

[中文](README.md) | **English**

A multi-environment fingerprint-isolation launcher based on [ungoogled-chromium](https://github.com/ungoogled-software/ungoogled-chromium-windows). Interactive creation, isolated caches, and fingerprints genuinely aligned via CDP.

> **Compliance statement**: This project is intended for personal privacy protection, multi-account environment isolation, and compatibility testing (for example, simulating different operating system / region / language environments on a single machine to verify how a page behaves). It only launches the browser locally and sets the browser's own parameters; it does not collect or upload any data, and it does not attack or interfere with any third-party service. When using it, please comply with the laws and regulations of your region, as well as the terms of service of the websites / services you visit. Any consequences arising from the use of this project are borne solely by the user; the author accepts no responsibility. This project is not affiliated with Google or the Chromium project.

```
launcher.bat            Double-click = interactive creation flow
config.json             Global config (browser path, data directory, toggles, launch flags)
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
  cdp-agent.js          Fingerprint alignment agent (DevTools protocol)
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
| 3) Don't override | Region/language are asked as usual; the timezone comes from the region preset |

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

### 3. Changing configuration

- A single profile: edit `<dataRoot>\<name>\profile.json`
- Global defaults: edit `config.json`
- OS / region / language presets: edit `presets\*.json` (takes effect on the next creation)

`extraFlags` in `config.json` lets you append arbitrary Chromium flags per profile.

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

1. The browser is launched with `--remote-debugging-port` (on the page side, `navigator.webdriver === false` — no automation traces)
2. `cdp-agent.js` connects to that port and delivers a complete fingerprint to **every new page**
3. Inside the page, `platform` / `CH` / timezone / language / screen / DPR / WebGL / CPU & memory are all set to the preset values
4. The injected functions' `toString()` is uniformly disguised as `[native code]`, so routine detection cannot tell they were rewritten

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

Beyond the custom list there is also "Don't override" (不覆盖), which follows the machine's real timezone. Not recommended for cross-country profiles — it will contradict the region.

The timezone is delivered via `Emulation.setTimezoneOverride`, which takes effect at the rendering-engine level; it is not a JS-level disguise.

### 3.2 Extension sync

**Tested conclusions (Chromium 158) — this section matters:**

| Attempt | Result |
|---|---|
| Copy only `Default\Extensions` | ❌ All extensions disappear |
| Copy `Extensions` + `Preferences` + `Secure Preferences` | ❌ Only 1 remains |
| Copy `Local State` + `Default\{Extensions, *Extension Settings, Extension State, Extension Rules, Preferences, Secure Preferences}` | ✅ **All 9 load** |
| Copy the whole directory | ✅ Works, but 1.5GB |

Why: every extension entry in `Secure Preferences` carries an HMAC, and **the key seed lives in `Local State`**. The two must come from the same session; otherwise the MAC won't match and Chromium silently judges the data "tampered with" and deletes it.

So this project uses the trimmed approach: **400MB, generate the template once, then each profile copies it in seconds**.

Configuration:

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

- The template lives at `<dataRoot>\_template\base\` and is **generated only once**
- Main menu → "Extension Management" (扩展管理) → view / regenerate
- When generating the template, the source browser **must be fully exited**
- Each new profile copies it automatically at creation time, then evolves independently (extensions installed in one profile don't affect the others)

#### ⚠ After installing a new extension in your everyday browser

**The template is a static snapshot; it does not follow along automatically.** A newly installed extension in the source browser must first be refreshed into the template before newly created profiles will include it:

```
1. Fully close all Chromium windows (including background processes)
2. Double-click launcher.bat → 3) Extension Management → 1) Generate / refresh template from source profile
3. Create a new profile after that, and the new extension will be there
```

If you don't refresh, new profiles still get the old extension set — this step doesn't error; the new extension is simply, quietly absent, which is easy to mistake for a sync failure.

**Optional: enable change reminders**

Set `refreshTemplate` to `true` in `config.json`, and every time you enter the main menu it compares the extension ID lists of the source profile and the template, prompting when something was added or removed:

```
[!] Detected extension changes in the source browser (3 added)
Refresh the template now? (All Chromium windows must be closed first) [Y/n]
```

Default is `false` — no interruptions.

**Existing profiles are not updated automatically.** When `Install-ExtensionsToProfile` detects that a profile already has `Default\Extensions`, it skips it outright, to avoid overwriting that profile's own extension data. To get new extensions into an old profile, either install them manually inside it, or delete the profile and recreate it.

**Extension IDs don't change**: an extension ID is determined by the hash of its public key, so after a template refresh, old and new extensions coexist; re-copying doesn't change IDs.

### 3.3 Extension toolbar icons

`pinnedToToolbar: true` writes all extensions into `pinned_extensions` in `Secure Preferences`, so **their icons show directly on the toolbar** — no need to click the puzzle-piece menu.

Internal components (PDF viewer, glic, etc.) are excluded.

### 3.4 Environment badge

A translucent label is shown in the top-left corner of every page in a profile:

```
┌──────────────────────────────┐
│ fp_tz  windows / JP / ja-JP  │
└──────────────────────────────┘
```

Configuration:

```json
"envBadge": {
  "enabled": true,
  "position": "top-left",     // top-left / top-right / bottom-left / bottom-right
  "opacity": 0.85,
  "fontSize": 13,
  "showSystem": true,          // subtitle shows OS/region/language
  "useExtension": false
}
```

**Why CDP injection instead of an extension**: an extension adds a detectable ID (sites can use `fetch('chrome-extension://<id>/...')` to probe which extensions are installed), whereas injected DOM leaves no extension traces. The cost is that it does exist in the DOM; if that bothers you, set `enabled` to `false`.

The badge only takes effect when CDP is enabled.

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
| New Profile (新建分身) | Enters the 7-step interactive flow |
| Launch Existing Profile (启动已有分身) | Lists all profiles; pick one to launch |
| Extension Management (扩展管理) | View / generate / refresh the extension template |
| Open Data Directory (打开数据目录) | Opens it in Explorer |

### 3.6 Running in parallel

Verified working:

| Scenario | Result |
|---|---|
| 2 profiles running | ✅ Independent windows, independent cookies |
| A profile + your everyday browser | ✅ No interference |
| Visiting the same site at the same time | ✅ Separate sessions each |

How it works: instances with different `--user-data-dir` values are fully independent browser process groups; Chromium's `SingletonLock` only prevents **the same directory** from being opened twice.

Resource usage: each profile uses roughly 300–600MB of memory (depending on tab count), and 9 resident extensions add a bit more. For 5 or more profiles, 32GB of RAM is recommended.

Debug ports are assigned by hashing the project name (9300–9399); only duplicate-named profiles would collide — and duplicate names are rejected anyway.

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

**Conclusion: this extension's disguise quality is worse than doing nothing.** It has been added to `disabledExtensions`, and every profile disables it automatically at creation time.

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

```json
{
  "chromeExe": "D:\\Ungoogled Chromium\\chrome.exe",
  "dataRoot":  "E:\\Chromium-Separate-Profile",
  "systemOrder": ["windows", "macos", "linux", "android", "phone"],

  "cdp": {
    "enabled": true,          // turning it off degrades to flags-only (platform/CH/timezone/screen all stop working)
    "nodeExe": "",            // empty = find node on PATH
    "portBase": 9300,         // debug-port base; assigned by hashing the project name to avoid collisions
    "portSpan": 100,
    "brandName": "Google Chrome"
  },

  "defaults": {               // default choice at each step
    "system": "Windows",
    "region": "USA",
    "language": "",
    "startPage": "blank",
    "maximized": true
  },

  "flags": {
    "common": [ ... ],        // flags appended on every launch
    "optional": { ... }       // commonly useful but off by default; copy into common to enable
  }
}
```

### What's currently in flags.common (all safe)

| Flag | Purpose |
|---|---|
| `--no-first-run` | Skips the first-run wizard |
| `--no-default-browser-check` | Doesn't prompt to set as default browser |
| `--disable-sync` | Doesn't sync your real account |
| `--disable-component-update` | No background component updates |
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
8. **Geolocation is a JS-level disguise** — it doesn't change the `navigator.permissions` state or the browser's underlying geolocation implementation. Sites doing deep prototype validation can see through it; geolocation carries low weight for the intended use, so this precision is enough.

---

## 8. Troubleshooting

**Fingerprint doesn't change after launching a profile**

1. Check `<dataRoot>\<name>\profile\_cdp_payload.json.log`
   - No such file → the agent didn't start; check whether Node.js is installed (`node -v`)
   - Contains `fatal:` → read the specific error
   - Contains `autoAttach armed` but no `customize` → the port didn't connect; check whether the port is occupied
2. Confirm `cdp.enabled` is `true` in `config.json`

**Error "Project already exists" (项目已存在)**
Duplicate names are rejected by design. Use a different name, or manually delete the `<dataRoot>\<name>` directory first.

**"node.exe not found" prompt**
Install Node.js, or write its absolute path into `cdp.nodeExe` in `config.json`.

**Garbled Chinese text**
`src\fingerprint.ps1` must be kept as UTF-8 **with BOM**. In VS Code, choose "UTF-8 with BOM" when saving. `launcher.bat` is ASCII-only — don't add Chinese to it.

**Restoring pure command-line mode**
`"cdp": { "enabled": false }`. UA and language still take effect, but platform / CH / timezone / screen revert to real values — for a profile whose OS is set to macOS, this immediately creates contradictions, so it's only recommended when the OS is set to Windows.

---

## 9. Design decisions log

- **No built-in `--proxy-server`**: suited to networks where the proxy lives at the gateway layer (e.g. a soft router); the browser side neither needs nor should set one again. If your proxy is configured on the browser side, add it to `extraFlags` in `profile.json`.
- **Timezone on by default**: the original requirements said "leave it for now", but since we're already going through CDP, timezone is zero-cost — and when region, language, and UA disagree, timezone is the last line of supporting evidence. To turn it off, empty the `timezone` field for the corresponding region in `presets\regions.json`.
- **Reject duplicates instead of overwriting**: avoids accidentally deleting an existing profile's login state.
- **A separate `.lnk` per profile**: satisfies "double-click to launch"; `WindowStyle = 7` keeps the black console window from flashing.
- **Maximized rather than fullscreen**: maximized is closer to everyday use and doesn't hide the address bar, which would cause abnormal behavior.
