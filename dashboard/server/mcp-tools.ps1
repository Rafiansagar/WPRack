# ============================================================================
#  mcp-tools.ps1  -  what an AI app can do with WPRack over MCP
#  Dot-sourced by mcp.ps1. Each tool: what the AI app is told about it, the
#  arguments it takes, and the code that answers.
#
#  "write" tools start a job that changes something. They are refused until
#  "Allow changes" is on in Settings > MCP. Delete, reset and restore are left
#  out on purpose: a wrong call there can't be undone.
#  Everything else only reads, and runs on the web server's own thread, so it
#  must be quick.
# ============================================================================

# ---- helpers ------------------------------------------------------------------
function Assert-McpSite([string]$name) {
    if (Test-KnownSite $name) { return }
    throw "There is no site named '$name'. Sites: $((@(Get-Sites | ForEach-Object { $_.Name } | Sort-Object)) -join ', ')."
}

# A multisite answers only on the address in its wp-config.php; other sites on any.
function Get-McpSiteUrl([string]$name, $port) {
    if (-not $port) { return $null }
    $f = Join-Path $script:SitesDir "$name\public\wp-config.php"
    if (Test-Path -LiteralPath $f) {
        $cfg = Read-SharedText $f
        $m = [regex]::Match($cfg, "DOMAIN_CURRENT_SITE['`"]\s*,\s*['`"]([^'`"]+)")
        if ($m.Success -and $cfg -match $script:MultisiteRx) { return "http://$($m.Groups[1].Value)/" }
    }
    return "http://localhost:$port/"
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
function Start-McpJob([string]$action, [string]$arg, [string]$say) {
    if (Get-PathMismatch) { throw "This stack folder was moved. Open WPRack and click Fix paths first." }
    if (-not (Test-Proc 'mysqld')) { throw 'The stack is not running. Start it in WPRack first.' }
    if (-not (Start-Op $action $arg)) { throw "WPRack is busy with another job ($($shared.Busy)). Check job_status and try again when it has finished." }
    $who = "$((Get-McpLast).client)"
    Write-Log "$(if ($who) { $who } else { 'An AI app' }) asked over MCP: $say."
    [ordered]@{ started = $say; next = 'Call job_status about every 10 seconds until running is false, then tell the user how it went.' }
}

$script:McpJobNames = @{
    'new-site' = 'create site'; 'clone' = 'clone site'; 'backup' = 'back up site'; 'auto-backup' = 'automatic backup'; 'stop-nobackup' = 'stop'
    'db-clean' = 'clean up database'; 'node-get' = 'download Node.js'; 'fix-paths' = 'fix paths'
}
# What a job is and which site it is for. A clone's argument is "from|to|...".
function Get-McpJob([string]$action, [string]$arg) {
    $part = $arg -split '\|'
    $o = [ordered]@{ job = $(if ($script:McpJobNames[$action]) { $script:McpJobNames[$action] } else { $action }) }
    if ($action -eq 'clone') { $o.from = $part[0]; $o.site = $part[1] }
    elseif ($action -in 'new-site', 'backup', 'delete', 'export', 'restore', 'reset', 'db-clean') { $o.site = $part[0] }
    return $o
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
        about       = 'Whether a create, clone or backup is still running, and how it went'
        description = 'The job WPRack is running now, with its progress, or how the last one ended. Call it after create_site, clone_site or backup_site. result is done or failed.'
        run         = {
            $say = { param($from, $to) @(Get-LogAfter $from | Where-Object { $_.id -le $to } | Select-Object -Last 15 | ForEach-Object { "$($_.msg)".Trim() }) }
            if ($shared.Busy) {
                $o = Get-McpJob $shared.Busy $script:opArg
                $pg = if ($shared.Busy -eq 'new-site') { Get-NewSiteProgress $script:opArg } else { $shared.Progress }
                $o.running = $true
                if ($pg) { $o.progress = "$($pg.text)"; if ($pg.pct -ge 0) { $o.percent = [int]$pg.pct } }
                $o.log = & $say $script:opFrom ([int]::MaxValue)
                return $o
            }
            $l = $script:lastOp
            if (-not $l) { return [ordered]@{ running = $false; note = 'No job has run since WPRack was started.' } }
            $o = Get-McpJob $l.action $l.arg
            $o.running = $false
            $o.result = if ($l.failed) { 'failed' } else { 'done' }
            $o.log = & $say $l.from $l.to
            if (-not $l.failed -and $l.action -in 'new-site', 'clone') {
                $s = Get-Sites | Where-Object { $_.Name -eq $o.site } | Select-Object -First 1
                if ($s) { $o.url = Get-McpSiteUrl $s.Name $s.Http }
            }
            $o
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
            if ($a.multisite) { Start-McpJob 'new-site' (Get-NetworkArg $a.name 'localhost' 'admin' 'admin') "create the multisite $($a.name)" }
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
            annotations = [ordered]@{ readOnlyHint = -not $t.write; destructiveHint = $false; openWorldHint = $false }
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
        $s = $tool.args[$k]; $v = if ($given) { $given.$k } else { $null }
        if ($null -eq $v -or ($v -is [string] -and -not $v.Trim())) {
            if ($tool.required -contains $k) { throw "'$k' is needed." }
            $out[$k] = $s.default
            continue
        }
        switch ($s.type) {
            'string'  { if ($v -isnot [string]) { throw "'$k' must be text." } }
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
