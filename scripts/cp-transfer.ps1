# ============================================================================
#  cp-transfer.ps1  -  Export a site to a zip, import one from it
#  Dot-sourced by the dashboard's bridge.ps1, after cp-sites.ps1 and cp-reset.ps1.
#  Export is Clone site into a zip, Import is Clone site from that zip. The zip:
#    wprack-site.json   the site's name, port, prefix and stack folder
#    database.sql       its database
#    public/            its files (caches left out, node_modules unless asked for)
# ============================================================================

# Opens Explorer with the file selected.
function Show-InFolder([string]$file) { try { Start-Process explorer.exe "/select,`"$file`"" } catch { } }

# Already compressed: stored as they are, which is much faster.
$script:ZipStored = @('.jpg', '.jpeg', '.png', '.gif', '.webp', '.avif', '.zip', '.gz', '.rar', '.7z', '.mp4', '.webm', '.mov', '.mp3', '.woff', '.woff2', '.pdf')

# Every file under the site's public folder that goes into the zip.
function Get-ExportFiles([string]$pub, [bool]$withNm) {
    $skip = @($script:CloneSkipDirs | ForEach-Object { Join-Path $pub $_ })
    $r = @{ files = New-Object Collections.Generic.List[object]; dirs = New-Object Collections.Generic.List[string]; links = New-Object Collections.Generic.List[string]; bytes = 0L }
    $stack = New-Object Collections.Generic.Stack[string]
    $stack.Push($pub)
    while ($stack.Count) {
        $d = New-Object IO.DirectoryInfo $stack.Pop()
        $n = 0
        foreach ($i in $d.GetFileSystemInfos()) {
            $n++
            if ($i -is [IO.FileInfo]) { $r.files.Add($i); $r.bytes += $i.Length; continue }
            if ($i.Attributes -band [IO.FileAttributes]::ReparsePoint) { $r.links.Add($i.FullName.Substring($pub.Length + 1)); continue }
            if ((-not $withNm -and $i.Name -eq 'node_modules') -or $skip -contains $i.FullName) { continue }
            $stack.Push($i.FullName)
        }
        if (-not $n) { $r.dirs.Add($d.FullName) }   # empty folders are kept too
    }
    return $r
}

# $arg: "<site>|<1 to include node_modules>"
function Invoke-ExportSite([string]$arg) {
    $name, $nm = "$arg" -split '\|'
    $dir = Join-Path $script:BASE 'exports'
    $part = ''; $sql = ''; $zip = $null; $fs = $null
    try {
        $t = Get-ResetTarget $name
        $site = Get-Sites | Where-Object { $_.Name -eq $name } | Select-Object -First 1
        if (-not $site -or -not $site.Http) { throw "'$name' isn't a site of this stack." }
        Write-Log "Exporting '$name'..." ; Flush-UI
        $pub = Join-Path $script:SitesDir "$name\public"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $file = "$name-$((Get-Date).ToString('yyyy-MM-dd-HH-mm-ss')).zip"
        $part = Join-Path $dir "_$file.part"
        $sql  = Join-Path $dir "_$name-$PID.sql"
        $err  = Join-Path $env:TEMP "localhost-wp-export-$PID.err"

        Set-JobProgress 'Copying the database'
        $code = Wait-Program $script:MysqldumpExe "--protocol=TCP --host=127.0.0.1 --port=3307 -u root --single-transaction --triggers --default-character-set=utf8mb4 --max-allowed-packet=1G --result-file=`"$sql`" `"$($t.db)`"" $null "$err.out" $err
        $why = (Read-SharedText $err).Trim()
        Remove-Item -LiteralPath $err, "$err.out" -Force -ErrorAction SilentlyContinue
        if ($code -ne 0 -or -not (Test-Path -LiteralPath $sql)) { throw "copying the database failed. $why" }
        Write-Log '  Database copied.' ; Flush-UI

        Set-JobProgress 'Listing the files'
        $all = Get-ExportFiles $pub ($nm -eq '1')
        try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($dir))).AvailableFreeSpace } catch { $free = [long]::MaxValue }
        $dbBytes = (Get-Item -LiteralPath $sql).Length
        if ($free -lt $all.bytes + $dbBytes + 200MB) { throw ('not enough free space: it may need {0:N0} MB and {1:N0} MB is free.' -f (($all.bytes + $dbBytes) / 1MB), ($free / 1MB)) }

        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        Write-Log ('  Zipping {0:N0} files ({1:N0} MB)...' -f $all.files.Count, ($all.bytes / 1MB)) ; Flush-UI
        $fs  = [IO.File]::Create($part)
        $zip = New-Object IO.Compression.ZipArchive $fs, ([IO.Compression.ZipArchiveMode]::Create)
        $fast = [IO.Compression.CompressionLevel]::Fastest; $none = [IO.Compression.CompressionLevel]::NoCompression
        $script:zipDone = 0L; $total = [math]::Max(1L, $all.bytes + $dbBytes); $script:zipAt = Get-Date
        $add = {
            param([string]$from, [string]$as, $level)
            $in = [IO.File]::Open($from, 'Open', 'Read', 'ReadWrite, Delete')   # a log being written is fine
            try {
                $e = $zip.CreateEntry($as, $level)
                $w = [IO.File]::GetLastWriteTime($from)
                if ($w.Year -ge 1980 -and $w.Year -le 2107) { $e.LastWriteTime = [DateTimeOffset]$w }
                $o = $e.Open()
                try { $in.CopyTo($o, 262144) } finally { $o.Dispose() }
                $script:zipDone += $in.Length
            } finally { $in.Dispose() }
            if (((Get-Date) - $script:zipAt).TotalMilliseconds -gt 700) {
                $script:zipAt = Get-Date
                Set-JobProgress ('Zipping: {0:N0} of {1:N0} MB' -f ($script:zipDone / 1MB), ($total / 1MB)) ([int][math]::Min(100, 100 * $script:zipDone / $total))
            }
        }
        $info = [ordered]@{ wprack = 1; name = $name; port = [int]$site.Http; prefix = $t.prefix; base = $script:BASE; ip = (Get-LocalIp); exported = (Get-Date).ToString('o'); files = $all.files.Count; bytes = $all.bytes; db = $dbBytes }
        $o = $zip.CreateEntry('wprack-site.json', $fast).Open()
        try { $b = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $info)); $o.Write($b, 0, $b.Length) } finally { $o.Dispose() }
        & $add $sql 'database.sql' $fast
        foreach ($d in $all.dirs) { if ($d.Length -gt $pub.Length) { [void]$zip.CreateEntry('public/' + $d.Substring($pub.Length + 1).Replace('\', '/') + '/') } }
        foreach ($i in $all.files) {
            try { & $add $i.FullName ('public/' + $i.FullName.Substring($pub.Length + 1).Replace('\', '/')) $(if ($script:ZipStored -contains $i.Extension) { $none } else { $fast }) }
            catch { if (Test-Path -LiteralPath $i.FullName) { throw "could not add $($i.FullName.Substring($pub.Length + 1)): $($_.Exception.Message)" } }   # deleted meanwhile: left out
        }
        Set-JobProgress 'Finishing the zip'
        $zip.Dispose(); $zip = $null; $fs.Dispose(); $fs = $null
        $final = Join-Path $dir $file
        Move-Item -LiteralPath $part -Destination $final -ErrorAction Stop
        foreach ($l in $all.links) { Write-Log "  Left out, a link to another folder: $l" 'warn' }
        Write-Log ("Site '{0}' exported - exports\{1} ({2:N1} MB)" -f $name, $file, ((Get-Item -LiteralPath $final).Length / 1MB)) 'ok'
        Show-InFolder $final
    } catch { Write-Log "Export FAILED - $($_.Exception.Message)" 'err' }
    finally {
        if ($zip) { try { $zip.Dispose() } catch { } }
        if ($fs)  { try { $fs.Dispose() } catch { } }
        foreach ($p in $part, $sql) { if ($p) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue } }
        Set-JobProgress ''
    }
}

# ---- Import ------------------------------------------------------------------------
# The zip's wprack-site.json, checked. Throws when it isn't a site exported by WPRack.
function Read-SiteZip([string]$path) {
    if ($path -notmatch '\.zip\z' -or -not (Test-Path -LiteralPath $path -PathType Leaf)) { throw 'there is no zip file there.' }
    Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
    try { $z = [IO.Compression.ZipFile]::OpenRead($path) } catch { throw 'the zip is damaged or still being copied.' }
    try {
        $e = $z.GetEntry('wprack-site.json')
        if (-not $e -or $e.Length -gt 65536) { throw "this zip wasn't made by WPRack's Export." }
        $sr = New-Object IO.StreamReader $e.Open()
        try { $j = $sr.ReadToEnd() | ConvertFrom-Json } catch { throw "this zip wasn't made by WPRack's Export." } finally { $sr.Dispose() }
        if ($j.wprack -ne 1) { throw 'this zip was made by a newer WPRack. Update WPRack first.' }
        if ("$($j.name)" -notmatch '^[a-zA-Z0-9_-]+\z' -or "$($j.prefix)" -notmatch '^[A-Za-z0-9_]+\z' -or "$($j.port)" -notmatch '^\d{2,5}\z' -or -not $j.base) { throw "the zip's wprack-site.json is not right." }
        if (-not $z.GetEntry('database.sql') -or -not $z.GetEntry('public/wp-config.php')) { throw 'the zip is missing its database or wp-config.php.' }
        return $j
    } finally { $z.Dispose() }
}

# What Import's dialog shows for a zip.
function Get-ImportInfo([string]$path) {
    $j = Read-SiteZip $path
    $free = 0L
    try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($script:SitesDir))).AvailableFreeSpace } catch { }
    [ordered]@{
        path      = $path
        name      = "$($j.name)"
        suggested = $(if (Test-CloneNameFree "$($j.name)" @(Get-DbList)) { "$($j.name)" } else { Get-FreeCloneName "$($j.name)" })
        exported  = $(if ($j.exported -is [DateTime]) { $j.exported.ToString('o') } else { "$($j.exported)" })
        files     = [long]$j.bytes
        db        = [long]$j.db
        free      = $free
    }
}

# The zips in the exports folder, newest first.
function Get-ExportZips {
    Get-ChildItem -LiteralPath (Join-Path $script:BASE 'exports') -Filter '*.zip' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | ForEach-Object {
        [ordered]@{ path = $_.FullName; file = $_.Name; size = $_.Length; time = $_.LastWriteTime.ToString('o') }
    }
}

# $arg: "<new site name>|<zip>"
function Invoke-ImportSite([string]$arg) {
    $dst, $path = "$arg" -split '\|', 2
    $made = @{ db = $false; dir = $false; conf = $false }
    $dstDir = ''; $z = $null
    try {
        if ($dst -notmatch '^[a-zA-Z0-9_-]+\z') { throw 'invalid name (use letters, numbers, - or _).' }
        if (-not (Test-Proc 'mysqld')) { throw 'MySQL is not running (start the stack first).' }
        $dbs = Get-DbList
        if ($null -eq $dbs) { throw 'MySQL did not answer.' }
        $j = Read-SiteZip $path
        if (-not (Test-CloneNameFree $dst $dbs)) { throw "'$dst' is already taken by a folder, site or database. Choose another name." }
        $need = [long]$j.bytes + 3 * [long]$j.db + 500MB
        try { $free = (New-Object IO.DriveInfo ([IO.Path]::GetPathRoot($script:SitesDir))).AvailableFreeSpace } catch { $free = [long]::MaxValue }
        if ($free -lt $need) { throw ('not enough free space: it needs about {0:N0} MB and {1:N0} MB is free.' -f ($need / 1MB), ($free / 1MB)) }

        Write-Log "Importing '$dst' from $(Split-Path -Leaf $path)..." ; Flush-UI
        $dstDir = Join-Path $script:SitesDir $dst
        $dstPub = [IO.Path]::GetFullPath((Join-Path $dstDir 'public'))
        New-Item -ItemType Directory -Force -Path $dstPub | Out-Null
        $made.dir = $true

        # 1) files
        Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
        $z = [IO.Compression.ZipFile]::OpenRead($path)
        $sql = Join-Path $dstDir '_import.sql'
        [IO.Compression.ZipFileExtensions]::ExtractToFile($z.GetEntry('database.sql'), $sql)
        $total = [math]::Max(1, $z.Entries.Count); $n = 0; $at = [DateTime]::MinValue
        $seen = New-Object 'Collections.Generic.HashSet[string]'
        Write-Log '  Unpacking the files...' ; Flush-UI
        foreach ($e in $z.Entries) {
            $n++
            if (((Get-Date) - $at).TotalMilliseconds -gt 700) { $at = Get-Date; Set-JobProgress ('Unpacking files: {0:N0} of {1:N0}' -f $n, $total) ([int](100 * $n / $total)) }
            if (-not $e.FullName.StartsWith('public/', 'Ordinal') -or $e.FullName -eq 'public/') { continue }
            # Nothing may land outside the new site's folder.
            $to = [IO.Path]::GetFullPath((Join-Path $dstDir $e.FullName.Replace('/', [IO.Path]::DirectorySeparatorChar)))
            if (-not $to.StartsWith($dstPub + [IO.Path]::DirectorySeparatorChar, 'OrdinalIgnoreCase')) { throw "the zip has a file outside the site's folder: $($e.FullName)" }
            if ($e.FullName.EndsWith('/')) { [void][IO.Directory]::CreateDirectory($to); continue }
            $d = [IO.Path]::GetDirectoryName($to)
            if ($seen.Add($d)) { [void][IO.Directory]::CreateDirectory($d) }
            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, $to)
        }
        $z.Dispose(); $z = $null
        Write-Log '  Files unpacked.' ; Flush-UI

        # 2) database
        & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e ('CREATE DATABASE `' + $dst + '` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;') 2>$null
        if ($LASTEXITCODE -ne 0) { throw 'could not create the database.' }
        $made.db = $true
        Import-Dump $sql $dst "$($j.prefix)"
        Remove-Item -LiteralPath $sql -Force -ErrorAction SilentlyContinue
        Write-Log '  Database loaded.' ; Flush-UI

        # 3) wp-config.php: this stack's database
        $cfg = Join-Path $dstPub 'wp-config.php'
        $txt = [IO.File]::ReadAllText($cfg)
        foreach ($kv in @('DB_NAME', $dst), @('DB_USER', 'root'), @('DB_PASSWORD', ''), @('DB_HOST', '127.0.0.1:3307')) {
            $txt = [regex]::Replace($txt, "(define\(\s*['""]$($kv[0])['""]\s*,\s*)(?:'[^']*'|""[^""]*"")", "`${1}'$($kv[1])'")
        }
        [IO.File]::WriteAllText($cfg, $txt, (New-Object Text.UTF8Encoding $false))
        if ((Get-SiteDbName $dst) -ne $dst) { throw "the site's wp-config.php doesn't name its database the usual way." }

        # 4) its own port and Nginx config
        $port = Get-NextPort
        Invoke-Helper 'create-nginx-conf.ps1' @{ SiteName = $dst; Port = "$port"; Base = $script:BASE } | Out-Null
        if (-not (Test-Path (Join-Path $script:ConfDir "$dst.conf"))) { throw 'could not write the Nginx config.' }
        $made.conf = $true

        # 5) addresses and folder paths. The other PC's network address becomes this one's.
        Write-Log "  Changing addresses from port $($j.port) to $port..." ; Flush-UI
        $here = Get-LocalIp
        $hosts = [ordered]@{ 'localhost' = 'localhost'; '127.0.0.1' = '127.0.0.1' }
        if ($here -and -not $hosts.Contains($here)) { $hosts[$here] = $here }
        $was = "$($j.ip)"
        if ($was -match '^[\d.]+\z' -and -not $hosts.Contains($was)) { $hosts[$was] = $(if ($here -and $here -ne '127.0.0.1') { $here } else { 'localhost' }) }
        $res = Update-CopiedAddresses $dst "$($j.prefix)" "$($j.base)" "$($j.name)" "$($j.port)" "$port" $hosts
        Write-Log "  Addresses updated in $($res.rows) rows." ; Flush-UI
        if (@($res.skipped).Count) { Write-Log "  Not searched (no primary key): $(@($res.skipped) -join ', ')." 'warn' }

        Set-Content -LiteralPath $script:PortsFile -Value $port
        if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null }
        $url = Invoke-Mysql "SELECT option_value FROM ``$dst``.``$($j.prefix)options`` WHERE option_name = 'home'"
        if ($url -notmatch '^https?://') { $url = "http://localhost:$port" }
        Write-Log "Site '$dst' imported -> $($url.TrimEnd('/'))" 'ok'
    } catch {
        Write-Log "Import FAILED - $($_.Exception.Message)" 'err'
        # Undo this run only: '$dst' was free before it started, so all of it is the import's.
        if ($z) { $z.Dispose(); $z = $null }
        if ($made.conf) { Remove-Item -LiteralPath (Join-Path $script:ConfDir "$dst.conf") -Force -ErrorAction SilentlyContinue; if (Test-Proc 'nginx') { Invoke-NginxReload | Out-Null } }
        if ($made.dir)  { Set-JobProgress 'Cleaning up'; try { Remove-Tree $dstDir } catch { } }
        if ($made.db)   { & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 -u root -e ('SET foreign_key_checks = 0; DROP DATABASE IF EXISTS `' + $dst + '`') 2>$null | Out-Null }
        if ($made.dir -and (Test-Path -LiteralPath $dstDir)) { Write-Log "  Could not remove $dstDir - delete it before trying '$dst' again." 'warn' }
    } finally { if ($z) { $z.Dispose() }; Set-JobProgress '' }
}
