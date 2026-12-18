param([string]$Base = "")

# ============================================================================
#  get-node.ps1  -  portable Node.js for the npm tab
#  Puts the newest Node.js LTS (from nodejs.org, checked against its SHA-256)
#  in node\, inside the stack folder. Nothing is installed: Windows doesn't
#  know about it, and deleting the folder removes it. Run by the dashboard only
#  when the PC has no Node.js of its own.
# ============================================================================

$Base = if ([string]::IsNullOrWhiteSpace($Base)) { Split-Path -Parent (Split-Path -Parent $PSScriptRoot) } else { $Base }
$Base = $Base.TrimEnd('\').TrimEnd('/')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

. (Join-Path $PSScriptRoot 'download.ps1')
. (Join-Path $PSScriptRoot 'versions.ps1')

# The newest LTS release with a Windows zip; versions.json's when nodejs.org's list can't be read.
Step 'Finding the newest Node.js LTS...'
$ver = $null
try {
    $list = Invoke-RestMethod -Uri 'https://nodejs.org/dist/index.json' -TimeoutSec 20 -UseBasicParsing
    $pick = $list | Where-Object { $_.lts -and $_.files -contains 'win-x64-zip' } | Select-Object -First 1
    if ($pick) { $ver = "$($pick.version)".TrimStart('v') }
} catch { }
if (-not $ver) {
    $V = Get-StackVersions $Base
    if (-not $V.node) { Fail 'nodejs.org could not be reached.' }
    $ver = $V.node.version
}

$dir  = Join-Path $Base 'node'
$mark = Join-Path $dir 'version.txt'
if ((Test-Path (Join-Path $dir 'node.exe')) -and (Test-Path $mark) -and "$(Get-Content -LiteralPath $mark -TotalCount 1)".Trim() -eq $ver) { OK "Node.js $ver is already in the stack folder."; return }

$file = "node-v$ver-win-x64.zip"
$zip  = Join-Path $Base '_node.zip'
$tmp  = Join-Path $Base '_node_tmp'
Remove-Item -LiteralPath $zip -Force -ErrorAction SilentlyContinue
Download "https://nodejs.org/dist/v$ver/$file" $zip "Node.js $ver"

Step 'Checking the download...'
try { $sums = (Invoke-WebRequest -Uri "https://nodejs.org/dist/v$ver/SHASUMS256.txt" -TimeoutSec 20 -UseBasicParsing).Content } catch { Remove-Item -LiteralPath $zip -Force; Fail 'its checksum list could not be downloaded.' }
$want = ([regex]::Match($sums, "(?m)^([0-9a-f]{64})\s+$([regex]::Escape($file))\s*$")).Groups[1].Value
$have = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
if (-not $want -or $have -ne $want.ToUpper()) { Remove-Item -LiteralPath $zip -Force; Fail 'the download is damaged (its SHA-256 does not match). Try again.' }

Step "Unpacking Node.js $ver..."
Write-Host '[%] -1 Unpacking Node.js'
Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::ExtractToDirectory($zip, $tmp)
$inner = Join-Path $tmp "node-v$ver-win-x64"
if (-not (Test-Path (Join-Path $inner 'node.exe'))) { Fail 'the zip did not hold node.exe.' }
# An older portable copy is replaced; its npm cache is kept.
$cache = Join-Path $dir 'npm-cache'
$keep  = Join-Path $Base '_node_cache'
if (Test-Path $cache) { Move-Item -LiteralPath $cache -Destination $keep -Force }
if (Test-Path $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
Move-Item -LiteralPath $inner -Destination $dir
if (Test-Path $keep) { Move-Item -LiteralPath $keep -Destination $cache }
Set-Content -LiteralPath $mark -Value $ver
Remove-Item -LiteralPath $zip, $tmp -Recurse -Force -ErrorAction SilentlyContinue
OK "Node.js $ver is ready in the stack's node folder."
