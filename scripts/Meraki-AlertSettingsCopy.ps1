# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki alert settings tool: view and copy network/template alert settings.

.DESCRIPTION
    Run the script and follow the menus:

      [1] View (read-only)  - show the alert settings of networks and/or configuration templates:
                              default destinations (emails, all admins, SNMP, webhook servers) and
                              every enabled alert type with its filters. Optional CSV export.
                              GET requests only.
      [2] Copy              - copy the alert settings from one network/template to one or more
                              networks/templates in the same or another organization (a second
                              API key can be entered for the target organization).
                              Webhook (HTTP server) IDs are network-specific: the script lists the
                              source webhook servers, matches them in each target by name + URL,
                              offers to create missing ones (the shared secret is NOT returned by the
                              API, so you are asked to enter it or leave it empty) and remaps the IDs.
                              Alert types the target does not support (e.g. product type missing) are
                              reported; optionally the script retries without those alert types.
                              A preview is shown, a confirmation is required and a change log CSV
                              is written.
      [Q] Quit

    Notes
      - The 'muting' section of the alert settings is not copied.
      - The API key is asked interactively every time it runs and is never stored on disk,
        so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-AlertSettingsCopy.ps1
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

#region ================= Data collection / formatting =================

function Get-SafeName([string]$Name) {
    $s = ($Name -replace '[^A-Za-z0-9._-]+', '_').Trim('_')
    if (-not $s) { $s = 'unnamed' }
    return $s
}

function Get-AlertLocations([string]$OrgId, [hashtable]$Headers) {
    # Places that own alert settings: configuration templates and all networks.
    $items = @()
    try {
        $items += Invoke-Meraki -Path "/organizations/$OrgId/configTemplates" -Headers $Headers |
            ForEach-Object { [pscustomobject]@{ Kind = 'Template'; Name = $_.name; Id = $_.id; Bound = $false } }
    } catch { Write-Warning "Could not read templates: $_" }
    $items += Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages -Headers $Headers |
        ForEach-Object { [pscustomobject]@{ Kind = 'Network'; Name = $_.name; Id = $_.id; Bound = [bool]$_.isBoundToConfigTemplate } }
    return @($items | Sort-Object Kind, Name)
}

function Get-LocationLabel([object]$l) {
    $bound = if ($l.Bound) { ' (bound to a template)' } else { '' }
    return "[$($l.Kind)] $($l.Name)$bound"
}

function Get-HttpServers([string]$NetId, [hashtable]$Headers) {
    # Returns @{ Ok; Servers }. Ok = $false when the endpoint is not available for this network/template.
    # Webhook HTTP servers: GET /networks/{networkId}/webhooks/httpServers
    try {
        $servers = @(Invoke-Meraki -Path "/networks/$NetId/webhooks/httpServers" -Headers $Headers |
            Where-Object { $null -ne $_ })
        return [pscustomobject]@{ Ok = $true; Servers = $servers }
    } catch {
        return [pscustomobject]@{ Ok = $false; Servers = @(); Error = "$_" }
    }
}

function Format-Hooks([object[]]$Ids, [hashtable]$NameById) {
    $names = foreach ($id in @($Ids | Where-Object { $_ })) {
        if ($NameById -and $NameById.ContainsKey([string]$id)) { $NameById[[string]$id] } else { [string]$id }
    }
    return (@($names) -join '; ')
}

function Format-Filters([object]$Filters) {
    if ($null -eq $Filters) { return '' }
    if (@($Filters.PSObject.Properties).Count -eq 0) { return '' }
    return (ConvertTo-Json -InputObject $Filters -Compress -Depth 10)
}

# Signature strings used to compare current and desired settings
function Get-DestSig([object]$D) {
    if ($null -eq $D) { return 'emails=;admins=False;snmp=False;hooks=' }
    $em = (@($D.emails) | Where-Object { $_ } | ForEach-Object { "$_".ToLower() } | Sort-Object) -join ','
    $hk = (@($D.httpServerIds) | Where-Object { $_ } | ForEach-Object { "$_" } | Sort-Object) -join ','
    return "emails=$em;admins=$([bool]$D.allAdmins);snmp=$([bool]$D.snmp);hooks=$hk"
}

function Get-AlertSig([object]$A) {
    return "enabled=$([bool]$A.enabled);" + (Get-DestSig $A.alertDestinations) + ";filters=" + (Format-Filters $A.filters)
}

#endregion

#region ================= [1] View (read-only) =================

function Show-AlertReport([object[]]$Orgs, [object]$CurrentOrg) {
    $orgList = @($CurrentOrg)
    $locScope = $null
    if ($Orgs.Count -gt 1) {
        $scopes = @(
            [pscustomobject]@{ Name = "This organization ($($CurrentOrg.name))"; All = $false },
            [pscustomobject]@{ Name = 'All organizations'; All = $true }
        )
        $s = Select-FromMenu -Items $scopes -Title 'Report scope' -Label { param($x) $x.Name } -AllowBack
        if (-not $s) { return }
        if ($s.All) { $orgList = $Orgs }
    }

    $rows    = @()
    $summary = @()
    foreach ($o in $orgList) {
        $locs = Get-AlertLocations $o.id $script:Headers
        if (-not $locs) { Write-Host "No networks or templates in '$($o.name)'." -ForegroundColor Yellow; continue }
        if ($orgList.Count -eq 1) {
            $locs = Select-MultipleFromMenu -Items $locs -Title "Networks/templates in '$($o.name)'" -Label { param($l) Get-LocationLabel $l }
            if (-not $locs) { return }
        }

        $i = 0
        foreach ($loc in $locs) {
            $i++
            Write-Progress -Activity "Reading alert settings ($($o.name))" -Status $loc.Name -PercentComplete (100 * $i / [math]::Max(1, @($locs).Count))
            try {
                # GET /networks/{networkId}/alerts/settings
                $st = Invoke-Meraki -Path "/networks/$($loc.Id)/alerts/settings"
            } catch {
                Write-Warning "$($loc.Name): $_"
                $rows += [pscustomobject]@{ Org = $o.name; Location = $loc.Name; Kind = $loc.Kind; Scope = 'ERROR'; AlertType = "$_"
                    Enabled = ''; Emails = ''; AllAdmins = ''; Snmp = ''; Webhooks = ''; Filters = '' }
                continue
            }
            $srv = Get-HttpServers $loc.Id $script:Headers
            $nameById = @{}
            foreach ($sv in $srv.Servers) { $nameById[[string]$sv.id] = $sv.name }

            $dd = $st.defaultDestinations
            $rows += [pscustomobject]@{
                Org = $o.name; Location = $loc.Name; Kind = $loc.Kind; Scope = 'Default'; AlertType = ''; Enabled = ''
                Emails    = (@($dd.emails) | Where-Object { $_ }) -join '; '
                AllAdmins = [bool]$dd.allAdmins
                Snmp      = [bool]$dd.snmp
                Webhooks  = Format-Hooks $dd.httpServerIds $nameById
                Filters   = ''
            }
            $enabled = @($st.alerts | Where-Object { $_.enabled })
            foreach ($a in $enabled) {
                $ad = $a.alertDestinations
                $rows += [pscustomobject]@{
                    Org = $o.name; Location = $loc.Name; Kind = $loc.Kind; Scope = 'Alert'; AlertType = $a.type; Enabled = $true
                    Emails    = (@($ad.emails) | Where-Object { $_ }) -join '; '
                    AllAdmins = [bool]$ad.allAdmins
                    Snmp      = [bool]$ad.snmp
                    Webhooks  = Format-Hooks $ad.httpServerIds $nameById
                    Filters   = Format-Filters $a.filters
                }
            }
            $summary += [pscustomobject]@{
                Org = $o.name; Location = $loc.Name; Kind = $loc.Kind
                DefaultEmails = (@($dd.emails) | Where-Object { $_ }) -join '; '
                AllAdmins     = [bool]$dd.allAdmins
                Snmp          = [bool]$dd.snmp
                Webhooks      = Format-Hooks $dd.httpServerIds $nameById
                EnabledAlerts = $enabled.Count
            }
        }
        Write-Progress -Activity "Reading alert settings ($($o.name))" -Completed
    }

    if (-not $rows) { Write-Host 'Nothing to report.' -ForegroundColor Yellow; return }

    Write-Host "`nDefault destinations per network/template" -ForegroundColor Cyan
    $summary | Format-Table Org, Location, Kind, DefaultEmails, AllAdmins, Snmp, Webhooks, EnabledAlerts -AutoSize -Wrap | Out-Host
    Write-Host 'Enabled alert types' -ForegroundColor Cyan
    $rows | Where-Object { $_.Scope -eq 'Alert' } |
        Format-Table Location, AlertType, Emails, AllAdmins, Snmp, Webhooks, Filters -AutoSize -Wrap | Out-Host
    $errs = @($rows | Where-Object { $_.Scope -eq 'ERROR' }).Count
    if ($errs) { Write-Host "$errs network/template(s) could not be read." -ForegroundColor Yellow }

    if (Read-YesNo 'Export this report to CSV?' $true) {
        $orgName = if ($orgList.Count -eq 1) { Get-SafeName $orgList[0].name } else { 'AllOrgs' }
        $path = Join-Path (Get-Location).Path ("AlertSettings_{0}_{1:yyyyMMdd-HHmmss}.csv" -f $orgName, (Get-Date))
        $rows | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

#endregion

#region ================= [2] Copy =================

function ConvertTo-DestBody([object]$Dest, [hashtable]$Map) {
    # Builds a destinations body; webhook server IDs are remapped (unmapped ones are dropped).
    $b = [ordered]@{}
    if ($null -eq $Dest) { return $b }
    if ($Dest.PSObject.Properties['emails'])    { $b['emails']    = @(@($Dest.emails) | Where-Object { $_ }) }
    if ($Dest.PSObject.Properties['allAdmins']) { $b['allAdmins'] = [bool]$Dest.allAdmins }
    if ($Dest.PSObject.Properties['snmp'])      { $b['snmp']      = [bool]$Dest.snmp }
    if ($Dest.PSObject.Properties['httpServerIds']) {
        $ids = @()
        foreach ($id in @($Dest.httpServerIds)) {
            $k = [string]$id
            if ($id -and $Map.ContainsKey($k) -and $Map[$k]) { $ids += [string]$Map[$k] }
        }
        $b['httpServerIds'] = $ids
    }
    return $b
}

function ConvertTo-AlertBody([object]$Alert, [hashtable]$Map) {
    $b = [ordered]@{ type = [string]$Alert.type; enabled = [bool]$Alert.enabled }
    if ($Alert.alertDestinations) { $b['alertDestinations'] = ConvertTo-DestBody $Alert.alertDestinations $Map }
    if ($Alert.filters -and @($Alert.filters.PSObject.Properties).Count -gt 0) { $b['filters'] = $Alert.filters }
    return $b
}

function Send-AlertSettings {
    # PUT /networks/{networkId}/alerts/settings
    # Returns @{ Default = <result>; Types = @{ type = <result> } }.
    # With $Drop, alert types the target rejects are removed and the PUT is retried; when the
    # error does not name the offending type, every alert type is sent on its own.
    param([string]$NetId, [hashtable]$Headers, [object]$DefaultBody, [object[]]$Alerts, [bool]$Drop)
    $res = @{ Default = ''; Types = @{} }
    $remaining   = @($Alerts | Where-Object { $null -ne $_ })
    $sendDefault = ($null -ne $DefaultBody)
    $path = "/networks/$NetId/alerts/settings"

    for ($try = 0; $try -lt 6; $try++) {
        if (-not $sendDefault -and $remaining.Count -eq 0) { return $res }
        $body = @{}
        if ($sendDefault)         { $body['defaultDestinations'] = $DefaultBody }
        if ($remaining.Count -gt 0) { $body['alerts'] = @($remaining) }
        try {
            Invoke-Meraki -Method PUT -Path $path -Body $body -Headers $Headers | Out-Null
            if ($sendDefault) { $res.Default = 'OK' }
            foreach ($a in $remaining) { $res.Types[[string]$a.type] = 'OK' }
            return $res
        } catch {
            $err = "$_"
            if (-not $Drop) {
                if ($sendDefault) { $res.Default = "FAILED: $err" }
                foreach ($a in $remaining) { $res.Types[[string]$a.type] = "FAILED: $err" }
                return $res
            }
            $hits = @($remaining | Where-Object {
                $err -match ('(?<![A-Za-z0-9_])' + [regex]::Escape([string]$_.type) + '(?![A-Za-z0-9_])') })
            if ($hits.Count -eq 0) { break }
            foreach ($h in $hits) { $res.Types[[string]$h.type] = "DROPPED (not supported by target): $err" }
            $remaining = @($remaining | Where-Object { $hits -notcontains $_ })
        }
    }

    # Fallback: send the defaults and each alert type separately so one bad type cannot block the rest
    if ($sendDefault -and $res.Default -eq '') {
        try {
            Invoke-Meraki -Method PUT -Path $path -Body @{ defaultDestinations = $DefaultBody } -Headers $Headers | Out-Null
            $res.Default = 'OK'
        } catch { $res.Default = "FAILED: $_" }
    }
    foreach ($a in $remaining) {
        $t = [string]$a.type
        if ($res.Types.ContainsKey($t)) { continue }
        try {
            Invoke-Meraki -Method PUT -Path $path -Body @{ alerts = @($a) } -Headers $Headers | Out-Null
            $res.Types[$t] = 'OK'
        } catch {
            $res.Types[$t] = "DROPPED (not supported by target): $_"
        }
    }
    return $res
}

function Copy-AlertSettings([object[]]$Orgs) {
    $srcHeaders = $script:Headers
    $kindLabel  = { param($l) Get-LocationLabel $l }

    # ---- Source ----
    $srcOrg = if ($Orgs.Count -eq 1) { $Orgs[0] } else {
        Select-FromMenu -Items $Orgs -Title 'SOURCE organization' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $srcOrg) { return }

    $srcLocs = Get-AlertLocations $srcOrg.id $srcHeaders
    if (-not $srcLocs) { Write-Host 'No templates or networks in this organization.' -ForegroundColor Yellow; return }
    $srcLoc = Select-FromMenu -Items $srcLocs -Title "SOURCE template/network in '$($srcOrg.name)'" -Label $kindLabel -AllowBack
    if (-not $srcLoc) { return }

    $src = $null
    try { $src = Invoke-Meraki -Path "/networks/$($srcLoc.Id)/alerts/settings" -Headers $srcHeaders }
    catch { Write-Host "Could not read alert settings: $_" -ForegroundColor Red; return }
    $srcAlerts = @($src.alerts | Where-Object { $_ -and $_.type })

    $srv = Get-HttpServers $srcLoc.Id $srcHeaders
    $srcServers = @($srv.Servers)
    $srvById = @{}
    foreach ($sv in $srcServers) { $srvById[[string]$sv.id] = $sv }

    # Webhook server IDs actually used by the source settings
    $usedIds = @()
    $usedIds += @($src.defaultDestinations.httpServerIds)
    foreach ($a in $srcAlerts) { $usedIds += @($a.alertDestinations.httpServerIds) }
    $usedIds = @($usedIds | Where-Object { $_ } | ForEach-Object { [string]$_ } | Sort-Object -Unique)

    Write-Host "`nSource: $(Get-LocationLabel $srcLoc)" -ForegroundColor Cyan
    Write-Host ("  Default destinations: {0}" -f (Get-DestSig $src.defaultDestinations))
    Write-Host ("  Alert types: {0} ({1} enabled)   Webhook servers used: {2}" -f $srcAlerts.Count,
        @($srcAlerts | Where-Object { $_.enabled }).Count, $usedIds.Count)
    if (-not $srv.Ok -and $usedIds.Count -gt 0) {
        Write-Warning "Webhook servers of the source could not be read: $($srv.Error)"
    }
    if (-not $srcAlerts -and -not $src.defaultDestinations) { Write-Host 'Source has no alert settings.' -ForegroundColor Yellow; return }

    # ---- Target ----
    if (Read-YesNo 'Is the TARGET organization reachable with the same API key?' $true) {
        $dstHeaders = $srcHeaders
        $dstOrgs    = $Orgs
    } else {
        $session = New-MerakiSession 'Enter API key for the TARGET organization'
        if (-not $session) { return }
        $dstHeaders = $session.Headers
        $dstOrgs    = $session.Orgs
    }

    $dstOrg = if ($dstOrgs.Count -eq 1) { $dstOrgs[0] } else {
        Select-FromMenu -Items $dstOrgs -Title 'TARGET organization' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $dstOrg) { return }

    $dstLocs = @(Get-AlertLocations $dstOrg.id $dstHeaders | Where-Object { $_.Id -ne $srcLoc.Id })
    if (-not $dstLocs) { Write-Host 'No templates or networks in the target organization.' -ForegroundColor Yellow; return }
    $targets = Select-MultipleFromMenu -Items $dstLocs -Title "TARGET template(s)/network(s) in '$($dstOrg.name)'" -Label $kindLabel
    if (-not $targets) { return }

    $drop = Read-YesNo 'If a target rejects alert types (e.g. product type missing), retry without those types?' $true

    # ---- Read targets and match webhook servers ----
    $plans = @()
    foreach ($t in $targets) {
        $cur = $null
        $curErr = ''
        try { $cur = Invoke-Meraki -Path "/networks/$($t.Id)/alerts/settings" -Headers $dstHeaders }
        catch { $curErr = "$_"; Write-Warning "Could not read current alert settings of '$($t.Name)': $_" }

        $map = @{}
        $missing = @()
        if ($usedIds.Count -gt 0) {
            $tsrv = Get-HttpServers $t.Id $dstHeaders
            if (-not $tsrv.Ok) { Write-Warning "Webhook servers of '$($t.Name)' could not be read: $($tsrv.Error)" }
            foreach ($id in $usedIds) {
                $s = $srvById[$id]
                if (-not $s) { $map[$id] = $null; continue }   # stale ID in source: cannot be copied
                $m = $tsrv.Servers | Where-Object { $_.name -ieq $s.name -and $_.url -ieq $s.url } | Select-Object -First 1
                if ($m) { $map[$id] = [string]$m.id } else { $map[$id] = $null; $missing += $s }
            }
        }
        $plans += [pscustomobject]@{
            Kind = $t.Kind; Target = $t.Name; TargetId = $t.Id; Cur = $cur; CurError = $curErr
            Map = $map; Missing = $missing; Items = @(); Result = ''
        }
    }

    # ---- Missing webhook servers ----
    $createMissing = $false
    $withMissing = @($plans | Where-Object { @($_.Missing).Count -gt 0 })
    if ($withMissing) {
        Write-Host "`nWebhook servers used by the source that do not exist (same name + URL) in the target:" -ForegroundColor Yellow
        foreach ($p in $withMissing) {
            Write-Host "  $($p.Target): $((@($p.Missing) | ForEach-Object { "$($_.name) -> $($_.url)" }) -join ' | ')"
        }
        $createMissing = Read-YesNo 'Create the missing webhook servers in the target(s)? (otherwise those destinations are dropped)' $true
    }

    # ---- Preview ----
    foreach ($p in $plans) {
        $pm = $p.Map.Clone()
        if ($createMissing) { foreach ($m in $p.Missing) { $pm[[string]$m.id] = "(new:$($m.name))" } }
        $items = @()

        $dBody = ConvertTo-DestBody $src.defaultDestinations $pm
        $oldD  = Get-DestSig $p.Cur.defaultDestinations
        $newD  = Get-DestSig $dBody
        $items += [pscustomobject]@{
            Key = 'defaultDestinations'; Type = ''; Action = $(if ($oldD -eq $newD) { 'Same' } else { 'Change' })
            Old = $oldD; New = $newD; Result = ''
        }
        foreach ($a in $srcAlerts) {
            $body = ConvertTo-AlertBody $a $pm
            $curA = $null
            if ($p.Cur) { $curA = @($p.Cur.alerts) | Where-Object { $_ -and $_.type -eq $a.type } | Select-Object -First 1 }
            $new = Get-AlertSig $body
            if ($curA) {
                $old = Get-AlertSig $curA
                $act = if ($old -eq $new) { 'Same' } else { 'Change' }
            } else {
                $old = ''
                $act = 'New'
            }
            $items += [pscustomobject]@{ Key = "alert:$($a.type)"; Type = [string]$a.type; Action = $act; Old = $old; New = $new; Result = ''; Src = $a }
        }
        $p.Items = $items
    }

    Write-Host "`nCopy alert settings from $(Get-LocationLabel $srcLoc) ($($srcOrg.name))" -ForegroundColor Cyan
    Write-Host "  -> to $($plans.Count) target(s) in $($dstOrg.name)" -ForegroundColor Cyan
    $plans | ForEach-Object {
        $its = @($_.Items)
        [pscustomobject]@{
            Kind = $_.Kind; Target = $_.Target
            DefaultDest   = ($its | Where-Object { $_.Key -eq 'defaultDestinations' }).Action
            Changed       = @($its | Where-Object { $_.Type -and $_.Action -eq 'Change' }).Count
            New           = @($its | Where-Object { $_.Type -and $_.Action -eq 'New' }).Count
            Same          = @($its | Where-Object { $_.Type -and $_.Action -eq 'Same' }).Count
            NewWebhooks   = $(if ($createMissing) { @($_.Missing).Count } else { 0 })
            DroppedHooks  = $(if ($createMissing) { 0 } else { @($_.Missing).Count })
            ReadError     = $(if ($_.CurError) { 'yes' } else { '' })
        }
    } | Format-Table -AutoSize | Out-Host

    Write-Host 'Differences (items that will be written):' -ForegroundColor Cyan
    foreach ($p in $plans) {
        $p.Items | Where-Object { $_.Action -ne 'Same' } |
            Select-Object @{n = 'Target'; e = { $p.Target } }, Key, Action, Old, New |
            Format-Table -AutoSize -Wrap | Out-Host
    }
    Write-Host 'Note: alert types the target does not support are reported after the copy.' -ForegroundColor DarkGray
    Write-Host 'Note: the "muting" section is not copied.' -ForegroundColor DarkGray

    $anyWork = (@($plans | ForEach-Object { $_.Items } | Where-Object { $_.Action -ne 'Same' }).Count -gt 0) -or
               ($createMissing -and $withMissing)
    if (-not $anyWork) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    if (-not (Read-YesNo "`nApply these changes?")) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    # ---- Webhook shared secrets (not returned by the API) ----
    $secrets = @{}
    if ($createMissing) {
        $distinct = @($withMissing | ForEach-Object { $_.Missing } | Sort-Object id -Unique)
        Write-Host "`nThe API does not return webhook shared secrets. Enter the secret for each new server (Enter = none)." -ForegroundColor Cyan
        foreach ($s in $distinct) {
            $sec = Read-Host -Prompt "Shared secret for '$($s.name)' ($($s.url))" -AsSecureString
            $secrets[[string]$s.id] = (New-Object System.Net.NetworkCredential('', $sec)).Password
        }
    }

    # ---- Apply ----
    $log = New-Object System.Collections.ArrayList
    $addLog = {
        param($target, $item, $old, $new, $result)
        [void]$log.Add([pscustomobject]@{
            Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Org = $dstOrg.name; 'Network/Target' = $target
            Item = $item; OldValue = $old; NewValue = $new; Result = $result })
    }

    $n = 0
    foreach ($p in $plans) {
        $n++
        Write-Progress -Activity 'Copying alert settings' -Status $p.Target -PercentComplete (100 * $n / $plans.Count)
        $map = $p.Map.Clone()

        foreach ($m in $p.Missing) {
            if ($createMissing) {
                try {
                    # POST /networks/{networkId}/webhooks/httpServers
                    $body = @{ name = $m.name; url = $m.url }
                    if ($secrets[[string]$m.id]) { $body['sharedSecret'] = $secrets[[string]$m.id] }
                    $new = Invoke-Meraki -Method POST -Path "/networks/$($p.TargetId)/webhooks/httpServers" -Body $body -Headers $dstHeaders
                    $map[[string]$m.id] = [string]$new.id
                    & $addLog $p.Target "webhookServer:$($m.name)" '' $m.url "OK (created, id $($new.id))"
                } catch {
                    $map[[string]$m.id] = $null
                    & $addLog $p.Target "webhookServer:$($m.name)" '' $m.url "FAILED: $_"
                    Write-Warning "$($p.Target): webhook server '$($m.name)': $_"
                }
            } else {
                & $addLog $p.Target "webhookServer:$($m.name)" '' $m.url 'Skipped (not created, destination dropped)'
            }
        }

        $todo = @($p.Items | Where-Object { $_.Action -ne 'Same' })
        if (-not $todo) { continue }
        $defaultBody = $null
        if ($todo | Where-Object { $_.Key -eq 'defaultDestinations' }) {
            $defaultBody = ConvertTo-DestBody $src.defaultDestinations $map
        }
        $alertBodies = @($todo | Where-Object { $_.Type } | ForEach-Object { ConvertTo-AlertBody $_.Src $map })

        $r = Send-AlertSettings -NetId $p.TargetId -Headers $dstHeaders -DefaultBody $defaultBody -Alerts $alertBodies -Drop $drop
        foreach ($it in $todo) {
            $res = if ($it.Key -eq 'defaultDestinations') { $r.Default } else { $r.Types[$it.Type] }
            if (-not $res) { $res = 'No result' }
            $it.Result = $res
            & $addLog $p.Target $it.Key $it.Old $it.New $res
            if ($res -ne 'OK') { Write-Warning "$($p.Target) / $($it.Key): $res" }
        }
    }
    Write-Progress -Activity 'Copying alert settings' -Completed

    # ---- Summary ----
    $allItems = @($plans | ForEach-Object { $p = $_; $_.Items | Where-Object { $_.Action -ne 'Same' } |
        Select-Object @{n = 'Target'; e = { $p.Target } }, Key, Action, Result })
    $ok      = @($allItems | Where-Object { $_.Result -eq 'OK' }).Count
    $dropped = @($allItems | Where-Object { $_.Result -like 'DROPPED*' })
    $failed  = @($allItems | Where-Object { $_.Result -ne 'OK' -and $_.Result -notlike 'DROPPED*' }).Count
    if ($dropped) {
        Write-Host "`nAlert types not supported by the target (dropped):" -ForegroundColor Yellow
        $dropped | Select-Object Target, Key | Format-Table -AutoSize | Out-Host
    }
    Write-Host "Done. Succeeded: $ok   Dropped (unsupported): $($dropped.Count)   Failed: $failed" -ForegroundColor $(if ($failed -or $dropped) { 'Yellow' } else { 'Green' })

    $logPath = Join-Path (Get-Location).Path ("AlertSettingsCopyLog_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $dstOrg.name), (Get-Date))
    $log | Export-Csv -Path $logPath -NoTypeInformation -Encoding UTF8
    Write-Host "Change log written to $logPath" -ForegroundColor Green
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Alert Settings Tool'         -ForegroundColor Cyan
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
    Write-Host '  [1] View (read-only) - alert settings per network/template'
    Write-Host '  [2] Copy             - copy alert settings to other networks/templates (same or other org)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-AlertReport $orgs $org }
            '^2$'    { Copy-AlertSettings $orgs }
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
