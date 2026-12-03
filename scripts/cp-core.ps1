# ============================================================================
#  cp-core.ps1  -  shared utilities + data access for the Control Panel
#  Dot-sourced by control-panel.ps1. Uses shared script-scope vars defined
#  in the GUI ($BASE, paths, $logBox).
# ============================================================================

# Windows or Linux (Docker): Exe, Get-HostIp, the Docker helpers.
. (Join-Path $PSScriptRoot 'platform.ps1')
Set-StackTemp $script:BASE

# ---- colored Activity log --------------------------------------------------
function Write-Log([string]$msg, [string]$level = 'info') {
    $ts = (Get-Date).ToString('HH:mm:ss')
    switch ($level) {
        'ok'    { $color = [System.Drawing.Color]::FromArgb(28,135,60) }
        'err'   { $color = [System.Drawing.Color]::FromArgb(190,40,40) }
        'warn'  { $color = [System.Drawing.Color]::FromArgb(176,120,0) }
        default { $color = [System.Drawing.Color]::FromArgb(40,40,40) }
    }
    $logBox.SelectionStart  = $logBox.TextLength
    $logBox.SelectionLength = 0
    $logBox.SelectionColor  = $color
    $logBox.AppendText("[$ts] $msg`r`n")
    $logBox.SelectionColor  = $logBox.ForeColor
    $logBox.ScrollToCaret()
}

function Flush-UI { [System.Windows.Forms.Application]::DoEvents() }

# Run one of your scripts/*.ps1 helpers IN-PROCESS (no cmd window) and log output.
function Invoke-Helper([string]$scriptName, [hashtable]$params) {
    $path = Join-Path $script:HelperDir $scriptName
    if (-not (Test-Path $path)) { Write-Log "Helper not found: scripts\helper\$scriptName" 'err'; return $false }
    # Download progress lines ("[%] <pct> <text>") go to the dashboard's progress
    # display (when there is one) instead of filling the log twice a second.
    $hasShared = $null -ne (Get-Variable -Name shared -ValueOnly -ErrorAction SilentlyContinue)
    try {
        & $path @params *>&1 | ForEach-Object {
            $t = "$_".Trim()
            if (-not $t) { return }
            $m = [regex]::Match($t, '^\[%\]\s+(-?\d+)\s+(.*)$')
            if ($m.Success) {
                if ($hasShared) { $shared.Progress = @{ pct = [int]$m.Groups[1].Value; text = $m.Groups[2].Value } }
                return
            }
            Write-Log "  $t"; Flush-UI
        }
        return $true
    } catch {
        Write-Log "  $scriptName failed: $($_.Exception.Message)" 'err'
        return $false
    } finally {
        if ($hasShared) { $shared.Progress = $null }
    }
}

# ---- process / network / data helpers --------------------------------------
# Only processes whose exe lives inside THIS stack folder count. Several stacks
# can sit side by side (F:\localhost-wp-8.5, E:\localhost-wp): a mysqld.exe from
# another stack must not show here as running, and Stop must never kill it.
#
# A process that was created but never started (e.g. an nginx worker whose
# master was killed while spawning it) has no readable image path; its command
# line still names the exe, so it is still recognised as this stack's.
function Get-ProcExe($p) {
    if ($p.Path) { return $p.Path }
    try {
        $c = Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction Stop
        if ($c.ExecutablePath) { return $c.ExecutablePath }
        $m = [regex]::Match("$($c.CommandLine)", '^\s*(?:"([^"]+)"|(\S+))')
        if ($m.Success) { return $m.Groups[1].Value + $m.Groups[2].Value }
    } catch { }
    return $null
}

function Test-InBase([string]$exe) {
    $exe -and $exe.StartsWith($script:BASE.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

# On Linux each part is a Docker container of this stack (platform.ps1); the
# names stay the Windows ones (mysqld, php-cgi, nginx, mailpit).

# All of this stack's processes by that name, including never-started ones.
function Get-StackProc([string]$name) {
    if ($script:OnLinux) { if (Test-DockerService $script:DockerService[$name]) { return @([pscustomobject]@{ Id = 0; Name = $name }) } else { return @() } }
    @(Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object { Test-InBase (Get-ProcExe $_) })
}

# Running = started properly (readable path). A never-started leftover does
# not count, so Start does not skip a service that is not really there.
function Test-Proc([string]$name) {
    if ($script:OnLinux) { return Test-DockerService $script:DockerService[$name] }
    return (@(Get-Process -Name $name -ErrorAction SilentlyContinue | Where-Object { Test-InBase $_.Path })).Count -gt 0
}

# Kills this stack's processes by that name. Repeats briefly, because a master
# (nginx) can spawn a new worker between two kills.
function Stop-StackProc([string]$name) {
    if ($script:OnLinux) { Stop-DockerService $name; return }
    for ($i = 0; $i -lt 5; $i++) {
        $left = @(Get-StackProc $name)
        if (-not $left.Count) { return }
        $left | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 200
    }
}

# Stack services running from somewhere else. They hold the same ports
# (80, 3307, 8080, 9000, 9001+), so this stack cannot start while they run.
# Returns one entry per foreign folder: @{ root = 'E:\localhost-wp'; parts = @('MySQL','Nginx') }
function Get-ForeignStacks {
    if ($script:OnLinux) {
        $names = @{ mysql = 'MySQL'; php = 'PHP'; nginx = 'Nginx'; mailpit = 'Mail catcher' }
        $m = Get-DockerRunning
        foreach ($k in $m.Keys) {
            if ($k -eq $script:BASE.TrimEnd('/')) { continue }
            [ordered]@{ root = $k; parts = @($m[$k] | ForEach-Object { $names[$_] } | Where-Object { $_ }) }
        }
        return
    }
    $root  = $script:BASE.TrimEnd('\') + '\'
    $names = [ordered]@{ mysqld = 'MySQL'; 'php-cgi' = 'PHP'; nginx = 'Nginx'; mailpit = 'Mail catcher' }
    $found = [ordered]@{}
    foreach ($n in $names.Keys) {
        foreach ($p in Get-Process -Name $n -ErrorAction SilentlyContinue) {
            $exe = Get-ProcExe $p
            if (Test-InBase $exe) { continue }
            # No path at all: either exiting right now (e.g. while a Stop kills it),
            # or elevated and unreadable. Only the second is a real other stack.
            if (-not $exe) {
                $exiting = try { $p.HasExited } catch { $false }
                if ($exiting -or -not (Get-CimInstance Win32_Process -Filter "ProcessId=$($p.Id)" -ErrorAction SilentlyContinue)) { continue }
            }
            # Path is empty for elevated processes we cannot inspect.
            $owner = if ($exe) { Split-Path -Parent $exe } else { '(unknown folder)' }
            if ($exe) {
                $dir = $owner
                while ($dir) {
                    if (Test-Path (Join-Path $dir 'scripts\cp-core.ps1')) { $owner = $dir; break }
                    $dir = Split-Path -Parent $dir
                }
            }
            if (-not $found.Contains($owner)) { $found[$owner] = New-Object System.Collections.ArrayList }
            if (-not $found[$owner].Contains($names[$n])) { [void]$found[$owner].Add($names[$n]) }
        }
    }
    foreach ($k in $found.Keys) { [ordered]@{ root = $k; parts = @($found[$k]) } }
}

function Get-LocalIp { Get-HostIp }

# Quick TCP probe (read-only): is something listening on 127.0.0.1:<port>?
function Test-Port([int]$port) {
    if (-not $port) { return $false }
    try {
        $c = New-Object System.Net.Sockets.TcpClient
        $iar = $c.BeginConnect('127.0.0.1', $port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(250)
        if ($ok -and $c.Connected) { $c.EndConnect($iar); $c.Close(); return $true }
        $c.Close(); return $false
    } catch { return $false }
}

# MySQL's Windows build needs the Visual C++ 2015-2022 runtime (x64), which its
# zip does not ship. Returns the missing DLL names; empty = runtime present.
$script:VcRedistUrl = 'https://aka.ms/vs/17/release/vc_redist.x64.exe'
function Get-MissingVcRuntime {
    if ($script:OnLinux) { return @() }   # a Windows component; Linux runs MySQL in Docker
    # A 32-bit host sees SysWOW64 as System32; Sysnative reaches the real one.
    $sys = Join-Path $env:SystemRoot 'Sysnative'
    if (-not (Test-Path $sys)) { $sys = Join-Path $env:SystemRoot 'System32' }
    $bin = Join-Path $script:BASE 'mysql\bin'
    @('msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll') | Where-Object {
        -not (Test-Path (Join-Path $sys $_)) -and -not (Test-Path (Join-Path $bin $_))
    }
}

# Downloads Microsoft's VC++ runtime installer and runs it silently. Windows
# shows one admin prompt (system-wide install). Returns $true once the DLLs exist.
function Install-VcRuntime {
    $exe = Join-Path $env:TEMP 'vc_redist.x64.exe'
    try {
        Write-Log '  Downloading it from Microsoft...' ; Flush-UI
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'
        try { Invoke-WebRequest -Uri $script:VcRedistUrl -OutFile $exe -UseBasicParsing } finally { $ProgressPreference = $old }
        # Process.Start (not Start-Process) so a declined prompt surfaces as Win32Exception 1223.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName        = $exe
        $psi.Arguments       = '/install /quiet /norestart'
        $psi.Verb            = 'runas'
        $psi.UseShellExecute = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        while (-not $p.HasExited) { Start-Sleep -Milliseconds 300; Flush-UI }
        # 0 = installed, 1638 = newer already present, 3010 = installed, reboot pending
        if (@(Get-MissingVcRuntime).Count -eq 0) {
            Write-Log '  Microsoft Visual C++ Runtime installed.' 'ok'
            return $true
        }
        Write-Log "  Installation did not complete (exit $($p.ExitCode))." 'warn'
    } catch {
        # Declining the admin prompt = ERROR_CANCELLED (1223): no log, the caller's message covers it.
        $w = $_.Exception
        while ($w -and $w -isnot [System.ComponentModel.Win32Exception]) { $w = $w.InnerException }
        if (-not ($w -and $w.NativeErrorCode -eq 1223)) { Write-Log "  Installation did not complete - $($_.Exception.Message)" 'warn' }
    } finally {
        Remove-Item $exe -Force -ErrorAction SilentlyContinue
    }
    return $false
}

# Returns array of database names, or $null if MySQL can't be queried.
function Get-DbList {
    if (-not (Test-Proc 'mysqld')) { return $null }
    if (-not (Test-Path $script:MysqlExe)) { return $null }
    try {
        $out = & $script:MysqlExe --protocol=TCP --host=127.0.0.1 --port=3307 --connect-timeout=2 -u root -N -e 'SHOW DATABASES;' 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return @($out | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    } catch { return $null }
}

# Reads site list from nginx vhost confs (enabled + disabled), parses ports.
function Get-Sites {
    $list = @()
    $items = @()
    if (Test-Path $script:ConfDir) {
        $items += Get-ChildItem -LiteralPath $script:ConfDir -Filter *.conf -File -ErrorAction SilentlyContinue |
                  ForEach-Object { [pscustomobject]@{ File = $_; Enabled = $true } }
    }
    if (Test-Path $script:DisabledDir) {
        $items += Get-ChildItem -LiteralPath $script:DisabledDir -Filter *.conf -File -ErrorAction SilentlyContinue |
                  ForEach-Object { [pscustomobject]@{ File = $_; Enabled = $false } }
    }
    foreach ($it in $items) {
        $nm = $it.File.BaseName
        if ($nm -eq 'phpmyadmin') { continue }
        $txt = Get-Content -Raw -LiteralPath $it.File.FullName
        $http = ''
        $mH = [regex]::Match($txt, 'listen\s+(\d+)\s*;'); if ($mH.Success) { $http = $mH.Groups[1].Value }
        $list += [pscustomobject]@{ Name = $nm; Http = $http; Enabled = $it.Enabled }
    }
    return @($list | Sort-Object Name)
}

function Open-Url([string]$url) {
    try { Start-Process $url; Write-Log "Opened $url" }
    catch { Write-Log "Failed to open $url - $($_.Exception.Message)" 'err' }
}
