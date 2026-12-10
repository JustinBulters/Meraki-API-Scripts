# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki firmware upgrade tool (report, schedule, reschedule, upgrade window).

.DESCRIPTION
    Run the script and follow the menus:

      [1] Report      - per network and product type: current firmware, next scheduled upgrade
                        (time + version), available versions, upgrade window, plus the
                        organization-wide upgrade history. CSV export. (read-only, GET only)
      [2] Schedule    - pick a product type, networks (filter by current version / template /
                        name) and a target version that all selected networks offer, then a
                        date + time. Preview, confirm, apply, change log.
      [3] Reschedule  - move a pending upgrade to another date/time for many networks.
                        The Meraki Dashboard API has NO cancel call for a scheduled upgrade:
                        cancelling is only possible in Dashboard (Organization > Firmware upgrades).
                        Note: firmwareUpgrades/rollbacks is NOT a cancel, it schedules a downgrade.
      [4] Window      - bulk-set the automatic upgrade window (day of week + hour of day).
      [O] Switch organization
      [Q] Quit

    Times: you enter a date + time either in each network's own time zone or in UTC.
    The API expects nextUpgrade.time as ISO 8601 in UTC (e.g. 2026-12-05T02:00:00Z); the script
    converts. On Windows PowerShell 5.1 not every IANA time zone (e.g. "Europe/Amsterdam")
    can be resolved; the script then asks for the UTC offset of that zone on the chosen date.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster:
      - The per-network firmware status reads and the firmware PUT calls run in parallel
        (runspace pool, see -MaxParallel), with Retry-After aware 429 handling.
      - Network and template lists are cached per organization for the session
        (firmware state is never cached, it changes after a write).
      - Invoke-WebRequest's own progress bar is suppressed and the .NET connection limit is raised.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-FirmwareTool.ps1

.EXAMPLE
    .\Meraki-FirmwareTool.ps1 -MaxParallel 4
#>
param(
    [ValidateRange(1, 10)][int]$MaxParallel = 6
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol       = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::DefaultConnectionLimit = 32     # 5.1 default is 2 per host
[Net.ServicePointManager]::Expect100Continue      = $false

$script:BaseUrl = 'https://api.meraki.com/api/v1'
$script:Headers = $null
$script:MaxParallel = $MaxParallel
$script:Cache   = @{}   # "<kind>|<orgId>" -> data, for the current session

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

#region ================= Common =================

function Get-SafeName([string]$Name) {
    $s = ($Name -replace '[^A-Za-z0-9_-]+', '_').Trim('_')
    if (-not $s) { $s = 'org' }
    return $s
}

function Export-Result([object[]]$Rows, [string]$Topic, [string]$OrgName) {
    # File name: <ScriptTopic>_<orgname-sanitized>_<yyyyMMdd-HHmmss>.csv in the current folder
    $path = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, (Get-SafeName $OrgName), (Get-Date))
    $Rows | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    Write-Host "Saved to $path" -ForegroundColor Green
    return $path
}

function New-LogEntry([string]$Org, [string]$Target, [string]$Item, [string]$OldValue, [string]$NewValue, [string]$Result) {
    [pscustomobject]@{
        Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Org       = $Org
        Target    = $Target
        Item      = $Item
        OldValue  = $OldValue
        NewValue  = $NewValue
        Result    = $Result
    }
}

function Select-FilteredItems {
    # Narrow a (possibly long) list with optional filters, then multi-select from what is left.
    # $Filters: ordered hashtable  'Display name' = 'PropertyName'
    param([object[]]$Items, [scriptblock]$Label, [string]$Title, [System.Collections.IDictionary]$Filters)
    $current = @($Items)
    while ($true) {
        Write-Host "`n$Title - $($current.Count) of $($Items.Count) in selection" -ForegroundColor Cyan
        $menu = @('Choose from the current selection')
        if ($Filters) { foreach ($k in $Filters.Keys) { $menu += "Filter by $k" } }
        $menu += 'Filter by name (contains text)'
        $menu += 'Reset filters'
        $pick = Select-FromMenu -Items $menu -Title 'Filter options' -Label { param($s) $s } -AllowBack
        if (-not $pick) { return $null }
        if ($pick -eq 'Choose from the current selection') {
            if (-not $current) { Write-Host 'Selection is empty - reset or change the filters.' -ForegroundColor Yellow; continue }
            return Select-MultipleFromMenu -Items $current -Label $Label -Title $Title
        }
        if ($pick -eq 'Reset filters') { $current = @($Items); continue }
        if ($pick -eq 'Filter by name (contains text)') {
            $text = Read-Host 'Text to search for in the name'
            if ($text) { $current = @($current | Where-Object { $_.Name -like "*$text*" }) }
            continue
        }
        $prop = $Filters[$pick.Substring(10)]
        $groups = @($current | Group-Object -Property $prop | Sort-Object Name)
        if (-not $groups) { continue }
        $g = Select-FromMenu -Items $groups -Title $pick -AllowBack `
            -Label { param($x) "$(if ($x.Name) { $x.Name } else { '(none)' })  ($($x.Count))" }
        if ($g) { $current = @($g.Group) }
    }
}

#endregion

#region ================= Time helpers =================

$script:TzCache = @{}
# Fallback for Windows PowerShell 5.1 (.NET Framework only knows Windows time zone IDs)
$script:IanaToWindows = @{
    'UTC' = 'UTC'; 'Etc/UTC' = 'UTC'; 'Etc/GMT' = 'UTC'; 'GMT' = 'UTC'
    'Europe/Amsterdam' = 'W. Europe Standard Time'; 'Europe/Berlin' = 'W. Europe Standard Time'
    'Europe/Rome' = 'W. Europe Standard Time'; 'Europe/Zurich' = 'W. Europe Standard Time'
    'Europe/Vienna' = 'W. Europe Standard Time'; 'Europe/Stockholm' = 'W. Europe Standard Time'
    'Europe/Oslo' = 'W. Europe Standard Time'; 'Europe/Luxembourg' = 'W. Europe Standard Time'
    'Europe/Brussels' = 'Romance Standard Time'; 'Europe/Paris' = 'Romance Standard Time'
    'Europe/Madrid' = 'Romance Standard Time'; 'Europe/Copenhagen' = 'Romance Standard Time'
    'Europe/London' = 'GMT Standard Time'; 'Europe/Dublin' = 'GMT Standard Time'; 'Europe/Lisbon' = 'GMT Standard Time'
    'Europe/Warsaw' = 'Central European Standard Time'; 'Europe/Prague' = 'Central Europe Standard Time'
    'Europe/Budapest' = 'Central Europe Standard Time'; 'Europe/Helsinki' = 'FLE Standard Time'
    'Europe/Athens' = 'GTB Standard Time'; 'Europe/Bucharest' = 'GTB Standard Time'
    'Europe/Istanbul' = 'Turkey Standard Time'; 'Europe/Moscow' = 'Russian Standard Time'
    'America/New_York' = 'Eastern Standard Time'; 'America/Chicago' = 'Central Standard Time'
    'America/Denver' = 'Mountain Standard Time'; 'America/Phoenix' = 'US Mountain Standard Time'
    'America/Los_Angeles' = 'Pacific Standard Time'; 'America/Anchorage' = 'Alaskan Standard Time'
    'Pacific/Honolulu' = 'Hawaiian Standard Time'; 'America/Toronto' = 'Eastern Standard Time'
    'America/Vancouver' = 'Pacific Standard Time'; 'America/Sao_Paulo' = 'E. South America Standard Time'
    'America/Mexico_City' = 'Central Standard Time (Mexico)'
    'Asia/Tokyo' = 'Tokyo Standard Time'; 'Asia/Singapore' = 'Singapore Standard Time'
    'Asia/Hong_Kong' = 'China Standard Time'; 'Asia/Shanghai' = 'China Standard Time'
    'Asia/Kolkata' = 'India Standard Time'; 'Asia/Dubai' = 'Arabian Standard Time'
    'Australia/Sydney' = 'AUS Eastern Standard Time'; 'Australia/Melbourne' = 'AUS Eastern Standard Time'
    'Australia/Perth' = 'W. Australia Standard Time'; 'Pacific/Auckland' = 'New Zealand Standard Time'
    'Africa/Johannesburg' = 'South Africa Standard Time'
}

function Resolve-TimeZone([string]$Name) {
    # Returns a TimeZoneInfo for an IANA name, or $null if this PowerShell cannot resolve it.
    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    if ($script:TzCache.ContainsKey($Name)) { return $script:TzCache[$Name] }
    $tz = $null
    try { $tz = [TimeZoneInfo]::FindSystemTimeZoneById($Name) } catch {}   # PS7 (.NET 6+) understands IANA names
    if (-not $tz -and $script:IanaToWindows.ContainsKey($Name)) {
        try { $tz = [TimeZoneInfo]::FindSystemTimeZoneById($script:IanaToWindows[$Name]) } catch {}
    }
    $script:TzCache[$Name] = $tz
    return $tz
}

function ConvertFrom-ApiTime([object]$Value) {
    # API times are UTC. PS7 ConvertFrom-Json turns them into DateTime, PS5.1 leaves strings.
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    if ($Value -is [datetime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) { return [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc) }
        return $Value.ToUniversalTime()
    }
    try {
        return [DateTimeOffset]::Parse("$Value", [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime
    } catch { return $null }
}

function Format-Utc([object]$UtcTime) {
    if ($null -eq $UtcTime) { return '' }
    return $UtcTime.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) + ' UTC'
}

function Format-LocalTime([object]$UtcTime, [string]$TzName) {
    if ($null -eq $UtcTime) { return '' }
    $tz = Resolve-TimeZone $TzName
    if (-not $tz) { return '' }
    $l = [TimeZoneInfo]::ConvertTimeFromUtc($UtcTime, $tz)
    return $l.ToString('yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture)
}

function ConvertTo-ApiTime([datetime]$UtcTime) {
    # Format the API expects for nextUpgrade.time: ISO 8601 UTC, e.g. 2019-03-17T17:22:52Z
    return $UtcTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
}

function Read-LocalDateTime([string]$Prompt) {
    # Returns a DateTime (Kind Unspecified) or $null for Back.
    while ($true) {
        $s = Read-Host "$Prompt (format yyyy-MM-dd HH:mm, e.g. $((Get-Date).AddDays(7).ToString('yyyy-MM-dd')) 02:00; B = back)"
        if ($s -match '^[bB]$') { return $null }
        $dt = [datetime]::MinValue
        if ([datetime]::TryParseExact("$s".Trim(), 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None, [ref]$dt)) {
            if ($dt -lt (Get-Date).Date.AddDays(-1)) { Write-Host 'That date is in the past.' -ForegroundColor Yellow; continue }
            return [datetime]::SpecifyKind($dt, [DateTimeKind]::Unspecified)
        }
        Write-Host 'Invalid date/time. Use yyyy-MM-dd HH:mm (24h).' -ForegroundColor Yellow
    }
}

function Read-TimeMode {
    $modes = @(
        [pscustomobject]@{ Key = 'local'; Text = "Each network's own time zone (recommended)" }
        [pscustomobject]@{ Key = 'utc';   Text = 'UTC for all networks' }
    )
    $m = Select-FromMenu -Items $modes -Title 'In which time zone will you enter the date/time?' -Label { param($x) $x.Text } -AllowBack
    if ($m) { return $m.Key } else { return $null }
}

function Convert-LocalToUtc([datetime]$Local, [string]$TzName, [string]$Mode, [hashtable]$OffsetCache) {
    # Returns @{ Utc = [datetime] or $null; Note = reason when $null }
    if ($Mode -eq 'utc') { return @{ Utc = [datetime]::SpecifyKind($Local, [DateTimeKind]::Utc); Note = '' } }
    if ([string]::IsNullOrWhiteSpace($TzName)) { return @{ Utc = $null; Note = 'network has no time zone' } }
    $tz =Resolve-TimeZone $TzName
    if ($tz) {
        try {
            return @{ Utc = [TimeZoneInfo]::ConvertTimeToUtc([datetime]::SpecifyKind($Local, [DateTimeKind]::Unspecified), $tz); Note = '' }
        } catch {
            return @{ Utc = $null; Note = "Invalid local time in $TzName (DST change?)" }
        }
    }
    if (-not $OffsetCache.ContainsKey($TzName)) {
        $off = $null
        while ($true) {
            $a = Read-Host "Time zone '$TzName' cannot be resolved on this PowerShell. Enter its UTC offset on $($Local.ToString('yyyy-MM-dd')) (e.g. +01:00 or -05:00), Enter = skip these networks"
            if ([string]::IsNullOrWhiteSpace($a)) { break }
            if ($a.Trim() -match '^([+-])(\d{1,2}):?(\d{2})$' -and [int]$Matches[2] -le 14 -and [int]$Matches[3] -lt 60) {
                $off = New-TimeSpan -Hours ([int]$Matches[2]) -Minutes ([int]$Matches[3])
                if ($Matches[1] -eq '-') { $off = $off.Negate() }
                break
            }
            Write-Host 'Invalid offset.' -ForegroundColor Yellow
        }
        $OffsetCache[$TzName] = $off
    }
    $o = $OffsetCache[$TzName]
    if ($null -eq $o) { return @{ Utc = $null; Note = "Time zone '$TzName' not resolved" } }
    return @{ Utc = [datetime]::SpecifyKind($Local.Subtract($o), [DateTimeKind]::Utc); Note = '' }
}

#endregion

#region ================= Data collection =================

function Get-OrgNetworks([string]$OrgId) {
    # Cached per org for the session
    $k = "networks|$OrgId"
    if (-not $script:Cache.ContainsKey($k)) {
        $script:Cache[$k] = @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages)
    }
    return $script:Cache[$k]
}

function Get-TemplateNames([string]$OrgId) {
    # Cached per org for the session (only cached when the read succeeded)
    $k = "templatenames|$OrgId"
    if ($script:Cache.ContainsKey($k)) { return $script:Cache[$k] }
    $h = @{}
    try {
        Invoke-Meraki -Path "/organizations/$OrgId/configTemplates" | ForEach-Object { $h[$_.id] = $_.name }
        $script:Cache[$k] = $h
    }
    catch { Write-Warning "Could not read templates: $_" }
    return $h
}

function Format-Version([object]$V) {
    if (-not $V) { return '' }
    if ($V.shortName) { return "$($V.shortName)" }
    return "$($V.firmware)"
}

function Get-NetworkFirmware([object[]]$Networks) {
    # One GET per network (no org-wide endpoint returns available versions / schedule per network).
    $list = @($Networks | Where-Object { @($_.productTypes | Where-Object { $_ -ne 'systemsManager' }).Count -gt 0 })
    $res = Invoke-MerakiParallel -Activity 'Reading firmware status' -Requests @(
        $list | ForEach-Object { @{ Key = $_.id; Path = "/networks/$($_.id)/firmwareUpgrades" } })
    $out = foreach ($net in $list) {
        $r = $res[$net.id]
        if ($r -and $r.Ok) {
            [pscustomobject]@{ Net = $net; Fw = $r.Data }
        } else {
            $err = if ($r) { $r.Error } else { 'no response' }
            Write-Warning "Firmware of '$($net.name)': $err"
        }
    }
    return @($out)
}

function Get-ProductRows([string]$OrgName, [object[]]$Entries, [hashtable]$TplName) {
    # One row per network + product type
    foreach ($e in $Entries) {
        $net = $e.Net
        $fw  = $e.Fw
        $tz  = if ($fw.timezone) { "$($fw.timezone)" } else { "$($net.timeZone)" }
        $window = if ($fw.upgradeWindow) { "$($fw.upgradeWindow.dayOfWeek) $($fw.upgradeWindow.hourOfDay)" } else { '' }
        if (-not $fw.products) { continue }
        foreach ($p in $fw.products.PSObject.Properties) {
            $prod = $p.Value
            if (-not $prod) { continue }
            $nu  = $prod.nextUpgrade
            $pending = ($nu -and $nu.time -and $nu.toVersion -and $nu.toVersion.id)
            $nuUtc = if ($pending) { ConvertFrom-ApiTime $nu.time } else { $null }
            $lastUtc = if ($prod.lastUpgrade) { ConvertFrom-ApiTime $prod.lastUpgrade.time } else { $null }
            [pscustomobject]@{
                Org                  = $OrgName
                Name                 = $net.name
                NetworkId            = $net.id
                Template             = if ($net.configTemplateId -and $TplName.ContainsKey($net.configTemplateId)) { $TplName[$net.configTemplateId] } else { '' }
                ProductType          = $p.Name
                Current              = Format-Version $prod.currentVersion
                CurrentId            = if ($prod.currentVersion) { "$($prod.currentVersion.id)" } else { '' }
                CurrentFirmware      = if ($prod.currentVersion) { "$($prod.currentVersion.firmware)" } else { '' }
                CurrentReleaseType   = if ($prod.currentVersion) { "$($prod.currentVersion.releaseType)" } else { '' }
                NextUpgradeUtc       = Format-Utc $nuUtc
                NextUpgradeLocal     = Format-LocalTime $nuUtc $tz
                NextUpgradeVersion   = if ($pending) { Format-Version $nu.toVersion } else { '' }
                NextUpgradeVersionId = if ($pending) { "$($nu.toVersion.id)" } else { '' }
                LastUpgradeUtc       = Format-Utc $lastUtc
                AvailableVersions    = (@($prod.availableVersions | ForEach-Object { Format-Version $_ }) -join '; ')
                UpgradeWindow        = $window
                TimeZone             = $tz
                BetaParticipation    = "$($prod.participateInNextBetaRelease)"
                NextUpgradeUtcValue  = $nuUtc
                Product              = $prod
            }
        }
    }
}

#endregion

#region ================= [1] Report =================

function Show-Report([object]$Org, [object[]]$AllOrgs) {
    $orgList = if ($Org.id -eq '*') { $AllOrgs } else { @($Org) }
    $rows = @()
    $history = @()
    foreach ($o in $orgList) {
        Write-Host "Organization '$($o.name)'..." -ForegroundColor DarkGray
        try {
            $networks = Get-OrgNetworks $o.id
            $tpl      = Get-TemplateNames $o.id
            $entries  = Get-NetworkFirmware $networks
            $rows    += @(Get-ProductRows $o.name $entries $tpl)
        } catch { Write-Warning "Networks of '$($o.name)': $_"; continue }
        try {
            $history += @(Invoke-Meraki -Path "/organizations/$($o.id)/firmware/upgrades?perPage=1000" -AllPages |
                ForEach-Object {
                    [pscustomobject]@{
                        Org            = $o.name
                        Network        = if ($_.network) { $_.network.name } else { '' }
                        NetworkId      = if ($_.network) { $_.network.id } else { '' }
                        ProductType    = "$($_.productTypes)"
                        Status         = $_.status
                        TimeUtc        = Format-Utc (ConvertFrom-ApiTime $_.time)
                        CompletedAtUtc = Format-Utc (ConvertFrom-ApiTime $_.completedAt)
                        FromVersion    = Format-Version $_.fromVersion
                        ToVersion      = Format-Version $_.toVersion
                        UpgradeId      = $_.upgradeId
                        UpgradeBatchId = $_.upgradeBatchId
                    }
                })
        } catch { Write-Warning "Upgrade history of '$($o.name)': $_" }
    }
    if (-not $rows) { Write-Host 'No firmware data found.' -ForegroundColor Yellow; return }

    $rows | Sort-Object Org, Name, ProductType |
        Format-Table @{n = 'Network'; e = { $_.Name } }, ProductType, Current, NextUpgradeUtc, NextUpgradeVersion, UpgradeWindow -AutoSize | Out-Host

    Write-Host 'Summary: networks per product type and current version' -ForegroundColor Cyan
    $rows | Group-Object ProductType, Current | Sort-Object Name |
        Select-Object Count, @{n = 'Product, version'; e = { $_.Name } } | Format-Table -AutoSize | Out-Host
    $pend = @($rows | Where-Object { $_.NextUpgradeVersionId })
    Write-Host "Pending scheduled upgrades: $($pend.Count)" -ForegroundColor Cyan

    if ($history) {
        Write-Host "`nUpgrade history: $($history.Count) event(s)" -ForegroundColor Cyan
        $history | Group-Object Status | Select-Object Count, @{n = 'Status'; e = { $_.Name } } | Format-Table -AutoSize | Out-Host
        Write-Host 'Most recent 15:' -ForegroundColor Cyan
        $history | Sort-Object TimeUtc -Descending | Select-Object -First 15 |
            Format-Table Network, ProductType, Status, TimeUtc, FromVersion, ToVersion -AutoSize | Out-Host
    }

    $orgLabel = if ($Org.id -eq '*') { 'AllOrgs' } else { $Org.name }
    $null = Export-Result ($rows | Select-Object Org, @{n = 'Network'; e = { $_.Name } }, NetworkId, Template, ProductType,
        Current, CurrentId, CurrentFirmware, CurrentReleaseType, NextUpgradeUtc, NextUpgradeLocal, NextUpgradeVersion,
        NextUpgradeVersionId, LastUpgradeUtc, AvailableVersions, UpgradeWindow, TimeZone, BetaParticipation) 'Firmware-Report' $orgLabel
    if ($history) { $null = Export-Result $history 'Firmware-History' $orgLabel }
}

#endregion

#region ================= [2] Schedule upgrade =================

function Select-ProductType([object[]]$Rows, [string]$Title) {
    $groups = @($Rows | Group-Object ProductType | Sort-Object Name)
    if (-not $groups) { return $null }
    $g = Select-FromMenu -Items $groups -Title $Title -Label { param($x) "$($x.Name)  ($($x.Count) network(s))" } -AllowBack
    if ($g) { return $g.Name } else { return $null }
}

function Invoke-ApplyFirmwarePlan([object[]]$Plan, [string]$OrgName, [string]$Topic) {
    # $Plan items: Network, NetworkId, Action ('Schedule'/'Reschedule'/...), Body, Item, OldValue, NewValue, Result
    $todo = @($Plan | Where-Object { $_.Action -in 'Schedule', 'Reschedule', 'Set window' })
    if (-not $todo) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }
    if (-not (Read-YesNo "Apply these $($todo.Count) change(s)?")) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    $log = @()
    $res = Invoke-MerakiParallel -Activity 'Applying' -Requests @(
        $todo | ForEach-Object { @{ Key = $_.NetworkId; Method = 'PUT'; Path = "/networks/$($_.NetworkId)/firmwareUpgrades"; Body = $_.Body } })
    foreach ($item in $todo) {
        $r = $res[$item.NetworkId]
        if ($r -and $r.Ok) {
            $item.Result = 'OK'
        } else {
            $err = if ($r) { $r.Error } else { 'no response' }
            $item.Result = "FAILED: $err"
            Write-Warning "$($item.Network): $err"
        }
        $log += New-LogEntry $OrgName $item.Network $item.Item $item.OldValue $item.NewValue $item.Result
    }
    foreach ($item in @($Plan | Where-Object { $_.Action -like 'Skip*' })) {
        $log += New-LogEntry $OrgName $item.Network $item.Item $item.OldValue $item.NewValue $item.Action
    }

    $failed = @($todo | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "`nDone. Changed: $($todo.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    if ($failed) {
        $todo | Where-Object { $_.Result -like 'FAILED*' } | Format-Table Network, Result -AutoSize -Wrap | Out-Host
    }
    $null = Export-Result $log $Topic $OrgName
}

function Invoke-ScheduleUpgrade([object]$Org) {
    $networks = Get-OrgNetworks $Org.id
    $tpl      = Get-TemplateNames $Org.id
    $entries  = Get-NetworkFirmware $networks
    $rows     = @(Get-ProductRows $Org.name $entries $tpl)
    if (-not $rows) { Write-Host 'No firmware data found.' -ForegroundColor Yellow; return }

    $product = Select-ProductType $rows 'Product type to upgrade'
    if (-not $product) { return }
    $cand = @($rows | Where-Object { $_.ProductType -eq $product } | Sort-Object Name)

    $filters = [ordered]@{ 'current version' = 'Current'; 'template' = 'Template' }
    $selected = Select-FilteredItems -Items $cand -Title "Networks ($product)" -Filters $filters -Label {
        param($r)
        $t = if ($r.Template) { "  [template: $($r.Template)]" } else { '' }
        $n = if ($r.NextUpgradeVersion) { "  next: $($r.NextUpgradeVersion) @ $($r.NextUpgradeUtc)" } else { '' }
        "$($r.Name)  current: $($r.Current)$n$t"
    }
    if (-not $selected) { return }
    $selected = @($selected)

    # Versions offered by EVERY selected network
    $verById = @{}
    $common = $null
    foreach ($r in $selected) {
        $ids = @($r.Product.availableVersions | ForEach-Object { $verById["$($_.id)"] = $_; "$($_.id)" })
        if ($null -eq $common) { $common = $ids } else { $common = @($common | Where-Object { $ids -contains $_ }) }
    }
    $common = @($common | Where-Object { $_ })
    if (-not $common) {
        Write-Host 'The selected networks have no available version in common. Select fewer / similar networks.' -ForegroundColor Yellow
        $selected | ForEach-Object { [pscustomobject]@{ Network = $_.Name; Current = $_.Current; Available = $_.AvailableVersions } } |
            Format-Table -AutoSize -Wrap | Out-Host
        return
    }
    $versions = @($common | ForEach-Object { $verById[$_] })
    $ver = Select-FromMenu -Items $versions -Title "Target $product version (available on all $($selected.Count) network(s))" -AllowBack -Label {
        param($v)
        $d = ConvertFrom-ApiTime $v.releaseDate
        $ds = if ($d) { $d.ToString('yyyy-MM-dd') } else { '?' }
        "$(Format-Version $v)  ($($v.releaseType), released $ds)  $($v.firmware)"
    }
    if (-not $ver) { return }

    $mode = Read-TimeMode
    if (-not $mode) { return }
    $local = Read-LocalDateTime 'Upgrade start'
    if (-not $local) { return }

    $offsets = @{}
    $nowUtc = (Get-Date).ToUniversalTime()
    $plan = foreach ($r in $selected) {
        $conv = Convert-LocalToUtc $local $r.TimeZone $mode $offsets
        $utc  = $conv.Utc
        $action = 'Schedule'
        if ($r.CurrentId -eq "$($ver.id)")      { $action = 'Skip (already on this version)' }
        elseif (-not $utc)                      { $action = "Skip ($($conv.Note))" }
        elseif ($utc -le $nowUtc.AddMinutes(5)) { $action = 'Skip (time is in the past)' }
        $body = $null
        if ($action -eq 'Schedule') {
            $body = @{ products = @{ $product = @{ nextUpgrade = @{ time = (ConvertTo-ApiTime $utc); toVersion = @{ id = "$($ver.id)" } } } } }
        }
        [pscustomobject]@{
            Network    = $r.Name
            NetworkId  = $r.NetworkId
            TimeZone   = $r.TimeZone
            Current    = $r.Current
            Pending    = if ($r.NextUpgradeVersion) { "$($r.NextUpgradeVersion) @ $($r.NextUpgradeUtc)" } else { '' }
            NewTimeUtc = Format-Utc $utc
            NewLocal   = Format-LocalTime $utc $r.TimeZone
            Action     = $action
            Body       = $body
            Item       = "$product nextUpgrade"
            OldValue   = if ($r.NextUpgradeVersion) { "$($r.NextUpgradeVersion) @ $($r.NextUpgradeUtc)" } else { "none (current $($r.Current))" }
            NewValue   = "$(Format-Version $ver) @ $(Format-Utc $utc)"
            Result     = ''
        }
    }
    $plan = @($plan)

    Write-Host "`nPreview: schedule $product upgrade to $(Format-Version $ver) ($($ver.firmware))" -ForegroundColor Cyan
    $plan | Format-Table Network, TimeZone, Current, Pending, NewLocal, NewTimeUtc, Action -AutoSize | Out-Host
    Write-Host 'Existing pending upgrades for this product are replaced by the new schedule.' -ForegroundColor DarkGray
    Invoke-ApplyFirmwarePlan $plan $Org.name 'Firmware-ScheduleLog'
}

#endregion

#region ================= [3] Reschedule =================

function Invoke-Reschedule([object]$Org) {
    Write-Host "`nNote: the Meraki Dashboard API cannot CANCEL a scheduled upgrade (there is no cancel call;" -ForegroundColor Yellow
    Write-Host '/networks/{id}/firmwareUpgrades/rollbacks schedules a DOWNGRADE, it is not a cancel).' -ForegroundColor Yellow
    Write-Host 'To cancel, use Dashboard > Organization > Firmware upgrades > Scheduled changes. This option reschedules only.' -ForegroundColor Yellow

    $networks = Get-OrgNetworks $Org.id
    $tpl      = Get-TemplateNames $Org.id
    $entries  = Get-NetworkFirmware $networks
    $rows     = @(Get-ProductRows $Org.name $entries $tpl | Where-Object { $_.NextUpgradeVersionId })
    if (-not $rows) { Write-Host 'No pending scheduled upgrades found.' -ForegroundColor Green; return }

    $product = Select-ProductType $rows 'Product type with pending upgrades'
    if (-not $product) { return }
    $cand = @($rows | Where-Object { $_.ProductType -eq $product } | Sort-Object Name)

    $filters = [ordered]@{ 'pending version' = 'NextUpgradeVersion'; 'current version' = 'Current'; 'template' = 'Template' }
    $selected = Select-FilteredItems -Items $cand -Title "Networks with a pending $product upgrade" -Filters $filters -Label {
        param($r) "$($r.Name)  $($r.Current) -> $($r.NextUpgradeVersion) @ $($r.NextUpgradeUtc)$(if ($r.NextUpgradeLocal) { " (local $($r.NextUpgradeLocal))" })"
    }
    if (-not $selected) { return }
    $selected = @($selected)

    $mode = Read-TimeMode
    if (-not $mode) { return }
    $local = Read-LocalDateTime 'New upgrade start'
    if (-not $local) { return }

    $offsets = @{}
    $nowUtc = (Get-Date).ToUniversalTime()
    $plan = foreach ($r in $selected) {
        $conv = Convert-LocalToUtc $local $r.TimeZone $mode $offsets
        $utc  = $conv.Utc
        $action = 'Reschedule'
        if (-not $utc)                              { $action = "Skip ($($conv.Note))" }
        elseif ($utc -le $nowUtc.AddMinutes(5))     { $action = 'Skip (time is in the past)' }
        elseif ($r.NextUpgradeUtcValue -and $utc -eq $r.NextUpgradeUtcValue) { $action = 'Skip (same time)' }
        $body = $null
        if ($action -eq 'Reschedule') {
            # Keep the same target version, only move the time
            $body = @{ products = @{ $product = @{ nextUpgrade = @{ time = (ConvertTo-ApiTime $utc); toVersion = @{ id = $r.NextUpgradeVersionId } } } } }
        }
        [pscustomobject]@{
            Network    = $r.Name
            NetworkId  = $r.NetworkId
            TimeZone   = $r.TimeZone
            Version    = $r.NextUpgradeVersion
            OldTimeUtc = $r.NextUpgradeUtc
            NewTimeUtc = Format-Utc $utc
            NewLocal   = Format-LocalTime $utc $r.TimeZone
            Action     = $action
            Body       = $body
            Item       = "$product nextUpgrade.time"
            OldValue   = "$($r.NextUpgradeVersion) @ $($r.NextUpgradeUtc)"
            NewValue   = "$($r.NextUpgradeVersion) @ $(Format-Utc $utc)"
            Result     = ''
        }
    }
    $plan = @($plan)

    Write-Host "`nPreview: reschedule pending $product upgrades" -ForegroundColor Cyan
    $plan | Format-Table Network, Version, OldTimeUtc, NewLocal, NewTimeUtc, Action -AutoSize | Out-Host
    Invoke-ApplyFirmwarePlan $plan $Org.name 'Firmware-RescheduleLog'
}

#endregion

#region ================= [4] Upgrade window =================

function Invoke-SetUpgradeWindow([object]$Org) {
    $networks = Get-OrgNetworks $Org.id
    $tpl      = Get-TemplateNames $Org.id
    $entries  = Get-NetworkFirmware $networks
    $cand = @($entries | ForEach-Object {
        $w = $_.Fw.upgradeWindow
        [pscustomobject]@{
            Name      = $_.Net.name
            NetworkId = $_.Net.id
            Template  = if ($_.Net.configTemplateId -and $tpl.ContainsKey($_.Net.configTemplateId)) { $tpl[$_.Net.configTemplateId] } else { '' }
            TimeZone  = "$($_.Fw.timezone)"
            Day       = if ($w) { "$($w.dayOfWeek)" } else { '' }
            Hour      = if ($w) { "$($w.hourOfDay)" } else { '' }
            Window    = if ($w) { "$($w.dayOfWeek) $($w.hourOfDay)" } else { '' }
        }
    } | Sort-Object Name)
    if (-not $cand) { Write-Host 'No networks with firmware settings found.' -ForegroundColor Yellow; return }

    $filters = [ordered]@{ 'current window' = 'Window'; 'template' = 'Template'; 'time zone' = 'TimeZone' }
    $selected = Select-FilteredItems -Items $cand -Title 'Networks' -Filters $filters -Label {
        param($r) "$($r.Name)  window: $($r.Window)  ($($r.TimeZone))"
    }
    if (-not $selected) { return }
    $selected = @($selected)

    $days = @(
        [pscustomobject]@{ Key = 'sun'; Text = 'Sunday' },   [pscustomobject]@{ Key = 'mon'; Text = 'Monday' },
        [pscustomobject]@{ Key = 'tue'; Text = 'Tuesday' },  [pscustomobject]@{ Key = 'wed'; Text = 'Wednesday' },
        [pscustomobject]@{ Key = 'thu'; Text = 'Thursday' }, [pscustomobject]@{ Key = 'fri'; Text = 'Friday' },
        [pscustomobject]@{ Key = 'sat'; Text = 'Saturday' }
    )
    $day = Select-FromMenu -Items $days -Title 'Upgrade window day of week' -Label { param($d) $d.Text } -AllowBack
    if (-not $day) { return }
    $hour = $null
    while ($true) {
        $h = Read-Host 'Upgrade window hour of day, 0-23 (network local time; B = back)'
        if ($h -match '^[bB]$') { return }
        $n = 0
        if ([int]::TryParse($h, [ref]$n) -and $n -ge 0 -and $n -le 23) { $hour = "$($n):00"; break }
        Write-Host 'Enter a number 0-23.' -ForegroundColor Yellow
    }

    $plan = foreach ($r in $selected) {
        $same = ($r.Day -and $r.Day.Substring(0, [math]::Min(3, $r.Day.Length)) -eq $day.Key -and
                 ($r.Hour -replace '^0(\d)', '$1') -eq $hour)
        [pscustomobject]@{
            Network   = $r.Name
            NetworkId = $r.NetworkId
            TimeZone  = $r.TimeZone
            OldWindow = $r.Window
            NewWindow = "$($day.Key) $hour"
            Action    = if ($same) { 'Skip (already set)' } else { 'Set window' }
            Body      = @{ upgradeWindow = @{ dayOfWeek = $day.Key; hourOfDay = $hour } }
            Item      = 'upgradeWindow'
            OldValue  = $r.Window
            NewValue  = "$($day.Key) $hour"
            Result    = ''
        }
    }
    $plan = @($plan)
    Write-Host "`nPreview: upgrade window -> $($day.Text) $hour (each network's own time zone)" -ForegroundColor Cyan
    $plan | Format-Table Network, TimeZone, OldWindow, NewWindow, Action -AutoSize | Out-Host
    Invoke-ApplyFirmwarePlan $plan $Org.name 'Firmware-WindowLog'
}

#endregion

#region ================= Main =================

function Select-SingleOrg([object]$Org, [object[]]$Orgs) {
    # Change options need one organization
    if ($Org.id -ne '*') { return $Org }
    return Select-FromMenu -Items $Orgs -Title 'This option works on one organization - select it' -AllowBack -Label { param($o) "$($o.name)  ($($o.id))" }
}

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Firmware Tool'               -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$orgChoices = @($orgs)
if ($orgs.Count -gt 1) { $orgChoices += [pscustomobject]@{ name = 'All organizations (report only)'; id = '*' } }
$org = if ($orgs.Count -eq 1) { $orgs[0] } else {
    Select-FromMenu -Items $orgChoices -Title 'Select organization' -Label { param($o) if ($o.id -eq '*') { $o.name } else { "$($o.name)  ($($o.id))" } }
}
Write-Host "Organization: $($org.name)" -ForegroundColor Green

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Organization: $($org.name)"
    Write-Host '  [1] Report      - firmware per network/product + upgrade history (read-only)'
    Write-Host '  [2] Schedule    - schedule a firmware upgrade for selected networks'
    Write-Host '  [3] Reschedule  - move pending upgrades to another time (API cannot cancel)'
    Write-Host '  [4] Window      - bulk-set the upgrade window (day + hour)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$' { Show-Report $org $orgs }
            '^2$' { $o = Select-SingleOrg $org $orgs; if ($o) { Invoke-ScheduleUpgrade $o } }
            '^3$' { $o = Select-SingleOrg $org $orgs; if ($o) { Invoke-Reschedule $o } }
            '^4$' { $o = Select-SingleOrg $org $orgs; if ($o) { Invoke-SetUpgradeWindow $o } }
            '^[oO]$' {
                if ($orgs.Count -gt 1) {
                    $org = Select-FromMenu -Items $orgChoices -Title 'Select organization' -Label { param($o) if ($o.id -eq '*') { $o.name } else { "$($o.name)  ($($o.id))" } }
                }
            }
            '^[qQ]$' { $script:Headers = $null; Write-Host 'Bye.'; return }
            default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $_" -ForegroundColor Red
    }
}
} finally { $script:Headers = $null }

#endregion
