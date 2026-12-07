# ============================================================================
#  cp-autobackup.ps1  -  automatic database backups (Settings > Stack)
#  Dot-sourced by the dashboard's bridge.ps1. The server asks Get-AutoBackupNext
#  when the next one is due; the worker runs Invoke-AutoBackup.
#  config\auto-backup.json holds when the last one ran and how it went, and when
#  the schedule was last changed (a new schedule counts from there, so turning
#  it on never starts a backup for a time that has already passed).
# ============================================================================

function Get-AutoBackupFile { Join-Path $script:BASE 'config\auto-backup.json' }

# @{ last; since = [DateTime] or $null; done = count; failed = site names }
function Get-AutoBackupState {
    $s = @{ last = $null; since = $null; done = 0; failed = @() }
    try {
        $j = Get-Content -Raw -LiteralPath (Get-AutoBackupFile) -ErrorAction Stop | ConvertFrom-Json
        foreach ($k in 'last', 'since') {
            # Newer PowerShell reads the date in JSON as a DateTime already.
            if ($j.$k -is [DateTime]) { $s[$k] = $j.$k.ToLocalTime() }
            elseif ($j.$k) { $s[$k] = [DateTime]::Parse("$($j.$k)", [Globalization.CultureInfo]::InvariantCulture, 'RoundtripKind').ToLocalTime() }
        }
        $s.done = [int]$j.done
        $s.failed = @($j.failed | Where-Object { $_ } | ForEach-Object { "$_" })
    } catch { }
    return $s
}

# Changes only the values given.
function Set-AutoBackupState([hashtable]$change) {
    $s = Get-AutoBackupState
    foreach ($k in $change.Keys) { $s[$k] = $change[$k] }
    $o = [ordered]@{
        last   = $(if ($s.last) { $s.last.ToString('o') } else { $null })
        since  = $(if ($s.since) { $s.since.ToString('o') } else { $null })
        done   = $s.done
        failed = @($s.failed)
    }
    [IO.File]::WriteAllText((Get-AutoBackupFile), (ConvertTo-Json -InputObject $o), (New-Object Text.UTF8Encoding $false))
}

# When the next automatic backup is due: $null when off, a time in the past when
# one was missed. However many were missed, that is one backup.
function Get-AutoBackupNext($cfg, $state, [DateTime]$now) {
    if ($cfg.autoBackup -notin 'hours', 'daily', 'weekly') { return $null }
    $from = $now
    foreach ($t in $state.last, $state.since) { if ($t -and ($from -eq $now -or $t -gt $from)) { $from = $t } }
    if ($from -gt $now) { $from = $now }   # the PC's clock was set back
    if ($cfg.autoBackup -eq 'hours') { return $from.AddHours([int]$cfg.autoHours) }
    $at = [TimeSpan]::Parse("$($cfg.autoTime)")
    $days = @("$($cfg.autoDays)" -split ',' | Where-Object { $_ -match '^[0-6]$' } | ForEach-Object { [int]$_ })
    for ($i = 0; $i -le 7; $i++) {
        $d = $from.Date.AddDays($i).Add($at)
        if ($d -le $from) { continue }
        if ($cfg.autoBackup -eq 'daily' -or $days -contains [int]$d.DayOfWeek) { return $d }
    }
    return $null
}

# The sites it backs up: WordPress sites, less the ones unticked in Settings.
function Get-AutoBackupSites([string]$skip) {
    $no = @("$skip" -split ',' | Where-Object { $_ })
    @(Get-Sites | ForEach-Object { $_.Name } | Where-Object { $no -notcontains $_ -and (Test-Path -LiteralPath (Join-Path $script:SitesDir "$_\public\wp-config.php")) })
}

# The job. $skip: site names to leave out, comma separated.
function Invoke-AutoBackup([string]$skip) {
    $dbs = Get-DbList
    if ($null -eq $dbs) { Write-Log 'Automatic backup FAILED - MySQL is not running.' 'err'; Set-AutoBackupState @{ done = 0; failed = @('MySQL') }; return }
    # A site whose database isn't there yet has nothing to back up.
    $sites = @(Get-AutoBackupSites $skip | Where-Object { $dbs -contains $_ })
    Write-Log "Automatic backup of $($sites.Count) site$(if ($sites.Count -ne 1) { 's' })..."
    $done = 0; $failed = @()
    foreach ($name in $sites) {
        Set-JobProgress "Automatic backup: $name" ([int](100 * ($done + $failed.Count) / $sites.Count))
        $start = (Get-Date).AddSeconds(-2)
        Invoke-Backup $name
        $new = Get-ChildItem -LiteralPath (Join-Path $script:SitesDir "$name\sql") -Filter 'backup-*.sql' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $start } | Select-Object -First 1
        if ($new) { $done++ } else { $failed += $name }
    }
    Set-JobProgress ''
    Set-AutoBackupState @{ done = $done; failed = $failed }
    if ($failed.Count) { Write-Log "Automatic backup: $done done, FAILED for $($failed -join ', ')." 'err' }
    else { Write-Log "Automatic backup done ($done site$(if ($done -ne 1) { 's' }))." 'ok' }
}
