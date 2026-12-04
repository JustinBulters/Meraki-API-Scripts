# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki configuration change log export (read-only, GET requests only).

.DESCRIPTION
    Exports the configuration change history of one organization or all organizations for
    the last N days (1 to 365), optionally filtered by admin e-mail and/or network:

      GET /organizations/{orgId}/configurationChanges?t0=<start, UTC ISO 8601>
      GET /organizations/{orgId}/networks

    The window is set with t0 (now minus N days, UTC). The API allows at most 365 days back
    and does not accept timespan together with t0, so only t0 is sent. Admin and network
    filters are applied to the results on this side.

    Run the script and follow the menus:

      [1] Export configuration changes  - asks for days back, admin e-mail filter and network filter (read-only)
      [O] Switch organization           - only shown when the key has more than one organization
      [Q] Quit

    The first 50 changes are shown on screen (newest first); the full result is written to
    ConfigChanges_<org>_<yyyyMMdd-HHmmss>.csv in the current folder with the columns:
    ts, adminName, adminEmail, networkName, ssidName, page, label, oldValue, newValue.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-ChangeLogExport.ps1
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

#region ================= Shared report helpers =================

function Select-Organizations([object[]]$Orgs) {
    # One organization, or all of them when the user picks "All organizations".
    if ($Orgs.Count -eq 1) { return @($Orgs[0]) }
    $items = @([pscustomobject]@{ name = 'All organizations'; id = '*' }) + @($Orgs)
    $sel = Select-FromMenu -Items $items -Title 'Select organization' -Label {
        param($o)
        if ($o.id -eq '*') { "All organizations ($($Orgs.Count))" } else { "$($o.name)  ($($o.id))" }
    }
    if ($sel.id -eq '*') { return @($Orgs) }
    return @($sel)
}

function Get-FileTag([object[]]$Orgs) {
    if ($Orgs.Count -gt 1) { return 'AllOrgs' }
    return ($Orgs[0].name -replace '[^A-Za-z0-9_-]', '_')
}

function Read-DaysBack {
    $a = Read-Host 'How many days back? (1-365, Enter = 30)'
    $n = 0
    if ([string]::IsNullOrWhiteSpace($a)) { return 30 }
    if ([int]::TryParse($a.Trim(), [ref]$n) -and $n -ge 1 -and $n -le 365) { return $n }
    Write-Host 'Please enter a whole number from 1 to 365.' -ForegroundColor Yellow
    return $null
}

#endregion

#region ================= Data collection =================

function Get-ChangesForOrg([object]$Org, [int]$Days) {
    # t0 = start of the window in UTC, ISO 8601. The API maximum is 365 days back.
    $t0 = (Get-Date).ToUniversalTime().AddDays(-$Days).ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [Globalization.CultureInfo]::InvariantCulture)
    $path = "/organizations/$($Org.id)/configurationChanges?t0=$([uri]::EscapeDataString($t0))&perPage=5000"
    Write-Host "Reading configuration changes of '$($Org.name)' since $t0 ..." -ForegroundColor DarkGray
    return @(Invoke-Meraki -Path $path -AllPages)
}

function Get-NetworkList([object[]]$Orgs) {
    # Networks of the chosen organizations, used for the network filter menu
    $list = @()
    foreach ($o in $Orgs) {
        try {
            foreach ($n in @(Invoke-Meraki -Path "/organizations/$($o.id)/networks?perPage=1000" -AllPages)) {
                $list += [pscustomobject]@{ NetworkId = $n.id; Network = $n.name; Organization = $o.name }
            }
        } catch { Write-Host "Could not read networks of '$($o.name)': $_" -ForegroundColor Yellow }
    }
    return @($list | Sort-Object Organization, Network)
}

#endregion

#region ================= Export =================

function Export-ConfigChanges([object[]]$Orgs) {
    $days = $null
    while ($null -eq $days) { $days = Read-DaysBack }

    $adminIn = Read-Host 'Only changes by this admin e-mail? (Enter = all admins)'
    $adminFilter = ''
    if (-not [string]::IsNullOrWhiteSpace($adminIn)) { $adminFilter = $adminIn.Trim() }

    # Network filter
    $nets = @(Get-NetworkList $Orgs)
    $allNets = @([pscustomobject]@{ NetworkId = '*'; Network = 'All networks'; Organization = '' }) + $nets
    $netPick = Select-FromMenu -Items $allNets -Title 'Filter by network' -AllowBack -Label {
        param($n)
        if ($n.NetworkId -eq '*') { 'All networks' } else { "$($n.Organization) / $($n.Network)  ($($n.NetworkId))" }
    }
    if (-not $netPick) { return }

    # Read changes
    $changes = @()
    foreach ($o in $Orgs) {
        try { $changes += @(Get-ChangesForOrg $o $days) }
        catch { Write-Host "Could not read changes of '$($o.name)': $_" -ForegroundColor Red }
    }

    # Filter on this side
    if ($netPick.NetworkId -ne '*') { $changes = @($changes | Where-Object { $_.networkId -eq $netPick.NetworkId }) }
    if ($adminFilter) { $changes = @($changes | Where-Object { "$($_.adminEmail)" -ieq $adminFilter }) }

    if (-not $changes) { Write-Host 'No configuration changes match these filters.' -ForegroundColor Yellow; return }

    # Newest first; ts is an ISO 8601 UTC string, so a text sort is also a time sort
    $rows = @($changes | Sort-Object -Property ts -Descending | ForEach-Object {
        [pscustomobject]@{
            ts         = "$($_.ts)"
            adminName  = "$($_.adminName)"
            adminEmail = "$($_.adminEmail)"
            networkName = "$($_.networkName)"
            ssidName   = "$($_.ssidName)"
            page       = "$($_.page)"
            label      = "$($_.label)"
            oldValue   = "$($_.oldValue)"
            newValue   = "$($_.newValue)"
        }
    })

    Write-Host "`nChanges found: $($rows.Count)" -ForegroundColor Green
    Write-Host 'Changes per admin' -ForegroundColor Cyan
    $rows | Group-Object adminEmail | Sort-Object Count -Descending |
        Select-Object Count, @{ n = 'AdminEmail'; e = { $_.Name } } | Format-Table -AutoSize | Out-Host

    Write-Host 'First 50 changes (newest first)' -ForegroundColor Cyan
    $rows | Select-Object -First 50 ts, adminEmail, networkName, page, label, oldValue, newValue |
        Format-Table -AutoSize -Wrap | Out-Host
    if ($rows.Count -gt 50) { Write-Host "... $($rows.Count - 50) more in the CSV." -ForegroundColor DarkGray }

    $path = Join-Path (Get-Location) ("ConfigChanges_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-FileTag $Orgs), (Get-Date))
    $rows | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    Write-Host "Saved to $path" -ForegroundColor Green
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Configuration Change Log'    -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$targets = Select-Organizations $orgs
Write-Host ("Scope: {0}" -f (($targets | ForEach-Object { $_.name }) -join ', ')) -ForegroundColor Green

while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Scope: $($targets.Count) organization(s)"
    Write-Host '  [1] Export configuration changes  (read-only)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Export-ConfigChanges $targets }
            '^[oO]$' { if ($orgs.Count -gt 1) { $targets = Select-Organizations $orgs } }
            '^[qQ]$' { $script:Headers = $null; Write-Host 'Bye.'; return }
            default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $_" -ForegroundColor Red
    }
}

#endregion
