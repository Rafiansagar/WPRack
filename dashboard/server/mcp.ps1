# ============================================================================
#  mcp.ps1  -  lets an AI app ask WPRack questions over MCP
#  Dot-sourced by server.ps1, which passes every request for /mcp to
#  Invoke-Mcp. One JSON-RPC message in, one JSON answer out; no streaming.
#
#  Safety: off until it's turned on in Settings > MCP. The caller needs the
#  key in config\mcp-key.txt (made when it's turned on, kept between runs,
#  unlike the page's token), and web pages are refused.
#  The tools themselves are in mcp-tools.ps1.
# ============================================================================

. (Join-Path $PSScriptRoot 'mcp-apps.ps1')
. (Join-Path $PSScriptRoot 'mcp-tools.ps1')

$script:McpKeyFile  = Join-Path $script:BASE 'config\mcp-key.txt'
$script:McpLastFile = Join-Path $script:BASE 'config\mcp-last.json'
$script:McpVersions = '2025-11-25', '2025-06-18', '2025-03-26'   # newest first

function New-McpKey {
    $b = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($b) } finally { $rng.Dispose() }
    $dir = Split-Path -Parent $script:McpKeyFile
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
    Set-Content -LiteralPath $script:McpKeyFile -Value (-join ($b | ForEach-Object { $_.ToString('x2') })) -Encoding Ascii
    Set-McpConnected @{}   # the apps still hold the old key
}

function Get-McpKey {
    if (-not (Test-Path -LiteralPath $script:McpKeyFile)) { return '' }
    return "$(Get-Content -LiteralPath $script:McpKeyFile -TotalCount 1)".Trim()
}

# Who asked last, for the Settings page. The app's name comes only with its
# first message, so later ones keep it.
function Get-McpLast {
    if (-not (Test-Path -LiteralPath $script:McpLastFile)) { return $null }
    try { return Get-Content -Raw -LiteralPath $script:McpLastFile | ConvertFrom-Json } catch { return $null }
}

function Set-McpLast([string]$client) {
    if (-not $client) { $client = "$((Get-McpLast).client)" }
    $client = ($client -replace '[\x00-\x1f]', '').Trim()
    if ($client.Length -gt 60) { $client = $client.Substring(0, 60) }
    $json = ConvertTo-Json -InputObject ([ordered]@{ client = $client; at = [DateTimeOffset]::UtcNow.ToString('o') }) -Compress
    try { [System.IO.File]::WriteAllText($script:McpLastFile, $json, (New-Object System.Text.UTF8Encoding $false)) } catch { }
}

# What Settings > MCP shows. The key goes only to the page, which holds the
# dashboard's own token already.
function Get-McpView {
    $on = [bool](Get-AppSettings).mcp
    if ($on -and -not (Get-McpKey)) { New-McpKey }
    $last = Get-McpLast
    $url = "http://localhost:$Port/mcp"
    $connected = Get-McpConnected
    [ordered]@{
        on    = $on
        write = [bool](Get-AppSettings).mcpWrite
        url   = $url
        apps  = @(foreach ($k in $script:McpApps.Keys) { [ordered]@{ id = $k; name = $script:McpApps[$k]; connected = $connected[$k] -eq $url } })
        key   = $(if ($on) { Get-McpKey } else { '' })
        last  = $(if ($last.at) { [ordered]@{ client = "$($last.client)"; at = "$($last.at)" } } else { $null })
        tools = @(foreach ($t in $script:McpTools.Values) { [ordered]@{ title = $t.title; about = $t.about; readOnly = -not $t.write; opens = [bool]$t.opens } })
    }
}

# ---- protocol --------------------------------------------------------------
function Send-McpResult($ctx, $id, $result) {
    # Deeper than Send-Json goes: a tool's list of choices is 7 levels down.
    $json = ConvertTo-Json -InputObject ([ordered]@{ jsonrpc = '2.0'; id = $id; result = $result }) -Depth 12 -Compress
    Send-Bytes $ctx ([System.Text.Encoding]::UTF8.GetBytes($json)) 'application/json; charset=utf-8'
}

function Send-McpError($ctx, $id, [int]$code, [string]$msg, [int]$http = 200) {
    Send-Json $ctx ([ordered]@{ jsonrpc = '2.0'; id = $id; error = [ordered]@{ code = $code; message = $msg } }) $http
}

function Invoke-Mcp($ctx) {
    $req = $ctx.Request
    # Browsers send Origin; AI apps on this PC don't.
    if ($req.Headers['Origin']) { Send-Error $ctx 403 'Web pages cannot use this address.'; return }
    if (-not (Get-AppSettings).mcp) { Send-Error $ctx 403 'MCP is turned off. Turn it on in WPRack, Settings > MCP.'; return }
    $key = Get-McpKey
    if (-not $key -or $req.Headers['Authorization'] -cne "Bearer $key") { Send-Error $ctx 401 'Wrong or missing key. It is in config\mcp-key.txt.'; return }
    if ($req.HttpMethod -ne 'POST') {
        $ctx.Response.Headers['Allow'] = 'POST'
        Send-Error $ctx 405 'Only POST is supported.'
        return
    }

    try { $msg = Read-Body $req } catch { Send-McpError $ctx $null -32700 'The request is not valid JSON.' 400; return }
    if ($msg -isnot [System.Management.Automation.PSCustomObject] -or $msg.jsonrpc -ne '2.0' -or $msg.method -isnot [string]) {
        Send-McpError $ctx $null -32600 'Send one JSON-RPC 2.0 request.' 400
        return
    }
    # No id: a notification, which gets no answer.
    if (-not $msg.PSObject.Properties['id']) { Send-Bytes $ctx ([byte[]]@()) 'application/json' 202; return }
    $id = $msg.id

    switch -CaseSensitive ($msg.method) {
        'initialize' {
            $info = $msg.params.clientInfo
            Set-McpLast $(if ($info.title) { "$($info.title)" } else { "$($info.name)" })
            $want = "$($msg.params.protocolVersion)"
            Send-McpResult $ctx $id ([ordered]@{
                protocolVersion = $(if ($script:McpVersions -contains $want) { $want } else { $script:McpVersions[0] })
                capabilities    = @{ tools = @{} }
                serverInfo      = [ordered]@{ name = 'wprack'; version = (Get-McpAppVersion) }
                instructions    = 'WPRack runs WordPress sites on this PC for development. To find out why a site is broken, start with list_errors, then read_log and site_info. Before a risky change to a site, offer to back it up or to work on a clone.'
            })
            return
        }
        'ping'       { Send-McpResult $ctx $id @{}; return }
        'tools/list' { Send-McpResult $ctx $id @{ tools = @(Get-McpToolList) }; return }
        'tools/call' {
            $name = "$($msg.params.name)"
            if (-not $script:McpTools.Contains($name)) { Send-McpError $ctx $id -32602 "Unknown tool: $name"; return }
            Set-McpLast
            # A tool that fails answers normally with isError, so the AI can read why.
            $failed = $false
            try { $text = Invoke-McpTool $name $msg.params.arguments }
            catch { $failed = $true; $text = $_.Exception.Message }
            Send-McpResult $ctx $id ([ordered]@{ content = @(@{ type = 'text'; text = $text }); isError = $failed })
            return
        }
        default { Send-McpError $ctx $id -32601 "Unknown method: $($msg.method)"; return }
    }
}

function Get-McpAppVersion {
    $f = Join-Path $script:BASE 'VERSION'
    if (Test-Path -LiteralPath $f) { return "$(Get-Content -LiteralPath $f -TotalCount 1)".Trim() }
    return '0'
}
