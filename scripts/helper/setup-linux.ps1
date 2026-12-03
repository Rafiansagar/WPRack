# ============================================================================
#  setup-linux.ps1  -  WPRack setup on Linux (Docker)
#  Run by setup.ps1 on Linux. The stack folder gets the same layout and the
#  same config files as on Windows; the programs come from official Docker
#  images instead of zips (scripts/platform.ps1 says how they run):
#    nginx:<v>, mysql:<v>, axllent/mailpit:v<v>   pulled as they are
#    wprack-php:<v>    php:<v>-fpm plus WordPress's extensions (gd, intl, zip,
#                      mysqli, pdo_mysql, exif, bcmath, opcache), built here
#  phpMyAdmin and WordPress are downloaded as on Windows.
#  Safe to run again: parts already in place are skipped.
# ============================================================================
param([string]$Base = "", [string]$PhpVersion = "")

$Base = if ([string]::IsNullOrWhiteSpace($Base)) { Split-Path -Parent (Split-Path -Parent $PSScriptRoot) } else { $Base }
$Base = $Base.TrimEnd('/')
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

. (Join-Path $PSScriptRoot 'download.ps1')
. (Join-Path $PSScriptRoot 'versions.ps1')
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'platform.ps1')

$V = Get-StackVersions $Base
if ([string]::IsNullOrWhiteSpace($PhpVersion)) { $PhpVersion = $V.php.default }
if ($PhpVersion -notmatch '^\d+\.\d+\.\d+$') { Fail "Invalid PHP version '$PhpVersion' (expected e.g. 8.3.31)." }
if ([version]$PhpVersion -lt [version]$V.php.min) { Fail "PHP $PhpVersion is older than the supported minimum $($V.php.min)." }
$NginxVer = $V.nginx.version
$MysqlVer = $V.mysql.version
$PmaVer   = $V.phpmyadmin.version
$Ids      = Get-UserIds
function P([string]$rel) { Join-Path $Base $rel }

Write-Host ""
Write-Host "============================================" -ForegroundColor Blue
Write-Host "  Local WordPress Stack - Setup (Linux, Docker)" -ForegroundColor Blue
Write-Host "  Base: $Base" -ForegroundColor Blue
Write-Host "============================================" -ForegroundColor Blue
Write-Host ""

# ============================================================
# DOCKER
# ============================================================
$problem = @(Get-DockerProblem)
if ($problem.Count) {
    foreach ($l in $problem) { Write-Host "[!] $l" }
    Fail "WPRack runs MySQL, PHP and Nginx in Docker on Linux. Set Docker up as above, then run setup again."
}
Write-Host "[*] Docker: $("$(& docker version --format '{{.Server.Version}}' 2>$null)".Trim()), user $Ids" -ForegroundColor Cyan
Write-Host "[*] Local IP: $(Get-HostIp)" -ForegroundColor Cyan

# ============================================================
# DIRECTORIES
# ============================================================
Step "Creating directory structure..."
@('nginx\conf', 'nginx\logs', 'mysql\data', 'mysql\logs', 'mysql\bin', 'php', 'phpmyadmin', 'sites',
  'config\nginx\snippets', 'logs\nginx', 'logs\php', 'tmp', 'docker\php') | ForEach-Object { New-Item -ItemType Directory -Path (P $_) -Force | Out-Null }
OK "Directories ready."

# docker pull with the layers done as the progress bar.
function Get-Image([string]$img, [string]$label) {
    & docker image inspect $img 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { Skip "$label (Docker image $img)"; return }
    Step "Downloading $label (Docker image $img)..."
    $layers = @{}; $done = @{}; $tail = New-Object Collections.Generic.List[string]
    & docker pull $img 2>&1 | ForEach-Object {
        $t = "$_".Trim()
        if (-not $t) { return }
        $tail.Add($t); if ($tail.Count -gt 8) { $tail.RemoveAt(0) }
        $m = [regex]::Match($t, '^([0-9a-f]{12}): (.+)$')
        if (-not $m.Success) { return }
        $layers[$m.Groups[1].Value] = $true
        if ($m.Groups[2].Value -match '^(Pull complete|Already exists)') { $done[$m.Groups[1].Value] = $true }
        $pct = [int](100 * $done.Count / [math]::Max(1, $layers.Count))
        Write-Host ("[%] {0} {1} - {2} of {3} parts" -f $pct, $label, $done.Count, $layers.Count)
    }
    if ($LASTEXITCODE -ne 0) { Fail "Could not download $img`: $($tail -join ' ')" }
    OK "$label downloaded."
}

# A file out of an image, into the stack folder (as this user).
function Copy-FromImage([string]$img, [string[]]$from, [string]$to) {
    & docker run --rm -u $Ids -v "$Base`:$Base" --entrypoint cp $img @from $to 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { Fail "Could not copy $($from -join ', ') out of $img." }
}

# ============================================================
# NGINX
# ============================================================
$nginxImg = Expand-VersionUrl $V.nginx.image $NginxVer
Get-Image $nginxImg "Nginx $NginxVer"
if (!(Test-Path (P 'nginx\conf\mime.types'))) { Copy-FromImage $nginxImg @('/etc/nginx/mime.types', '/etc/nginx/fastcgi_params') "$Base/nginx/conf/" }
Write-DockerWrappers $Base @('nginx')

# ============================================================
# MYSQL
# ============================================================
Get-Image (Expand-VersionUrl $V.mysql.image $MysqlVer) "MySQL $MysqlVer"

# ============================================================
# PHP (php:<v>-fpm + WordPress's extensions; one image per version, shared by stacks)
# ============================================================
$verFile = P 'php\version.txt'
$have = if (Test-Path $verFile) { "$(Get-Content -LiteralPath $verFile -TotalCount 1)".Trim() } else { '' }
if ($have -and (Test-Path (P 'php\php-fpm'))) { $PhpVersion = $have; Skip "PHP $have (keeping the installed version; delete php/ to install another)" }
Set-Content -LiteralPath $verFile -Value $PhpVersion
$phpImg = "wprack-php:$PhpVersion"
& docker image inspect $phpImg 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) {
    $mailImg = Expand-VersionUrl $V.mailpit.image $V.mailpit.version
    $dockerfile = @'
# WPRack's PHP: the official PHP-FPM image with the extensions WordPress uses,
# and Mailpit's sendmail for the mail catcher. Built by scripts/helper/setup-linux.ps1.
ARG PHP_IMAGE
ARG MAILPIT_IMAGE
FROM ${MAILPIT_IMAGE} AS mailpit
FROM ${PHP_IMAGE}
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends libfreetype6-dev libjpeg62-turbo-dev libpng-dev libwebp-dev libicu-dev libzip-dev; \
    docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp; \
    docker-php-ext-install -j"$(nproc)" gd intl zip mysqli pdo_mysql exif bcmath; \
    if docker-php-ext-install opcache; then rm -f /usr/local/etc/php/conf.d/docker-php-ext-opcache.ini; fi; \
    rm -rf /var/lib/apt/lists/*
COPY --from=mailpit /mailpit /usr/local/bin/mailpit
'@
    # OPcache is built but not loaded, as in Windows' php.ini; the Stack page turns it on.
    [IO.File]::WriteAllText((P 'docker\php\Dockerfile'), $dockerfile.Replace("`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
    Step "Building PHP $PhpVersion with WordPress's extensions (a few minutes, once per PHP version)..."
    $tail = New-Object Collections.Generic.List[string]
    # BuildKit needs the buildx plugin, which some distros package apart; the
    # legacy builder (no --progress) builds this Dockerfile just the same.
    & docker buildx version 2>&1 | Out-Null
    $buildArgs = if ($LASTEXITCODE -eq 0) { @('--progress=plain') } else { $env:DOCKER_BUILDKIT = '0'; @() }
    & docker build @buildArgs -t $phpImg --build-arg "PHP_IMAGE=$(Expand-VersionUrl $V.php.image $PhpVersion)" --build-arg "MAILPIT_IMAGE=$mailImg" (P 'docker\php') 2>&1 | ForEach-Object {
        $t = "$_".Trim()
        if (-not $t) { return }
        $tail.Add($t); if ($tail.Count -gt 12) { $tail.RemoveAt(0) }
        $m = [regex]::Match($t, '^(?:#\d+ \[(?:\S+ )?|Step )(\d+)/(\d+)(?:\] | : )(.+)$')
        if ($m.Success) { Write-Host ("[%] -1 Building PHP {0}: step {1} of {2}" -f $PhpVersion, $m.Groups[1].Value, $m.Groups[2].Value) }
    }
    if ($LASTEXITCODE -ne 0) { Remove-Item -LiteralPath $verFile -Force -ErrorAction SilentlyContinue; Fail "Building PHP $PhpVersion failed: $($tail -join ' | ')" }
    OK "PHP $PhpVersion built."
} elseif (-not $have) { Skip "PHP $PhpVersion (Docker image $phpImg)" }
Copy-FromImage $phpImg @('/usr/local/etc/php/php.ini-production') "$Base/php/php.ini-production"

# ============================================================
# PHPMYADMIN
# ============================================================
if (!(Test-Path (P 'phpmyadmin\index.php'))) {
    Download (Expand-VersionUrl $V.phpmyadmin.url $PmaVer) (P '_pma.zip') "phpMyAdmin $PmaVer"
    Step "Extracting phpMyAdmin..."
    Extract (P '_pma.zip') (P '_pma_tmp')
    Copy-Item (Join-Path (P '_pma_tmp') "$(Expand-VersionUrl $V.phpmyadmin.folder $PmaVer)/*") "$Base/phpmyadmin/" -Recurse -Force
    Remove-Item (P '_pma_tmp'), (P '_pma.zip') -Recurse -Force
    OK "phpMyAdmin installed."
} else { Skip "phpMyAdmin" }

# ============================================================
# PHP.INI (extensions come from the image's conf.d, so none are listed here)
# ============================================================
Step "Configuring PHP..."
$ini = Get-Content (P 'php\php.ini-production')
$ini = $ini -replace "upload_max_filesize = 2M", "upload_max_filesize = 64M"
$ini = $ini -replace "post_max_size = 8M", "post_max_size = 64M"
# memory_limit (128M) and max_execution_time (30) stay PHP's own; the Stack page's PHP & MySQL card changes them.
Set-Content (P 'php\php.ini') $ini
Write-DockerWrappers $Base @('php', 'wp')
OK "php.ini configured."

# Mail catcher (Mailpit) and php.ini's sendmail line; never fatal.
try { & (Join-Path $PSScriptRoot 'ensure-mail.ps1') -Base $Base }
catch { Write-Host "[!] Mail catcher skipped - $($_.Exception.Message). Start Stack tries again." }

# ============================================================
# MYSQL CONFIG + INIT
# ============================================================
# Only on 127.0.0.1: the containers share the computer's network, and root has
# no password. The socket stays inside the container; everything uses TCP.
Step "Configuring MySQL..."
@"
[mysqld]
datadir=$Base/mysql/data
port=3307
bind-address=127.0.0.1
socket=/tmp/mysqld.sock
mysqlx=OFF
secure-file-priv=NULL
log-error=$Base/mysql/logs/mysql-error.log
max_allowed_packet=64M
innodb_buffer_pool_size=128M
character-set-server=utf8mb4
collation-server=utf8mb4_unicode_ci

[client]
port=3307
default-character-set=utf8mb4
"@ | Set-Content (P 'mysql\my.ini')
OK "MySQL config written."
Write-DockerWrappers $Base @('mysql')

if (!(Test-Path (P 'mysql\data\mysql'))) {
    Step "Initializing MySQL data directory (this takes ~30s)..."
    & (P 'mysql\bin\mysqld') "--defaults-file=$Base/mysql/my.ini" --initialize-insecure 2>&1 | Out-Null
    if (!(Test-Path (P 'mysql\data\mysql'))) { Write-Host "[!] MySQL init did not finish - Start Stack tries again (see mysql/logs/mysql-error.log)." }
    else { OK "MySQL initialized." }
} else { Skip "MySQL data directory" }

# ============================================================
# NGINX CONFIGS (as on Windows; Nginx runs as root inside its container)
# ============================================================
Step "Writing Nginx configs..."
# Ports picked earlier stay; Update-NginxPorts (below) moves a taken one.
function Get-OldPort([string]$rel, [string]$pattern, [int]$default) {
    $f = P $rel
    $m = if (Test-Path -LiteralPath $f) { [regex]::Match((Get-Content -Raw -LiteralPath $f), $pattern) }
    if ($m -and $m.Success) { return [int]$m.Groups[1].Value } else { return $default }
}
$HomePort = Get-OldPort 'nginx\conf\nginx.conf' 'listen\s+(\d+)\s+default_server' 80
$PmaPort  = Get-OldPort 'config\nginx\phpmyadmin.conf' 'listen\s+(\d+)' 8080

@"
user  root;
worker_processes  1;

error_log  logs/error.log;
pid       "$Base/nginx/logs/nginx.pid";

events {
    worker_connections  1024;
}

http {
    include       mime.types;
    default_type  application/octet-stream;

    access_log  off;

    sendfile        on;
    keepalive_timeout  65;
    client_max_body_size 64M;

    upstream php {
        server 127.0.0.1:9000;
        keepalive 8;
    }

    server {
        listen $HomePort default_server;
        server_name _;
        root "$Base";
        index index.html;
        location / { try_files `$uri `$uri/ =404; }
        location ~ \.php$ {
            try_files `$uri =404;
            fastcgi_pass php;
            fastcgi_index index.php;
            fastcgi_param SCRIPT_FILENAME `$document_root`$fastcgi_script_name;
            include fastcgi_params;
        }
    }

    include "$Base/config/nginx/*.conf";
}
"@ | Set-Content (P 'nginx\conf\nginx.conf')

@"
index index.php index.html;

location ~ /\. { deny all; }
location = /xmlrpc.php { deny all; }

location ~* \.(js|css|png|jpg|jpeg|gif|ico|svg|woff|woff2|ttf|eot)$ {
    expires max;
    log_not_found off;
}

location / {
    try_files `$uri `$uri/ /index.php?`$args;
}

location ~ \.php$ {
    try_files `$uri =404;
    fastcgi_split_path_info ^(.+\.php)(/.+)$;
    fastcgi_pass php;
    fastcgi_index index.php;
    fastcgi_param SCRIPT_FILENAME `$document_root`$fastcgi_script_name;
    fastcgi_param REQUEST_SCHEME `$scheme;
    fastcgi_param HTTP_X_FORWARDED_PROTO `$scheme;
    fastcgi_param HTTP_X_FORWARDED_PORT `$server_port;
    fastcgi_param SERVER_PORT `$server_port;
    include fastcgi_params;
    fastcgi_read_timeout 300;
    fastcgi_buffers 16 16k;
    fastcgi_buffer_size 32k;
}
"@ | Set-Content (P 'config\nginx\snippets\wordpress-common.conf')

@"
server {
    listen $PmaPort;
    server_name localhost;
    root "$Base/phpmyadmin";
    index index.php;
    access_log  off;
    error_log   "$Base/logs/nginx/phpmyadmin-error.log";
    location / { try_files `$uri `$uri/ =404; }
    location ~ \.php$ {
        try_files `$uri =404;
        fastcgi_pass php;
        fastcgi_index index.php;
        fastcgi_param SCRIPT_FILENAME `$document_root`$fastcgi_script_name;
        include fastcgi_params;
        fastcgi_read_timeout 600;
    }
    location ~ /\. { deny all; }
}
"@ | Set-Content (P 'config\nginx\phpmyadmin.conf')

foreach ($l in @(Update-NginxPorts $Base)) { Write-Host "[!] $($l.text.Trim())" }
OK "Nginx configs written."

# ============================================================
# PHPMYADMIN CONFIG
# ============================================================
Step "Configuring phpMyAdmin..."
@"
<?php
declare(strict_types=1);

`$cfg['blowfish_secret'] = 'W9xK2mP4nQ7rT1vY3uZ6aB8cD0eF5gH';

`$i = 0;
`$i++;
`$cfg['Servers'][`$i]['auth_type']       = 'cookie';
`$cfg['Servers'][`$i]['host']            = '127.0.0.1';
`$cfg['Servers'][`$i]['port']            = '3307';
`$cfg['Servers'][`$i]['compress']        = false;
`$cfg['Servers'][`$i]['AllowNoPassword'] = true;

`$cfg['UploadDir'] = '';
`$cfg['SaveDir']   = '';
`$cfg['TempDir']   = '$Base/tmp';
"@ | Set-Content (P 'phpmyadmin\config.inc.php')
OK "phpMyAdmin configured."

# ============================================================
# PORTS TRACKER
# ============================================================
if (!(Test-Path (P 'config\ports.txt'))) { Set-Content (P 'config\ports.txt') "9000" }

# ============================================================
# ELECTRON (Control Panel window) - last, and never fatal
# ============================================================
& (Join-Path $PSScriptRoot 'get-electron.ps1') -Base $Base

Write-Host ""
Write-Host "============================================" -ForegroundColor Green
Write-Host "  Setup complete!" -ForegroundColor Green
Write-Host "  Use the control panel to start the stack." -ForegroundColor White
Write-Host "============================================" -ForegroundColor Green
Write-Host ""
