# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Shows where outdoor access points are used: in which organization, network and template.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Outdoor APs per network (read-only) - every network that has outdoor APs, with the number of
                                               outdoor APs, how many are online and which models; then the
                                               list of outdoor APs (name, serial, model, status, RF profile,
                                               tags, address). Optional CSV export.
      [2] AP model overview (read-only)       - every AP model in scope with its count and whether it is
                                               counted as outdoor, so you can check the model list.
      [3] Outdoor model list                  - show, add or remove outdoor models (this session only).
      [O] Switch organization (when the key has access to more than one)
      [Q] Quit

    The Meraki API has no "outdoor" flag on a device, so an AP counts as outdoor when its model starts
    with one of the models in the outdoor model list (MR58, MR62, MR66, MR70, MR72, MR74, MR76, MR78,
    MR84, MR86, CW9163E). Use option [2] to see which models you have, and -OutdoorModels or option [3]
    to change the list.

    Only GET requests are sent. Data sources (Meraki Dashboard API v1):
      GET /organizations/{id}/networks
      GET /organizations/{id}/configTemplates
      GET /organizations/{id}/devices?productTypes[]=wireless
      GET /organizations/{id}/devices/statuses?productTypes[]=wireless
      GET /organizations/{id}/wireless/rfProfiles/assignments/byDevice   (optional, RF profile)

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER OutdoorModels
    Replaces the built-in outdoor model list, e.g. -OutdoorModels MR76,MR78,MR86,CW9163E

.EXAMPLE
    .\Meraki-OutdoorApReport.ps1

.EXAMPLE
    .\Meraki-OutdoorApReport.ps1 -OutdoorModels MR70,MR76,MR78,MR86
#>

param(
    [string[]]$OutdoorModels
)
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

#region ================= Outdoor model list =================

# Meraki outdoor access point models. An AP counts as outdoor when its model starts with one of these.
# Add models here (or with -OutdoorModels / menu option [3]) when Meraki releases new outdoor APs.
$script:DefaultOutdoorModels = @(
    'MR58', 'MR62', 'MR66', 'MR70', 'MR72', 'MR74', 'MR76', 'MR78', 'MR84', 'MR86',
    'CW9163E'
)
$script:OutdoorModels = if ($OutdoorModels) { @($OutdoorModels | ForEach-Object { $_.Trim().ToUpper() } | Where-Object { $_ }) }
                        else { $script:DefaultOutdoorModels }

function Test-OutdoorModel([string]$Model) {
    if (-not $Model) { return $false }
    foreach ($m in $script:OutdoorModels) {
        if ($Model.ToUpper().StartsWith($m)) { return $true }
    }
    return $false
}

#endregion

#region ================= Data collection =================

function Get-SafeName([string]$Text) { ($Text -replace '[^A-Za-z0-9]+', '-').Trim('-') }

function Expand-Items([object[]]$Pages) {
    # Some org-wide endpoints return { items: [...], meta: {...} } per page instead of a plain array.
    foreach ($p in $Pages) {
        if ($null -eq $p) { continue }
        if ($p.PSObject.Properties['items']) { $p.items } else { $p }
    }
}

function Get-OrgAps([object]$Org, [bool]$WithRf) {
    # Returns one row per wireless device of the organization, with network, template, status,
    # location and (optionally) RF profile. All org-wide calls, so large orgs stay fast.
    $orgId = $Org.id
    Write-Host "Reading '$($Org.name)'..." -ForegroundColor DarkGray

    $netById = @{}
    foreach ($n in @(Invoke-Meraki -Path "/organizations/$orgId/networks?perPage=1000" -AllPages)) { $netById[$n.id] = $n }
    $tplName = @{}
    try { foreach ($t in @(Invoke-Meraki -Path "/organizations/$orgId/configTemplates")) { $tplName[$t.id] = $t.name } } catch {}

    $aps = @(Invoke-Meraki -Path "/organizations/$orgId/devices?productTypes[]=wireless&perPage=1000" -AllPages)
    if (-not $aps) { return @() }

    $statusBySerial = @{}
    try {
        foreach ($s in @(Invoke-Meraki -Path "/organizations/$orgId/devices/statuses?productTypes[]=wireless&perPage=1000" -AllPages)) {
            $statusBySerial[$s.serial] = $s.status
        }
    } catch { Write-Warning "Device statuses could not be read: $_" }

    $rfBySerial = @{}
    if ($WithRf) {
        try {
            Expand-Items @(Invoke-Meraki -Path "/organizations/$orgId/wireless/rfProfiles/assignments/byDevice?perPage=1000" -AllPages) |
                ForEach-Object {
                    $rfBySerial[$_.serial] = if ($_.rfProfile -and $_.rfProfile.name) { $_.rfProfile.name } else { 'Default (inherited)' }
                }
        } catch { Write-Warning "RF profile assignments could not be read: $_" }
    }

    foreach ($ap in $aps) {
        $net = $netById[$ap.networkId]
        $tpl = ''
        if ($net -and $net.configTemplateId) {
            $tpl = if ($tplName.ContainsKey($net.configTemplateId)) { $tplName[$net.configTemplateId] } else { $net.configTemplateId }
        }
        [pscustomobject]@{
            Org       = $Org.name
            Network   = if ($net) { $net.name } else { "(unknown network $($ap.networkId))" }
            Template  = $tpl
            Name      = if ($ap.name) { $ap.name } else { $ap.mac }
            Serial    = $ap.serial
            Model     = $ap.model
            Outdoor   = Test-OutdoorModel $ap.model
            Status    = $statusBySerial[$ap.serial]
            RfProfile = if ($WithRf) { $rfBySerial[$ap.serial] } else { '' }
            Tags      = (@($ap.tags) -join ' ')
            Address   = $ap.address
            Lat       = $ap.lat
            Lng       = $ap.lng
            Firmware  = $ap.firmware
        }
    }
}

function Get-ScopeAps([object[]]$Orgs, [bool]$WithRf) {
    $all = @()
    foreach ($o in $Orgs) {
        try { $all += @(Get-OrgAps $o $WithRf) }
        catch { Write-Host "Could not read '$($o.name)': $_" -ForegroundColor Red }
    }
    return $all
}

function Export-Report([object[]]$Rows, [string]$Topic, [string]$ScopeName) {
    $file = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, (Get-SafeName $ScopeName), (Get-Date))
    $Rows | ConvertTo-SafeCsvRow | Export-Csv -Path $file -NoTypeInformation -Encoding UTF8
    Write-Host "Exported to $file" -ForegroundColor Green
}

#endregion

#region ================= [1] Outdoor APs per network =================

function Show-OutdoorReport([object[]]$Orgs, [string]$ScopeName) {
    $withRf = Read-YesNo 'Include the RF profile of each outdoor AP?' $true
    $aps = @(Get-ScopeAps $Orgs $withRf)
    $outdoor = @($aps | Where-Object { $_.Outdoor })

    Write-Host ("`n{0} AP(s) found, {1} of them outdoor." -f $aps.Count, $outdoor.Count) -ForegroundColor Cyan
    if (-not $outdoor) {
        Write-Host 'No outdoor APs in this scope. Use option [2] to check which models you have.' -ForegroundColor Yellow
        return
    }

    # Per network
    $perNet = @($outdoor | Group-Object Org, Network | ForEach-Object {
        $first = $_.Group[0]
        $models = ($_.Group | Group-Object Model | Sort-Object Name | ForEach-Object { "$($_.Count)x $($_.Name)" }) -join ', '
        [pscustomobject]@{
            Org        = $first.Org
            Network    = $first.Network
            Template   = $first.Template
            OutdoorAps = $_.Count
            Online     = @($_.Group | Where-Object { $_.Status -eq 'online' }).Count
            Models     = $models
        }
    } | Sort-Object Org, Network)

    Write-Host "`nNetworks with outdoor APs ($($perNet.Count)):" -ForegroundColor Cyan
    if ($Orgs.Count -gt 1) { $perNet | Format-Table Org, Network, Template, OutdoorAps, Online, Models -AutoSize -Wrap | Out-Host }
    else                   { $perNet | Format-Table Network, Template, OutdoorAps, Online, Models -AutoSize -Wrap | Out-Host }

    # Detail
    $detail = @($outdoor | Sort-Object Org, Network, Name)
    Write-Host "Outdoor APs ($($detail.Count)):" -ForegroundColor Cyan
    $cols = @('Network', 'Name', 'Model', 'Status')
    if ($Orgs.Count -gt 1) { $cols = @('Org') + $cols }
    if ($withRf) { $cols += 'RfProfile' }
    $cols += 'Address'
    $detail | Format-Table $cols -AutoSize -Wrap | Out-Host

    if ($withRf) {
        $noOutdoorRf = @($detail | Where-Object { $_.RfProfile -and $_.RfProfile -match 'indoor' })
        if ($noOutdoorRf) {
            Write-Host "Note: $($noOutdoorRf.Count) outdoor AP(s) use an RF profile with 'indoor' in its name - check these." -ForegroundColor Yellow
        }
    }

    if (Read-YesNo 'Export to CSV (per network + per AP)?' $true) {
        Export-Report $perNet 'OutdoorAps-PerNetwork' $ScopeName
        Export-Report ($detail | Select-Object Org, Network, Template, Name, Serial, Model, Status, RfProfile, Tags, Address, Lat, Lng, Firmware) `
            'OutdoorAps' $ScopeName
    }
}

#endregion

#region ================= [2] AP model overview =================

function Show-ModelOverview([object[]]$Orgs, [string]$ScopeName) {
    $aps = @(Get-ScopeAps $Orgs $false)
    if (-not $aps) { Write-Host 'No APs in this scope.' -ForegroundColor Yellow; return }
    $models = @($aps | Group-Object Model | ForEach-Object {
        [pscustomobject]@{
            Model    = $_.Name
            Count    = $_.Count
            Outdoor  = if (Test-OutdoorModel $_.Name) { 'yes' } else { 'no' }
            Networks = @($_.Group | Select-Object -ExpandProperty Network -Unique).Count
        }
    } | Sort-Object @{ Expression = 'Outdoor'; Descending = $true }, Model)
    Write-Host "`nAP models in scope (Outdoor = on the outdoor model list):" -ForegroundColor Cyan
    $models | Format-Table Model, Count, Outdoor, Networks -AutoSize | Out-Host
    Write-Host 'Is an outdoor model marked "no"? Add it with option [3].' -ForegroundColor DarkGray
    if (Read-YesNo 'Export to CSV?' $false) { Export-Report $models 'ApModels' $ScopeName }
}

#endregion

#region ================= [3] Outdoor model list =================

function Edit-OutdoorModels {
    Write-Host "`nOutdoor models (an AP is outdoor when its model starts with one of these):" -ForegroundColor Cyan
    Write-Host "  $($script:OutdoorModels -join ', ')"
    Write-Host 'Changes apply to this session only. To make them permanent, edit $script:DefaultOutdoorModels' -ForegroundColor DarkGray
    Write-Host 'at the top of the script, or start it with -OutdoorModels MR76,MR86,...' -ForegroundColor DarkGray
    Write-Host '  [A] Add model   [R] Remove model   [D] Reset to defaults   [B] Back'
    switch -Regex (Read-Host 'Choice') {
        '^[aA]$' {
            $m = (Read-Host 'Model to add (e.g. MR80)').Trim().ToUpper()
            if ($m -and $script:OutdoorModels -notcontains $m) { $script:OutdoorModels = @($script:OutdoorModels) + $m }
        }
        '^[rR]$' {
            $m = (Read-Host 'Model to remove').Trim().ToUpper()
            $script:OutdoorModels = @($script:OutdoorModels | Where-Object { $_ -ne $m })
        }
        '^[dD]$' { $script:OutdoorModels = $script:DefaultOutdoorModels }
    }
    Write-Host "Outdoor models: $($script:OutdoorModels -join ', ')" -ForegroundColor Green
}

#endregion

#region ================= Main =================

function Select-Scope([object[]]$Orgs) {
    if ($Orgs.Count -eq 1) { return [pscustomobject]@{ Name = $Orgs[0].name; Orgs = @($Orgs[0]) } }
    $items = @([pscustomobject]@{ Name = 'All organizations'; Orgs = $Orgs })
    $items += $Orgs | Sort-Object name | ForEach-Object { [pscustomobject]@{ Name = $_.name; Orgs = @($_) } }
    return (Select-FromMenu -Items $items -Title 'Organization' -Label { param($s) $s.Name })
}

$orgs = @(Connect-Meraki)
if (-not $orgs) { Write-Host 'This API key has no organizations.' -ForegroundColor Yellow; return }
$scope = Select-Scope $orgs

try {
while ($true) {
    Write-Host "`n===== Outdoor AP report - $($scope.Name) =====" -ForegroundColor Cyan
    Write-Host '  [1] Outdoor APs per network (read-only)'
    Write-Host '  [2] AP model overview      (read-only) - check which models count as outdoor'
    Write-Host '  [3] Outdoor model list     - show / add / remove models (this session)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'
    try {
        switch -Regex ($choice) {
            '^1$'    { Show-OutdoorReport $scope.Orgs $scope.Name }
            '^2$'    { Show-ModelOverview $scope.Orgs $scope.Name }
            '^3$'    { Edit-OutdoorModels }
            '^[oO]$' { if ($orgs.Count -gt 1) { $scope = Select-Scope $orgs } }
            '^[qQ]$' { $script:Headers = $null; Write-Host 'Bye.'; return }
            default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $_" -ForegroundColor Red
    }
}
} finally { $script:Headers = $null }

#endregion
