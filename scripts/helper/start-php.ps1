param([string]$PhpCgi = "")

$ErrorActionPreference = "Stop"

. (Join-Path (Split-Path -Parent $PSScriptRoot) 'platform.ps1')
$PhpCgi = if ([string]::IsNullOrWhiteSpace($PhpCgi)) { Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) (Exe "php\php-cgi.exe") } else { $PhpCgi }

if (!(Test-Path $PhpCgi)) { throw "PHP not found: $PhpCgi" }

$phpDir = Split-Path -Parent $PhpCgi
$iniPath = Join-Path $phpDir "php.ini"
if (!(Test-Path $iniPath)) { throw "php.ini not found: $iniPath" }

# The Stack page's PHP & MySQL settings (config\php-tuning.json). None changed:
# 4 workers and php.ini alone. Changed PHP values go into an extra ini file
# that PHP reads after php.ini (PHP_INI_SCAN_DIR).
$base = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
. (Join-Path $PSScriptRoot 'tuning.ps1')
$tuning  = Get-Tuning $base
$workers = if ($tuning.Contains('workers')) { $tuning.workers } else { $script:TuningDefaultWorkers }
$scanDir = Write-TuningIni $base

# Linux: PHP-FPM in its Docker container (platform.ps1), the same port, workers
# and ini files. The image's own extension files (conf.d) stay in the scan path.
if ($script:OnLinux) {
    $b = $base.TrimEnd('/')
    $fpmConf = Join-Path $phpDir 'php-fpm.conf'
    $conf = @(
        '; Written by WPRack (scripts/helper/start-php.ps1) at every PHP start.'
        '[global]'
        'error_log = /proc/self/fd/2'
        'daemonize = no'
        ''
        '[www]'
        'listen = 127.0.0.1:9000'
        'pm = static'
        "pm.max_children = $workers"
        'pm.max_requests = 0'
        'clear_env = no'
        'catch_workers_output = yes'
        'decorate_workers_output = no'
    ) -join "`n"
    [IO.File]::WriteAllText($fpmConf, "$conf`n", (New-Object Text.UTF8Encoding $false))
    $scan = '/usr/local/etc/php/conf.d'
    if ($scanDir) { $scan += ":$($scanDir.Replace('\', '/'))" }
    $script:BASE = $b
    if (-not (Get-Command Write-Log -ErrorAction SilentlyContinue)) { function Write-Log([string]$m, [string]$l) { Write-Host $m } }
    if (-not (Start-DockerService 'php-cgi' @('-c', $iniPath, '-y', $fpmConf, '-F') @{ PHP_INI_SCAN_DIR = $scan })) { throw 'Docker could not start PHP.' }
    $extra = if ($scanDir) { ', plus your Stack page settings' } else { '' }
    Write-Host "[+] PHP-FPM started on 127.0.0.1:9000 (workers=$workers, max_requests=unlimited$extra)."
    return
}

$env:PHP_FCGI_MAX_REQUESTS = "0"
$env:PHP_FCGI_CHILDREN = "$workers"
# Set only for php-cgi: this script runs inside the dashboard's own process too.
$hadScan = Test-Path Env:PHP_INI_SCAN_DIR
$oldScan = $env:PHP_INI_SCAN_DIR
if ($scanDir) { $env:PHP_INI_SCAN_DIR = $scanDir } elseif ($hadScan) { Remove-Item Env:PHP_INI_SCAN_DIR }
try {
    Start-Process -FilePath $PhpCgi -ArgumentList "-c `"$iniPath`" -b 127.0.0.1:9000" -WorkingDirectory $phpDir -WindowStyle Hidden
} finally {
    if ($hadScan) { $env:PHP_INI_SCAN_DIR = $oldScan } else { Remove-Item Env:PHP_INI_SCAN_DIR -ErrorAction SilentlyContinue }
}
$extra = if ($scanDir) { ', plus your Stack page settings' } else { '' }
Write-Host "[+] PHP FastCGI started on 127.0.0.1:9000 (workers=$workers, max_requests=unlimited$extra)."
