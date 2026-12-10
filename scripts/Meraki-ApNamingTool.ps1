# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki device naming and tagging tool (bulk rename / re-tag).

.DESCRIPTION
    Run the script and follow the menus. Works on wireless devices (default) or on all
    device types of the selected organization.

      [1] Export        - write name, tags, address and notes of devices to a CSV file
                          (read-only). The CSV is the edit template for option [2].
      [2] Import        - read a CSV with the columns serial,name,tags,address,notes and apply
                          the changes with PUT /devices/{serial}. An empty cell means "leave
                          unchanged". Tags are separated by spaces.
      [3] Pattern rename - rename the access points of selected networks with a pattern.
                          Tokens: {network} {model} {nr} - {nr:2} = zero-padded to 2 digits.
                          Example: "{network}-AP-{nr:2}"  ->  HQ-AP-01, HQ-AP-02, ...
      [4] Add/remove tag - add or remove one tag on selected devices.
      [Q] Quit

    Options [2] to [4] show a preview, ask for confirmation and write a change log CSV
    (Timestamp, Org, Network/Target, Item, OldValue, NewValue, Result).

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster:
      - The device updates (PUT /devices/{serial}) run in parallel (runspace pool, see
        -MaxParallel); the change log keeps the plan order.
      - The network list is cached per organization for the session (devices are always
        re-read, because they change after a rename).
      - Network/device grouping uses a hashtable instead of a nested loop.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-ApNamingTool.ps1

.EXAMPLE
    .\Meraki-ApNamingTool.ps1 -MaxParallel 4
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
$script:Cache       = @{}   # "networks|<orgId>" -> network list, for the current session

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

function Get-OrgNetworks([string]$OrgId) {
    # Cached per org (networks are not changed by this script). Devices are NOT cached.
    $k = "networks|$OrgId"
    if (-not $script:Cache.ContainsKey($k)) {
        $script:Cache[$k] = @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages)
    }
    return $script:Cache[$k]
}

function Get-OrgDevices([string]$OrgId, [bool]$WirelessOnly) {
    # GET /organizations/{id}/devices returns name, tags, address, notes, model, productType, networkId
    $path = "/organizations/$OrgId/devices?perPage=1000"
    if ($WirelessOnly) { $path += '&productTypes[]=wireless' }
    @(Invoke-Meraki -Path $path -AllPages)
}

function Get-TagList([object]$Device) {
    if ($null -eq $Device.tags) { return @() }
    return @($Device.tags | Where-Object { $_ })
}

function Get-DisplayName([object]$Device) { if ($Device.name) { $Device.name } else { $Device.mac } }

function Select-Scope([object]$Org) {
    # Returns @{ Devices; NetById } for the chosen device type, or $null when cancelled.
    $wirelessOnly = Read-YesNo 'Wireless devices only? (No = all device types)' $true
    Write-Host 'Reading networks and devices...' -ForegroundColor DarkGray
    $nets = Get-OrgNetworks $Org.id
    $netById = @{}
    $nets | ForEach-Object { $netById[$_.id] = $_ }
    $devices = @(Get-OrgDevices $Org.id $wirelessOnly | Where-Object { $_.networkId })
    if (-not $devices) { Write-Host 'No devices found.' -ForegroundColor Yellow; return $null }
    return @{ Devices = $devices; NetById = $netById }
}

function Select-NetworksWithDevices([hashtable]$Scope, [string]$Title) {
    $counts = @{}
    foreach ($d in $Scope.Devices) { $counts[$d.networkId] = 1 + [int]$counts[$d.networkId] }
    $netItems = @($counts.Keys | ForEach-Object {
        $id = $_
        $n = $Scope.NetById[$id]
        [pscustomobject]@{
            Id = $id
            Name = if ($n) { $n.name } else { $id }
            Count = $counts[$id]
        }
    } | Sort-Object Name)
    $sel = Select-MultipleFromMenu -Items $netItems -Title $Title -Label { param($n) "$($n.Name)  ($($n.Count) device(s))" }
    return $sel
}

function Write-ChangeLog([object[]]$Rows, [string]$OrgName) {
    $log = Join-Path (Get-Location) ("DeviceChangeLog_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $OrgName), (Get-Date))
    $Rows | Select-Object Timestamp, Org, Target, Item, OldValue, NewValue, Result |
        ConvertTo-SafeCsvRow | Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Change log written to $log" -ForegroundColor Green
}

function Invoke-DeviceUpdates([object[]]$Plan, [string]$OrgName) {
    # Plan items: Serial, Network, Body (hashtable for PUT), Changes (array of @{Item;Old;New}), Result
    $res = Invoke-MerakiParallel -Activity 'Updating devices' -Requests @(
        $Plan | ForEach-Object { @{ Key = $_.Serial; Method = 'PUT'; Path = "/devices/$($_.Serial)"; Body = $_.Body } })
    $logRows = New-Object System.Collections.Generic.List[object]
    foreach ($item in $Plan) {
        $r = $res[$item.Serial]
        if ($r -and $r.Ok) {
            $item.Result = 'OK'
        } else {
            $why = if ($r) { $r.Error } else { 'No result' }
            $item.Result = "FAILED: $why"
            Write-Warning "$($item.Serial): $why"
        }
        foreach ($c in $item.Changes) {
            $logRows.Add([pscustomobject]@{
                Timestamp = (Get-Date).ToString('s'); Org = $OrgName; Target = "$($item.Network) / $($item.Serial)"
                Item = $c.Item; OldValue = $c.Old; NewValue = $c.New; Result = $item.Result
            })
        }
    }
    $failed = @($Plan | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "`nDone. Succeeded: $($Plan.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    Write-ChangeLog $logRows $OrgName
}

#endregion

#region ================= [1] Export =================

function Export-DeviceTemplate([object]$Org) {
    $scope = Select-Scope $Org
    if (-not $scope) { return }
    $rows = $scope.Devices | Sort-Object @{ e = { $scope.NetById[$_.networkId].name } }, name, serial | ForEach-Object {
        $n = $scope.NetById[$_.networkId]
        [pscustomobject][ordered]@{
            serial  = $_.serial
            name    = $_.name
            tags    = (Get-TagList $_) -join ' '
            address = $_.address
            notes   = $_.notes
            network = if ($n) { $n.name } else { '' }
            model   = $_.model
            mac     = $_.mac
        }
    }
    $rows | Select-Object -First 20 | Format-Table serial, name, tags, network, model -AutoSize | Out-Host
    Write-Host "$(@($rows).Count) device(s). Columns network, model and mac are for reference only and are ignored by the import." -ForegroundColor Cyan

    $path = Join-Path (Get-Location) ("DeviceNames_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $Org.name), (Get-Date))
    $rows | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    Write-Host "Saved to $path" -ForegroundColor Green
    Write-Host 'Edit name/tags/address/notes in this file and load it with option [2].' -ForegroundColor DarkGray
}

#endregion

#region ================= [2] Import =================

function Import-DeviceCsv([object]$Org) {
    $path = Read-Host 'Path of the CSV file (empty = cancel)'
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    $path = $path.Trim('"').Trim()
    if (-not (Test-Path -LiteralPath $path)) { Write-Host "File not found: $path" -ForegroundColor Red; return }
    $csv = @(Import-Csv -LiteralPath $path)
    # Undo the formula-injection guard that ConvertTo-SafeCsvRow added on export: '=... -> =...
    foreach ($row in $csv) {
        foreach ($prop in @($row.PSObject.Properties)) {
            if ($prop.Value -is [string] -and $prop.Value -match "^'[=+\-@\t\r]") { $prop.Value = $prop.Value.Substring(1) }
        }
    }
    if (-not $csv) { Write-Host 'The CSV is empty.' -ForegroundColor Yellow; return }
    if (-not $csv[0].PSObject.Properties['serial']) {
        Write-Host "The CSV needs a 'serial' column (columns: serial,name,tags,address,notes)." -ForegroundColor Red; return
    }

    Write-Host 'Reading current devices...' -ForegroundColor DarkGray
    $nets = Get-OrgNetworks $Org.id
    $netById = @{}
    $nets | ForEach-Object { $netById[$_.id] = $_ }
    $current = @{}
    Get-OrgDevices $Org.id $false | ForEach-Object { $current[$_.serial] = $_ }

    $plan = New-Object System.Collections.Generic.List[object]
    $skipped = @()
    foreach ($row in $csv) {
        $serial = "$($row.serial)".Trim()
        if (-not $serial) { continue }
        if (-not $current.ContainsKey($serial)) { $skipped += $serial; continue }
        $dev = $current[$serial]
        $body = @{}
        $changes = @()

        $newName = if ($row.PSObject.Properties['name']) { "$($row.name)".Trim() } else { '' }
        if ($newName -and $newName -cne "$($dev.name)") {
            $body['name'] = $newName
            $changes += @{ Item = 'name'; Old = "$($dev.name)"; New = $newName }
        }
        if ($row.PSObject.Properties['tags'] -and -not [string]::IsNullOrWhiteSpace($row.tags)) {
            $newTags = @("$($row.tags)" -split '\s+' | Where-Object { $_ })
            $oldTags = Get-TagList $dev
            $same = (@($newTags | Sort-Object) -join ' ') -ceq (@($oldTags | Sort-Object) -join ' ')
            if (-not $same) {
                $body['tags'] = @($newTags)
                $changes += @{ Item = 'tags'; Old = ($oldTags -join ' '); New = ($newTags -join ' ') }
            }
        }
        foreach ($f in 'address', 'notes') {
            if ($row.PSObject.Properties[$f] -and -not [string]::IsNullOrWhiteSpace($row.$f)) {
                $val = "$($row.$f)".Trim()
                if ($val -cne "$($dev.$f)") {
                    $body[$f] = $val
                    $changes += @{ Item = $f; Old = "$($dev.$f)"; New = $val }
                }
            }
        }
        if ($changes.Count -eq 0) { continue }
        $n = $netById[$dev.networkId]
        # Same serial twice in the CSV: merge into one plan item (updates run in parallel, one PUT per serial).
        # A field set in both rows takes the value of the later row, as the old sequential code did.
        $existing = $plan | Where-Object { $_.Serial -eq $serial } | Select-Object -First 1
        if ($existing) {
            foreach ($k in $body.Keys) { $existing.Body[$k] = $body[$k] }
            $newItems = @($changes | ForEach-Object { $_['Item'] })
            $merged = @($existing.Changes | Where-Object { $newItems -notcontains $_['Item'] }) + $changes
            $existing.Changes = $merged
            $existing.Fields  = (($merged | ForEach-Object { $_.Item }) -join ',')
            continue
        }
        $plan.Add([pscustomobject]@{
            Serial = $serial; Network = if ($n) { $n.name } else { '' }
            Fields = (($changes | ForEach-Object { $_.Item }) -join ',')
            Body = $body; Changes = $changes; Result = ''
        })
    }

    if ($skipped.Count -gt 0) {
        Write-Host "$($skipped.Count) serial(s) not found in this organization (skipped): $($skipped -join ', ')" -ForegroundColor Yellow
    }
    if ($plan.Count -eq 0) { Write-Host 'No differences found, nothing to change.' -ForegroundColor Green; return }

    # Preview: one line per changed field
    $preview = foreach ($p in $plan) {
        foreach ($c in $p.Changes) {
            [pscustomobject]@{ Network = $p.Network; Serial = $p.Serial; Field = $c.Item; Old = $c.Old; New = $c.New }
        }
    }
    $preview | Format-Table -AutoSize -Wrap | Out-Host
    Write-Host "$($plan.Count) device(s) will be updated." -ForegroundColor Cyan

    if (-not (Read-YesNo 'Apply these changes?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }
    Invoke-DeviceUpdates $plan $Org.name
}

#endregion

#region ================= [3] Pattern rename =================

function Expand-NamePattern([string]$Pattern, [string]$Network, [string]$Model, [int]$Nr) {
    $name = $Pattern.Replace('{network}', $Network).Replace('{model}', $Model)
    while ($true) {
        $m = [regex]::Match($name, '\{nr(?::(\d+))?\}')
        if (-not $m.Success) { break }
        $width = 2
        if ($m.Groups[1].Success) { $width = [int]$m.Groups[1].Value }
        $num = $Nr.ToString(('0' * $width))
        $name = $name.Substring(0, $m.Index) + $num + $name.Substring($m.Index + $m.Length)
    }
    return $name
}

function Invoke-PatternRename([object]$Org) {
    $scope = Select-Scope $Org
    if (-not $scope) { return }
    $nets = Select-NetworksWithDevices $scope 'Networks whose devices should be renamed'
    if (-not $nets) { return }

    Write-Host "`nTokens: {network} {model} {nr}  ({nr:2} = zero-padded to 2 digits, default width 2)" -ForegroundColor DarkGray
    $pattern = Read-Host 'Name pattern, e.g. {network}-AP-{nr:2} (empty = cancel)'
    if ([string]::IsNullOrWhiteSpace($pattern)) { return }
    if ($pattern -notmatch '\{nr(:\d+)?\}') {
        Write-Host 'The pattern needs a {nr} token, otherwise all devices get the same name.' -ForegroundColor Yellow; return
    }
    $order = Select-FromMenu -Items @('Current name', 'Serial') -Title 'Number devices ordered by' -Label { param($o) $o } -AllowBack
    if (-not $order) { return }
    $startText = Read-Host 'First number (Enter = 1)'
    $start = 1
    if (-not [string]::IsNullOrWhiteSpace($startText)) {
        $n = 0
        if (-not ([int]::TryParse($startText, [ref]$n) -and $n -ge 0)) { Write-Host 'Invalid number.' -ForegroundColor Yellow; return }
        $start = $n
    }

    $plan = New-Object System.Collections.Generic.List[object]
    $devsByNet = @{}
    foreach ($d in $scope.Devices) {
        if (-not $devsByNet.ContainsKey($d.networkId)) { $devsByNet[$d.networkId] = New-Object System.Collections.Generic.List[object] }
        $devsByNet[$d.networkId].Add($d)
    }
    foreach ($net in $nets) {
        $devs = @($devsByNet[$net.Id])
        $devs = if ($order -eq 'Serial') { @($devs | Sort-Object serial) }
                else { @($devs | Sort-Object @{ e = { if ($_.name) { $_.name } else { $_.serial } } }) }
        $nr = $start
        foreach ($d in $devs) {
            $new = Expand-NamePattern $pattern $net.Name "$($d.model)" $nr
            $nr++
            if ($new -ceq "$($d.name)") { continue }
            $plan.Add([pscustomobject]@{
                Serial = $d.serial; Network = $net.Name; Model = $d.model
                OldName = "$($d.name)"; NewName = $new
                Body = @{ name = $new }
                Changes = @(@{ Item = 'name'; Old = "$($d.name)"; New = $new })
                Result = ''
            })
        }
    }
    if ($plan.Count -eq 0) { Write-Host 'All devices already have the target names, nothing to change.' -ForegroundColor Green; return }

    $dupes = @($plan | Group-Object Network, NewName | Where-Object Count -gt 1)
    if ($dupes) { Write-Host 'WARNING: some new names occur more than once in the same network.' -ForegroundColor Yellow }
    $plan | Sort-Object Network, NewName | Format-Table Network, Serial, Model, OldName, NewName -AutoSize | Out-Host
    Write-Host "$($plan.Count) device(s) will be renamed." -ForegroundColor Cyan

    if (-not (Read-YesNo 'Apply these names?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }
    Invoke-DeviceUpdates $plan $Org.name
}

#endregion

#region ================= [4] Add / remove tag =================

function Invoke-TagChange([object]$Org) {
    $scope = Select-Scope $Org
    if (-not $scope) { return }
    $nets = Select-NetworksWithDevices $scope 'Networks to select devices from'
    if (-not $nets) { return }
    $netIds = @($nets | ForEach-Object { $_.Id })
    $devs = @($scope.Devices | Where-Object { $netIds -contains $_.networkId })

    $modelPat = Read-Host 'Only models matching (wildcards, e.g. MR4*; Enter = all)'
    if ($modelPat) { $devs = @($devs | Where-Object { $_.model -like $modelPat }) }
    $namePat = Read-Host 'Only names/serials containing text (Enter = all)'
    if ($namePat) { $devs = @($devs | Where-Object { "$($_.name)" -like "*$namePat*" -or "$($_.serial)" -like "*$namePat*" }) }
    if (-not $devs) { Write-Host 'No devices match.' -ForegroundColor Yellow; return }

    if (Read-YesNo "$($devs.Count) device(s) match. Pick individual devices?") {
        $devs = Select-MultipleFromMenu -Items $devs -Title 'Devices' -Label {
            param($d) "$(Get-DisplayName $d)  ($($d.serial), $($d.model), tags: $((Get-TagList $d) -join ' '))"
        }
        if (-not $devs) { return }
    }

    $mode = Select-FromMenu -Items @('Add', 'Remove') -Title 'Action' -Label { param($m) "$m a tag" } -AllowBack
    if (-not $mode) { return }
    $tag = (Read-Host 'Tag (no spaces; empty = cancel)').Trim()
    if (-not $tag) { return }
    if ($tag -match '\s') { Write-Host 'A tag cannot contain spaces.' -ForegroundColor Yellow; return }

    $plan = New-Object System.Collections.Generic.List[object]
    foreach ($d in $devs) {
        $old = Get-TagList $d
        $has = $old -contains $tag
        if ($mode -eq 'Add' -and $has) { continue }
        if ($mode -eq 'Remove' -and -not $has) { continue }
        $new = if ($mode -eq 'Add') { @($old + $tag) } else { @($old | Where-Object { $_ -ne $tag }) }
        $n = $scope.NetById[$d.networkId]
        $plan.Add([pscustomobject]@{
            Serial = $d.serial; Network = if ($n) { $n.name } else { '' }; Name = "$($d.name)"
            OldTags = ($old -join ' '); NewTags = ($new -join ' ')
            Body = @{ tags = @($new) }
            Changes = @(@{ Item = 'tags'; Old = ($old -join ' '); New = ($new -join ' ') })
            Result = ''
        })
    }
    if ($plan.Count -eq 0) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    $plan | Sort-Object Network, Name | Format-Table Network, Name, Serial, OldTags, NewTags -AutoSize | Out-Host
    Write-Host "$mode tag '$tag': $($plan.Count) device(s) will be updated." -ForegroundColor Cyan
    if (-not (Read-YesNo 'Apply these changes?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }
    Invoke-DeviceUpdates $plan $Org.name
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki AP Naming Tool'              -ForegroundColor Cyan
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
        Write-Host '  [1] Export (read-only)  - names/tags/address/notes to CSV (edit template)'
        Write-Host '  [2] Import              - apply a CSV (serial,name,tags,address,notes)'
        Write-Host '  [3] Pattern rename      - rename APs per network with a pattern'
        Write-Host '  [4] Add/remove tag      - add or remove a tag on selected devices'
        if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
        Write-Host '  [Q] Quit'
        $choice = Read-Host 'Choice'

        try {
            switch -Regex ($choice) {
                '^1$'    { Export-DeviceTemplate $org }
                '^2$'    { Import-DeviceCsv $org }
                '^3$'    { Invoke-PatternRename $org }
                '^4$'    { Invoke-TagChange $org }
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
