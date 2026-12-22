# ============================================================================
#  cp-sites.ps1  -  per-site operations for the Control Panel
#  Dot-sourced by control-panel.ps1.
#  Reuses scripts/create-nginx-conf.ps1.
# ============================================================================

. (Join-Path $PSScriptRoot 'helper\backup-keep.ps1')

# ---- REAL: per-site DB backup (mysqldump; does not modify data) ------------
function Invoke-Backup([string]$name) {
    if (-not (Test-Proc 'mysqld')) { Write-Log "Backup '$name' FAILED - MySQL is not running." 'err'; return }
    if (-not (Test-Path $script:MysqldumpExe)) { Write-Log "Backup '$name' FAILED - mysqldump.exe not found." 'err'; return }
    $dbs = Get-DbList
    if ($dbs -eq $null -or ($dbs -notcontains $name)) { Write-Log "Backup '$name' FAILED - no database found." 'err'; return }

    $sqlDir = Join-Path $script:SitesDir "$name\sql"
    New-Item -ItemType Directory -Force -Path $sqlDir | Out-Null
    $ts   = (Get-Date).ToString('yyyy-MM-dd-HH-mm')
    $file = Join-Path $sqlDir "backup-$ts.sql"
    Write-Log "Backing up '$name'..." ; Flush-UI
    try {
        & $script:MysqldumpExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root --single-transaction --routines --triggers --result-file="$file" --databases $name 2>$null
        if ($LASTEXITCODE -eq 0 -and (Test-Path $file) -and (Get-Item $file).Length -gt 512) {
            $kb = [math]::Round((Get-Item $file).Length / 1KB, 1)
            Write-Log "Backup OK - sites\$name\sql\backup-$ts.sql ($kb KB)" 'ok'
            Get-ChildItem $sqlDir -Filter 'backup-*.sql' | Sort-Object LastWriteTime -Descending |
                Select-Object -Skip (Get-BackupKeep $script:BASE) | Remove-Item -Force -ErrorAction SilentlyContinue
        } else {
            Write-Log "Backup '$name' FAILED (mysqldump exit $LASTEXITCODE)." 'err'
            if (Test-Path $file) { Remove-Item $file -Force -ErrorAction SilentlyContinue }
        }
    } catch { Write-Log "Backup '$name' FAILED - $($_.Exception.Message)" 'err' }
}

# ---- REAL: delete a site (files + database + vhost) -------------------------
#  (re-creates delete-site.bat in PowerShell - no cmd window)
function Invoke-DeleteSite([string]$name) {
    Write-Log "Deleting '$name'..." 'warn' ; Flush-UI

    # 1) drop database (backticks needed for names with hyphens)
    if (Test-Proc 'mysqld') {
        $sql = 'DROP DATABASE IF EXISTS `' + $name + '`;'
        & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e $sql 2>$null
        if ($LASTEXITCODE -eq 0) { Write-Log "  Database '$name' dropped." } else { Write-Log "  Could not drop database '$name'." 'warn' }
    } else {
        Write-Log '  MySQL not running - database NOT dropped.' 'warn'
    }

    # 2) delete files
    $siteDir = Join-Path $script:SitesDir $name
    if (Test-Path $siteDir) {
        try { Remove-Item -LiteralPath $siteDir -Recurse -Force; Write-Log '  Files deleted.' }
        catch { Write-Log "  Failed to delete files - $($_.Exception.Message)" 'err' }
    } else { Write-Log '  No files found.' }

    # 3) remove vhost conf (enabled or disabled)
    $confA = Join-Path $script:ConfDir "$name.conf"
    $confB = Join-Path $script:DisabledDir "$name.conf"
    foreach ($c in @($confA, $confB)) {
        if (Test-Path $c) { Remove-Item -LiteralPath $c -Force -ErrorAction SilentlyContinue; Write-Log "  Removed $c" }
    }

    # 4) reload nginx so the vhost stops being served
    if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null }

    Write-Log "Site '$name' deleted." 'ok'
}

# ---- REAL: create a new WordPress site -------------------------------------
#  (re-creates new-site.bat orchestration; delegates vhost to
#   scripts/create-nginx-conf.ps1)
#  Sites run on 9001+ (9000 is PHP FastCGI). Every port already in a vhost is
#  skipped, as is anything currently listening.
function Get-NextPort {
    $used = @(80, 3307, 8080, 9000)
    foreach ($dir in @($script:ConfDir, $script:DisabledDir)) {
        if (-not (Test-Path $dir)) { continue }
        Get-ChildItem -LiteralPath $dir -Filter *.conf -File -ErrorAction SilentlyContinue | ForEach-Object {
            $txt = Get-Content -Raw -LiteralPath $_.FullName
            foreach ($m in [regex]::Matches($txt, 'listen\s+(\d+)')) { $used += [int]$m.Groups[1].Value }
        }
    }

    $port = 9000
    if (Test-Path $script:PortsFile) {
        $last = (Get-Content $script:PortsFile | Select-Object -Last 1).Trim()
        if ($last -match '^\d+$' -and [int]$last -gt $port) { $port = [int]$last }
    }
    $maxUsed = ($used | Measure-Object -Maximum).Maximum
    if ($maxUsed -gt $port) { $port = $maxUsed }

    $port++
    while (($used -contains $port) -or (Test-Port $port)) { $port++ }
    return $port
}

# One good copy of WordPress's zip, kept in the stack folder and reused for a
# day, so most new sites don't need the internet. A download is tried 3 times
# and checked before use (a half-downloaded zip is what breaks the extract).
function Test-WordPressZip([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $z = [IO.Compression.ZipFile]::OpenRead($path)
        try { return [bool]($z.Entries | Where-Object { $_.FullName -eq 'wordpress/wp-includes/version.php' } | Select-Object -First 1) }
        finally { $z.Dispose() }
    } catch { return $false }
}

function Get-WordPressZip {
    $zip  = Join-Path $script:BASE '_wordpress-latest.zip'
    $have = Test-WordPressZip $zip
    if ($have -and ((Get-Date) - (Get-Item -LiteralPath $zip).LastWriteTime).TotalHours -lt 24) {
        Write-Log '  Using the WordPress download saved in the last day.' ; Flush-UI
        return $zip
    }
    $part = "$zip.part"
    for ($try = 1; $try -le 3; $try++) {
        Write-Log $(if ($try -eq 1) { '  Downloading WordPress (this can take a minute)...' } else { "  Downloading WordPress, try $try of 3..." }) ; Flush-UI
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        $job = Start-Job -ScriptBlock { param($u,$o) $ProgressPreference = 'SilentlyContinue'; Invoke-WebRequest -Uri $u -OutFile $o -UseBasicParsing -TimeoutSec 300 } -ArgumentList 'https://wordpress.org/latest.zip', $part
        while ($job.State -eq 'Running') { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100 }
        $err = if ($job.State -eq 'Failed') { "$($job.ChildJobs[0].JobStateInfo.Reason.Message)".Trim() } else { '' }
        Remove-Job $job -Force
        if (-not $err) {
            if (Test-WordPressZip $part) { Move-Item -LiteralPath $part -Destination $zip -Force; return $zip }
            $err = 'the file arrived incomplete'
        }
        Write-Log "  Download failed: $err" 'warn' ; Flush-UI
        if ($try -lt 3) { Start-Sleep -Seconds (3 * $try) }
    }
    Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
    if ($have) { Write-Log '  Using an older saved copy of WordPress instead.' 'warn'; return $zip }
    throw 'WordPress download failed 3 times. Check the internet connection and try again.'
}

# What is wrong with a new network's login, or '' when it is fine.
function Test-NetworkLogin([string]$user, [string]$pass) {
    if ($user -notmatch '^[a-zA-Z0-9_.@-]{1,60}\z') { return 'Use letters, numbers, _ . @ or - in the username, up to 60.' }
    if (-not $pass -or $pass -ne $pass.Trim() -or $pass -match '[\x00-\x1f]') { return 'Enter a password that does not start or end with a space.' }
    return ''
}

# Invoke-NewSite's argument for a network. The login is base64, so a | in it is safe.
function Get-NetworkArg([string]$name, [string]$siteHost, [string]$user, [string]$pass) {
    $b = { param($s) [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($s)) }
    return "$name|multisite|$siteHost|$(& $b $user)|$(& $b $pass)"
}

# WordPress installed as a network of subfolder sites at $domain (host:port), with
# $user and $pass (base64) as its super admin. Done here because WordPress's own Network Setup refuses an address with a port.
function Install-Network([string]$name, [string]$domain, [string]$user, [string]$pass) {
    $pub = Join-Path $script:SitesDir "$name\public"
    Invoke-SitePhp @('network', $pub, $domain, $name, $user, $pass) | Out-Null
    $cfg   = Join-Path $pub 'wp-config.php'
    $lines = @("define( 'MULTISITE', true );", "define( 'SUBDOMAIN_INSTALL', false );", "define( 'DOMAIN_CURRENT_SITE', '$domain' );",
               "define( 'PATH_CURRENT_SITE', '/' );", "define( 'SITE_ID_CURRENT_SITE', 1 );", "define( 'BLOG_ID_CURRENT_SITE', 1 );", '')
    $txt = [IO.File]::ReadAllText($cfg)
    $at  = $txt.IndexOf("/* That's all, stop editing!")
    if ($at -lt 0) { throw 'wp-config.php has no "stop editing" line.' }
    [IO.File]::WriteAllText($cfg, $txt.Insert($at, ($lines -join "`r`n") + "`r`n"), (New-Object Text.UTF8Encoding $false))
}

# $arg: "<name>", or Get-NetworkArg's for a network
function Invoke-NewSite([string]$arg) {
    $name, $type, $siteHost, $user, $pass = $arg -split '\|'
    $multi = $type -eq 'multisite'
    if ($name -notmatch '^[a-zA-Z0-9_-]+$') { Write-Log "New site FAILED - invalid name (use letters, numbers, - or _)." 'err'; return }
    $siteDir   = Join-Path $script:SitesDir $name
    $publicDir = Join-Path $siteDir 'public'
    # Any folder by that name is refused, not only a WordPress site: static sites live
    # directly in sites\<folder>, and WordPress must never be installed into one.
    if (Test-Path -LiteralPath $siteDir) {
        if (Test-Path -LiteralPath $publicDir) { Write-Log "New site FAILED - a site named '$name' already exists." 'err' }
        else { Write-Log "New site FAILED - a folder named '$name' is already in sites (maybe a static site). Choose another name." 'err' }
        return
    }
    if (-not (Test-Proc 'mysqld')) { Write-Log 'New site FAILED - MySQL is not running (start the stack first).' 'err'; return }

    Write-Log "Creating site '$name'..." ; Flush-UI

    # What was already there, so a failed run removes only what it made itself.
    $mysql = @('--protocol=TCP', '--host=127.0.0.1', '--port=3307', '-u', 'root', '-N', '-e')
    $dbExisted = [bool]("$(& $script:MysqlExe @mysql "SELECT SCHEMA_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '$name'" 2>$null)".Trim())

    if ($multi -and $dbExisted -and "$(& $script:MysqlExe @mysql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$name'" 2>$null)".Trim() -ne '0') {
        Write-Log "New site FAILED - a database named '$name' already has tables. Choose another name." 'err'; return
    }

    # 1) database
    $sql = 'CREATE DATABASE IF NOT EXISTS `' + $name + '` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;'
    & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e $sql 2>$null
    if ($LASTEXITCODE -ne 0) { Write-Log 'New site FAILED - could not create database.' 'err'; return }
    Write-Log '  Database created.' ; Flush-UI

    $port = Get-NextPort

    # 2) download (or reuse) + extract WordPress (background jobs keep the GUI responsive)
    try {
        $zip = Get-WordPressZip
        New-Item -ItemType Directory -Force -Path $publicDir | Out-Null

        Write-Log '  Extracting...' ; Flush-UI
        $tmp = Join-Path $siteDir 'wp_tmp'
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
        # .NET's extractor: many times faster than Expand-Archive on WordPress's ~3,000 files.
        $job = Start-Job -ScriptBlock { param($z,$d) Add-Type -AssemblyName System.IO.Compression.FileSystem; [IO.Compression.ZipFile]::ExtractToDirectory($z, $d) } -ArgumentList $zip, $tmp
        while ($job.State -eq 'Running') { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 100 }
        if ($job.State -eq 'Failed') { $why = "$($job.ChildJobs[0].JobStateInfo.Reason.Message)".Trim(); Remove-Job $job -Force; throw "WordPress extract failed. $why" }
        Remove-Job $job -Force

        # A move (rename) on the same drive instead of copying ~3,000 files and deleting them again.
        Remove-Item -LiteralPath $publicDir -Force -ErrorAction Stop
        Move-Item -LiteralPath (Join-Path $tmp 'wordpress') -Destination $publicDir -ErrorAction Stop
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
        Write-Log '  WordPress installed.' ; Flush-UI
    } catch {
        Write-Log "New site FAILED - $($_.Exception.Message)" 'err'
        # Undo this run: the folder it made, and the database if it made it and nothing is in it.
        Remove-Item -LiteralPath $siteDir -Recurse -Force -ErrorAction SilentlyContinue   # new in this run (refused above if it existed)
        if (-not $dbExisted) {
            $tables = "$(& $script:MysqlExe @mysql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$name'" 2>$null)".Trim()
            if ($tables -eq '0') { & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e ('DROP DATABASE `' + $name + '`') 2>$null | Out-Null }
        }
        if (Test-Path -LiteralPath $publicDir) { Write-Log "  Could not remove $publicDir - delete it, then try '$name' again." 'warn' }
        else { Write-Log "  Cleaned up, so you can try '$name' again." 'ok' }
        return
    }

    # 3) wp-config.php
    try {
        $sample = Join-Path $publicDir 'wp-config-sample.php'
        $cfg    = Join-Path $publicDir 'wp-config.php'
        (Get-Content $sample) `
            -replace 'database_name_here', $name `
            -replace 'username_here', 'root' `
            -replace 'password_here', '' `
            -replace "define\( 'DB_HOST', 'localhost' \)", "define( 'DB_HOST', '127.0.0.1:3307' )" |
            Set-Content $cfg
        Write-Log '  wp-config.php created.' ; Flush-UI
    } catch { Write-Log "New site - wp-config step failed: $($_.Exception.Message)" 'warn' }

    # 3b) multisite: install WordPress and its network
    if ($multi) {
        Write-Log '  Installing the network...' ; Flush-UI
        try { Install-Network $name "$siteHost`:$port" $user $pass }
        catch {
            Write-Log "New site FAILED - the network could not be installed: $($_.Exception.Message)" 'err'
            # The folder is new in this run, and the database was new or empty.
            Remove-Item -LiteralPath $siteDir -Recurse -Force -ErrorAction SilentlyContinue
            & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e ('DROP DATABASE IF EXISTS `' + $name + '`') 2>$null | Out-Null
            if (Test-Path -LiteralPath $siteDir) { Write-Log "  Could not remove $siteDir - delete it, then try '$name' again." 'warn' }
            else { Write-Log "  Cleaned up, so you can try '$name' again." 'ok' }
            return
        }
    }

    # 4) nginx vhost (REUSE scripts/*.ps1) + ports + reload
    Write-Log '  Creating nginx config...' ; Flush-UI
    Invoke-Helper 'create-nginx-conf.ps1' @{ SiteName = $name; Port = "$port"; Base = $script:BASE } | Out-Null
    Set-Content -LiteralPath $script:PortsFile -Value $port
    if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null }

    if ($multi) { Write-Log "Multisite '$name' created -> http://$siteHost`:$port (username $([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($user))))" 'ok' }
    else { Write-Log "Site '$name' created -> http://localhost:$port" 'ok' }
}

# ---- Clone a site (files + database + vhost, addresses updated) -------------
# Folders never copied: caches that hold the old addresses and rebuild themselves.
$script:CloneSkipDirs = @('wp-content\cache', 'wp-content\uploads\elementor\css')

# wp-config.php of a multisite network.
$script:MultisiteRx = "(?mi)^\s*define\s*\(\s*['""]MULTISITE['""]\s*,\s*true"

# The database a site's wp-config.php uses (its own name when it can't be read).
function Get-SiteDbName([string]$name) {
    $cfg = Join-Path $script:SitesDir "$name\public\wp-config.php"
    if (Test-Path -LiteralPath $cfg) {
        $m = [regex]::Match([IO.File]::ReadAllText($cfg), "define\(\s*['""]DB_NAME['""]\s*,\s*['""]([^'""]+)['""]")
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return $name
}

function Invoke-Mysql([string]$sql) {
    $out = & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -N -e $sql 2>$null
    return "$out".Trim()
}

# Bytes robocopy would copy (a dry run, /L), with extra /XD folders left out.
function Get-RoboTotals([string]$src, [string[]]$skip) {
    $a = @($src, (Join-Path $env:TEMP 'localhost-wp-size-probe'), '/L', '/E', '/BYTES', '/NFL', '/NDL', '/NJH', '/R:0', '/W:0', '/XJ')
    if ($skip) { $a += '/XD'; $a += $skip }
    $t = @{ bytes = 0L; files = 0L }
    foreach ($l in (& robocopy @a 2>$null)) {
        if ("$l" -match '^\s*Bytes\s*:\s*(\d+)') { $t.bytes = [long]$Matches[1] }
        if ("$l" -match '^\s*Files\s*:\s*(\d+)') { $t.files = [long]$Matches[1] }
    }
    return $t
}
function Get-RoboBytes([string]$src, [string[]]$skip) { (Get-RoboTotals $src $skip).bytes }

function Test-CloneNameFree([string]$n, $dbs) {
    if (Test-Path -LiteralPath (Join-Path $script:SitesDir $n)) { return $false }
    if ((Test-Path (Join-Path $script:ConfDir "$n.conf")) -or (Test-Path (Join-Path $script:DisabledDir "$n.conf"))) { return $false }
    if ($dbs -and ($dbs -contains $n)) { return $false }
    return $true
}

# A name that is free as a folder, a database and a vhost: shop-copy, shop-copy2...
function Get-FreeCloneName([string]$name) {
    $dbs = @(Get-DbList)
    for ($i = 1; $i -lt 100; $i++) {
        $n = if ($i -eq 1) { "$name-copy" } else { "$name-copy$i" }
        if (Test-CloneNameFree $n $dbs) { return $n }
    }
    return ''
}

# What the Clone dialog shows. The quick parts (database size, free space, a
# free name) are read at once; the file size is measured in the background
# (Start-CloneMeasure) so the dashboard keeps answering, and node_modules
# folders are only counted, never walked: they can hold 100,000+ files.
$script:CloneMeasure = @{}

$script:CloneMeasureScript = {
    param([string]$pub, [string[]]$skip, [string]$probe, [string]$mysql, [string]$db)
    # Database size (information_schema can take seconds while MySQL refreshes its statistics).
    $dbBytes = 0L
    $v = "$(& $mysql --protocol=TCP --host=127.0.0.1 --port=3307 -u root -N -e "SELECT COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$db'" 2>$null)".Trim()
    [void][long]::TryParse($v, [ref]$dbBytes)
    $a = @($pub, $probe, '/L', '/E', '/BYTES', '/NFL', '/NDL', '/NJH', '/R:0', '/W:0', '/XJ', '/XD') + $skip + 'node_modules'
    $bytes = 0L
    foreach ($l in (& robocopy @a 2>$null)) { if ("$l" -match '^\s*Bytes\s*:\s*(\d+)') { $bytes = [long]$Matches[1] } }
    # node_modules folders: found by walking folders only, never going inside one (or .git).
    $count = 0
    $stack = New-Object Collections.Generic.Stack[string]
    $stack.Push($pub)
    while ($stack.Count) {
        $d = $stack.Pop()
        try { $subs = [IO.Directory]::GetDirectories($d) } catch { continue }
        foreach ($s in $subs) {
            $leaf = [IO.Path]::GetFileName($s)
            if ($leaf -eq 'node_modules') { $count++; continue }
            if ($leaf -eq '.git') { continue }
            try { if (([IO.File]::GetAttributes($s) -band [IO.FileAttributes]::ReparsePoint)) { continue } } catch { continue }
            $stack.Push($s)
        }
    }
    [pscustomobject]@{ files = $bytes; nodeModulesFolders = $count; db = $dbBytes }
}

function Start-CloneMeasure([string]$name) {
    $m = $script:CloneMeasure[$name]
    if ($m -and ($m.ps -or ((Get-Date) - $m.at).TotalMinutes -lt 2)) { return }   # running, or measured just now
    $pub  = Join-Path $script:SitesDir "$name\public"
    $skip = @($script:CloneSkipDirs | ForEach-Object { Join-Path $pub $_ })
    $ps = [powershell]::Create()
    [void]$ps.AddScript($script:CloneMeasureScript).AddArgument($pub).AddArgument($skip).AddArgument((Join-Path $env:TEMP 'localhost-wp-size-probe')).AddArgument($script:MysqlExe).AddArgument((Get-SiteDbName $name))
    $script:CloneMeasure[$name] = @{ ps = $ps; handle = $ps.BeginInvoke(); result = $null; at = Get-Date }
}

function Get-CloneInfo([string]$name) {
    Start-CloneMeasure $name
    $m = $script:CloneMeasure[$name]
    if ($m.ps -and $m.handle.IsCompleted) {
        try { $m.result = @($m.ps.EndInvoke($m.handle))[0] } catch { $m.result = [pscustomobject]@{ files = 0L; nodeModulesFolders = 0; db = 0L } }
        $m.ps.Dispose(); $m.ps = $null; $m.at = Get-Date
    }
    $free = 0L
    try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($script:SitesDir))).AvailableFreeSpace } catch { }
    $r = $m.result
    return [ordered]@{
        pending            = ($null -eq $r)
        files              = $(if ($r) { [long]$r.files } else { 0L })
        nodeModulesFolders = $(if ($r) { [int]$r.nodeModulesFolders } else { 0 })
        db                 = $(if ($r) { [long]$r.db } else { 0L })
        free               = $free
        suggested          = (Get-FreeCloneName $name)
    }
}

# The progress bar and text under the running job ($pct -1 = no percentage).
function Set-JobProgress([string]$text, [int]$pct = -1) {
    if (Get-Variable shared -Scope Global -ErrorAction SilentlyContinue) { $global:shared.Progress = if ($text) { @{ pct = $pct; text = $text } } else { $null } }
}

# Runs a program hidden, pumping the UI while it works; $tick runs about once a
# second (to report progress). Returns its exit code.
function Wait-Program([string]$file, [string]$arguments, [scriptblock]$tick, [string]$stdoutFile, [string]$stderrFile, [int]$maxSeconds = 0) {
    $a = @{ FilePath = $file; ArgumentList = $arguments; WindowStyle = 'Hidden'; PassThru = $true }
    if ($stdoutFile) { $a.RedirectStandardOutput = $stdoutFile }
    if ($stderrFile) { $a.RedirectStandardError = $stderrFile }
    $proc = Start-Process @a
    # Reading the handle now keeps the exit code: with redirected output, Start-Process
    # otherwise reports $null for it, which read as a failure.
    $null = $proc.Handle
    $last = [DateTime]::MinValue
    $began = Get-Date
    while (-not $proc.HasExited) {
        if ($maxSeconds -and ((Get-Date) - $began).TotalSeconds -gt $maxSeconds) { try { $proc.Kill() } catch { }; return -9 }
        [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 200
        if ($tick -and ((Get-Date) - $last).TotalMilliseconds -ge 1000) { $last = Get-Date; try { & $tick } catch { } }
    }
    $proc.WaitForExit()
    return $proc.ExitCode
}

# The text of a file another program is still writing ('' when it can't be read).
function Read-SharedText([string]$path) {
    try {
        $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
        try { return (New-Object IO.StreamReader $fs).ReadToEnd() } finally { $fs.Dispose() }
    } catch { return '' }
}

# A multisite network also keeps its address without "//": in wp-config.php and in
# the blogs and site tables. Does nothing for a single site.
function Update-NetworkDomain([string]$dst, [string]$prefix, [string]$oldPort, [string]$newPort, $hosts) {
    $cfg = Join-Path $script:SitesDir "$dst\public\wp-config.php"
    $txt = [IO.File]::ReadAllText($cfg)
    if ($txt -notmatch $script:MultisiteRx) { return }
    foreach ($h in @($hosts.Keys)) {
        $from = "$h`:$oldPort"; $to = "$($hosts[$h]):$newPort"
        $txt = [regex]::Replace($txt, "(define\(\s*['""]DOMAIN_CURRENT_SITE['""]\s*,\s*['""])$([regex]::Escape($from))(['""])", "`${1}$to`${2}")
        foreach ($t in 'blogs', 'site') {
            & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e "UPDATE ``$dst``.``$prefix$t`` SET domain = '$to' WHERE domain = '$from'" 2>$null | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "updating the network's address failed." }
        }
    }
    [IO.File]::WriteAllText($cfg, $txt, (New-Object Text.UTF8Encoding $false))
}

# A copied or imported site's database: its addresses (host:old port -> host:new port)
# and the folder paths in it, serialized data kept intact. $hosts maps each host name
# to the one it becomes; the host in the site's own address is added to it.
# Returns @{ tables; rows; skipped }, throws when it fails.
function Update-CopiedAddresses([string]$dst, [string]$prefix, [string]$oldBase, [string]$src, [string]$oldPort, [string]$newPort, $hosts) {
    foreach ($u in (& $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -N -e "SELECT option_value FROM ``$dst``.``$($prefix)options`` WHERE option_name IN ('siteurl', 'home')" 2>$null)) {
        $h = [regex]::Match("$u", '^https?://([^/:]+)').Groups[1].Value
        if ($h -and -not $hosts.Contains($h)) { $hosts[$h] = $h }
    }
    $pairs = New-Object Collections.Generic.List[object]
    foreach ($h in @($hosts.Keys)) {
        $to = $hosts[$h]
        $pairs.Add(@("//$h`:$oldPort", "//$to`:$newPort"))
        $pairs.Add(@("\/\/$h`:$oldPort", "\/\/$to`:$newPort"))
        $pairs.Add(@("%2F%2F$h%3A$oldPort", "%2F%2F$to%3A$newPort"))
    }
    $back = "$oldBase\sites\$src\".Replace('/', '\'); $backNew = "$($script:BASE)\sites\$dst\"
    $fwd  = $back.Replace('\', '/');    $fwdNew = $backNew.Replace('\', '/')
    $pairs.Add(@($back.Replace('\', '\\'), $backNew.Replace('\', '\\')))
    $pairs.Add(@($back, $backNew))
    $pairs.Add(@($fwd.Replace('/', '\/'), $fwdNew.Replace('/', '\/')))
    $pairs.Add(@($fwd, $fwdNew))
    $todo = @($pairs | Where-Object { $_[0] -cne $_[1] })
    if (-not $todo.Count) { return @{ tables = 0; rows = 0; skipped = @() } }   # imported under its old name and port
    $json = '[' + (($todo | ForEach-Object { '[' + (ConvertTo-Json -InputObject "$($_[0])" -Compress) + ',' + (ConvertTo-Json -InputObject "$($_[1])" -Compress) + ']' }) -join ',') + ']'
    $pairsFile = Join-Path $script:SitesDir "$dst\_clone-pairs.json"
    [IO.File]::WriteAllText($pairsFile, $json, (New-Object Text.UTF8Encoding $false))
    $php = Join-Path $script:BASE 'php\php.exe'
    $ini = Join-Path $script:BASE 'php\php.ini'
    # The script reports "progress <done> <of> <table>" on stderr as it goes.
    $phpOut = Join-Path $env:TEMP "localhost-wp-clone-$dst.out"
    $phpErr = Join-Path $env:TEMP "localhost-wp-clone-$dst.err"
    $phpArgs = "-c `"$ini`" -f `"$(Join-Path $script:ScriptsDir 'php\clone-replace.php')`" 3307 $dst `"$pairsFile`""
    $phpExit = Wait-Program $php $phpArgs {
        $pm = [regex]::Matches((Read-SharedText $phpErr), '(?m)^progress (\d+) (\d+) (\S+)')
        if ($pm.Count) {
            $g = $pm[$pm.Count - 1].Groups
            Set-JobProgress "Updating addresses: $($g[3].Value), table $([int]$g[1].Value + 1) of $($g[2].Value)" ([int](100 * [int]$g[1].Value / [math]::Max(1, [int]$g[2].Value)))
        }
    } $phpOut $phpErr
    $out = @((Read-SharedText $phpOut) -split "`r?`n") + @((Read-SharedText $phpErr) -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^progress ' })
    Remove-Item -LiteralPath $pairsFile, $phpOut, $phpErr -Force -ErrorAction SilentlyContinue
    $res = $null
    foreach ($l in @($out)) { if ("$l" -match '^\{"tables"') { $res = "$l" | ConvertFrom-Json } }
    if ($phpExit -ne 0 -or -not $res) { throw "updating the addresses failed: $(("$out" -replace '\s+', ' ').Trim())" }
    Update-NetworkDomain $dst $prefix $oldPort $newPort $hosts
    return $res
}

# $arg: "<source>|<new name>|<1 to copy node_modules>|<1 to clean up the copy's database>"
function Invoke-CloneSite([string]$arg) {
    $src, $dst, $nm, $cl = "$arg" -split '\|'
    $withNm = $nm -eq '1'
    $clean  = $cl -eq '1'
    if ($src -notmatch '^[a-zA-Z0-9_-]+$' -or $dst -notmatch '^[a-zA-Z0-9_-]+$') { Write-Log 'Clone FAILED - invalid name (use letters, numbers, - or _).' 'err'; return }
    $site = Get-Sites | Where-Object { $_.Name -eq $src } | Select-Object -First 1
    $srcPub = Join-Path $script:SitesDir "$src\public"
    if (-not $site -or -not $site.Http -or -not (Test-Path -LiteralPath (Join-Path $srcPub 'wp-config.php'))) { Write-Log "Clone FAILED - '$src' isn't a WordPress site of this stack." 'err'; return }
    if (-not (Test-Proc 'mysqld')) { Write-Log 'Clone FAILED - MySQL is not running (start the stack first).' 'err'; return }
    $dbs = @(Get-DbList)
    if (Test-Path -LiteralPath (Join-Path $script:SitesDir $dst)) { Write-Log "Clone FAILED - a folder named '$dst' is already in sites. Choose another name." 'err'; return }
    if ((Test-Path (Join-Path $script:ConfDir "$dst.conf")) -or (Test-Path (Join-Path $script:DisabledDir "$dst.conf"))) { Write-Log "Clone FAILED - a site named '$dst' already exists." 'err'; return }
    if ($dbs -contains $dst) { Write-Log "Clone FAILED - a database named '$dst' already exists. Choose another name." 'err'; return }

    $srcDb   = Get-SiteDbName $src
    $srcPort = $site.Http
    $dstDir  = Join-Path $script:SitesDir $dst
    $dstPub  = Join-Path $dstDir 'public'
    $skip    = @($script:CloneSkipDirs | ForEach-Object { Join-Path $srcPub $_ })
    if (-not $withNm) { $skip += 'node_modules' }

    Write-Log "Cloning '$src' to '$dst'..." ; Flush-UI
    Set-JobProgress 'Checking free space'
    $fileTotals = Get-RoboTotals $srcPub $skip
    $fileBytes = $fileTotals.bytes
    $need = $fileBytes + [long](Invoke-Mysql "SELECT COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$srcDb'")
    try {
        $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($script:SitesDir))).AvailableFreeSpace
        if ($free -lt $need + 500MB) { Write-Log ("Clone FAILED - not enough free space: it needs about {0:N0} MB and {1:N0} MB is free." -f ($need / 1MB), ($free / 1MB)) 'err'; Set-JobProgress ''; return }
    } catch { }

    $made = @{ db = $false; dir = $false; conf = $false }
    try {
        # 1) database: scripts\php\clone-db.php copies each table as a file (MySQL's
        #    transportable tablespaces), which is many times faster on a hard disk
        #    than inserting the rows again. Each source table is frozen for writes
        #    only while its file is copied.
        Set-JobProgress 'Copying the database' 0
        Write-Log '  Copying the database...' ; Flush-UI
        & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e ('CREATE DATABASE `' + $dst + '` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;') 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'could not create the database.' }
        $made.db = $true
        $php = Join-Path $script:BASE 'php\php.exe'
        $ini = Join-Path $script:BASE 'php\php.ini'
        $dbOut = Join-Path $env:TEMP "localhost-wp-clone-$dst.db.out"
        $dbErr = Join-Path $env:TEMP "localhost-wp-clone-$dst.db.err"
        $dbArgs = "-c `"$ini`" -f `"$(Join-Path $script:ScriptsDir 'php\clone-db.php')`" 3307 `"$srcDb`" `"$dst`""
        $dbExit = Wait-Program $php $dbArgs {
            $pm = [regex]::Matches((Read-SharedText $dbErr), '(?m)^progress (\d+) (\d+) (\S+)')
            if ($pm.Count) {
                $g = $pm[$pm.Count - 1].Groups
                Set-JobProgress "Copying the database: $($g[3].Value), table $([int]$g[1].Value + 1) of $($g[2].Value)" ([int](100 * [int]$g[1].Value / [math]::Max(1, [int]$g[2].Value)))
            }
        } $dbOut $dbErr
        $dbRes = $null
        foreach ($l in ((Read-SharedText $dbOut) -split "`r?`n")) { if ($l -match '^\{"tables"') { $dbRes = $l | ConvertFrom-Json } }
        # PHP prints a fatal error to stdout, so both are kept for the message.
        $why = (@((Read-SharedText $dbOut) -split "`r?`n") + @((Read-SharedText $dbErr) -split "`r?`n") | Where-Object { $_ -and $_ -notmatch '^progress ' -and $_ -notmatch '^\{"tables"' }) -join ' '
        Remove-Item -LiteralPath $dbOut, $dbErr -Force -ErrorAction SilentlyContinue
        if ($dbExit -ne 0 -or -not $dbRes) { throw "copying the database failed. $why".Trim() }
        $want = "$($dbRes.tables)"
        $got  = Invoke-Mysql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$dst' AND TABLE_TYPE = 'BASE TABLE'"
        if (-not $got -or $got -ne $want) { throw "the database copy is incomplete ($got of $want tables)." }
        Write-Log "  Database copied ($got tables)." ; Flush-UI

        # 1b) clean up the copy (never the original): revisions and other leftovers go
        #     before the address update, so they aren't rewritten for nothing.
        if ($clean) {
            Write-Log '  Cleaning up the copy''s database...' ; Flush-UI
            $cleanRes = Invoke-DbCleanPhp $dst (Get-SiteTablePrefix $src) $script:DbCleanItems 3 $false 'Cleaning the copy'
            Write-Log "  Removed from the copy: $(Format-DbCleanRemoved $cleanRes.removed)." ; Flush-UI
        }

        # 2) files, with robocopy (many small files copy far faster than with Copy-Item).
        #    Its log gets one line per copied file, counted for the progress bar.
        $mb = [math]::Round($fileBytes / 1MB)
        $note = if ($withNm) { '' } else { ', without node_modules' }
        Write-Log "  Copying files ($mb MB$note)..." ; Flush-UI
        $totalFiles = [math]::Max(1, $fileTotals.files)
        Set-JobProgress ('Copying files: 0 of {0:N0}' -f $totalFiles) 0
        New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
        $made.dir = $true
        $roboLog = Join-Path $env:TEMP "localhost-wp-clone-$dst.log"
        Remove-Item -LiteralPath $roboLog -Force -ErrorAction SilentlyContinue
        $roboArgs = @("`"$srcPub`"", "`"$dstPub`"", '/E', '/XJ', '/R:1', '/W:1', '/MT:16', '/NDL', '/NJH', '/NJS', '/NP', "`"/LOG:$roboLog`"")
        if ($skip) { $roboArgs += '/XD'; $roboArgs += @($skip | ForEach-Object { "`"$_`"" }) }
        $code = Wait-Program 'robocopy.exe' ($roboArgs -join ' ') {
            $n = [math]::Min($totalFiles, ([regex]::Matches((Read-SharedText $roboLog), "`n")).Count)
            Set-JobProgress ('Copying files: {0:N0} of {1:N0}' -f $n, $totalFiles) ([int](100 * $n / $totalFiles))
        }
        Remove-Item -LiteralPath $roboLog -Force -ErrorAction SilentlyContinue
        if ($code -ge 8) { throw "copying the files failed (robocopy exit $code)." }
        Write-Log '  Files copied.' ; Flush-UI

        # 3) wp-config.php: the new database
        $cfg = Join-Path $dstPub 'wp-config.php'
        $txt = [IO.File]::ReadAllText($cfg)
        $txt = [regex]::Replace($txt, "(define\(\s*['""]DB_NAME['""]\s*,\s*['""])[^'""]+(['""])", "`${1}$dst`${2}")
        [IO.File]::WriteAllText($cfg, $txt, (New-Object Text.UTF8Encoding $false))

        # 4) its own port and Nginx config
        $port = Get-NextPort
        Invoke-Helper 'create-nginx-conf.ps1' @{ SiteName = $dst; Port = "$port"; Base = $script:BASE } | Out-Null
        if (-not (Test-Path (Join-Path $script:ConfDir "$dst.conf"))) { throw 'could not write the Nginx config.' }
        $made.conf = $true

        # 5) addresses and folder paths in the new database, serialized data kept intact
        Set-JobProgress 'Updating addresses' 0
        Write-Log "  Changing addresses from port $srcPort to $port..." ; Flush-UI
        $hosts = [ordered]@{}
        foreach ($h in @('localhost', '127.0.0.1', (Get-LocalIp))) { if ($h) { $hosts["$h"] = "$h" } }
        $prefix = 'wp_'
        $m = [regex]::Match($txt, '\$table_prefix\s*=\s*[''"]([A-Za-z0-9_]+)[''"]')
        if ($m.Success) { $prefix = $m.Groups[1].Value }
        $res = Update-CopiedAddresses $dst $prefix $script:BASE $src "$srcPort" "$port" $hosts
        Write-Log "  Addresses updated in $($res.rows) rows." ; Flush-UI
        if (@($res.skipped).Count) { Write-Log "  Not searched (no primary key): $(@($res.skipped) -join ', ')." 'warn' }
        if ($clean) {
            $optRes = Invoke-DbCleanPhp $dst $prefix @() 3 $true 'Optimizing the copy'
            Write-Log ("  Copy's tables optimized, {0:N0} MB freed." -f ([double]$optRes.freed / 1MB)) ; Flush-UI
            if (@($optRes.notOptimized).Count) { Write-Log "  Not optimized, left as they were: $(@($optRes.notOptimized) -join '; ')." 'warn' }
        }

        Set-Content -LiteralPath $script:PortsFile -Value $port
        if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null }
        Set-JobProgress ''
        # The address the copy has saved (the original's host, new port), as in its WordPress settings.
        $url = Invoke-Mysql "SELECT option_value FROM ``$dst``.``$($prefix)options`` WHERE option_name = 'home'"
        if ($url -notmatch '^https?://') { $url = "http://localhost:$port" }
        Write-Log "Site '$dst' cloned from '$src' -> $($url.TrimEnd('/'))" 'ok'
        if (-not $withNm) { Write-Log '  node_modules folders were not copied; run npm install in the copy if you build assets there.' }
    } catch {
        Set-JobProgress ''
        Write-Log "Clone FAILED - $($_.Exception.Message)" 'err'
        # Undo this run only: '$dst' was free before it started, so all of it is the clone's.
        if ($made.conf) { Remove-Item -LiteralPath (Join-Path $script:ConfDir "$dst.conf") -Force -ErrorAction SilentlyContinue; if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null } }
        if ($made.dir)  { Remove-Item -LiteralPath $dstDir -Recurse -Force -ErrorAction SilentlyContinue }
        if ($made.db)   { & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e ('DROP DATABASE IF EXISTS `' + $dst + '`') 2>$null | Out-Null }
        if (Test-Path -LiteralPath $dstDir) { Write-Log "  Could not remove $dstDir - delete it before trying '$dst' again." 'warn' }
        else { Write-Log "  Cleaned up. '$src' was not changed." 'ok' }
    }
}

# ---- Clean up a site's database (scripts\php\db-clean.php) -------------------
$script:DbCleanItems = @('revisions', 'autodrafts', 'trash', 'spam', 'orphans', 'transients')

# The table prefix in a site's wp-config.php ('wp_' when it can't be read).
function Get-SiteTablePrefix([string]$name) {
    $cfg = Join-Path $script:SitesDir "$name\public\wp-config.php"
    if (Test-Path -LiteralPath $cfg) {
        $m = [regex]::Match([IO.File]::ReadAllText($cfg), '\$table_prefix\s*=\s*[''"]([A-Za-z0-9_]+)[''"]')
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return 'wp_'
}

# Runs db-clean.php's clean on one database. $what is shown before each step's
# name in the progress text. Returns its JSON result; throws with the reason.
function Invoke-DbCleanPhp([string]$db, [string]$prefix, [string[]]$items, [int]$keep, [bool]$optimize, [string]$what) {
    $tag  = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $optF = Join-Path $env:TEMP "localhost-wp-clean-$tag.json"
    $outF = Join-Path $env:TEMP "localhost-wp-clean-$tag.out"
    $errF = Join-Path $env:TEMP "localhost-wp-clean-$tag.err"
    $json = '{"items":[' + (($items | ForEach-Object { '"' + $_ + '"' }) -join ',') + '],"keep":' + $keep + ',"optimize":' + $(if ($optimize) { 'true' } else { 'false' }) + '}'
    [IO.File]::WriteAllText($optF, $json, (New-Object Text.UTF8Encoding $false))
    $label = @{ revisions = 'revisions'; autodrafts = 'auto-drafts'; trash = 'trash'; spam = 'spam'; orphans = 'orphaned data'; transients = 'expired transients'; optimize = 'optimizing tables' }
    $php = Join-Path $script:BASE 'php\php.exe'
    $ini = Join-Path $script:BASE 'php\php.ini'
    $code = Wait-Program $php "-c `"$ini`" -f `"$(Join-Path $script:ScriptsDir 'php\db-clean.php')`" 3307 `"$db`" $prefix clean `"$optF`"" {
        $pm = [regex]::Matches((Read-SharedText $errF), '(?m)^progress (\d+) (\d+) (\S+)')
        if ($pm.Count) {
            $g = $pm[$pm.Count - 1].Groups
            Set-JobProgress "$($what): $($label[$g[3].Value]), step $([int]$g[1].Value + 1) of $($g[2].Value)" ([int](100 * [int]$g[1].Value / [math]::Max(1, [int]$g[2].Value)))
        }
    } $outF $errF
    $res = $null
    foreach ($l in ((Read-SharedText $outF) -split "`r?`n")) { if ($l -match '^\{') { $res = $l | ConvertFrom-Json } }
    $why = (@((Read-SharedText $outF) -split "`r?`n") + @((Read-SharedText $errF) -split "`r?`n") | Where-Object { $_ -and $_ -notmatch '^progress ' -and $_ -notmatch '^\{' }) -join ' '
    Remove-Item -LiteralPath $optF, $outF, $errF -Force -ErrorAction SilentlyContinue
    if ($code -ne 0 -or -not $res -or $res.failed) { throw "cleaning the database failed. $why".Trim() }
    return $res
}

# "212 revisions, 3 auto-drafts" from db-clean.php's "removed".
function Format-DbCleanRemoved($removed) {
    $names = @{ revisions = 'revisions'; autodrafts = 'auto-drafts'; trash = 'trashed items'; spam = 'spam comments'; orphans = 'orphaned rows'; transients = 'expired transient rows' }
    $parts = foreach ($p in $removed.PSObject.Properties) { if ([int]$p.Value -gt 0) { "$($p.Value) $($names[$p.Name])" } }
    if ($parts) { return ($parts -join ', ') } else { return 'nothing to remove' }
}

# The Clean up dialog's counts: measured in the background (it can take a while on a big database).
$script:DbCount = @{}
function Get-DbCleanInfo([string]$name) {
    $m = $script:DbCount[$name]
    if (-not $m -or (-not $m.ps -and ((Get-Date) - $m.at).TotalSeconds -gt 20)) {
        $ps = [powershell]::Create()
        [void]$ps.AddScript({
            param($php, $ini, $script, $db, $prefix)
            $out = & $php -c $ini -f $script 3307 $db $prefix count 2>&1
            foreach ($l in @($out)) { if ("$l" -match '^\{') { return "$l" } }
            return ('ERR ' + (($out | ForEach-Object { "$_" }) -join ' '))
        }).AddArgument((Join-Path $script:BASE 'php\php.exe')).AddArgument((Join-Path $script:BASE 'php\php.ini')).AddArgument((Join-Path $script:ScriptsDir 'php\db-clean.php')).AddArgument((Get-SiteDbName $name)).AddArgument((Get-SiteTablePrefix $name))
        $m = @{ ps = $ps; handle = $ps.BeginInvoke(); result = $null; at = Get-Date }
        $script:DbCount[$name] = $m
    }
    if ($m.ps -and $m.handle.IsCompleted) {
        try { $m.result = "$(@($m.ps.EndInvoke($m.handle))[0])" } catch { $m.result = "ERR $($_.Exception.Message)" }
        $m.ps.Dispose(); $m.ps = $null; $m.at = Get-Date
    }
    if (-not $m.result) { return @{ pending = $true } }
    if ($m.result.StartsWith('ERR')) { return @{ pending = $false; error = $m.result.Substring(3).Trim() } }
    return @{ pending = $false; counts = ($m.result | ConvertFrom-Json) }
}

# $arg: "<site>|<items, comma separated>|<revisions to keep>|<1 to optimize>"
# Backs the database up first; nothing is cleaned unless that backup worked.
function Invoke-DbClean([string]$arg) {
    $name, $itemList, $keepS, $opt = "$arg" -split '\|'
    $items = @("$itemList" -split ',' | Where-Object { $script:DbCleanItems -contains $_ })
    $keep = 3; [void][int]::TryParse("$keepS", [ref]$keep)
    $optimize = $opt -eq '1'
    if ($name -notmatch '^[a-zA-Z0-9_-]+$') { Write-Log 'Clean up FAILED - invalid site name.' 'err'; return }
    if (-not $items.Count -and -not $optimize) { Write-Log 'Clean up - nothing was ticked.' 'warn'; return }
    if (-not (Test-Proc 'mysqld')) { Write-Log 'Clean up FAILED - MySQL is not running (start the stack first).' 'err'; return }
    $db = Get-SiteDbName $name
    $prefix = Get-SiteTablePrefix $name

    Write-Log "Cleaning up '$name''s database..." ; Flush-UI
    # 1) a backup, always, and only go on when a new one is there
    Set-JobProgress "Backing up $name first" -1
    $sqlDir = Join-Path $script:SitesDir "$name\sql"
    $started = Get-Date
    if ($db -ne $name) { Write-Log "  Clean up FAILED - the site uses database '$db', which Back up doesn't cover. Nothing was changed." 'err'; Set-JobProgress ''; return }
    Invoke-Backup $name
    $fresh = Get-ChildItem -LiteralPath $sqlDir -Filter 'backup-*.sql' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $started.AddSeconds(-2) -and $_.Length -gt 512 } | Select-Object -First 1
    if (-not $fresh) { Write-Log '  Clean up stopped - the backup did not work, so nothing was changed.' 'err'; Set-JobProgress ''; return }

    # 2) clean and optimize
    try {
        $res = Invoke-DbCleanPhp $db $prefix $items $keep $optimize "Cleaning $name"
        Write-Log "  Removed: $(Format-DbCleanRemoved $res.removed)."
        if ($optimize) { Write-Log ("  Optimized {0} tables, {1:N0} MB freed." -f [int]$res.optimized, ([double]$res.freed / 1MB)) }
        if (@($res.notOptimized).Count) { Write-Log "  Not optimized, left as they were: $(@($res.notOptimized) -join '; ')." 'warn' }
        Set-JobProgress ''
        Write-Log "Database of '$name' cleaned up. The backup from before is sql\$($fresh.Name)." 'ok'
    } catch {
        Set-JobProgress ''
        Write-Log "Clean up FAILED - $($_.Exception.Message)" 'err'
        Write-Log "  What was removed before the failure stays removed; each step is all or nothing. The backup from before is sql\$($fresh.Name)." 'warn'
    }
}
