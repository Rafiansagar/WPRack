# ============================================================================
#  cp-npm.ps1  -  the npm tab: plugins and themes with a package.json, and
#  their scripts, each run in a cmd window of its own, or hidden for an AI app.
#  Dot-sourced by the dashboard's bridge.ps1.
#
#  Node.js is the PC's own when it has one, else a portable copy in node\
#  (scripts\helper\get-node.ps1). The cmd files that start them go to logs\npm\.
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
# Checks what was asked for and writes the cmd file that runs it. "@install" is
# npm install. Returns @{ cmd; path; label; nodeModules }.
function New-NpmCmd([string]$site, [string]$folder, [string]$script, [switch]$Hidden) {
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
    $cmd = Join-Path $script:NpmDir "$id$(if ($Hidden) { '-mcp' }).cmd"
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
    if ($Hidden) { $lines = @('@echo off', 'set "NO_COLOR=1"', 'set "FORCE_COLOR=0"') + $lines[2..($lines.Count - 1)] + 'exit /b %errorlevel%' }
    [IO.File]::WriteAllText($cmd, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding $false))
    return @{ cmd = $cmd; path = $pkg.path; label = $label; nodeModules = $pkg.nodeModules }
}

# The npm tab's way: a cmd window of its own, not inside WPRack. The window is the
# terminal (colors, prompts, Ctrl+C), and it stays open at a prompt afterwards
# with the same Node.js on PATH.
function Open-NpmTerminal([string]$site, [string]$folder, [string]$script) {
    $c = New-NpmCmd $site $folder $script
    # Through "start", whose cmd exits at once: the window isn't the dashboard's child,
    # so nothing that ends the dashboard (with its children) closes it.
    Start-Process cmd.exe -ArgumentList "/d /c start `"`" /D `"$($c.path)`" cmd.exe /k `"$($c.cmd)`"" -WindowStyle Hidden | Out-Null
}

# Whether a script is one that keeps running until it's closed (a watcher or a dev
# server), by its name or command, or those of the scripts it starts.
function Test-NpmWatch($pkg, [string]$script, [string[]]$seen = @()) {
    if ($seen -ccontains $script) { return $false }
    $cmd = "$(($pkg.scripts | Where-Object { $_.name -ceq $script } | Select-Object -First 1).cmd)"
    if ($script -match '^(start|dev|develop|watch|serve)([:_-]|$)' -or $cmd -match '(?<!no-)\bwatch\b|\s-w(\s|$)|\bserve\b|dev-server|browser-sync|nodemon|wp-scripts\s+start|\bvite(\s+(dev|--)|\s*$)') { return $true }
    if ($cmd -notmatch '\b(npm|npm-run-all|run-p|run-s|yarn|pnpm|concurrently)\b') { return $false }
    foreach ($word in ($cmd -split '[\s"'';&|]+')) {
        $word = $word -replace '^npm:', '' -replace '\*+', '*'
        if (-not $word -or $word -match '[\[\]?]') { continue }
        foreach ($s in $pkg.scripts) { if ($s.name -clike $word -and (Test-NpmWatch $pkg $s.name ($seen + $script))) { return $true } }
    }
    return $false
}

# The end of a run's output, without colors and redrawn lines.
function Get-NpmOutput([int]$lines) {
    $f = Join-Path $script:NpmDir 'mcp-output.log'
    if (-not (Test-Path -LiteralPath $f)) { return @() }
    $fs = [IO.File]::Open($f, 'Open', 'Read', 'ReadWrite')
    try {
        $n = [int][Math]::Min($fs.Length, 65536); [void]$fs.Seek(-$n, 'End')
        $buf = New-Object byte[] $n; $n = $fs.Read($buf, 0, $n)
    } finally { $fs.Dispose() }
    $text = [Text.Encoding]::UTF8.GetString($buf, 0, $n) -replace '\x1b\[[0-9;?]*[A-Za-z]', ''
    return @($text -split '\r?\n' | ForEach-Object { ($_ -split '\r')[-1].TrimEnd() } | Where-Object { $_ } | ForEach-Object { if ($_.Length -gt 500) { $_.Substring(0, 500) + '...' } else { $_ } } | Select-Object -Last $lines)
}

# The MCP way, as a job: hidden, with its output in logs\npm\mcp-output.log.
# $arg: "<site>|<folder>|<script>". Nobody can press Ctrl+C here, so a run that
# goes quiet or never ends is stopped.
function Invoke-NpmScript([string]$arg, [double]$quietMinutes = 5, [double]$maxMinutes = 20) {
    $site, $folder, $script = $arg -split '\|', 3
    try { $c = New-NpmCmd $site $folder $script -Hidden }
    catch { Write-Log "npm FAILED in $site/$folder - $($_.Exception.Message)" 'err'; return }
    $what = "$($c.label) in $site/$folder"
    $log = Join-Path $script:NpmDir 'mcp-output.log'
    [IO.File]::WriteAllText($log, '')
    Write-Log "Running $what..."
    $si = New-Object Diagnostics.ProcessStartInfo 'cmd.exe', "/d /s /c `"`"$($c.cmd)`" <nul >`"$log`" 2>&1`""
    $si.UseShellExecute = $false; $si.CreateNoWindow = $true; $si.WorkingDirectory = $c.path
    $p = [Diagnostics.Process]::Start($si)
    $clock = [Diagnostics.Stopwatch]::StartNew(); $size = 0; $quiet = 0; $why = ''
    while (-not $p.WaitForExit(500)) {
        $now = (New-Object IO.FileInfo $log).Length
        if ($now -ne $size) {
            $size = $now; $quiet = $clock.Elapsed.TotalMinutes
            $last = "$(@(Get-NpmOutput 1)[0])"
            $shared.Progress = @{ pct = -1; text = $(if ($last.Length -gt 120) { $last.Substring(0, 120) + '...' } else { $last }) }
        }
        if ($clock.Elapsed.TotalMinutes - $quiet -ge $quietMinutes) { $why = "it printed nothing for $quietMinutes minutes" }
        elseif ($clock.Elapsed.TotalMinutes -ge $maxMinutes) { $why = "it ran for $maxMinutes minutes" }
        if ($why) { & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null; [void]$p.WaitForExit(5000); break }
    }
    $shared.Progress = $null
    $took = if ($clock.Elapsed.TotalSeconds -lt 90) { "$([int]$clock.Elapsed.TotalSeconds) s" } else { "$([Math]::Round($clock.Elapsed.TotalMinutes, 1)) min" }
    if ($why) { Write-Log "$what was stopped: $why." 'err' }
    elseif ($p.ExitCode -ne 0) {
        Write-Log "$what FAILED after $took (exit code $($p.ExitCode)). Output: logs\npm\mcp-output.log" 'err'
        if (-not $c.nodeModules -and $script -ne '@install') { Write-Log '  node_modules is missing there; run npm install first.' 'warn' }
    } else { Write-Log "$what finished in $took." 'ok' }
    $p.Dispose()
}
