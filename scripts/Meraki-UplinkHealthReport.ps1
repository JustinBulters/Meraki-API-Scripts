# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki WAN / uplink health report for MX, Z and MG devices. Read-only.

.DESCRIPTION
    Run the script and follow the menus:

      [1] MX and Z appliances  - (read-only) uplink status per device, plus loss and latency
      [2] MX, Z and MG         - (read-only) same, including cellular gateways (MG)
      [O] Change organization selection (only if the key has more than one organization)
      [Q] Quit

    Organization choice: a single organization or "All organizations".

    Flags (per device):
      - wan1 not active       wan1 is not the active uplink (down, standby or missing)
      - on backup (wanX)      wan1 is not active and another WAN uplink is active
      - cellular active       the cellular uplink is active
      - no active uplink      no uplink reports status "active"

    Loss and latency are averages over the last 5 minutes, from the organization endpoint
    (the API documents this endpoint for MX devices only, so MG/Z values may be blank).

    Endpoints used (all GET):
      GET /organizations
      GET /organizations/{organizationId}/appliance/uplink/statuses   (option 1)
      GET /organizations/{organizationId}/uplinks/statuses            (option 2)
      GET /organizations/{organizationId}/networks
      GET /organizations/{organizationId}/devices
      GET /organizations/{organizationId}/devices/uplinksLossAndLatency

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-UplinkHealthReport.ps1
#>

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol       = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::DefaultConnectionLimit = 32     # 5.1 default is 2 per host
[Net.ServicePointManager]::Expect100Continue      = $false

$script:BaseUrl = 'https://api.meraki.com/api/v1'
$script:Headers = $null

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

function Get-OrgNetworkNames([string]$OrgId) {
    $map = @{}
    foreach ($n in @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages | Where-Object { $_ })) {
        $map[$n.id] = $n.name
    }
    return $map
}

function Get-OrgDeviceNames([string]$OrgId) {
    $map = @{}
    foreach ($d in @(Invoke-Meraki -Path "/organizations/$OrgId/devices?perPage=1000" -AllPages | Where-Object { $_ })) {
        $map[$d.serial] = $d.name
    }
    return $map
}

function Get-UplinkStatuses([string]$OrgId, [bool]$IncludeMG) {
    # MX + Z (+ Secure Router): appliance endpoint.
    # Including MG: organization-wide endpoint that covers MX, MG and Z.
    if ($IncludeMG) { $path = "/organizations/$OrgId/uplinks/statuses?perPage=1000" }
    else            { $path = "/organizations/$OrgId/appliance/uplink/statuses?perPage=1000" }
    @(Invoke-Meraki -Path $path -AllPages | Where-Object { $_ })
}

function Get-LossAndLatency([string]$OrgId) {
    # Average loss / latency per "serial|uplink" over the last 5 minutes (API: MX devices).
    $stats = @{}
    try {
        $series = @(Invoke-Meraki -Path "/organizations/$OrgId/devices/uplinksLossAndLatency?timespan=300" | Where-Object { $_ })
    } catch {
        Write-Warning "Loss and latency for organization ${OrgId}: $_"
        return $stats
    }
    $points = @{}
    foreach ($s in $series) {
        $key = "$($s.serial)|$($s.uplink)"
        if (-not $points.ContainsKey($key)) { $points[$key] = @() }
        $points[$key] += @($s.timeSeries | Where-Object { $_ })
    }
    foreach ($key in $points.Keys) {
        $pts  = @($points[$key])
        $loss = @($pts | Where-Object { $null -ne $_.lossPercent } | ForEach-Object { [double]$_.lossPercent })
        $lat  = @($pts | Where-Object { $null -ne $_.latencyMs }  | ForEach-Object { [double]$_.latencyMs })
        $stats[$key] = @{
            Loss    = if ($loss.Count) { [math]::Round(($loss | Measure-Object -Average).Average, 2) } else { $null }
            Latency = if ($lat.Count)  { [math]::Round(($lat  | Measure-Object -Average).Average, 1) } else { $null }
        }
    }
    return $stats
}

function Get-UplinkRows([object]$Org, [bool]$IncludeMG) {
    $netNames  = Get-OrgNetworkNames $Org.id
    $devNames  = Get-OrgDeviceNames $Org.id
    $lossStats = Get-LossAndLatency $Org.id
    $devices   = @(Get-UplinkStatuses $Org.id $IncludeMG)

    foreach ($d in $devices) {
        $ups   = @($d.uplinks | Where-Object { $_ })
        $byIf  = @{}
        foreach ($u in $ups) { $byIf[$u.interface] = $u }
        $active = @($ups | Where-Object { $_.status -eq 'active' } | ForEach-Object { $_.interface })

        $flags = @()
        if ($byIf.ContainsKey('wan1')) {
            if ($byIf['wan1'].status -ne 'active') {
                $flags += 'wan1 not active'
                $backup = @($active | Where-Object { $_ -ne 'cellular' })
                if ($backup.Count) { $flags += "on backup ($($backup -join ', '))" }
            }
        }
        if ($active -contains 'cellular') { $flags += 'cellular active' }
        if (-not $active.Count)           { $flags += 'no active uplink' }

        $devName = $devNames[$d.serial]
        $row = [ordered]@{
            Org          = $Org.name
            Network      = $netNames[$d.networkId]
            Device       = if ($devName) { $devName } else { $d.serial }
            Serial       = $d.serial
            Model        = $d.model
            ActiveUplink = ($active -join ', ')
            Flag         = ($flags -join '; ')
            LastReported = $d.lastReportedAt
        }
        foreach ($ifName in @('wan1', 'wan2', 'wan3', 'cellular')) {
            $u  = $byIf[$ifName]
            $st = $lossStats["$($d.serial)|$ifName"]
            $row["$ifName Status"]     = if ($u)  { $u.status } else { '' }
            $row["$ifName IP"]         = if ($u)  { $u.ip } else { '' }
            $row["$ifName LossPct"]    = if ($st) { $st.Loss } else { '' }
            $row["$ifName LatencyMs"]  = if ($st) { $st.Latency } else { '' }
        }
        [pscustomobject]$row
    }
}

#endregion

#region ================= Menus and reports =================

function Select-OrgScope([object[]]$Orgs) {
    # One organization, or "All organizations". Returns an array of organizations.
    if ($Orgs.Count -eq 1) { return @($Orgs[0]) }
    $choices = @([pscustomobject]@{ Name = 'All organizations'; Orgs = @($Orgs) }) +
        @($Orgs | ForEach-Object { $o = $_; [pscustomobject]@{ Name = "$($o.name)  ($($o.id))"; Orgs = @($o) } })
    $c = Select-FromMenu -Items $choices -Title 'Select organization(s)' -Label { param($x) $x.Name }
    return @($c.Orgs)
}

function Get-ScopeLabel([object[]]$Scope) {
    if ($Scope.Count -eq 1) { return $Scope[0].name }
    return "All organizations ($($Scope.Count))"
}

function Get-ScopeFileName([object[]]$Scope) {
    if ($Scope.Count -eq 1) { return $Scope[0].name }
    return 'AllOrgs'
}

function Export-ReportCsv($Data, [string]$Topic, [string]$OrgName) {
    if (Read-YesNo 'Export this report to CSV?') {
        $safeOrg = ($OrgName -replace '[^A-Za-z0-9._-]', '_')
        $path = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, $safeOrg, (Get-Date))
        $Data | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

function Show-UplinkReport([object[]]$Scope, [bool]$IncludeMG) {
    $all = @()
    foreach ($o in $Scope) {
        Write-Host "Reading uplinks of '$($o.name)'..." -ForegroundColor DarkGray
        try { $all += @(Get-UplinkRows $o $IncludeMG) }
        catch { Write-Warning "$($o.name): $_" }
    }
    if (-not $all) { Write-Host 'No uplink devices found.' -ForegroundColor Yellow; return }

    $flagged = @($all | Where-Object { $_.Flag })
    $cols = @('Network', 'Device', 'Model', 'ActiveUplink', 'Flag')
    if ($Scope.Count -gt 1) { $cols = @('Org') + $cols }
    Write-Host "`nUplink devices: $($all.Count)   Flagged: $($flagged.Count)" -ForegroundColor Cyan
    $all | Sort-Object -Property @{ Expression = { if ($_.Flag) { 0 } else { 1 } } }, Org, Network, Device |
        Format-Table -Property $cols -AutoSize -Wrap | Out-Host

    if ($flagged.Count) {
        Write-Host "$($flagged.Count) device(s) flagged (see Flag column and the CSV)." -ForegroundColor Yellow
    } else {
        Write-Host 'No device flagged.' -ForegroundColor Green
    }
    Export-ReportCsv $all 'UplinkHealth' (Get-ScopeFileName $Scope)
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Uplink Health (read-only)'   -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$scope = Select-OrgScope $orgs

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Organization(s): $(Get-ScopeLabel $scope)"
    Write-Host '  [1] MX and Z appliances  - uplink status + loss/latency (read-only)'
    Write-Host '  [2] MX, Z and MG         - same, including cellular gateways (read-only)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Change organization selection' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-UplinkReport $scope $false }
            '^2$'    { Show-UplinkReport $scope $true }
            '^[oO]$' { if ($orgs.Count -gt 1) { $scope = Select-OrgScope $orgs } }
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
