# ============================================================================
#  cp-reset.ps1  -  Restore a database backup, and Reset site
#  Dot-sourced by the dashboard's bridge.ps1, after cp-sites.ps1.
#  Both build the new tables in a database of their own first (wprack_new_*).
#  Only when that is complete do they take the live tables' place, in one
#  all-or-nothing step (scripts\php\site-reset.php), so a failure on the way
#  changes nothing.
# ============================================================================

# ---- shared pieces ---------------------------------------------------------------
# The site's database and prefix, checked. Throws with the reason it can't be changed.
function Get-ResetTarget([string]$name) {
    if ($name -notmatch '^[a-zA-Z0-9_-]+$') { throw 'invalid site name.' }
    if (-not (Test-Path -LiteralPath (Join-Path $script:SitesDir "$name\public\wp-config.php"))) { throw "'$name' has no wp-config.php." }
    if (-not (Test-Proc 'mysqld')) { throw 'MySQL is not running (start the stack first).' }
    $db = Get-SiteDbName $name
    if ($db -notmatch '^[A-Za-z0-9_-]+$' -or $db -in 'mysql', 'sys', 'information_schema', 'performance_schema') { throw "its database name '$db' is not supported." }
    # A wp-config.php copied by hand can point two sites at one database.
    foreach ($d in Get-ChildItem -LiteralPath $script:SitesDir -Directory -ErrorAction SilentlyContinue) {
        if ($d.Name -ne $name -and (Test-Path -LiteralPath (Join-Path $d.FullName 'public\wp-config.php')) -and (Get-SiteDbName $d.Name) -eq $db) { throw "the site '$($d.Name)' uses the same database ($db)." }
    }
    return @{ db = $db; prefix = (Get-SiteTablePrefix $name) }
}

# Runs site-reset.php. Returns its JSON result; throws with what it said.
# -Plugins: the site's plugins run, so the stack's catchers do too (their mail
# must be caught), and a plugin that hangs is stopped after 2 minutes.
function Invoke-SitePhp([string[]]$arguments, [switch]$Plugins) {
    $tag  = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF = Join-Path $env:TEMP "localhost-wp-reset-$tag.out"
    $errF = Join-Path $env:TEMP "localhost-wp-reset-$tag.err"
    $php = Join-Path $script:BASE 'php\php.exe'
    $ini = Join-Path $script:BASE 'php\php.ini'
    $pre = if ($Plugins) { '' } else { '-d auto_prepend_file= ' }
    $line = "-c `"$ini`" $pre-f `"$(Join-Path $script:ScriptsDir 'php\site-reset.php')`" -- " + (($arguments | ForEach-Object { "`"$_`"" }) -join ' ')
    try {
        $code = Wait-Program $php $line $null $outF $errF $(if ($Plugins) { 120 } else { 0 })
        $out = (Read-SharedText $outF) -split "`r?`n"
        $res = $null
        foreach ($l in $out) { if ($l -match '^RESULT (\{.*\})\s*$') { $res = $Matches[1] } }
        if ($code -eq 0 -and $null -ne $res) { return $res | ConvertFrom-Json }
        # PHP says everything twice (log and screen) and warns about the constants set on
        # purpose. A fatal error's own line says it all; else what is left.
        $said = @((Read-SharedText $errF) -split "`r?`n" | ForEach-Object { "$_".Trim() -replace '^PHP (?=\w+( \w+)?:)', '' -replace ':\s{2,}', ': ' } | Where-Object { $_ -and $_ -notmatch 'already defined' } | Select-Object -Unique)
        $fatal = @($said | Where-Object { $_ -match '^(Fatal|Parse) error' })
        $why = if ($fatal.Count) { $fatal[0] } elseif ($said.Count) { $said -join ' ' } else { (@($out | Where-Object { "$_".Trim() }) | Select-Object -Last 3) -join ' ' }
        if ($why.Length -gt 400) { $why = $why.Substring(0, 400) + '...' }
        throw $(if ($code -eq -9) { 'it took longer than 2 minutes.' } elseif ($why) { $why } else { "PHP stopped (exit $code)." })
    } finally { Remove-Item -LiteralPath $outF, $errF -Force -ErrorAction SilentlyContinue }
}

function New-WorkDb {
    $n = 'wprack_new_' + [guid]::NewGuid().ToString('N').Substring(0, 8)
    & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e "CREATE DATABASE ``$n`` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'could not create a working database.' }
    return $n
}
function Remove-WorkDb([string]$n) {
    if ($n -match '^wprack_new_[0-9a-f]{8}$') { & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e "SET foreign_key_checks = 0; DROP DATABASE IF EXISTS ``$n``" 2>$null | Out-Null }
}

# Loads a dump into a database that has nothing in it. Throws when any of it fails.
function Import-Dump([string]$path, [string]$db, [string]$prefix) {
    $sql = Join-Path (Split-Path -Parent $path) "_load-$PID.sql"
    $err = Join-Path $env:TEMP "localhost-wp-load-$PID.err"
    try {
        Set-JobProgress 'Reading the database copy'
        [void](Invoke-SitePhp @('prepare', $path, $sql))
        Set-JobProgress 'Loading the database'
        # --one-database: should a USE line get this far, what follows it is ignored, not run elsewhere.
        $code = Wait-Program $script:MysqlExe "--protocol=TCP --host=127.0.0.1 --port=3307 -u root --default-character-set=utf8mb4 --max-allowed-packet=1G --init-command=`"SET SESSION sql_log_bin=0`" --one-database -e `"source $($sql.Replace('\', '/'))`" `"$db`"" $null "$err.out" $err
        $why = ((Read-SharedText $err) -split "`r?`n" | Where-Object { $_ -match 'ERROR' }) -join ' '
        if ($code -ne 0 -or $why) { throw "the database could not be loaded. $why" }
        $has = Invoke-Mysql "SELECT COUNT(*) FROM ``$db``.``$($prefix)options`` WHERE option_name = 'siteurl'"
        if ($has -ne '1') { throw "it has no WordPress tables with the prefix $prefix." }
    } finally { Remove-Item -LiteralPath $sql, $err, "$err.out" -Force -ErrorAction SilentlyContinue }
}

# "Back up the database first". Throws when that didn't work.
function Invoke-BackupFirst([string]$name, [string]$db) {
    if ($db -ne $name) { throw "the site uses the database '$db', which Back up doesn't cover." }
    Set-JobProgress "Backing up $name first"
    $started = (Get-Date).AddSeconds(-2)
    Invoke-Backup $name
    $new = Get-ChildItem -LiteralPath (Join-Path $script:SitesDir "$name\sql") -Filter 'backup-*.sql' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $started -and $_.Length -gt 512 } | Select-Object -First 1
    if (-not $new) { throw 'the backup did not work.' }
}

# ---- Restore -----------------------------------------------------------------------
$script:BackupPattern = '^backup-\d{4}(-\d\d){4}\.sql\z'

function Get-SiteBackups([string]$name) {
    Get-ChildItem -LiteralPath (Join-Path $script:SitesDir "$name\sql") -Filter 'backup-*.sql' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $script:BackupPattern } | Sort-Object LastWriteTime -Descending | ForEach-Object {
        [ordered]@{ file = $_.Name; size = $_.Length; time = $_.LastWriteTime.ToString('o') }
    }
}

# The backup's full path, or '' when that isn't one of the site's backups.
function Get-SiteBackupPath([string]$name, [string]$file) {
    if ($name -notmatch '^[a-zA-Z0-9_-]+$' -or $file -notmatch $script:BackupPattern) { return '' }
    $p = Join-Path $script:SitesDir "$name\sql\$file"
    if (Test-Path -LiteralPath $p -PathType Leaf) { return $p }
    return ''
}

# $arg: "<site>|<backup file>|<1 to back up the current database first>"
function Invoke-RestoreBackup([string]$arg) {
    $name, $file, $first = "$arg" -split '\|'
    $work = ''
    try {
        $t = Get-ResetTarget $name
        $path = Get-SiteBackupPath $name $file
        if (-not $path) { throw 'that backup is not there any more.' }
        Write-Log "Restoring '$name' from $file..." ; Flush-UI
        $work = New-WorkDb
        # Loaded before the backup is made: a new backup can push the oldest one out.
        Import-Dump $path $work $t.prefix
        if ($first -eq '1') { Invoke-BackupFirst $name $t.db }
        Set-JobProgress 'Putting it in place'
        $r = Invoke-SitePhp @('swap', '3307', $t.db, $work, '*')
        Write-Log "Database of '$name' restored from $file ($($r.tables) tables)." 'ok'
    } catch { Write-Log "Restore FAILED - $($_.Exception.Message) The database was not changed." 'err' }
    finally { Remove-WorkDb $work; Set-JobProgress '' }
}

# ---- Reset site ------------------------------------------------------------------
$script:CoreTables = @('commentmeta', 'comments', 'links', 'options', 'postmeta', 'posts', 'term_relationships', 'term_taxonomy', 'termmeta', 'terms', 'usermeta', 'users')

# A multisite network is never reset, not even in part: its own tables and every
# subsite's look like custom tables, and only the main site's theme would be kept.
function Assert-NotNetwork([string]$name, $t) {
    $net = [IO.File]::ReadAllText((Join-Path $script:SitesDir "$name\public\wp-config.php")) -match $script:MultisiteRx
    if (-not $net) { $net = (Invoke-Mysql "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$($t.db)' AND TABLE_NAME IN ('$($t.prefix)blogs', '$($t.prefix)sitemeta')") -eq '2' }
    if ($net) { throw "'$name' is a multisite, and Reset doesn't support those. To start over, delete it and create a new one." }
}

# The tables plugins and themes added.
function Get-CustomTables([string]$db, [string]$prefix) {
    $core = @($script:CoreTables | ForEach-Object { "$prefix$_" })
    @(& $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -N -e "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = '$db' AND TABLE_TYPE = 'BASE TABLE' ORDER BY 1" 2>$null |
        ForEach-Object { "$_".Trim() } | Where-Object { $_ -and $_.StartsWith($prefix, 'OrdinalIgnoreCase') -and $core -notcontains $_ })
}

# What Reset site's dialog shows.
function Get-ResetInfo([string]$name) {
    $t = Get-ResetTarget $name
    Assert-NotNetwork $name $t
    $content = Join-Path $script:SitesDir "$name\public\wp-content"
    $count = { param($sub) @(Get-ChildItem -LiteralPath (Join-Path $content $sub) -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'index.php' }).Count }
    $q = "SELECT u.user_login FROM ``$($t.db)``.``$($t.prefix)users`` u JOIN ``$($t.db)``.``$($t.prefix)usermeta`` m ON m.user_id = u.ID AND m.meta_key = '$($t.prefix)capabilities' WHERE m.meta_value LIKE '%administrator%' ORDER BY u.ID LIMIT 1"
    [ordered]@{
        plugins = & $count 'plugins'
        themes  = & $count 'themes'
        uploads = & $count 'uploads'
        tables  = @(Get-CustomTables $t.db $t.prefix)
        admin   = Invoke-Mysql $q
        keep    = @(Get-KeptThemes $name $t.db $t.prefix)
    }
}

# The themes Delete themes leaves: the newest WordPress default theme, or (when
# there is none) the active theme with its parent. A site needs one.
function Get-KeptThemes([string]$name, [string]$db, [string]$prefix) {
    $order = @('twentyten', 'twentyeleven', 'twentytwelve', 'twentythirteen', 'twentyfourteen', 'twentyfifteen', 'twentysixteen', 'twentyseventeen', 'twentynineteen', 'twentytwenty', 'twentytwentyone', 'twentytwentytwo', 'twentytwentythree', 'twentytwentyfour', 'twentytwentyfive', 'twentytwentysix', 'twentytwentyseven')
    $dir = Join-Path $script:SitesDir "$name\public\wp-content\themes"
    for ($i = $order.Count - 1; $i -ge 0; $i--) { if (Test-Path -LiteralPath (Join-Path $dir "$($order[$i])\style.css")) { return $order[$i] } }
    foreach ($o in 'stylesheet', 'template') { $v = Invoke-Mysql "SELECT option_value FROM ``$db``.``$($prefix)options`` WHERE option_name = '$o'"; if ($v) { $v } }
}

# Deletes a file or folder for good. A linked folder (a junction to a plugin
# kept elsewhere, say) loses the link only, never what it points to.
function Remove-Tree([string]$path) {
    $a = [IO.File]::GetAttributes($path)
    $isDir = [bool]($a -band [IO.FileAttributes]::Directory)
    if ($isDir -and -not ($a -band [IO.FileAttributes]::ReparsePoint)) {
        foreach ($f in [IO.Directory]::GetFiles($path)) {
            $fa = [IO.File]::GetAttributes($f)
            if ($fa -band [IO.FileAttributes]::ReadOnly) { [IO.File]::SetAttributes($f, [IO.FileAttributes]::Normal) }   # git's object files
            [IO.File]::Delete($f)
        }
        foreach ($d in [IO.Directory]::GetDirectories($path)) { Remove-Tree $d }
    }
    if ($isDir) { if ($a -band [IO.FileAttributes]::ReadOnly) { (New-Object IO.DirectoryInfo $path).Attributes = 'Directory' }; [IO.Directory]::Delete($path, $false) }
    else { if ($a -band [IO.FileAttributes]::ReadOnly) { [IO.File]::SetAttributes($path, [IO.FileAttributes]::Normal) }; [IO.File]::Delete($path) }
}

# Empties wp-content\<sub> (except $keep): for good, or into $recycle when given.
# Returns how many went and which are still there.
function Clear-ContentFolder([string]$name, [string]$sub, [string]$recycle, [string[]]$keep) {
    $dir = Join-Path $script:SitesDir "$name\public\wp-content\$sub"
    $r = @{ gone = 0; stuck = @() }
    $items = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'index.php' -and $keep -notcontains $_.Name })
    if (-not $items.Count) { return $r }
    if ($recycle) { $to = Join-Path $recycle $sub; New-Item -ItemType Directory -Force -Path $to | Out-Null }
    foreach ($i in $items) {
        try {
            if (-not $recycle)        { Remove-Tree $i.FullName }
            elseif ($i.PSIsContainer) { [IO.Directory]::Move($i.FullName, (Join-Path $to $i.Name)) }
            else                      { [IO.File]::Move($i.FullName, (Join-Path $to $i.Name)) }
            $r.gone++
        } catch { $r.stuck += $i.Name }
    }
    return $r
}

# full = reset the database; theme, plugins = make the current ones active again
# after it; backup = back up first; del-* = delete files; recycle = to a folder
$script:ResetFlags = @('full', 'theme', 'plugins', 'backup', 'transients', 'mods', 'tables-empty', 'tables-drop', 'del-plugins', 'del-themes', 'del-uploads', 'recycle')
$script:ResetActions = @('full', 'transients', 'mods', 'tables-empty', 'tables-drop', 'del-plugins', 'del-themes', 'del-uploads')

# $arg: "<site>|<flags, comma separated>"
function Invoke-ResetSite([string]$arg) {
    $name, $list = "$arg" -split '\|', 2
    $f = @("$list" -split ',' | Where-Object { $script:ResetFlags -contains $_ })
    $full = $f -contains 'full'
    $work = ''; $changed = $false
    try {
        $t = Get-ResetTarget $name
        if (-not @($f | Where-Object { $script:ResetActions -contains $_ }).Count) { throw 'nothing was ticked.' }
        $pub = Join-Path $script:SitesDir "$name\public"
        Assert-NotNetwork $name $t
        Write-Log "Resetting '$name'..." 'warn' ; Flush-UI

        # What has to be read before anything changes.
        $active = @()
        if ($full -and $f -contains 'plugins' -and $f -notcontains 'del-plugins') {
            $raw = Invoke-Mysql "SELECT option_value FROM ``$($t.db)``.``$($t.prefix)options`` WHERE option_name = 'active_plugins'"
            $active = @([regex]::Matches($raw, 's:\d+:"([^"]+\.php)"') | ForEach-Object { $_.Groups[1].Value })
        }
        $keep = @(if ($f -contains 'del-themes') { Get-KeptThemes $name $t.db $t.prefix })
        if ($f -contains 'del-themes' -and -not $keep.Count) { throw 'no theme could be kept.' }
        if ($f -contains 'backup') { Invoke-BackupFirst $name $t.db }

        # 1) database
        if ($full) {
            Set-JobProgress 'Installing a fresh WordPress'
            Write-Log '  Installing a fresh WordPress database...' ; Flush-UI
            $work = New-WorkDb
            $theme = if ($f -contains 'theme' -and $f -notcontains 'del-themes') { '1' } else { '0' }
            $r = Invoke-SitePhp @('install', '3307', $t.db, $work, $t.prefix, $pub.Replace('\', '/'), $theme)
            Set-JobProgress 'Putting it in place'
            [void](Invoke-SitePhp @('swap', '3307', $t.db, $work, $t.prefix))
            $changed = $true
            Write-Log "  Database reset. Log in as $($r.user), with the same password." ; Flush-UI
        }
        # A full reset covers these already.
        $parts = @()
        if (-not $full) {
            $parts = @($f | Where-Object { $_ -in 'transients', 'mods', 'tables-empty', 'tables-drop' })
            if ($f -contains 'del-plugins') { $parts += 'plugins' }
        }
        # A default theme is its own parent; a kept child theme is already the active one.
        $to = if ($keep.Count -eq 1) { $keep[0] } else { '-' }
        if ($parts.Count -or $to -ne '-') {
            Set-JobProgress 'Changing the database'
            $changed = $true
            $r = Invoke-SitePhp @('parts', '3307', $t.db, $t.prefix, $(if ($parts.Count) { $parts -join ',' } else { '-' }), $to)
            if ($null -ne $r.transients) { Write-Log "  Transients deleted ($($r.transients) rows)." }
            if ($null -ne $r.mods)       { Write-Log "  Theme options reset ($($r.mods))." }
            if ($null -ne $r.tables)     { Write-Log "  Custom tables $(if ($f -contains 'tables-drop') { 'deleted' } else { 'emptied' }): $($r.tables)." }
        }

        # 2) files
        $rel = "recycle\$((Get-Date).ToString('yyyy-MM-dd-HH-mm-ss'))"
        $recycle = if ($f -contains 'recycle') { Join-Path $script:SitesDir "$name\$rel" } else { '' }
        foreach ($sub in 'plugins', 'themes', 'uploads') {
            if ($f -notcontains "del-$sub") { continue }
            Set-JobProgress "Deleting $sub"
            $changed = $true
            $m = Clear-ContentFolder $name $sub $recycle $(if ($sub -eq 'themes') { $keep } else { @() })
            Write-Log $(if ($recycle) { "  $($m.gone) moved from $sub to sites\$name\$rel\$sub." } else { "  $($m.gone) deleted from $sub." }) ; Flush-UI
            if ($m.stuck.Count) { Write-Log "  In use, still in $sub`: $($m.stuck -join ', '). Close what uses them and try again." 'warn' }
        }

        # 3) plugins back on, one PHP run each, so one that crashes stops only itself.
        #    Those that fail get a second try: they may need one that came later.
        $todo = $active; $why = @{}
        for ($try = 1; $try -le 2 -and $todo.Count; $try++) {
            $left = @(); $i = 0
            foreach ($p in $todo) {
                Set-JobProgress "Activating plugins: $(($p -split '/')[0])" ([int](100 * $i++ / $todo.Count))
                try { $r = Invoke-SitePhp @('activate', $pub.Replace('\', '/'), $p) -Plugins; if (-not $r.active) { throw 'it did not stay active.' } }
                catch { $left += $p; $why[$p] = "$($_.Exception.Message)" }
            }
            if ($left.Count -eq $todo.Count) { break }   # no progress, no use trying again
            $todo = $left
        }
        if ($active.Count) { Write-Log "  Plugins activated: $($active.Count - $todo.Count) of $($active.Count)." }
        foreach ($p in $todo) { Write-Log "  Not activated: $p - $($why[$p])" 'warn' }

        Write-Log "Site '$name' reset." 'ok'
    } catch {
        Write-Log "Reset FAILED - $($_.Exception.Message) $(if ($changed) { 'Part of it was done.' } else { 'Nothing was changed.' })" 'err'
    } finally { Remove-WorkDb $work; Set-JobProgress '' }
}
