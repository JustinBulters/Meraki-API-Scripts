# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki switch PoE report (read-only).

.DESCRIPTION
    Run the script and follow the menu:

      [1] PoE report - per switch: number of PoE-enabled ports, ports currently delivering power,
                       total energy delivered (Wh) over a time window you choose, and the average
                       power over that window (W). Per-port detail (status, whether PoE is
                       allocated, energy in Wh, average W, client count, CDP/LLDP neighbor) and a
                       top-N list of the biggest PoE consumers. Exports two CSV files to the
                       current folder: PoeSummary_<org>_<timestamp>.csv (per switch) and
                       PoePorts_<org>_<timestamp>.csv (per port).
      [Q] Quit

    Everything is read-only (GET requests only).

    API endpoints used:
      GET /organizations                                          (list organizations)
      GET /organizations/{id}/switch/ports/bySwitch               (switches, networks, models, poeEnabled per port)
      GET /devices/{serial}/switch/ports/statuses?timespan=N      (poe.isAllocated, powerUsageInWh,
                                                                   status, clientCount, cdp/lldp; one request per switch)

    Notes:
      - powerUsageInWh is the energy delivered during the chosen timespan (max 31 days). Data of the
        last 5 minutes can be incomplete. "AvgWatts" is simply Wh divided by the window length.
      - "Delivering" means the status endpoint reports poe.isAllocated = true right now.
      - The Meraki Dashboard API does NOT expose the PoE power budget (or the model's PoE capacity),
        so there is no budget / percentage-used column in this report. Compare the Wh/AvgWatts
        figures with the budget of your model (Meraki datasheets) yourself.
      - Only ports that are PoE-enabled or that delivered power are listed in the per-port detail.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-PoeReport.ps1
#>

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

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
    $useHeaders = if ($Headers) { $Headers } else { $script:Headers }
    $uri = if ($Path -like 'http*') { $Path } else { "$script:BaseUrl$Path" }
    $results = @()
    do {
        $attempt = 0
        while ($true) {
            try {
                $params = @{
                    Uri             = $uri
                    Method          = $Method
                    Headers         = $useHeaders
                    UseBasicParsing = $true
                    ErrorAction     = 'Stop'
                }
                if ($PSVersionTable.PSVersion.Major -ge 7) {
                    $params.PreserveAuthorizationOnRedirect = $true
                }
                if ($null -ne $Body) {
                    $params.Body        = ($Body | ConvertTo-Json -Depth 10)
                    $params.ContentType = 'application/json'
                }
                $resp = Invoke-WebRequest @params
                break
            }
            catch {
                $status = $null
                $detail = $_.ErrorDetails.Message
                $r = $_.Exception.Response
                if ($r) { $status = [int]$r.StatusCode }
                # Windows PowerShell 5.1: read Meraki's JSON error body from the response stream
                if (-not $detail -and $r -is [System.Net.HttpWebResponse]) {
                    try {
                        $stream = $r.GetResponseStream()
                        if ($stream.CanSeek) { $stream.Position = 0 }
                        $detail = (New-Object System.IO.StreamReader($stream)).ReadToEnd()
                    } catch {}
                }
                if ($status -eq 429 -and $attempt -lt 6) {
                    $attempt++
                    Start-Sleep -Seconds ([math]::Pow(2, $attempt))
                    continue
                }
                $msg = if ($detail) { $detail } else { $_.Exception.Message }
                throw "$Method $uri failed ($status): $msg"
            }
        }
        $data = $null
        if ($resp.Content) { $data = $resp.Content | ConvertFrom-Json }
        if (-not $AllPages) { return $data }
        $results += $data

        $uri = $null
        $link = ($resp.Headers['Link']) -join ','
        if ($link -match '<([^>]+)>;\s*rel="?next"?') { $uri = $Matches[1] }
    } while ($uri)
    return $results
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
    $raw = Invoke-Meraki -Path "/organizations/$OrgId/switch/ports/bySwitch?perPage=50" -AllPages
    return @(Expand-Items $raw)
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

#region ================= [1] PoE report =================

function Get-PoeData([object]$Org, [string]$NetworkId, [int]$TimespanSec) {
    $switches = Get-OrgSwitches $Org.id
    if ($NetworkId) { $switches = @($switches | Where-Object { $_.network.id -eq $NetworkId }) }
    if (-not $switches) { return [pscustomobject]@{ Summary = @(); Ports = @() } }

    $hours = $TimespanSec / 3600.0
    $summary = @()
    $ports = @()
    $i = 0
    foreach ($sw in $switches) {
        $i++
        Write-Progress -Activity "PoE status - $($Org.name)" -Status "$($sw.name) ($($sw.serial))" -PercentComplete (100 * $i / [math]::Max(1, $switches.Count))
        $stById = @{}
        try {
            foreach ($s in @(Invoke-Meraki -Path "/devices/$($sw.serial)/switch/ports/statuses?timespan=$TimespanSec")) {
                $stById["$($s.portId)"] = $s
            }
        } catch { Write-Warning "Port status for $($sw.name) ($($sw.serial)): $_" }

        $swPorts = @()
        foreach ($p in @($sw.ports)) {
            $st = $stById["$($p.portId)"]
            $wh = 0.0
            if ($st -and $null -ne $st.powerUsageInWh) { $wh = [double]$st.powerUsageInWh }
            $allocated = $false
            if ($st -and $st.poe -and $st.poe.isAllocated) { $allocated = $true }
            if (-not $p.poeEnabled -and $wh -le 0 -and -not $allocated) { continue }
            $swPorts += [pscustomobject]@{
                Org          = $Org.name
                Network      = $sw.network.name
                Switch       = $sw.name
                Serial       = $sw.serial
                Model        = $sw.model
                PortId       = $p.portId
                Name         = $p.name
                PoeEnabled   = $p.poeEnabled
                Status       = if ($st) { $st.status } else { '' }
                PoeAllocated = $allocated
                PowerWh      = [math]::Round($wh, 2)
                AvgWatts     = [math]::Round($wh / $hours, 2)
                ClientCount  = if ($st) { $st.clientCount } else { $null }
                Neighbor     = (Get-NeighborText $st)
            }
        }
        $ports += $swPorts

        $totalWh = [double](($swPorts | Measure-Object PowerWh -Sum).Sum)
        $summary += [pscustomobject]@{
            Org               = $Org.name
            Network           = $sw.network.name
            Switch            = $sw.name
            Serial            = $sw.serial
            Model             = $sw.model
            TotalPorts        = @($sw.ports).Count
            PoeEnabledPorts   = @($sw.ports | Where-Object { $_.poeEnabled }).Count
            PortsDelivering   = @($swPorts | Where-Object { $_.PoeAllocated }).Count
            TotalWh           = [math]::Round($totalWh, 2)
            AvgWatts          = [math]::Round($totalWh / $hours, 2)
        }
    }
    Write-Progress -Activity "PoE status - $($Org.name)" -Completed
    return [pscustomobject]@{ Summary = $summary; Ports = $ports }
}

function Show-PoeReport([object[]]$Orgs, [object]$CurrentOrg) {
    $targetOrgs = @($CurrentOrg)
    if ($Orgs.Count -gt 1 -and (Read-YesNo 'Report on ALL organizations of this key?')) { $targetOrgs = $Orgs }

    # Network scope (single organization only)
    $networkId = $null
    $scopeName = 'all networks'
    if ($targetOrgs.Count -eq 1) {
        $switches = Get-OrgSwitches $targetOrgs[0].id
        $nets = @($switches | ForEach-Object { $_.network } | Sort-Object id -Unique | Sort-Object name)
        $scopes = @([pscustomobject]@{ Name = 'All networks'; Id = $null })
        $scopes += $nets | ForEach-Object { [pscustomobject]@{ Name = $_.name; Id = $_.id } }
        $scope = Select-FromMenu -Items $scopes -Title 'Report scope' -Label { param($s) $s.Name } -AllowBack
        if (-not $scope) { return }
        $networkId = $scope.Id
        $scopeName = $scope.Name
    }

    $windows = @(
        [pscustomobject]@{ Name = 'Last hour';    Sec = 3600 }
        [pscustomobject]@{ Name = 'Last 24 hours'; Sec = 86400 }
        [pscustomobject]@{ Name = 'Last 7 days';  Sec = 604800 }
        [pscustomobject]@{ Name = 'Last 31 days'; Sec = 2678400 }
    )
    $win = Select-FromMenu -Items $windows -Title 'Time window for energy usage (Wh)' -Label { param($w) $w.Name } -AllowBack
    if (-not $win) { return }

    $topN = 10
    $t = Read-Host 'How many top consumers to show? (Enter = 10)'
    $n = 0
    if ([int]::TryParse($t, [ref]$n) -and $n -ge 1) { $topN = $n }

    $summary = @()
    $ports = @()
    foreach ($o in $targetOrgs) {
        Write-Host "Reading switches of '$($o.name)' ($scopeName)..." -ForegroundColor DarkGray
        try {
            $d = Get-PoeData $o $networkId $win.Sec
            $summary += @($d.Summary)
            $ports += @($d.Ports)
        } catch { Write-Host "Error in '$($o.name)': $_" -ForegroundColor Red }
    }
    if (-not $summary) { Write-Host 'No switches found.' -ForegroundColor Yellow; return }

    Write-Host "`nPoE per switch - $($win.Name)" -ForegroundColor Cyan
    $summary | Sort-Object Network, Switch |
        Format-Table Network, Switch, Model, TotalPorts, PoeEnabledPorts, PortsDelivering, TotalWh, AvgWatts -AutoSize | Out-Host

    $grandWh = [double](($summary | Measure-Object TotalWh -Sum).Sum)
    Write-Host ("Total: {0} switch(es), {1} port(s) delivering power now, {2:N1} Wh in window (avg {3:N1} W)" -f
        $summary.Count, (($summary | Measure-Object PortsDelivering -Sum).Sum), $grandWh, ($grandWh / ($win.Sec / 3600.0))) -ForegroundColor Green

    Write-Host "`nTop $topN PoE consumers" -ForegroundColor Cyan
    $ports | Where-Object { $_.PowerWh -gt 0 } | Sort-Object PowerWh -Descending | Select-Object -First $topN |
        Format-Table Switch, PortId, Name, PowerWh, AvgWatts, Neighbor -AutoSize | Out-Host

    Write-Host 'Note: the Meraki API does not expose the PoE power budget, so no budget column is shown.' -ForegroundColor DarkGray

    if (Read-YesNo 'Export to CSV (summary + per-port detail)?' $true) {
        $orgPart = if ($targetOrgs.Count -gt 1) { 'AllOrgs' } else { Get-SafeName $targetOrgs[0].name }
        $stamp = Get-Date
        $p1 = Join-Path (Get-Location) ("PoeSummary_{0}_{1:yyyyMMdd-HHmmss}.csv" -f $orgPart, $stamp)
        $p2 = Join-Path (Get-Location) ("PoePorts_{0}_{1:yyyyMMdd-HHmmss}.csv" -f $orgPart, $stamp)
        $summary | Export-Csv -Path $p1 -NoTypeInformation -Encoding UTF8
        $ports   | Export-Csv -Path $p2 -NoTypeInformation -Encoding UTF8
        Write-Host "Saved $p1" -ForegroundColor Green
        Write-Host "Saved $p2" -ForegroundColor Green
    }
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Switch PoE Report'           -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$org = if ($orgs.Count -eq 1) { $orgs[0] } else {
    Select-FromMenu -Items $orgs -Title 'Select organization' -Label { param($o) "$($o.name)  ($($o.id))" }
}
Write-Host "Organization: $($org.name)" -ForegroundColor Green

while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Organization: $($org.name)"
    Write-Host '  [1] PoE report - usage per switch / port, top consumers, CSV export (read-only)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-PoeReport $orgs $org }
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

#endregion
