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

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-ClientReport.ps1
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

$script:TimespanChoices = @(
    [pscustomobject]@{ Name = '1 hour';  Seconds = 3600 }
    [pscustomobject]@{ Name = '1 day';   Seconds = 86400 }
    [pscustomobject]@{ Name = '7 days';  Seconds = 604800 }
    [pscustomobject]@{ Name = '31 days'; Seconds = 2678400 }
)

function Get-OrgNetworks([string]$OrgId) {
    @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages | Where-Object { $_ })
}

function ConvertFrom-EpochSeconds($Value) {
    # firstSeen / lastSeen are Unix timestamps in seconds
    if ($null -eq $Value -or "$Value" -eq '') { return '' }
    [DateTimeOffset]::FromUnixTimeSeconds([long]$Value).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
}

function Get-NetworkClients($Network, [int]$Seconds) {
    # Client rows of one network. A failing network is reported and skipped.
    try {
        $clients = @(Invoke-Meraki -Path "/networks/$($Network.id)/clients?perPage=5000&timespan=$Seconds" -AllPages | Where-Object { $_ })
    } catch {
        Write-Warning "Clients of '$($Network.name)': $_"
        return
    }
    foreach ($c in $clients) {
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
}

function Get-ClientRows([object[]]$Networks, [int]$Seconds) {
    $rows = @()
    $i = 0
    foreach ($net in $Networks) {
        $i++
        Write-Progress -Activity 'Reading clients' -Status $net.name -PercentComplete (100 * $i / [math]::Max(1, $Networks.Count))
        $rows += @(Get-NetworkClients $net $Seconds)
    }
    Write-Progress -Activity 'Reading clients' -Completed
    return @($rows)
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
        $Data | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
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
    $summary = foreach ($net in ($scope | Sort-Object name)) {
        $g = @($rows | Where-Object { $_.Network -eq $net.name })
        $sent = 0; $recv = 0; $online = 0
        foreach ($r in $g) {
            $sent += $r.SentMB
            $recv += $r.RecvMB
            if ($r.Status -eq 'Online') { $online++ }
        }
        [pscustomobject]@{
            Network = $net.name
            Clients = $g.Count
            Online  = $online
            SentMB  = [math]::Round($sent, 2)
            RecvMB  = [math]::Round($recv, 2)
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

#endregion
