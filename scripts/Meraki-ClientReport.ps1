# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki client report: clients per network over a chosen timespan,
    and the top 20 clients by data usage. Read-only.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Clients per network  - (read-only) clients seen per network in the chosen timespan,
                                 summary on screen, full client list exported to CSV
      [2] Top 20 by usage      - (read-only) the 20 clients with the most data sent + received
                                 across the chosen networks, exported to CSV
      [O] Switch organization  (only if the key has more than one organization)
      [Q] Quit

    Timespan choices: 1 hour, 1 day, 7 days, 31 days (the API maximum).
    The API reports client usage in kilobytes; it is shown here in MB (1 MB = 1024 KB).

    Endpoints used (all GET):
      GET /organizations
      GET /organizations/{organizationId}/networks
      GET /networks/{networkId}/clients

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Faster:
      - The per-network client reads run in parallel (runspace pool, see -MaxParallel), with
        Retry-After aware 429 handling.
      - The network list is cached per organization for the session.
      - The per-network summary is built with a single pass instead of one filter per network.
      - Invoke-WebRequest's own progress bar is suppressed (a big slowdown on PowerShell 5.1),
        and the .NET connection limit (2 per host on 5.1) is raised.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-ClientReport.ps1

.EXAMPLE
    .\Meraki-ClientReport.ps1 -MaxParallel 4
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

$script:TimespanChoices = @(
    [pscustomobject]@{ Name = '1 hour';  Seconds = 3600 }
    [pscustomobject]@{ Name = '1 day';   Seconds = 86400 }
    [pscustomobject]@{ Name = '7 days';  Seconds = 604800 }
    [pscustomobject]@{ Name = '31 days'; Seconds = 2678400 }
)

function Get-OrgNetworks([string]$OrgId) {
    # Cached per org (primary API key only)
    $k = "networks|$OrgId"
    if (-not $script:Cache.ContainsKey($k)) {
        $script:Cache[$k] = @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages | Where-Object { $_ })
    }
    return $script:Cache[$k]
}

function ConvertFrom-EpochSeconds($Value) {
    # firstSeen / lastSeen: the API returns ISO 8601 strings ("2026-12-11T11:13:30Z"), which
    # PowerShell 7's ConvertFrom-Json already turns into a DateTime; older responses used Unix seconds.
    if ($null -eq $Value -or "$Value" -eq '') { return '' }
    $fmt = 'yyyy-MM-dd HH:mm'
    if ($Value -is [datetime]) { return $Value.ToLocalTime().ToString($fmt) }
    $n = 0L
    if ([long]::TryParse("$Value", [ref]$n)) { return [DateTimeOffset]::FromUnixTimeSeconds($n).LocalDateTime.ToString($fmt) }
    $d = [datetime]::MinValue
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    if ([datetime]::TryParse("$Value", [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)) {
        return $d.ToLocalTime().ToString($fmt)
    }
    return "$Value"
}

function ConvertTo-ClientRow($Network, $c) {
    # The API returns usage in kilobytes
    $sentKb = if ($c.usage) { [double]$c.usage.sent } else { 0 }
    $recvKb = if ($c.usage) { [double]$c.usage.recv } else { 0 }
    [pscustomobject]@{
        Network      = $Network.name
        Description  = $c.description
        MAC          = $c.mac
        IP           = $c.ip
        VLAN         = $c.vlan
        SSID         = $c.ssid
        OS           = $c.os
        Manufacturer = $c.manufacturer
        RecentDevice = $c.recentDeviceName
        Switchport   = $c.switchport
        SentMB       = [math]::Round($sentKb / 1024, 2)
        RecvMB       = [math]::Round($recvKb / 1024, 2)
        TotalMB      = [math]::Round(($sentKb + $recvKb) / 1024, 2)
        FirstSeen    = ConvertFrom-EpochSeconds $c.firstSeen
        LastSeen     = ConvertFrom-EpochSeconds $c.lastSeen
        Status       = $c.status
    }
}

function Get-ClientRows([object[]]$Networks, [int]$Seconds) {
    # Client rows of all networks, read in parallel and returned in network order.
    # A failing network is reported and skipped.
    $Networks = @($Networks)
    $res = Invoke-MerakiParallel -Activity 'Reading clients' -Requests @(
        $Networks | ForEach-Object { @{ Key = $_.id; Path = "/networks/$($_.id)/clients?perPage=5000&timespan=$Seconds"; AllPages = $true } })
    $rows = New-Object System.Collections.Generic.List[object]
    foreach ($net in $Networks) {
        $r = $res[$net.id]
        if (-not $r -or -not $r.Ok) {
            Write-Warning "Clients of '$($net.name)': $(if ($r) { $r.Error } else { 'No result' })"
            continue
        }
        foreach ($c in @($r.Data | Where-Object { $_ })) { $rows.Add((ConvertTo-ClientRow $net $c)) }
    }
    return @($rows.ToArray())
}
#endregion

#region ================= Menus and reports =================

function Select-NetworkScope([object[]]$Networks) {
    # Returns the networks to read, or $null if the user goes back
    $choices = @([pscustomobject]@{ Name = 'All networks'; Net = $null }) +
        @($Networks | Sort-Object name | ForEach-Object { $n = $_; [pscustomobject]@{ Name = $n.name; Net = $n } })
    $c = Select-FromMenu -Items $choices -Title 'Network scope' -Label { param($x) $x.Name } -AllowBack
    if (-not $c) { return $null }
    if ($c.Net) { return @($c.Net) }
    return @($Networks)
}

function Export-ReportCsv($Data, [string]$Topic, [string]$OrgName) {
    if (Read-YesNo 'Export this report to CSV?') {
        $safeOrg = ($OrgName -replace '[^A-Za-z0-9._-]', '_')
        $path = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, $safeOrg, (Get-Date))
        $Data | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

function Show-ClientReport([object]$Org, [string]$Mode) {
    # Mode: 'PerNetwork' or 'TopUsage'
    $timespan = Select-FromMenu -Items $script:TimespanChoices -Title 'Timespan' -Label { param($t) $t.Name } -AllowBack
    if (-not $timespan) { return }

    $networks = Get-OrgNetworks $Org.id
    if (-not $networks) { Write-Host 'No networks in this organization.' -ForegroundColor Yellow; return }
    $scope = Select-NetworkScope $networks
    if (-not $scope) { return }

    Write-Host "Reading clients of $($scope.Count) network(s), timespan: $($timespan.Name)..." -ForegroundColor DarkGray
    $rows = Get-ClientRows $scope $timespan.Seconds
    if (-not $rows) { Write-Host 'No clients seen in this timespan.' -ForegroundColor Yellow; return }

    if ($Mode -eq 'TopUsage') {
        $top = @($rows | Sort-Object TotalMB -Descending | Select-Object -First 20)
        Write-Host "`nTop $($top.Count) clients by usage ($($timespan.Name))" -ForegroundColor Cyan
        $top | Format-Table Network, Description, MAC, IP, OS, TotalMB, SentMB, RecvMB, Status -AutoSize | Out-Host
        Export-ReportCsv $top 'ClientReport-Top20' $Org.name
        return
    }

    Write-Host "`nClients per network ($($timespan.Name))" -ForegroundColor Cyan
    # One pass over the rows (hashtable lookup per network name instead of a filter per network)
    $stats = @{}
    foreach ($r in $rows) {
        $s = $stats[[string]$r.Network]
        if (-not $s) { $s = @{ Clients = 0; Online = 0; Sent = 0.0; Recv = 0.0 }; $stats[[string]$r.Network] = $s }
        $s.Clients++
        $s.Sent += $r.SentMB
        $s.Recv += $r.RecvMB
        if ($r.Status -eq 'Online') { $s.Online++ }
    }
    $summary = foreach ($net in ($scope | Sort-Object name)) {
        $s = $stats[[string]$net.name]
        if (-not $s) { $s = @{ Clients = 0; Online = 0; Sent = 0.0; Recv = 0.0 } }
        [pscustomobject]@{
            Network = $net.name
            Clients = $s.Clients
            Online  = $s.Online
            SentMB  = [math]::Round($s.Sent, 2)
            RecvMB  = [math]::Round($s.Recv, 2)
        }
    }
    $summary | Format-Table -AutoSize | Out-Host
    Write-Host "Total: $(@($rows).Count) client record(s) in $($scope.Count) network(s)." -ForegroundColor Green
    Export-ReportCsv $rows 'ClientReport' $Org.name
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Client Report (read-only)'   -ForegroundColor Cyan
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
        Write-Host '  [1] Clients per network  - (read-only) clients per network over a timespan'
        Write-Host '  [2] Top 20 by usage      - (read-only) top 20 clients by data sent + received'
        if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
        Write-Host '  [Q] Quit'
        $choice = Read-Host 'Choice'

        try {
            switch -Regex ($choice) {
                '^1$'    { Show-ClientReport $org 'PerNetwork' }
                '^2$'    { Show-ClientReport $org 'TopUsage' }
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
