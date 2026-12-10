# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki switch port tool: report, bulk edit, and bulk edit from CSV.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Report         - all switch ports of the organization with configuration and live status
                           (read-only, GET requests only). Exports a CSV that can be edited and
                           re-imported with option [3].
      [2] Bulk edit      - pick a network, one or more switches, select ports (range such as
                           "1-24,48", by port tag, by current VLAN, or all) and choose what to change:
                           access VLAN, voice VLAN, trunk native VLAN, trunk allowed VLANs, PoE on/off,
                           enabled on/off, port name, add tags. Shows a preview of old -> new per port,
                           asks for confirmation, applies and writes a change log CSV.
      [3] Edit from CSV  - edit the CSV exported by [1] (Name, Enabled, Type, Vlan, VoiceVlan,
                           AllowedVlans, PoeEnabled, Tags) and import it again. Only fields that differ
                           from the current configuration are sent. Preview + confirmation + change log.
      [Q] Quit

    API endpoints used:
      GET /organizations                                          (list organizations)
      GET /organizations/{id}/switch/ports/bySwitch               (port configuration, paged)
      GET /organizations/{id}/switch/ports/statuses/bySwitch      (live status/speed/duplex, paged)
      GET /devices/{serial}/switch/ports/statuses                 (only for CDP/LLDP neighbors, or as a
                                                                   fallback when the org-wide status call fails)
      PUT /devices/{serial}/switch/ports/{portId}                 (options [2] and [3] only)

    Notes:
      - The org-wide status endpoint does not return CDP/LLDP neighbors. The report asks whether to
        fetch them (one extra request per switch).
      - Status/speed/duplex/neighbor are only shown in the report; they are ignored on CSV import.
      - In a CSV import a blank Vlan/VoiceVlan/AllowedVlans/Enabled/PoeEnabled/Type cell means "no
        change"; a blank Name/Tags cell means "clear". Type the word null in VoiceVlan to clear it.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster: per-switch port status (neighbors / fallback) is read in parallel and the port
    changes are applied in parallel (see -MaxParallel).

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-SwitchPortTool.ps1

.EXAMPLE
    .\Meraki-SwitchPortTool.ps1 -MaxParallel 4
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
    # Paged endpoints return either a bare array or {items, meta} per page: flatten both.
    $out = @()
    foreach ($r in @($Raw)) {
        if ($null -eq $r) { continue }
        if ($r.PSObject.Properties['items']) { $out += @($r.items) } else { $out += $r }
    }
    return $out
}

function Format-Val([object]$Value) {
    if ($null -eq $Value) { return '' }
    if ($Value -is [System.Array]) { return (@($Value) -join ';') }
    return "$Value"
}

function Get-OrgSwitches([string]$OrgId) {
    # One entry per switch: name, serial, mac, network {name,id}, model, ports[]
    $raw = Invoke-Meraki -Path "/organizations/$OrgId/switch/ports/bySwitch?perPage=50" -AllPages
    return @(Expand-Items $raw)
}

function Get-OrgPortStatusMap([string]$OrgId) {
    # Key "serial|portId" -> status object. Returns $null when the org-wide call fails.
    $map = @{}
    try {
        $raw = Invoke-Meraki -Path "/organizations/$OrgId/switch/ports/statuses/bySwitch?perPage=20" -AllPages
        foreach ($sw in (Expand-Items $raw)) {
            foreach ($p in @($sw.ports)) { $map["$($sw.serial)|$($p.portId)"] = $p }
        }
        return $map
    } catch {
        Write-Warning "Org-wide port status not available, falling back to per-switch status: $_"
        return $null
    }
}

function Get-NeighborText([object]$Status) {
    if (-not $Status) { return '' }
    $parts = @()
    if ($Status.lldp) {
        $n = $Status.lldp.systemName
        if (-not $n) { $n = $Status.lldp.chassisId }
        if ($n) { $parts += "LLDP: $n $($Status.lldp.portId)".Trim() }
    }
    if ($Status.cdp) {
        $n = $Status.cdp.systemName
        if (-not $n) { $n = $Status.cdp.deviceId }
        if ($n) { $parts += "CDP: $n $($Status.cdp.portId)".Trim() }
    }
    return ($parts -join ' | ')
}

#endregion

#region ================= [1] Report =================

function Get-PortReportRows([object]$Org, [bool]$WithNeighbors) {
    $switches = Get-OrgSwitches $Org.id
    if (-not $switches) { Write-Host "No switches with ports in '$($Org.name)'." -ForegroundColor Yellow; return @() }

    $statusMap = $null
    if (-not $WithNeighbors) { $statusMap = Get-OrgPortStatusMap $Org.id }
    if ($null -eq $statusMap) {
        # Per-switch statuses (gives neighbors too)
        $statusMap = @{}
        $stRes = Invoke-MerakiParallel -Activity 'Reading port status' -Requests @(
            $switches | ForEach-Object { @{ Key = $_.serial; Path = "/devices/$($_.serial)/switch/ports/statuses" } })
        foreach ($sw in $switches) {
            $r = $stRes[$sw.serial]
            if ($r -and $r.Ok) {
                foreach ($p in @($r.Data)) { if ($p) { $statusMap["$($sw.serial)|$($p.portId)"] = $p } }
            } else {
                Write-Warning "Port status for $($sw.serial): $(if ($r) { $r.Error } else { 'No result' })"
            }
        }
    }

    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($sw in $switches) {
        foreach ($p in @($sw.ports)) {
            $st = $statusMap["$($sw.serial)|$($p.portId)"]
            $rows.Add([pscustomobject]@{
                Org              = $Org.name
                Network          = $sw.network.name
                Switch           = $sw.name
                Serial           = $sw.serial
                Model            = $sw.model
                PortId           = $p.portId
                Name             = $p.name
                Enabled          = $p.enabled
                Type             = $p.type
                Vlan             = $p.vlan
                VoiceVlan        = $p.voiceVlan
                AllowedVlans     = $p.allowedVlans
                PoeEnabled       = $p.poeEnabled
                Tags             = (Format-Val $p.tags)
                AccessPolicyType = $p.accessPolicyType
                Status           = if ($st) { $st.status } else { '' }
                Speed            = if ($st) { $st.speed } else { '' }
                Duplex           = if ($st) { $st.duplex } else { '' }
                Neighbor         = (Get-NeighborText $st)
            })
        }
    }
    return $rows.ToArray()
}

function Show-PortReport([object[]]$Orgs, [object]$CurrentOrg) {
    $targetOrgs = @($CurrentOrg)
    if ($Orgs.Count -gt 1 -and (Read-YesNo 'Report on ALL organizations of this key?')) { $targetOrgs = $Orgs }

    $withNeighbors = Read-YesNo 'Include CDP/LLDP neighbors? (one extra request per switch, slower)'

    $report = @()
    foreach ($o in $targetOrgs) {
        Write-Host "Reading switch ports of '$($o.name)'..." -ForegroundColor DarkGray
        try { $report += @(Get-PortReportRows $o $withNeighbors) }
        catch { Write-Host "Error in '$($o.name)': $_" -ForegroundColor Red }
    }
    if (-not $report) { return }

    $report | Format-Table Network, Switch, PortId, Name, Enabled, Type, Vlan, VoiceVlan, PoeEnabled, Status, Speed, Neighbor -AutoSize | Out-Host

    Write-Host 'Summary per switch' -ForegroundColor Cyan
    $report | Group-Object Serial | ForEach-Object {
        $g = @($_.Group)
        [pscustomobject]@{
            Switch    = $g[0].Switch
            Model     = $g[0].Model
            Ports     = $g.Count
            Connected = @($g | Where-Object Status -eq 'Connected').Count
            Disabled  = @($g | Where-Object { $_.Enabled -eq $false }).Count
            Trunks    = @($g | Where-Object Type -eq 'trunk').Count
        }
    } | Sort-Object Switch | Format-Table -AutoSize | Out-Host

    if (Read-YesNo 'Export this report to CSV?' $true) {
        $orgPart = if ($targetOrgs.Count -gt 1) { 'AllOrgs' } else { Get-SafeName $targetOrgs[0].name }
        $path = Join-Path (Get-Location) ("SwitchPorts_{0}_{1:yyyyMMdd-HHmmss}.csv" -f $orgPart, (Get-Date))
        $report | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
        Write-Host 'Tip: edit Name/Enabled/Type/Vlan/VoiceVlan/AllowedVlans/PoeEnabled/Tags and re-import with option [3].' -ForegroundColor DarkGray
    }
}

#endregion

#region ================= Shared: plan + apply =================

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

    $stamp  = Get-Date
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

#region ================= [2] Bulk edit =================

function Read-Vlan([string]$Prompt, [bool]$AllowNone) {
    while ($true) {
        $v = (Read-Host $Prompt).Trim()
        if ($AllowNone -and $v -match '^(none|null|-)$') { return [pscustomobject]@{ Value = $null } }
        $n = 0
        if ([int]::TryParse($v, [ref]$n) -and $n -ge 1 -and $n -le 4094) { return [pscustomobject]@{ Value = $n } }
        Write-Host 'Enter a VLAN id 1-4094.' -ForegroundColor Yellow
    }
}

function Invoke-BulkEdit([object]$Org) {
    Write-Host 'Reading switch ports...' -ForegroundColor DarkGray
    $switches = Get-OrgSwitches $Org.id
    if (-not $switches) { Write-Host 'No switches found.' -ForegroundColor Yellow; return }

    # ---- Network -> switches ----
    $nets = @($switches | ForEach-Object { $_.network } | Sort-Object id -Unique | Sort-Object name)
    $net = Select-FromMenu -Items $nets -Title 'Select network' -Label { param($n) $n.name } -AllowBack
    if (-not $net) { return }
    $netSwitches = @($switches | Where-Object { $_.network.id -eq $net.id } | Sort-Object name)
    $selected = Select-MultipleFromMenu -Items $netSwitches -Title "Switches in '$($net.name)'" `
        -Label { param($s) "$($s.name)  [$($s.model), $(@($s.ports).Count) ports, $($s.serial)]" }
    if (-not $selected) { return }

    # ---- Port selection ----
    $modes = @(
        [pscustomobject]@{ Id = 'range'; Name = 'Port range (e.g. 1-24,48)' }
        [pscustomobject]@{ Id = 'tag';   Name = 'Ports with a given tag' }
        [pscustomobject]@{ Id = 'vlan';  Name = 'Ports with a given current VLAN (access VLAN or trunk native VLAN)' }
        [pscustomobject]@{ Id = 'all';   Name = 'All ports' }
    )
    $mode = Select-FromMenu -Items $modes -Title 'How to select ports' -Label { param($m) $m.Name } -AllowBack
    if (-not $mode) { return }
    $spec = $null
    switch ($mode.Id) {
        'range' { $spec = Read-Host 'Port range, e.g. 1-24,48'; if ([string]::IsNullOrWhiteSpace($spec)) { return } }
        'tag'   { $spec = (Read-Host 'Port tag').Trim(); if (-not $spec) { return } }
        'vlan'  { $spec = (Read-Vlan 'Current VLAN id' $false).Value }
    }

    # ---- What to change ----
    $options = @(
        [pscustomobject]@{ Id = 'accessVlan';   Field = 'vlan';         Label = 'Access VLAN (access ports only)';              Types = @('access') }
        [pscustomobject]@{ Id = 'voiceVlan';    Field = 'voiceVlan';    Label = 'Voice VLAN (access ports only)';               Types = @('access') }
        [pscustomobject]@{ Id = 'trunkNative';  Field = 'vlan';         Label = 'Trunk native VLAN (trunk ports only)';         Types = @('trunk') }
        [pscustomobject]@{ Id = 'trunkAllowed'; Field = 'allowedVlans'; Label = 'Trunk allowed VLANs (trunk ports only)';       Types = @('trunk') }
        [pscustomobject]@{ Id = 'poe';          Field = 'poeEnabled';   Label = 'PoE on/off';                                   Types = $null }
        [pscustomobject]@{ Id = 'enabled';      Field = 'enabled';      Label = 'Port enabled on/off';                          Types = $null }
        [pscustomobject]@{ Id = 'name';         Field = 'name';         Label = 'Port name (use {port} for the port number)';   Types = $null }
        [pscustomobject]@{ Id = 'tagsAdd';      Field = 'tags';         Label = 'Add tag(s) (existing tags are kept)';          Types = $null }
    )
    $chosen = Select-MultipleFromMenu -Items $options -Title 'What do you want to change?' -Label { param($o) $o.Label }
    if (-not $chosen) { return }

    $values = @{}
    foreach ($o in $chosen) {
        switch ($o.Id) {
            'accessVlan'   { $values[$o.Id] = (Read-Vlan 'New access VLAN' $false).Value }
            'voiceVlan'    { $values[$o.Id] = (Read-Vlan 'New voice VLAN (or "none" to clear)' $true).Value }
            'trunkNative'  { $values[$o.Id] = (Read-Vlan 'New trunk native VLAN' $false).Value }
            'trunkAllowed' {
                while ($true) {
                    $v = (Read-Host 'New trunk allowed VLANs ("all" or e.g. 1,10-20,100)').Trim()
                    if ($v -match '^(all|[0-9][0-9,\-]*)$') { $values[$o.Id] = $v; break }
                    Write-Host 'Use "all" or a list like 1,10-20,100.' -ForegroundColor Yellow
                }
            }
            'poe'     { $values[$o.Id] = Read-YesNo 'Enable PoE?' $true }
            'enabled' { $values[$o.Id] = Read-YesNo 'Enable the port?' $true }
            'name'    { $values[$o.Id] = (Read-Host 'New port name').Trim() }
            'tagsAdd' {
                $t = @((Read-Host 'Tag(s) to add, comma or space separated') -split '[,\s]+' | Where-Object { $_ })
                if (-not $t) { return }
                $values[$o.Id] = $t
            }
        }
    }

    # ---- Build plan ----
    $plan = @()
    $skippedType = 0
    $matchedPorts = 0
    foreach ($sw in $selected) {
        foreach ($p in @($sw.ports)) {
            $hit = $false
            switch ($mode.Id) {
                'range' { $hit = Test-PortInSpec "$($p.portId)" $spec }
                'tag'   { $hit = (@($p.tags) -contains $spec) }
                'vlan'  { $hit = ($null -ne $p.vlan -and "$($p.vlan)" -eq "$spec") }
                'all'   { $hit = $true }
            }
            if (-not $hit) { continue }
            $matchedPorts++

            foreach ($o in $chosen) {
                if ($o.Types -and ($o.Types -notcontains $p.type)) { $skippedType++; continue }
                $old = $p.($o.Field)
                $new = $values[$o.Id]
                if ($o.Id -eq 'name') { $new = ($new -replace '\{port\}', "$($p.portId)") }
                if ($o.Id -eq 'tagsAdd') {
                    $cur = @($p.tags | Where-Object { $_ })
                    $missing = @($new | Where-Object { $cur -notcontains $_ })
                    if (-not $missing) { continue }
                    $new = [string[]]@($cur + $missing)
                }
                if ((Format-Val $old) -ceq (Format-Val $new)) { continue }
                $plan += [pscustomobject]@{
                    Network = $sw.network.name; Switch = $sw.name; Serial = $sw.serial; PortId = "$($p.portId)"
                    Field = $o.Field; Old = (Format-Val $old); New = (Format-Val $new); Value = $new; Result = ''
                }
            }
        }
    }

    Write-Host "`nMatched ports: $matchedPorts   Changes: $($plan.Count)   Skipped (wrong port type for that setting): $skippedType" -ForegroundColor Cyan
    if (-not $plan) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    Invoke-PortPlan $Org $plan 'SwitchPortChange'
}

#endregion

#region ================= [3] Bulk edit from CSV =================

function Convert-CsvBool([string]$Text) {
    # Returns @{ Ok; Value }
    switch -Regex ($Text.Trim()) {
        '^(true|yes|y|1)$'  { return [pscustomobject]@{ Ok = $true; Value = $true } }
        '^(false|no|n|0)$'  { return [pscustomobject]@{ Ok = $true; Value = $false } }
    }
    return [pscustomobject]@{ Ok = $false; Value = $null }
}

function Invoke-CsvEdit([object]$Org) {
    $path = (Read-Host 'Path of the CSV (exported with option [1]), Enter to cancel').Trim().Trim('"')
    if (-not $path) { return }
    if (-not (Test-Path -LiteralPath $path)) { Write-Host 'File not found.' -ForegroundColor Red; return }

    $firstLine = Get-Content -LiteralPath $path -TotalCount 1
    $delim = ','
    if ($firstLine -match ';' -and $firstLine -notmatch ',') { $delim = ';' }
    $csv = @(Import-Csv -LiteralPath $path -Delimiter $delim)
    if (-not $csv) { Write-Host 'CSV is empty.' -ForegroundColor Yellow; return }
    # Undo the formula-injection guard that the export added (leading ' before = + - @ TAB CR)
    foreach ($csvRow in $csv) {
        foreach ($prop in $csvRow.PSObject.Properties) {
            if ($prop.Value -is [string] -and $prop.Value -match "^'[=+\-@\t\r]") { $prop.Value = $prop.Value.Substring(1) }
        }
    }

    $headers = @{}
    foreach ($h in $csv[0].PSObject.Properties.Name) { $headers[$h.ToLower()] = $h }
    if (-not $headers.ContainsKey('serial') -or -not $headers.ContainsKey('portid')) {
        Write-Host 'The CSV needs Serial and PortId columns.' -ForegroundColor Red; return
    }
    $editable = [ordered]@{
        name = 'name'; enabled = 'enabled'; type = 'type'; vlan = 'vlan'; voicevlan = 'voiceVlan'
        allowedvlans = 'allowedVlans'; poeenabled = 'poeEnabled'; tags = 'tags'
    }
    $cols = @($editable.Keys | Where-Object { $headers.ContainsKey($_) })
    if (-not $cols) { Write-Host 'No editable columns found in the CSV.' -ForegroundColor Red; return }
    Write-Host "Editable columns found: $(($cols | ForEach-Object { $editable[$_] }) -join ', ')" -ForegroundColor DarkGray

    Write-Host 'Reading current configuration...' -ForegroundColor DarkGray
    $switches = Get-OrgSwitches $Org.id
    $current = @{}
    $swBySerial = @{}
    foreach ($sw in $switches) {
        $swBySerial[$sw.serial] = $sw
        foreach ($p in @($sw.ports)) { $current["$($sw.serial)|$($p.portId)"] = $p }
    }

    $plan = @()
    $notFound = 0
    $warnings = 0
    $validTypes = @('access', 'trunk', 'dad', 'routed', 'stack', 'svl')
    foreach ($row in $csv) {
        $serial = "$($row.($headers['serial']))".Trim()
        $portId = "$($row.($headers['portid']))".Trim()
        $p = $current["$serial|$portId"]
        if (-not $p) { $notFound++; Write-Warning "Serial $serial port $portId not found in this organization - skipped."; continue }
        $sw = $swBySerial[$serial]

        # Decide new values per column
        $new = @{}
        foreach ($c in $cols) {
            $field = $editable[$c]
            $text = "$($row.($headers[$c]))"
            switch ($field) {
                'name' { $new[$field] = $text.Trim() }
                'tags' { $new[$field] = [string[]]@($text -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
                { $_ -in 'enabled', 'poeEnabled' } {
                    if ($text.Trim()) {
                        $b = Convert-CsvBool $text
                        if ($b.Ok) { $new[$field] = $b.Value } else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid $field '$text' - ignored." }
                    }
                }
                'type' {
                    if ($text.Trim()) {
                        if ($validTypes -contains $text.Trim().ToLower()) { $new[$field] = $text.Trim().ToLower() }
                        else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid type '$text' - ignored." }
                    }
                }
                { $_ -in 'vlan', 'voiceVlan' } {
                    $t = $text.Trim()
                    $n = 0
                    if ($t -eq '') { }
                    elseif ($field -eq 'voiceVlan' -and $t -match '^(null|none)$') { $new[$field] = $null }
                    elseif ([int]::TryParse($t, [ref]$n) -and $n -ge 1 -and $n -le 4094) { $new[$field] = $n }
                    else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid $field '$text' - ignored." }
                }
                'allowedVlans' {
                    $t = $text.Trim()
                    if ($t -ne '') {
                        if ($t -match '^(all|[0-9][0-9,\-]*)$') { $new[$field] = $t }
                        else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid allowedVlans '$text' - ignored." }
                    }
                }
            }
        }

        $effType = if ($new.ContainsKey('type')) { $new['type'] } else { $p.type }
        foreach ($field in @($new.Keys)) {
            if ($field -eq 'allowedVlans' -and $effType -ne 'trunk') { continue }
            if ($field -eq 'voiceVlan' -and $effType -ne 'access') { continue }
            $old = $p.$field
            $newVal = $new[$field]
            if ($field -eq 'tags') {
                $oldS = ((@($old | Where-Object { $_ }) | Sort-Object) -join ';')
                $newS = ((@($newVal) | Sort-Object) -join ';')
            } else {
                $oldS = Format-Val $old
                $newS = Format-Val $newVal
            }
            if ($oldS -ceq $newS) { continue }
            $plan += [pscustomobject]@{
                Network = $sw.network.name; Switch = $sw.name; Serial = $serial; PortId = $portId
                Field = $field; Old = $oldS; New = $newS; Value = $newVal; Result = ''
            }
        }
    }

    Write-Host "`nCSV rows: $($csv.Count)   Changes: $($plan.Count)   Rows not found: $notFound   Ignored values: $warnings" -ForegroundColor Cyan
    if (-not $plan) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    Invoke-PortPlan $Org $plan 'SwitchPortCsvChange'
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Switch Port Tool'            -ForegroundColor Cyan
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
    Write-Host '  [1] Report        - all switch ports + status, CSV export (read-only)'
    Write-Host '  [2] Bulk edit     - change VLAN / PoE / enabled / name / tags on selected ports'
    Write-Host '  [3] Edit from CSV - re-import the edited report CSV (only changed fields are sent)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-PortReport $orgs $org }
            '^2$'    { Invoke-BulkEdit $org }
            '^3$'    { Invoke-CsvEdit $org }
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
