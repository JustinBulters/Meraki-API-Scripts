# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki switch port configuration copy / backup / restore tool.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Copy            - copy the port configuration of a source switch to one or more target
                            switches (same organization, any network). Targets must have the same
                            port count as the source; switches with a different port count are
                            skipped with a warning (a different model with the same port count only
                            gives a warning). Options: all ports or a port range (e.g. "1-24,48"),
                            exclude port names and/or tags, skip the target's uplink ports and an
                            extra range you enter (e.g. SFP ports 25-28). Shows a preview of only the
                            ports/fields that actually differ, asks for confirmation, applies and
                            writes a change log CSV.
      [2] Save to JSON    - save a switch's full port configuration to a .json file (you are asked
                            for the path).
      [3] Restore JSON    - restore a saved .json port configuration to one or more switches (same
                            checks, preview, confirmation and change log as the copy).
      [Q] Quit

    Only settings accepted by PUT /devices/{serial}/switch/ports/{portId} are sent (a whitelist built
    from the API schema). Read-only values such as portId, linkNegotiationCapabilities, schedule,
    adaptivePolicyGroup, module and mirror are never sent. Only fields that differ between source and
    target are included in each request. Settings that only apply to a certain port type or access
    policy (voiceVlan, allowedVlans, MAC lists, ...) are only sent when that type applies.

    API endpoints used:
      GET /organizations                                          (list organizations)
      GET /organizations/{id}/switch/ports/bySwitch               (list switches and their networks)
      GET /devices/{serial}/switch/ports                          (full port configuration)
      GET /devices/{serial}/switch/ports/statuses                 (only to find uplink ports)
      PUT /devices/{serial}/switch/ports/{portId}                 (copy / restore only)

    Saved .json files hold full port configuration (possibly MAC allow lists): keep them private.
    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster: the target switches' port configurations (and uplink status) are read in parallel,
    and the port changes are applied in parallel (see -MaxParallel).

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-SwitchPortCopy.ps1

.EXAMPLE
    .\Meraki-SwitchPortCopy.ps1 -MaxParallel 4
#>
param(
    [ValidateRange(1, 10)][int]$MaxParallel = 6
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol       = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::DefaultConnectionLimit = 32     # 5.1 default is 2 per host
[Net.ServicePointManager]::Expect100Continue      = $false

$script:BaseUrl     = 'https://api.meraki.com/api/v1'
$script:Headers     = $null
$script:MaxParallel = $MaxParallel

#region ================= Helpers =================

function Invoke-Meraki {
    param(
        [ValidateSet('GET', 'PUT', 'POST')][string]$Method = 'GET',
        [string]$Path,
        [object]$Body,
        [switch]$AllPages,
        [hashtable]$Headers   # optional: use another API key (e.g. target org in a copy)
    )
    # Invoke-WebRequest draws its own progress bar, which makes it very slow on 5.1
    $ProgressPreference = 'SilentlyContinue'

    $useHeaders = if ($Headers) { $Headers } else { $script:Headers }
    $uri = if ($Path -like 'http*') { $Path } else { "$script:BaseUrl$Path" }
    $json = if ($null -ne $Body) { $Body | ConvertTo-Json -Depth 10 } else { $null }
    $results = New-Object System.Collections.Generic.List[object]
    # Shared pacer: every call, also from parallel workers, takes the next free time slot, so the script
    # as a whole stays just under Meraki's limit of ~10 calls/second per organization.
    if (-not $script:RateLimiter) {
        $script:RateLimiter = [hashtable]::Synchronized(@{ Next = [datetime]::UtcNow; IntervalMs = 110 })
    }
    $rl = $script:RateLimiter
    $pagesSeen = New-Object 'System.Collections.Generic.HashSet[string]'
    do {
        $attempt   = 0
        $redirects = 0
        while ($true) {
            # The API key is only ever sent over https to a Meraki host
            # (pagination links and redirects come from the response, so check every hop).
            $u = [uri]$uri
            if ($u.Scheme -ne 'https' -or $u.Host -notmatch '(^|\.)meraki\.(com|cn|ca)$') {
                throw "$Method refused: will not send the API key to $($u.Scheme)://$($u.Host)"
            }
            [System.Threading.Monitor]::Enter($rl.SyncRoot)
            try {
                $now  = [datetime]::UtcNow
                $slot = if ($rl.Next -gt $now) { $rl.Next } else { $now }
                $rl.Next = $slot.AddMilliseconds($rl.IntervalMs)
            } finally { [System.Threading.Monitor]::Exit($rl.SyncRoot) }
            $delay = ($slot - [datetime]::UtcNow).TotalMilliseconds
            if ($delay -gt 1) { Start-Sleep -Milliseconds ([int]$delay) }
            $params = @{
                Uri                = $uri
                Method             = $Method
                Headers            = $useHeaders
                UseBasicParsing    = $true
                MaximumRedirection = 0               # redirects are followed below, after the host check
                ErrorAction        = 'SilentlyContinue'  # 5.1 only returns a 3xx response this way
                ErrorVariable      = 'iwrError'
            }
            if ($null -ne $json) {
                $params.Body        = $json
                $params.ContentType = 'application/json'
            }
            $iwrError = $null
            $resp     = $null
            # HTTP 4xx/5xx are terminating errors; 3xx (5.1) is a non-terminating one with a response
            try { $resp = Invoke-WebRequest @params } catch { $iwrError = @($_) }

            $status   = $null
            $location = $null
            $detail   = $null
            $errMsg   = $null
            if ($resp -and -not $iwrError) {
                $status = [int]$resp.StatusCode
                if ($status -ge 300 -and $status -lt 400) { $location = [string]($resp.Headers['Location'] | Select-Object -First 1) }
            } else {
                $err = if ($iwrError) { $iwrError[0] } else { $null }
                $r = if ($err) { $err.Exception.Response } else { $null }
                if ($resp -and -not $r) { $status = [int]$resp.StatusCode }
                if ($r) { try { $status = [int]$r.StatusCode } catch {} }
                if ($status -ge 300 -and $status -lt 400) {
                    if ($resp) { $location = [string]($resp.Headers['Location'] | Select-Object -First 1) }
                    elseif ($r -is [System.Net.HttpWebResponse]) { $location = $r.Headers['Location'] }
                    elseif ($r -and $r.Headers.Location) { $location = [string]$r.Headers.Location }
                }
                if (-not $location) {
                    $detail = if ($err) { $err.ErrorDetails.Message } else { $null }
                    # Windows PowerShell 5.1: read Meraki's JSON error body from the response stream
                    if (-not $detail -and $r -is [System.Net.HttpWebResponse]) {
                        try {
                            $stream = $r.GetResponseStream()
                            if ($stream.CanSeek) { $stream.Position = 0 }
                            $detail = (New-Object System.IO.StreamReader($stream)).ReadToEnd()
                        } catch {}
                    }
                    $errMsg = if ($detail) { $detail } elseif ($err) { $err.Exception.Message } else { 'No response' }
                }
            }

            if ($location) {
                if (++$redirects -gt 5) { throw "$Method $uri failed: too many redirects" }
                $uri = ([uri]::new([uri]$uri, $location)).AbsoluteUri   # host is checked at the top of the loop
                continue
            }
            if ($status -eq 429 -and $attempt -lt 10) {
                $attempt++
                $retryAfter = 0.0
                try {
                    if ($r -is [System.Net.HttpWebResponse]) {
                        [void][double]::TryParse([string]$r.Headers['Retry-After'], [ref]$retryAfter)
                    } elseif ($r.Headers.RetryAfter -and $r.Headers.RetryAfter.Delta) {
                        $retryAfter = $r.Headers.RetryAfter.Delta.TotalSeconds
                    }
                } catch {}
                # Pause the shared pacer, so ALL workers wait (instead of each retrying on its own).
                # Wait Retry-After (usually 1 s); a call that keeps getting 429 backs off further (max 8 s).
                $wait = [math]::Max([math]::Max($retryAfter, 1), [math]::Min(8, [math]::Pow(2, $attempt - 2)))
                [System.Threading.Monitor]::Enter($rl.SyncRoot)
                try {
                    $resume = [datetime]::UtcNow.AddSeconds($wait)
                    if ($rl.Next -lt $resume) { $rl.Next = $resume }
                } finally { [System.Threading.Monitor]::Exit($rl.SyncRoot) }
                continue
            }
            if ($errMsg) { throw "$Method $uri failed ($status): $errMsg" }
            break
        }
        $data = $null
        if ($resp.Content) { $data = $resp.Content | ConvertFrom-Json }
        if (-not $AllPages) { return $data }
        foreach ($d in @($data)) { $results.Add($d) }

        [void]$pagesSeen.Add($uri)
        $uri = $null
        $link = ($resp.Headers['Link']) -join ','
        if ($link -match '<([^>]+)>;\s*rel="?next"?') { $uri = $Matches[1] }
        # Some endpoints (e.g. configurationChanges) keep returning a 'next' link to a page that was
        # already fetched: stop there instead of looping forever.
        if ($uri -and $pagesSeen.Contains($uri)) { $uri = $null }
    } while ($uri)
    return $results.ToArray()
}

function Invoke-MerakiParallel {
    <#
        Runs many Meraki calls concurrently in a runspace pool (works on 5.1 and 7+).
        Requests: objects/hashtables with Key, Path and optional Method, Body, AllPages.
        Returns a hashtable Key -> [pscustomobject]@{ Ok; Data; Error }.
    #>
    param(
        [object[]]$Requests,
        [hashtable]$Headers,
        [string]$Activity = 'Calling Meraki API'
    )
    $results = @{}
    if (-not $Requests -or $Requests.Count -eq 0) { return $results }

    $useHeaders = if ($Headers) { $Headers } else { $script:Headers }
    $def        = ${function:Invoke-Meraki}.ToString()
    $worker = {
        param($Def, $BaseUrl, $Headers, $Method, $Path, $Body, $AllPages, $RateLimiter)
        $ErrorActionPreference = 'Stop'
        $ProgressPreference    = 'SilentlyContinue'
        $script:BaseUrl     = $BaseUrl
        $script:Headers     = $Headers
        $script:RateLimiter = $RateLimiter   # the same pacer object as the main script, shared by all workers
        ${function:Invoke-Meraki} = [scriptblock]::Create($Def)
        try {
            [pscustomobject]@{ Ok = $true; Data = (Invoke-Meraki -Method $Method -Path $Path -Body $Body -AllPages:$AllPages); Error = $null }
        } catch {
            [pscustomobject]@{ Ok = $false; Data = $null; Error = "$_" }
        }
    }

    if (-not $script:RateLimiter) {
        $script:RateLimiter = [hashtable]::Synchronized(@{ Next = [datetime]::UtcNow; IntervalMs = 110 })
    }
    $maxParallel = if ($script:MaxParallel) { $script:MaxParallel } else { 6 }
    $pool = [runspacefactory]::CreateRunspacePool(1, [math]::Max(1, [math]::Min($maxParallel, $Requests.Count)))
    $pool.Open()
    $jobs = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($req in $Requests) {
            $method = if ($req.Method) { $req.Method } else { 'GET' }
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($worker).AddArgument($def).AddArgument($script:BaseUrl).AddArgument($useHeaders).
                AddArgument($method).AddArgument($req.Path).AddArgument($req.Body).AddArgument([bool]$req.AllPages).AddArgument($script:RateLimiter)
            $jobs.Add([pscustomobject]@{ Key = $req.Key; PS = $ps; Handle = $ps.BeginInvoke() })
        }

        $total = $jobs.Count
        $done  = 0
        foreach ($j in $jobs) {
            $out = $j.PS.EndInvoke($j.Handle)
            $results[$j.Key] = if ($out -and $out.Count -gt 0) { $out[0] } else {
                $err = if ($j.PS.Streams.Error.Count) { "$($j.PS.Streams.Error[0])" } else { 'No result' }
                [pscustomobject]@{ Ok = $false; Data = $null; Error = $err }
            }
            $j.PS.Dispose()
            $j.PS = $null
            $done++
            if ($done -eq $total -or $done % 5 -eq 0) {
                Write-Progress -Activity $Activity -Status "$done / $total" -PercentComplete (100 * $done / $total)
            }
        }
    } finally {
        foreach ($j in $jobs) { if ($j.PS) { try { $j.PS.Stop(); $j.PS.Dispose() } catch {} } }
        $pool.Close()
        $pool.Dispose()
        Write-Progress -Activity $Activity -Completed
    }
    return $results
}

function ConvertTo-SafeCsvRow {
    # Guards CSV exports against formula injection: a text value starting with = + - @ TAB or CR
    # (e.g. a device named '=HYPERLINK(...)') gets a leading ' so Excel shows it as text.
    # Use: $rows | ConvertTo-SafeCsvRow | Export-Csv ...
    param([Parameter(ValueFromPipeline = $true)][object]$InputObject)
    process {
        if ($null -eq $InputObject) { return }
        $o = [ordered]@{}
        foreach ($p in $InputObject.PSObject.Properties) {
            $v = $p.Value
            if ($v -is [string] -and $v -match '^[=+\-@\t\r]' -and $v -notmatch '^-?\d+([.,]\d+)?$') { $v = "'" + $v }
            $o[$p.Name] = $v
        }
        [pscustomobject]$o
    }
}

function Select-FromMenu {
    param([object[]]$Items, [scriptblock]$Label, [string]$Title, [switch]$AllowBack)
    Write-Host "`n$Title" -ForegroundColor Cyan
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), (& $Label $Items[$i]))
    }
    if ($AllowBack) { Write-Host '  [B] Back' }
    while ($true) {
        $choice = Read-Host "Choose 1-$($Items.Count)$(if ($AllowBack) { ' or B' })"
        if ($AllowBack -and $choice -match '^[bB]$') { return $null }
        $n = 0
        if ([int]::TryParse($choice, [ref]$n) -and $n -ge 1 -and $n -le $Items.Count) {
            return $Items[$n - 1]
        }
        Write-Host 'Invalid choice.' -ForegroundColor Yellow
    }
}

function Read-YesNo([string]$Question, [bool]$Default = $false) {
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    $a = Read-Host "$Question $hint"
    if ([string]::IsNullOrWhiteSpace($a)) { return $Default }
    return $a -match '^[yYjJ]'
}

function Select-MultipleFromMenu {
    # Returns one or more items. Input: "1", "1,3,5", "2-4" or "A" for all. "B" = back ($null).
    param([object[]]$Items, [scriptblock]$Label, [string]$Title)
    Write-Host "`n$Title" -ForegroundColor Cyan
    for ($i = 0; $i -lt $Items.Count; $i++) {
        Write-Host ("  [{0}] {1}" -f ($i + 1), (& $Label $Items[$i]))
    }
    Write-Host '  [A] All    [B] Back'
    while ($true) {
        $choice = Read-Host 'Choose e.g. 1  or  1,3,5  or  2-4  or  A'
        if ($choice -match '^[bB]$') { return $null }
        if ($choice -match '^[aA]$') { return $Items }
        $idx = @()
        $valid = $true
        foreach ($part in ($choice -split ',')) {
            $part = $part.Trim()
            if ($part -match '^(\d+)-(\d+)$') { $idx += [int]$Matches[1]..[int]$Matches[2] }
            elseif ($part -match '^\d+$')     { $idx += [int]$part }
            else { $valid = $false }
        }
        $idx = @($idx | Sort-Object -Unique)
        if ($valid -and $idx.Count -gt 0 -and -not ($idx | Where-Object { $_ -lt 1 -or $_ -gt $Items.Count })) {
            return @($idx | ForEach-Object { $Items[$_ - 1] })
        }
        Write-Host 'Invalid choice.' -ForegroundColor Yellow
    }
}

function New-MerakiSession([string]$Prompt) {
    # Asks for an API key, validates it and returns @{ Headers; Orgs }, or $null if the user gives up.
    while ($true) {
        $sec = Read-Host -Prompt $Prompt -AsSecureString
        $key = (New-Object System.Net.NetworkCredential('', $sec)).Password
        if ([string]::IsNullOrWhiteSpace($key)) { continue }

        $key = $key.Trim()
        # Meraki redirects api.meraki.com to an org-specific shard. PowerShell drops the
        # Authorization header on redirects, so also send the Meraki-specific header,
        # which survives the redirect.
        $headers = @{
            'Authorization'          = "Bearer $key"
            'X-Cisco-Meraki-API-Key' = $key
            'Accept'                 = 'application/json'
        }
        try {
            $orgs = @(Invoke-Meraki -Path '/organizations' -Headers $headers)
            Write-Host "API key OK - access to $($orgs.Count) organization(s)." -ForegroundColor Green
            return [pscustomobject]@{ Headers = $headers; Orgs = $orgs }
        } catch {
            Write-Host "API key rejected: $_" -ForegroundColor Red
            if (-not (Read-YesNo 'Try again?' $true)) { return $null }
        }
    }
}

function Connect-Meraki {
    $session = New-MerakiSession 'Enter Meraki Dashboard API key'
    if (-not $session) { exit 1 }
    $script:Headers = $session.Headers
    return $session.Orgs
}

#endregion

#region ================= Data collection =================

function Get-SafeName([string]$Text) { return ($Text -replace '[^A-Za-z0-9_-]', '_') }

function Expand-Items([object]$Raw) {
    $out = @()
    foreach ($r in @($Raw)) {
        if ($null -eq $r) { continue }
        if ($r.PSObject.Properties['items']) { $out += @($r.items) } else { $out += $r }
    }
    return $out
}

function Get-OrgSwitches([string]$OrgId) {
    # One entry per switch: name, serial, mac, network {name,id}, model, ports[]
    $raw = Invoke-Meraki -Path "/organizations/$OrgId/switch/ports/bySwitch?perPage=50" -AllPages
    return @(Expand-Items $raw)
}

function Get-DevicePorts([string]$Serial) {
    return @(Invoke-Meraki -Path "/devices/$Serial/switch/ports")
}

function Test-PortInSpec([string]$PortId, [string]$Spec) {
    # Spec like "1-24,48". Numeric ranges match numeric port ids; other tokens must match exactly.
    foreach ($part in ($Spec -split ',')) {
        $part = $part.Trim()
        if (-not $part) { continue }
        if ($part -match '^(\d+)\s*-\s*(\d+)$') {
            $lo = [int]$Matches[1]; $hi = [int]$Matches[2]
            $n = 0
            if ([int]::TryParse($PortId, [ref]$n) -and $n -ge $lo -and $n -le $hi) { return $true }
        } elseif ($part -eq $PortId) { return $true }
    }
    return $false
}

#endregion

#region ================= Port body building / diff =================

# Fields accepted by PUT /devices/{serial}/switch/ports/{portId} (per the API schema).
$script:PutFields = @(
    'name', 'tags', 'enabled', 'poeEnabled', 'perpetualPoe', 'fastPoe', 'type', 'vlan', 'voiceVlan',
    'allowedVlans', 'isolationEnabled', 'rstpEnabled', 'stpGuard', 'stpPortFastTrunk', 'linkNegotiation',
    'portScheduleId', 'udld', 'accessPolicyType', 'accessPolicyNumber', 'macAllowList', 'macWhitelistLimit',
    'stickyMacAllowList', 'stickyMacAllowListLimit', 'stormControlEnabled', 'adaptivePolicyGroupId',
    'peerSgtCapable', 'flexibleStackingEnabled', 'daiTrusted', 'profile', 'dot3az', 'highSpeed'
)

function ConvertTo-PortBody([object]$Port, [bool]$ExcludeName, [bool]$ExcludeTags) {
    # Builds a PUT-ready body from a port (GET result or saved JSON), keeping only writable fields
    # and only those that make sense for the port type / access policy.
    $b = [ordered]@{}
    $type   = $Port.type
    $policy = $Port.accessPolicyType
    foreach ($f in $script:PutFields) {
        if (-not $Port.PSObject.Properties[$f]) { continue }
        $v = $Port.$f
        if ($f -eq 'name' -and $ExcludeName) { continue }
        if ($f -eq 'tags' -and $ExcludeTags) { continue }
        switch ($f) {
            { $_ -in 'perpetualPoe', 'fastPoe', 'dot3az', 'highSpeed' } {
                if ($null -ne $v -and $v.PSObject.Properties['enabled']) { $b[$f] = [ordered]@{ enabled = [bool]$v.enabled } }
            }
            'tags'         { $b[$f] = [string[]]@($v | Where-Object { $_ }) }
            'voiceVlan'    { if ($type -eq 'access' -and $null -ne $v) { $b[$f] = $v } }
            'allowedVlans' { if ($type -eq 'trunk' -and $null -ne $v) { $b[$f] = $v } }
            'peerSgtCapable' { if ($type -eq 'trunk' -and $null -ne $v) { $b[$f] = $v } }
            'accessPolicyType' { if ($type -eq 'access' -and $null -ne $v) { $b[$f] = $v } }
            'accessPolicyNumber' { if ($type -eq 'access' -and $policy -eq 'Custom access policy' -and $null -ne $v) { $b[$f] = $v } }
            'macAllowList' { if ($type -eq 'access' -and $policy -eq 'MAC allow list' -and $null -ne $v) { $b[$f] = [string[]]@($v) } }
            'macWhitelistLimit' { if ($type -eq 'access' -and $policy -eq 'MAC allow list' -and $null -ne $v) { $b[$f] = $v } }
            'stickyMacAllowList' { if ($type -eq 'access' -and $policy -eq 'Sticky MAC allow list' -and $null -ne $v) { $b[$f] = [string[]]@($v) } }
            'stickyMacAllowListLimit' { if ($type -eq 'access' -and $policy -eq 'Sticky MAC allow list' -and $null -ne $v) { $b[$f] = $v } }
            'udld'         { if ($v -in 'Alert only', 'Enforce') { $b[$f] = $v } }   # responses can also say Disabled / N/A: not writable
            'profile' {
                if ($null -ne $v) {
                    if ($v.enabled -eq $true -and $v.id) { $b[$f] = [ordered]@{ enabled = $true; id = $v.id } }
                    else { $b[$f] = [ordered]@{ enabled = $false } }
                }
            }
            { $_ -in 'portScheduleId', 'adaptivePolicyGroupId' } { $b[$f] = $v }   # nullable: null clears
            default        { if ($null -ne $v) { $b[$f] = $v } }
        }
    }
    return $b
}

function Get-Canon([object]$Value) {
    # Canonical text of a value for comparison and display
    if ($null -eq $Value) { return '' }
    if ($Value -is [System.Array]) { return ((@($Value) | Sort-Object) -join ';') }
    if ($Value -is [System.Collections.IDictionary] -or $Value -is [pscustomobject]) {
        return (ConvertTo-Json -InputObject $Value -Compress -Depth 5)
    }
    return "$Value"
}

#endregion

#region ================= Shared: apply =================

function Invoke-PortPlan([object]$Org, [object[]]$Plan, [string]$LogTopic) {
    # $Plan rows: Network, Switch, Serial, PortId, Field, Old, New, Value, Result
    $Plan | Sort-Object Switch, @{ Expression = { $n = 0; if ([int]::TryParse($_.PortId, [ref]$n)) { $n } else { 9999 } } }, Field |
        Format-Table Switch, PortId, Field, @{n = 'Old'; e = { $_.Old } }, @{n = 'New'; e = { $_.New } } -AutoSize | Out-Host

    $groups = @($Plan | Group-Object { "$($_.Serial)|$($_.PortId)" })
    Write-Host ("{0} field change(s) on {1} port(s) on {2} switch(es)." -f $Plan.Count, $groups.Count,
        @($Plan | Select-Object -ExpandProperty Serial -Unique).Count) -ForegroundColor Cyan

    if (-not (Read-YesNo 'Apply these changes?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    $reqs = foreach ($g in $groups) {
        $first = $g.Group[0]
        $body = @{}
        foreach ($row in $g.Group) { $body[$row.Field] = $row.Value }
        @{ Key = "$($first.Serial)|$($first.PortId)"; Method = 'PUT'
           Path = "/devices/$($first.Serial)/switch/ports/$($first.PortId)"; Body = $body }
    }
    $res = Invoke-MerakiParallel -Activity 'Updating switch ports' -Requests @($reqs)
    foreach ($g in $groups) {
        $first = $g.Group[0]
        $r = $res["$($first.Serial)|$($first.PortId)"]
        $result = 'OK'
        if (-not ($r -and $r.Ok)) {
            $err = if ($r) { $r.Error } else { 'No result' }
            $result = "FAILED: $err"
            Write-Warning "$($first.Switch) port $($first.PortId): $err"
        }
        foreach ($row in $g.Group) { $row.Result = $result }
    }

    $stamp     = Get-Date
    $okPorts   = @($groups | Where-Object { $_.Group[0].Result -eq 'OK' }).Count
    $failPorts = $groups.Count - $okPorts
    Write-Host "`nDone. Ports changed: $okPorts   Failed: $failPorts" -ForegroundColor $(if ($failPorts) { 'Yellow' } else { 'Green' })

    $log = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $LogTopic, (Get-SafeName $Org.name), $stamp)
    $Plan | Select-Object @{n = 'Timestamp'; e = { $stamp.ToString('s') } },
        @{n = 'Org'; e = { $Org.name } },
        @{n = 'Target'; e = { "$($_.Network) / $($_.Switch) ($($_.Serial))" } },
        @{n = 'Item'; e = { "port $($_.PortId) $($_.Field)" } },
        @{n = 'OldValue'; e = { $_.Old } }, @{n = 'NewValue'; e = { $_.New } }, Result |
        ConvertTo-SafeCsvRow | Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Change log written to $log" -ForegroundColor Green
}

#endregion

#region ================= Selection helpers =================

function Select-SourceSwitch([object[]]$Switches) {
    $nets = @($Switches | ForEach-Object { $_.network } | Sort-Object id -Unique | Sort-Object name)
    $net = Select-FromMenu -Items $nets -Title 'SOURCE network' -Label { param($n) $n.name } -AllowBack
    if (-not $net) { return $null }
    $list = @($Switches | Where-Object { $_.network.id -eq $net.id } | Sort-Object name)
    return (Select-FromMenu -Items $list -Title "SOURCE switch in '$($net.name)'" -AllowBack `
        -Label { param($s) "$($s.name)  [$($s.model), $(@($s.ports).Count) ports, $($s.serial)]" })
}

function Select-TargetSwitches([object[]]$Switches, [string]$ExcludeSerial) {
    $pool = @($Switches | Where-Object { $_.serial -ne $ExcludeSerial })
    if (-not $pool) { Write-Host 'No other switches in the organization.' -ForegroundColor Yellow; return $null }
    $nets = @($pool | ForEach-Object { $_.network } | Sort-Object id -Unique | Sort-Object name)
    $selNets = Select-MultipleFromMenu -Items $nets -Title 'TARGET network(s)' -Label { param($n) $n.name }
    if (-not $selNets) { return $null }
    $ids = @($selNets | ForEach-Object { $_.id })
    $list = @($pool | Where-Object { $ids -contains $_.network.id } | Sort-Object { $_.network.name }, name)
    return (Select-MultipleFromMenu -Items $list -Title 'TARGET switch(es)' `
        -Label { param($s) "$($s.network.name) / $($s.name)  [$($s.model), $(@($s.ports).Count) ports, $($s.serial)]" })
}

#endregion

#region ================= Sync engine (copy and restore) =================

function Invoke-PortSync([object]$Org, [string]$SrcLabel, [string]$SrcModel, [object[]]$SrcPorts,
                         [object[]]$Targets, [string]$LogTopic) {
    # ---- Options ----
    $range = $null
    if (-not (Read-YesNo 'Include ALL ports in the copy? (No = enter a port range; you confirm before anything changes)' $true)) {
        $range = Read-Host 'Port range, e.g. 1-24,48'
        if ([string]::IsNullOrWhiteSpace($range)) { return }
    }
    $excName = Read-YesNo 'Exclude port NAMES (keep the target names)?'
    $excTags = Read-YesNo 'Exclude port TAGS (keep the target tags)?'
    $skipUplink = Read-YesNo "Skip uplink/SFP ports? (the target's current uplink is skipped automatically)"
    $skipRange = $null
    if ($skipUplink) {
        $skipRange = Read-Host 'Also skip these ports, e.g. SFP ports 25-28 (Enter for none)'
    }

    # ---- Read all targets in parallel (full port config per switch) ----
    $portRes = Invoke-MerakiParallel -Activity 'Reading target ports' -Requests @(
        $Targets | ForEach-Object { @{ Key = $_.serial; Path = "/devices/$($_.serial)/switch/ports" } })
    # Uplink status only for targets that can be compared (same port count)
    $uplinkBySerial = @{}
    if ($skipUplink) {
        $need = @($Targets | Where-Object {
            $r = $portRes[$_.serial]; $r -and $r.Ok -and @($r.Data).Count -eq $SrcPorts.Count })
        $upRes = Invoke-MerakiParallel -Activity 'Reading uplink status' -Requests @(
            $need | ForEach-Object { @{ Key = $_.serial; Path = "/devices/$($_.serial)/switch/ports/statuses" } })
        foreach ($t in $need) {
            $u = $upRes[$t.serial]
            if ($u -and $u.Ok) {
                $uplinkBySerial[$t.serial] = @(@($u.Data) | Where-Object { $_ -and $_.isUplink } | ForEach-Object { "$($_.portId)" })
            } else {
                Write-Warning "Could not read uplink status of $($t.serial): $(if ($u) { $u.Error } else { 'No result' })"
            }
        }
    }

    # ---- Plan ----
    $plan = New-Object System.Collections.Generic.List[object]
    $overview = @()
    foreach ($t in $Targets) {
        $row = [pscustomobject]@{ Network = $t.network.name; Switch = $t.name; Model = $t.model; Ports = 0; Result = '' }
        $overview += $row
        $pr = $portRes[$t.serial]
        if (-not ($pr -and $pr.Ok)) {
            $row.Result = "Skipped: cannot read ports ($(if ($pr) { $pr.Error } else { 'No result' }))"; continue
        }
        $tgtPorts = @($pr.Data)
        $row.Ports = $tgtPorts.Count

        if ($tgtPorts.Count -ne $SrcPorts.Count) {
            $row.Result = "Skipped: port count differs (source $($SrcPorts.Count), target $($tgtPorts.Count))"
            Write-Warning "$($t.name): $($row.Result)"
            continue
        }
        if ($SrcModel -and $t.model -ne $SrcModel) {
            Write-Warning "$($t.name): model $($t.model) differs from source model $SrcModel (same port count) - check the preview carefully."
        }

        $skip = @()
        if ($skipUplink -and $uplinkBySerial.ContainsKey($t.serial)) { $skip = @($uplinkBySerial[$t.serial]) }
        $tgtById = @{}
        foreach ($p in $tgtPorts) { $tgtById["$($p.portId)"] = $p }

        $changedPorts = 0
        foreach ($sp in $SrcPorts) {
            $pid2 = "$($sp.portId)"
            if ($range -and -not (Test-PortInSpec $pid2 $range)) { continue }
            if ($skip -contains $pid2) { continue }
            if ($skipRange -and (Test-PortInSpec $pid2 $skipRange)) { continue }
            $tp = $tgtById[$pid2]
            if (-not $tp) { continue }

            $srcBody = ConvertTo-PortBody $sp $excName $excTags
            $tgtBody = ConvertTo-PortBody $tp $excName $excTags
            $any = $false
            foreach ($k in $srcBody.Keys) {
                $new = Get-Canon $srcBody[$k]
                $old = if ($tgtBody.Contains($k)) { Get-Canon $tgtBody[$k] } else { '' }
                if ($tgtBody.Contains($k) -and $old -ceq $new) { continue }
                if (-not $tgtBody.Contains($k) -and $new -eq '') { continue }
                $plan.Add([pscustomobject]@{
                    Network = $t.network.name; Switch = $t.name; Serial = $t.serial; PortId = $pid2
                    Field = $k; Old = $old; New = $new; Value = $srcBody[$k]; Result = ''
                })
                $any = $true
            }
            if ($any) { $changedPorts++ }
        }
        $row.Result = if ($changedPorts) { "$changedPorts port(s) differ" } else { 'Already identical' }
    }

    Write-Host "`nSource: $SrcLabel" -ForegroundColor Cyan
    $overview | Format-Table Network, Switch, Model, Ports, Result -AutoSize | Out-Host
    if ($plan.Count -eq 0) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    Invoke-PortPlan $Org $plan.ToArray() $LogTopic
}

#endregion

#region ================= [1] Copy =================

function Invoke-Copy([object]$Org) {
    Write-Host 'Reading switches...' -ForegroundColor DarkGray
    $switches = Get-OrgSwitches $Org.id
    if (-not $switches) { Write-Host 'No switches found.' -ForegroundColor Yellow; return }

    $src = Select-SourceSwitch $switches
    if (-not $src) { return }
    $targets = Select-TargetSwitches $switches $src.serial
    if (-not $targets) { return }

    Write-Host "Reading source configuration of '$($src.name)'..." -ForegroundColor DarkGray
    $srcPorts = Get-DevicePorts $src.serial
    Invoke-PortSync $Org "$($src.network.name) / $($src.name) ($($src.serial))" $src.model $srcPorts $targets 'SwitchPortCopy'
}

#endregion

#region ================= [2] Save to JSON =================

function Save-PortsToJson([object]$Org) {
    Write-Host 'Reading switches...' -ForegroundColor DarkGray
    $switches = Get-OrgSwitches $Org.id
    if (-not $switches) { Write-Host 'No switches found.' -ForegroundColor Yellow; return }
    $src = Select-SourceSwitch $switches
    if (-not $src) { return }

    $default = "SwitchPorts_{0}_{1:yyyyMMdd-HHmmss}.json" -f (Get-SafeName $src.name), (Get-Date)
    $path = (Read-Host "Path of the .json file to write (Enter = $default in the current folder)").Trim().Trim('"')
    if (-not $path) { $path = $default }
    if (-not [System.IO.Path]::IsPathRooted($path)) { $path = Join-Path (Get-Location) $path }
    if ((Test-Path -LiteralPath $path) -and -not (Read-YesNo "$path exists. Overwrite?")) { return }

    $ports = Get-DevicePorts $src.serial
    $doc = [ordered]@{
        schema   = 'meraki-switch-ports-v1'
        savedAt  = (Get-Date).ToString('s')
        org      = $Org.name
        network  = $src.network.name
        switch   = $src.name
        serial   = $src.serial
        model    = $src.model
        ports    = $ports
    }
    ConvertTo-Json -InputObject $doc -Depth 10 | Set-Content -LiteralPath $path -Encoding UTF8
    Write-Host "Saved $($ports.Count) ports of '$($src.name)' to $path" -ForegroundColor Green
}

#endregion

#region ================= [3] Restore from JSON =================

function Restore-PortsFromJson([object]$Org) {
    $path = (Read-Host 'Path of the .json file, Enter to cancel').Trim().Trim('"')
    if (-not $path) { return }
    if (-not (Test-Path -LiteralPath $path)) { Write-Host 'File not found.' -ForegroundColor Red; return }
    $doc = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if ($doc.schema -ne 'meraki-switch-ports-v1' -or -not $doc.ports) {
        Write-Host 'This is not a file written by option [2].' -ForegroundColor Red; return
    }
    $ports = @($doc.ports)
    $label = "JSON $path (switch '$($doc.switch)', model $($doc.model), saved $($doc.savedAt))"
    Write-Host $label -ForegroundColor Cyan
    Write-Host "Contains $($ports.Count) ports." -ForegroundColor DarkGray

    Write-Host 'Reading switches...' -ForegroundColor DarkGray
    $switches = Get-OrgSwitches $Org.id
    if (-not $switches) { Write-Host 'No switches found.' -ForegroundColor Yellow; return }
    $targets = Select-TargetSwitches $switches ''
    if (-not $targets) { return }

    Invoke-PortSync $Org $label $doc.model $ports $targets 'SwitchPortRestore'
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Switch Port Copy'            -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$org = if ($orgs.Count -eq 1) { $orgs[0] } else {
    Select-FromMenu -Items $orgs -Title 'Select organization' -Label { param($o) "$($o.name)  ($($o.id))" }
}
Write-Host "Organization: $($org.name)" -ForegroundColor Green

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Organization: $($org.name)"
    Write-Host '  [1] Copy         - copy port configuration from one switch to other switches'
    Write-Host '  [2] Save to JSON - save a switch''s port configuration to a .json file (read-only)'
    Write-Host '  [3] Restore JSON - restore a saved .json port configuration to switches'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Invoke-Copy $org }
            '^2$'    { Save-PortsToJson $org }
            '^3$'    { Restore-PortsFromJson $org }
            '^[oO]$' {
                if ($orgs.Count -gt 1) {
                    $org = Select-FromMenu -Items $orgs -Title 'Select organization' -Label { param($o) "$($o.name)  ($($o.id))" }
                }
            }
            '^[qQ]$' { $script:Headers = $null; Write-Host 'Bye.'; return }
            default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $_" -ForegroundColor Red
    }
}
} finally {
    $script:Headers = $null   # clear the API key on quit, error or Ctrl+C
}

#endregion
