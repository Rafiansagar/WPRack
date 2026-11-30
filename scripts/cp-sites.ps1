# ============================================================================
#  cp-sites.ps1  -  per-site operations for the Control Panel
#  Dot-sourced by control-panel.ps1.
#  Reuses scripts/create-nginx-conf.ps1.
# ============================================================================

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
                Select-Object -Skip 2 | Remove-Item -Force -ErrorAction SilentlyContinue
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

function Invoke-NewSite([string]$name) {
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

    # 4) nginx vhost (REUSE scripts/*.ps1) + ports + reload
    Write-Log '  Creating nginx config...' ; Flush-UI
    Invoke-Helper 'create-nginx-conf.ps1' @{ SiteName = $name; Port = "$port"; Base = $script:BASE } | Out-Null
    Set-Content -LiteralPath $script:PortsFile -Value $port
    if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null }

    Write-Log "Site '$name' created -> http://localhost:$port" 'ok'
}

# ---- Clone a site (files + database + vhost, addresses updated) -------------
# Folders never copied: caches that hold the old addresses and rebuild themselves.
$script:CloneSkipDirs = @('wp-content\cache', 'wp-content\uploads\elementor\css')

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
function Get-RoboBytes([string]$src, [string[]]$skip) {
    $a = @($src, (Join-Path $env:TEMP 'localhost-wp-size-probe'), '/L', '/E', '/BYTES', '/NFL', '/NDL', '/NJH', '/R:0', '/W:0', '/XJ')
    if ($skip) { $a += '/XD'; $a += $skip }
    foreach ($l in (& robocopy @a 2>$null)) { if ("$l" -match '^\s*Bytes\s*:\s*(\d+)') { return [long]$Matches[1] } }
    return 0L
}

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

# What the Clone dialog shows: sizes, free space and a suggested name.
function Get-CloneInfo([string]$name) {
    $pub  = Join-Path $script:SitesDir "$name\public"
    $skip = @($script:CloneSkipDirs | ForEach-Object { Join-Path $pub $_ })
    $all  = Get-RoboBytes $pub $skip
    $noNm = Get-RoboBytes $pub ($skip + 'node_modules')
    $db   = Get-SiteDbName $name
    $dbBytes = 0L
    if (Test-Proc 'mysqld') {
        $v = Invoke-Mysql "SELECT COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$db'"
        [void][long]::TryParse($v, [ref]$dbBytes)
    }
    $free = 0L
    try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($script:SitesDir))).AvailableFreeSpace } catch { }
    return [ordered]@{ files = $noNm; nodeModules = [math]::Max(0, $all - $noNm); db = $dbBytes; free = $free; suggested = (Get-FreeCloneName $name) }
}

function Set-JobProgress([string]$text) {
    if (Get-Variable shared -Scope Global -ErrorAction SilentlyContinue) { $global:shared.Progress = if ($text) { @{ pct = -1; text = $text } } else { $null } }
}

# Runs a program hidden, pumping the UI while it works. Returns its exit code.
function Wait-Program([string]$file, [string]$arguments) {
    $p = Start-Process -FilePath $file -ArgumentList $arguments -WindowStyle Hidden -PassThru
    while (-not $p.HasExited) { [System.Windows.Forms.Application]::DoEvents(); Start-Sleep -Milliseconds 200 }
    $p.WaitForExit()
    return $p.ExitCode
}

# $arg: "<source>|<new name>|<1 to copy node_modules>"
function Invoke-CloneSite([string]$arg) {
    $src, $dst, $nm = "$arg" -split '\|'
    $withNm = $nm -eq '1'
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
    $fileBytes = Get-RoboBytes $srcPub $skip
    $need = $fileBytes + [long](Invoke-Mysql "SELECT COALESCE(SUM(DATA_LENGTH + INDEX_LENGTH), 0) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$srcDb'")
    try {
        $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($script:SitesDir))).AvailableFreeSpace
        if ($free -lt $need + 500MB) { Write-Log ("Clone FAILED - not enough free space: it needs about {0:N0} MB and {1:N0} MB is free." -f ($need / 1MB), ($free / 1MB)) 'err'; Set-JobProgress ''; return }
    } catch { }

    $made = @{ db = $false; dir = $false; conf = $false }
    try {
        # 1) database: a copy of the source's, under the new name. The source is only read.
        Set-JobProgress 'Copying the database'
        Write-Log '  Copying the database...' ; Flush-UI
        & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e ('CREATE DATABASE `' + $dst + '` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;') 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'could not create the database.' }
        $made.db = $true
        $conn = '--protocol=TCP --host=127.0.0.1 --port=3307 -u root --default-character-set=utf8mb4'
        $pipe = "`"`"$($script:MysqldumpExe)`" $conn --single-transaction --routines --triggers --hex-blob `"$srcDb`" | `"$($script:MysqlExe)`" $conn `"$dst`"`""
        [void](Wait-Program 'cmd.exe' "/d /s /c $pipe")
        $want = Invoke-Mysql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$srcDb'"
        $got  = Invoke-Mysql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$dst'"
        if (-not $got -or $got -ne $want) { throw "the database copy is incomplete ($got of $want tables)." }
        Write-Log "  Database copied ($got tables)." ; Flush-UI

        # 2) files, with robocopy (many small files copy far faster than with Copy-Item)
        $mb = [math]::Round($fileBytes / 1MB)
        Set-JobProgress "Copying files ($mb MB)"
        $note = if ($withNm) { '' } else { ', without node_modules' }
        Write-Log "  Copying files ($mb MB$note)..." ; Flush-UI
        New-Item -ItemType Directory -Force -Path $dstDir | Out-Null
        $made.dir = $true
        $roboArgs = @("`"$srcPub`"", "`"$dstPub`"", '/E', '/XJ', '/R:1', '/W:1', '/MT:16', '/NFL', '/NDL', '/NJH', '/NJS', '/NP')
        if ($skip) { $roboArgs += '/XD'; $roboArgs += @($skip | ForEach-Object { "`"$_`"" }) }
        $code = Wait-Program 'robocopy.exe' ($roboArgs -join ' ')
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
        Set-JobProgress 'Updating addresses'
        Write-Log "  Changing addresses from port $srcPort to $port..." ; Flush-UI
        $hosts = New-Object Collections.Generic.List[string]
        foreach ($h in @('localhost', '127.0.0.1', (Get-LocalIp))) { if (-not $hosts.Contains($h)) { $hosts.Add($h) } }
        $prefix = 'wp_'
        $m = [regex]::Match($txt, '\$table_prefix\s*=\s*[''"]([A-Za-z0-9_]+)[''"]')
        if ($m.Success) { $prefix = $m.Groups[1].Value }
        foreach ($u in (& $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -N -e "SELECT option_value FROM ``$dst``.``$($prefix)options`` WHERE option_name IN ('siteurl', 'home')" 2>$null)) {
            $h = [regex]::Match("$u", '^https?://([^/:]+)').Groups[1].Value
            if ($h -and -not $hosts.Contains($h)) { $hosts.Add($h) }
        }
        $pairs = New-Object Collections.Generic.List[object]
        foreach ($h in $hosts) {
            $pairs.Add(@("//$h`:$srcPort", "//$h`:$port"))
            $pairs.Add(@("\/\/$h`:$srcPort", "\/\/$h`:$port"))
            $pairs.Add(@("%2F%2F$h%3A$srcPort", "%2F%2F$h%3A$port"))
        }
        $back = "$($script:BASE)\sites\$src\"; $backNew = "$($script:BASE)\sites\$dst\"
        $fwd  = $back.Replace('\', '/');    $fwdNew = $backNew.Replace('\', '/')
        $pairs.Add(@($back.Replace('\', '\\'), $backNew.Replace('\', '\\')))
        $pairs.Add(@($back, $backNew))
        $pairs.Add(@($fwd.Replace('/', '\/'), $fwdNew.Replace('/', '\/')))
        $pairs.Add(@($fwd, $fwdNew))
        $json = '[' + (($pairs | ForEach-Object { '[' + (ConvertTo-Json -InputObject "$($_[0])" -Compress) + ',' + (ConvertTo-Json -InputObject "$($_[1])" -Compress) + ']' }) -join ',') + ']'
        $pairsFile = Join-Path $dstDir '_clone-pairs.json'
        [IO.File]::WriteAllText($pairsFile, $json, (New-Object Text.UTF8Encoding $false))
        $php = Join-Path $script:BASE 'php\php.exe'
        $ini = Join-Path $script:BASE 'php\php.ini'
        $out = & $php -c $ini -f (Join-Path $script:ScriptsDir 'php\clone-replace.php') 3307 $dst $pairsFile 2>&1
        $phpExit = $LASTEXITCODE
        Remove-Item -LiteralPath $pairsFile -Force -ErrorAction SilentlyContinue
        $res = $null
        foreach ($l in @($out)) { if ("$l" -match '^\{"tables"') { $res = "$l" | ConvertFrom-Json } }
        if ($phpExit -ne 0 -or -not $res) { throw "updating the addresses failed: $(("$out" -replace '\s+', ' ').Trim())" }
        Write-Log "  Addresses updated in $($res.rows) rows." ; Flush-UI
        if (@($res.skipped).Count) { Write-Log "  Not searched (no primary key): $(@($res.skipped) -join ', ')." 'warn' }

        Set-Content -LiteralPath $script:PortsFile -Value $port
        if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null }
        Set-JobProgress ''
        Write-Log "Site '$dst' cloned from '$src' -> http://localhost:$port" 'ok'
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
