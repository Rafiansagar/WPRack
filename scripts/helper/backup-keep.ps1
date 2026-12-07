# How many database backups each site keeps: "keepBackups" in
# config\app-settings.json (Settings > Stack), 2 to 100, 5 when not set.
# Dot-sourced by cp-sites.ps1 and backup-databases.ps1.
function Get-BackupKeep([string]$base) {
    $f = Join-Path $base 'config\app-settings.json'
    if (-not (Test-Path -LiteralPath $f)) { return 5 }
    # Settings that can't be read must not cost anyone backups: keep the most.
    try { $n = (Get-Content -Raw -LiteralPath $f -ErrorAction Stop | ConvertFrom-Json).keepBackups } catch { return 100 }
    if ($n -isnot [int] -and $n -isnot [long]) { return 5 }
    return [int][math]::Min(100, [math]::Max(2, $n))
}
