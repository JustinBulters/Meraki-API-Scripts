# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki alert settings tool: view and copy network/template alert settings.

.DESCRIPTION
    Run the script and follow the menus:

      [1] View (read-only)  - show the alert settings of networks and/or configuration templates:
                              default destinations (emails, all admins, SNMP, webhook servers) and
                              every enabled alert type with its filters. Optional CSV export.
                              GET requests only.
      [2] Copy              - copy the alert settings from one network/template to one or more
                              networks/templates in the same or another organization (a second
                              API key can be entered for the target organization).
                              Webhook (HTTP server) IDs are network-specific: the script lists the
                              source webhook servers, matches them in each target by name + URL,
                              offers to create missing ones (the shared secret is NOT returned by the
                              API, so you are asked to enter it or leave it empty) and remaps the IDs.
                              Alert types the target does not support (e.g. product type missing) are
                              reported; optionally the script retries without those alert types.
                              A preview is shown, a confirmation is required and a change log CSV
                              is written.
      [Q] Quit

    Notes
      - The 'muting' section of the alert settings is not copied.
      - The API key is asked interactively every time it runs and is never stored on disk,
        so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster:
      - The alert settings and webhook servers of all networks/templates (report and copy
        targets) are read in parallel (runspace pool, see -MaxParallel). Writes stay sequential.
      - The network/template list is cached per organization for the session.

    Security: webhook URLs often contain a secret token, so on screen and in the change log
    only scheme://host/... is shown. The real URL is still used for the API calls.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-AlertSettingsCopy.ps1

.EXAMPLE
    .\Meraki-AlertSettingsCopy.ps1 -MaxParallel 4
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
$script:Cache       = @{}   # "locations|<orgId>" -> templates + networks, for the current session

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

#region ================= Data collection / formatting =================

function Get-SafeName([string]$Name) {
    $s = ($Name -replace '[^A-Za-z0-9._-]+', '_').Trim('_')
    if (-not $s) { $s = 'unnamed' }
    return $s
}

function Get-AlertLocations([string]$OrgId, [hashtable]$Headers) {
    # Places that own alert settings: configuration templates and all networks.
    # Cached per org for the session (this script never creates/removes networks or templates).
    $ck = "locations|$OrgId"
    if ($script:Cache.ContainsKey($ck)) { return $script:Cache[$ck] }
    $items = @(); $tplOk = $true
    try {
        $items += Invoke-Meraki -Path "/organizations/$OrgId/configTemplates" -Headers $Headers |
            ForEach-Object { [pscustomobject]@{ Kind = 'Template'; Name = $_.name; Id = $_.id; Bound = $false } }
    } catch { $tplOk = $false; Write-Warning "Could not read templates: $_" }
    $items += Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages -Headers $Headers |
        ForEach-Object { [pscustomobject]@{ Kind = 'Network'; Name = $_.name; Id = $_.id; Bound = [bool]$_.isBoundToConfigTemplate } }
    $sorted = @($items | Sort-Object Kind, Name)
    if ($tplOk) { $script:Cache[$ck] = $sorted }   # a failed template read is not cached
    return $sorted
}

function Format-WebhookUrl([string]$Url) {
    # Webhook URLs often carry a secret token in the path or query. Show only scheme://host/...
    if ([string]::IsNullOrWhiteSpace($Url)) { return '' }
    $u = $null
    if ([uri]::TryCreate($Url.Trim(), [UriKind]::Absolute, [ref]$u) -and $u.Host) {
        return "$($u.Scheme)://$($u.Host)/..."
    }
    return '(url hidden)'
}

function Get-LocationLabel([object]$l) {
    $bound = if ($l.Bound) { ' (bound to a template)' } else { '' }
    return "[$($l.Kind)] $($l.Name)$bound"
}

function Get-HttpServers([string]$NetId, [hashtable]$Headers) {
    # Returns @{ Ok; Servers }. Ok = $false when the endpoint is not available for this network/template.
    # Webhook HTTP servers: GET /networks/{networkId}/webhooks/httpServers
    try {
        $servers = @(Invoke-Meraki -Path "/networks/$NetId/webhooks/httpServers" -Headers $Headers |
            Where-Object { $null -ne $_ })
        return [pscustomobject]@{ Ok = $true; Servers = $servers }
    } catch {
        return [pscustomobject]@{ Ok = $false; Servers = @(); Error = "$_" }
    }
}

function Format-Hooks([object[]]$Ids, [hashtable]$NameById) {
    $names = foreach ($id in @($Ids | Where-Object { $_ })) {
        if ($NameById -and $NameById.ContainsKey([string]$id)) { $NameById[[string]$id] } else { [string]$id }
    }
    return (@($names) -join '; ')
}

function Format-Filters([object]$Filters) {
    if ($null -eq $Filters) { return '' }
    if (@($Filters.PSObject.Properties).Count -eq 0) { return '' }
    return (ConvertTo-Json -InputObject $Filters -Compress -Depth 10)
}

# Signature strings used to compare current and desired settings
function Get-DestSig([object]$D) {
    if ($null -eq $D) { return 'emails=;admins=False;snmp=False;hooks=' }
    $em = (@($D.emails) | Where-Object { $_ } | ForEach-Object { "$_".ToLower() } | Sort-Object) -join ','
    $hk = (@($D.httpServerIds) | Where-Object { $_ } | ForEach-Object { "$_" } | Sort-Object) -join ','
    return "emails=$em;admins=$([bool]$D.allAdmins);snmp=$([bool]$D.snmp);hooks=$hk"
}

function Get-AlertSig([object]$A) {
    return "enabled=$([bool]$A.enabled);" + (Get-DestSig $A.alertDestinations) + ";filters=" + (Format-Filters $A.filters)
}

#endregion

#region ================= [1] View (read-only) =================

function Show-AlertReport([object[]]$Orgs, [object]$CurrentOrg) {
    $orgList = @($CurrentOrg)
    $locScope = $null
    if ($Orgs.Count -gt 1) {
        $scopes = @(
            [pscustomobject]@{ Name = "This organization ($($CurrentOrg.name))"; All = $false },
            [pscustomobject]@{ Name = 'All organizations'; All = $true }
        )
        $s = Select-FromMenu -Items $scopes -Title 'Report scope' -Label { param($x) $x.Name } -AllowBack
        if (-not $s) { return }
        if ($s.All) { $orgList = $Orgs }
    }

    $rows    = @()
    $summary = @()
    foreach ($o in $orgList) {
        $locs = Get-AlertLocations $o.id $script:Headers
        if (-not $locs) { Write-Host "No networks or templates in '$($o.name)'." -ForegroundColor Yellow; continue }
        if ($orgList.Count -eq 1) {
            $locs = Select-MultipleFromMenu -Items $locs -Title "Networks/templates in '$($o.name)'" -Label { param($l) Get-LocationLabel $l }
            if (-not $locs) { return }
        }

        # Alert settings + webhook servers of every location, in parallel
        $res = Invoke-MerakiParallel -Activity "Reading alert settings ($($o.name))" -Requests @(
            foreach ($loc in $locs) {
                @{ Key = "$($loc.Id)|alerts";   Path = "/networks/$($loc.Id)/alerts/settings" }
                @{ Key = "$($loc.Id)|webhooks"; Path = "/networks/$($loc.Id)/webhooks/httpServers" }
            })

        foreach ($loc in $locs) {
            $ra = $res["$($loc.Id)|alerts"]
            if (-not $ra -or -not $ra.Ok) {
                $why = if ($ra) { $ra.Error } else { 'No result' }
                Write-Warning "$($loc.Name): $why"
                $rows += [pscustomobject]@{ Org = $o.name; Location = $loc.Name; Kind = $loc.Kind; Scope = 'ERROR'; AlertType = "$why"
                    Enabled = ''; Emails = ''; AllAdmins = ''; Snmp = ''; Webhooks = ''; Filters = '' }
                continue
            }
            $st = $ra.Data
            $rw = $res["$($loc.Id)|webhooks"]
            $srv = [pscustomobject]@{ Servers = $(if ($rw -and $rw.Ok) { @($rw.Data | Where-Object { $null -ne $_ }) } else { @() }) }
            $nameById = @{}
            foreach ($sv in $srv.Servers) { $nameById[[string]$sv.id] = $sv.name }

            $dd = $st.defaultDestinations
            $rows += [pscustomobject]@{
                Org = $o.name; Location = $loc.Name; Kind = $loc.Kind; Scope = 'Default'; AlertType = ''; Enabled = ''
                Emails    = (@($dd.emails) | Where-Object { $_ }) -join '; '
                AllAdmins = [bool]$dd.allAdmins
                Snmp      = [bool]$dd.snmp
                Webhooks  = Format-Hooks $dd.httpServerIds $nameById
                Filters   = ''
            }
            $enabled = @($st.alerts | Where-Object { $_.enabled })
            foreach ($a in $enabled) {
                $ad = $a.alertDestinations
                $rows += [pscustomobject]@{
                    Org = $o.name; Location = $loc.Name; Kind = $loc.Kind; Scope = 'Alert'; AlertType = $a.type; Enabled = $true
                    Emails    = (@($ad.emails) | Where-Object { $_ }) -join '; '
                    AllAdmins = [bool]$ad.allAdmins
                    Snmp      = [bool]$ad.snmp
                    Webhooks  = Format-Hooks $ad.httpServerIds $nameById
                    Filters   = Format-Filters $a.filters
                }
            }
            $summary += [pscustomobject]@{
                Org = $o.name; Location = $loc.Name; Kind = $loc.Kind
                DefaultEmails = (@($dd.emails) | Where-Object { $_ }) -join '; '
                AllAdmins     = [bool]$dd.allAdmins
                Snmp          = [bool]$dd.snmp
                Webhooks      = Format-Hooks $dd.httpServerIds $nameById
                EnabledAlerts = $enabled.Count
            }
        }
    }

    if (-not $rows) { Write-Host 'Nothing to report.' -ForegroundColor Yellow; return }

    Write-Host "`nDefault destinations per network/template" -ForegroundColor Cyan
    $summary | Format-Table Org, Location, Kind, DefaultEmails, AllAdmins, Snmp, Webhooks, EnabledAlerts -AutoSize -Wrap | Out-Host
    Write-Host 'Enabled alert types' -ForegroundColor Cyan
    $rows | Where-Object { $_.Scope -eq 'Alert' } |
        Format-Table Location, AlertType, Emails, AllAdmins, Snmp, Webhooks, Filters -AutoSize -Wrap | Out-Host
    $errs = @($rows | Where-Object { $_.Scope -eq 'ERROR' }).Count
    if ($errs) { Write-Host "$errs network/template(s) could not be read." -ForegroundColor Yellow }

    if (Read-YesNo 'Export this report to CSV?' $true) {
        $orgName = if ($orgList.Count -eq 1) { Get-SafeName $orgList[0].name } else { 'AllOrgs' }
        $path = Join-Path (Get-Location).Path ("AlertSettings_{0}_{1:yyyyMMdd-HHmmss}.csv" -f $orgName, (Get-Date))
        $rows | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

#endregion

#region ================= [2] Copy =================

function ConvertTo-DestBody([object]$Dest, [hashtable]$Map) {
    # Builds a destinations body; webhook server IDs are remapped (unmapped ones are dropped).
    $b = [ordered]@{}
    if ($null -eq $Dest) { return $b }
    if ($Dest.PSObject.Properties['emails'])    { $b['emails']    = @(@($Dest.emails) | Where-Object { $_ }) }
    if ($Dest.PSObject.Properties['allAdmins']) { $b['allAdmins'] = [bool]$Dest.allAdmins }
    if ($Dest.PSObject.Properties['snmp'])      { $b['snmp']      = [bool]$Dest.snmp }
    if ($Dest.PSObject.Properties['httpServerIds']) {
        $ids = @()
        foreach ($id in @($Dest.httpServerIds)) {
            $k = [string]$id
            if ($id -and $Map.ContainsKey($k) -and $Map[$k]) { $ids += [string]$Map[$k] }
        }
        $b['httpServerIds'] = $ids
    }
    return $b
}

function ConvertTo-AlertBody([object]$Alert, [hashtable]$Map) {
    $b = [ordered]@{ type = [string]$Alert.type; enabled = [bool]$Alert.enabled }
    if ($Alert.alertDestinations) { $b['alertDestinations'] = ConvertTo-DestBody $Alert.alertDestinations $Map }
    if ($Alert.filters -and @($Alert.filters.PSObject.Properties).Count -gt 0) { $b['filters'] = $Alert.filters }
    return $b
}

function Send-AlertSettings {
    # PUT /networks/{networkId}/alerts/settings
    # Returns @{ Default = <result>; Types = @{ type = <result> } }.
    # With $Drop, alert types the target rejects are removed and the PUT is retried; when the
    # error does not name the offending type, every alert type is sent on its own.
    param([string]$NetId, [hashtable]$Headers, [object]$DefaultBody, [object[]]$Alerts, [bool]$Drop)
    $res = @{ Default = ''; Types = @{} }
    $remaining   = @($Alerts | Where-Object { $null -ne $_ })
    $sendDefault = ($null -ne $DefaultBody)
    $path = "/networks/$NetId/alerts/settings"

    for ($try = 0; $try -lt 6; $try++) {
        if (-not $sendDefault -and $remaining.Count -eq 0) { return $res }
        $body = @{}
        if ($sendDefault)         { $body['defaultDestinations'] = $DefaultBody }
        if ($remaining.Count -gt 0) { $body['alerts'] = @($remaining) }
        try {
            Invoke-Meraki -Method PUT -Path $path -Body $body -Headers $Headers | Out-Null
            if ($sendDefault) { $res.Default = 'OK' }
            foreach ($a in $remaining) { $res.Types[[string]$a.type] = 'OK' }
            return $res
        } catch {
            $err = "$_"
            if (-not $Drop) {
                if ($sendDefault) { $res.Default = "FAILED: $err" }
                foreach ($a in $remaining) { $res.Types[[string]$a.type] = "FAILED: $err" }
                return $res
            }
            $hits = @($remaining | Where-Object {
                $err -match ('(?<![A-Za-z0-9_])' + [regex]::Escape([string]$_.type) + '(?![A-Za-z0-9_])') })
            if ($hits.Count -eq 0) { break }
            foreach ($h in $hits) { $res.Types[[string]$h.type] = "DROPPED (not supported by target): $err" }
            $remaining = @($remaining | Where-Object { $hits -notcontains $_ })
        }
    }

    # Fallback: send the defaults and each alert type separately so one bad type cannot block the rest
    if ($sendDefault -and $res.Default -eq '') {
        try {
            Invoke-Meraki -Method PUT -Path $path -Body @{ defaultDestinations = $DefaultBody } -Headers $Headers | Out-Null
            $res.Default = 'OK'
        } catch { $res.Default = "FAILED: $_" }
    }
    foreach ($a in $remaining) {
        $t = [string]$a.type
        if ($res.Types.ContainsKey($t)) { continue }
        try {
            Invoke-Meraki -Method PUT -Path $path -Body @{ alerts = @($a) } -Headers $Headers | Out-Null
            $res.Types[$t] = 'OK'
        } catch {
            $res.Types[$t] = "DROPPED (not supported by target): $_"
        }
    }
    return $res
}

function Copy-AlertSettings([object[]]$Orgs) {
    $srcHeaders = $script:Headers
    $kindLabel  = { param($l) Get-LocationLabel $l }

    # ---- Source ----
    $srcOrg = if ($Orgs.Count -eq 1) { $Orgs[0] } else {
        Select-FromMenu -Items $Orgs -Title 'SOURCE organization' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $srcOrg) { return }

    $srcLocs = Get-AlertLocations $srcOrg.id $srcHeaders
    if (-not $srcLocs) { Write-Host 'No templates or networks in this organization.' -ForegroundColor Yellow; return }
    $srcLoc = Select-FromMenu -Items $srcLocs -Title "SOURCE template/network in '$($srcOrg.name)'" -Label $kindLabel -AllowBack
    if (-not $srcLoc) { return }

    $src = $null
    try { $src = Invoke-Meraki -Path "/networks/$($srcLoc.Id)/alerts/settings" -Headers $srcHeaders }
    catch { Write-Host "Could not read alert settings: $_" -ForegroundColor Red; return }
    $srcAlerts = @($src.alerts | Where-Object { $_ -and $_.type })

    $srv = Get-HttpServers $srcLoc.Id $srcHeaders
    $srcServers = @($srv.Servers)
    $srvById = @{}
    foreach ($sv in $srcServers) { $srvById[[string]$sv.id] = $sv }

    # Webhook server IDs actually used by the source settings
    $usedIds = @()
    $usedIds += @($src.defaultDestinations.httpServerIds)
    foreach ($a in $srcAlerts) { $usedIds += @($a.alertDestinations.httpServerIds) }
    $usedIds = @($usedIds | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)

    Write-Host "`nSource: $(Get-LocationLabel $srcLoc)" -ForegroundColor Cyan
    Write-Host ("  Default destinations: {0}" -f (Get-DestSig $src.defaultDestinations))
    Write-Host ("  Alert types: {0} ({1} enabled)   Webhook servers used: {2}" -f $srcAlerts.Count,
        @($srcAlerts | Where-Object { $_.enabled }).Count, $usedIds.Count)
    if (-not $srv.Ok -and $usedIds.Count -gt 0) {
        Write-Warning "Webhook servers of the source could not be read: $($srv.Error)"
    }
    if (-not $srcAlerts -and -not $src.defaultDestinations) { Write-Host 'Source has no alert settings.' -ForegroundColor Yellow; return }

    # ---- Target ----
    if (Read-YesNo 'Is the TARGET organization reachable with the same API key?' $true) {
        $dstHeaders = $srcHeaders
        $dstOrgs    = $Orgs
    } else {
        $session = New-MerakiSession 'Enter API key for the TARGET organization'
        if (-not $session) { return }
        $dstHeaders = $session.Headers
        $dstOrgs    = $session.Orgs
    }

    $dstOrg = if ($dstOrgs.Count -eq 1) { $dstOrgs[0] } else {
        Select-FromMenu -Items $dstOrgs -Title 'TARGET organization' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $dstOrg) { return }

    $dstLocs = @(Get-AlertLocations $dstOrg.id $dstHeaders | Where-Object { $_.Id -ne $srcLoc.Id })
    if (-not $dstLocs) { Write-Host 'No templates or networks in the target organization.' -ForegroundColor Yellow; return }
    $targets = Select-MultipleFromMenu -Items $dstLocs -Title "TARGET template(s)/network(s) in '$($dstOrg.name)'" -Label $kindLabel
    if (-not $targets) { return }

    $drop = Read-YesNo 'If a target rejects alert types (e.g. product type missing), retry without those types?' $true

    # ---- Read targets and match webhook servers ----
    $readRes = Invoke-MerakiParallel -Headers $dstHeaders -Activity 'Reading target alert settings' -Requests @(
        foreach ($t in $targets) {
            @{ Key = "$($t.Id)|alerts"; Path = "/networks/$($t.Id)/alerts/settings" }
            if ($usedIds.Count -gt 0) { @{ Key = "$($t.Id)|webhooks"; Path = "/networks/$($t.Id)/webhooks/httpServers" } }
        })

    $plans = @()
    foreach ($t in $targets) {
        $cur = $null
        $curErr = ''
        $ra = $readRes["$($t.Id)|alerts"]
        if ($ra -and $ra.Ok) { $cur = $ra.Data }
        else {
            $curErr = if ($ra) { $ra.Error } else { 'No result' }
            Write-Warning "Could not read current alert settings of '$($t.Name)': $curErr"
        }

        $map = @{}
        $missing = @()
        if ($usedIds.Count -gt 0) {
            $rw = $readRes["$($t.Id)|webhooks"]
            $tsrv = if ($rw -and $rw.Ok) { [pscustomobject]@{ Ok = $true; Servers = @($rw.Data | Where-Object { $null -ne $_ }) } }
                    else { [pscustomobject]@{ Ok = $false; Servers = @(); Error = $(if ($rw) { $rw.Error } else { 'No result' }) } }
            if (-not $tsrv.Ok) { Write-Warning "Webhook servers of '$($t.Name)' could not be read: $($tsrv.Error)" }
            foreach ($id in $usedIds) {
                $s = $srvById[$id]
                if (-not $s) { $map[$id] = $null; continue }   # stale ID in source: cannot be copied
                $m = $tsrv.Servers | Where-Object { $_.name -ieq $s.name -and $_.url -ieq $s.url } | Select-Object -First 1
                if ($m) { $map[$id] = [string]$m.id } else { $map[$id] = $null; $missing += $s }
            }
        }
        $plans += [pscustomobject]@{
            Kind = $t.Kind; Target = $t.Name; TargetId = $t.Id; Cur = $cur; CurError = $curErr
            Map = $map; Missing = $missing; Items = @(); Result = ''
        }
    }

    # ---- Missing webhook servers ----
    $createMissing = $false
    $withMissing = @($plans | Where-Object { @($_.Missing).Count -gt 0 })
    if ($withMissing) {
        Write-Host "`nWebhook servers used by the source that do not exist (same name + URL) in the target:" -ForegroundColor Yellow
        foreach ($p in $withMissing) {
            Write-Host "  $($p.Target): $((@($p.Missing) | ForEach-Object { "$($_.name) -> $(Format-WebhookUrl $_.url)" }) -join ' | ')"
        }
        $createMissing = Read-YesNo 'Create the missing webhook servers in the target(s)? (otherwise those destinations are dropped)' $true
    }

    # ---- Preview ----
    foreach ($p in $plans) {
        $pm = $p.Map.Clone()
        if ($createMissing) { foreach ($m in $p.Missing) { $pm[[string]$m.id] = "(new:$($m.name))" } }
        $items = @()

        $dBody = ConvertTo-DestBody $src.defaultDestinations $pm
        $oldD  = Get-DestSig $p.Cur.defaultDestinations
        $newD  = Get-DestSig $dBody
        $items += [pscustomobject]@{
            Key = 'defaultDestinations'; Type = ''; Action = $(if ($oldD -eq $newD) { 'Same' } else { 'Change' })
            Old = $oldD; New = $newD; Result = ''
        }
        foreach ($a in $srcAlerts) {
            $body = ConvertTo-AlertBody $a $pm
            $curA = $null
            if ($p.Cur) { $curA = @($p.Cur.alerts) | Where-Object { $_ -and $_.type -eq $a.type } | Select-Object -First 1 }
            $new = Get-AlertSig $body
            if ($curA) {
                $old = Get-AlertSig $curA
                $act = if ($old -eq $new) { 'Same' } else { 'Change' }
            } else {
                $old = ''
                $act = 'New'
            }
            $items += [pscustomobject]@{ Key = "alert:$($a.type)"; Type = [string]$a.type; Action = $act; Old = $old; New = $new; Result = ''; Src = $a }
        }
        $p.Items = $items
    }

    Write-Host "`nCopy alert settings from $(Get-LocationLabel $srcLoc) ($($srcOrg.name))" -ForegroundColor Cyan
    Write-Host "  -> to $($plans.Count) target(s) in $($dstOrg.name)" -ForegroundColor Cyan
    $plans | ForEach-Object {
        $its = @($_.Items)
        [pscustomobject]@{
            Kind = $_.Kind; Target = $_.Target
            DefaultDest   = ($its | Where-Object { $_.Key -eq 'defaultDestinations' }).Action
            Changed       = @($its | Where-Object { $_.Type -and $_.Action -eq 'Change' }).Count
            New           = @($its | Where-Object { $_.Type -and $_.Action -eq 'New' }).Count
            Same          = @($its | Where-Object { $_.Type -and $_.Action -eq 'Same' }).Count
            NewWebhooks   = $(if ($createMissing) { @($_.Missing).Count } else { 0 })
            DroppedHooks  = $(if ($createMissing) { 0 } else { @($_.Missing).Count })
            ReadError     = $(if ($_.CurError) { 'yes' } else { '' })
        }
    } | Format-Table -AutoSize | Out-Host

    Write-Host 'Differences (items that will be written):' -ForegroundColor Cyan
    foreach ($p in $plans) {
        $p.Items | Where-Object { $_.Action -ne 'Same' } |
            Select-Object @{n = 'Target'; e = { $p.Target } }, Key, Action, Old, New |
            Format-Table -AutoSize -Wrap | Out-Host
    }
    Write-Host 'Note: alert types the target does not support are reported after the copy.' -ForegroundColor DarkGray
    Write-Host 'Note: the "muting" section is not copied.' -ForegroundColor DarkGray

    $anyWork = (@($plans | ForEach-Object { $_.Items } | Where-Object { $_.Action -ne 'Same' }).Count -gt 0) -or
               ($createMissing -and $withMissing)
    if (-not $anyWork) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    if (-not (Read-YesNo "`nApply these changes?")) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    # ---- Webhook shared secrets (not returned by the API) ----
    $secrets = @{}
    if ($createMissing) {
        $distinct = @($withMissing | ForEach-Object { $_.Missing } | Sort-Object id -Unique)
        Write-Host "`nThe API does not return webhook shared secrets. Enter the secret for each new server (Enter = none)." -ForegroundColor Cyan
        foreach ($s in $distinct) {
            $sec = Read-Host -Prompt "Shared secret for '$($s.name)' ($(Format-WebhookUrl $s.url))" -AsSecureString
            $secrets[[string]$s.id] = (New-Object System.Net.NetworkCredential('', $sec)).Password
        }
    }

    # ---- Apply ----
    $log = New-Object System.Collections.ArrayList
    $addLog = {
        param($target, $item, $old, $new, $result)
        [void]$log.Add([pscustomobject]@{
            Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Org = $dstOrg.name; 'Network/Target' = $target
            Item = $item; OldValue = $old; NewValue = $new; Result = $result })
    }

    $n = 0
    foreach ($p in $plans) {
        $n++
        Write-Progress -Activity 'Copying alert settings' -Status $p.Target -PercentComplete (100 * $n / $plans.Count)
        $map = $p.Map.Clone()

        foreach ($m in $p.Missing) {
            if ($createMissing) {
                try {
                    # POST /networks/{networkId}/webhooks/httpServers
                    $body = @{ name = $m.name; url = $m.url }
                    if ($secrets[[string]$m.id]) { $body['sharedSecret'] = $secrets[[string]$m.id] }
                    $new = Invoke-Meraki -Method POST -Path "/networks/$($p.TargetId)/webhooks/httpServers" -Body $body -Headers $dstHeaders
                    $map[[string]$m.id] = [string]$new.id
                    & $addLog $p.Target "webhookServer:$($m.name)" '' (Format-WebhookUrl $m.url) "OK (created, id $($new.id))"
                } catch {
                    $map[[string]$m.id] = $null
                    & $addLog $p.Target "webhookServer:$($m.name)" '' (Format-WebhookUrl $m.url) "FAILED: $_"
                    Write-Warning "$($p.Target): webhook server '$($m.name)': $_"
                }
            } else {
                & $addLog $p.Target "webhookServer:$($m.name)" '' (Format-WebhookUrl $m.url) 'Skipped (not created, destination dropped)'
            }
        }

        $todo = @($p.Items | Where-Object { $_.Action -ne 'Same' })
        if (-not $todo) { continue }
        $defaultBody = $null
        if ($todo | Where-Object { $_.Key -eq 'defaultDestinations' }) {
            $defaultBody = ConvertTo-DestBody $src.defaultDestinations $map
        }
        $alertBodies = @($todo | Where-Object { $_.Type } | ForEach-Object { ConvertTo-AlertBody $_.Src $map })

        $r = Send-AlertSettings -NetId $p.TargetId -Headers $dstHeaders -DefaultBody $defaultBody -Alerts $alertBodies -Drop $drop
        foreach ($it in $todo) {
            $res = if ($it.Key -eq 'defaultDestinations') { $r.Default } else { $r.Types[$it.Type] }
            if (-not $res) { $res = 'No result' }
            $it.Result = $res
            & $addLog $p.Target $it.Key $it.Old $it.New $res
            if ($res -ne 'OK') { Write-Warning "$($p.Target) / $($it.Key): $res" }
        }
    }
    Write-Progress -Activity 'Copying alert settings' -Completed

    # ---- Summary ----
    $allItems = @($plans | ForEach-Object { $p = $_; $_.Items | Where-Object { $_.Action -ne 'Same' } |
        Select-Object @{n = 'Target'; e = { $p.Target } }, Key, Action, Result })
    $ok      = @($allItems | Where-Object { $_.Result -eq 'OK' }).Count
    $dropped = @($allItems | Where-Object { $_.Result -like 'DROPPED*' })
    $failed  = @($allItems | Where-Object { $_.Result -ne 'OK' -and $_.Result -notlike 'DROPPED*' }).Count
    if ($dropped) {
        Write-Host "`nAlert types not supported by the target (dropped):" -ForegroundColor Yellow
        $dropped | Select-Object Target, Key | Format-Table -AutoSize | Out-Host
    }
    Write-Host "Done. Succeeded: $ok   Dropped (unsupported): $($dropped.Count)   Failed: $failed" -ForegroundColor $(if ($failed -or $dropped) { 'Yellow' } else { 'Green' })

    $logPath = Join-Path (Get-Location).Path ("AlertSettingsCopyLog_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $dstOrg.name), (Get-Date))
    $log | ConvertTo-SafeCsvRow | Export-Csv -Path $logPath -NoTypeInformation -Encoding UTF8
    Write-Host "Change log written to $logPath" -ForegroundColor Green
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Alert Settings Tool'         -ForegroundColor Cyan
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
        Write-Host '  [1] View (read-only) - alert settings per network/template'
        Write-Host '  [2] Copy             - copy alert settings to other networks/templates (same or other org)'
        if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
        Write-Host '  [Q] Quit'
        $choice = Read-Host 'Choice'

        try {
            switch -Regex ($choice) {
                '^1$'    { Show-AlertReport $orgs $org }
                '^2$'    { Copy-AlertSettings $orgs }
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
    $script:Headers = $null
}

#endregion
