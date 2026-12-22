param([string]$SiteName, [string]$Port, [string]$Base = "")

$ErrorActionPreference = "Stop"

if ([string]::IsNullOrWhiteSpace($SiteName)) { throw "SiteName parameter is required." }
if ([string]::IsNullOrWhiteSpace($Port))     { throw "Port parameter is required." }

$Base = if ([string]::IsNullOrWhiteSpace($Base)) { Split-Path -Parent $PSScriptRoot } else { $Base }
$Base = $Base.Replace('\', '/')
$localIp = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway -ne $null -and $_.NetAdapter.Status -eq 'Up' } | Select-Object -First 1).IPv4Address.IPAddress
if (-not $localIp) { $localIp = "127.0.0.1" }
$out = "server {`n"
$out += "    listen $Port;`n"
$out += "    server_name localhost $localIp;`n`n"
$out += "    root `"$Base/sites/$SiteName/public`";`n"
$out += "    access_log  off;`n"
$out += "    error_log   `"$Base/logs/nginx/$SiteName-error.log`" warn;`n`n"
# A multisite network: its sites are subfolders that exist only in WordPress, so
# /shop/wp-admin/... and /shop/wp-content/... are served from the real folders.
$cfg = "$Base/sites/$SiteName/public/wp-config.php"
if ((Test-Path -LiteralPath $cfg) -and [System.IO.File]::ReadAllText($cfg) -match "(?mi)^\s*define\s*\(\s*['""]MULTISITE['""]\s*,\s*true") {
    $out += "    if (!-e `$request_filename) {`n"
    $out += "        rewrite /wp-admin`$ `$scheme://`$http_host`$uri/ permanent;`n"
    $out += "        rewrite ^(/[^/]+)?(/wp-.*) `$2 last;`n"
    $out += "        rewrite ^(/[^/]+)?(/.*\.php)`$ `$2 last;`n"
    $out += "    }`n`n"
}
$out += "    include `"$Base/config/nginx/snippets/wordpress-common.conf`";`n"
$out += "}`n"
$confDir = "$Base\config\nginx"
if (!(Test-Path $confDir)) { throw "Nginx config directory not found: $confDir" }

Set-Content "$confDir\$SiteName.conf" $out
Write-Host "[+] Nginx config created (HTTP $Port)."
