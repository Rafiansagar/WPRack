# ============================================================================
#  mcp-apps.ps1  -  Connect and Remove buttons in Settings > MCP
#  Dot-sourced by mcp.ps1. Puts a "wprack" entry in an AI app's own settings,
#  or takes it out again. Nothing is looked up until a button is clicked.
#
#  Only the wprack entry is touched: the rest of the file, comments included,
#  stays as it is. The file is copied to <name>.wprack-backup first, and a file
#  that can't be read safely is left alone.
# ============================================================================

Add-Type -AssemblyName System.Web.Extensions

$script:McpApps = [ordered]@{
    claude   = 'Claude CLI'
    codex    = 'Codex'
    opencode = 'OpenCode'
    cursor   = 'Cursor'
    vscode   = 'VS Code'
}

# ---- which apps were connected from here (config\mcp-apps.json) ---------------
# app -> the address it was given. Another address, or a new key (which empties
# the list), shows Connect again.
$script:McpAppsFile = Join-Path $script:BASE 'config\mcp-apps.json'

function Get-McpConnected {
    $o = @{}
    if (Test-Path -LiteralPath $script:McpAppsFile) {
        try {
            $saved = Get-Content -Raw -LiteralPath $script:McpAppsFile | ConvertFrom-Json
            foreach ($p in $saved.PSObject.Properties) { $o[$p.Name] = "$($p.Value)" }
        } catch { }
    }
    return $o
}

function Set-McpConnected($o) {
    [System.IO.File]::WriteAllText($script:McpAppsFile, (ConvertTo-Json -InputObject $o), (New-Object System.Text.UTF8Encoding $false))
}

# ---- JSON with comments, edited in place --------------------------------------
$script:JsWs    = [regex]'\G(?:\s|//[^\n]*|/\*[\s\S]*?\*/)*'
$script:JsStr   = [regex]'\G"(?:[^"\\]|\\.)*"'
$script:JsToken = [regex]'\G(?:"(?:[^"\\]|\\.)*"|//[^\n]*|/\*[\s\S]*?\*/|[^"/{}\[\],]+|.)'

function Skip-JsWs([string]$t, [int]$i) { return $i + $script:JsWs.Match($t, $i).Length }

# Index just after the value that starts at $i.
function Skip-JsValue([string]$t, [int]$i) {
    $m = $script:JsStr.Match($t, $i)
    if ($m.Success) { return $i + $m.Length }
    if ($t[$i] -ne '{' -and $t[$i] -ne '[') {
        $m = ([regex]'\G[^\s,}\]/]+').Match($t, $i)
        if (-not $m.Success) { throw 'unexpected text' }
        return $i + $m.Length
    }
    $depth = 0
    while ($i -lt $t.Length) {
        $m = $script:JsToken.Match($t, $i)
        $i += $m.Length
        if ($m.Value -eq '{' -or $m.Value -eq '[') { $depth++ }
        elseif ($m.Value -eq '}' -or $m.Value -eq ']') { $depth--; if (-not $depth) { return $i } }
    }
    throw 'it ends too early'
}

# Looks for "$name" in the object whose { is at $open.
function Find-JsMember([string]$t, [int]$open, [string]$name) {
    $r = @{ found = $false; comma = -1; lastEnd = -1 }
    $i = Skip-JsWs $t ($open + 1)
    while ($t[$i] -ne '}') {
        $key = $script:JsStr.Match($t, $i)
        if (-not $key.Success) { throw 'a name was expected' }
        $colon = Skip-JsWs $t ($i + $key.Length)
        if ($t[$colon] -ne ':') { throw 'a colon was expected' }
        $val = Skip-JsWs $t ($colon + 1)
        $end = Skip-JsValue $t $val
        if ($key.Value -ceq "`"$name`"") { $r.found = $true; $r.key = $i; $r.val = $val; $r.end = $end; return $r }
        $r.lastEnd = $end
        $i = Skip-JsWs $t $end
        if ($t[$i] -eq ',') { $r.comma = $i; $i = Skip-JsWs $t ($i + 1) }
        elseif ($t[$i] -ne '}') { throw 'a comma was expected' }
    }
    return $r
}

# Parsed, or an error. Comments and trailing commas are allowed.
function Read-Jsonc([string]$t) {
    $plain = [regex]::Replace($t, '"(?:[^"\\]|\\.)*"|//[^\n]*|/\*[\s\S]*?\*/', { param($m) if ($m.Value[0] -eq '"') { $m.Value } else { ' ' } })
    $plain = [regex]::Replace($plain, '"(?:[^"\\]|\\.)*"|,(?=\s*[}\]])', { param($m) if ($m.Value[0] -eq '"') { $m.Value } else { '' } })
    $js = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $js.MaxJsonLength = [int]::MaxValue
    try { $o = $js.DeserializeObject($plain) } catch { throw "it isn't valid JSON" }
    if ($o -isnot [System.Collections.IDictionary]) { throw 'it is not a JSON object' }
    return $o
}

function Get-JsPath($o, [string[]]$path) {
    foreach ($p in $path) {
        if ($o -isnot [System.Collections.IDictionary] -or -not $o.ContainsKey($p)) { return $null }
        $o = $o[$p]
    }
    return , $o
}

# An object of strings, booleans and objects as indented JSON, $depth levels in.
function Format-Js($v, [int]$depth, [string]$tab, [string]$nl) {
    if ($v -is [bool]) { return "$v".ToLower() }
    if ($v -is [string]) { return ConvertTo-Json -InputObject $v -Compress }
    $rows = foreach ($k in $v.Keys) { ($tab * ($depth + 1)) + "`"$k`": " + (Format-Js $v[$k] ($depth + 1) $tab $nl) }
    return '{' + $nl + (@($rows) -join ",$nl") + $nl + ($tab * $depth) + '}'
}

function Set-JsMember([string]$t, [string[]]$path, $value) {
    $nl  = if ($t.Contains("`r`n")) { "`r`n" } else { "`n" }
    $ind = [regex]::Match($t, '(?m)^([ \t]+)"')
    $tab = if ($ind.Success) { $ind.Groups[1].Value } else { '  ' }
    $open = Skip-JsWs $t 0
    for ($d = 0; $d -lt $path.Count; $d++) {
        $m = Find-JsMember $t $open $path[$d]
        $last = $d -eq $path.Count - 1
        if ($m.found -and $last) { return $t.Substring(0, $m.val) + (Format-Js $value ($d + 1) $tab $nl) + $t.Substring($m.end) }
        if ($m.found) {
            if ($t[$m.val] -ne '{') { throw "`"$($path[$d])`" is not an object" }
            $open = $m.val
            continue
        }
        # Missing from here down: wrap the value and add it as the last member.
        for ($k = $path.Count - 1; $k -gt $d; $k--) { $value = [ordered]@{ $path[$k] = $value } }
        $row = $nl + ($tab * ($d + 1)) + "`"$($path[$d])`": " + (Format-Js $value ($d + 1) $tab $nl)
        if ($m.lastEnd -ge 0) { return $t.Insert($m.lastEnd, ",$row") }
        $rest = $t.Substring($open + 1)
        if ($rest -match '^\s*\}') { $rest = $nl + ($tab * $d) + $rest.TrimStart() }
        return $t.Substring(0, $open + 1) + $row + $rest
    }
}

function Remove-JsMember([string]$t, [string[]]$path) {
    $open = Skip-JsWs $t 0
    for ($d = 0; $d -lt $path.Count; $d++) {
        $m = Find-JsMember $t $open $path[$d]
        if (-not $m.found) { return $t }
        if ($d -lt $path.Count - 1) {
            if ($t[$m.val] -ne '{') { return $t }
            $open = $m.val
        }
    }
    $start = $m.key; $end = $m.end
    $next = Skip-JsWs $t $end
    if ($t[$next] -eq ',') { $end = $next + 1 }
    # The whole line goes when nothing else is on it.
    while ($start -gt 0 -and $t[$start - 1] -in ' ', "`t") { $start-- }
    if ($start -gt 0 -and $t[$start - 1] -eq "`n") {
        $tail = ([regex]'\G[ \t]*\r?\n').Match($t, $end)
        if ($tail.Success) { $end += $tail.Length } else { $start = $m.key }
    } else { $start = $m.key }
    $out = $t.Remove($start, $end - $start)
    if ($t[$next] -ne ',' -and $m.comma -ge 0) { $out = $out.Remove($m.comma, 1) }
    return $out
}

# ---- settings files -----------------------------------------------------------
function Read-AppFile([string]$file) {
    if (-not (Test-Path -LiteralPath $file)) { return '' }
    return [System.IO.File]::ReadAllText($file)
}

function Write-AppFile([string]$file, [string]$text) {
    $dir = Split-Path -Parent $file
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    if (Test-Path -LiteralPath $file) { Copy-Item -LiteralPath $file -Destination "$file.wprack-backup" -Force }
    [System.IO.File]::WriteAllText($file, $text, (New-Object System.Text.UTF8Encoding $false))
}

# $value $null removes. The result is read back before it replaces the file.
function Edit-JsonFile([string]$file, [string[]]$path, $value) {
    $old = Read-AppFile $file
    if ($null -eq $value -and -not $old.Trim()) { return }
    try {
        if (-not $old.Trim()) { $old = '{}' }
        $null = Read-Jsonc $old
        $new = if ($null -eq $value) { Remove-JsMember $old $path } else { Set-JsMember $old $path $value }
        $got = Get-JsPath (Read-Jsonc $new) $path
    } catch { throw "Couldn't read $file ($($_.Exception.Message.TrimEnd('.'))), so it was left alone." }
    if (($null -eq $value) -ne ($null -eq $got)) { throw "Couldn't change $file safely, so it was left alone." }
    if ($new -cne $old) { Write-AppFile $file $new }
}

# Codex keeps TOML: one [mcp_servers.wprack] table, at the end of the file.
function Edit-CodexFile([string]$file, [string]$url, [string]$key) {
    $old = Read-AppFile $file
    $nl = if ($old.Contains("`r`n")) { "`r`n" } else { "`n" }
    $new = [regex]::Replace($old, '(?m)^[ \t]*\[mcp_servers\.(?:wprack|"wprack")(?:\.[^\]\r\n]+)?\][^\n]*(?:\n|\z)(?:[ \t]*[A-Za-z0-9_"-]+[ \t]*=[^\n]*(?:\n|\z))*(?:[ \t]*\r?\n)?', '')
    if ($new -match '(?m)^\s*(mcp_servers\s*=|mcp_servers\.("?)wprack\2\b|("?)wprack\3\s*=)') { throw "$file has a wprack entry written another way, so it was left alone. Remove it there first." }
    if ($url) {
        $new = $new.TrimEnd()
        if ($new) { $new += $nl + $nl }
        $new += "[mcp_servers.wprack]${nl}url = `"$url`"${nl}http_headers = { `"Authorization`" = `"Bearer $key`" }$nl"
    }
    if ($new -cne $old) { Write-AppFile $file $new }
}

# ---- the apps -----------------------------------------------------------------
# Runs one of the command-line apps. cmd /c: PowerShell may not run their .ps1.
function Invoke-AppCli([string]$line, [int]$seconds = 30) {
    $si = New-Object System.Diagnostics.ProcessStartInfo "$env:SystemRoot\System32\cmd.exe", "/d /c $line 2>&1"
    $si.UseShellExecute = $false; $si.CreateNoWindow = $true
    $si.RedirectStandardOutput = $true; $si.RedirectStandardInput = $true
    $si.WorkingDirectory = $env:USERPROFILE
    $p = [System.Diagnostics.Process]::Start($si)
    $p.StandardInput.Close()
    $read = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit($seconds * 1000)) {
        & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $p.Id 2>$null | Out-Null
        throw "It didn't answer within $seconds seconds."
    }
    return @{ code = $p.ExitCode; text = $(if ($read.Wait(2000)) { $read.Result.Trim() } else { '' }) }
}

function Test-McpAppInstalled([string]$app) {
    $exe = { param($name) [bool](Get-Command "$name.exe", "$name.cmd" -CommandType Application -ErrorAction SilentlyContinue) }
    switch ($app) {
        'claude'   { return & $exe 'claude' }
        'codex'    { return (& $exe 'codex') }
        'opencode' { return (& $exe 'opencode') }
        'cursor'   { return (& $exe 'cursor') -or (Test-Path -LiteralPath "$env:LOCALAPPDATA\Programs\cursor\Cursor.exe") -or (Test-Path -LiteralPath "$env:ProgramFiles\cursor\Cursor.exe") }
        'vscode'   { return [bool](Get-VsCodeExe) }
    }
    return $false
}

function Get-OpenCodeFile {
    $dir = Join-Path $env:USERPROFILE '.config\opencode'
    foreach ($n in 'opencode.jsonc', 'opencode.json') { if (Test-Path -LiteralPath (Join-Path $dir $n)) { return Join-Path $dir $n } }
    return Join-Path $dir 'opencode.json'
}

function Connect-McpApp([string]$app) {
    $name = $script:McpApps[$app]
    if (-not (Test-McpAppInstalled $app)) { throw "$name isn't installed on this PC. If you just installed it, quit WPRack from the tray and open it again." }
    if (-not (Get-McpKey)) { New-McpKey }
    $url = "http://localhost:$Port/mcp"; $key = Get-McpKey; $auth = [ordered]@{ Authorization = "Bearer $key" }
    switch ($app) {
        'claude' {
            # add refuses when the name is taken, so an older entry goes first.
            $null = Invoke-AppCli 'claude mcp remove --scope user wprack'
            $r = Invoke-AppCli "claude mcp add --scope user --transport http wprack $url --header `"Authorization: Bearer $key`""
            if ($r.code) { throw "Claude CLI said: $($r.text.Replace($key, '(key)'))" }
        }
        'codex'  { Edit-CodexFile (Join-Path $env:USERPROFILE '.codex\config.toml') $url $key }
        'cursor' { Edit-JsonFile (Join-Path $env:USERPROFILE '.cursor\mcp.json') @('mcpServers', 'wprack') ([ordered]@{ url = $url; headers = $auth }) }
        'vscode' { Edit-JsonFile (Join-Path $env:APPDATA 'Code\User\mcp.json') @('servers', 'wprack') ([ordered]@{ type = 'http'; url = $url; headers = $auth }) }
        'opencode' {
            # Version 2 moved the servers from "mcp" to "mcp.servers".
            $v = (Invoke-AppCli 'opencode --version').text
            $path = if ($v -match '(?m)^\D{0,12}(\d+)\.\d+' -and [int]$Matches[1] -ge 2) { @('mcp', 'servers', 'wprack') } else { @('mcp', 'wprack') }
            Edit-JsonFile (Get-OpenCodeFile) $path ([ordered]@{ type = 'remote'; url = $url; oauth = $false; headers = $auth })
        }
    }
    $c = Get-McpConnected; $c[$app] = $url; Set-McpConnected $c
    Write-Log "$name can use WPRack now. Start a new session in it." 'ok'
}

function Disconnect-McpApp([string]$app) {
    switch ($app) {
        'claude' {
            if (Test-McpAppInstalled $app) {
                $r = Invoke-AppCli 'claude mcp remove --scope user wprack'
                # Already gone is fine.
                if ($r.code -and $r.text -notmatch 'No .*MCP server') { throw "Claude CLI said: $($r.text)" }
            }
        }
        'codex'    { Edit-CodexFile (Join-Path $env:USERPROFILE '.codex\config.toml') '' '' }
        'cursor'   { Edit-JsonFile (Join-Path $env:USERPROFILE '.cursor\mcp.json') @('mcpServers', 'wprack') $null }
        'vscode'   { Edit-JsonFile (Join-Path $env:APPDATA 'Code\User\mcp.json') @('servers', 'wprack') $null }
        'opencode' {
            $f = Get-OpenCodeFile
            Edit-JsonFile $f @('mcp', 'servers', 'wprack') $null
            Edit-JsonFile $f @('mcp', 'wprack') $null
        }
    }
    $c = Get-McpConnected; $c.Remove($app); Set-McpConnected $c
    Write-Log "$($script:McpApps[$app]) no longer has WPRack." 'ok'
}
