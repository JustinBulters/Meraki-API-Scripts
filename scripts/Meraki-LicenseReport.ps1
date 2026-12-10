# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki license and end-of-life report (read-only, GET requests only).

.DESCRIPTION
    Reports licensing and hardware lifecycle for one organization or all organizations:

      GET /organizations/{orgId}/licenses/overview   co-term shape OR per-device shape
                                                     (subscription orgs: unsupported, see next line)
      GET /administered/licensing/subscription/subscriptions?organizationIds[]={orgId}
                                                     subscriptions: status, start/end date, seats
      GET /organizations/{orgId}/licenses            per-device licenses (co-term orgs: unavailable, skipped)
      GET /organizations/{orgId}/inventory/devices   EoX (end-of-sale / end-of-support) and license expiry
      GET /organizations/{orgId}/networks            network names

    Licenses expiring within N days (default 90) and devices with an end-of-sale or
    end-of-support status are highlighted.

    Run the script and follow the menus:

      [1] Full license report      - overview, per-device licenses, expiring list, EoX list (read-only)
      [2] End-of-life report only  - devices with EoX status, sorted by end-of-support date (read-only)
      [3] Change expiry window     - change N (days) used for the expiring list
      [O] Switch organization      - only shown when the key has more than one organization
      [Q] Quit

    CSV files are written to the current folder: Licenses_<org>_<timestamp>.csv and
    EoX_<org>_<timestamp>.csv.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-LicenseReport.ps1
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

$script:ExpiryDays = 90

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

function ConvertTo-UtcDate($Value) {
    # Works whether ConvertFrom-Json gave us a string or already a DateTime (Windows PowerShell 5.1 / 7+)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime() }
    # The co-term overview returns dates like "Mar 5, 2029 UTC", which .NET cannot parse with the suffix
    $text = ("$Value".Trim()) -replace '\s+UTC$', ''
    $styles = [Globalization.DateTimeStyles]::AssumeUniversal -bor [Globalization.DateTimeStyles]::AdjustToUniversal
    $d = [datetime]::MinValue
    if ([datetime]::TryParse($text, [Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$d)) { return $d }
    return $null
}

function Format-Date($Value) {
    $u = ConvertTo-UtcDate $Value
    if ($null -eq $u) { return '' }
    return $u.ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
}

function Get-DaysLeft($Value) {
    $u = ConvertTo-UtcDate $Value
    if ($null -eq $u) { return $null }
    return [int][math]::Floor(($u - (Get-Date).ToUniversalTime()).TotalDays)
}

function Get-ExpiryFlag($DaysLeft, [string]$State) {
    if ($null -eq $DaysLeft) { if ($State) { return $State }; return 'No expiry date' }
    if ($DaysLeft -lt 0) { return 'EXPIRED' }
    if ($DaysLeft -le $script:ExpiryDays) { return 'EXPIRING' }
    return 'OK'
}

function Test-ObjProperty([object]$Obj, [string]$Name) {
    return ($null -ne $Obj -and $Obj.PSObject.Properties.Name -contains $Name)
}

function Read-ExpiryDays {
    $a = Read-Host 'Warn about licenses expiring within how many days? (Enter = 90)'
    $n = 0
    if ([string]::IsNullOrWhiteSpace($a)) { return 90 }
    if ([int]::TryParse($a.Trim(), [ref]$n) -and $n -ge 1 -and $n -le 3650) { return $n }
    Write-Host 'Not a valid number, using 90.' -ForegroundColor Yellow
    return 90
}

#endregion

#region ================= Data collection =================

function Get-LicenseOverview([object]$Org) {
    # Co-term shape:    status, expirationDate, licensedDeviceCounts
    # Per-device shape: licenseCount, states, licenseTypes, systemsManager
    # Subscription orgs: this call answers 400 "Unsupported for organizations in subscriptions licensing"
    try { return Invoke-Meraki -Path "/organizations/$($Org.id)/licenses/overview" }
    catch {
        if ("$_" -match 'subscriptions licensing') { return [pscustomobject]@{ licensingModel = 'subscription' } }
        Write-Host "Could not read license overview of '$($Org.name)': $_" -ForegroundColor Red
        return $null
    }
}

function Get-SubscriptionRows([object]$Org) {
    # Subscription licensing: one row per subscription, in the same columns as the other license rows
    try {
        $subs = @(Invoke-Meraki -Path "/administered/licensing/subscription/subscriptions?organizationIds[]=$($Org.id)&perPage=100" -AllPages)
    } catch {
        Write-Host "  Could not read subscriptions of '$($Org.name)': $_" -ForegroundColor Red
        return @()
    }
    foreach ($s in $subs) {
        $days  = Get-DaysLeft $s.endDate
        $types = @($s.productTypes) -join ', '
        $seats = if ($s.counts -and $s.counts.seats) { "seats $($s.counts.seats.assigned)/$($s.counts.seats.limit)" } else { '' }
        [pscustomobject]@{
            Organization   = $Org.name
            Model          = 'Subscription'
            LicenseType    = ("$($s.subscriptionId) $(if ($s.description) { "($($s.description)) " })[$types] $seats").Trim()
            Serial         = ''
            Network        = ''
            State          = $s.status
            ActivationDate = Format-Date $s.startDate
            ExpirationDate = Format-Date $s.endDate
            DaysLeft       = $days
            # A canceled / expired subscription shows its status instead of "OK" based on the end date
            Flag           = if (-not $s.status -or $s.status -eq 'active') { Get-ExpiryFlag $days $s.status } else { "$($s.status)".ToUpper() }
            OrderNumber    = $s.webOrderId
        }
    }
}

function Show-LicenseOverview([object]$Ov) {
    if ($null -eq $Ov) { return }
    if (Test-ObjProperty $Ov 'licensingModel') {
        Write-Host '  Licensing model: subscription' -ForegroundColor Green
    }
    elseif ((Test-ObjProperty $Ov 'licenseCount') -or (Test-ObjProperty $Ov 'states')) {
        Write-Host '  Licensing model: per-device' -ForegroundColor Green
        if (Test-ObjProperty $Ov 'licenseCount') { Write-Host "  Total licenses: $($Ov.licenseCount)" }
        if (Test-ObjProperty $Ov 'states') {
            $stateRows = @(foreach ($p in $Ov.states.PSObject.Properties) {
                [pscustomobject]@{ State = $p.Name; Count = $p.Value.count }
            })
            $stateRows | Format-Table -AutoSize | Out-Host
        }
        if (Test-ObjProperty $Ov 'licenseTypes') {
            $typeRows = @($Ov.licenseTypes | ForEach-Object {
                [pscustomobject]@{ LicenseType = $_.licenseType; Unassigned = $_.counts.unassigned }
            })
            $typeRows | Format-Table -AutoSize | Out-Host
        }
    }
    elseif ((Test-ObjProperty $Ov 'expirationDate') -or (Test-ObjProperty $Ov 'licensedDeviceCounts')) {
        Write-Host '  Licensing model: co-termination' -ForegroundColor Green
        if (Test-ObjProperty $Ov 'status') { Write-Host "  Status: $($Ov.status)" }
        if (Test-ObjProperty $Ov 'expirationDate') {
            Write-Host "  Expires: $(Format-Date $Ov.expirationDate)  ($(Get-DaysLeft $Ov.expirationDate) days left)"
        }
        if (Test-ObjProperty $Ov 'licensedDeviceCounts') {
            $countRows = @(foreach ($p in $Ov.licensedDeviceCounts.PSObject.Properties) {
                [pscustomobject]@{ DeviceType = $p.Name; Licensed = $p.Value }
            })
            $countRows | Format-Table -AutoSize | Out-Host
        }
    }
    else {
        Write-Host '  Unrecognised license overview response.' -ForegroundColor Yellow
    }
}

function New-CotermRow([object]$Org, [object]$Ov) {
    $days = Get-DaysLeft $Ov.expirationDate
    [pscustomobject]@{
        Organization   = $Org.name
        Model          = 'Co-term'
        LicenseType    = '(co-term, all device types)'
        Serial         = ''
        Network        = ''
        State          = $Ov.status
        ActivationDate = ''
        ExpirationDate = Format-Date $Ov.expirationDate
        DaysLeft       = $days
        Flag           = Get-ExpiryFlag $days $Ov.status
        OrderNumber    = ''
    }
}

function Get-PerDeviceLicenses([object]$Org, [hashtable]$NetNames) {
    # Per-device license list. Co-termination orgs do not support it, so an error is reported and skipped.
    try { $lic = @(Invoke-Meraki -Path "/organizations/$($Org.id)/licenses?perPage=1000" -AllPages) }
    catch {
        Write-Host "  Per-device license list not available for '$($Org.name)' (normal for co-term orgs): $_" -ForegroundColor DarkYellow
        return @()
    }
    foreach ($l in $lic) {
        $days = Get-DaysLeft $l.expirationDate
        [pscustomobject]@{
            Organization   = $Org.name
            Model          = 'Per-device'
            LicenseType    = $l.licenseType
            Serial         = $l.deviceSerial
            Network        = if ($l.networkId) { $NetNames[$l.networkId] } else { '' }
            State          = $l.state
            ActivationDate = Format-Date $l.activationDate
            ExpirationDate = Format-Date $l.expirationDate
            DaysLeft       = $days
            Flag           = Get-ExpiryFlag $days $l.state
            OrderNumber    = $l.orderNumber
        }
    }
}

function Get-EoxRows([object]$Org, [hashtable]$NetNames) {
    # Inventory with end-of-sale / end-of-support data. EoX is nested under the 'eox' object.
    try { $inv = @(Invoke-Meraki -Path "/organizations/$($Org.id)/inventory/devices?perPage=1000" -AllPages) }
    catch { Write-Host "Could not read inventory of '$($Org.name)': $_" -ForegroundColor Red; return @() }
    foreach ($d in $inv) {
        $eox = $d.eox
        $eoxStatus = 'none'
        if ($null -ne $eox -and $eox.status) { $eoxStatus = $eox.status }
        $supportDays = $null
        if ($null -ne $eox) { $supportDays = Get-DaysLeft $eox.endOfSupportAt }
        $licDays = Get-DaysLeft $d.licenseExpirationDate
        [pscustomobject]@{
            Organization       = $Org.name
            Serial             = $d.serial
            Model              = $d.model
            Name               = $d.name
            ProductType        = $d.productType
            # Inventory also lists devices that are not in a network (networkId = null)
            Network            = if ($d.networkId) { $NetNames[$d.networkId] } else { '(not in a network)' }
            EoxStatus          = $eoxStatus
            EndOfSale          = if ($null -ne $eox) { Format-Date $eox.endOfSaleAt } else { '' }
            EndOfSupport       = if ($null -ne $eox) { Format-Date $eox.endOfSupportAt } else { '' }
            DaysToEndOfSupport = $supportDays
            LicenseExpiration  = Format-Date $d.licenseExpirationDate
            LicenseDaysLeft    = $licDays
            LicenseFlag        = Get-ExpiryFlag $licDays ''
        }
    }
}

#endregion

#region ================= Reports =================

function Show-LicenseReport([object[]]$Orgs, [bool]$IncludeLicenses) {
    $allLic = @()
    $allEox = @()

    foreach ($o in $Orgs) {
        Write-Host "`n=== $($o.name) ===" -ForegroundColor Cyan
        Write-Host "Reading licensing and inventory of '$($o.name)'..." -ForegroundColor DarkGray
        $netNames = @{}
        try { $netNames = Get-NetworkNames $o.id } catch { Write-Host "Could not read networks: $_" -ForegroundColor Yellow }

        if ($IncludeLicenses) {
            $ov = Get-LicenseOverview $o
            Show-LicenseOverview $ov
            if (Test-ObjProperty $ov 'licensingModel') {
                $subRows = @(Get-SubscriptionRows $o)
                if ($subRows) { $subRows | Format-Table LicenseType, State, ActivationDate, ExpirationDate, DaysLeft, Flag -AutoSize | Out-Host }
                $allLic += $subRows
            } else {
                if (Test-ObjProperty $ov 'expirationDate') { $allLic += @(New-CotermRow $o $ov) }
                $allLic += @(Get-PerDeviceLicenses $o $netNames)
            }
        }
        $allEox += @(Get-EoxRows $o $netNames)
    }

    if ($IncludeLicenses) {
        $flagged = @($allLic | Where-Object { $_.Flag -in 'EXPIRED', 'EXPIRING' } | Sort-Object DaysLeft)
        Write-Host "`nLicenses expired or expiring within $script:ExpiryDays days" -ForegroundColor Cyan
        if ($flagged) {
            $flagged | Format-Table Organization, Model, LicenseType, Serial, Network, State, ExpirationDate, DaysLeft, Flag -AutoSize | Out-Host
        } else {
            Write-Host '  None.' -ForegroundColor Green
        }
        Write-Host "Expired: $(@($allLic | Where-Object { $_.Flag -eq 'EXPIRED' }).Count)   Expiring: $(@($allLic | Where-Object { $_.Flag -eq 'EXPIRING' }).Count)" -ForegroundColor Yellow
        Export-Report $allLic 'Licenses' (Get-FileTag $Orgs)
    }

    $eoxFlagged = @($allEox | Where-Object { $_.EoxStatus -ne 'none' } | Sort-Object DaysToEndOfSupport)
    Write-Host "`nDevices with an end-of-sale / end-of-support status: $($eoxFlagged.Count) of $($allEox.Count)" -ForegroundColor Cyan
    if ($eoxFlagged) {
        $eoxFlagged | Format-Table Organization, Serial, Model, Name, Network, EoxStatus, EndOfSale, EndOfSupport, DaysToEndOfSupport -AutoSize | Out-Host
    }
    Export-Report $allEox 'EoX' (Get-FileTag $Orgs)
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki License Report (read-only)'  -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$targets = Select-Organizations $orgs
Write-Host ("Scope: {0}" -f (($targets | ForEach-Object { $_.name }) -join ', ')) -ForegroundColor Green
$script:ExpiryDays = Read-ExpiryDays

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Scope: $($targets.Count) organization(s)   Expiry window: $script:ExpiryDays days"
    Write-Host '  [1] Full license report      (read-only)'
    Write-Host '  [2] End-of-life report only  (read-only)'
    Write-Host '  [3] Change expiry window'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-LicenseReport $targets $true }
            '^2$'    { Show-LicenseReport $targets $false }
            '^3$'    { $script:ExpiryDays = Read-ExpiryDays }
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
