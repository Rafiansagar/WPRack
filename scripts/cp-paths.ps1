# ============================================================================
#  cp-paths.ps1  -  a stack folder that was renamed, moved or copied
#  Setup writes the stack's full folder path into the Nginx, MySQL, PHP and
#  WP-CLI config files. After the folder moves, those paths point at the old
#  place and the stack can't start. Get-PathMismatch notices that (the
#  dashboard then offers Fix paths instead of Start), and Invoke-FixPaths
#  rewrites the old path to the new one:
#    - only inside this stack's own config files (listed below)
#    - every changed file is copied to config\path-fix-backup\<time>\ first
#    - each file is written whole through a temporary file, and if one fails,
#      the files already changed are put back
#    - "E:\localhost-wp" never matches inside "E:\localhost-wp-8.5"
#  Then it starts the stack and, when asked, replaces the old folder path in
#  site databases too (each one backed up first, only where it was found).
#  Dot-sourced by bridge.ps1 after cp-core / cp-stack / cp-sites.
# ============================================================================

# Config files that hold the stack's folder path. Sites' own files are never touched.
function Get-StackPathFiles {
    $b = $script:BASE
    $files = New-Object Collections.Generic.List[string]
    # Linux (Docker): the saved container command lines hold the folder path too.
    foreach ($rel in 'nginx\conf\nginx.conf', 'mysql\my.ini', 'php\php.ini', 'wp-cli\wp.bat', 'php\php-fpm.conf', 'docker\commands.json', 'docker\compose.json') {
        $f = Join-Path $b $rel
        if (Test-Path -LiteralPath $f) { $files.Add($f) }
    }
    foreach ($dir in (Join-Path $b 'config\nginx'), (Join-Path $b 'config\nginx\disabled')) {
        if (Test-Path -LiteralPath $dir) { Get-ChildItem -LiteralPath $dir -Filter *.conf -File -ErrorAction SilentlyContinue | ForEach-Object { $files.Add($_.FullName) } }
    }
    $iniDir = Join-Path $b 'config\php-ini'
    if (Test-Path -LiteralPath $iniDir) { Get-ChildItem -LiteralPath $iniDir -Filter *.ini -File -ErrorAction SilentlyContinue | ForEach-Object { $files.Add($_.FullName) } }
    return $files.ToArray()
}

function Format-StackPath([string]$p) {
    if ($script:OnLinux) { return $p.Trim().Trim('"').TrimEnd('/') }
    $p.Trim().Trim('"').Replace('/', '\').TrimEnd('\')
}

# Stack folders the config files were written for, other than this one. Read
# from the lines setup itself writes: MySQL's basedir, Nginx's pid file and
# PHP's extension_dir. Empty when everything matches, and on a stack that
# isn't set up yet (a fresh copy has nothing to fix, and Setup must stay open).
function Get-StoredStackBases {
    $b = $script:BASE
    $found = New-Object Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath (Join-Path $b 'mysql\my.ini'))) { return @() }
    $rules = @(
        @('mysql\my.ini',          '(?im)^\s*basedir\s*=\s*"?(.+?)[\\/]mysql"?\s*$'),
        @('mysql\my.ini',          '(?im)^\s*datadir\s*=\s*"?(.+?)[\\/]mysql[\\/]data"?\s*$'),
        @('nginx\conf\nginx.conf', '(?im)^\s*pid\s+"?(.+?)[\\/]nginx[\\/]logs[\\/]nginx\.pid"?\s*;'),
        @('php\php.ini',           '(?im)^\s*extension_dir\s*=\s*"?(.+?)[\\/]php[\\/]ext"?\s*$')
    )
    foreach ($r in $rules) {
        $f = Join-Path $b $r[0]
        if (-not (Test-Path -LiteralPath $f)) { continue }
        $m = [regex]::Match([IO.File]::ReadAllText($f), $r[1])
        if (-not $m.Success) { continue }
        $p = Format-StackPath $m.Groups[1].Value
        if ($p -and -not $p.Equals($b.TrimEnd('\'), [StringComparison]::OrdinalIgnoreCase) -and -not ($found | Where-Object { $_.Equals($p, [StringComparison]::OrdinalIgnoreCase) })) {
            $found.Add($p)
        }
    }
    return $found.ToArray()
}

# $null, or @{ from = 'E:\localhost-wp'; froms = @(...); to = <this folder> }.
# Cached until one of the three files above changes (the dashboard asks often).
function Get-PathMismatch([switch]$Fresh) {
    $b = $script:BASE
    $stamp = (@('mysql\my.ini', 'nginx\conf\nginx.conf', 'php\php.ini') | ForEach-Object {
        $f = Join-Path $b $_
        if (Test-Path -LiteralPath $f) { (Get-Item -LiteralPath $f).LastWriteTimeUtc.Ticks } else { 0 }
    }) -join ','
    if (-not $Fresh -and $script:PathMismatchStamp -eq $stamp) { return $script:PathMismatch }
    $olds = @(Get-StoredStackBases)
    $script:PathMismatch = if ($olds.Count) { @{ from = $olds[0]; froms = @($olds); to = $b.TrimEnd('\') } } else { $null }
    $script:PathMismatchStamp = $stamp
    return $script:PathMismatch
}

# Text as bytes, one char per byte, so any file encoding passes through untouched;
# paths are turned into their UTF-8 bytes the same way.
$script:Latin1 = [Text.Encoding]::GetEncoding(28591)
function ConvertTo-ByteText([string]$s) { $script:Latin1.GetString([Text.Encoding]::UTF8.GetBytes($s)) }

# Replaces $old with $new in $text, both slash styles, only as a whole folder
# name (followed by a slash, quote, space, ; or the end) and never where the
# text already reads $new (so running it twice changes nothing).
function Update-PathText([string]$text, [string]$old, [string]$new) {
    foreach ($style in '\', '/') {
        $o = ConvertTo-ByteText $old.Replace('\', $style)
        $n = ConvertTo-ByteText $new.Replace('\', $style)
        $pattern = '(?i)(?<![A-Za-z0-9_])' + [regex]::Escape($o) + '(?=[\\/"'';\s]|$)'
        $text = [regex]::Replace($text, $pattern, [Text.RegularExpressions.MatchEvaluator] {
            param($m)
            if ($text.Length -ge $m.Index + $n.Length -and $text.Substring($m.Index, $n.Length).Equals($n, [StringComparison]::OrdinalIgnoreCase)) { return $m.Value }
            return $n
        }.GetNewClosure())
    }
    return $text
}

# Rewrites the config files. Returns the list of changed files (relative), or
# throws after putting back every file it had already changed.
function Update-StackPathFiles([string[]]$olds, [string]$new, [string]$backupDir) {
    $b = $script:BASE.TrimEnd('\')
    $plan = New-Object Collections.Generic.List[object]
    foreach ($f in @(Get-StackPathFiles)) {
        $bytes = [IO.File]::ReadAllBytes($f)
        $text = $script:Latin1.GetString($bytes)
        $out = $text
        foreach ($o in $olds) { $out = Update-PathText $out $o $new }
        if ($out -cne $text) { $plan.Add(@{ file = $f; rel = $f.Substring($b.Length + 1); bytes = $script:Latin1.GetBytes($out) }) }
    }
    if (-not $plan.Count) { return @() }

    # 1) every file to change is copied to the backup folder first
    foreach ($p in $plan) {
        $dest = Join-Path $backupDir $p.rel
        New-Item -ItemType Directory -Force -Path (Split-Path $dest) | Out-Null
        Copy-Item -LiteralPath $p.file -Destination $dest -Force -ErrorAction Stop
    }
    # 2) each file written whole: a temporary file next to it, then swapped in
    $done = New-Object Collections.Generic.List[object]
    try {
        foreach ($p in $plan) {
            $tmp = "$($p.file).path-fix.tmp"
            [IO.File]::WriteAllBytes($tmp, $p.bytes)
            [IO.File]::Replace($tmp, $p.file, [NullString]::Value)
            $done.Add($p)
        }
    } catch {
        $why = $_.Exception.Message
        foreach ($p in $done) { try { Copy-Item -LiteralPath (Join-Path $backupDir $p.rel) -Destination $p.file -Force } catch { } }
        foreach ($p in $plan) { Remove-Item -LiteralPath "$($p.file).path-fix.tmp" -Force -ErrorAction SilentlyContinue }
        throw "$why The files already changed were put back."
    }
    return @($plan | ForEach-Object { $_.rel })
}

# Old folder path as it can appear in a database: plain, JSON-escaped, with
# either slash, with an upper- or lower-case drive letter. Each ends in a
# slash, so "E:\localhost-wp" never matches inside "E:\localhost-wp-8.5".
function Get-PathPairs([string]$old, [string]$new) {
    $pairs = New-Object Collections.Generic.List[object]
    $drives = @($old)
    if ($old -match '^[A-Za-z]:') {
        $lower = $old.Substring(0, 1).ToLower() + $old.Substring(1)
        $upper = $old.Substring(0, 1).ToUpper() + $old.Substring(1)
        $drives = @($upper, $lower) | Select-Object -Unique
    }
    foreach ($o in $drives) {
        $back = "$o\"; $backNew = "$new\"
        $fwd = $back.Replace('\', '/'); $fwdNew = $backNew.Replace('\', '/')
        $pairs.Add(@($back.Replace('\', '\\'), $backNew.Replace('\', '\\')))
        $pairs.Add(@($back, $backNew))
        $pairs.Add(@($fwd.Replace('/', '\/'), $fwdNew.Replace('/', '\/')))
        $pairs.Add(@($fwd, $fwdNew))
    }
    return $pairs.ToArray()
}

# How many option rows mention any of the old path forms (a quick look; the
# full replace then searches every table of that site).
function Get-OldPathCount([string]$db, [string]$prefix, $pairs) {
    $conds = foreach ($p in $pairs) { "LOCATE('$("$($p[0])".Replace('\', '\\').Replace("'", "''"))', option_value) > 0" }
    $sql = "SELECT COUNT(*) FROM ``$db``.``$($prefix)options`` WHERE $($conds -join ' OR ')"
    $n = 0; [void][int]::TryParse((Invoke-Mysql $sql), [ref]$n)
    return $n
}

# $arg: "1" to also replace the old folder path in site databases.
function Invoke-FixPaths([string]$arg) {
    $doDb = $arg -eq '1'
    $mm = Get-PathMismatch -Fresh
    if (-not $mm) { Write-Log 'Fix paths - the paths already match this folder. Nothing to do.' 'ok'; return }
    foreach ($n in 'mysqld', 'php-cgi', 'nginx', 'mailpit') {
        if (Test-Proc $n) { Write-Log 'Fix paths FAILED - stop the stack first. Nothing was changed.' 'err'; return }
    }
    $new = $script:BASE.TrimEnd('\')
    Write-Log "Fixing paths: this stack was at $($mm.froms -join ', ') and is now at $new." ; Flush-UI

    # 1) config files
    Set-JobProgress 'Updating config files' -1
    $backupDir = Join-Path $script:BASE ("config\path-fix-backup\" + (Get-Date).ToString('yyyy-MM-dd-HH-mm-ss'))
    try { $changed = @(Update-StackPathFiles $mm.froms $new $backupDir) }
    catch { Write-Log "Fix paths FAILED - $($_.Exception.Message)" 'err'; Set-JobProgress ''; return }
    Write-Log "  Updated $($changed.Count) config files: $($changed -join ', ')."
    Write-Log "  The old versions are in config\path-fix-backup\$(Split-Path $backupDir -Leaf)."
    if (Get-PathMismatch -Fresh) {
        Write-Log '  Some paths still point at the old folder. The stack was not started.' 'err'
        Set-JobProgress ''; return
    }
    # PHP's saved compiled files are keyed by the old file paths; they would never be used again.
    try { Clear-TuningCache $script:BASE } catch { }

    # 2) start, as Start would
    Set-JobProgress 'Starting the stack' -1
    Start-Stack
    if (-not $doDb) { Write-Log 'Paths fixed.' 'ok'; Set-JobProgress ''; return }

    # 3) site databases: only this stack's own MySQL, never another stack's on the same port
    if (-not (Test-Proc 'mysqld') -or @(Get-ForeignStacks).Count) {
        Write-Log '  Site databases were not checked - this stack''s MySQL is not running. Config files are fixed.' 'warn'
        Set-JobProgress ''; return
    }
    $sites = @(Get-Sites | Where-Object { Test-Path -LiteralPath (Join-Path $script:SitesDir "$($_.Name)\public\wp-config.php") })
    $dbs = Get-DbList
    $php = Join-Path $script:BASE (Exe 'php\php.exe')
    $ini = Join-Path $script:BASE 'php\php.ini'
    $fixed = 0; $failed = 0
    for ($i = 0; $i -lt $sites.Count; $i++) {
        $name = $sites[$i].Name
        Set-JobProgress "Checking site databases: $name ($($i + 1) of $($sites.Count))" ([int](100 * $i / [math]::Max(1, $sites.Count)))
        $db = Get-SiteDbName $name
        if ($dbs -notcontains $db) { continue }
        $prefix = Get-SiteTablePrefix $name
        $pairs = New-Object Collections.Generic.List[object]
        foreach ($o in $mm.froms) { foreach ($p in @(Get-PathPairs $o $new)) { $pairs.Add($p) } }
        if ((Get-OldPathCount $db $prefix $pairs) -eq 0) { continue }
        if ($db -ne $name) { Write-Log "  $name holds the old path, but uses database '$db', which Back up doesn't cover. Left as it was." 'warn'; continue }

        # a backup first, and only go on when a new one is there
        $sqlDir = Join-Path $script:SitesDir "$name\sql"
        $started = Get-Date
        Invoke-Backup $name
        $fresh = Get-ChildItem -LiteralPath $sqlDir -Filter 'backup-*.sql' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $started.AddSeconds(-2) -and $_.Length -gt 512 } | Select-Object -First 1
        if (-not $fresh) { Write-Log "  $name left as it was - its backup did not work." 'err'; $failed++; continue }

        $json = '[' + (($pairs | ForEach-Object { '[' + (ConvertTo-Json -InputObject "$($_[0])" -Compress) + ',' + (ConvertTo-Json -InputObject "$($_[1])" -Compress) + ']' }) -join ',') + ']'
        $pairsFile = Join-Path $env:TEMP "wprack-paths-$name.json"
        $phpOut = Join-Path $env:TEMP "wprack-paths-$name.out"
        $phpErr = Join-Path $env:TEMP "wprack-paths-$name.err"
        [IO.File]::WriteAllText($pairsFile, $json, (New-Object Text.UTF8Encoding $false))
        $phpArgs = "-c `"$ini`" -f `"$(Join-Path $script:ScriptsDir 'php\clone-replace.php')`" 3307 $db `"$pairsFile`""
        $exit = Wait-Program $php $phpArgs {
            $pm = [regex]::Matches((Read-SharedText $phpErr), '(?m)^progress (\d+) (\d+) (\S+)')
            if ($pm.Count) { $g = $pm[$pm.Count - 1].Groups; Set-JobProgress "Updating $name`: $($g[3].Value), table $([int]$g[1].Value + 1) of $($g[2].Value)" ([int](100 * [int]$g[1].Value / [math]::Max(1, [int]$g[2].Value))) }
        } $phpOut $phpErr
        $out = @((Read-SharedText $phpOut) -split "`r?`n") + @((Read-SharedText $phpErr) -split "`r?`n" | Where-Object { $_ -and $_ -notmatch '^progress ' })
        Remove-Item -LiteralPath $pairsFile, $phpOut, $phpErr -Force -ErrorAction SilentlyContinue
        $res = $null
        foreach ($l in $out) { if ("$l" -match '^\{"tables"') { $res = "$l" | ConvertFrom-Json } }
        if ($exit -ne 0 -or -not $res) { Write-Log "  $name FAILED: $(("$out" -replace '\s+', ' ').Trim()) Its backup is sql\$($fresh.Name)." 'err'; $failed++; continue }
        Write-Log "  $name`: old folder path replaced in $($res.rows) rows (backup first: sql\$($fresh.Name))."
        $fixed++
    }
    Set-JobProgress ''
    if ($failed) { Write-Log "Paths fixed; $failed site databases could not be updated (see above)." 'warn' }
    elseif ($fixed) { Write-Log "Paths fixed, also in $fixed site databases." 'ok' }
    else { Write-Log 'Paths fixed. No site database held the old folder path.' 'ok' }
}
