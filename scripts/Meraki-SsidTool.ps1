# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki wireless SSID tool.

.DESCRIPTION
    Run the script and follow the menus:

      [1] View          - list SSIDs (enabled ones, or all 15 slots) of networks and/or
                          configuration templates with their main settings (read-only,
                          GET requests only). Optional CSV export. The PSK is never shown
                          or exported.
      [2] Copy          - copy one SSID (by slot) from a template/network to the same or
                          another slot in one or more templates/networks, in the same or
                          another organization (a second API key can be entered for the
                          target organization).
      [3] Change PSK    - set a new pre-shared key on every SSID with a given name in the
                          selected templates/networks. The new key is typed twice and is
                          never written to the change log.
      [4] Enable/disable - enable or disable an SSID by name across many templates/networks.
      [Q] Quit

    Networks that are bound to a configuration template inherit their SSIDs from the
    template, so only templates and unbound wireless networks are offered.

    Every change shows a preview, asks for confirmation and writes a change log CSV
    (Timestamp, Org, Network/Target, Item, OldValue, NewValue, Result).

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster: the SSIDs of all selected templates/networks are read in parallel, and the copy,
    PSK and enable/disable changes are applied in parallel (see -MaxParallel). The template and
    network list is cached per organization for the session.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-SsidTool.ps1

.EXAMPLE
    .\Meraki-SsidTool.ps1 -MaxParallel 4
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
$script:Cache       = @{}   # "<kind>|<orgId>" -> data, for the current session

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

function Get-SsidLocations([string]$OrgId, [hashtable]$Headers) {
    # Places that own SSIDs: configuration templates and wireless networks that are
    # NOT bound to a template (bound networks inherit their SSIDs from the template).
    # Cached per org for the primary API key only (a second key's data is never cached).
    $primary = (-not $Headers) -or ($Headers -eq $script:Headers)
    $k = "ssidlocs|$OrgId"
    if ($primary -and $script:Cache.ContainsKey($k)) { return $script:Cache[$k] }
    $items = @()
    try {
        $items += Invoke-Meraki -Path "/organizations/$OrgId/configTemplates" -Headers $Headers |
            ForEach-Object { [pscustomobject]@{ Kind = 'Template'; Name = $_.name; Id = $_.id } }
    } catch { Write-Warning "Could not read templates: $_" }
    $items += Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages -Headers $Headers |
        Where-Object { $_.productTypes -contains 'wireless' -and -not $_.isBoundToConfigTemplate } |
        ForEach-Object { [pscustomobject]@{ Kind = 'Network'; Name = $_.name; Id = $_.id } }
    $items = @($items | Sort-Object Kind, Name)
    if ($primary) { $script:Cache[$k] = $items }
    return $items
}

function Get-SsidsByLocation([object[]]$Locations, [hashtable]$Headers, [string]$Activity = 'Reading SSIDs') {
    # location Id -> @{ Ok; Ssids; Error }, read in parallel. Warnings are the caller's job.
    $res = Invoke-MerakiParallel -Activity $Activity -Headers $Headers -Requests @(
        $Locations | ForEach-Object { @{ Key = $_.Id; Path = "/networks/$($_.Id)/wireless/ssids" } })
    $map = @{}
    foreach ($loc in $Locations) {
        $r = $res[$loc.Id]
        $map[$loc.Id] = if ($r -and $r.Ok) { [pscustomobject]@{ Ok = $true; Ssids = @($r.Data | Where-Object { $_ }); Error = $null } }
                        else { [pscustomobject]@{ Ok = $false; Ssids = @(); Error = $(if ($r) { $r.Error } else { 'No result' }) } }
    }
    return $map
}

function Get-Ssids([string]$NetworkId, [hashtable]$Headers) {
    # GET /networks/{id}/wireless/ssids returns all slots (up to 15); templates use the same path.
    # API 'number' is 0-based; the dashboard shows it as slot number + 1.
    @(Invoke-Meraki -Path "/networks/$NetworkId/wireless/ssids" -Headers $Headers)
}

function Test-SsidConfigured([object]$Ssid) { $Ssid.name -notlike 'Unconfigured SSID*' }

function Get-OrgSsidRows([object[]]$Locations) {
    # One row per configured SSID slot in the given locations (raw SSID object kept in .Ssid)
    $by = Get-SsidsByLocation $Locations $script:Headers
    foreach ($loc in $Locations) {
        $r = $by[$loc.Id]
        if (-not $r.Ok) { Write-Warning "SSIDs of '$($loc.Name)': $($r.Error)"; continue }
        foreach ($s in $r.Ssids) {
            if (-not (Test-SsidConfigured $s)) { continue }
            [pscustomobject]@{
                Kind = $loc.Kind; Location = $loc.Name; LocationId = $loc.Id
                Number = $s.number; Name = $s.name; Enabled = $s.enabled; AuthMode = $s.authMode; Ssid = $s
            }
        }
    }
}

function Write-ChangeLog([object[]]$Rows, [string]$OrgName) {
    $log = Join-Path (Get-Location) ("SsidChangeLog_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $OrgName), (Get-Date))
    $Rows | Select-Object Timestamp, Org, Target, Item, OldValue, NewValue, Result | ConvertTo-SafeCsvRow |
        Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Change log written to $log" -ForegroundColor Green
}

function Read-NewPsk {
    # Returns the new PSK as plain text (needed for the JSON body), or $null if cancelled.
    while ($true) {
        $a = Read-Host 'New PSK (8-63 characters, empty = cancel)' -AsSecureString
        $p1 = (New-Object System.Net.NetworkCredential('', $a)).Password
        if ([string]::IsNullOrEmpty($p1)) { return $null }
        if ($p1.Length -lt 8 -or $p1.Length -gt 63) {
            Write-Host 'The PSK must be 8 to 63 characters.' -ForegroundColor Yellow; continue
        }
        $b = Read-Host 'Repeat new PSK' -AsSecureString
        $p2 = (New-Object System.Net.NetworkCredential('', $b)).Password
        if ($p1 -ne $p2) { Write-Host 'The two entries do not match.' -ForegroundColor Yellow; continue }
        return $p1
    }
}

#endregion

#region ================= [1] View =================

function Show-SsidReport([object]$Org) {
    $kindLabel = { param($l) "[$($l.Kind)] $($l.Name)" }
    $locs = Get-SsidLocations $Org.id $script:Headers
    if (-not $locs) { Write-Host 'No templates or wireless networks in this organization.' -ForegroundColor Yellow; return }
    $sel = Select-MultipleFromMenu -Items $locs -Title 'Templates/networks to report on' -Label $kindLabel
    if (-not $sel) { return }
    $showAll = Read-YesNo 'Show all 15 slots including disabled/unconfigured ones? (No = enabled SSIDs only)'

    $report = New-Object System.Collections.Generic.List[object]
    $by = Get-SsidsByLocation $sel $script:Headers
    foreach ($loc in $sel) {
        $r = $by[$loc.Id]
        if (-not $r.Ok) { Write-Warning "SSIDs of '$($loc.Name)': $($r.Error)"; continue }
        foreach ($s in $r.Ssids) {
            if (-not $showAll -and -not $s.enabled) { continue }
            $report.Add([pscustomobject][ordered]@{
                Kind              = $loc.Kind
                Location          = $loc.Name
                Number            = $s.number
                Slot              = $s.number + 1
                Name              = $s.name
                Enabled           = $s.enabled
                AuthMode          = $s.authMode
                EncryptionMode    = $s.encryptionMode
                WpaEncryptionMode = $s.wpaEncryptionMode
                IpAssignmentMode  = $s.ipAssignmentMode
                DefaultVlanId     = $s.defaultVlanId
                BandSelection     = $s.bandSelection
                Visible           = $s.visible
                MinBitrate        = $s.minBitrate
            })
        }
    }

    if ($report.Count -eq 0) { Write-Host 'No SSIDs found for this selection.' -ForegroundColor Yellow; return }
    $report | Format-Table Kind, Location, Slot, Name, Enabled, AuthMode, IpAssignmentMode, DefaultVlanId, BandSelection -AutoSize | Out-Host
    Write-Host "$($report.Count) SSID slot(s) in $($sel.Count) location(s). The PSK is never shown or exported." -ForegroundColor Cyan
    Write-Host 'Number = API number (0-14), Slot = number shown in the dashboard (1-15).' -ForegroundColor DarkGray

    if (Read-YesNo 'Export this report to CSV?') {
        $path = Join-Path (Get-Location) ("SsidReport_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $Org.name), (Get-Date))
        $report | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

#endregion

#region ================= [2] Copy =================

function ConvertTo-SsidBody([object]$Ssid, [string]$NewName, [bool]$Enabled, [bool]$SameOrg) {
    # Whitelist of writable fields (PUT /networks/{id}/wireless/ssids/{number}) that the GET also returns.
    # Read-only/ID fields (number, wlanIdentifier, adminSplashUrl, splashTimeout, localAuth, radiusEnabled,
    # radiusServers[].id, ...) are therefore never sent.
    $allowed = @(
        'enterpriseAdminAccess', 'ssidAdminAccessible', 'wpaEncryptionMode', 'dot11w', 'dot11r', 'dot11k',
        'splashPage', 'radiusProxyEnabled', 'radiusTestingEnabled', 'radiusCalledStationId',
        'radiusAuthenticationNasId', 'radiusServerTimeout', 'radiusServerAttemptsLimit',
        'radiusFallbackEnabled', 'radiusCoaEnabled', 'radiusFailoverPolicy', 'radiusLoadBalancingPolicy',
        'radiusAccountingEnabled', 'radiusAttributeForGroupPolicies', 'ipAssignmentMode', 'useVlanTagging',
        'defaultVlanId', 'walledGardenEnabled', 'walledGardenRanges', 'gre', 'radiusOverride', 'minBitrate',
        'bandSelection', 'perClientBandwidthLimitUp', 'perClientBandwidthLimitDown',
        'perSsidBandwidthLimitUp', 'perSsidBandwidthLimitDown', 'lanIsolationEnabled', 'visible',
        'availableOnAllAps', 'availabilityTags', 'mandatoryDhcpEnabled', 'adultContentFilteringEnabled',
        'dnsRewrite', 'speedBurst', 'namedVlans', 'security', 'localAuthFallback'
    )
    $body = [ordered]@{}
    $body['name']    = $NewName
    $body['enabled'] = $Enabled
    if ($Ssid.authMode) { $body['authMode'] = $Ssid.authMode }
    foreach ($k in $allowed) {
        $prop = $Ssid.PSObject.Properties[$k]
        if ($prop -and $null -ne $prop.Value) { $body[$k] = $prop.Value }
    }
    # PSK and PSK-only settings are only valid for authMode 'psk'
    if ($Ssid.authMode -eq 'psk') {
        if ($Ssid.psk)            { $body['psk'] = $Ssid.psk }
        if ($Ssid.encryptionMode) { $body['encryptionMode'] = $Ssid.encryptionMode }
    }
    if ($Ssid.splashPage -eq 'Google OAuth' -and $Ssid.oauth) { $body['oauth'] = $Ssid.oauth }
    # IDs that only exist in the source organization
    if ($SameOrg) {
        if ($Ssid.adaptivePolicyGroupId) { $body['adaptivePolicyGroupId'] = $Ssid.adaptivePolicyGroupId }
        if ($Ssid.campusGateway)         { $body['campusGateway'] = $Ssid.campusGateway }
    } else {
        $body.Remove('gre')
        if ($Ssid.adaptivePolicyGroupId -or $Ssid.campusGateway) {
            Write-Host '  (adaptive policy group / campus gateway / GRE settings are not copied to another organization)' -ForegroundColor DarkGray
        }
    }
    return $body
}

function Add-RadiusServerBody([object]$Body, [object]$Ssid, [string]$Property, [string]$Label) {
    # Re-creates the server list without the read-only 'id' and asks for the (never returned) secrets.
    $servers = @($Ssid.$Property)
    if (-not $servers -or $servers.Count -eq 0) { return $true }
    $list = @()
    foreach ($srv in $servers) {
        $secure = Read-Host "RADIUS secret for $Label server $($srv.host):$($srv.port) (empty = cancel)" -AsSecureString
        $secret = (New-Object System.Net.NetworkCredential('', $secure)).Password
        if ([string]::IsNullOrEmpty($secret)) { return $false }
        $entry = [ordered]@{ host = $srv.host; port = $srv.port; secret = $secret }
        foreach ($k in 'radsecEnabled', 'openRoamingCertificateId', 'caCertificate') {
            $p = $srv.PSObject.Properties[$k]
            if ($p -and $null -ne $p.Value) { $entry[$k] = $p.Value }
        }
        $list += $entry
    }
    $Body[$Property] = $list
    return $true
}

function Copy-SsidAcrossOrgs([object[]]$Orgs) {
    $srcHeaders = $script:Headers
    $kindLabel  = { param($l) "[$($l.Kind)] $($l.Name)" }

    Write-Host "`nNote: the PSK is copied as returned by the API. RADIUS secrets are NOT returned by the API," -ForegroundColor Yellow
    Write-Host '      so you will be asked to re-enter them if the SSID uses RADIUS.' -ForegroundColor Yellow

    # ---- Source ----
    $srcOrg = if ($Orgs.Count -eq 1) { $Orgs[0] } else {
        Select-FromMenu -Items $Orgs -Title 'SOURCE organization' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $srcOrg) { return }

    $srcLocs = Get-SsidLocations $srcOrg.id $srcHeaders
    if (-not $srcLocs) { Write-Host 'No templates or wireless networks in this organization.' -ForegroundColor Yellow; return }
    $srcLoc = Select-FromMenu -Items $srcLocs -Title "SOURCE template/network in '$($srcOrg.name)'" -Label $kindLabel -AllowBack
    if (-not $srcLoc) { return }

    $srcSsids = @()
    try { $srcSsids = @(Get-Ssids $srcLoc.Id $srcHeaders | Where-Object { Test-SsidConfigured $_ }) }
    catch { Write-Host "Could not read SSIDs: $_" -ForegroundColor Red; return }
    if (-not $srcSsids) { Write-Host "No configured SSIDs in '$($srcLoc.Name)'." -ForegroundColor Yellow; return }
    $ssid = Select-FromMenu -Items $srcSsids -Title "SSID to copy from '$($srcLoc.Name)'" -AllowBack -Label {
        param($s) "Slot $($s.number + 1): $($s.name)  (enabled: $($s.enabled), auth: $($s.authMode))"
    }
    if (-not $ssid) { return }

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
    $sameOrg = ($dstOrg.id -eq $srcOrg.id)

    $dstLocs = Get-SsidLocations $dstOrg.id $dstHeaders
    if (-not $dstLocs) { Write-Host 'No templates or wireless networks in the target organization.' -ForegroundColor Yellow; return }
    $targets = Select-MultipleFromMenu -Items $dstLocs -Title "TARGET template(s)/network(s) in '$($dstOrg.name)'" -Label $kindLabel
    if (-not $targets) { return }

    $slotText = Read-Host "Target slot 1-15 (Enter = same slot, $($ssid.number + 1))"
    $slot = [int]$ssid.number   # API number (0-based)
    if (-not [string]::IsNullOrWhiteSpace($slotText)) {
        $n = 0
        if (-not ([int]::TryParse($slotText, [ref]$n) -and $n -ge 1 -and $n -le 15)) {
            Write-Host 'Invalid slot.' -ForegroundColor Yellow; return
        }
        $slot = $n - 1
    }
    $newName = Read-Host "SSID name in target (Enter = '$($ssid.name)')"
    if ([string]::IsNullOrWhiteSpace($newName)) { $newName = $ssid.name }
    $enabled = Read-YesNo 'Enable the SSID in the target(s)?' ([bool]$ssid.enabled)

    # ---- Body (asks for RADIUS secrets if needed) ----
    $body = ConvertTo-SsidBody $ssid $newName $enabled $sameOrg
    if (-not (Add-RadiusServerBody $body $ssid 'radiusServers' 'authentication')) { Write-Host 'Cancelled.' -ForegroundColor Yellow; return }
    if ($ssid.radiusAccountingEnabled -and -not (Add-RadiusServerBody $body $ssid 'radiusAccountingServers' 'accounting')) {
        Write-Host 'Cancelled.' -ForegroundColor Yellow; return
    }

    # ---- Plan ----
    $dstSsids = Get-SsidsByLocation $targets $dstHeaders 'Reading target SSIDs'
    $plan = foreach ($t in $targets) {
        $existing = $null
        $err = ''
        $rd = $dstSsids[$t.Id]
        if ($rd.Ok) { $existing = $rd.Ssids | Where-Object { $_.number -eq $slot } | Select-Object -First 1 }
        else { $err = "$($rd.Error)"; Write-Warning "Could not read SSIDs of '$($t.Name)': $err" }
        $action = 'Create'
        if ($err) { $action = 'Skip (read error)' }
        elseif ($sameOrg -and $t.Id -eq $srcLoc.Id -and $slot -eq $ssid.number) { $action = 'Skip (same as source)' }
        elseif ($existing -and (Test-SsidConfigured $existing)) { $action = 'Overwrite' }
        [pscustomobject]@{
            Kind     = $t.Kind
            Target   = $t.Name
            TargetId = $t.Id
            Slot     = $slot + 1
            Existing = if ($existing) { $existing.name } else { '' }
            Action   = $action
            Result   = ''
        }
    }

    Write-Host "`nCopy SSID '$($ssid.name)' (slot $($ssid.number + 1)) from [$($srcLoc.Kind)] $($srcLoc.Name) ($($srcOrg.name))" -ForegroundColor Cyan
    Write-Host "  -> as '$newName' in slot $($slot + 1) of $($dstOrg.name), enabled: $enabled" -ForegroundColor Cyan
    $plan | Format-Table Kind, Target, Slot, Existing, Action -AutoSize | Out-Host
    if (@($plan | Where-Object Action -eq 'Overwrite').Count -gt 0) {
        Write-Host 'WARNING: slots marked Overwrite are replaced with the copied settings.' -ForegroundColor Yellow
    }

    $todo = @($plan | Where-Object { $_.Action -in 'Create', 'Overwrite' })
    if (-not $todo) { Write-Host 'Nothing to do.' -ForegroundColor Green; return }

    if (-not (Read-YesNo 'Apply this copy?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    # ---- Apply ----
    $res = Invoke-MerakiParallel -Activity 'Copying SSID' -Headers $dstHeaders -Requests @(
        $todo | ForEach-Object {
            @{ Key = $_.TargetId; Method = 'PUT'; Path = "/networks/$($_.TargetId)/wireless/ssids/$slot"; Body = $body }
        })
    foreach ($item in $todo) {
        $r = $res[$item.TargetId]
        if ($r -and $r.Ok) { $item.Result = 'OK' }
        else {
            $err = if ($r) { $r.Error } else { 'No result' }
            $item.Result = "FAILED: $err"
            Write-Warning "$($item.Target): $err"
        }
    }
    $logRows = New-Object System.Collections.Generic.List[object]
    foreach ($item in $todo) {
        $logRows.Add([pscustomobject]@{
            Timestamp = (Get-Date).ToString('s'); Org = $dstOrg.name; Target = $item.Target
            Item      = "SSID slot $($slot + 1)"
            OldValue  = $item.Existing
            NewValue  = "$newName (copied from $($srcOrg.name) / $($srcLoc.Name) / slot $($ssid.number + 1))"
            Result    = $item.Result
        })
    }

    $plan | Format-Table Kind, Target, Slot, Action, Result -AutoSize -Wrap | Out-Host
    $failed = @($todo | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "Done. Succeeded: $($todo.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    Write-ChangeLog $logRows $dstOrg.name
}

#endregion

#region ================= [3] Change PSK / [4] Enable-disable =================

function Select-SsidNameTargets([object]$Org, [string]$Title, [scriptblock]$Filter) {
    # Lets the user pick an SSID name and then the templates/networks that have an SSID with that name.
    # Returns @{ Name; Rows } or $null.
    $locs = Get-SsidLocations $Org.id $script:Headers
    if (-not $locs) { Write-Host 'No templates or wireless networks in this organization.' -ForegroundColor Yellow; return $null }
    Write-Host "Reading SSIDs of $($locs.Count) template(s)/network(s)..." -ForegroundColor DarkGray
    $rows = @(Get-OrgSsidRows $locs | Where-Object $Filter)
    if (-not $rows) { Write-Host 'No matching SSIDs found.' -ForegroundColor Yellow; return $null }

    $names = @($rows | Group-Object Name | Sort-Object Name | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Count = $_.Count } })
    $pick = Select-FromMenu -Items $names -Title $Title -AllowBack -Label { param($n) "$($n.Name)  ($($n.Count) location(s))" }
    if (-not $pick) { return $null }

    $cand = @($rows | Where-Object { $_.Name -eq $pick.Name })
    $sel = Select-MultipleFromMenu -Items $cand -Title "Templates/networks with SSID '$($pick.Name)'" -Label {
        param($r) "[$($r.Kind)] $($r.Location)  (slot $($r.Number + 1), enabled: $($r.Enabled))"
    }
    if (-not $sel) { return $null }
    return @{ Name = $pick.Name; Rows = @($sel) }
}

function Invoke-PskChange([object]$Org) {
    $r = Select-SsidNameTargets $Org 'SSID (name) whose PSK should change' { $_.AuthMode -eq 'psk' }
    if (-not $r) { return }

    $psk = Read-NewPsk
    if (-not $psk) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    $plan = foreach ($row in $r.Rows) {
        [pscustomobject]@{
            Kind = $row.Kind; Target = $row.Location; TargetId = $row.LocationId
            Slot = $row.Number + 1; Number = $row.Number; SSID = $row.Name
            OldPsk = '***'; NewPsk = '***'; Result = ''
        }
    }
    Write-Host "`nSet a new PSK on SSID '$($r.Name)' (value hidden):" -ForegroundColor Cyan
    $plan | Format-Table Kind, Target, Slot, SSID, OldPsk, NewPsk -AutoSize | Out-Host
    Write-Host 'Clients using the old key will be disconnected until they are updated.' -ForegroundColor Yellow

    if (-not (Read-YesNo "Apply the new PSK to $($plan.Count) location(s)?")) {
        Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return
    }

    $res = Invoke-MerakiParallel -Activity 'Setting PSK' -Requests @(
        $plan | ForEach-Object {
            @{ Key = "$($_.TargetId)|$($_.Number)"; Method = 'PUT'
               Path = "/networks/$($_.TargetId)/wireless/ssids/$($_.Number)"; Body = @{ psk = $psk } }
        })
    foreach ($item in $plan) {
        $rr = $res["$($item.TargetId)|$($item.Number)"]
        if ($rr -and $rr.Ok) { $item.Result = 'OK' }
        else {
            $err = if ($rr) { $rr.Error } else { 'No result' }
            $item.Result = ("FAILED: $err").Replace($psk, '***')
            Write-Warning "$($item.Target): $($item.Result)"
        }
    }
    $res = $null
    $psk = $null

    $now = (Get-Date).ToString('s')
    $logRows = $plan | ForEach-Object {
        [pscustomobject]@{ Timestamp = $now; Org = $Org.name; Target = $_.Target
            Item = "SSID '$($_.SSID)' slot $($_.Slot) PSK"; OldValue = '***'; NewValue = '***'; Result = $_.Result }
    }
    $failed = @($plan | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "Done. Succeeded: $($plan.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    Write-ChangeLog $logRows $Org.name
}

function Invoke-SsidEnableDisable([object]$Org) {
    $r = Select-SsidNameTargets $Org 'SSID (name) to enable or disable' { $true }
    if (-not $r) { return }

    $mode = Select-FromMenu -Items @('Enable', 'Disable') -Title "Action for SSID '$($r.Name)'" -Label { param($m) $m } -AllowBack
    if (-not $mode) { return }
    $newState = ($mode -eq 'Enable')

    $plan = foreach ($row in $r.Rows) {
        [pscustomobject]@{
            Kind = $row.Kind; Target = $row.Location; TargetId = $row.LocationId
            Slot = $row.Number + 1; Number = $row.Number; SSID = $row.Name
            Current = [bool]$row.Enabled; New = $newState
            Action = if ([bool]$row.Enabled -eq $newState) { 'Skip (already)' } else { $mode }
            Result = ''
        }
    }
    Write-Host ''
    $plan | Format-Table Kind, Target, Slot, SSID, Current, New, Action -AutoSize | Out-Host
    $todo = @($plan | Where-Object { $_.Action -eq $mode })
    if (-not $todo) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }
    if (-not $newState) { Write-Host 'Disabling an SSID disconnects all of its clients.' -ForegroundColor Yellow }

    if (-not (Read-YesNo "$mode SSID '$($r.Name)' in $($todo.Count) location(s)?")) {
        Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return
    }

    $res = Invoke-MerakiParallel -Activity "$mode SSID" -Requests @(
        $todo | ForEach-Object {
            @{ Key = "$($_.TargetId)|$($_.Number)"; Method = 'PUT'
               Path = "/networks/$($_.TargetId)/wireless/ssids/$($_.Number)"; Body = @{ enabled = $newState } }
        })
    foreach ($item in $todo) {
        $rr = $res["$($item.TargetId)|$($item.Number)"]
        if ($rr -and $rr.Ok) { $item.Result = 'OK' }
        else {
            $err = if ($rr) { $rr.Error } else { 'No result' }
            $item.Result = "FAILED: $err"
            Write-Warning "$($item.Target): $err"
        }
    }

    $now = (Get-Date).ToString('s')
    $logRows = $todo | ForEach-Object {
        [pscustomobject]@{ Timestamp = $now; Org = $Org.name; Target = $_.Target
            Item = "SSID '$($_.SSID)' slot $($_.Slot) enabled"; OldValue = "$($_.Current)"; NewValue = "$($_.New)"; Result = $_.Result }
    }
    $failed = @($todo | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "Done. Succeeded: $($todo.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    Write-ChangeLog $logRows $Org.name
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki SSID Tool'                   -ForegroundColor Cyan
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
    Write-Host '  [1] View (read-only)    - SSIDs and their main settings'
    Write-Host '  [2] Copy                - copy an SSID to other templates/networks/organizations'
    Write-Host '  [3] Change PSK          - set a new PSK on an SSID by name'
    Write-Host '  [4] Enable/disable      - enable or disable an SSID by name'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-SsidReport $org }
            '^2$'    { Copy-SsidAcrossOrgs $orgs }
            '^3$'    { Invoke-PskChange $org }
            '^4$'    { Invoke-SsidEnableDisable $org }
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
