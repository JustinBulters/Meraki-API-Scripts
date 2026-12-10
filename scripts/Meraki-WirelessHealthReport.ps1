# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki wireless health report (read-only, GET requests only).

.DESCRIPTION
    Collects per access point: name, serial, network, model, status, RF profile, channel
    utilization per band, current client count and connection statistics (association,
    authentication, DHCP and DNS failures versus successes) for a chosen timespan.

      [1] Full report                       - all APs of the organization (or all organizations)
      [2] Worst 20 APs by channel utilization
      [3] APs with the most connection failures (top 20)
      [Q] Quit

    Each report can be exported to CSV in the current folder.

    Data sources (Meraki Dashboard API v1):
      status          GET /organizations/{id}/devices/statuses
      RF profile      GET /organizations/{id}/wireless/rfProfiles/assignments/byDevice
                      (fallback per AP: GET /devices/{serial}/wireless/radio/settings)
      utilization     GET /organizations/{id}/wireless/devices/channelUtilization/byDevice
      clients         GET /organizations/{id}/wireless/clients/overview/byDevice (current count)
      connection      GET /networks/{id}/wireless/devices/connectionStats (max timespan 7 days)
    A metric that cannot be read (for example no permission or an unsupported model) is left
    empty instead of failing the report.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster:
      - Per-network connection statistics and the per-AP RF profile fallback (network/template
        RF profiles and AP radio settings) run in parallel (runspace pool, see -MaxParallel).
      - The network list is cached per organization for the session.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-WirelessHealthReport.ps1

.EXAMPLE
    .\Meraki-WirelessHealthReport.ps1 -MaxParallel 4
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
$script:Cache       = @{}   # report rows ("scope|span|rf") and "networks|<orgId>" -> network list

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

function Get-SafeName([string]$Text) { ($Text -replace '[^A-Za-z0-9]+', '-').Trim('-') }

function Expand-Items([object[]]$Pages) {
    # Some org-wide endpoints return { items: [...], meta: {...} } per page instead of a plain array.
    foreach ($p in $Pages) {
        if ($null -eq $p) { continue }
        if ($p.PSObject.Properties['items']) { $p.items } else { $p }
    }
}

function Get-OrgNetworks([string]$OrgId) {
    # Cached per org for the session (read-only script, so the list cannot go stale through our own changes)
    $k = "networks|$OrgId"
    if (-not $script:Cache.ContainsKey($k)) {
        $script:Cache[$k] = @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages)
    }
    return $script:Cache[$k]
}

function Get-RfProfileNamesFallback([object[]]$Aps, [hashtable]$NetObj) {
    # networkId -> (profileId -> name), from the network's and its template's RF profiles (parallel)
    $netIds = @($Aps | ForEach-Object { $_.networkId } | Where-Object { $_ -and $NetObj.ContainsKey($_) } | Sort-Object -Unique)
    $tplIds = @($netIds | ForEach-Object { $NetObj[$_].configTemplateId } | Where-Object { $_ } | Sort-Object -Unique)
    $ids = @(@($netIds) + @($tplIds) | Sort-Object -Unique)
    $res = Invoke-MerakiParallel -Activity 'Reading RF profiles' -Requests @(
        $ids | ForEach-Object { @{ Key = $_; Path = "/networks/$_/wireless/rfProfiles" } })
    $namesByNet = @{}
    foreach ($nid in $netIds) {
        $profiles = @()
        foreach ($id in @($nid, $NetObj[$nid].configTemplateId)) {
            if ($id -and $res[$id] -and $res[$id].Ok) { $profiles += @($res[$id].Data | Where-Object { $_ }) }
        }
        $names = @{}
        foreach ($pr in $profiles) { $names[$pr.id] = $pr.name }
        $namesByNet[$nid] = $names
    }
    return $namesByNet
}

function Get-OrgHealthRows([object]$Org, [int]$Timespan, [bool]$WithRf) {
    $orgId = $Org.id
    Write-Host "`nOrganization: $($Org.name)" -ForegroundColor Cyan

    $netName = @{}
    $netObj  = @{}
    foreach ($n in (Get-OrgNetworks $orgId)) { $netName[$n.id] = $n.name; $netObj[$n.id] = $n }

    # APs + status
    Write-Host '  Reading AP status...' -ForegroundColor DarkGray
    $aps = @(Invoke-Meraki -Path "/organizations/$orgId/devices/statuses?productTypes[]=wireless&perPage=1000" -AllPages)
    if (-not $aps) { Write-Host '  No wireless devices.' -ForegroundColor Yellow; return @() }

    # RF profile
    $rfBySerial = @{}
    if ($WithRf) {
        Write-Host '  Reading RF profile assignments...' -ForegroundColor DarkGray
        $ok = $false
        try {
            Expand-Items @(Invoke-Meraki -Path "/organizations/$orgId/wireless/rfProfiles/assignments/byDevice?perPage=1000" -AllPages) |
                ForEach-Object {
                    $rfBySerial[$_.serial] = if ($_.rfProfile -and $_.rfProfile.name) { $_.rfProfile.name } else { 'Default (inherited)' }
                }
            $ok = $true
        } catch { Write-Warning "RF profile assignments (org-wide) failed, reading per AP instead: $_" }
        if (-not $ok) {
            $namesByNet = Get-RfProfileNamesFallback $aps $netObj
            $radio = Invoke-MerakiParallel -Activity 'Reading AP radio settings' -Requests @(
                $aps | ForEach-Object { @{ Key = $_.serial; Path = "/devices/$($_.serial)/wireless/radio/settings" } })
            foreach ($ap in $aps) {
                $r = $radio[$ap.serial]
                if (-not $r -or -not $r.Ok) { $rfBySerial[$ap.serial] = ''; continue }
                $rfId = $r.Data.rfProfileId
                if ($rfId) {
                    $nm = $namesByNet[$ap.networkId]
                    $rfBySerial[$ap.serial] = if ($nm -and $nm.ContainsKey($rfId)) { $nm[$rfId] } else { "Unknown ($rfId)" }
                } else { $rfBySerial[$ap.serial] = 'Default (inherited)' }
            }
        }
    }

    # Channel utilization (average over the timespan, per band)
    Write-Host '  Reading channel utilization...' -ForegroundColor DarkGray
    $util = @{}
    try {
        Invoke-Meraki -Path "/organizations/$orgId/wireless/devices/channelUtilization/byDevice?perPage=1000&timespan=$Timespan&interval=3600" -AllPages |
            ForEach-Object { $util[$_.serial] = $_ }
    } catch { Write-Warning "Channel utilization not available: $_" }

    # Client count (right now)
    Write-Host '  Reading client counts...' -ForegroundColor DarkGray
    $clients = @{}
    try {
        Expand-Items @(Invoke-Meraki -Path "/organizations/$orgId/wireless/clients/overview/byDevice?perPage=1000" -AllPages) |
            ForEach-Object { $clients[$_.serial] = $_.counts.byStatus.online }
    } catch { Write-Warning "Client counts not available: $_" }

    # Connection statistics, one request per network that has APs
    $stats = @{}
    $netIds = @($aps | Select-Object -ExpandProperty networkId -Unique)
    $statRes = Invoke-MerakiParallel -Activity 'Reading connection statistics' -Requests @(
        $netIds | ForEach-Object { @{ Key = $_; Path = "/networks/$_/wireless/devices/connectionStats?timespan=$Timespan" } })
    foreach ($nid in $netIds) {
        $r = $statRes[$nid]
        if ($r -and $r.Ok) {
            foreach ($d in @($r.Data)) { if ($d) { $stats[$d.serial] = $d.connectionStats } }
        } else {
            Write-Warning "Connection statistics of '$($netName[$nid])': $(if ($r) { $r.Error } else { 'No result' })"
        }
    }

    foreach ($ap in $aps) {
        $u = @{ '2.4' = $null; '5' = $null; '6' = $null }
        $uMax = $null
        if ($util.ContainsKey($ap.serial) -and $util[$ap.serial].byBand) {
            foreach ($b in $util[$ap.serial].byBand) {
                if ($b.total -and $null -ne $b.total.percentage) { $u["$($b.band)"] = [double]$b.total.percentage }
            }
            $vals = @($u.Values | Where-Object { $null -ne $_ })
            if ($vals.Count -gt 0) { $uMax = ($vals | Measure-Object -Maximum).Maximum }
        }
        $cs = $stats[$ap.serial]
        $fail = $null; $rate = $null
        if ($cs) {
            $fail = [int]$cs.assoc + [int]$cs.auth + [int]$cs.dhcp + [int]$cs.dns
            $total = $fail + [int]$cs.success
            if ($total -gt 0) { $rate = [math]::Round(100.0 * $fail / $total, 1) }
        }
        [pscustomobject][ordered]@{
            Org             = $Org.name
            Network         = $netName[$ap.networkId]
            AP              = if ($ap.name) { $ap.name } else { $ap.mac }
            Serial          = $ap.serial
            Model           = $ap.model
            Status          = $ap.status
            RfProfile       = $rfBySerial[$ap.serial]
            Util24GhzPct    = $u['2.4']
            Util5GhzPct     = $u['5']
            Util6GhzPct     = $u['6']
            UtilMaxPct      = $uMax
            Clients         = $clients[$ap.serial]
            AssocFailures   = if ($cs) { [int]$cs.assoc } else { $null }
            AuthFailures    = if ($cs) { [int]$cs.auth } else { $null }
            DhcpFailures    = if ($cs) { [int]$cs.dhcp } else { $null }
            DnsFailures     = if ($cs) { [int]$cs.dns } else { $null }
            Successes       = if ($cs) { [int]$cs.success } else { $null }
            TotalFailures   = $fail
            FailureRatePct  = $rate
        }
    }
}

function Get-HealthData([object[]]$OrgList, [string]$ScopeName) {
    $spans = @(
        [pscustomobject]@{ Label = 'Last hour';   Seconds = 3600 }
        [pscustomobject]@{ Label = 'Last 24 hours'; Seconds = 86400 }
        [pscustomobject]@{ Label = 'Last 7 days'; Seconds = 604800 }
    )
    $span = Select-FromMenu -Items $spans -Title 'Timespan for utilization and connection statistics' -AllowBack -Label { param($s) $s.Label }
    if (-not $span) { return $null }
    $withRf = Read-YesNo 'Include the RF profile of each AP?' $true

    $key = "$ScopeName|$($span.Seconds)|$withRf"
    if ($script:Cache.ContainsKey($key)) {
        if (Read-YesNo 'Data for these settings was already collected in this session. Use it again?' $true) {
            return [pscustomobject]@{ Rows = $script:Cache[$key]; Span = $span }
        }
    }
    $rows = @()
    foreach ($o in $OrgList) {
        try { $rows += @(Get-OrgHealthRows $o $span.Seconds $withRf) }
        catch { Write-Host "Organization '$($o.name)' failed: $_" -ForegroundColor Red }
    }
    $script:Cache[$key] = $rows
    return [pscustomobject]@{ Rows = $rows; Span = $span }
}

function Export-HealthCsv([object[]]$Rows, [string]$Topic, [string]$ScopeName) {
    if (Read-YesNo 'Export this report to CSV?') {
        $path = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, (Get-SafeName $ScopeName), (Get-Date))
        $Rows | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

#endregion

#region ================= Reports =================

function Show-FullReport([object[]]$OrgList, [string]$ScopeName) {
    $d = Get-HealthData $OrgList $ScopeName
    if (-not $d) { return }
    $rows = @($d.Rows)
    if (-not $rows) { Write-Host 'No access points found.' -ForegroundColor Yellow; return }
    $rows | Sort-Object Org, Network, AP |
        Format-Table Network, AP, Model, Status, RfProfile, UtilMaxPct, Clients, TotalFailures, FailureRatePct -AutoSize | Out-Host
    Write-Host ("{0} AP(s) ({1}). Timespan: {2}. Client count is the number of clients right now." -f $rows.Count, (Get-StatusSummary $rows), $d.Span.Label) -ForegroundColor Cyan
    Export-HealthCsv $rows 'WirelessHealth' $ScopeName
}

function Get-StatusSummary([object[]]$Rows) {
    # e.g. "40 online, 2 alerting, 1 offline, 3 dormant"
    $parts = @($Rows | Group-Object Status | Sort-Object Name | ForEach-Object {
        $n = if ($_.Name) { $_.Name } else { 'unknown' }
        "$($_.Count) $n"
    })
    return ($parts -join ', ')
}

function Write-ExcludedNote([object[]]$All, [object[]]$Included, [string]$Reason) {
    # Reports 2 and 3 only show APs that have data. Say how many were left out, by status,
    # so it is clear that alerting/offline/dormant APs were checked and not silently skipped.
    $kept = @{}
    foreach ($r in $Included) { $kept[$r.Serial] = $true }
    $left = @($All | Where-Object { -not $kept.ContainsKey($_.Serial) })
    if ($left.Count -gt 0) {
        Write-Host ("{0} AP(s) not shown ({1}): {2}." -f $left.Count, $Reason, (Get-StatusSummary $left)) -ForegroundColor DarkGray
    }
}

function Show-WorstUtilization([object[]]$OrgList, [string]$ScopeName) {
    $d = Get-HealthData $OrgList $ScopeName
    if (-not $d) { return }
    $withData = @($d.Rows | Where-Object { $null -ne $_.UtilMaxPct })
    $rows = @($withData | Sort-Object UtilMaxPct -Descending | Select-Object -First 20)
    if (-not $rows) {
        Write-Host 'No channel utilization data available.' -ForegroundColor Yellow
        Write-ExcludedNote @($d.Rows) @() 'no utilization data in this timespan'
        return
    }
    Write-Host "`nWorst 20 APs by channel utilization (highest band, average over: $($d.Span.Label))" -ForegroundColor Cyan
    $rows | Format-Table Network, AP, Model, Status, Util24GhzPct, Util5GhzPct, Util6GhzPct, UtilMaxPct, Clients -AutoSize | Out-Host
    Write-ExcludedNote @($d.Rows) $withData 'no utilization data in this timespan'
    Export-HealthCsv $rows 'WirelessWorstUtilization' $ScopeName
}

function Show-MostFailures([object[]]$OrgList, [string]$ScopeName) {
    $d = Get-HealthData $OrgList $ScopeName
    if (-not $d) { return }
    $withData = @($d.Rows | Where-Object { $null -ne $_.TotalFailures -and $_.TotalFailures -gt 0 })
    $rows = @($withData | Sort-Object TotalFailures -Descending | Select-Object -First 20)
    if (-not $rows) {
        Write-Host 'No connection failures found in this timespan.' -ForegroundColor Green
        Write-ExcludedNote @($d.Rows) @() 'no failures or no connection data'
        return
    }
    Write-Host "`nTop 20 APs by connection failures ($($d.Span.Label); association + authentication + DHCP + DNS)" -ForegroundColor Cyan
    $rows | Format-Table Network, AP, Model, Status, AssocFailures, AuthFailures, DhcpFailures, DnsFailures, TotalFailures, Successes, FailureRatePct -AutoSize | Out-Host
    Write-ExcludedNote @($d.Rows) $withData 'no failures or no connection data'
    Export-HealthCsv $rows 'WirelessMostFailures' $ScopeName
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Wireless Health Report'      -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }

function Select-Scope {
    $items = @($orgs | ForEach-Object { [pscustomobject]@{ Name = $_.name; Orgs = @($_) } })
    if ($orgs.Count -gt 1) {
        $items = @([pscustomobject]@{ Name = 'All organizations'; Orgs = @($orgs) }) + $items
    }
    if ($items.Count -eq 1) { return $items[0] }
    return (Select-FromMenu -Items $items -Title 'Select organization' -Label { param($s) $s.Name })
}

$scope = Select-Scope
Write-Host "Scope: $($scope.Name)" -ForegroundColor Green

try {
    while ($true) {
        Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
        Write-Host "  Scope: $($scope.Name)   (everything below is read-only)"
        Write-Host '  [1] Full report (read-only)'
        Write-Host '  [2] Worst 20 APs by channel utilization (read-only)'
        Write-Host '  [3] APs with the most connection failures (read-only)'
        if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
        Write-Host '  [Q] Quit'
        $choice = Read-Host 'Choice'

        try {
            switch -Regex ($choice) {
                '^1$'    { Show-FullReport $scope.Orgs $scope.Name }
                '^2$'    { Show-WorstUtilization $scope.Orgs $scope.Name }
                '^3$'    { Show-MostFailures $scope.Orgs $scope.Name }
                '^[oO]$' { if ($orgs.Count -gt 1) { $scope = Select-Scope } }
                '^[qQ]$' { $script:Headers = $null; Write-Host 'Bye.'; return }
                default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
            }
        } catch {
            Write-Host "Error: $_" -ForegroundColor Red
        }
    }
} finally {
    $script:Headers = $null
}

#endregion
