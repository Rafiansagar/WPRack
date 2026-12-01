# ============================================================================
#  brand-electron.ps1  -  gives electron\localhost-wp.exe WPRack's own name and icon
#  The Electron exe calls itself "Electron" (Task Manager, notifications) and
#  carries Electron's icon. Worse, Electron 45 writes its own Start menu
#  shortcut named after the exe's product name, without an icon, and Windows
#  may take the taskbar icon from that one. Here the exe's product name is set
#  to the app's own Start menu shortcut name ("WPRack - <folder>"), so Electron
#  finds that shortcut instead of making "Electron.lnk", and its icon becomes
#  WPRack's. Uses rcedit, Electron's official tool, checked by SHA-256.
#
#  Safe by design:
#    - runs only while the app is closed (an exe in use can't be changed)
#    - patches a copy, checks the copy still starts, then swaps it in;
#      the exe itself is never edited in place
#    - electron\branded.txt records what was applied; nothing runs twice
#
#  Called by control-panel.bat and get-electron.ps1 before the app starts,
#  and by the app itself when it quits after the stack folder was renamed
#  (-WaitPid: waits for that process to end first).
# ============================================================================
param([string]$Base = "", [int]$WaitPid = 0)

$Base = if ([string]::IsNullOrWhiteSpace($Base)) { Split-Path -Parent (Split-Path -Parent $PSScriptRoot) } else { $Base }
$Base = $Base.TrimEnd('\').TrimEnd('/')
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$dir    = Join-Path $Base 'electron'
$exe    = Join-Path $dir 'localhost-wp.exe'
$ico    = Join-Path $dir 'localhost-wp.ico'
$marker = Join-Path $dir 'branded.txt'
if (-not (Test-Path -LiteralPath $exe)) { return }

# Same name as the app's Start menu shortcut (main.js: SHORTCUT).
$folder = ($Base -replace '[\\/:*?"<>|]+', ' ' -replace '\s+', ' ').Trim()
$name = "WPRack - $folder"
$want = "1|$name"
if ((Test-Path -LiteralPath $marker) -and "$(Get-Content -LiteralPath $marker -TotalCount 1)".Trim() -eq $want) { return }

if ($WaitPid) {
    try { $p = Get-Process -Id $WaitPid -ErrorAction Stop; [void]$p.WaitForExit(60000) } catch { }
}
$inUse = Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith("$dir\", [StringComparison]::OrdinalIgnoreCase) }
if ($inUse) { return }

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
. (Join-Path $PSScriptRoot 'versions.ps1')
$V = Get-StackVersions $Base
if (-not $V.rcedit) { return }

# rcedit, once, checked against the hash in versions.json
$rcedit = Join-Path $dir 'rcedit-x64.exe'
$okHash = { param($f) (Get-FileHash -LiteralPath $f -Algorithm SHA256).Hash -eq $V.rcedit.sha256 }
if (-not (Test-Path -LiteralPath $rcedit) -or -not (& $okHash $rcedit)) {
    $dl = "$rcedit.download"
    try {
        Invoke-WebRequest -Uri (Expand-VersionUrl $V.rcedit.url $V.rcedit.version) -OutFile $dl -UseBasicParsing -TimeoutSec 60
        if (-not (& $okHash $dl)) { throw 'checksum mismatch' }
        Move-Item -LiteralPath $dl -Destination $rcedit -Force
    } catch {
        Remove-Item -LiteralPath $dl -Force -ErrorAction SilentlyContinue
        Write-Host "[!] Could not get rcedit ($($_.Exception.Message)); the app keeps Electron's name and icon for now."
        return
    }
}

# Patch a copy, make sure it still starts, then swap it in.
$tmp = Join-Path $dir 'localhost-wp.brand-new.exe'; $bak = Join-Path $dir 'localhost-wp.brand-old.exe'
try {
    Copy-Item -LiteralPath $exe -Destination $tmp -Force
    $a = @($tmp, '--set-version-string', 'ProductName', $name, '--set-version-string', 'FileDescription', 'WPRack', '--set-version-string', 'CompanyName', 'WPRack')
    if (Test-Path -LiteralPath $ico) { $a += @('--set-icon', $ico) }
    & $rcedit @a 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "rcedit exit $LASTEXITCODE" }
    if ((Get-Item -LiteralPath $tmp).VersionInfo.ProductName -ne $name) { throw 'the new name did not take' }
    # Started as plain Node (no window, no app) just to see it runs; it prints its version.
    $verOut = Join-Path $env:TEMP "wprack-brand-check-$PID.txt"
    $env:ELECTRON_RUN_AS_NODE = '1'
    try { $p = Start-Process -FilePath $tmp -ArgumentList '--version' -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $verOut }
    finally { Remove-Item Env:\ELECTRON_RUN_AS_NODE -ErrorAction SilentlyContinue }
    $v = "$(Get-Content -LiteralPath $verOut -ErrorAction SilentlyContinue)".Trim()
    Remove-Item -LiteralPath $verOut -Force -ErrorAction SilentlyContinue
    if ($p.ExitCode -ne 0 -or $v -notmatch '^v\d+\.') { throw 'the patched copy does not start' }
    [IO.File]::Replace($tmp, $exe, $bak)
    Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue
    [IO.File]::WriteAllText($marker, $want)
    Write-Host "[+] The app is now named '$name' with the WPRack icon."
} catch {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    if ((Test-Path -LiteralPath $bak) -and -not (Test-Path -LiteralPath $exe)) { Move-Item -LiteralPath $bak -Destination $exe }
    Write-Host "[!] Could not rename the app's exe ($($_.Exception.Message)); it is unchanged."
}
