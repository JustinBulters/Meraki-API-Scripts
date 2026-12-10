# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki RF profile tool (v2 - faster).

.DESCRIPTION
    Run the script and follow the menus:

      [1] View only  - report which RF profile every AP is using (read-only, GET requests only)
      [2] Change     - pick a configuration template + one of its RF profiles and assign it
                       to every AP in all networks bound to that template
      [3] Copy       - copy an RF profile from one organization/template/network to one or
                       more templates/networks in another (or the same) organization.
                       A second API key can be entered for the target organization.
      [Q] Quit

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    What is faster than v1:
      - The RF profile of every AP is read with ONE org-wide call
        (/organizations/{id}/wireless/rfProfiles/assignments/byDevice) instead of one call per AP.
        If that endpoint is not available, it falls back to per-AP calls, run in parallel.
      - Per-network RF profile lookups and the per-AP changes run in parallel
        (runspace pool, see -MaxParallel), with Retry-After aware 429 handling.
      - Network and template lists are cached per organization for the session.
      - Invoke-WebRequest's own progress bar is suppressed (a big slowdown on PowerShell 5.1),
        and the .NET connection limit (2 per host on 5.1) is raised.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-RfProfileTool-v2.ps1

.EXAMPLE
    .\Meraki-RfProfileTool-v2.ps1 -MaxParallel 4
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

function Get-AllNetworks([string]$OrgId) {
    # Cached per org (primary API key only)
    $k = "networks|$OrgId"
    if (-not $script:Cache.ContainsKey($k)) {
        $script:Cache[$k] = @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages)
    }
    return $script:Cache[$k]
}

function Get-WirelessNetworks([string]$OrgId) {
    @(Get-AllNetworks $OrgId | Where-Object { $_.productTypes -contains 'wireless' })
}

function Get-Templates([string]$OrgId) {
    $k = "templates|$OrgId"
    if (-not $script:Cache.ContainsKey($k)) {
        $script:Cache[$k] = @(Invoke-Meraki -Path "/organizations/$OrgId/configTemplates")
    }
    return $script:Cache[$k]
}

function Get-WirelessDevices([string]$OrgId, [hashtable]$NetById) {
    @(Invoke-Meraki -Path "/organizations/$OrgId/devices?productTypes[]=wireless&perPage=1000" -AllPages |
        Where-Object { $NetById.ContainsKey($_.networkId) })
}

function Get-RfProfilesByNetwork([string[]]$NetworkIds, [string]$Activity = 'Reading RF profiles') {
    # networkId/templateId -> @(profiles), fetched in parallel. Failed lookups map to @().
    $ids = @($NetworkIds | Where-Object { $_ } | Sort-Object -Unique)
    $res = Invoke-MerakiParallel -Activity $Activity -Requests @(
        $ids | ForEach-Object { @{ Key = $_; Path = "/networks/$_/wireless/rfProfiles" } })
    $map = @{}
    foreach ($id in $ids) {
        $r = $res[$id]
        $map[$id] = if ($r -and $r.Ok) { @($r.Data | Where-Object { $_ }) } else { @() }
    }
    return $map
}

function Get-ApRfState {
    <#
        Returns serial -> [pscustomobject]@{ Id; Name; Source } where Source is
        'Assigned', 'Default' (the network's indoor/outdoor default profile),
        'Inherited' (no profile assigned) or 'Error'.

        Fast path: one org-wide call. Fallback: per-AP radio settings in parallel.
    #>
    param([string]$OrgId, [object[]]$Aps, [object[]]$Networks)

    $state = @{}
    try {
        Write-Host 'Reading RF profile assignments (org-wide)...' -ForegroundColor DarkGray
        $pages = Invoke-Meraki -Path "/organizations/$OrgId/wireless/rfProfiles/assignments/byDevice?perPage=1000" -AllPages
        # The response can be a plain array or wrapped as { items: [...], meta: {...} } per page
        $rows = foreach ($pg in @($pages)) {
            if ($pg -and $pg.PSObject.Properties['items']) { @($pg.items) } else { $pg }
        }
        $parsed = 0
        foreach ($row in $rows) {
            if (-not $row) { continue }
            $serial = if ($row.serial) { $row.serial } elseif ($row.device -and $row.device.serial) { $row.device.serial } else { $null }
            if (-not $serial) { continue }
            $parsed++
            $p = $row.rfProfile
            $state[$serial] = if (-not $p -or -not $p.id) {
                [pscustomobject]@{ Id = $null; Name = 'Default (built-in)'; Source = 'Inherited' }
            } elseif ($p.isIndoorDefault -or $p.isOutdoorDefault) {
                [pscustomobject]@{ Id = $p.id; Name = $p.name; Source = 'Default' }
            } else {
                [pscustomobject]@{ Id = $p.id; Name = $p.name; Source = 'Assigned' }
            }
        }
        if ($parsed -eq 0 -and @($rows).Count -gt 0) {
            $sample = (@($rows)[0] | ConvertTo-Json -Depth 4 -Compress)
            if ($sample.Length -gt 300) { $sample = $sample.Substring(0, 300) + '...' }
            throw "unexpected response format: $sample"
        }
        Write-Host "  Got the RF profile of $parsed AP(s) in one go." -ForegroundColor DarkGray
        # Any AP the bulk call did not return: read it individually below
        $missing = @($Aps | Where-Object { -not $state.ContainsKey($_.serial) })
        if (-not $missing) { return $state }
        $Aps = $missing
    } catch {
        Write-Host "Org-wide read failed ($($_.ToString().Split([Environment]::NewLine)[0])); reading APs one by one in parallel." -ForegroundColor DarkYellow
    }

    # ---- Fallback: per-network profiles + per-AP radio settings, all in parallel ----
    $netIds = @($Aps | ForEach-Object { $_.networkId })
    $tplIds = @($Networks | Where-Object { $netIds -contains $_.id -and $_.configTemplateId } |
                ForEach-Object { $_.configTemplateId })
    $profilesBy = Get-RfProfilesByNetwork (@($netIds) + @($tplIds))

    $netById = @{}
    $Networks | ForEach-Object { $netById[$_.id] = $_ }
    $profileName = @{}
    $defaults    = @{}
    foreach ($nid in ($netIds | Sort-Object -Unique)) {
        $profiles = @($profilesBy[$nid])
        $tid = $netById[$nid].configTemplateId
        if ($tid -and $profilesBy.ContainsKey($tid)) { $profiles += $profilesBy[$tid] }
        foreach ($p in $profiles) { $profileName[$p.id] = $p.name }
        $in  = $profiles | Where-Object { $_.isIndoorDefault }  | Select-Object -First 1
        $out = $profiles | Where-Object { $_.isOutdoorDefault } | Select-Object -First 1
        $defaults[$nid] = "Default (in: $(if ($in) { $in.name } else { 'Basic Indoor (built-in)' }) / out: $(if ($out) { $out.name } else { 'Basic Outdoor (built-in)' }))"
    }

    $radio = Invoke-MerakiParallel -Activity 'Reading AP radio settings' -Requests @(
        $Aps | ForEach-Object { @{ Key = $_.serial; Path = "/devices/$($_.serial)/wireless/radio/settings" } })

    foreach ($ap in $Aps) {
        $r = $radio[$ap.serial]
        $state[$ap.serial] = if (-not $r -or -not $r.Ok) {
            if ($r) { Write-Warning "Radio settings for $($ap.serial): $($r.Error)" }
            [pscustomobject]@{ Id = '?'; Name = 'Error reading'; Source = 'Error' }
        } elseif ($r.Data.rfProfileId) {
            $id = $r.Data.rfProfileId
            [pscustomobject]@{ Id = $id; Name = $(if ($profileName.ContainsKey($id)) { $profileName[$id] } else { "Unknown ($id)" }); Source = 'Assigned' }
        } else {
            [pscustomobject]@{ Id = $null; Name = $defaults[$ap.networkId]; Source = 'Inherited' }
        }
    }
    return $state
}

#endregion

#region ================= [1] View only =================

function Show-Report([string]$OrgId) {
    $networks  = Get-WirelessNetworks $OrgId
    $templates = Get-Templates $OrgId
    $tplName = @{}
    $templates | ForEach-Object { $tplName[$_.id] = $_.name }

    # Scope
    $scopes = @([pscustomobject]@{ Name = 'All wireless networks'; Id = $null })
    $scopes += $templates | ForEach-Object { [pscustomobject]@{ Name = "Template: $($_.name)"; Id = $_.id } }
    $scope = Select-FromMenu -Items $scopes -Title 'Report scope' -Label { param($s) $s.Name } -AllowBack
    if (-not $scope) { return }
    if ($scope.Id) { $networks = @($networks | Where-Object { $_.configTemplateId -eq $scope.Id }) }
    if (-not $networks) { Write-Host 'No wireless networks in this scope.' -ForegroundColor Yellow; return }

    $netById = @{}
    $networks | ForEach-Object { $netById[$_.id] = $_ }
    $aps = Get-WirelessDevices $OrgId $netById
    if (-not $aps) { Write-Host 'No APs in this scope.' -ForegroundColor Yellow; return }
    Write-Host "$($aps.Count) AP(s) in $($networks.Count) network(s)." -ForegroundColor DarkGray

    $sw    = [Diagnostics.Stopwatch]::StartNew()
    $state = Get-ApRfState -OrgId $OrgId -Aps $aps -Networks $networks

    $report = foreach ($ap in $aps) {
        $net = $netById[$ap.networkId]
        $s   = $state[$ap.serial]
        [pscustomobject]@{
            Network   = $net.name
            Template  = if ($net.configTemplateId -and $tplName.ContainsKey($net.configTemplateId)) { $tplName[$net.configTemplateId] } else { '' }
            AP        = if ($ap.name) { $ap.name } else { $ap.mac }
            Serial    = $ap.serial
            Model     = $ap.model
            RfProfile = $s.Name
            Source    = $s.Source
        }
    }
    Write-Host ("Read in {0:N1} s." -f $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray

    $report | Sort-Object Network, AP | Format-Table Network, Template, AP, Model, RfProfile, Source -AutoSize | Out-Host

    Write-Host 'Summary per RF profile' -ForegroundColor Cyan
    $report | Group-Object RfProfile | Sort-Object Count -Descending |
        Select-Object Count, @{n = 'RF profile'; e = { $_.Name } } | Format-Table -AutoSize | Out-Host

    $distinct = @($report | Select-Object -ExpandProperty RfProfile -Unique)
    if ($distinct.Count -eq 1) {
        Write-Host "All $($report.Count) APs use the same RF profile: $($distinct[0])" -ForegroundColor Green
    } else {
        Write-Host "APs are using $($distinct.Count) different RF profiles." -ForegroundColor Yellow
    }

    if (Read-YesNo 'Export this report to CSV?') {
        $path = Join-Path (Get-Location) ("rf-report-{0:yyyyMMdd-HHmmss}.csv" -f (Get-Date))
        $report | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

#endregion

#region ================= [2] Change =================

function Invoke-Change([string]$OrgId) {
    # Template
    $templates = Get-Templates $OrgId
    if (-not $templates) { Write-Host 'No configuration templates in this organization.' -ForegroundColor Yellow; return }
    $template = Select-FromMenu -Items $templates -Title 'Select configuration template' `
        -Label { param($t) $t.name } -AllowBack
    if (-not $template) { return }

    # RF profile
    $profiles = @(Invoke-Meraki -Path "/networks/$($template.id)/wireless/rfProfiles")
    if (-not $profiles) {
        Write-Host "Template '$($template.name)' has no RF profiles. Create one in the template under Wireless > Radio settings first." -ForegroundColor Yellow
        return
    }
    $rf = Select-FromMenu -Items $profiles -Title "RF profiles in '$($template.name)'" -AllowBack -Label {
        param($p)
        $flags = @()
        if ($p.isIndoorDefault)  { $flags += 'indoor default' }
        if ($p.isOutdoorDefault) { $flags += 'outdoor default' }
        $suffix = if ($flags) { "  [$($flags -join ', ')]" } else { '' }
        "$($p.name)  (band: $($p.bandSelectionType))$suffix"
    }
    if (-not $rf) { return }

    # Options
    $exclude = @()
    if (Read-YesNo 'Skip outdoor APs (models MR7*, MR8*, CW917*)?' $true) {
        $exclude = @('MR7*', 'MR8*', 'CW917*')
    }
    $extra = Read-Host 'Other model patterns to skip, comma separated (Enter for none)'
    if ($extra) { $exclude += ($extra -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $setDefault = Read-YesNo "Also try to set '$($rf.name)' as the template's indoor default (for new APs)?"

    # Bound networks + APs
    $bound = @(Get-WirelessNetworks $OrgId | Where-Object { $_.configTemplateId -eq $template.id })
    if (-not $bound) { Write-Host 'No wireless networks are bound to this template.' -ForegroundColor Yellow; return }
    $netById = @{}
    $bound | ForEach-Object { $netById[$_.id] = $_ }

    $sw = [Diagnostics.Stopwatch]::StartNew()

    # Bound networks can have their own ID for the template's RF profile: look it up by name (parallel)
    $profilesBy = Get-RfProfilesByNetwork @($bound | ForEach-Object { $_.id }) 'Reading RF profiles of bound networks'
    $rfIdByNet = @{}
    foreach ($net in $bound) {
        $local = $profilesBy[$net.id] | Where-Object { $_.name -eq $rf.name } | Select-Object -First 1
        $rfIdByNet[$net.id] = if ($local) { $local.id } else { $rf.id }
    }

    $aps = Get-WirelessDevices $OrgId $netById
    Write-Host "Reading RF state of $($aps.Count) AP(s) in $($bound.Count) network(s)..." -ForegroundColor DarkGray
    $state = Get-ApRfState -OrgId $OrgId -Aps $aps -Networks $bound

    $plan = foreach ($ap in $aps) {
        $excluded = $false
        foreach ($pattern in $exclude) { if ($ap.model -like $pattern) { $excluded = $true; break } }
        $s        = $state[$ap.serial]
        $current  = if ($excluded -or -not $s) { $null } else { $s.Id }
        $targetId = $rfIdByNet[$ap.networkId]
        # Only count as 'Already set' when the profile is explicitly assigned; an AP that merely
        # inherits the default is pinned to the profile as well, as in v1.
        $isSet = (-not $excluded) -and $s -and $s.Source -eq 'Assigned' -and
                 ($current -eq $targetId -or $current -eq $rf.id -or $s.Name -eq $rf.name)

        [pscustomobject]@{
            Network          = $netById[$ap.networkId].name
            AP               = if ($ap.name) { $ap.name } else { $ap.mac }
            Serial           = $ap.serial
            Model            = $ap.model
            CurrentProfileId = $current
            TargetProfileId  = $targetId
            Action           = if ($excluded) { 'Skip (excluded)' } elseif ($isSet) { 'Already set' } else { 'Assign' }
            Result           = ''
        }
    }
    Write-Host ("Plan built in {0:N1} s." -f $sw.Elapsed.TotalSeconds) -ForegroundColor DarkGray

    $plan | Sort-Object Network, AP | Format-Table Network, AP, Model, Action -AutoSize | Out-Host
    $toChange = @($plan | Where-Object Action -eq 'Assign')
    Write-Host ("Template: {0}   Profile: {1}" -f $template.name, $rf.name) -ForegroundColor Cyan
    Write-Host ("Assign: {0}   Already set: {1}   Excluded: {2}" -f $toChange.Count,
        @($plan | Where-Object Action -eq 'Already set').Count,
        @($plan | Where-Object Action -like 'Skip*').Count) -ForegroundColor Cyan

    if (-not $toChange -and -not $setDefault) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    $answer = Read-Host "`nType YES to apply these changes (anything else cancels)"
    if ($answer -cne 'YES') { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    if ($setDefault) {
        try {
            Invoke-Meraki -Method PUT -Path "/networks/$($template.id)/wireless/rfProfiles/$($rf.id)" `
                -Body @{ isIndoorDefault = $true } | Out-Null
            Write-Host "Template indoor default set to '$($rf.name)'." -ForegroundColor Green
        } catch {
            Write-Warning "Could not set template default (the API may not allow this on templates): $_"
        }
    }

    $sw.Restart()
    $res = Invoke-MerakiParallel -Activity "Assigning '$($rf.name)'" -Requests @(
        $toChange | ForEach-Object {
            @{ Key = $_.Serial; Method = 'PUT'; Path = "/devices/$($_.Serial)/wireless/radio/settings"
               Body = @{ rfProfileId = $_.TargetProfileId } }
        })
    foreach ($item in $toChange) {
        $r = $res[$item.Serial]
        if ($r -and $r.Ok) { $item.Result = 'OK' }
        else {
            $err = if ($r) { $r.Error } else { 'No result' }
            $item.Result = "FAILED: $err"
            Write-Warning "$($item.Serial): $err"
        }
    }

    $ok     = @($toChange | Where-Object Result -eq 'OK').Count
    $failed = @($toChange | Where-Object Result -like 'FAILED*').Count
    Write-Host ("`nDone in {0:N1} s. Changed: {1}   Failed: {2}" -f $sw.Elapsed.TotalSeconds, $ok, $failed) `
        -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })

    $log = Join-Path (Get-Location) ("rf-change-{0:yyyyMMdd-HHmmss}.csv" -f (Get-Date))
    $plan | Select-Object Network, AP, Serial, Model, CurrentProfileId, TargetProfileId, Action, Result,
        @{n = 'Template'; e = { $template.name } }, @{n = 'NewProfile'; e = { $rf.name } } |
        ConvertTo-SafeCsvRow | Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Log written to $log" -ForegroundColor Green
}

#endregion

#region ================= [3] Copy between organizations =================

function Get-RfLocations([string]$OrgId, [hashtable]$Headers) {
    # Places that own RF profiles: configuration templates and wireless networks that are
    # NOT bound to a template (bound networks get their profiles from the template).
    $primary = (-not $Headers) -or ($Headers -eq $script:Headers)
    $items = @()
    try {
        $tpls = if ($primary) { Get-Templates $OrgId } else { Invoke-Meraki -Path "/organizations/$OrgId/configTemplates" -Headers $Headers }
        $items += $tpls | ForEach-Object { [pscustomobject]@{ Kind = 'Template'; Name = $_.name; Id = $_.id } }
    } catch { Write-Warning "Could not read templates: $_" }
    $nets = if ($primary) { Get-AllNetworks $OrgId } else { Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages -Headers $Headers }
    $items += $nets |
        Where-Object { $_.productTypes -contains 'wireless' -and -not $_.isBoundToConfigTemplate } |
        ForEach-Object { [pscustomobject]@{ Kind = 'Network'; Name = $_.name; Id = $_.id } }
    return @($items | Sort-Object Kind, Name)
}

function ConvertTo-RfProfileBody([object]$RfProfile, [string]$NewName, [bool]$SetDefault) {
    # Copy every setting except read-only/identity fields and the default flags.
    $skip = @('id', 'networkId', 'isIndoorDefault', 'isOutdoorDefault')
    $body = [ordered]@{}
    foreach ($p in $RfProfile.PSObject.Properties) {
        if ($skip -notcontains $p.Name -and $null -ne $p.Value) { $body[$p.Name] = $p.Value }
    }
    # Per-SSID settings may contain the (read-only) SSID name; the target's SSIDs have their own.
    if ($body.Contains('perSsidSettings') -and $body['perSsidSettings']) {
        $clone = $body['perSsidSettings'] | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        foreach ($ssid in $clone.PSObject.Properties) {
            if ($ssid.Value -and $ssid.Value.PSObject.Properties['name']) {
                $ssid.Value.PSObject.Properties.Remove('name')
            }
        }
        $body['perSsidSettings'] = $clone
    }
    $body['name'] = $NewName
    if ($SetDefault) { $body['isIndoorDefault'] = $true }
    return $body
}

function Copy-RfProfileAcrossOrgs([object[]]$Orgs) {
    $srcHeaders = $script:Headers
    $kindLabel  = { param($l) "[$($l.Kind)] $($l.Name)" }

    # ---- Source ----
    $srcOrg = if ($Orgs.Count -eq 1) { $Orgs[0] } else {
        Select-FromMenu -Items $Orgs -Title 'SOURCE organization' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $srcOrg) { return }

    $srcLocs = Get-RfLocations $srcOrg.id $srcHeaders
    if (-not $srcLocs) { Write-Host 'No templates or wireless networks in this organization.' -ForegroundColor Yellow; return }
    $srcLoc = Select-FromMenu -Items $srcLocs -Title "SOURCE template/network in '$($srcOrg.name)'" -Label $kindLabel -AllowBack
    if (-not $srcLoc) { return }

    $profiles = @()
    try { $profiles = @(Invoke-Meraki -Path "/networks/$($srcLoc.Id)/wireless/rfProfiles" -Headers $srcHeaders) }
    catch { Write-Host "Could not read RF profiles: $_" -ForegroundColor Red; return }
    if (-not $profiles) { Write-Host "No custom RF profiles in '$($srcLoc.Name)'." -ForegroundColor Yellow; return }

    $rf = Select-FromMenu -Items $profiles -Title "RF profile to copy from '$($srcLoc.Name)'" -AllowBack `
        -Label { param($p) "$($p.name)  (band: $($p.bandSelectionType))" }
    if (-not $rf) { return }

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

    $dstLocs = @(Get-RfLocations $dstOrg.id $dstHeaders | Where-Object { $_.Id -ne $srcLoc.Id })
    if (-not $dstLocs) { Write-Host 'No templates or wireless networks in the target organization.' -ForegroundColor Yellow; return }
    $targets = Select-MultipleFromMenu -Items $dstLocs -Title "TARGET template(s)/network(s) in '$($dstOrg.name)'" -Label $kindLabel
    if (-not $targets) { return }

    $newName = Read-Host "Profile name in target (Enter = '$($rf.name)')"
    if ([string]::IsNullOrWhiteSpace($newName)) { $newName = $rf.name }
    $setDefault = Read-YesNo 'Set it as the indoor default in the target(s)?'

    $body = ConvertTo-RfProfileBody $rf $newName $setDefault

    # ---- Plan (existing profiles of all targets read in parallel) ----
    $existingRes = Invoke-MerakiParallel -Headers $dstHeaders -Activity 'Checking target RF profiles' -Requests @(
        $targets | ForEach-Object { @{ Key = $_.Id; Path = "/networks/$($_.Id)/wireless/rfProfiles" } })
    $plan = foreach ($t in $targets) {
        $existing = $null
        $r = $existingRes[$t.Id]
        if ($r -and $r.Ok) {
            $existing = @($r.Data) | Where-Object { $_ -and $_.name -eq $newName } | Select-Object -First 1
        } else {
            Write-Warning "Could not read RF profiles of '$($t.Name)': $(if ($r) { $r.Error })"
        }
        [pscustomobject]@{
            Kind       = $t.Kind
            Target     = $t.Name
            TargetId   = $t.Id
            ExistingId = if ($existing) { $existing.id } else { $null }
            Action     = if ($existing) { 'Overwrite?' } else { 'Create' }
            Result     = ''
        }
    }

    $conflicts = @($plan | Where-Object { $_.ExistingId })
    if ($conflicts) {
        Write-Host "`n$($conflicts.Count) target(s) already have a profile named '$newName'." -ForegroundColor Yellow
        $overwrite = Read-YesNo 'Overwrite those with the copied settings?'
        foreach ($c in $conflicts) { $c.Action = if ($overwrite) { 'Overwrite' } else { 'Skip (exists)' } }
    }

    Write-Host "`nCopy '$($rf.name)' from [$($srcLoc.Kind)] $($srcLoc.Name) ($($srcOrg.name))" -ForegroundColor Cyan
    Write-Host "  -> as '$newName' in $($dstOrg.name)$(if ($setDefault) { ', set as indoor default' })" -ForegroundColor Cyan
    $plan | Format-Table Kind, Target, Action -AutoSize | Out-Host
    Write-Host 'Note: auto-channel lists are checked against the target country. Channels the target does not allow are removed automatically and reported in the result.' -ForegroundColor DarkGray

    $todo = @($plan | Where-Object { $_.Action -in 'Create', 'Overwrite' })
    if (-not $todo) { Write-Host 'Nothing to do.' -ForegroundColor Green; return }

    $answer = Read-Host "`nType YES to apply (anything else cancels)"
    if ($answer -cne 'YES') { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    # ---- Apply ----
    $bandKey = @{ '2.4' = 'twoFourGhzSettings'; '5' = 'fiveGhzSettings'; '6' = 'sixGhzSettings' }

    foreach ($item in $todo) {
        # Fresh deep copy per target, so channel adjustments don't leak to other targets
        $attemptBody = $body | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        $notes = @()

        for ($try = 0; $try -lt 4; $try++) {
            try {
                if ($item.Action -eq 'Create') {
                    $new = Invoke-Meraki -Method POST -Path "/networks/$($item.TargetId)/wireless/rfProfiles" `
                        -Body $attemptBody -Headers $dstHeaders
                    $item.Result = "OK (id $($new.id))"
                } else {
                    Invoke-Meraki -Method PUT -Path "/networks/$($item.TargetId)/wireless/rfProfiles/$($item.ExistingId)" `
                        -Body $attemptBody -Headers $dstHeaders | Out-Null
                    $item.Result = 'OK (updated)'
                }
                if ($notes) { $item.Result += " - $($notes -join '; ')" }
                break
            } catch {
                $err = "$_"
                # Target country doesn't allow some auto channels: keep only the allowed ones and retry
                if ($err -match '(2\.4|5|6)\s?Ghz auto channels must be in \[([0-9,\s]+)\]') {
                    $band     = $Matches[1]
                    $allowed  = @($Matches[2] -split ',' | ForEach-Object { [int]$_.Trim() })
                    $settings = $attemptBody.($bandKey[$band])
                    if ($settings -and $settings.PSObject.Properties['validAutoChannels']) {
                        $orig    = @($settings.validAutoChannels | ForEach-Object { [int]$_ })
                        $keep    = @($orig | Where-Object { $allowed -contains $_ })
                        $removed = @($orig | Where-Object { $allowed -notcontains $_ })
                        if ($removed.Count -gt 0) {
                            if ($keep.Count -gt 0) {
                                $settings.validAutoChannels = $keep
                                $notes += "removed $band GHz ch $($removed -join ',')"
                            } else {
                                $settings.PSObject.Properties.Remove('validAutoChannels')
                                $notes += "no source $band GHz channels allowed, target default channel list used"
                            }
                            Write-Host "  $($item.Target): $band GHz channel(s) $($removed -join ', ') not allowed in target country - removed, retrying..." -ForegroundColor Yellow
                            continue
                        }
                    }
                }
                $item.Result = "FAILED: $err"
                Write-Warning "$($item.Target): $err"
                break
            }
        }
    }

    $plan | Format-Table Kind, Target, Action, Result -AutoSize -Wrap | Out-Host
    $failed = @($todo | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "Done. Succeeded: $($todo.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })

    $log = Join-Path (Get-Location) ("rf-copy-{0:yyyyMMdd-HHmmss}.csv" -f (Get-Date))
    $plan | Select-Object @{n = 'SourceOrg'; e = { $srcOrg.name } }, @{n = 'SourceLocation'; e = { $srcLoc.Name } },
        @{n = 'SourceProfile'; e = { $rf.name } }, @{n = 'TargetOrg'; e = { $dstOrg.name } },
        Kind, Target, @{n = 'TargetProfile'; e = { $newName } }, Action, Result |
        ConvertTo-SafeCsvRow | Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Log written to $log" -ForegroundColor Green
    Write-Host 'Tip: the copied profile is not yet assigned to any AP. Use option [2] (templates) to assign it.' -ForegroundColor DarkGray
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki RF Profile Tool  (v2)'       -ForegroundColor Cyan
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
    Write-Host '  [1] View only   - show RF profile per AP'
    Write-Host '  [2] Change      - apply a template RF profile to all APs'
    Write-Host '  [3] Copy        - copy an RF profile to another organization / template / network'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [R] Refresh cached network/template lists'
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-Report $org.id }
            '^2$'    { Invoke-Change $org.id }
            '^3$'    { Copy-RfProfileAcrossOrgs $orgs }
            '^[oO]$' {
                if ($orgs.Count -gt 1) {
                    $org = Select-FromMenu -Items $orgs -Title 'Select organization' -Label { param($o) "$($o.name)  ($($o.id))" }
                }
            }
            '^[rR]$' { $script:Cache = @{}; Write-Host 'Cache cleared.' -ForegroundColor Green }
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
