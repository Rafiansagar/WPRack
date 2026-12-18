# ============================================================================
#  cp-npm.ps1  -  the npm tab: plugins and themes with a package.json, and
#  their scripts, each run in a cmd window of its own.
#  Dot-sourced by the dashboard's bridge.ps1.
#
#  Node.js is the PC's own when it has one, else a portable copy in node\
#  (scripts\helper\get-node.ps1). The cmd files that start the windows go to
#  logs\npm\.
# ============================================================================

$script:NpmDir = Join-Path $script:BASE 'logs\npm'
$script:NpmSkipDirs = @('node_modules', 'vendor', '.git', '.github', '.svn')
$script:NodeVersions = @{}

# The folder that holds node.exe and npm.cmd, from the PC's PATH as Windows has it
# now (Node installed after the dashboard started counts too), or $null.
function Find-PcNode {
    $dirs = @(([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User'), $env:Path) -join ';' -split ';' |
        ForEach-Object { [Environment]::ExpandEnvironmentVariables($_.Trim().Trim('"')) } | Where-Object { $_ })
    foreach ($d in $dirs) {
        try { if ((Test-Path -LiteralPath (Join-Path $d 'node.exe')) -and (Test-Path -LiteralPath (Join-Path $d 'npm.cmd'))) { return $d.TrimEnd('\') } } catch { }
    }
    return $null
}

# A program's "--version", remembered while its file is unchanged.
function Get-ToolVersion([string]$exe) {
    try {
        $key = "$exe|$((Get-Item -LiteralPath $exe).LastWriteTimeUtc.Ticks)"
        if (-not $script:NodeVersions.ContainsKey($key)) {
            $v = "$(& $exe --version 2>$null | Select-Object -First 1)".Trim().TrimStart('v')
            $script:NodeVersions[$key] = $v
        }
        return $script:NodeVersions[$key]
    } catch { return '' }
}

# @{ source = 'pc' | 'portable' | ''; dir; node; npm }. The PC's own comes first.
function Get-NodeInfo {
    $src = ''; $dir = Find-PcNode
    if ($dir) { $src = 'pc' }
    else {
        $p = Join-Path $script:BASE 'node'
        if ((Test-Path -LiteralPath (Join-Path $p 'node.exe')) -and (Test-Path -LiteralPath (Join-Path $p 'npm.cmd'))) { $src = 'portable'; $dir = $p }
    }
    if (-not $src) { return [ordered]@{ source = ''; dir = ''; node = ''; npm = '' } }
    [ordered]@{ source = $src; dir = $dir; node = (Get-ToolVersion (Join-Path $dir 'node.exe')); npm = (Get-ToolVersion (Join-Path $dir 'npm.cmd')) }
}

# The name WordPress shows for a plugin (its main file's "Plugin Name:") or a
# theme (style.css's "Theme Name:"), or '' when there is none.
function Get-WpItemTitle([string]$kind, [string]$dir) {
    $files = if ($kind -eq 'themes') { @(Join-Path $dir 'style.css') } else { @(Get-ChildItem -LiteralPath $dir -Filter '*.php' -File -ErrorAction SilentlyContinue | Select-Object -First 30 | ForEach-Object { $_.FullName }) }
    $key = if ($kind -eq 'themes') { 'Theme Name' } else { 'Plugin Name' }
    foreach ($f in $files) {
        try {
            $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite')
            try { $buf = New-Object byte[] 8192; $n = $fs.Read($buf, 0, 8192) } finally { $fs.Dispose() }
            $m = [regex]::Match([Text.Encoding]::UTF8.GetString($buf, 0, $n), "(?mi)^[ \t/*#@]*$key\s*:\s*(.+?)\s*(\*/)?\s*$")
            if ($m.Success) { return $m.Groups[1].Value.Trim() }
        } catch { }
    }
    return ''
}

# Every plugin and theme folder of a site with a package.json, and those one level
# below one (an assets or src folder). Linked folders count: they are often where
# a plugin is being written.
function Get-NpmPackages([string]$name) {
    $wc = Join-Path $script:SitesDir "$name\public\wp-content"
    $out = New-Object Collections.Generic.List[object]
    foreach ($kind in 'plugins', 'themes') {
        $root = Join-Path $wc $kind
        if (-not (Test-Path -LiteralPath $root)) { continue }
        foreach ($d in [IO.Directory]::GetDirectories($root)) {
            $places = @($d)
            $title = $null
            try { $places += @([IO.Directory]::GetDirectories($d) | Where-Object { $script:NpmSkipDirs -notcontains [IO.Path]::GetFileName($_) }) } catch { }
            foreach ($p in $places) {
                $pj = Join-Path $p 'package.json'
                if (-not [IO.File]::Exists($pj)) { continue }
                $rel = "$kind/" + $p.Substring($root.Length + 1).Replace('\', '/')
                if ($null -eq $title) { $title = Get-WpItemTitle $kind $d }
                $sub = if ($p -ne $d) { [IO.Path]::GetFileName($p) } else { '' }
                $item = [ordered]@{ folder = $rel; path = $p; title = $title; sub = $sub; name = ''; version = ''; scripts = @(); nodeModules = [IO.Directory]::Exists((Join-Path $p 'node_modules')); lock = ''; error = '' }
                if ([IO.File]::Exists((Join-Path $p 'package-lock.json'))) { $item.lock = 'npm' }
                elseif ([IO.File]::Exists((Join-Path $p 'yarn.lock'))) { $item.lock = 'yarn' }
                elseif ([IO.File]::Exists((Join-Path $p 'pnpm-lock.yaml'))) { $item.lock = 'pnpm' }
                try {
                    $j = [IO.File]::ReadAllText($pj) | ConvertFrom-Json
                    $item.name = "$($j.name)"; $item.version = "$($j.version)"
                    if ($j.scripts) { $item.scripts = @($j.scripts.PSObject.Properties | ForEach-Object { [ordered]@{ name = $_.Name; cmd = "$($_.Value)" } }) }
                } catch { $item.error = "package.json can't be read: it isn't valid JSON." }
                $out.Add($item)
            }
        }
    }
    return $out
}

# ---- running a script --------------------------------------------------------
# A script runs in a cmd window of its own, not inside WPRack: the window is the
# terminal (colors, prompts, Ctrl+C), and it stays open at a prompt afterwards
# with the same Node.js on PATH. "@install" is npm install.
function Open-NpmTerminal([string]$site, [string]$folder, [string]$script) {
    $node = Get-NodeInfo
    if (-not $node.source) { throw 'Node.js is not there. Download it first.' }
    $pkg = Get-NpmPackages $site | Where-Object { $_.folder -eq $folder } | Select-Object -First 1
    if (-not $pkg) { throw "$folder has no package.json any more." }
    if ($script -ne '@install' -and -not ($pkg.scripts | Where-Object { $_.name -ceq $script })) { throw "package.json has no script named '$script'." }
    # Never in a .cmd file: these would change what runs.
    if ("$script$($pkg.path)$($node.dir)" -match '["%\r\n]') { throw 'its name or folder has a character npm commands here cannot take (" or %).' }
    $label = if ($script -eq '@install') { 'npm install' } else { "npm run $script" }
    $safe = { param($t) [regex]::Replace($t, '([&|<>()^])', '^$1') }
    $b = [Security.Cryptography.MD5]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes("$site|$folder|$script".ToLowerInvariant()))
    $id = -join ($b[0..7] | ForEach-Object { $_.ToString('x2') })
    New-Item -ItemType Directory -Force -Path $script:NpmDir | Out-Null
    $cmd = Join-Path $script:NpmDir "$id.cmd"
    $lines = @(
        '@echo off'
        "title $(& $safe "$label - $site/$folder")"
        "set `"PATH=$($node.dir);%PATH%`""
        'set "NO_UPDATE_NOTIFIER=1"', 'set "npm_config_update_notifier=false"', 'set "npm_config_fund=false"'
    )
    # The portable copy keeps its downloads in the stack folder too.
    if ($node.source -eq 'portable') { $lines += "set `"npm_config_cache=$(Join-Path $node.dir 'npm-cache')`"" }
    $lines += @(
        "cd /d `"$($pkg.path)`""
        "echo ^> $(& $safe $label)   (Node.js $($node.node), npm $($node.npm))"
        'echo.'
        $(if ($script -eq '@install') { 'call npm install' } else { "call npm run `"$script`"" })
    )
    [IO.File]::WriteAllText($cmd, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding $false))
    # Through "start", whose cmd exits at once: the window isn't the dashboard's child,
    # so nothing that ends the dashboard (with its children) closes it.
    Start-Process cmd.exe -ArgumentList "/d /c start `"`" /D `"$($pkg.path)`" cmd.exe /k `"$cmd`"" -WindowStyle Hidden | Out-Null
}
