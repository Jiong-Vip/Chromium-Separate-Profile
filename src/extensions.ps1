# 模板只索引专用目录中的解压扩展，不读取或复制浏览器配置及扩展状态。
function Get-ExtTemplateDir {
    $name = [string]$script:Cfg.extensions.templateName
    if (!$name) { $name = 'base' }
    if (Test-ProjectName $name) { throw 'extensions.templateName 必须是有效的单层目录名' }
    $root = Join-Path $script:DataRoot '_template'
    $clean = Join-Path $root 'clean'
    $dir = Join-Path $clean $name
    foreach ($path in @($root, $clean, $dir)) {
        [void][IO.Directory]::CreateDirectory($path)
        Assert-PlainDirectory $path
    }
    return $dir
}

function Get-ExtSource {
    $base = Get-ExtTemplateDir
    $source = [string]$script:Cfg.extensions.sourceProfile
    if ($source) {
        # 保留旧字段，但只认专用包目录。旧 User Data 和历史模板都不作输入。
        if ((Test-Path -LiteralPath $source -PathType Container -ErrorAction SilentlyContinue) -and
            (Test-Path -LiteralPath (Join-Path $source 'unpacked') -PathType Container) -and
            !(Test-Path -LiteralPath (Join-Path $source 'Local State')) -and
            !(Test-Path -LiteralPath (Join-Path $source 'Default'))) {
            Assert-PlainDirectory $source
            $base = (Get-Item -LiteralPath $source -Force).FullName
        } else {
            Write-Warn2 '已忽略旧 sourceProfile。只接受含 unpacked 子目录的专用扩展源。'
        }
    }
    $dir = Join-Path $base 'unpacked'
    [void][IO.Directory]::CreateDirectory($dir)
    Assert-PlainDirectory $dir
    return $dir
}

function Get-UnpackedExtensionId($Manifest, [string]$Path) {
    # Chromium 按 manifest.key 或 Windows 规范路径的 UTF-16 字节确定解压扩展 ID。
    if ($Manifest.key) {
        $bytes = [Convert]::FromBase64String([string]$Manifest.key)
    } else {
        if ($Path -match '^[a-z]:') { $Path = $Path.Substring(0,1).ToUpperInvariant() + $Path.Substring(1) }
        $bytes = [Text.Encoding]::Unicode.GetBytes($Path)
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash($bytes) } finally { $sha.Dispose() }
    $id = ''
    foreach ($n in $hash[0..15]) {
        $id += [char](97 + ($n -shr 4))
        $id += [char](97 + ($n -band 15))
    }
    return $id
}

function Get-ExtensionPackages([string]$Source) {
    $ids = @{}
    foreach ($dir in Get-ChildItem -LiteralPath $Source -Directory | Sort-Object Name) {
        Assert-PlainDirectory $dir.FullName
        if ($dir.FullName.Contains(',')) { throw "扩展路径中不支持逗号：$($dir.FullName)" }
        $file = Join-Path $dir.FullName 'manifest.json'
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        if ((Get-Item -LiteralPath $file -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "扩展 manifest 不能是链接：$file"
        }
        $mf = Read-JsonFile $file
        if (!$mf.name -or !$mf.version -or !$mf.manifest_version) { throw "扩展清单无效：$file" }
        $id = Get-UnpackedExtensionId $mf $dir.FullName
        if ($ids.ContainsKey($id)) { throw "模板中包含重复扩展：$id" }
        $ids[$id] = $true
        [pscustomobject]@{ id = $id; folder = $dir.Name; version = $mf.version; name = $mf.name }
    }
}

function New-ExtTemplate {
    $source = Get-ExtSource
    $list = @(Get-ExtensionPackages $source)
    $index = Join-Path (Get-ExtTemplateDir) 'clean-extensions.json'
    Write-AtomicJson $index @{ packages = $list }
    Write-Ok "干净模板清单已生成（$($list.Count) 个扩展）"
    Write-Dim "扩展包目录：$source"
}

function Show-Extensions {
    $source = Get-ExtSource
    Write-Dim "请把可信的解压扩展放入 $source\<扩展名>\manifest.json"
    $index = Join-Path (Get-ExtTemplateDir) 'clean-extensions.json'
    if (![IO.File]::Exists($index)) { Write-Dim '尚未生成干净模板清单'; return }
    foreach ($e in (Read-JsonFile $index).packages) {
        Write-Dim "$($e.name)  $($e.version)  $($e.id)  [$($e.folder)]"
    }
}

function Get-ProfileExtensionIds {
    if (!$script:ExtEnabled) { return }
    $index = Join-Path (Get-ExtTemplateDir) 'clean-extensions.json'
    if (![IO.File]::Exists($index) -or $script:Cfg.extensions.refreshTemplate) { New-ExtTemplate }
    $packages = @((Read-JsonFile $index).packages)
    if (!$packages.Count) { Write-Warn2 '干净模板为空，本次创建不加载扩展' }
    # 保留创建时的完整 ID 快照。以后调整加载策略不必改写 profile.json。
    foreach ($pkg in $packages) { $pkg.id }
}

function Get-EnabledExtensions($P) {
    if (!$script:ExtEnabled -or !$P.extensionIds) { return }
    # 新建时的初始固定列表和每次启动的 --load-extension 共用这一处筛选。
    $allowed = $script:Cfg.extensions.allowedExtensions
    $disabled = $script:Cfg.extensions.disabledExtensions
    if ($null -eq $allowed) { $allowed = @() }
    if ($allowed -isnot [array]) { throw 'extensions.allowedExtensions 必须是字符串数组' }
    foreach ($entry in $allowed) {
        if ($entry -isnot [string] -or [string]::IsNullOrWhiteSpace($entry)) {
            throw 'extensions.allowedExtensions 每项必须是非空的扩展 ID 或包目录名'
        }
    }

    $source = Get-ExtSource
    $available = @{}
    foreach ($pkg in Get-ExtensionPackages $source) { $available[$pkg.id] = $pkg }
    foreach ($id in $P.extensionIds | Select-Object -Unique) {
        $pkg = $available[$id]
        if (!$pkg) { Write-Warn2 "模板中缺少扩展 $id，已跳过"; continue }
        # 禁用优先，保留按原商店 ID 命名目录的旧用法。白名单中的 ID 只认实际 ID。
        if ($disabled -contains $pkg.id -or $disabled -contains $pkg.folder) { continue }
        if ($allowed.Count -and $allowed -notcontains $pkg.id -and
            ($pkg.folder -match '^[a-p]{32}$' -or $allowed -notcontains $pkg.folder)) { continue }
        [pscustomobject]@{ id = $pkg.id; path = Join-Path $source $pkg.folder }
    }
}

function Initialize-ToolbarPins($P, $Enabled) {
    if (!$script:Cfg.extensions.pinnedToToolbar -or !$Enabled) { return }
    # 只在首次创建时写一个仅含固定列表的新文件，绝不读写用户已有偏好。
    $dir = Join-Path $P.userDataDir 'Default'
    if (Test-Path -LiteralPath $dir) { return }
    [void][IO.Directory]::CreateDirectory($dir)
    $pins = @($Enabled | ForEach-Object { $_.id })
    $json = ConvertTo-Json -Depth 4 -InputObject @{ extensions = @{ pinned_extensions = $pins } }
    $stream = [IO.File]::Open((Join-Path $dir 'Preferences'), 'CreateNew', 'Write', 'None')
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes($json)
        $stream.Write($bytes, 0, $bytes.Length)
    } finally { $stream.Dispose() }
    Write-Dim '已写入初始工具栏固定列表。若浏览器忽略该偏好，请在扩展菜单手动固定。'
}
