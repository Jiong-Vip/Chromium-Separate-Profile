# =====================================================================
#  Chromium 分身启动器 —— 主程序
#
#  设计要点
#    1. 命令行参数只做“首屏兜底”。真正决定指纹的是 CDP 下发的 Profile。
#    2. 所有可调参数都在 config.json 与 presets\*.json 里，本文件不写死。
#    3. cdp.enabled = false 时退化为纯命令行模式（UA/语言生效，platform/CH 无效）。
#
#  编码要求：本文件必须保存为 UTF-8 with BOM。
# =====================================================================

[CmdletBinding()]
param(
    [switch]$Launch,
    [string]$Name = ''
)

$ErrorActionPreference = 'Stop'
try {
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $OutputEncoding = [Text.Encoding]::UTF8
} catch { }

$script:Root = Split-Path -Parent $PSScriptRoot
$script:CfgPath = Join-Path $script:Root 'config.json'
$script:PresetDir = Join-Path $script:Root 'presets'

# =====================================================================
#  工具函数
# =====================================================================

function Write-Title([string]$Text) {
    Write-Host ''
    Write-Host ('  ' + $Text) -ForegroundColor Cyan
    Write-Host ('  ' + ('-' * 56)) -ForegroundColor DarkCyan
}
function Write-Ok([string]$Text)    { Write-Host "  [OK] $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "  [!]  $Text" -ForegroundColor Yellow }
function Write-Err2([string]$Text)  { Write-Host "  [X]  $Text" -ForegroundColor Red }
function Write-Dim([string]$Text)   { Write-Host "       $Text" -ForegroundColor DarkGray }

function Read-JsonFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "缺少配置文件：$Path"
    }
    Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
}

# 菜单：返回 0 基索引，-1 = 取消/退出
function Read-Menu {
    param([string]$Prompt, [string[]]$Items, [int]$Default = -1)
    for ($i = 0; $i -lt $Items.Count; $i++) {
        $mark = ''
        if ($i -eq $Default) { $mark = '   (默认)' }
        Write-Host ("    {0,2}) {1}{2}" -f ($i + 1), $Items[$i], $mark)
    }
    if ($Default -ge 0) {
        Write-Host ''
        Write-Host '    直接回车 = 采用默认项' -ForegroundColor DarkGray
    }
    while ($true) {
        Write-Host ''
        $raw = Read-Host "  $Prompt（0 = 退出）"
        if ([string]::IsNullOrWhiteSpace($raw)) {
            if ($Default -ge 0) { return $Default }
            continue
        }
        if ($raw -eq '0') { return -1 }
        if ($raw -match '^\d+$') {
            $n = [int]$raw
            if ($n -ge 1 -and $n -le $Items.Count) { return $n - 1 }
        }
        Write-Warn2 "请输入 1-$($Items.Count)"
    }
}

function Read-YesNo([string]$Prompt, [bool]$Default = $true) {
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $a = Read-Host "  $Prompt $hint"
        if ([string]::IsNullOrWhiteSpace($a)) { return $Default }
        if ($a -match '^[Yy]') { return $true }
        if ($a -match '^[Nn]') { return $false }
    }
}

# 读取一行并 Trim。Read-Host 在 stdin 关闭（如管道输入耗尽）时返回 null，
# 直接 .Trim() 会抛 "You cannot call a method on a null-valued expression"。
function Read-Line([string]$Prompt) {
    $v = Read-Host $Prompt
    if ($null -eq $v) { return '' }
    return ([string]$v).Trim()
}

function Test-ProjectName([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return '名称不能为空' }
    if ($Name -match '[\\/:*?"<>|]')         { return '不能包含 \ / : * ? " < > | 这些字符' }
    if ($Name -match '^[\. ]|[\. ]$')        { return '不能以点或空格开头 / 结尾' }
    if ($Name.Length -gt 64)                 { return '名称太长（最多 64 字符）' }
    $reserved = 'CON','PRN','AUX','NUL','COM1','COM2','COM3','COM4','COM5','COM9','LPT1','LPT2','LPT3','LPT9'
    if ($reserved -contains $Name.ToUpper()) { return '这是 Windows 保留名，请换一个' }
    return $null
}

# =====================================================================
#  配置载入
# =====================================================================

function Import-Config {
    $c = Read-JsonFile $script:CfgPath

    if (-not (Test-Path -LiteralPath $c.chromeExe)) {
        throw "config.json 里的 chromeExe 不存在：$($c.chromeExe)"
    }
    if ([string]::IsNullOrWhiteSpace($c.dataRoot)) {
        throw 'config.json 里的 dataRoot 为空'
    }
    New-Item -ItemType Directory -Force -Path $c.dataRoot | Out-Null

    $script:Cfg = $c
    $script:ChromeExe = $c.chromeExe
    $script:DataRoot = $c.dataRoot
    $script:UseCdp = [bool]$c.cdp.enabled
    $script:ExtEnabled = [bool]$c.extensions.enabled

    # 系统预设按固定顺序排列（不依赖文件名或哈希表的哈希序）
    $order = @($c.systemOrder)
    $script:SystemOrder = @()
    $all = @{}
    foreach ($f in Get-ChildItem -LiteralPath $script:PresetDir -Filter '*.json') {
        if ($f.Name -in @('regions.json', 'languages.json')) { continue }
        try {
            $p = Read-JsonFile $f.FullName
            $all[$p.id] = $p
        } catch {
            Write-Warn2 "跳过无效预设 $($f.Name)：$($_.Exception.Message)"
        }
    }
    foreach ($id in $order) {
        if ($all.ContainsKey($id)) { $script:SystemOrder += $id }
    }
    foreach ($id in $all.Keys) {
        if ($script:SystemOrder -notcontains $id) { $script:SystemOrder += $id }
    }
    $script:SystemPresets = $all
    if ($script:SystemPresets.Count -eq 0) {
        throw "presets 目录里没有可用的系统预设"
    }

    $script:Regions = (Read-JsonFile (Join-Path $script:PresetDir 'regions.json')).regions
    $script:Languages = (Read-JsonFile (Join-Path $script:PresetDir 'languages.json')).languages
}

function Get-ChromeVersion {
    $vi = (Get-Item -LiteralPath $script:ChromeExe).VersionInfo
    $full = $vi.ProductVersion
    if ([string]::IsNullOrWhiteSpace($full)) { $full = $vi.FileVersion }
    if ($full -match '^(\d+\.\d+\.\d+\.\d+)') {
        return @{ Full = $Matches[1]; Major = ($Matches[1] -split '\.')[0] }
    }
    $out = & $script:ChromeExe --version 2>$null
    if ($out -match '(\d+)\.(\d+\.\d+\.\d+)') {
        return @{ Full = "$($Matches[1]).$($Matches[2])"; Major = $Matches[1] }
    }
    throw '无法读取 Chromium 版本号'
}

function Expand-UserAgent([string]$Template, [string]$FullVersion) {
    $ua = $Template.Replace('{FULL}', $FullVersion).Replace('{MAJOR}', ($FullVersion -split '\.')[0])
    return $ua
}

# ---------------------------------------------------------------------
#  读取本机真实屏幕
#
#  为什么需要：窗口最大化的物理尺寸是固定的（等于显示器尺寸），
#  如果 screen 报一个比它更小的值，就会出现“窗口比屏幕还宽”这种
#  一眼看穿的矛盾。所以只有当预设屏幕 <= 本机屏幕时才允许使用预设值，
#  否则必须退回本机真实尺寸。
# ---------------------------------------------------------------------
function Get-HostScreen {
    if ($script:HostScreen) { return $script:HostScreen }
    $w = 0; $h = 0
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class FpScreen {
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
    public static int W() { return GetSystemMetrics(0); }
    public static int H() { return GetSystemMetrics(1); }
    public static int WorkH() { return GetSystemMetrics(1) - 48; }
}
'@ -ErrorAction Stop
        $w = [FpScreen]::W()
        $h = [FpScreen]::H()
    } catch {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
            $w = $b.Width; $h = $b.Height
        } catch {
            $w = 1920; $h = 1080
        }
    }
    if ($w -le 0 -or $h -le 0) { $w = 1920; $h = 1080 }
    $script:HostScreen = @{ width = $w; height = $h }
    return $script:HostScreen
}

# =====================================================================
#  步骤 1：项目名称
# =====================================================================

function Read-ProjectName {
    while ($true) {
        Write-Title '步骤 1 / 9    项目名称'
        Write-Dim "缓存目录：$script:DataRoot\<名称>\profile"
        Write-Host ''
        $n = Read-Line '  请输入项目名称（0 = 退出）'
        if ($n -eq '0') { return $null }

        $err = Test-ProjectName $n
        if ($err) { Write-Err2 $err; continue }

        $dir = Join-Path $script:DataRoot $n
        if (Test-Path -LiteralPath $dir) {
            Write-Err2 "项目「$n」已存在，请换一个名称（可以加后缀，如 ${n}_2）。"
            $f = Join-Path $dir 'profile.json'
            if (Test-Path -LiteralPath $f) {
                try {
                    $old = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
                    Write-Dim "已有：$($old.system) / $($old.region) / $($old.lang)"
                } catch { Write-Dim '该目录下的 profile.json 无法解析' }
            }
            continue
        }
        return $n
    }
}

# =====================================================================
#  步骤 2：分身模式
# =====================================================================

function Read-Mode {
    Write-Title '步骤 2 / 9    分身模式'
    $items = @(
        '自定义           逐项选择 系统 / UA / 地区 / 语言 / 启动页'
        '随机模式         自动搭配一套自洽配置，并立即启动'
    )
    $i = Read-Menu -Prompt '请选择' -Items $items -Default 0
    if ($i -lt 0) { return $null }
    if ($i -eq 0) { return 'custom' } else { return 'random' }
}

# =====================================================================
#  步骤 3：操作系统
# =====================================================================

function Read-System {
    Write-Title '步骤 3 / 9    模拟操作系统'
    $ids = @($script:SystemOrder)
    $items = @()
    foreach ($id in $ids) { $items += $script:SystemPresets[$id].label }

    $def = $ids.IndexOf([string]$script:Cfg.defaults.system)
    if ($def -lt 0) { $def = 0 }

    $i = Read-Menu -Prompt '请选择' -Items $items -Default $def
    if ($i -lt 0) { return $null }
    return $ids[$i]
}

# =====================================================================
#  步骤 4：时区（提前到这里）
#
#  这是整个流程的关键分叉点：
#    - 选「根据 IP 自动获取」→ 同时定下 时区 + 国家地区 + 语言，步骤 6/7 自动跳过
#    - 选「自定义时区」      → 只定时区，步骤 6 会按这个时区推荐地区
#    - 选「不覆盖」          → 不干预，后面按地区默认走
#
#  返回：@{ tz=''; ipAuto=$false; country=''; lang='' }
# =====================================================================

function Read-TimezoneStep {
    Write-Title '步骤 4 / 9    模拟时区'
    Write-Dim '时区、地区、语言三者必须互相自洽，这是风控最容易交叉验证的地方'

    $items = @(
        '根据 IP 自动获取   查出口 IP，自动定 时区 + 国家地区 + 语言（最省事、最自洽）'
        '自定义时区         从列表选，或手动输入 IANA 名'
        '不覆盖             跟随机器的真实时区'
    )

    $i = Read-Menu -Prompt '请选择' -Items $items -Default 0
    if ($i -lt 0) { return $null }

    switch ($i) {
        0 { return (Read-TimezoneByIpAuto) }
        1 {
            $tz = Read-TimezoneFromList ''
            if ($null -eq $tz) { return $null }
            return @{ tz = $tz; ipAuto = $false; country = ''; lang = '' }
        }
        default {
            return @{ tz = ''; ipAuto = $false; country = ''; lang = '' }
        }
    }
}

# 按 IP 一次定下三项
function Read-TimezoneByIpAuto {
    Write-Host ''
    Write-Dim '正在查询出口 IP 所在地…'
    $geo = Get-TimezoneByIp

    if (-not $geo.ok) {
        Write-Warn2 '查询失败（可能被网络拦截，或接口限流）'
        Write-Dim '可以改用「自定义时区」，或稍后重试'
        Write-Host ''
        if (Read-YesNo '改用自定义时区吗？' $true) {
            $tz = Read-TimezoneFromList ''
            if ($null -eq $tz) { return $null }
            return @{ tz = $tz; ipAuto = $false; country = ''; lang = '' }
        }
        return @{ tz = ''; ipAuto = $false; country = ''; lang = '' }
    }

    $code = [string]$geo.country
    $lang = ''
    if ($script:IpCountryDefaults.ContainsKey($code)) {
        $lang = [string]$script:IpCountryDefaults[$code].lang
    }

    $off = Get-TimezoneOffsetText $geo.tz
    Write-Host ''
    Write-Ok "出口 IP  $($geo.ip)"
    Write-Host "       位置     $($geo.country) $(if ($geo.city) { '/ ' + $geo.city })" -ForegroundColor DarkGray
    Write-Host "       时区     $($geo.tz)   $off" -ForegroundColor DarkGray
    if ($null -ne $geo.lat) {
        Write-Host ("       坐标     {0}, {1}" -f $geo.lat, $geo.lon) -ForegroundColor DarkGray
    }
    if ($lang) {
        Write-Host "       语言     $lang" -ForegroundColor DarkGray
    } else {
        Write-Host "       语言     未收录该国家，稍后手动选" -ForegroundColor DarkYellow
    }
    Write-Dim "数据来源  $($geo.source)"

    Write-Host ''
    Write-Dim '将自动跳过「国家地区」和「语言」两个步骤'
    if (-not (Read-YesNo '按以上信息创建吗？' $true)) {
        Write-Host ''
        return (Read-TimezoneStep)
    }

    $geoInfo = $null
    if ($null -ne $geo.lat -and $null -ne $geo.lon) {
        $geoInfo = @{
            lat = [double]$geo.lat
            lon = [double]$geo.lon
            # 城市级大概是几公里到几十公里，取 30km 更自然
            accuracy = 30
            city = [string]$geo.city
            source = 'ip'
        }
    }

    return @{
        tz      = [string]$geo.tz
        ipAuto  = $true
        country = $code
        lang    = $lang
        city    = [string]$geo.city
        ip      = [string]$geo.ip
        geo     = $geoInfo
    }
}

# =====================================================================
#  定位（步骤 4.5）
#
#  说明：坐标与「时区 + 地区」是同一组证据。若前面的时区来自 IP，
#  默认沿用 IP 的经纬度；否则按已选地区给一个该国家代表城市的默认值，
#  也可手动输入。
#
#  返回 @{ lat; lon; accuracy; city; source } 或 $null
# =====================================================================

function Read-Geolocation {
    param(
        [string]$SuggestedTz = '',
        [string]$SuggestedCountry = '',
        # 时区步骤若已从 IP 拿到坐标，直接传进来作为默认项
        $IpGeo = $null
    )

    Write-Title '步骤 8 / 9    位置定位'

    # 决定默认坐标
    $defLat = $null; $defLon = $null; $defCity = ''; $defSrc = ''
    if ($IpGeo -and $null -ne $IpGeo.lat) {
        $defLat = [double]$IpGeo.lat
        $defLon = [double]$IpGeo.lon
        $defCity = [string]$IpGeo.city
        $defSrc = '来自出口 IP'
    } elseif ($SuggestedCountry -and $script:IpCountryDefaults.ContainsKey($SuggestedCountry)) {
        $g = $script:IpCountryDefaults[$SuggestedCountry].geo
        if ($g) {
            $defLat = [double]$g.lat
            $defLon = [double]$g.lon
            $defCity = [string]$g.city
            $defSrc = "来自地区 $SuggestedCountry 的代表城市"
        }
    }

    if ($null -ne $defLat) {
        Write-Dim ("默认坐标：{0}, {1}   {2}（{3}）" -f $defLat, $defLon, $defCity, $defSrc)
    } else {
        Write-Dim '没有可用的默认坐标，可以手动输入，或跳过'
    }

    $items = @()
    if ($null -ne $defLat) {
        $items += ("沿用默认     {0}, {1}   {2}   {3}" -f $defLat, $defLon, $defCity, $defSrc)
    }
    $items += '自定义坐标   手动输入纬度 / 经度'
    $items += '不覆盖       保持浏览器默认（通常 IP 定位，或被拒绝）'

    $i = Read-Menu -Prompt '请选择' -Items $items -Default 0
    if ($i -lt 0) { return $null }

    $useDefault = ($null -ne $defLat -and $i -eq 0)
    if ($useDefault) {
        return @{ lat = $defLat; lon = $defLon; accuracy = 30; city = $defCity; source = $defSrc }
    }

    $customIdx = if ($null -ne $defLat) { 1 } else { 0 }
    if ($i -eq $customIdx) {
        return (Read-GeoManual $defLat $defLon)
    }

    return @{ lat = $null; lon = $null; accuracy = 0; city = ''; source = 'none' }
}

function Read-GeoManual($DefLat, $DefLon) {
    Write-Host ''
    Write-Host '  支持两种输入：' -ForegroundColor DarkGray
    Write-Host '    纬度,经度        例：  35.6762,139.6503' -ForegroundColor DarkGray
    Write-Host '    地名             例：  Tokyo  或  Shinjuku' -ForegroundColor DarkGray

    while ($true) {
        Write-Host ''
        if ($null -ne $DefLat) { $hint = "（回车沿用 $DefLat,$DefLon）" } else { $hint = '' }
        $raw = Read-Line "  输入坐标或地名$hint（0 = 取消）"
        if ($raw -eq '0') { return $null }
        if ([string]::IsNullOrWhiteSpace($raw)) {
            if ($null -ne $DefLat) {
                return @{ lat = [double]$DefLat; lon = [double]$DefLon; accuracy = 30; city = ''; source = 'manual' }
            }
            continue
        }

        # 纯坐标
        if ($raw -match '^\s*(-?\d+(?:\.\d+)?)\s*[,;\s]\s*(-?\d+(?:\.\d+)?)\s*$') {
            $lat = [double]$Matches[1]
            $lon = [double]$Matches[2]
            if ($lat -lt -90 -or $lat -gt 90) { Write-Warn2 "纬度必须在 -90 ~ 90 之间（当前 $lat）"; continue }
            if ($lon -lt -180 -or $lon -gt 180) { Write-Warn2 "经度必须在 -180 ~ 180 之间（当前 $lon）"; continue }
            Write-Ok ("坐标 {0}, {1}" -f $lat, $lon)
            $city = Read-Line '  城市名（可留空，仅用于显示）'
            return @{ lat = $lat; lon = $lon; accuracy = 30; city = $city; source = 'manual' }
        }

        # 地名查询
        Write-Dim "正在查询「$raw」的坐标…"
        $hit = Get-GeoByName $raw
        if ($hit.ok) {
            Write-Ok ("{0}  →  {1}, {2}" -f $hit.name, $hit.lat, $hit.lon)
            if (-not (Read-YesNo '使用该坐标吗？' $true)) { continue }
            return @{ lat = $hit.lat; lon = $hit.lon; accuracy = 30; city = $hit.name; source = 'geocode' }
        }

        Write-Warn2 "没有查到「$raw」，请改用 纬度,经度 的形式"
    }
}

# 地名 → 坐标。用 OpenStreetMap Nominatim（无需 key）。
# 使用政策要求带 User-Agent，且限 1 次/秒，这里是交互式单次调用，符合要求。
function Get-GeoByName([string]$Query) {
    $out = @{ ok = $false; lat = 0; lon = 0; name = '' }
    try {
        $enc = [Uri]::EscapeDataString($Query)
        $uri = "https://nominatim.openstreetmap.org/search?q=$enc&format=json&limit=1&addressdetails=0"
        $r = Invoke-RestMethod -Uri $uri -TimeoutSec 10 -Headers @{
            'User-Agent' = 'ChromiumProfileManager/2.1 (local desktop tool)'
            'Accept-Language' = 'en'
        } -ErrorAction Stop
        if ($r -and $r.Count -gt 0) {
            $out.ok = $true
            $out.lat = [double]$r[0].lat
            $out.lon = [double]$r[0].lon
            $out.name = [string]$r[0].display_name
            return $out
        }
    } catch { }
    return $out
}

# =====================================================================
#  步骤 5：User-Agent
# =====================================================================

function Read-UserAgent([string]$SystemId, [string]$FullVersion) {
    $preset = $script:SystemPresets[$SystemId]
    $auto = Expand-UserAgent $preset.userAgent $FullVersion

    Write-Title '步骤 5 / 9    User-Agent'
    Write-Dim "Chromium 实际版本：$FullVersion（生成 UA 时主版本会保持一致）"
    $items = @(
        "按系统生成  →  $auto"
        '自定义      手动粘贴完整 UA'
    )
    $i = Read-Menu -Prompt '请选择' -Items $items -Default 0
    if ($i -lt 0) { return $null }

    if ($i -eq 0) { return @{ ua = $auto; auto = $true } }

    while ($true) {
        Write-Host ''
        $u = Read-Line '  完整 UA（0 = 退出）'
        if ($u -eq '0') { return $null }
        if ($u.Length -lt 20 -or $u -notmatch '^Mozilla/') {
            Write-Warn2 'UA 通常以 Mozilla/5.0 开头，请重新输入'
            continue
        }
        # 主版本不一致会立刻自相矛盾，给出提示但不强制
        if ($u -match 'Chrome/(\d+)\.' -and $Matches[1] -ne $FullVersion.Split('.')[0]) {
            Write-Warn2 "注意：UA 里的主版本是 $($Matches[1])，实际 Chromium 是 $($FullVersion.Split('.')[0])，两者不一致会很明显。"
            if (-not (Read-YesNo '仍然使用这个 UA？' $false)) { continue }
        }
        return @{ ua = $u; auto = $false }
    }
}

# =====================================================================
#  步骤 6：国家 / 地区
# =====================================================================

function Read-Region {
    param(
        # 步骤 4 已确定的时区与 IP 国家。用于把对应地区提到第一项
        [string]$SuggestedTz = '',
        [string]$SuggestedCountry = ''
    )

    Write-Title '步骤 6 / 9    模拟国家地区'
    $keys = @($script:Regions.PSObject.Properties.Name)
    $items = @()
    foreach ($k in $keys) {
        $items += ("{0,-4} {1}" -f $k, $script:Regions.$k.label)
    }
    $items += '自定义             手动输入地区代码'

    # 默认项：优先 IP 国家 > 时区匹配的地区 > 配置默认
    $def = $keys.IndexOf([string]$script:Cfg.defaults.region)
    if ($def -lt 0) { $def = 0 }

    if ($SuggestedTz) {
        for ($n = 0; $n -lt $keys.Count; $n++) {
            if ($script:Regions.$($keys[$n]).timezone -eq $SuggestedTz) { $def = $n; break }
        }
        Write-Dim "已选时区：$SuggestedTz，下面标出的地区与它一致"
    }
    if ($SuggestedCountry) {
        $ci = $keys.IndexOf($SuggestedCountry)
        if ($ci -ge 0) {
            $def = $ci
            Write-Dim "已选时区所在国家：$SuggestedCountry"
        }
    }

    $i = Read-Menu -Prompt '请选择' -Items $items -Default $def
    if ($i -lt 0) { return $null }

    if ($i -lt $keys.Count) {
        $key = $keys[$i]
        $regionDef = $script:Regions.$key
        # 时区已在步骤 4 定过，这里不再重复问；只有当步骤 4 选了「不覆盖」时才补问
        return @{ key = $key; def = $regionDef }
    }

    # 自定义
    Write-Host ''
    $code = (Read-Line '  地区代码，如 GB / KR / DE（0 = 退出）').ToUpper()
    if ($code -eq '0' -or [string]::IsNullOrWhiteSpace($code)) { return $null }
    if ($code -notmatch '^[A-Z]{2,8}$') {
        Write-Warn2 '建议用 2 位国家代码或简短英文标识'
        if (-not (Read-YesNo "仍然使用「$code」？" $false)) { return $null }
    }

    $lg = Read-Line '  推荐语言（如 en-GB，留空=en-US）'
    if ([string]::IsNullOrWhiteSpace($lg)) { $lg = 'en-US' }

    $def = [pscustomobject]@{
        label               = $code
        recommendedLanguage = $lg
        accepted            = "$lg,$($lg.Split('-')[0])"
        timezone            = ''
    }
    return @{ key = $code; def = $def }
}

# =====================================================================
#  时区选择（自定义时区 / 手动覆盖地区时区）
# =====================================================================

# 国家代码 → 默认语言，以及该国代表性城市的经纬度。
# 按 IP 自动对齐地区时用 lang；选内置地区但不用 IP 时，用 geo 作为默认定位。
$script:IpCountryDefaults = @{
    'US' = @{ lang = 'en-US'; geo = @{ lat = 40.7128; lon = -74.0060; city = 'New York' } }
    'GB' = @{ lang = 'en-GB'; geo = @{ lat = 51.5074; lon = -0.1278;  city = 'London' } }
    'CA' = @{ lang = 'en-CA'; geo = @{ lat = 43.6532; lon = -79.3832; city = 'Toronto' } }
    'AU' = @{ lang = 'en-AU'; geo = @{ lat = -33.8688; lon = 151.2093; city = 'Sydney' } }
    'NZ' = @{ lang = 'en-NZ'; geo = @{ lat = -36.8485; lon = 174.7633; city = 'Auckland' } }
    'SG' = @{ lang = 'en-SG'; geo = @{ lat = 1.3521;  lon = 103.8198; city = 'Singapore' } }
    'IE' = @{ lang = 'en-IE'; geo = @{ lat = 53.3498; lon = -6.2603;  city = 'Dublin' } }
    'JP' = @{ lang = 'ja-JP'; geo = @{ lat = 35.6762; lon = 139.6503; city = 'Tokyo' } }
    'KR' = @{ lang = 'ko-KR'; geo = @{ lat = 37.5665; lon = 126.9780; city = 'Seoul' } }
    'HK' = @{ lang = 'zh-HK'; geo = @{ lat = 22.3193; lon = 114.1694; city = 'Hong Kong' } }
    'TW' = @{ lang = 'zh-TW'; geo = @{ lat = 25.0330; lon = 121.5654; city = 'Taipei' } }
    'CN' = @{ lang = 'zh-CN'; geo = @{ lat = 31.2304; lon = 121.4737; city = 'Shanghai' } }
    'DE' = @{ lang = 'de-DE'; geo = @{ lat = 52.5200; lon = 13.4050;  city = 'Berlin' } }
    'AT' = @{ lang = 'de-AT'; geo = @{ lat = 48.2082; lon = 16.3738;  city = 'Vienna' } }
    'CH' = @{ lang = 'de-CH'; geo = @{ lat = 47.3769; lon = 8.5417;   city = 'Zurich' } }
    'FR' = @{ lang = 'fr-FR'; geo = @{ lat = 48.8566; lon = 2.3522;   city = 'Paris' } }
    'ES' = @{ lang = 'es-ES'; geo = @{ lat = 40.4168; lon = -3.7038;  city = 'Madrid' } }
    'IT' = @{ lang = 'it-IT'; geo = @{ lat = 41.9028; lon = 12.4964;  city = 'Rome' } }
    'NL' = @{ lang = 'nl-NL'; geo = @{ lat = 52.3676; lon = 4.9041;   city = 'Amsterdam' } }
    'BE' = @{ lang = 'nl-BE'; geo = @{ lat = 50.8503; lon = 4.3517;   city = 'Brussels' } }
    'SE' = @{ lang = 'sv-SE'; geo = @{ lat = 59.3293; lon = 18.0686;  city = 'Stockholm' } }
    'NO' = @{ lang = 'nb-NO'; geo = @{ lat = 59.9139; lon = 10.7522;  city = 'Oslo' } }
    'DK' = @{ lang = 'da-DK'; geo = @{ lat = 55.6761; lon = 12.5683;  city = 'Copenhagen' } }
    'FI' = @{ lang = 'fi-FI'; geo = @{ lat = 60.1699; lon = 24.9384;  city = 'Helsinki' } }
    'PL' = @{ lang = 'pl-PL'; geo = @{ lat = 52.2297; lon = 21.0122;  city = 'Warsaw' } }
    'PT' = @{ lang = 'pt-PT'; geo = @{ lat = 38.7223; lon = -9.1393;  city = 'Lisbon' } }
    'BR' = @{ lang = 'pt-BR'; geo = @{ lat = -23.5505; lon = -46.6333; city = 'Sao Paulo' } }
    'MX' = @{ lang = 'es-MX'; geo = @{ lat = 19.4326; lon = -99.1332; city = 'Mexico City' } }
    'AR' = @{ lang = 'es-AR'; geo = @{ lat = -34.6037; lon = -58.3816; city = 'Buenos Aires' } }
    'RU' = @{ lang = 'ru-RU'; geo = @{ lat = 55.7558; lon = 37.6173;  city = 'Moscow' } }
    'UA' = @{ lang = 'uk-UA'; geo = @{ lat = 50.4501; lon = 30.5234;  city = 'Kyiv' } }
    'TR' = @{ lang = 'tr-TR'; geo = @{ lat = 41.0082; lon = 28.9784;  city = 'Istanbul' } }
    'IN' = @{ lang = 'en-IN'; geo = @{ lat = 19.0760; lon = 72.8777;  city = 'Mumbai' } }
    'ID' = @{ lang = 'id-ID'; geo = @{ lat = -6.2088; lon = 106.8456; city = 'Jakarta' } }
    'TH' = @{ lang = 'th-TH'; geo = @{ lat = 13.7563; lon = 100.5018; city = 'Bangkok' } }
    'VN' = @{ lang = 'vi-VN'; geo = @{ lat = 21.0278; lon = 105.8342; city = 'Hanoi' } }
    'PH' = @{ lang = 'en-PH'; geo = @{ lat = 14.5995; lon = 120.9842; city = 'Manila' } }
    'MY' = @{ lang = 'ms-MY'; geo = @{ lat = 3.1390;  lon = 101.6869; city = 'Kuala Lumpur' } }
    'AE' = @{ lang = 'ar-AE'; geo = @{ lat = 25.2048; lon = 55.2708;  city = 'Dubai' } }
    'SA' = @{ lang = 'ar-SA'; geo = @{ lat = 24.7136; lon = 46.6753;  city = 'Riyadh' } }
    'IL' = @{ lang = 'he-IL'; geo = @{ lat = 32.0853; lon = 34.7818;  city = 'Tel Aviv' } }
    'ZA' = @{ lang = 'en-ZA'; geo = @{ lat = -26.2041; lon = 28.0473; city = 'Johannesburg' } }
}

# 常用时区。不追求全量，够覆盖主要地区即可；其余手输。
$script:TimezonePresets = @(    @{ id = 'Asia/Tokyo';          label = '日本 东京' }
    @{ id = 'Asia/Shanghai';       label = '中国 上海' }
    @{ id = 'Asia/Hong_Kong';      label = '香港' }
    @{ id = 'Asia/Taipei';         label = '台湾 台北' }
    @{ id = 'Asia/Singapore';      label = '新加坡' }
    @{ id = 'Asia/Seoul';          label = '韩国 首尔' }
    @{ id = 'Asia/Bangkok';        label = '泰国 曼谷' }
    @{ id = 'Asia/Jakarta';        label = '印尼 雅加达' }
    @{ id = 'Asia/Manila';         label = '菲律宾 马尼拉' }
    @{ id = 'Asia/Kolkata';        label = '印度 加尔各答' }
    @{ id = 'Asia/Dubai';          label = '阿联酋 迪拜' }
    @{ id = 'Europe/London';       label = '英国 伦敦' }
    @{ id = 'Europe/Paris';        label = '法国 巴黎' }
    @{ id = 'Europe/Berlin';       label = '德国 柏林' }
    @{ id = 'Europe/Amsterdam';    label = '荷兰 阿姆斯特丹' }
    @{ id = 'Europe/Madrid';       label = '西班牙 马德里' }
    @{ id = 'Europe/Moscow';       label = '俄罗斯 莫斯科' }
    @{ id = 'America/New_York';    label = '美国 纽约' }
    @{ id = 'America/Chicago';     label = '美国 芝加哥' }
    @{ id = 'America/Denver';      label = '美国 丹佛' }
    @{ id = 'America/Los_Angeles'; label = '美国 洛杉矶' }
    @{ id = 'America/Toronto';     label = '加拿大 多伦多' }
    @{ id = 'America/Sao_Paulo';   label = '巴西 圣保罗' }
    @{ id = 'Australia/Sydney';    label = '澳洲 悉尼' }
    @{ id = 'Pacific/Auckland';    label = '新西兰 奥克兰' }
)

# 校验 IANA 时区名是否合法（用 .NET 的时区数据反查，不联网）
function Test-IanaTimezone([string]$Id) {
    if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
    if ($Id -notmatch '^[A-Za-z_]+/[A-Za-z0-9_+\-/]+$') { return $false }
    try {
        # Windows 上 .NET 有 IANA id 映射表，找不到会抛异常
        $null = [TimeZoneInfo]::FindSystemTimeZoneById($Id)
        return $true
    } catch {
        # 有些 .NET 版本在 Windows 上不认 IANA 名，退化为只校验格式
        return $true
    }
}

# 显示当前选择对应的 UTC 偏移，给用户一个直观参照
function Get-TimezoneOffsetText([string]$Id) {
    try {
        $tz = [TimeZoneInfo]::FindSystemTimeZoneById($Id)
        $off = $tz.GetUtcOffset((Get-Date))
        $sign = if ($off.TotalMinutes -ge 0) { '+' } else { '-' }
        $h = [math]::Floor([math]::Abs($off.TotalHours))
        $m = [math]::Abs($off.Minutes)
        return ("UTC{0}{1:00}:{2:00}" -f $sign, $h, $m)
    } catch { return '' }
}

# 通过出口 IP 查询时区与经纬度。
# 用 ip-api.com 的免费接口（无需 key，限 45 次/分钟），失败时退回 ipwho.is。
# 查询走的是 PowerShell 所在进程的网络，即软路由 / 代理的出口，
# 与分身浏览器最终访问网站用的出口一致，所以结果可信。
function Get-TimezoneByIp {
    $result = @{
        ok = $false; tz = ''; country = ''; city = ''
        ip = ''; source = ''; lat = $null; lon = $null; region = ''
    }

    # 1) ip-api.com
    try {
        $r = Invoke-RestMethod -Uri 'http://ip-api.com/json/?fields=status,country,countryCode,regionName,city,lat,lon,timezone,query,isp' `
            -TimeoutSec 8 -ErrorAction Stop
        if ($r.status -eq 'success' -and $r.timezone) {
            $result.ok = $true
            $result.tz = [string]$r.timezone
            $result.country = [string]$r.countryCode
            $result.city = [string]$r.city
            $result.region = [string]$r.regionName
            $result.ip = [string]$r.query
            $result.source = 'ip-api.com'
            if ($null -ne $r.lat -and $null -ne $r.lon) {
                $result.lat = [double]$r.lat
                $result.lon = [double]$r.lon
            }
            return $result
        }
    } catch { }

    # 2) ipwho.is（HTTPS，作为退路）
    try {
        $r2 = Invoke-RestMethod -Uri 'https://ipwho.is/' -TimeoutSec 8 -ErrorAction Stop
        if ($r2.success -and $r2.timezone.id) {
            $result.ok = $true
            $result.tz = [string]$r2.timezone.id
            $result.country = [string]$r2.country_code
            $result.city = [string]$r2.city
            $result.region = [string]$r2.region
            $result.ip = [string]$r2.ip
            $result.source = 'ipwho.is'
            if ($null -ne $r2.latitude -and $null -ne $r2.longitude) {
                $result.lat = [double]$r2.latitude
                $result.lon = [double]$r2.longitude
            }
            return $result
        }
    } catch { }

    return $result
}

# 交互式读一个时区。
# 顶层两个入口：按 IP 自动获取 / 自定义选择；选“自定义”后进入列表。
# Suggested 为空表示没有推荐值。
function Read-Timezone([string]$Suggested) {
    Write-Host ''
    Write-Host '  ── 时区 ──────────────────────────────────────────' -ForegroundColor DarkCyan
    if ($Suggested) {
        Write-Dim "当前地区推荐：$Suggested  $(Get-TimezoneOffsetText $Suggested)"
    }

    $topItems = @(
        '根据 IP 自动获取     查询当前出口 IP 的所在地时区（推荐）'
        '自定义时区           从列表选择，或手动输入 IANA 名'
    )
    if ($Suggested) {
        $topItems += "沿用地区默认         $Suggested"
    }
    $topItems += '不覆盖               跟随机器的真实时区'

    $i = Read-Menu -Prompt '请选择' -Items $topItems -Default $(if ($Suggested) { 2 } else { 0 })
    if ($i -lt 0) { return $null }

    if ($i -eq 0) {
        return (Read-TimezoneByIpInteractive $Suggested)
    }
    if ($i -eq 1) {
        return (Read-TimezoneFromList $Suggested)
    }
    if ($Suggested -and $i -eq 2) {
        return $Suggested
    }
    return ''
}

# 按 IP 自动获取
function Read-TimezoneByIpInteractive([string]$Suggested) {
    Write-Host ''
    Write-Dim '正在查询出口 IP 所在地…'
    $geo = Get-TimezoneByIp

    if (-not $geo.ok) {
        Write-Warn2 '查询失败（可能被网络拦截，或接口限流）'
        Write-Dim '可以改用「自定义时区」，或稍后重试'
        if (Read-YesNo '改用自定义选择吗？' $true) {
            return (Read-TimezoneFromList $Suggested)
        }
        return ''
    }

    $off = Get-TimezoneOffsetText $geo.tz
    Write-Host ''
    Write-Ok "出口 IP  $($geo.ip)"
    Write-Host "       位置     $($geo.country) $(if ($geo.city) { '/ ' + $geo.city })" -ForegroundColor DarkGray
    Write-Host "       时区     $($geo.tz)   $off" -ForegroundColor DarkGray
    Write-Dim "数据来源  $($geo.source)"

    if ($Suggested -and $Suggested -ne $geo.tz) {
        Write-Host ''
        Write-Warn2 "当前地区推荐时区是 $Suggested，与 IP 所在地 $($geo.tz) 不一致"
        Write-Dim '时区跟着 IP 走才自洽'
    }

    Write-Host ''
    if (-not (Read-YesNo "使用 $($geo.tz) 吗？" $true)) {
        return (Read-TimezoneFromList $geo.tz)
    }
    return $geo.tz
}

# 从列表 / 手输
function Read-TimezoneFromList([string]$Suggested) {
    Write-Host ''
    $items = @()
    $ids = @()
    foreach ($t in $script:TimezonePresets) {
        $mark = ''
        if ($t.id -eq $Suggested) { $mark = '   <-- 推荐' }
        $off = Get-TimezoneOffsetText $t.id
        $items += ("{0,-22} {1,-12} {2}{3}" -f $t.id, $t.label, $off, $mark)
        $ids += $t.id
    }
    $items += '手动输入 IANA 时区名（如 Europe/Lisbon）'

    $def = -1
    if ($Suggested) {
        $idx = $ids.IndexOf($Suggested)
        if ($idx -ge 0) { $def = $idx }
    }

    $i = Read-Menu -Prompt '请选择时区' -Items $items -Default $def
    if ($i -lt 0) { return $null }

    if ($i -lt $ids.Count) {
        return $ids[$i]
    }

    # 手动输入
    while ($true) {
        Write-Host ''
        $raw = Read-Line '  输入 IANA 时区名（0 = 返回列表）'
        if ($raw -eq '0') { return (Read-TimezoneFromList $Suggested) }
        if (-not (Test-IanaTimezone $raw)) {
            Write-Warn2 '格式不对，应该是 Area/City 的形式，如 Europe/London'
            continue
        }
        $off = Get-TimezoneOffsetText $raw
        if ($off) {
            Write-Ok "$raw   $off"
        } else {
            Write-Warn2 "浏览器可能不认识「$raw」，建议先用 chrome://settings 里的时区列表核对"
            if (-not (Read-YesNo '仍然使用？' $false)) { continue }
        }
        return $raw
    }
}

# =====================================================================
#  步骤 7：语言
# =====================================================================

function Read-Language([string]$RecommendedLang) {
    Write-Title '步骤 7 / 9    模拟语言'
    if ($RecommendedLang) { Write-Dim "推荐：$RecommendedLang（与地区/时区一致）" }

    $keys = @($script:Languages.PSObject.Properties.Name)
    $items = @()
    $def = -1
    for ($i = 0; $i -lt $keys.Count; $i++) {
        $L = $script:Languages.$($keys[$i])
        $mark = ''
        if ($L.lang -eq $RecommendedLang) { $mark = '   <-- 与地区一致'; $def = $i }
        $items += ("{0,-10} → {1}{2}" -f $keys[$i], $L.lang, $mark)
    }
    $items += '自定义     手动输入语言代码'

    $i = Read-Menu -Prompt '请选择' -Items $items -Default $def
    if ($i -lt 0) { return $null }

    if ($i -lt $keys.Count) {
        $L = $script:Languages.($keys[$i])
        return @{ lang = $L.lang; accepted = $L.accepted; uiLocale = $L.uiLocale }
    }

    Write-Host ''
    $lg = Read-Line '  语言代码，如 fr-FR / es-ES（0 = 退出）'
    if ($lg -eq '0' -or [string]::IsNullOrWhiteSpace($lg)) { return $null }
    $base = $lg.Split('-')[0]
    return @{ lang = $lg; accepted = "$lg,$base"; uiLocale = $base }
}

# =====================================================================
#  步骤 8：启动页
# =====================================================================

function Read-StartPage {
    Write-Title '步骤 9 / 9    默认启动页'
    $i = Read-Menu -Prompt '请选择' -Items @('默认空白页 (about:blank)', '自定义 URL') -Default 0
    if ($i -lt 0) { return $null }
    if ($i -eq 0) { return '' }

    while ($true) {
        Write-Host ''
        $u = Read-Line '  完整 URL（0 = 退出）'
        if ($u -eq '0') { return $null }
        if ([string]::IsNullOrWhiteSpace($u)) { continue }
        if ($u -match '^https?://[^\s]+$') { return $u }
        # 允许省略协议
        if ($u -match '^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}(/.*)?$') { return "https://$u" }
        Write-Warn2 '需要是 http:// 或 https:// 开头的完整 URL，或 example.com 这种域名'
    }
}

# =====================================================================
#  组装 Profile —— 这里把 5 个维度合成一份完整预设
# =====================================================================

function New-FingerprintProfile {
    param(
        [string]$ProjectName,
        [string]$SystemId,
        [string]$UserAgent,
        [bool]$UaAuto,
        [string]$RegionKey,
        $RegionDef,
        [hashtable]$Language,
        [string]$StartUrl,
        [string]$Mode,
        # 定位：@{ lat; lon; accuracy; city; source } 或 $null
        $Geo = $null
    )

    $ver = Get-ChromeVersion
    $sys = $script:SystemPresets[$SystemId]

    # --- 屏幕尺寸 ---
    # 约束：window 最大化时物理尺寸 = 本机显示器尺寸。
    # 若预设 screen 比本机小，就会出现“窗口比屏幕宽”的破绽，
    # 此时强制退回本机真实分辨率（宁可少改一项，也不制造矛盾）。
    $hostScreen = Get-HostScreen
    $preW = [int]$sys.screen.width
    $preH = [int]$sys.screen.height
    $screenAdjusted = $false

    if ($preW -le 0 -or $preH -le 0) {
        $preW = $hostScreen.width
        $preH = $hostScreen.height
        $screenAdjusted = $true
    }

    $maximized = if ($null -ne $sys.window.maximized) { [bool]$sys.window.maximized } else { $false }
    if ($maximized -and ($preW -gt $hostScreen.width -or $preH -gt $hostScreen.height)) {
        # 预设屏幕放不进本机，退回本机尺寸
        $preW = $hostScreen.width
        $preH = $hostScreen.height
        $screenAdjusted = $true
    }

    $screen = @{
        width      = $preW
        height     = $preH
        dpr        = [double]$sys.screen.dpr
        colorDepth = [int]$sys.screen.colorDepth
    }

    if ($maximized -and $screenAdjusted) {
        # 被本机屏幕限制时，DPR 必须跟着真实值走，否则 screen*dpr 会算出个
        # 没有任何显示器存在的物理分辨率
        $screen.dpr = 1.0
    }

    # 窗口尺寸：最大化时不传 --window-size（会与 --start-maximized 冲突）
    $winSize = [string]$sys.window.size
    if ($maximized) {
        $winSize = "$($screen.width),$($screen.height)"
    }

    $udd = Join-Path (Join-Path $script:DataRoot $ProjectName) 'profile'

    return [ordered]@{
        # --- 身份 ---
        name        = $ProjectName
        createdAt   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        mode        = $Mode

        # --- 系统 ---
        system      = $SystemId
        userAgent   = $UserAgent
        uaAuto      = $UaAuto
        platform    = $sys.platform
        ch          = @{
            platform        = $sys.ch.platform
            platformVersion = $sys.ch.platformVersion
            architecture    = $sys.ch.architecture
            bitness         = $sys.ch.bitness
            mobile          = [bool]$sys.ch.mobile
            model           = [string]$sys.ch.model
        }

        # --- 地区 / 语言 ---
        region      = $RegionKey
        regionLabel = [string]$RegionDef.label
        lang        = $Language.lang
        accepted    = $Language.accepted
        uiLocale    = $Language.uiLocale
        timezone    = [string]$RegionDef.timezone

        # --- 屏幕 ---
        screenWidth  = $screen.width
        screenHeight = $screen.height
        dpr          = $screen.dpr
        colorDepth   = $screen.colorDepth

        # --- 硬件 ---
        cores       = [int]$sys.hardware.cores
        memory      = [int]$sys.hardware.memory

        # --- WebGL ---
        gpuVendor   = [string]$sys.webgl.vendor
        gpuRenderer = [string]$sys.webgl.renderer

        # --- 窗口 ---
        maximized   = $maximized
        windowSize  = $winSize
        windowPos   = [string]$sys.window.position
        screenAdjusted = $screenAdjusted

        # --- 定位 ---
        # 与 时区/地区/语言 属于同一组证据：坐标必须落在所选国家里
        geoLat      = if ($Geo -and $null -ne $Geo.lat) { [double]$Geo.lat } else { $null }
        geoLon      = if ($Geo -and $null -ne $Geo.lon) { [double]$Geo.lon } else { $null }
        geoAccuracy = if ($Geo -and $Geo.accuracy) { [int]$Geo.accuracy } else { 0 }
        geoCity     = if ($Geo -and $Geo.city) { [string]$Geo.city } else { '' }
        geoSource   = if ($Geo -and $Geo.source) { [string]$Geo.source } else { 'none' }

        # --- 其它 ---
        startUrl    = $StartUrl
        chromeFull  = $ver.Full
        chromeMajor = $ver.Major
        userDataDir = $udd
        extraFlags  = @()
    }
}

# =====================================================================
#  写盘
# =====================================================================

function Save-Profile($P) {
    $dir = Join-Path $script:DataRoot $P.name
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    New-Item -ItemType Directory -Force -Path $P.userDataDir | Out-Null
    $P | ConvertTo-Json -Depth 6 |
        Set-Content -LiteralPath (Join-Path $dir 'profile.json') -Encoding UTF8
}

# =====================================================================
#  扩展同步
#
#  实测（2026-12，Chromium 158 + ungoogled-chromium）：
#    - 只复制 Default\Extensions           → 扩展全部消失（Secure Preferences 校验失败）
#    - 复制 Extensions + Preferences 等     → 也只剩 1 个
#    - 复制下面这 8 项（不含任何缓存）      → 全部扩展正常加载，约 400MB
#
#  为什么必须整组一起复制：
#    Secure Preferences 里每个扩展条目带 HMAC 校验，密钥种子在 Local State。
#    这两者与 Extensions 目录必须来自同一次会话，否则 MAC 对不上，Chromium 会
#    把扩展判定为“被篡改”并静默删除。
# =====================================================================

$script:ExtItemsRoot = @('Local State')
$script:ExtItemsDefault = @(
    'Extensions'
    'Local Extension Settings'
    'Sync Extension Settings'
    'Extension State'
    'Extension Rules'
    'Preferences'
    'Secure Preferences'
    'Bookmarks'          # 书签可选，注释掉即可不带走
)

function Get-ExtTemplateDir {
    return (Join-Path (Join-Path $script:DataRoot '_template') $script:Cfg.extensions.templateName)
}

# 从源 profile 生成/刷新模板
function New-ExtTemplate([switch]$Force) {
    $src = [string]$script:Cfg.extensions.sourceProfile
    $tpl = Get-ExtTemplateDir

    if (-not (Test-Path -LiteralPath $src)) {
        Write-Warn2 "扩展源目录不存在：$src"
        return $false
    }

    $srcDefault = Join-Path $src 'Default'
    if (-not (Test-Path -LiteralPath $srcDefault)) {
        Write-Warn2 "源目录里没有 Default 子目录：$src"
        return $false
    }

    if ((Test-Path -LiteralPath $tpl) -and -not $Force) {
        return $true
    }

    # 源浏览器必须完全退出，否则复制到的是半写状态
    $running = Get-Process chrome, chromium -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and ((Split-Path $_.Path) -like '*Ungoogled*' -or (Split-Path $_.Path) -like '*Chromium*') }
    if ($running) {
        Write-Warn2 '检测到浏览器正在运行。复制扩展需要浏览器完全退出，否则文件会被锁定。'
        Write-Dim '请先关闭所有 Chromium 窗口，然后按回车继续'
        Read-Host '  ' | Out-Null
    }

    Write-Host ''
    Write-Dim "源      $src"
    Write-Dim "模板    $tpl"
    Write-Host ''

    if (Test-Path -LiteralPath $tpl) {
        Remove-Item -LiteralPath $tpl -Recurse -Force -ErrorAction SilentlyContinue
    }
    New-Item -ItemType Directory -Force -Path (Join-Path $tpl 'Default') | Out-Null

    foreach ($f in $script:ExtItemsRoot) {
        $p = Join-Path $src $f
        if (Test-Path -LiteralPath $p) {
            Copy-Item -LiteralPath $p -Destination $tpl -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($f in $script:ExtItemsDefault) {
        $p = Join-Path $src "Default\$f"
        if (Test-Path -LiteralPath $p) {
            Copy-Item -LiteralPath $p -Destination (Join-Path $tpl 'Default') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # 记录模板里的扩展清单，方便事后核对
    $manifest = Get-ExtListFromProfile $tpl
    $manifest | ConvertTo-Json -Depth 4 |
        Set-Content -LiteralPath (Join-Path $tpl 'extensions-manifest.json') -Encoding UTF8

    $sizeMb = [math]::Round((Get-ChildItem $tpl -Recurse -File -ErrorAction SilentlyContinue |
        Measure-Object Length -Sum).Sum / 1MB, 1)
    Write-Ok "模板已生成（$sizeMb MB，$($manifest.Count) 个扩展）"
    return $true
}

# 从 profile 目录读出扩展 id + 版本（不启动浏览器）
function Get-ExtListFromProfile([string]$ProfileRoot) {
    $out = @()
    $extDir = Join-Path $ProfileRoot 'Default\Extensions'
    if (-not (Test-Path -LiteralPath $extDir)) { return $out }
    foreach ($d in Get-ChildItem -LiteralPath $extDir -Directory -ErrorAction SilentlyContinue) {
        $ver = Get-ChildItem -LiteralPath $d.FullName -Directory -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if (-not $ver) { continue }
        $name = $d.Name
        $mf = Join-Path $ver.FullName 'manifest.json'
        if (Test-Path -LiteralPath $mf) {
            try {
                $mj = Get-Content -LiteralPath $mf -Raw -Encoding UTF8 | ConvertFrom-Json
                $raw = [string]$mj.name
                if ($raw -match '^__MSG_(.+)__$') {
                    $key = $Matches[1]
                    foreach ($loc in @('zh_CN', 'en', 'en_US', 'zh_TW')) {
                        $lf = Join-Path $ver.FullName "_locales\$loc\messages.json"
                        if (Test-Path -LiteralPath $lf) {
                            try {
                                $msgs = Get-Content -LiteralPath $lf -Raw -Encoding UTF8 | ConvertFrom-Json
                                $prop = $msgs.PSObject.Properties |
                                    Where-Object { $_.Name -ieq $key } | Select-Object -First 1
                                if ($prop) { $name = [string]$prop.Value.message; break }
                            } catch { }
                        }
                    }
                } else {
                    $name = $raw
                }
            } catch { }
        }
        $out += [pscustomobject]@{
            id      = $d.Name
            version = $ver.Name
            name    = $name
        }
    }
    return $out
}

# 把模板复制进一个新分身（必须在浏览器启动前完成）
function Install-ExtensionsToProfile([string]$UserDataDir) {
    $tpl = Get-ExtTemplateDir
    if (-not (Test-Path -LiteralPath $tpl)) {
        Write-Warn2 '扩展模板不存在，跳过扩展同步'
        return $false
    }
    if (Test-Path -LiteralPath (Join-Path $UserDataDir 'Default\Extensions')) {
        Write-Dim '该分身已有扩展目录，跳过（不覆盖已有数据）'
        return $false
    }

    New-Item -ItemType Directory -Force -Path (Join-Path $UserDataDir 'Default') | Out-Null

    foreach ($f in $script:ExtItemsRoot) {
        $p = Join-Path $tpl $f
        if (Test-Path -LiteralPath $p) {
            Copy-Item -LiteralPath $p -Destination $UserDataDir -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($f in $script:ExtItemsDefault) {
        $p = Join-Path $tpl "Default\$f"
        if (Test-Path -LiteralPath $p) {
            Copy-Item -LiteralPath $p -Destination (Join-Path $UserDataDir 'Default') -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    # 把扩展固定到工具栏：Secure Preferences 的 pinned_extensions 数组
    if ($script:Cfg.extensions.pinnedToToolbar) {
        Set-PinnedExtensions $UserDataDir
    }
    return $true
}

# 把扩展固定到工具栏，并禁用与 CDP 冲突的扩展
function Set-PinnedExtensions([string]$UserDataDir) {
    $sp = Join-Path $UserDataDir 'Default\Secure Preferences'
    if (-not (Test-Path -LiteralPath $sp)) { return }
    try {
        $j = Get-Content -LiteralPath $sp -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $j.extensions) { return }

        $ids = @($j.extensions.settings.PSObject.Properties.Name)
        if ($ids.Count -eq 0) { return }

        # 禁用列表：这些扩展必须在每个分身里关掉
        $disable = @($script:Cfg.extensions.disabledExtensions | Where-Object { $_ })

        foreach ($id in $ids) {
            $s = $j.extensions.settings.$id
            if ($disable -contains $id) {
                # state=0 表示已禁用；disable_reasons=1 表示用户主动禁用
                $s | Add-Member -NotePropertyName 'state' -NotePropertyValue 0 -Force
                $s | Add-Member -NotePropertyName 'disable_reasons' -NotePropertyValue @(1) -Force
            } else {
                # 其余强制启用（源 profile 里可能本来就是关的，这里统一打开）
                if ($null -ne $s.state) {
                    $s | Add-Member -NotePropertyName 'state' -NotePropertyValue 1 -Force
                    $s | Add-Member -NotePropertyName 'disable_reasons' -NotePropertyValue @() -Force
                }
            }
        }

        # 只固定“有 UI 的扩展”：跳过 pdf 查看器、web store 之类的内置组件
        $skip = @(
            'mhjfbmdgcfjbbpaeojofohoefgiehjai'   # PDF viewer
            'admccjkmockfdflocgggjfgdacdodkdf'   # glic
            'bacfphbbopcmpamiakdhghdclcbcllcp'
            'kcabmhnajflfolhelachlflngdbfhboe'
        )
        $pinned = @($ids | Where-Object { $skip -notcontains $_ -and $disable -notcontains $_ })

        $j.extensions | Add-Member -NotePropertyName 'pinned_extensions' -NotePropertyValue $pinned -Force

        # 必须无 BOM 写回，否则 Chromium 解析失败
        $json = $j | ConvertTo-Json -Depth 100 -Compress
        [IO.File]::WriteAllText($sp, $json, (New-Object Text.UTF8Encoding($false)))

        if ($disable.Count -gt 0) {
            Write-Dim "已禁用 $($disable.Count) 个与 CDP 冲突的扩展"
        }
        Write-Dim "已固定 $($pinned.Count) 个扩展到工具栏"
    } catch {
        Write-Dim "配置扩展状态失败（不影响扩展加载）：$($_.Exception.Message)"
    }
}

# 比较源 profile 与模板的扩展集合，判断是否需要刷新
# 只比较扩展 ID 列表，不做文件哈希 —— 够用且快
function Get-ExtChanges([string]$TemplateDir) {
    $out = @{ changed = $false; detail = ''; added = @(); removed = @() }

    $src = [string]$script:Cfg.extensions.sourceProfile
    if (-not (Test-Path -LiteralPath $src)) { return $out }

    $srcIds = @(Get-ExtListFromProfile $src | ForEach-Object { $_.id } | Sort-Object)
    $tplIds = @(Get-ExtListFromProfile $TemplateDir | ForEach-Object { $_.id } | Sort-Object)

    if ($srcIds.Count -eq 0) { return $out }

    $added = @($srcIds | Where-Object { $tplIds -notcontains $_ })
    $removed = @($tplIds | Where-Object { $srcIds -notcontains $_ })

    if ($added.Count -gt 0 -or $removed.Count -gt 0) {
        $out.changed = $true
        $parts = @()
        if ($added.Count -gt 0) { $parts += "新增 $($added.Count) 个" }
        if ($removed.Count -gt 0) { $parts += "移除 $($removed.Count) 个" }
        $out.detail = '（' + ($parts -join '，') + '）'
        $out.added = $added
        $out.removed = $removed
    }
    return $out
}

function Show-Extensions {    $tpl = Get-ExtTemplateDir
    if (-not (Test-Path -LiteralPath $tpl)) {
        Write-Dim '尚未生成扩展模板'
        return
    }
    $list = Get-ExtListFromProfile $tpl
    if ($list.Count -eq 0) { Write-Dim '模板里没有扩展'; return }
    Write-Host "  模板中的扩展（$(Split-Path $tpl -Leaf)）：" -ForegroundColor DarkGray
    foreach ($e in $list) {
        Write-Host ("     {0,-34} {1,-12} {2}" -f $e.name, $e.version, $e.id) -ForegroundColor DarkGray
    }
}

# 生成桌面/目录内快捷方式：双击即启动该分身
function New-LauncherShortcut([string]$ProjectName) {
    $linkPath = Join-Path $script:DataRoot "$ProjectName.lnk"
    $bat = Join-Path $script:Root 'launcher.bat'
    try {
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($linkPath)
        $sc.TargetPath       = $bat
        $sc.Arguments        = "--launch `"$ProjectName`""
        $sc.WorkingDirectory = $script:Root
        $sc.IconLocation     = "$($script:ChromeExe),0"
        $sc.Description      = "启动分身 $ProjectName"
        $sc.WindowStyle      = 7
        $sc.Save()
        Write-Ok "已生成快捷方式：$linkPath"
    } catch {
        Write-Warn2 "快捷方式生成失败（不影响使用）：$($_.Exception.Message)"
    }
}

# =====================================================================
#  启动
# =====================================================================

function Get-NodePath {
    if ($script:Cfg.cdp.nodeExe -and (Test-Path -LiteralPath $script:Cfg.cdp.nodeExe)) {
        return $script:Cfg.cdp.nodeExe
    }
    $n = Get-Command node -ErrorAction SilentlyContinue
    if ($n) { return $n.Source }
    return $null
}

function Get-DebugPort([string]$ProjectName) {
    $base = [int]$script:Cfg.cdp.portBase
    $span = [int]$script:Cfg.cdp.portSpan
    if ($span -le 0) { $span = 100 }
    $h = 0
    foreach ($ch in $ProjectName.ToCharArray()) { $h = ($h * 31 + [int]$ch) % $span }
    return $base + $h
}

function New-ChromeArgs($P, [bool]$cdpMode) {
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add("--user-data-dir=`"$($P.userDataDir)`"")
    $a.Add("--user-agent=`"$($P.userAgent)`"")
    $a.Add("--lang=$($P.uiLocale)")
    $a.Add("--accept-lang=`"$($P.accepted)`"")
    # 最大化启动（不是 F11 全屏）：--start-maximized 与 --window-size 冲突，
    # 同时给的话 window-size 会赢，所以最大化时不加窗口尺寸。
    if ($P.maximized) {
        $a.Add('--start-maximized')
    } else {
        $a.Add("--window-size=$($P.windowSize)")
        $a.Add("--window-position=$($P.windowPos)")
    }

    # 屏幕伪装靠 CDP（screen.* / devicePixelRatio），这里不用 --force-device-scale-factor，
    # 否则会与本机 DPI 缩放打架，反而让窗口尺寸与 screen 对不上。
    # 若需让本机视觉尺寸为 100%，可在 config.json 的 flags.common 里加入：
    #   --force-device-scale-factor=1

    # 启动页的两种处理方式：
    #   CDP 模式：先开 about:blank，等 cdp-agent 对齐指纹后再导航到目标页，
    #             这样首屏请求本身就带着正确的 UA / CH / Accept-Language。
    #   纯命令行：直接把 URL 作为命令行参数。
    if ($cdpMode) {
        $a.Add('about:blank')
    } elseif ($P.startUrl) {
        $a.Add("`"$($P.startUrl)`"")
    }

    foreach ($f in @($P.extraFlags)) {
        if (-not [string]::IsNullOrWhiteSpace($f)) { $a.Add($f) }
    }
    return $a.ToArray()
}

# CDP 补全：写 payload → 拉起隐藏 node → 由它下发全部指纹项
function Invoke-CdpPatch($P, [int]$DebugPort) {
    $node = Get-NodePath
    if (-not $node) {
        Write-Warn2 'CDP 已开启但找不到 node.exe，本分身退化为纯命令行模式'
        Write-Dim '请安装 Node.js，或在 config.json 的 cdp.nodeExe 写入绝对路径'
        return $false
    }
    $agent = Join-Path $PSScriptRoot 'cdp-agent.js'
    if (-not (Test-Path -LiteralPath $agent)) {
        Write-Warn2 "缺少 cdp-agent.js：$agent"
        return $false
    }

    $payload = [ordered]@{
        port             = $DebugPort
        userAgent        = $P.userAgent
        acceptLanguage   = $P.accepted
        platform         = $P.platform
        mobile           = [bool]$P.ch.mobile
        chPlatform       = $P.ch.platform
        chPlatformVersion= $P.ch.platformVersion
        architecture     = $P.ch.architecture
        bitness          = $P.ch.bitness
        model            = $P.ch.model
        fullVersion      = $P.chromeFull
        majorVersion     = $P.chromeMajor
        timezone         = $P.timezone
        locale           = $P.lang
        screen           = @{
            width      = $P.screenWidth
            height     = $P.screenHeight
            dpr        = $P.dpr
            colorDepth = $P.colorDepth
        }
        webgl            = @{
            vendor   = $P.gpuVendor
            renderer = $P.gpuRenderer
        }
        hardware         = @{
            cores  = $P.cores
            memory = $P.memory
        }
        startUrl         = [string]$P.startUrl
        maximized        = [bool]$P.maximized
        brandName        = [string]$script:Cfg.cdp.brandName

        # 环境标记角标：标签用项目名，副标题用系统/地区，方便一眼区分
        badge            = @{
            enabled    = [bool]$script:Cfg.envBadge.enabled
            label      = [string]$P.name
            system     = ("{0} / {1} / {2}" -f $P.system, $P.region, $P.lang)
            showSystem = [bool]$script:Cfg.envBadge.showSystem
            position   = [string]$script:Cfg.envBadge.position
            opacity    = [double]$script:Cfg.envBadge.opacity
            fontSize   = [int]$script:Cfg.envBadge.fontSize
        }

        # 定位：null 表示不覆盖，由浏览器自己决定（通常是 IP 定位或拒绝）
        geolocation      = if ($null -ne $P.geoLat) {
            @{
                latitude  = [double]$P.geoLat
                longitude = [double]$P.geoLon
                accuracy  = [int]$P.geoAccuracy
            }
        } else { $null }
    }

    $tmp = Join-Path $P.userDataDir '_cdp_payload.json'
    # 关键：必须写 UTF-8 无 BOM。PS 5.1 的 Set-Content -Encoding UTF8 会加 BOM，
    # Node 的 JSON.parse 遇到 BOM 直接抛 "Unexpected token"，代理就静默挂了。
    $json = $payload | ConvertTo-Json -Depth 6
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))

    Start-Process -FilePath $node `
        -ArgumentList @("`"$agent`"", "`"$tmp`"") `
        -WindowStyle Hidden | Out-Null
    return $true
}

function Start-Fingerprint($P) {
    $cdpOn = $false
    $port = 0
    if ($script:UseCdp) {
        $port = Get-DebugPort $P.name
        $cdpOn = $true
    }

    $argList = New-ChromeArgs $P $cdpOn
    if ($cdpOn) {
        $argList = @("--remote-debugging-port=$port", '--remote-allow-origins=*') + $argList
    }

    Write-Host ''
    Write-Ok "启动「$($P.name)」"
    Write-Dim "系统   $($P.system)    region=$($P.region)    lang=$($P.lang)    tz=$($P.timezone)"
    Write-Dim "UA     $($P.userAgent)"
    Write-Dim "窗口   $($P.windowSize)  $(if ($P.maximized) { '最大化' })   启动页 $(if ($P.startUrl) { $P.startUrl } else { 'about:blank' })"
    Write-Dim "指纹   UA/Platform/CH/Timezone/Locale/Screen/WebGL/CPU/Mem  $(if ($cdpOn) { '全部由 CDP 对齐' } else { '仅命令行（部分项无法生效）' })"

    Start-Process -FilePath $script:ChromeExe -ArgumentList $argList | Out-Null

    if ($cdpOn) {
        $deadline = (Get-Date).AddSeconds(8)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 250
            try {
                $null = Invoke-WebRequest -UseBasicParsing -TimeoutSec 1 `
                    -Uri "http://127.0.0.1:$port/json/version" -ErrorAction Stop
                break
            } catch { }
        }
        Start-Sleep -Milliseconds 400
        if (Invoke-CdpPatch $P $port) {
            Write-Dim "CDP 代理已启动（端口 $port），新开标签页同样生效"
        }
    }
    Write-Host ''
}

# =====================================================================
#  随机模式：先定地区，其余跟随，保证自洽
# =====================================================================

function New-RandomProfile([string]$ProjectName) {
    $ver = Get-ChromeVersion
    $regionKeys = @($script:Regions.PSObject.Properties.Name)
    $regionKey = $regionKeys[(Get-Random -Minimum 0 -Maximum $regionKeys.Count)]
    $regionDef = $script:Regions.$regionKey

    # 系统池：亚洲地区多加入手机；其余偏 PC
    $pool = @('windows', 'windows', 'windows', 'macos', 'linux')
    if ($regionKey -in @('JP', 'SG', 'HK', 'TW', 'KR')) {
        $pool += @('android', 'phone')
    }
    $systemId = $pool[(Get-Random -Minimum 0 -Maximum $pool.Count)]
    if (-not $script:SystemPresets.ContainsKey($systemId)) {
        $systemId = @($script:SystemOrder)[0]
    }

    $ua = Expand-UserAgent $script:SystemPresets[$systemId].userAgent $ver.Full

    $langKey = $null
    foreach ($k in $script:Languages.PSObject.Properties.Name) {
        if ($script:Languages.$k.lang -eq $regionDef.recommendedLanguage) { $langKey = $k; break }
    }
    if ($langKey) {
        $L = $script:Languages.$langKey
        $langInfo = @{ lang = $L.lang; accepted = $L.accepted; uiLocale = $L.uiLocale }
    } else {
        $lg = $regionDef.recommendedLanguage
        $langInfo = @{ lang = $lg; accepted = "$lg,$($lg.Split('-')[0])"; uiLocale = $lg.Split('-')[0] }
    }

    # 定位：跟随地区给该国家的代表城市，保证坐标落在所选国家内
    $geoInfo = $null
    if ($script:IpCountryDefaults.ContainsKey($regionKey)) {
        $g = $script:IpCountryDefaults[$regionKey].geo
        if ($g) {
            # 在城市中心附近随机偏移一点，避免所有分身坐标完全一致
            $jitter = 0.06
            $geoInfo = @{
                lat = [double]$g.lat + ((Get-Random -Minimum -1.0 -Maximum 1.0) * $jitter)
                lon = [double]$g.lon + ((Get-Random -Minimum -1.0 -Maximum 1.0) * $jitter)
                accuracy = 30
                city = [string]$g.city
                source = 'region-random'
            }
        }
    }

    New-FingerprintProfile -ProjectName $ProjectName -SystemId $systemId -UserAgent $ua -UaAuto $true `
        -RegionKey $regionKey -RegionDef $regionDef -Language $langInfo -StartUrl '' -Mode 'random' -Geo $geoInfo
}

# =====================================================================
#  快捷方式启动：--launch "项目名"
# =====================================================================

function Start-FromSaved([string]$ProjectName) {
    $dir = Join-Path $script:DataRoot $ProjectName
    $cfgFile = Join-Path $dir 'profile.json'
    if (-not (Test-Path -LiteralPath $cfgFile)) {
        Write-Err2 "找不到配置：$cfgFile"
        Write-Host '  请先运行 launcher.bat 创建该分身。'
        Start-Sleep -Seconds 4
        return
    }
    try {
        $P = Get-Content -LiteralPath $cfgFile -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        Write-Err2 "配置损坏：$($_.Exception.Message)"
        Start-Sleep -Seconds 5
        return
    }

    if (-not (Test-Path -LiteralPath $P.userDataDir)) {
        New-Item -ItemType Directory -Force -Path (Join-Path $dir 'profile') | Out-Null
        $P.userDataDir = Join-Path $dir 'profile'
    }

    Start-Fingerprint $P
}

# =====================================================================
#  主流程
# =====================================================================

function Show-Header {
    Clear-Host
    Write-Host ''
    Write-Host '  ==================================================================' -ForegroundColor Cyan
    Write-Host '                 Chromium 分身管理器   v2.1' -ForegroundColor Cyan
    Write-Host '  ==================================================================' -ForegroundColor Cyan
    Write-Host "   Chromium  $script:ChromeExe" -ForegroundColor DarkGray
    Write-Host "   数据目录  $script:DataRoot" -ForegroundColor DarkGray
    $cdpTxt = if ($script:UseCdp) { '开启（UA/Platform/CH/时区/语言/屏幕/WebGL 由 CDP 对齐）' } else { '关闭（仅命令行参数）' }
    Write-Host "   CDP 对齐  $cdpTxt" -ForegroundColor DarkGray
    $extTxt = if ($script:ExtEnabled) {
        $tpl = Get-ExtTemplateDir
        if (Test-Path -LiteralPath $tpl) { "开启（模板 $($script:Cfg.extensions.templateName) 已就绪）" } else { '开启（模板尚未生成，将提示生成）' }
    } else { '关闭' }
    Write-Host "   扩展同步  $extTxt" -ForegroundColor DarkGray

    # 角标依赖 CDP 注入，CDP 关闭时无效
    if ($script:Cfg.envBadge.enabled -and $script:UseCdp) {
        Write-Host "   环境标记  开启（$($script:Cfg.envBadge.position) 角标显示项目名）" -ForegroundColor DarkGray
    } elseif ($script:Cfg.envBadge.enabled -and -not $script:UseCdp) {
        Write-Host '   环境标记  已配置但 CDP 关闭，不会生效' -ForegroundColor Yellow
    }
    Write-Host ''
}

# 顶部管理菜单：新建 / 管理已有分身
function Show-MainMenu {
    Write-Title '主菜单'
    $items = @(
        '新建分身'
        '启动已有分身'
        '扩展管理   查看 / 生成 / 刷新扩展模板'
        '打开数据目录'
    )
    return (Read-Menu -Prompt '请选择' -Items $items -Default 0)
}

function Show-ExtMenu {
    while ($true) {
        Clear-Host
        Show-Header
        Write-Title '扩展管理'
        Show-Extensions
        Write-Host ''
        $items = @(
            '从源 profile 生成 / 刷新模板'
            '查看模板明细'
            '打开模板目录'
            '返回'
        )
        $i = Read-Menu -Prompt '请选择' -Items $items -Default 3
        switch ($i) {
            0 {
                Write-Host ''
                $ok = New-ExtTemplate -Force
                if ($ok -and $script:ExtEnabled) {
                    Write-Ok '之后新建的分身会自动带上这些扩展'
                }
                Read-Host '  按回车继续' | Out-Null
            }
            1 { Write-Host ''; Show-Extensions; Read-Host '  按回车继续' | Out-Null }
            2 {
                $tpl = Get-ExtTemplateDir
                if (Test-Path -LiteralPath $tpl) { Start-Process explorer.exe $tpl }
                else { Write-Warn2 '模板不存在' ; Start-Sleep -Seconds 1 }
            }
            default { return }
        }
    }
}

function Show-Existing {
    $dirs = @(Get-ChildItem -LiteralPath $script:DataRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ne '_template' })
    if ($dirs.Count -eq 0) { return }
    Write-Host '  已有分身：' -ForegroundColor DarkGray
    foreach ($d in $dirs) {
        $f = Join-Path $d.FullName 'profile.json'
        $desc = '(无配置)'
        if (Test-Path -LiteralPath $f) {
            try {
                $c = Get-Content -LiteralPath $f -Raw -Encoding UTF8 | ConvertFrom-Json
                $desc = "{0,-8} {1,-5} {2,-9} {3}" -f $c.system, $c.region, $c.lang, $c.userAgent.Substring(0, [Math]::Min(48, $c.userAgent.Length))
            } catch { $desc = '(配置损坏)' }
        }
        Write-Host ("   {0,-16} {1}" -f $d.Name, $desc) -ForegroundColor DarkGray
    }
    Write-Host ''
}

# 启动已有分身：列出目录，选一个
function Start-ExistingMenu {
    $dirs = @(Get-ChildItem -LiteralPath $script:DataRoot -Directory -ErrorAction SilentlyContinue |
        Where-Object { Test-Path (Join-Path $_.FullName 'profile.json') })
    if ($dirs.Count -eq 0) {
        Write-Warn2 '还没有任何分身'
        Start-Sleep -Seconds 2
        return
    }
    Show-Header
    Write-Title '启动已有分身'
    $items = @()
    foreach ($d in $dirs) {
        $c = Get-Content -LiteralPath (Join-Path $d.FullName 'profile.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $items += ("{0,-16} {1,-8} {2,-5} {3}" -f $d.Name, $c.system, $c.region, $c.lang)
    }
    $i = Read-Menu -Prompt '请选择要启动的分身' -Items $items
    if ($i -lt 0) { return }
    Start-FromSaved $dirs[$i].Name
    Read-Host '  按回车返回' | Out-Null
}

function Main {
    if (-not (Test-Path -LiteralPath $script:CfgPath)) {
        Write-Err2 "找不到配置文件：$script:CfgPath"
        Read-Host '  按回车退出'
        return
    }
    try {
        Import-Config
    } catch {
        Write-Err2 $_.Exception.Message
        Read-Host '  按回车退出'
        return
    }

    if ($Launch) {
        if ([string]::IsNullOrWhiteSpace($Name)) {
            Write-Err2 '缺少分身名称'
            Start-Sleep -Seconds 2
            exit 1
        }
        Start-FromSaved $Name
        Start-Sleep -Seconds 1
        return
    }

    Show-Header
    Show-Existing

    # 扩展模板缺失时提示生成（只在 enabled 时）
    if ($script:ExtEnabled) {
        $tpl = Get-ExtTemplateDir
        if (-not (Test-Path -LiteralPath $tpl)) {
            Write-Warn2 '扩展同步已开启，但模板还不存在'
            Write-Dim "源 profile：$($script:Cfg.extensions.sourceProfile)"
            if (Read-YesNo '现在就生成模板吗？（需要先关闭所有浏览器）' $true) {
                if (-not (New-ExtTemplate -Force)) {
                    Write-Warn2 '模板生成失败，本次分身将不带扩展'
                }
            }
            Write-Host ''
        } elseif ($script:Cfg.extensions.refreshTemplate) {
            # refreshTemplate = true 时，每次进主菜单都检查源 profile 是否有变化，
            # 有变化就问是否刷新，避免装完新扩展忘了刷模板。
            $diff = Get-ExtChanges $tpl
            if ($diff.changed) {
                Write-Warn2 "检测到源浏览器的扩展有变化$($diff.detail)"
                if (Read-YesNo '现在刷新模板吗？（需先关闭所有 Chromium 窗口）' $true) {
                    if (New-ExtTemplate -Force) {
                        Write-Ok '模板已刷新，之后新建的分身会带上新扩展'
                    }
                }
                Write-Host ''
            }
        }
    }

    $choice = Show-MainMenu
    if ($choice -lt 0) { return }
    switch ($choice) {
        1 { Start-ExistingMenu; return }
        2 { Show-ExtMenu; return }
        3 { Start-Process explorer.exe $script:DataRoot; return }
    }

    # choice 0 = 新建
    $name = Read-ProjectName
    if (-not $name) { return }

    $mode = Read-Mode
    if (-not $mode) { return }

    if ($mode -eq 'random') {
        $P = New-RandomProfile $name
        Save-Profile $P
        if ($script:ExtEnabled) {
            # 装扩展必须在浏览器启动前完成
            if (Install-ExtensionsToProfile $P.userDataDir) {
                Write-Ok '扩展已同步到该分身'
            }
        }
        Start-Fingerprint $P
        New-LauncherShortcut $name
        Write-Ok '创建完成。下次双击 .lnk 即可直接启动。'
        Read-Host '  按回车关闭'
        return
    }

    $systemId = Read-System
    if (-not $systemId) { return }

    # ---- 步骤 4：时区（关键分叉）----
    $tzInfo = Read-TimezoneStep
    if (-not $tzInfo) { return }

    # ---- 步骤 5：User-Agent ----
    $ver = Get-ChromeVersion
    $uaInfo = Read-UserAgent $systemId $ver.Full
    if (-not $uaInfo) { return }

    # ---- 步骤 6/7：地区 / 语言 ----
    # IP 自动模式：时区步骤已拿到国家与语言，这两步只做确认
    if ($tzInfo.ipAuto -and $tzInfo.country) {
        $regionKey = $tzInfo.country
        $regionDef = [pscustomobject]@{
            label               = $regionKey
            recommendedLanguage = $(if ($tzInfo.lang) { $tzInfo.lang } else { 'en-US' })
            accepted            = $(if ($tzInfo.lang) { "$($tzInfo.lang),$($tzInfo.lang.Split('-')[0])" } else { 'en-US,en' })
            timezone            = $tzInfo.tz
        }

        Write-Title '步骤 6 / 9    模拟国家地区'
        Write-Ok "已按 IP 自动确定为 $regionKey"
        Write-Dim "时区 $($tzInfo.tz)   语言 $(if ($tzInfo.lang) { $tzInfo.lang } else { '待选' })"

        if ($tzInfo.lang) {
            Write-Title '步骤 7 / 9    模拟语言'
            Write-Ok "已按 IP 自动确定为 $($tzInfo.lang)"
            $langInfo = @{
                lang     = $tzInfo.lang
                accepted = "$($tzInfo.lang),$($tzInfo.lang.Split('-')[0])"
                uiLocale = $tzInfo.lang.Split('-')[0]
            }
        } else {
            # 该国家没有语言映射，仍然让用户选
            $langInfo = Read-Language ''
            if (-not $langInfo) { return }
        }
    } else {
        $region = Read-Region -SuggestedTz $tzInfo.tz
        if (-not $region) { return }
        $regionKey = $region.key
        $regionDef = $region.def

        # 步骤 4 选了「不覆盖」时，地区默认时区才有意义；这里补一个确认
        if (-not $tzInfo.tz -and $regionDef.timezone) {
            Write-Dim "步骤 4 未指定时区，将使用地区默认：$($regionDef.timezone)"
        }

        $langInfo = Read-Language $regionDef.recommendedLanguage
        if (-not $langInfo) { return }
    }

    # ---- 步骤 8：定位 ----
    # 时区来自 IP 时默认沿用 IP 坐标；否则按已选地区给该国家代表城市
    $geoInfo = Read-Geolocation -SuggestedTz $tzInfo.tz -SuggestedCountry $regionKey -IpGeo $tzInfo.geo
    if ($null -eq $geoInfo) { return }

    $startUrl = Read-StartPage
    if ($null -eq $startUrl) { return }

    $P = New-FingerprintProfile -ProjectName $name -SystemId $systemId -UserAgent $uaInfo.ua -UaAuto $uaInfo.auto `
        -RegionKey $regionKey -RegionDef $regionDef -Language $langInfo -StartUrl $startUrl -Mode 'custom' -Geo $geoInfo

    # 步骤 4 明确指定的时区，优先级高于地区自带的
    if ($tzInfo.tz) {
        $P.timezone = $tzInfo.tz
    }

    # ---- 确认页 ----
    Write-Title '确认：即将生成以下指纹'
    Write-Host "    项目      $name"
    Write-Host "    系统      $($script:SystemPresets[$systemId].label)"
    Write-Host "    地区      $regionKey  ($($P.regionLabel))"
    Write-Host "    语言      $($P.lang)   [$($P.accepted)]"
    Write-Host "    时区      $(if ($P.timezone) { $P.timezone } else { '不覆盖（跟随机器的时区）' })"
    if ($null -ne $P.geoLat) {
        Write-Host ("    定位      {0}, {1}   精度 {2}m   {3}{4}" -f `
            $P.geoLat, $P.geoLon, $P.geoAccuracy, `
            $(if ($P.geoCity) { "($($P.geoCity)) " } else { '' }), `
            $(if ($P.geoSource) { "[$($P.geoSource)]" } else { '' }))
    } else {
        Write-Host "    定位      不覆盖（浏览器默认，通常按真实 IP 或被拒绝）"
    }
    Write-Host "    平台      $($P.platform)   CH=$(($P.ch.platform)) $($P.ch.platformVersion)"
    Write-Host "    屏幕      $($P.screenWidth)x$($P.screenHeight) @$($P.dpr)x  depth $($P.colorDepth)$(if ($P.screenAdjusted) { '   (已限制为本机分辨率，避免窗口大于屏幕)' })"
    Write-Host "    WebGL     $($P.gpuRenderer)"
    Write-Host "    硬件      $($P.cores) 核 / $($P.memory) GB"
    Write-Host "    UA        $($P.userAgent)"
    Write-Host "    窗口      $(if ($P.maximized) { '最大化启动' } else { $P.windowSize })"
    Write-Host "    启动页    $(if ($P.startUrl) { $P.startUrl } else { 'about:blank' })"
    Write-Host "    扩展      $(if ($script:ExtEnabled) { '同步（模板：' + $script:Cfg.extensions.templateName + '）' } else { '不同步' })"
    Write-Host ''
    if (-not (Read-YesNo '确认创建并启动？' $true)) {
        Write-Dim '已取消，未写入任何文件。'
        Read-Host '  按回车关闭'
        return
    }

    Save-Profile $P
    if ($script:ExtEnabled) {
        if (Install-ExtensionsToProfile $P.userDataDir) {
            Write-Ok '扩展已同步到该分身'
        }
    }
    Start-Fingerprint $P
    New-LauncherShortcut $name

    Write-Ok '创建完成。'
    Write-Dim "配置：$script:DataRoot\$name\profile.json"
    Read-Host '  按回车关闭'
}

Main
