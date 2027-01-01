# ============================================================================
#  mcp-tools.ps1  -  what an AI app can do with WPRack over MCP
#  Dot-sourced by mcp.ps1. Each tool: what the AI app is told about it, the
#  arguments it takes, and the code that answers.
#
#  "write" tools start a job that changes something. They are refused until
#  "Allow changes" is on in Settings > MCP. Delete, reset and restore are left
#  out on purpose: a wrong call there can't be undone. "risky" ones tell the AI
#  app that they can replace or remove something, so it can ask the user.
#  Everything else only reads, and runs on the web server's own thread, so it
#  must be quick.
# ============================================================================

# ---- helpers ------------------------------------------------------------------
function Assert-McpSite([string]$name) {
    if (Test-KnownSite $name) { return }
    throw "There is no site named '$name'. Sites: $((@(Get-Sites | ForEach-Object { $_.Name } | Sort-Object)) -join ', ')."
}

# With the host picked in Settings. A multisite answers only on the address in its wp-config.php.
function Get-McpSiteUrl([string]$name, $port) {
    if (-not $port) { return $null }
    $f = Join-Path $script:SitesDir "$name\public\wp-config.php"
    if (Test-Path -LiteralPath $f) {
        $cfg = Read-SharedText $f
        $m = [regex]::Match($cfg, "DOMAIN_CURRENT_SITE['`"]\s*,\s*['`"]([^'`"]+)")
        if ($m.Success -and $cfg -match $script:MultisiteRx) { return "http://$($m.Groups[1].Value)/" }
    }
    return "http://$(Get-LinkHost):$port/"
}

function Format-McpTime([long]$unix) { [DateTimeOffset]::FromUnixTimeSeconds($unix).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss') }
function Limit-McpText([string]$s, [int]$max) { if ($s.Length -gt $max) { return $s.Substring(0, $max) + '...' } return $s }

# Runs scripts\php\mcp-read.php; returns its JSON as text, or throws its reason.
function Invoke-McpPhp($request) {
    $php = Join-Path $script:BASE 'php\php.exe'
    if (-not (Test-Path -LiteralPath $php)) { throw 'PHP is not installed in this stack yet. Run setup in WPRack first.' }
    $si = New-Object System.Diagnostics.ProcessStartInfo $php, "-c `"$(Join-Path $script:BASE 'php\php.ini')`" -d display_errors=stderr -f `"$(Join-Path $script:ScriptsDir 'php\mcp-read.php')`""
    $si.UseShellExecute = $false; $si.CreateNoWindow = $true
    $si.RedirectStandardInput = $true; $si.RedirectStandardOutput = $true; $si.RedirectStandardError = $true
    $si.StandardOutputEncoding = $si.StandardErrorEncoding = New-Object System.Text.UTF8Encoding $false
    $p = [System.Diagnostics.Process]::Start($si)
    try {
        $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
        $bytes = [System.Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $request -Compress))
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Close()
        if (-not $p.WaitForExit(10000)) { $p.Kill(); throw 'It took too long and was stopped.' }
        $p.WaitForExit()
        if ($p.ExitCode -ne 0 -or -not $out.Result.StartsWith('{')) { throw "$($err.Result) $(if (-not $err.Result) { $out.Result })".Trim() }
        return $out.Result
    } finally { $p.Dispose() }
}

# Starts a job the way the dashboard's own buttons do.
function Start-McpJob([string]$action, [string]$arg, [string]$say, [switch]$NoStack) {
    if (Get-PathMismatch) { throw "This stack folder was moved. Open WPRack and click Fix paths first." }
    if (-not $NoStack -and -not (Test-Proc 'mysqld')) { throw 'The stack is not running. Start it in WPRack first.' }
    if (-not (Start-Op $action $arg)) { throw "WPRack is busy with another job ($($shared.Busy)). Check job_status and try again when it has finished." }
    $who = "$((Get-McpLast).client)"
    Write-Log "$(if ($who) { $who } else { 'An AI app' }) asked over MCP: $say."
    [ordered]@{ started = $say; next = 'Call job_status about every 10 seconds until running is false, then tell the user how it went.' }
}

$script:McpJobNames = @{
    'new-site' = 'create site'; 'clone' = 'clone site'; 'backup' = 'back up site'; 'auto-backup' = 'automatic backup'; 'stop-nobackup' = 'stop'
    'db-clean' = 'clean up database'; 'node-get' = 'download Node.js'; 'fix-paths' = 'fix paths'; 'npm' = 'run npm script'
    'start' = 'start stack'; 'restart' = 'restart stack'; 'reload' = 'reload Nginx'; 'tuning' = 'change setting'; 'mail-on' = 'turn on mail catcher'
}
# What a job is and which site it is for. A clone's argument is "from|to|...".
function Get-McpJob([string]$action, [string]$arg) {
    $part = $arg -split '\|'
    $o = [ordered]@{ job = $(if ($script:McpJobNames[$action]) { $script:McpJobNames[$action] } else { $action }) }
    if ($action -eq 'clone') { $o.from = $part[0]; $o.site = $part[1] }
    elseif ($action -eq 'tuning') { $o.setting = $arg }
    elseif ($action -eq 'npm') { $part = $arg -split '\|', 3; $o.site = $part[0]; $o.folder = $part[1]; $o.script = $(if ($part[2] -eq '@install') { 'npm install' } else { $part[2] }) }
    elseif ($action -in 'new-site', 'backup', 'delete', 'export', 'restore', 'reset', 'db-clean') { $o.site = $part[0] }
    return $o
}

# The PHP & MySQL settings, as Settings explains them.
$script:McpTuneAbout = [ordered]@{
    opcache = 'keeps compiled PHP in memory'; opcacheKeep = 'keeps that cache on disk across restarts'; opcacheMemory = 'OPcache memory in MB, shared by all sites'
    opcacheFiles = 'OPcache max files; a site with Elementor uses 3,000 to 5,000'; workers = 'PHP requests handled at once, about 30 to 60 MB each'; memoryLimit = 'PHP memory per request'
    uploadMax = 'max upload size, for PHP and Nginx together'; maxExecution = 'max execution time in seconds, 0 = no limit'; mysqlBuffer = 'MySQL cache in MB, shared by all databases'
    mysqlMode = 'sql_mode: wordpress lets dumps from XAMPP and hosts import, strict is the MySQL 8 default'
}
# A value as text the AI app can send back: on, off, 512, 1G.
function Format-McpTune($v) { if ($v -is [bool]) { if ($v) { 'on' } else { 'off' } } else { "$v" } }
# The allowed value meant by what was sent ("512 MB", "no limit", true), or $null.
function Find-McpTune([string]$key, $given) {
    $flat = { param($t) "$t".ToLower() -replace '\s', '' -replace '(?<=\d[mg])b$', '' -replace '^true$', 'on' -replace '^false$', 'off' -replace 'seconds$|(?<=\d)s$', '' }
    $want = & $flat $given
    foreach ($ok in $script:TuningSpec[$key]) {
        if ($want -eq (& $flat (Format-McpTune $ok)) -or $want -eq (& $flat (Format-TuningValue $key $ok))) { return $ok }
    }
    return $null
}

# ---- tools --------------------------------------------------------------------
$script:McpSiteArg = @{ type = 'string'; description = 'The name of the site, as list_sites gives it.' }

$script:McpTools = [ordered]@{
    list_sites = @{
        title       = 'List sites'
        about       = "Each site's name, address, status and WordPress version"
        description = 'Lists every WordPress site in this WPRack stack and how many there are. For each site: name, address, server (live, offline or disabled), db (yes, no or unknown when MySQL is stopped), multisite, and the WordPress version.'
        run         = {
            $rows = @(Get-SiteRows)
            [ordered]@{
                count = $rows.Count
                sites = @($rows | ForEach-Object {
                    [ordered]@{
                        name      = $_.name
                        url       = Get-McpSiteUrl $_.name $_.port
                        server    = $_.server
                        db        = $_.db
                        multisite = [bool]$_.multisite
                        wordpress = $_.wp
                    }
                })
            }
        }
    }

    stack_info = @{
        title       = 'Stack info'
        about       = 'What is running, versions, ports, and the PHP and MySQL settings'
        description = "The state of the whole WPRack stack: which services run, versions, ports, folders, free PHP workers and OPcache use, the PHP and MySQL settings (each with its value, default and allowed choices), which catchers are on, and the backup settings. Use it for questions about PHP limits, speed, or when sites don't answer."
        run         = {
            $i = Get-StackInfo; $v = Get-TuningView; $live = Get-TuningLive; $s = Get-AppSettings; $svc = Get-ServiceState
            $o = [ordered]@{
                wprack   = $i.release
                folder   = $i.base
                running  = [ordered]@{ mysql = [bool]$svc.mysql; php = [bool]$svc.php; nginx = [bool]$svc.nginx; mailCatcher = [bool](Test-Proc 'mailpit') }
                versions = $i.versions
                ports    = $i.ports
                files    = [ordered]@{ phpIni = Join-Path $script:BASE 'php\php.ini'; myIni = $i.mysql.config; mysqlData = $i.mysql.data; nginxSites = $script:ConfDir; logs = Join-Path $script:BASE 'logs' }
                settings = [ordered]@{}
            }
            foreach ($k in $script:TuningSpec.Keys) {
                $now = if ($v.set.Contains($k)) { $v.set[$k] } else { $v.stock[$k] }
                $o.settings[$k] = [ordered]@{ value = Format-McpTune $now; default = Format-McpTune $v.stock[$k]; choices = @($script:TuningSpec[$k] | ForEach-Object { Format-McpTune $_ }); about = $script:McpTuneAbout[$k] }
            }
            if ($live.php) { $o.phpWorkers = $live.php }
            if ($live.opcache) { $o.opcacheUse = $live.opcache }
            $o.catchers = [ordered]@{ errors = [bool](Get-ErrorCatcherOn); network = [bool](Get-NetworkCatcherOn); mail = [bool](Get-MailCatcherOn) }
            $o.backups = [ordered]@{ automatic = $s.autoBackup; keptPerSite = $s.keepBackups; whenStopping = $s.stopBackup }
            if ($s.autoBackup -ne 'off') { $o.backups.next = (Get-AutoBackupView $s).next }
            if (Get-PathMismatch) { $o.note = 'This stack folder was moved. The user has to open WPRack and click Fix paths before anything can start.' }
            $o
        }
    }

    site_info = @{
        title       = 'Site info'
        about       = 'Theme, plugins, PHP version, debug settings, database and last backup'
        description = 'Details of one site: its folder, address, WordPress and PHP versions, database name and table prefix, theme, active and inactive plugins with versions, published content per post type, debug settings, and its latest backup. For a multisite, also the sites in the network.'
        args        = [ordered]@{ site = $script:McpSiteArg }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            $i = Get-SiteInfo $a.site
            $port = (Get-Sites | Where-Object { $_.Name -eq $a.site } | Select-Object -First 1).Http
            $o = [ordered]@{
                name      = $a.site
                url       = Get-McpSiteUrl $a.site $port
                folder    = Join-Path $script:SitesDir "$($a.site)\public"
                wordpress = Get-WpVersion $a.site
                database  = Get-SiteDbName $a.site
                prefix    = $i.prefix
                debug     = $i.debug
                backups   = [ordered]@{ count = $i.backups.count; latest = $(if ($i.backups.latest) { $i.backups.latest.time } else { $null }) }
            }
            if ($i.prefix) {
                try {
                    $more = Invoke-McpPhp ([ordered]@{ mode = 'info'; port = 3307; db = $o.database; prefix = $o.prefix; pub = $o.folder; mysql = [bool](Test-Proc 'mysqld') }) | ConvertFrom-Json
                    foreach ($p in $more.PSObject.Properties) { $o[$p.Name] = $p.Value }
                } catch { $o.note = "The theme and plugins couldn't be read: $($_.Exception.Message)" }
            } else { $o.note = 'There is no wp-config.php, so this is not a WordPress site yet.' }
            $o
        }
    }

    list_errors = @{
        title       = 'PHP errors'
        about       = 'Errors caught on your sites, with file, line and page'
        description = 'PHP errors WPRack caught on the sites, newest first, grouped so the same error shows once with how often it happened. Each has the severity, message, file, line, the page it happened on and a stack trace when there is one. Start here when a site is broken. Use read_log for the raw log files.'
        args        = [ordered]@{
            site     = @{ type = 'string'; description = 'Only this site. Leave out for all sites.' }
            severity = @{ type = 'string'; enum = @('fatal', 'warning', 'notice', 'deprecated'); description = 'Only this severity. Leave out for all.' }
            limit    = @{ type = 'integer'; minimum = 1; maximum = 100; default = 20; description = 'How many errors at most.' }
        }
        run         = {
            param($a)
            if ($a.site) { Assert-McpSite $a.site }
            $groups = Get-ErrorGroups   # one array: piped straight on, it would count as one item
            $all = @($groups | Where-Object { $_ -and (-not $a.site -or $_.site -eq $a.site) -and (-not $a.severity -or $_.sev -eq $a.severity) })
            [ordered]@{
                catcherOn = [bool](Get-ErrorCatcherOn)
                total     = $all.Count
                errors    = @($all | Select-Object -First $a.limit | ForEach-Object {
                    [ordered]@{
                        site = $_.site; severity = $_.sev; message = Limit-McpText $_.msg 1500; file = $_.file; line = $_.line; times = $_.times
                        last = Format-McpTime $_.last; page = "$($_.method) $($_.url)".Trim(); trace = Limit-McpText $_.trace 2000
                    }
                })
            }
        }
    }

    read_log = @{
        title       = 'Site logs'
        about       = "The end of a site's debug.log or Nginx error log"
        description = "The last lines of one of a site's log files: php is wp-content/debug.log (only written while WP_DEBUG_LOG is on), nginx is the site's Nginx error log."
        args        = [ordered]@{
            site     = $script:McpSiteArg
            log      = @{ type = 'string'; enum = @('php', 'nginx'); default = 'php'; description = 'Which log.' }
            lines    = @{ type = 'integer'; minimum = 1; maximum = 300; default = 50; description = 'How many lines at most, from the end.' }
            contains = @{ type = 'string'; description = 'Only lines with this text in them.' }
        }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            $file = (Get-SiteLogPaths $a.site)[$a.log]
            if (-not (Test-Path -LiteralPath $file)) {
                return [ordered]@{ file = $file; exists = $false; note = $(if ($a.log -eq 'php') { 'There is no debug.log. It is written only while WP_DEBUG and WP_DEBUG_LOG are on.' } else { 'Nginx has not logged anything for this site.' }) }
            }
            $lines = Read-Tail $file 1048576
            $find = $a['contains']
            if ($find) { $lines = @($lines | Where-Object { $_.IndexOf($find, [StringComparison]::OrdinalIgnoreCase) -ge 0 }) }
            # Newest lines first into the 60,000 characters there is room for.
            $keep = New-Object System.Collections.Generic.List[string]; $room = 60000
            for ($n = $lines.Count - 1; $n -ge 0 -and $keep.Count -lt $a.lines -and $room -gt 0; $n--) { $l = Limit-McpText $lines[$n] 2000; $keep.Insert(0, $l); $room -= $l.Length }
            [ordered]@{ file = $file; exists = $true; size = (Get-Item -LiteralPath $file).Length; lines = $keep.ToArray() }
        }
    }

    list_mail = @{
        title       = 'Caught mail'
        about       = 'Mail your sites sent, kept in the mail catcher'
        description = 'Mail the sites sent, newest first. WPRack catches it, so nothing goes out to real people. Each has an id for read_mail, the site, subject, from, to, time and a short preview.'
        args        = [ordered]@{
            site  = @{ type = 'string'; description = 'Only mail from this site. Leave out for all sites.' }
            limit = @{ type = 'integer'; minimum = 1; maximum = 100; default = 20; description = 'How many messages at most.' }
        }
        run         = {
            param($a)
            if ($a.site) { Assert-McpSite $a.site }
            if (-not (Test-Proc 'mailpit')) { throw 'The mail catcher is not running.' }
            $all = @(Get-MailMessages 200 | Where-Object { $_ -and (-not $a.site -or $_.site -eq $a.site) })
            [ordered]@{
                total = $all.Count
                mail  = @($all | Select-Object -First $a.limit | ForEach-Object { [ordered]@{ id = $_.id; site = $_.site; subject = $_.subject; from = $_.from; to = $_.to; time = $_.created; preview = $_.snippet } })
            }
        }
    }

    read_mail = @{
        title       = 'Read a mail'
        about       = 'The full text of one caught message'
        description = 'The text of one caught message, by the id list_mail gives.'
        args        = [ordered]@{ id = @{ type = 'string'; description = 'The id from list_mail.' } }
        required    = @('id')
        run         = {
            param($a)
            if ($a.id -notmatch '^[A-Za-z0-9]{8,40}\z') { throw 'That is not a mail id. Use one from list_mail.' }
            if (-not (Test-Proc 'mailpit')) { throw 'The mail catcher is not running.' }
            $was = @(Get-MailMessages 200 | Where-Object { $_.id -eq $a.id })[0]
            try { $m = Invoke-Mailpit 'GET' "/message/$($a.id)" $null } catch { throw 'There is no mail with that id.' }
            # Opening it marks it as read; the user hasn't read it, so that is undone.
            if ($was -and -not $was.read) { try { Invoke-Mailpit 'PUT' '/messages' @{ IDs = @($a.id); Read = $false } | Out-Null } catch { } }
            $text = "$($m.Text)".Trim()
            if (-not $text) { $text = [System.Net.WebUtility]::HtmlDecode(("$($m.HTML)" -replace '(?is)<(style|script)\b.*?</\1>', '' -replace '<[^>]+>', ' ' -replace '\s+', ' ')).Trim() }
            [ordered]@{
                subject = "$($m.Subject)"; from = "$($m.From.Address)"; to = @($m.To | ForEach-Object { "$($_.Address)" }); time = "$($m.Date)"; site = "$(@($m.Tags)[0])"
                text = Limit-McpText $text 30000; attachments = @($m.Attachments | Where-Object { $_ } | ForEach-Object { "$($_.FileName)" })
            }
        }
    }

    network_calls = @{
        title       = 'Network calls'
        about       = 'Slow or failed calls your sites made to the internet'
        description = 'Calls the sites made to other servers, and which plugin or theme made them. By default only the slow (2 seconds or more) and failed ones, which are a common reason for a slow site. Gives one line per host and the newest calls. Query strings are left out because they can hold keys.'
        args        = [ordered]@{
            site  = @{ type = 'string'; description = 'Only this site. Leave out for all sites.' }
            all   = @{ type = 'boolean'; default = $false; description = 'true: every call, not only slow and failed ones.' }
            limit = @{ type = 'integer'; minimum = 1; maximum = 100; default = 20; description = 'How many calls at most.' }
        }
        run         = {
            param($a)
            if ($a.site) { Assert-McpSite $a.site }
            $every = Get-NetCalls
            $calls = @($every | Where-Object { $_ -and -not $_.local -and (-not $a.site -or $_.site -eq $a.site) })
            $show = @($calls | Where-Object { $a.all -or (Test-NetSlow $_) -or (Test-NetFailed $_) })
            [ordered]@{
                catcherOn = [bool](Get-NetworkCatcherOn)
                recorded  = $calls.Count
                matching  = $show.Count
                hosts     = @(Get-NetHosts $show (Get-NetRules) | Select-Object -First 30 | ForEach-Object { [ordered]@{ host = $_.host; calls = $_.calls; slow = $_.slow; failed = $_.failed; avgMs = $_.avgMs; maxMs = $_.maxMs; madeBy = $_.callers; sites = $_.sites } })
                calls     = @($show | Select-Object -First $a.limit | ForEach-Object {
                    [ordered]@{ site = $_.site; time = Format-McpTime $_.t; method = $_.method; url = Limit-McpText (($_.url -split '\?', 2)[0]) 300; madeBy = $_.caller; ms = $_.ms; status = $_.code; error = $_.error; blocked = [bool]$_.blocked; page = ($_.page -split '\?', 2)[0] }
                })
            }
        }
    }

    query_database = @{
        title       = 'Database query'
        about       = "Reads a site's database; MySQL refuses any change"
        description = "Runs one SQL statement that reads a site's database: SELECT, SHOW, DESCRIBE or EXPLAIN. It uses a MySQL user that can only read, so changes are refused. Stopped after 5 seconds. Get the table prefix from site_info first; it is not always wp_."
        args        = [ordered]@{
            site  = $script:McpSiteArg
            sql   = @{ type = 'string'; description = 'One statement, without other statements after it.' }
            limit = @{ type = 'integer'; minimum = 1; maximum = 500; default = 50; description = 'How many rows at most.' }
        }
        required    = @('site', 'sql')
        run         = {
            param($a)
            Assert-McpSite $a.site
            if (-not (Test-Proc 'mysqld')) { throw 'MySQL is not running. Start the stack in WPRack first.' }
            $db = Get-SiteDbName $a.site
            if ($db -in 'mysql', 'sys', 'information_schema', 'performance_schema') { throw "This site uses MySQL's own database, which can't be read here." }
            Invoke-McpPhp ([ordered]@{ mode = 'query'; port = 3307; db = $db; sql = $a.sql; limit = $a.limit })
        }
    }

    job_status = @{
        title       = 'Job status'
        about       = 'Whether a job started here is still running, and how it went'
        description = 'The job WPRack is running now, with its progress, or how the last one ended. Call it after any tool that says it starts a job. result is done or failed. For an npm script, output is the end of what it printed.'
        run         = {
            $say = { param($from, $to) @(Get-LogAfter $from | Where-Object { $_.id -le $to } | Select-Object -Last 15 | ForEach-Object { "$($_.msg)".Trim() }) }
            if ($shared.Busy) {
                $o = Get-McpJob $shared.Busy $script:opArg
                $pg = if ($shared.Busy -eq 'new-site') { Get-NewSiteProgress $script:opArg } else { $shared.Progress }
                $o.running = $true
                if ($pg) { $o.progress = "$($pg.text)"; if ($pg.pct -ge 0) { $o.percent = [int]$pg.pct } }
                $o.log = @(& $say $script:opFrom ([int]::MaxValue))
                if ($shared.Busy -eq 'npm') { $o.output = @(Get-NpmOutput 10) }
                return $o
            }
            $l = $script:lastOp
            if (-not $l) { return [ordered]@{ running = $false; note = 'No job has run since WPRack was started.' } }
            $o = Get-McpJob $l.action $l.arg
            $o.running = $false
            $o.result = if ($l.failed) { 'failed' } else { 'done' }
            $o.log = @(& $say $l.from $l.to)
            if ($l.action -eq 'npm') { $o.output = @(Get-NpmOutput $(if ($l.failed) { 80 } else { 30 })) }
            if (-not $l.failed -and $l.action -in 'new-site', 'clone') {
                $s = Get-Sites | Where-Object { $_.Name -eq $o.site } | Select-Object -First 1
                if ($s) { $o.url = Get-McpSiteUrl $s.Name $s.Http }
            }
            $o
        }
    }

    open_site = @{
        title       = 'Open a site'
        about       = 'Opens the site, its WP admin, its folder or VS Code on your screen'
        description = "Opens a site on the user's own screen: where = site (in the browser), admin (WP admin in the browser, already logged in), folder (its folder in Explorer) or vscode (its WordPress folder in VS Code). Use it only when the user asks to open something. It returns nothing from what was opened."
        opens       = $true
        args        = [ordered]@{
            site  = $script:McpSiteArg
            where = @{ type = 'string'; enum = @('site', 'admin', 'folder', 'vscode'); default = 'site'; description = 'What to open.' }
            user  = @{ type = 'string'; description = 'Only with admin: the username of an administrator to log in as. Leave out for the first administrator.' }
        }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            if ($a.user -and $a.where -ne 'admin') { throw "'user' goes only with where = admin." }
            $o = [ordered]@{ opened = $a.where; site = $a.site }
            if ($a.where -eq 'folder') { Open-SiteFolder $a.site; return $o }
            if ($a.where -eq 'vscode') { Open-SiteCode $a.site; return $o }

            $row = Get-SiteRows | Where-Object { $_.name -eq $a.site } | Select-Object -First 1
            if ($row.server -ne 'live') { throw "$($a.site) is $($row.server), so it can't be opened in the browser. Start the stack in WPRack, or enable the site there." }
            $url = Get-McpSiteUrl $a.site $row.port
            if ($a.where -eq 'site') { Open-Url $url; $o.url = $url; return $o }

            if (-not (Test-Proc 'mysqld')) { throw 'MySQL is not running. Start the stack in WPRack first.' }
            if (-not (Get-AppSettings).adminLogin) {
                if ($a.user) { throw 'One-click login is off in WPRack, Settings > General, so a user cannot be chosen.' }
                Open-Url "$($url)wp-admin/"
                $o.note = 'One-click login is off in WPRack, Settings > General, so the login page was opened.'
                return $o
            }
            $admins = @(Get-SiteAdmins $a.site | ForEach-Object { $_.login })
            if (-not $admins) { throw "No administrator was found in $($a.site). If WordPress isn't installed yet, open the site itself (where = site) to install it." }
            if ($a.user -and $admins -notcontains $a.user) { throw "'$($a.user)' isn't an administrator of $($a.site). Administrators: $($admins -join ', ')." }
            # The address holds a one-time login code, so it goes to the browser only, never to the AI app.
            Open-Url (New-AdminLoginUrl $a.site $a.user)
            $o.loggedInAs = if ($a.user) { $a.user } else { $admins[0] }
            $o
        }
    }

    check_cleanup = @{
        title       = 'Check database cleanup'
        about       = 'Counts what a database cleanup would remove'
        description = "Counts the leftovers in a site's database that clean_database can remove: revisions (by how many of the latest are kept per post), auto-drafts, trash, spam comments, orphaned meta rows and expired transients, and how many MB optimizing could free. Changes nothing. Call it before clean_database. On a big database the first answer can be pending; call it again after a few seconds."
        args        = [ordered]@{ site = $script:McpSiteArg }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            if (-not (Test-Proc 'mysqld')) { throw 'MySQL is not running. Start the stack in WPRack first.' }
            # Counted in the background; most databases are done within this wait.
            for ($n = 0; $n -lt 15; $n++) { $i = Get-DbCleanInfo $a.site; if (-not $i.pending) { break }; Start-Sleep -Milliseconds 200 }
            if ($i.pending) { return [ordered]@{ pending = $true; next = 'Still counting. Call check_cleanup again in a few seconds.' } }
            if ($i.error -match '^no \S+ table') { throw "WordPress isn't installed in this site's database yet, so there is nothing to clean up." }
            if ($i.error) { throw $i.error }
            $c = $i.counts
            [ordered]@{
                revisionsRemovedWhenKeeping = $c.revisions
                autodrafts = $c.autodrafts; trash = $c.trash; spam = $c.spam; orphans = $c.orphans; transients = $c.transients
                optimizeFreesMB = [Math]::Round([double]$c.reclaim / 1MB, 1)
            }
        }
    }

    clean_database = @{
        title       = 'Clean up a database'
        about       = 'Removes revisions, trash, spam and other leftovers, after a backup'
        description = "Removes WordPress leftovers from a site's database and can optimize its tables, the same as Clean up database in WPRack. Backs the database up first and changes nothing if that fails. Call check_cleanup first, show the user the counts, and clean only what they agree to: trash can hold posts they still want. Starts a job; follow it with job_status."
        write       = $true
        risky       = $true
        args        = [ordered]@{
            site           = $script:McpSiteArg
            items          = @{ type = 'array'; items = @{ type = 'string'; enum = $script:DbCleanItems }; minItems = 1; description = 'What to remove. orphans is post, comment and term meta whose owner is gone; transients is only expired ones.' }
            keep_revisions = @{ type = 'integer'; minimum = 0; maximum = 10; enum = @(0, 1, 3, 5, 10); default = 3; description = 'With revisions: how many of the latest to keep per post.' }
            optimize       = @{ type = 'boolean'; default = $true; description = 'true: rebuild tables at their real size afterwards.' }
        }
        required    = @('site', 'items')
        run         = {
            param($a)
            Assert-McpSite $a.site
            $r = Start-McpJob 'db-clean' "$($a.site)|$($a.items -join ',')|$($a.keep_revisions)|$(if ($a.optimize) { '1' } else { '0' })" "clean up the database of $($a.site) ($($a.items -join ', '))"
            $script:DbCount.Remove($a.site)   # counts change after this
            $r
        }
    }

    list_npm_scripts = @{
        title       = 'npm scripts'
        about       = "The npm scripts of a site's plugins and themes"
        description = "The plugins and themes of a site that have a package.json, each with its folder, title, version, whether node_modules is installed, and its npm scripts with the command behind each. Call it before run_npm_script. If the user didn't say which site, plugin or theme, or script, or more than one fits (such as a free and a Pro version), ask them instead of guessing."
        args        = [ordered]@{ site = $script:McpSiteArg }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            $node = Get-NodeInfo
            [ordered]@{
                node     = $(if ($node.source) { "Node.js $($node.node), npm $($node.npm)" } else { 'missing: the user can download it on the npm tab of the site in WPRack' })
                packages = @(Get-NpmPackages $a.site | ForEach-Object {
                    $pkg = $_
                    $o = [ordered]@{ folder = $pkg.folder; title = $pkg.title; version = $pkg.version; nodeModulesInstalled = $pkg.nodeModules }
                    if ($pkg.lock -in 'yarn', 'pnpm') { $o.note = "It has a $($pkg.lock) lock file, so it is meant to be installed with $($pkg.lock), not npm." }
                    if ($pkg.error) { $o.error = $pkg.error }
                    $o.scripts = @($pkg.scripts | ForEach-Object {
                        $s = [ordered]@{ name = $_.name; command = Limit-McpText $_.cmd 300 }
                        if (Test-NpmWatch $pkg $_.name) { $s.keepsRunning = $true }
                        $s
                    })
                    $o
                })
            }
        }
    }

    run_npm_script = @{
        title       = 'Run an npm script'
        about       = "Runs one of a plugin's or theme's own scripts, or npm install"
        description = "Runs one npm script of a plugin or theme, or npm install, in its folder. Only scripts that list_npm_scripts shows. Scripts change files: a build replaces the built assets, and a bundle usually replaces the zip. Starts a job; follow it with job_status, which also gives the output. A script marked keepsRunning (a watcher or dev server) opens in a window on the user's screen instead, and its output can't be read here."
        write       = $true
        risky       = $true
        online      = $true
        args        = [ordered]@{
            site   = $script:McpSiteArg
            folder = @{ type = 'string'; description = 'The folder from list_npm_scripts, such as plugins/my-plugin.' }
            script = @{ type = 'string'; description = 'The name of the script, such as build, or "npm install" to install its packages.' }
        }
        required    = @('site', 'folder', 'script')
        run         = {
            param($a)
            Assert-McpSite $a.site
            if (-not (Get-NodeInfo).source) { throw "Node.js is missing. Ask the user to open the site's npm tab in WPRack and click Download Node.js." }
            $all = @(Get-NpmPackages $a.site)
            $pkg = $all | Where-Object { $_.folder -eq $a.folder } | Select-Object -First 1
            if (-not $pkg) { throw "There is no '$($a.folder)' with a package.json in $($a.site). Folders: $(($all | ForEach-Object { $_.folder }) -join ', ')." }
            $install = $a.script -eq 'npm install'
            if (-not $install -and @($pkg.scripts | ForEach-Object { $_.name }) -cnotcontains $a.script) { throw "$($pkg.folder) has no script named '$($a.script)'. Scripts: $(($pkg.scripts | ForEach-Object { $_.name }) -join ', ')." }
            $say = "run $(if ($install) { 'npm install' } else { "npm run $($a.script)" }) in $($a.site)/$($pkg.folder)"
            if (-not $install -and (Test-NpmWatch $pkg $a.script)) {
                if (Get-PathMismatch) { throw 'This stack folder was moved. Open WPRack and click Fix paths first.' }
                Open-NpmTerminal $a.site $pkg.folder $a.script
                $who = "$((Get-McpLast).client)"
                Write-Log "$(if ($who) { $who } else { 'An AI app' }) asked over MCP: $say (in a window)."
                return [ordered]@{ opened = $say; next = 'It keeps running in a cmd window on the user''s screen until they close it. Its output and result are not available here, and job_status does not follow it.' }
            }
            Start-McpJob 'npm' "$($a.site)|$($pkg.folder)|$(if ($install) { '@install' } else { $a.script })" $say -NoStack
        }
    }

    change_setting = @{
        title       = 'Change a PHP or MySQL setting'
        about       = 'The PHP & MySQL page of Settings: memory, uploads, OPcache and so on'
        description = "Changes one PHP or MySQL setting for the whole stack, so for every site. See stack_info for the present values, defaults and choices. PHP settings restart PHP for about a second; MySQL settings and the Nginx part of uploadMax need no restart. With the stack stopped it is used at the next start. Starts a job; follow it with job_status."
        write       = $true
        loose       = @('value')
        args        = [ordered]@{
            setting = @{ type = 'string'; enum = @($script:TuningSpec.Keys); description = (@($script:McpTuneAbout.Keys | ForEach-Object { "$($_): $($script:McpTuneAbout[$_]) ($(@($script:TuningSpec[$_] | ForEach-Object { Format-McpTune $_ }) -join ', '))" }) -join '; ') + '.' }
            value   = @{ type = 'string'; description = 'One of the choices of that setting, or "default" for the value of the stack itself. For memoryLimit, -1 is no limit.' }
        }
        required    = @('setting', 'value')
        run         = {
            param($a)
            $k = $a.setting; $view = Get-TuningView; $stock = $view.stock[$k]
            $now = if ($view.set.Contains($k)) { $view.set[$k] } else { $stock }
            $new = if ("$($a.value)" -eq 'default') { $stock } else { Find-McpTune $k $a.value }
            if ($null -eq $new) { throw "'$($a.value)' is not a choice for $k. Choices: $(@($script:TuningSpec[$k] | ForEach-Object { Format-McpTune $_ }) -join ', '), default." }
            if ("$new" -eq "$now") { return [ordered]@{ changed = $false; note = "$k is already $(Format-McpTune $now)." } }
            # Asked before saving, so a refused job leaves the saved value alone.
            if (Get-PathMismatch) { throw 'This stack folder was moved. Open WPRack and click Fix paths first.' }
            if ($shared.Busy) { throw "WPRack is busy with another job ($($shared.Busy)). Check job_status and try again when it has finished." }
            Set-TuningValue $script:BASE $k $(if ("$new" -eq "$stock") { $null } else { $new })
            $r = Start-McpJob 'tuning' $k "change $k from $(Format-McpTune $now) to $(Format-McpTune $new)" -NoStack
            $r.was = Format-McpTune $now
            $r
        }
    }

    stack_control = @{
        title       = 'Start or stop the stack'
        about       = 'Starts, stops or restarts everything, or reloads Nginx'
        description = "Controls MySQL, PHP and Nginx together: start, stop, restart, or reload (Nginx reads its config again, no downtime). While the stack is stopped or restarting no site works, so stop or restart only when the user asks for it or agrees. WPRack itself and these tools keep working. Starts a job; follow it with job_status."
        write       = $true
        risky       = $true
        args        = [ordered]@{ action = @{ type = 'string'; enum = @('start', 'stop', 'restart', 'reload'); description = 'What to do.' } }
        required    = @('action')
        run         = {
            param($a)
            $svc = Get-ServiceState; $up = @($svc.Values | Where-Object { $_ }).Count
            if ($a.action -eq 'start' -and $up -eq 3) { return [ordered]@{ changed = $false; note = 'The stack is already running.' } }
            if ($a.action -eq 'stop' -and -not $up) { return [ordered]@{ changed = $false; note = 'The stack is already stopped.' } }
            if ($a.action -eq 'reload' -and -not $svc.nginx) { throw 'Nginx is not running. Use action = start.' }
            if (-not (Test-IsSetup)) { throw 'This stack is not set up yet. The user has to open WPRack and run setup first.' }
            # Stopping backs the databases up first, unless that is off in Settings.
            $op = if ($a.action -eq 'stop' -and (Get-AppSettings).stopBackup -eq 'none') { 'stop-nobackup' } else { $a.action }
            Start-McpJob $op '' "$($a.action) $(if ($a.action -eq 'reload') { 'Nginx' } else { 'the stack' })" -NoStack
        }
    }

    set_debug = @{
        title       = 'Site debugging'
        about       = "Turns a site's WordPress debug settings on or off"
        description = "Sets WP_DEBUG, WP_DEBUG_LOG and WP_DEBUG_DISPLAY in one site's wp-config.php, at once. Only those given change. The log (read_log) is written only while both debug and log are on; display shows errors on the pages. A good way to find a fault: debug on, log on, display off, open the page, then read_log. site_info shows the present values."
        write       = $true
        args        = [ordered]@{
            site    = $script:McpSiteArg
            debug   = @{ type = 'boolean'; description = 'WP_DEBUG.' }
            log     = @{ type = 'boolean'; description = 'WP_DEBUG_LOG: write errors to wp-content/debug.log.' }
            display = @{ type = 'boolean'; description = 'WP_DEBUG_DISPLAY: show errors on the pages.' }
        }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            $keys = [ordered]@{ debug = 'WP_DEBUG'; log = 'WP_DEBUG_LOG'; display = 'WP_DEBUG_DISPLAY' }
            $given = @($keys.Keys | Where-Object { $null -ne $a[$_] })
            if (-not $given) { throw 'Give at least one of debug, log or display.' }
            if ($shared.Busy -and ($script:opArg -split '\|') -contains $a.site) { throw "WPRack is working on $($a.site) ($($shared.Busy)). Try again when it has finished." }
            foreach ($k in $given) { Set-WpDebug $a.site $keys[$k] $a[$k] }
            $d = (Get-SiteInfo $a.site).debug
            $o = [ordered]@{ site = $a.site; debug = $d.WP_DEBUG; log = $d.WP_DEBUG_LOG; display = $d.WP_DEBUG_DISPLAY }
            if (-not $d.WP_DEBUG -and ($a.log -or $a.display)) { $o.note = 'log and display do nothing while debug is off.' }
            $o
        }
    }

    set_catcher = @{
        title       = 'Catchers'
        about       = 'Turns the error, network or mail catcher on, and the first two off'
        description = "Turns a WPRack catcher on or off for all sites: errors (list_errors), network (network_calls) or mail (list_mail). The mail catcher can't be turned off here, because sites could then send mail to real people. Turning mail on starts a job; follow it with job_status."
        write       = $true
        args        = [ordered]@{
            catcher = @{ type = 'string'; enum = @('errors', 'network', 'mail'); description = 'Which catcher.' }
            on      = @{ type = 'boolean'; description = 'true: on, false: off.' }
        }
        required    = @('catcher', 'on')
        run         = {
            param($a)
            $was = [bool]$(switch ($a.catcher) { 'errors' { Get-ErrorCatcherOn } 'network' { Get-NetworkCatcherOn } 'mail' { Get-MailCatcherOn } })
            if ($a.catcher -eq 'mail' -and -not $a.on) { throw "The mail catcher can't be turned off over MCP: sites could then send mail to real people. The user can do it on the Mail page in WPRack." }
            if ($was -eq $a.on) { return [ordered]@{ changed = $false; note = "The $($a.catcher) catcher is already $(if ($was) { 'on' } else { 'off' })." } }
            if ($a.catcher -eq 'mail') { return Start-McpJob 'mail-on' '' 'turn the mail catcher on' -NoStack }
            Set-Catcher $a.catcher $a.on
            [ordered]@{ changed = $true; catcher = $a.catcher; on = $a.on }
        }
    }

    backup_site = @{
        title       = 'Back up a site'
        about       = "Saves the site's database in its sql folder"
        description = "Backs up a site's database to its sql folder. Only the database, not the files. WPRack keeps the newest few backups and removes older ones, as set in its Settings. Starts a job; follow it with job_status."
        write       = $true
        args        = [ordered]@{ site = $script:McpSiteArg }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            Start-McpJob 'backup' $a.site "back up $($a.site)"
        }
    }

    clone_site = @{
        title       = 'Clone a site'
        about       = 'Copies a site, files and database, under a new name'
        description = 'Makes a full copy of a site, files and database, with its own address. The original is not changed. Good for trying something out safely. Starts a job; follow it with job_status.'
        write       = $true
        args        = [ordered]@{
            site         = $script:McpSiteArg
            new_name     = @{ type = 'string'; description = 'Name of the copy: letters, numbers, - and _. Leave out to let WPRack choose a free one.' }
            node_modules = @{ type = 'boolean'; default = $false; description = 'true: copy node_modules folders too, which can be very big.' }
        }
        required    = @('site')
        run         = {
            param($a)
            Assert-McpSite $a.site
            $new = if ($a.new_name) { $a.new_name } else { Get-FreeCloneName $a.site }
            if ($new -notmatch '^[a-zA-Z0-9_-]{1,64}\z') { throw 'Use only letters, numbers, - and _ in the name, up to 64.' }
            if (-not (Test-CloneNameFree $new @(Get-DbList))) { throw "'$new' is already taken by a folder, site or database. Choose another name." }
            Start-McpJob 'clone' "$($a.site)|$new|$(if ($a.node_modules) { '1' } else { '0' })|0" "clone $($a.site) as $new"
        }
    }

    create_site = @{
        title       = 'Create a site'
        about       = 'A new WordPress site or multisite'
        description = "Makes a new WordPress site with its own database and address. A single site opens on WordPress's install page, where the user picks a title and login. A multisite (a network with subfolder sites) is installed at once with the login admin / admin. Starts a job; follow it with job_status."
        write       = $true
        args        = [ordered]@{
            name      = @{ type = 'string'; description = 'Name of the site: letters, numbers, - and _.' }
            multisite = @{ type = 'boolean'; default = $false; description = 'true: a multisite network instead of a single site.' }
        }
        required    = @('name')
        run         = {
            param($a)
            if ($a.name -notmatch '^[a-zA-Z0-9_-]{1,64}\z') { throw 'Use only letters, numbers, - and _ in the name, up to 64.' }
            if (-not (Test-CloneNameFree $a.name @(Get-DbList))) { throw "'$($a.name)' is already taken by a folder, site or database. Choose another name." }
            if ($a.multisite) { Start-McpJob 'new-site' (Get-NetworkArg $a.name (Get-LinkHost) 'admin' 'admin') "create the multisite $($a.name)" }
            else { Start-McpJob 'new-site' $a.name "create the site $($a.name)" }
        }
    }
}

function Get-McpToolList {
    foreach ($name in $script:McpTools.Keys) {
        $t = $script:McpTools[$name]
        $schema = [ordered]@{ type = 'object'; properties = $(if ($t.args) { $t.args } else { @{} }); additionalProperties = $false }
        if ($t.required) { $schema.required = @($t.required) }
        [ordered]@{
            name        = $name
            title       = $t.title
            description = $t.description
            inputSchema = $schema
            annotations = [ordered]@{ readOnlyHint = -not $t.write; destructiveHint = [bool]$t.risky; openWorldHint = [bool]$t.online }
        }
    }
}

# The arguments sent, checked against the tool's own list, with defaults filled in.
function Read-McpArgs($tool, $given) {
    $out = @{}
    $known = if ($tool.args) { @($tool.args.Keys) } else { @() }
    if ($given) {
        foreach ($p in $given.PSObject.Properties) {
            if ($known -cnotcontains $p.Name) { throw "Unknown argument '$($p.Name)'.$(if ($known) { " This tool takes: $($known -join ', ')." } else { ' This tool takes none.' })" }
        }
    }
    foreach ($k in $known) {
        $s = $tool.args[$k]; $v = if ($given) { , $given.$k } else { $null }   # the comma keeps a list of one a list
        if ($null -eq $v -or ($v -is [string] -and -not $v.Trim())) {
            if ($tool.required -contains $k) { throw "'$k' is needed." }
            $out[$k] = $s.default
            continue
        }
        if ($tool.loose -contains $k -and $v -isnot [array] -and $v -isnot [pscustomobject]) { $v = "$v" }   # a number or true is fine too
        switch ($s.type) {
            'string'  { if ($v -isnot [string]) { throw "'$k' must be text." } }
            'array'   {
                if ($v -isnot [array] -or -not $v.Count) { throw "'$k' must be a list with at least one of: $($s.items.enum -join ', ')." }
                foreach ($x in $v) { if ($s.items.enum -cnotcontains $x) { throw "'$k' can only have: $($s.items.enum -join ', ')." } }
                $v = @($v | Select-Object -Unique)
            }
            'boolean' { if ($v -isnot [bool]) { throw "'$k' must be true or false." } }
            'integer' {
                if ($v -isnot [int] -and $v -isnot [long] -or $v -lt $s.minimum -or $v -gt $s.maximum) { throw "'$k' must be a whole number from $($s.minimum) to $($s.maximum)." }
                $v = [int]$v
            }
        }
        if ($s.enum -and $s.enum -cnotcontains $v) { throw "'$k' must be one of: $($s.enum -join ', ')." }
        $out[$k] = $v
    }
    return $out
}

# Runs a tool and returns its answer as text; throws when it can't.
function Invoke-McpTool([string]$name, $given) {
    $tool = $script:McpTools[$name]
    if ($tool.write -and -not (Get-AppSettings).mcpWrite) { throw 'Changes are turned off. Ask the user to turn on "Allow changes" in WPRack, Settings > MCP.' }
    $r = & $tool.run (Read-McpArgs $tool $given)
    if ($r -is [string]) { return $r }
    return ConvertTo-Json -InputObject $r -Depth 10 -Compress
}
