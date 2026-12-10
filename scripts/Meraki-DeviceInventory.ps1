# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki device inventory report (read-only, GET requests only).

.DESCRIPTION
    Builds a device inventory with model, serial, name, product type, network name, tags,
    firmware, status, LAN IP, public IP, MAC and address, for one organization or for all
    organizations the API key can see. Uses organization-wide endpoints only:
      GET /organizations/{orgId}/devices
      GET /organizations/{orgId}/devices/statuses   (marked deprecated in the API docs)
      GET /organizations/{orgId}/networks

    Run the script and follow the menus:

      [1] Full inventory          - every device, shown on screen and exported to CSV (read-only)
      [2] Filter by product type  - pick one product type, shown and exported to CSV (read-only)
      [3] Summary counts          - devices per model, per product type and per status (read-only)
      [O] Switch organization     - only shown when the key has more than one organization
      [Q] Quit

    CSV files are written to the current folder, named <Topic>_<org>_<yyyyMMdd-HHmmss>.csv.
    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-DeviceInventory.ps1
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

function Export-Report([object[]]$Rows, [string]$Topic, [string]$OrgTag) {
    if (-not $Rows) { Write-Host 'Nothing to export.' -ForegroundColor Yellow; return }
    $path = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, $OrgTag, (Get-Date))
    $Rows | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    Write-Host "Saved to $path" -ForegroundColor Green
}

function Get-NetworkNames([string]$OrgId) {
    # networkId -> network name, for one organization
    $map = @{}
    foreach ($n in @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages)) {
        $map[$n.id] = $n.name
    }
    return $map
}

#endregion

#region ================= Data collection =================

function Get-InventoryRows([object]$Org) {
    Write-Host "Reading inventory of '$($Org.name)'..." -ForegroundColor DarkGray
    $devices  = @(Invoke-Meraki -Path "/organizations/$($Org.id)/devices?perPage=1000" -AllPages)
    # /devices/statuses is marked deprecated in the API docs; it is still the source of status and public IP here
    $statuses = @(Invoke-Meraki -Path "/organizations/$($Org.id)/devices/statuses?perPage=1000" -AllPages)
    $netNames = Get-NetworkNames $Org.id

    $stBySerial = @{}
    foreach ($s in $statuses) { $stBySerial[$s.serial] = $s }

    foreach ($d in $devices) {
        $s = $stBySerial[$d.serial]
        [pscustomobject]@{
            Organization = $Org.name
            Model        = $d.model
            Serial       = $d.serial
            Name         = $d.name
            ProductType  = $d.productType
            Network      = $netNames[$d.networkId]
            Tags         = (@($d.tags) -join ';')
            Firmware     = $d.firmware
            Status       = if ($s) { $s.status } else { 'unknown' }
            LanIp        = if ($d.lanIp) { $d.lanIp } elseif ($s) { $s.lanIp } else { '' }
            PublicIp     = if ($s) { $s.publicIp } else { '' }
            Mac          = $d.mac
            Address      = $d.address
        }
    }
}

function Get-InventoryForOrgs([object[]]$Orgs) {
    $rows = @()
    foreach ($o in $Orgs) {
        try { $rows += @(Get-InventoryRows $o) }
        catch { Write-Host "Could not read '$($o.name)': $_" -ForegroundColor Red }
    }
    return @($rows)
}

#endregion

#region ================= Reports =================

function Show-InventoryTable([object[]]$Rows) {
    $Rows | Sort-Object Organization, Network, Model, Serial |
        Format-Table Organization, Network, Name, Model, Serial, ProductType, Status, Firmware, LanIp, PublicIp -AutoSize | Out-Host
}

function Show-FullInventory([object[]]$Orgs) {
    $rows = Get-InventoryForOrgs $Orgs
    if (-not $rows) { Write-Host 'No devices found.' -ForegroundColor Yellow; return }
    Show-InventoryTable $rows
    Write-Host "Devices: $($rows.Count)" -ForegroundColor Green
    Export-Report $rows 'DeviceInventory' (Get-FileTag $Orgs)
}

function Show-ByProductType([object[]]$Orgs) {
    $rows = Get-InventoryForOrgs $Orgs
    if (-not $rows) { Write-Host 'No devices found.' -ForegroundColor Yellow; return }
    $types = @($rows | Where-Object { $_.ProductType } | Select-Object -ExpandProperty ProductType -Unique | Sort-Object)
    if (-not $types) { Write-Host 'No product types found.' -ForegroundColor Yellow; return }
    $type = Select-FromMenu -Items $types -Title 'Product type' -Label { param($t) "$t" } -AllowBack
    if (-not $type) { return }

    $sel = @($rows | Where-Object { $_.ProductType -eq $type })
    Show-InventoryTable $sel
    Write-Host "Product type '$type': $($sel.Count) device(s)" -ForegroundColor Green
    Export-Report $sel "DeviceInventory-$type" (Get-FileTag $Orgs)
}

function Show-Summary([object[]]$Orgs) {
    $rows = Get-InventoryForOrgs $Orgs
    if (-not $rows) { Write-Host 'No devices found.' -ForegroundColor Yellow; return }

    $out = @()
    foreach ($group in @(
            @{ Name = 'Model';       Key = 'Model' },
            @{ Name = 'ProductType'; Key = 'ProductType' },
            @{ Name = 'Status';      Key = 'Status' })) {
        Write-Host "`nDevices per $($group.Name)" -ForegroundColor Cyan
        $counts = @($rows | Group-Object $group.Key | Sort-Object Count -Descending | ForEach-Object {
            [pscustomobject]@{ Breakdown = $group.Name; Value = "$($_.Name)"; Count = $_.Count }
        })
        $counts | Select-Object Value, Count | Format-Table -AutoSize | Out-Host
        $out += $counts
    }
    Write-Host "Total devices: $($rows.Count)" -ForegroundColor Green
    Export-Report $out 'DeviceInventorySummary' (Get-FileTag $Orgs)
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Device Inventory (read-only)' -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$targets = Select-Organizations $orgs
Write-Host ("Scope: {0}" -f (($targets | ForEach-Object { $_.name }) -join ', ')) -ForegroundColor Green

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Scope: $($targets.Count) organization(s)"
    Write-Host '  [1] Full inventory          (read-only)'
    Write-Host '  [2] Filter by product type  (read-only)'
    Write-Host '  [3] Summary counts          (read-only)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-FullInventory $targets }
            '^2$'    { Show-ByProductType $targets }
            '^3$'    { Show-Summary $targets }
            '^[oO]$' { if ($orgs.Count -gt 1) { $targets = Select-Organizations $orgs } }
            '^[qQ]$' { $script:Headers = $null; Write-Host 'Bye.'; return }
            default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $_" -ForegroundColor Red
    }
}
} finally { $script:Headers = $null }

#endregion
