# ============================================================================
#  platform.ps1  -  Windows or Linux
#  Windows runs the stack's own programs (nginx.exe, mysqld.exe, php-cgi.exe,
#  mailpit.exe) straight from the stack folder, as it always has.
#  Linux runs the same parts in Docker, from their official images:
#    mysql    mysql:<version>             MySQL on 127.0.0.1:3307
#    php      wprack-php:<version>        php:<version>-fpm with WordPress's
#                                         extensions, built once by setup
#    nginx    nginx:<version>             sites, phpMyAdmin, port 80 (or the next free)
#    mailpit  axllent/mailpit:v<version>  mail catcher
#  Every container uses the host's network (same ports as on Windows, and a
#  new site's port needs no container change) and sees the stack folder at the
#  same path as the host, so config files, logs and wp-config paths read the
#  same inside and out. PHP, MySQL and Mailpit run as the signed-in user, so
#  their files stay that user's own.
#  The stack's usual program paths hold small scripts on Linux (php/php,
#  mysql/bin/mysql, nginx/nginx...) that run the program in its container
#  (docker/run), so the rest of WPRack calls them as it calls the exes.
#  Dot-sourced by bridge.ps1, the helpers and setup; $script:BASE may be unset.
# ============================================================================

$script:OnLinux = [bool](Get-Variable -Name IsLinux -ValueOnly -ErrorAction SilentlyContinue)

# A Windows program path as this system names it: 'mysql\bin\mysqld.exe' stays
# as it is on Windows and is 'mysql\bin\mysqld' on Linux. PHP's server is
# php-cgi on Windows and php-fpm on Linux.
function Exe([string]$rel) {
    if (-not $script:OnLinux) { return $rel }
    return ($rel -replace 'php-cgi\.exe$', 'php-fpm' -replace '\.exe$', '')
}

# Temporary files the stack's programs read: inside the stack folder on Linux,
# because only that folder is seen by the containers.
function Set-StackTemp([string]$base) {
    if (-not $script:OnLinux -or -not $base) { return }
    $t = Join-Path $base 'tmp'
    if (-not (Test-Path -LiteralPath $t)) { New-Item -ItemType Directory -Force -Path $t | Out-Null }
    $env:TEMP = $t
}

# The address other devices on the network reach this computer at.
function Get-HostIp {
    if (-not $script:OnLinux) {
        $ip = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -ne $null -and $_.NetAdapter.Status -eq 'Up' } | Select-Object -First 1).IPv4Address.IPAddress
        if ($ip) { return $ip } else { return '127.0.0.1' }
    }
    try {
        foreach ($n in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            if ($n.OperationalStatus -ne 'Up' -or $n.NetworkInterfaceType -eq 'Loopback') { continue }
            if ($n.Name -match '^(docker|br-|veth|virbr|lxc|cni|flannel|tun|tap)') { continue }
            $p = $n.GetIPProperties()
            if (-not @($p.GatewayAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' }).Count) { continue }
            $a = $p.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' } | Select-Object -First 1
            if ($a) { return $a.Address.ToString() }
        }
    } catch { }
    return '127.0.0.1'
}

# Opens a folder, a file or a link the desktop's own way. $false when this
# Linux has no opener (xdg-open or gio).
function Open-Path([string]$target) {
    if (-not $script:OnLinux) { Start-Process explorer.exe $target; return $true }
    if (Get-Command xdg-open -CommandType Application -ErrorAction SilentlyContinue) { Start-Detached @('xdg-open', $target); return $true }
    if (Get-Command gio -CommandType Application -ErrorAction SilentlyContinue) { Start-Detached @('gio', 'open', $target); return $true }
    return $false
}

# Linux: runs a program on its own, in its own session with its output thrown
# away, so it outlives WPRack and nothing waits on it. Each argument goes as it
# is (Start-Process would join them and split them again on spaces).
function Start-Detached([string[]]$argv) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo 'sh'
    $run = 'exec </dev/null >/dev/null 2>&1; command -v setsid >/dev/null && exec setsid "$@"; exec "$@"'
    foreach ($a in @('-c', $run, 'sh') + $argv) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    [void][System.Diagnostics.Process]::Start($psi)
}

# ---- editors (Linux) -------------------------------------------------------------
# A terminal to run Vim in, as the command line that runs what follows it.
function Find-Terminal {
    $flags = [ordered]@{
        'x-terminal-emulator' = @('-e'); ptyxis = @('--'); kgx = @('--'); 'gnome-terminal' = @('--'); konsole = @('-e')
        'xfce4-terminal' = @('-x'); kitty = @(); alacritty = @('-e'); wezterm = @('start', '--'); foot = @(); xterm = @('-e')
    }
    $names = @(); if ($env:TERMINAL) { $names += $env:TERMINAL }
    foreach ($n in $names + @($flags.Keys)) {
        $c = Get-Command $n -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $c) { continue }
        $leaf = Split-Path -Leaf $n
        return @($c.Source) + $(if ($flags.Contains($leaf)) { $flags[$leaf] } else { @('-e') })
    }
}

# The editors on this PC: @{ code|codium|vim = @{ label; cmd = the command
# line before the file; vim = line as +N } }. Found once, at start.
function Find-Editors {
    $e = [ordered]@{}
    $app = { param($n) (Get-Command $n -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source }
    $hasFlatpak = [bool](Get-Command flatpak -CommandType Application -ErrorAction SilentlyContinue)
    $flat = { param($id) if (-not $hasFlatpak) { return $false }; & flatpak info $id *> $null; $LASTEXITCODE -eq 0 }
    if ($p = & $app 'code') { $e.code = @{ label = 'VS Code'; cmd = @($p) } }
    elseif (& $flat 'com.visualstudio.code') { $e.code = @{ label = 'VS Code'; cmd = @('flatpak', 'run', 'com.visualstudio.code') } }
    if ($p = & $app 'codium') { $e.codium = @{ label = 'VSCodium'; cmd = @($p) } }
    elseif ($p = & $app 'code-oss') { $e.codium = @{ label = 'Code - OSS'; cmd = @($p) } }
    elseif (& $flat 'com.vscodium.codium') { $e.codium = @{ label = 'VSCodium'; cmd = @('flatpak', 'run', 'com.vscodium.codium') } }
    # Vim: $VISUAL or $EDITOR when it is a Vim, else gvim (its own window), else nvim or vim in a terminal.
    $mine = foreach ($v in $env:VISUAL, $env:EDITOR) { if ($v) { $t = @("$v".Trim() -split '\s+'); if ((Split-Path -Leaf $t[0]) -match '^(n?vim?|gvim)$' -and (& $app $t[0])) { , $t; break } } }
    $term = Find-Terminal
    if ($mine -and ((Split-Path -Leaf $mine[0]) -eq 'gvim' -or $term)) {
        $gui = (Split-Path -Leaf $mine[0]) -eq 'gvim'
        $e.vim = @{ label = $(if ($mine[0] -match 'nvim$') { 'Neovim' } else { 'Vim' }); cmd = $(if ($gui) { @($mine) } else { @($term) + @($mine) }); vim = $true }
    } elseif ($p = & $app 'gvim') { $e.vim = @{ label = 'Vim'; cmd = @($p); vim = $true } }
    elseif ($term) {
        if ($p = & $app 'nvim') { $e.vim = @{ label = 'Neovim'; cmd = @($term) + @($p); vim = $true } }
        elseif ($p = & $app 'vim') { $e.vim = @{ label = 'Vim'; cmd = @($term) + @($p); vim = $true } }
    }
    return $e
}

# ---- Docker (Linux) ------------------------------------------------------------
# What stands in the way of using Docker, as log lines; empty when it is ready.
function Get-DockerProblem {
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        return @('Docker is not installed. WPRack runs MySQL, PHP and Nginx in Docker on Linux.') + @(Get-DockerInstallHint)
    }
    $code = 0
    try { $out = (& docker info --format '{{.ServerVersion}}' 2>&1 | ForEach-Object { "$_" }) -join ' '; $code = $LASTEXITCODE }
    catch { return @("The docker command here does not run ($($_.Exception.Message.Split([char]10)[0])).") + @(Get-DockerInstallHint) }
    if ($code -ne 0) {
        if ($out -match 'permission denied') {
            return @('Docker is installed, but this user may not use it yet.',
                     'Run once:  sudo usermod -aG docker $USER  - then sign out and back in.')
        }
        return @('Docker is installed but not running.', 'Start it:  sudo systemctl enable --now docker  (or open Docker Desktop).')
    }
    & docker compose version 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { return @('Docker Compose (the "docker compose" command) is missing.') + @(Get-DockerInstallHint) }
    return @()
}

function Get-DockerInstallHint {
    $id = ''
    if (Test-Path '/etc/os-release') {
        $t = Get-Content -Raw '/etc/os-release'
        $m = [regex]::Match($t, '(?m)^ID_LIKE="?([^"\r\n]+)'); if ($m.Success) { $id = $m.Groups[1].Value }
        $m = [regex]::Match($t, '(?m)^ID="?([^"\r\n]+)');      if ($m.Success) { $id = "$($m.Groups[1].Value) $id" }
    }
    $after = 'sudo systemctl enable --now docker && sudo usermod -aG docker $USER  - then sign out and back in.'
    if ($id -match 'arch')            { return @('Install it:  sudo pacman -S docker docker-compose', "Then:  $after") }
    if ($id -match 'fedora|rhel')     { return @('Install it:  sudo dnf install docker-ce docker-compose-plugin  (docs.docker.com/engine/install)', "Then:  $after") }
    if ($id -match 'suse')            { return @('Install it:  sudo zypper install docker docker-compose', "Then:  $after") }
    if ($id -match 'ubuntu|debian')   { return @('Install it:  sudo apt install docker.io docker-compose-v2  (Debian 12: docker-compose)', "Then:  $after") }
    return @('Install Docker Engine with the compose plugin: docs.docker.com/engine/install', "Then:  $after")
}

# Containers of one stack folder share a Compose project named after it, so
# two stack folders never touch each other's containers.
function Get-DockerProject([string]$base) {
    $b = $base.TrimEnd('/')
    $sha = [Security.Cryptography.SHA1]::Create()
    try { $h = -join ($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($b)) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
    return 'wprack-' + $h.Substring(0, 10)
}

# Process names WPRack uses for its parts, and their Docker services.
$script:DockerService = @{ mysqld = 'mysql'; 'php-cgi' = 'php'; 'php-fpm' = 'php'; nginx = 'nginx'; mailpit = 'mailpit' }

# Running WPRack containers: @{ '<stack folder>' = @('mysql','php',...) }.
# Read at most once a second: the dashboard asks for status often.
$script:DockerPs = $null
$script:DockerPsAt = [DateTime]::MinValue
function Get-DockerRunning([switch]$Fresh) {
    if (-not $Fresh -and $null -ne $script:DockerPs -and ((Get-Date) - $script:DockerPsAt).TotalMilliseconds -lt 1000) { return $script:DockerPs }
    $map = @{}
    # No Docker (or none that runs) simply means nothing of the stack is running.
    $ok = $false
    try { $lines = & docker ps --filter 'label=wprack.base' --format '{{.Label "wprack.base"}}|{{.Label "com.docker.compose.service"}}' 2>$null; $ok = $LASTEXITCODE -eq 0 } catch { }
    if ($ok) {
        foreach ($l in @($lines)) {
            $i = "$l".LastIndexOf('|'); if ($i -lt 1) { continue }
            $b = "$l".Substring(0, $i); $s = "$l".Substring($i + 1)
            if (-not $map.ContainsKey($b)) { $map[$b] = New-Object Collections.ArrayList }
            [void]$map[$b].Add($s)
        }
    }
    $script:DockerPs = $map
    $script:DockerPsAt = Get-Date
    return $map
}

function Test-DockerService([string]$svc) {
    $m = Get-DockerRunning
    $b = $script:BASE.TrimEnd('/')
    return [bool]($m.ContainsKey($b) -and $m[$b].Contains($svc))
}

# Image names from versions.json (PHP: the version setup built, php/version.txt).
function Get-DockerImages([string]$base) {
    . (Join-Path $base 'scripts\helper\versions.ps1')
    $V = Get-StackVersions $base
    $phpFile = Join-Path $base 'php\version.txt'
    $php = if (Test-Path -LiteralPath $phpFile) { "$(Get-Content -LiteralPath $phpFile -TotalCount 1)".Trim() } else { $V.php.default }
    [ordered]@{
        mysql   = Expand-VersionUrl $V.mysql.image $V.mysql.version
        php     = "wprack-php:$php"
        nginx   = Expand-VersionUrl $V.nginx.image $V.nginx.version
        mailpit = Expand-VersionUrl $V.mailpit.image $V.mailpit.version
    }
}

function Get-UserIds {
    $u = "$(& id -u)".Trim(); $g = "$(& id -g)".Trim()
    return "$u`:$g"
}

# docker/compose.json for this stack: one service per part, with the command
# line each needs now (MySQL's tuning flags, PHP's extra ini folder).
function Write-ComposeFile([hashtable]$cmd, [hashtable]$envs) {
    $b = $script:BASE.TrimEnd('/')
    $img = Get-DockerImages $b
    $proj = Get-DockerProject $b
    $ids = Get-UserIds
    $svc = [ordered]@{}
    $entry = @{ mysql = 'mysqld'; php = 'php-fpm'; nginx = 'nginx'; mailpit = '/mailpit' }
    foreach ($s in 'mysql', 'php', 'nginx', 'mailpit') {
        $d = [ordered]@{
            image          = $img[$s]
            container_name = "$proj-$s"
            network_mode   = 'host'
            entrypoint     = @($entry[$s])
            command        = @($cmd[$s])
            volumes        = @("$b`:$b")
            working_dir    = $b
            labels         = [ordered]@{ 'wprack.base' = $b }
            environment    = [ordered]@{ HOME = '/tmp' }
        }
        # Nginx stays root inside its container: it needs port 80, and reads the
        # site files wherever the home folder's permissions allow.
        if ($s -ne 'nginx') { $d.user = $ids }
        if ($envs -and $envs[$s]) { foreach ($k in $envs[$s].Keys) { $d.environment[$k] = $envs[$s][$k] } }
        if ($s -eq 'mysql') { $d.stop_grace_period = '120s' }
        if ($s -eq 'nginx') { $d.stop_signal = 'SIGQUIT' }
        $svc[$s] = $d
    }
    $doc = [ordered]@{ name = $proj; services = $svc }
    $dir = Join-Path $b 'docker'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $file = Join-Path $dir 'compose.json'
    [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $doc -Depth 8), (New-Object Text.UTF8Encoding $false))
    return $file
}

# The command lines kept between starts (docker/commands.json), so starting one
# part rewrites the compose file without changing the others.
function Get-DockerCommands {
    $f = Join-Path $script:BASE 'docker\commands.json'
    $c = @{ cmd = @{}; env = @{} }
    if (Test-Path -LiteralPath $f) {
        try {
            $j = Get-Content -Raw -LiteralPath $f | ConvertFrom-Json
            foreach ($p in $j.cmd.PSObject.Properties) { $c.cmd[$p.Name] = @($p.Value) }
            foreach ($p in $j.env.PSObject.Properties) { $e = @{}; foreach ($q in $p.Value.PSObject.Properties) { $e[$q.Name] = "$($q.Value)" }; $c.env[$p.Name] = $e }
        } catch { }
    }
    return $c
}

# Starts one part ('mysqld', 'php-cgi', 'nginx', 'mailpit') in its container
# with this command line. Returns $true when Docker started it.
function Start-DockerService([string]$name, [string[]]$command, [hashtable]$environment) {
    $s = $script:DockerService[$name]
    $c = Get-DockerCommands
    $c.cmd[$s] = @($command)
    $c.env[$s] = if ($environment) { $environment } else { @{} }
    $b = $script:BASE.TrimEnd('/')
    foreach ($k in 'mysql', 'php', 'nginx', 'mailpit') { if (-not $c.cmd.ContainsKey($k)) { $c.cmd[$k] = @() } }
    [IO.File]::WriteAllText((Join-Path $b 'docker\commands.json'), (ConvertTo-Json -InputObject $c -Depth 6), (New-Object Text.UTF8Encoding $false))
    $file = Write-ComposeFile $c.cmd $c.env
    $out = & docker compose -f $file up -d --no-deps --force-recreate $s 2>&1 | ForEach-Object { "$_" }
    $ok = $LASTEXITCODE -eq 0
    $script:DockerPsAt = [DateTime]::MinValue
    if (-not $ok) { Write-Log "  Docker could not start $s`: $((@($out) | Select-Object -Last 3) -join ' ')" 'err' }
    return $ok
}

# Stops one part's container (and its processes with it).
function Stop-DockerService([string]$name, [int]$timeout = 10) {
    $s = $script:DockerService[$name]
    $file = Join-Path $script:BASE 'docker\compose.json'
    try {
        if (Test-Path -LiteralPath $file) { & docker compose -f $file stop -t $timeout $s 2>&1 | Out-Null }
        else { & docker stop -t $timeout "$(Get-DockerProject $script:BASE)-$s" 2>&1 | Out-Null }
    } catch { }
    $script:DockerPsAt = [DateTime]::MinValue
}

# The last lines a part printed, for the log when it did not come up.
function Get-DockerLogTail([string]$name, [int]$lines = 3) {
    $c = "$(Get-DockerProject $script:BASE)-$($script:DockerService[$name])"
    $out = try { & docker logs --tail $lines $c 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ } } catch { @() }
    return (@($out) -join ' | ')
}

# ---- ports (Linux) -------------------------------------------------------------
# Containers share the host's network, so a port the system already uses (its
# own nginx or Apache on 80, a dev server on 8080) is not free for the stack.

# Who listens on a port: 'nginx (pid 812)', 'another program', or '' when free.
# ss names processes of this user only; root's show as another program.
function Get-PortOwner([int]$port) {
    if (Get-Command ss -ErrorAction SilentlyContinue) {
        $lines = @(& ss -Hltnp "sport = :$port" 2>$null | Where-Object { "$_".Trim() })
        if ($LASTEXITCODE -eq 0) {
            if (-not $lines.Count) { return '' }
            $m = [regex]::Match(($lines -join ' '), 'users:\(\("([^"]+)",pid=(\d+)')
            if ($m.Success) { return "$($m.Groups[1].Value) (pid $($m.Groups[2].Value))" }
            return 'another program'
        }
    }
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
        $busy = $iar.AsyncWaitHandle.WaitOne(250) -and $c.Connected
        $c.Close()
        if ($busy) { return 'another program' }
    } catch { }
    return ''
}

# Nginx's own ports, checked before it starts. The home page (80) and
# phpMyAdmin (8080) move to the next free port when theirs is taken; a site's
# taken port is reported. Returns @{ text; level } lines for the log.
function Update-NginxPorts([string]$base) {
    $b = $base.TrimEnd('/')
    $m = Get-DockerRunning -Fresh
    if ($m.ContainsKey($b) -and $m[$b].Contains('nginx')) { return }   # its ports are ours
    $main = Join-Path $b 'nginx/conf/nginx.conf'
    $pma  = Join-Path $b 'config/nginx/phpmyadmin.conf'
    $sites = @(Get-ChildItem -LiteralPath (Join-Path $b 'config/nginx') -Filter *.conf -File -ErrorAction SilentlyContinue | Where-Object { $_.FullName -ne $pma })
    $taken = @(3307, 9000, 1025, 8025)
    foreach ($f in $sites) { foreach ($x in [regex]::Matches((Get-Content -Raw -LiteralPath $f.FullName), 'listen\s+(\d+)')) { $taken += [int]$x.Groups[1].Value } }
    $parts = @(
        @{ file = $main; pattern = '(listen\s+)(\d+)(\s+default_server)'; label = 'home page'; from = @(80) + (8000..8079) },
        @{ file = $pma;  pattern = '(listen\s+)(\d+)(\s*;)';              label = 'phpMyAdmin'; from = 8080..8099 }
    )
    foreach ($p in $parts) {
        if (-not (Test-Path -LiteralPath $p.file)) { continue }
        $txt = Get-Content -Raw -LiteralPath $p.file
        $cur = [regex]::Match($txt, $p.pattern)
        if (-not $cur.Success) { continue }
        $port = [int]$cur.Groups[2].Value
        $owner = Get-PortOwner $port
        if (-not $owner -and $taken -notcontains $port) { $taken += $port; continue }
        $new = $p.from | Where-Object { $taken -notcontains $_ -and -not (Get-PortOwner $_) } | Select-Object -First 1
        if (-not $new) { @{ text = "  Port $port ($($p.label)) is used by $owner, and no free port was found near it."; level = 'err' }; continue }
        $txt = $txt -replace $p.pattern, ('${1}' + $new + '${3}')
        [IO.File]::WriteAllText($p.file, $txt, (New-Object Text.UTF8Encoding $false))
        $taken += $new
        $why = if ($owner) { "is used by $owner" } else { 'belongs to another part of the stack' }
        @{ text = "  Port $port $why - WPRack's $($p.label) moves to port $new."; level = 'warn' }
    }
    foreach ($f in $sites) {
        foreach ($x in [regex]::Matches((Get-Content -Raw -LiteralPath $f.FullName), 'listen\s+(\d+)')) {
            $owner = Get-PortOwner ([int]$x.Groups[1].Value)
            if ($owner) { @{ text = "  Port $($x.Groups[1].Value) (site $($f.BaseName)) is used by $owner - Nginx cannot start until it is free."; level = 'err' } }
        }
    }
}

# ---- program scripts (Linux) ---------------------------------------------------
# docker/run runs a program in its part's container: inside the running one
# when it is up, else in a throwaway one from the same image. The stack folder
# is at the same path inside, the user the same (Nginx: root, as it runs).
$script:DockerRunScript = @'
#!/bin/sh
# WPRack (Linux): runs one of the stack's programs in its Docker container.
#   docker/run <service> <program> [arguments]
# Written by scripts/platform.ps1. The stack folder is at the same path inside.
svc=$1; shift
BASE=$(cd "$(dirname "$0")/.." && pwd)
img=$(sed -n "s/^$svc=//p" "$BASE/docker/images.txt" 2>/dev/null)
[ -n "$img" ] || { echo "WPRack: no Docker image set for $svc - run setup." >&2; exit 127; }
user="$(id -u):$(id -g)"
[ "$svc" = nginx ] && user=0:0
case "$PWD" in "$BASE"|"$BASE"/*) wd=$PWD ;; *) wd=$BASE ;; esac
scan=${PHP_INI_SCAN_DIR:-/usr/local/etc/php/conf.d}
tty=; [ -t 0 ] && [ -t 1 ] && tty=-t
id=$(docker ps -q --filter "label=wprack.base=$BASE" --filter "label=com.docker.compose.service=$svc" 2>/dev/null | head -n 1)
if [ -n "$id" ]; then
  exec docker exec -i $tty -u "$user" -w "$wd" -e HOME=/tmp -e PHP_INI_SCAN_DIR="$scan" "$id" "$@"
fi
prog=$1; shift
exec docker run --rm -i $tty --network host -u "$user" -v "$BASE:$BASE" -w "$wd" -e HOME=/tmp -e PHP_INI_SCAN_DIR="$scan" --entrypoint "$prog" "$img" "$@"
'@

# The scripts at the stack's usual program paths, for the parts named
# ('mysql', 'php', 'nginx', 'mailpit', 'wp'); docker/run and docker/images.txt every time.
function Write-DockerWrappers([string]$base, [string[]]$parts) {
    $b = $base.TrimEnd('/')
    $enc = New-Object Text.UTF8Encoding $false
    $dir = Join-Path $b 'docker'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $files = @(Join-Path $dir 'run')
    [IO.File]::WriteAllText($files[0], $script:DockerRunScript.Replace("`r`n", "`n") + "`n", $enc)
    $img = Get-DockerImages $b
    [IO.File]::WriteAllText((Join-Path $dir 'images.txt'), (($img.Keys | ForEach-Object { "$_=$($img[$_])" }) -join "`n") + "`n", $enc)

    $top = 'b=$(cd "$(dirname "$0")/.." && pwd)'
    $map = [ordered]@{}
    if ($parts -contains 'mysql') {
        foreach ($p in 'mysqld', 'mysql', 'mysqldump', 'mysqladmin') { $map["mysql/bin/$p"] = "exec `"`$(dirname `"`$0`")/../../docker/run`" mysql $p `"`$@`"" }
    }
    if ($parts -contains 'php') {
        $map['php/php']     = 'exec "$(dirname "$0")/../docker/run" php php "$@"'
        $map['php/php-fpm'] = 'exec "$(dirname "$0")/../docker/run" php php-fpm "$@"'
    }
    if ($parts -contains 'nginx') {
        $map['nginx/nginx'] = "$top`nexec `"`$b/docker/run`" nginx nginx -p `"`$b/nginx/`" -c conf/nginx.conf -e logs/error.log `"`$@`""
    }
    if ($parts -contains 'mailpit') { $map['mailpit/mailpit'] = 'exec "$(dirname "$0")/../docker/run" mailpit /mailpit "$@"' }
    if ($parts -contains 'wp')      { $map['wp-cli/wp'] = "$top`nexec `"`$b/php/php`" `"`$b/wp-cli/wp-cli.phar`" `"`$@`"" }
    foreach ($rel in $map.Keys) {
        $f = Join-Path $b $rel
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $f) | Out-Null
        [IO.File]::WriteAllText($f, "#!/bin/sh`n# WPRack (Linux): runs this program in its Docker container (docker/run).`n$($map[$rel])`n", $enc)
        $files += $f
    }
    & chmod +x @files
}

# ---- Docker access (Linux) -------------------------------------------------------
# Docker answers only root and members of the docker group. Fix Docker access
# asks for the password once, through the desktop's own dialog (pkexec), and
#   - adds this user to the docker group (every session from the next sign-in)
#   - lets this user use Docker's socket right away (an ACL, until Docker restarts)
# so nobody has to sign out first. Without setfacl, the dashboard restarts
# itself with the group instead (sg docker). Being in the group means being
# able to run anything as root through Docker; the dashboard says so first.

# What the status shows: $null when Docker is ready, else
# @{ problem = 'permission'|'other'; text = <first line>; canGrant = <bool> }.
# Read at most every 5 seconds (docker info takes a moment).
$script:DockerStatus = $null
$script:DockerStatusAt = [DateTime]::MinValue
function Get-DockerStatus([switch]$Fresh) {
    if (-not $Fresh -and ((Get-Date) - $script:DockerStatusAt).TotalSeconds -lt 5) { return $script:DockerStatus }
    $p = @(Get-DockerProblem)
    $script:DockerStatus = if (-not $p.Count) { $null } else {
        $perm = $p[0] -match 'may not use it'
        [ordered]@{
            problem  = $(if ($perm) { 'permission' } else { 'other' })
            text     = $p[0]
            hint     = @($p | Select-Object -Skip 1)
            canGrant = [bool]($perm -and (Get-Command pkexec -ErrorAction SilentlyContinue) -and ($env:DISPLAY -or $env:WAYLAND_DISPLAY))
        }
    }
    $script:DockerStatusAt = Get-Date
    return $script:DockerStatus
}

# Is the user in the docker group in /etc/group (this process may not have it yet)?
function Test-DockerGroupMember([string]$user) {
    $line = "$(& getent group docker 2>$null)".Trim()
    if (-not $line) { return $false }
    return (@($line.Split(':')[-1].Split(',') | ForEach-Object { $_.Trim() }) -contains $user)
}

# Adds this user to the docker group, asking for the password with pkexec.
# Returns $true when the user is in the group afterwards.
function Grant-DockerAccess {
    $user = "$(& id -un)".Trim()
    if (-not (Get-Command pkexec -ErrorAction SilentlyContinue)) {
        Write-Log "No password dialog on this computer (pkexec). Run once in a terminal:  sudo usermod -aG docker $user  - then sign out and back in." 'err'
        return $false
    }
    Write-Log "Asking for your password to add $user to the docker group..." ; Flush-UI
    $script = 'getent group docker >/dev/null || groupadd docker; usermod -aG docker "$1" || exit 1; ' +
              'for s in /var/run/docker.sock /run/docker.sock; do [ -S "$s" ] && command -v setfacl >/dev/null && setfacl -m "u:$1:rw" "$s"; done; exit 0'
    $out = & pkexec /bin/sh -c $script sh $user 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ }
    $code = $LASTEXITCODE
    if (Test-DockerGroupMember $user) {
        Write-Log "  $user is now in the docker group." 'ok'
        return $true
    }
    switch ($code) {
        126     { Write-Log 'Docker access not changed - the password dialog was closed.' 'warn' }
        127     { Write-Log 'Docker access not changed - the password was not accepted.' 'err' }
        default { Write-Log "Docker access not changed (exit $code). $(@($out) -join ' ')".Trim() 'err' }
    }
    Write-Log "  Or run once in a terminal:  sudo usermod -aG docker $user  - then sign out and back in." 'warn'
    return $false
}
