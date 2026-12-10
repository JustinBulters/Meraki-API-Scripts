# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki RF profile tool.

.DESCRIPTION
    Run the script and follow the menus:

      [1] View only  - report which RF profile every AP is using (read-only, GET requests only)
      [2] Change     - pick a configuration template + one of its RF profiles and assign it
                       to every AP in all networks bound to that template
      [3] Copy       - copy an RF profile from one organization/template/network to one or
                       more templates/networks in another (or the same) organization.
                       A second API key can be entered for the target organization.
      [Q] Quit

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-RfProfileTool.ps1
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

function Get-WirelessNetworks([string]$OrgId) {
    @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages |
        Where-Object { $_.productTypes -contains 'wireless' })
}

function Get-Templates([string]$OrgId) {
    @(Invoke-Meraki -Path "/organizations/$OrgId/configTemplates")
}

function Get-WirelessDevices([string]$OrgId, [hashtable]$NetById) {
    @(Invoke-Meraki -Path "/organizations/$OrgId/devices?productTypes[]=wireless&perPage=1000" -AllPages |
        Where-Object { $NetById.ContainsKey($_.networkId) })
}

function Get-ApRfProfileId([string]$Serial) {
    try { return (Invoke-Meraki -Path "/devices/$Serial/wireless/radio/settings").rfProfileId }
    catch { Write-Warning "Radio settings for ${Serial}: $_"; return '?' }
}

#endregion

#region ================= [1] View only =================

function Show-Report([string]$OrgId) {
    $networks  = Get-WirelessNetworks $OrgId
    $templates = Get-Templates $OrgId
    $tplName = @{}
    $templates | ForEach-Object { $tplName[$_.id] = $_.name }

    # Scope
    $scopes = @([pscustomobject]@{ Name = 'All wireless networks'; Id = $null })
    $scopes += $templates | ForEach-Object { [pscustomobject]@{ Name = "Template: $($_.name)"; Id = $_.id } }
    $scope = Select-FromMenu -Items $scopes -Title 'Report scope' -Label { param($s) $s.Name } -AllowBack
    if (-not $scope) { return }
    if ($scope.Id) { $networks = @($networks | Where-Object { $_.configTemplateId -eq $scope.Id }) }
    if (-not $networks) { Write-Host 'No wireless networks in this scope.' -ForegroundColor Yellow; return }

    # RF profiles per network (+ template profiles for bound networks)
    $profileName = @{}
    $defaults    = @{}
    $tplCache    = @{}
    foreach ($net in $networks) {
        $profiles = @()
        try { $profiles = @(Invoke-Meraki -Path "/networks/$($net.id)/wireless/rfProfiles") } catch {}
        if ($net.configTemplateId) {
            $tid = $net.configTemplateId
            if (-not $tplCache.ContainsKey($tid)) {
                try { $tplCache[$tid] = @(Invoke-Meraki -Path "/networks/$tid/wireless/rfProfiles") }
                catch { $tplCache[$tid] = @() }
            }
            $profiles += $tplCache[$tid]
        }
        foreach ($p in $profiles) { $profileName[$p.id] = $p.name }
        $in  = $profiles | Where-Object { $_.isIndoorDefault }  | Select-Object -First 1
        $out = $profiles | Where-Object { $_.isOutdoorDefault } | Select-Object -First 1
        $defaults[$net.id] = @{
            Indoor  = if ($in)  { $in.name }  else { 'Basic Indoor (built-in)' }
            Outdoor = if ($out) { $out.name } else { 'Basic Outdoor (built-in)' }
        }
    }

    $netById = @{}
    $networks | ForEach-Object { $netById[$_.id] = $_ }
    $aps = Get-WirelessDevices $OrgId $netById
    Write-Host "Reading radio settings of $($aps.Count) AP(s)..." -ForegroundColor DarkGray

    $i = 0
    $report = foreach ($ap in $aps) {
        $i++
        Write-Progress -Activity 'Reading AP radio settings' -Status $ap.serial -PercentComplete (100 * $i / [math]::Max(1, $aps.Count))
        $net  = $netById[$ap.networkId]
        $rfId = Get-ApRfProfileId $ap.serial
        $d    = $defaults[$net.id]

        if ($rfId -and $rfId -ne '?') {
            $name   = if ($profileName.ContainsKey($rfId)) { $profileName[$rfId] } else { "Unknown ($rfId)" }
            $source = 'Assigned'
        } elseif ($rfId -eq '?') {
            $name = 'Error reading'; $source = '-'
        } else {
            $name   = "Default (in: $($d.Indoor) / out: $($d.Outdoor))"
            $source = 'Inherited'
        }

        [pscustomobject]@{
            Network   = $net.name
            Template  = if ($net.configTemplateId -and $tplName.ContainsKey($net.configTemplateId)) { $tplName[$net.configTemplateId] } else { '' }
            AP        = if ($ap.name) { $ap.name } else { $ap.mac }
            Serial    = $ap.serial
            Model     = $ap.model
            RfProfile = $name
            Source    = $source
        }
    }
    Write-Progress -Activity 'Reading AP radio settings' -Completed

    $report | Sort-Object Network, AP | Format-Table Network, Template, AP, Model, RfProfile, Source -AutoSize | Out-Host

    Write-Host 'Summary per RF profile' -ForegroundColor Cyan
    $report | Group-Object RfProfile | Sort-Object Count -Descending |
        Select-Object Count, @{n = 'RF profile'; e = { $_.Name } } | Format-Table -AutoSize | Out-Host

    $distinct = @($report | Select-Object -ExpandProperty RfProfile -Unique)
    if ($distinct.Count -eq 1) {
        Write-Host "All $($report.Count) APs use the same RF profile: $($distinct[0])" -ForegroundColor Green
    } else {
        Write-Host "APs are using $($distinct.Count) different RF profiles." -ForegroundColor Yellow
    }

    if (Read-YesNo 'Export this report to CSV?') {
        $path = Join-Path (Get-Location) ("rf-report-{0:yyyyMMdd-HHmmss}.csv" -f (Get-Date))
        $report | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

#endregion

#region ================= [2] Change =================

function Invoke-Change([string]$OrgId) {
    # Template
    $templates = Get-Templates $OrgId
    if (-not $templates) { Write-Host 'No configuration templates in this organization.' -ForegroundColor Yellow; return }
    $template = Select-FromMenu -Items $templates -Title 'Select configuration template' `
        -Label { param($t) $t.name } -AllowBack
    if (-not $template) { return }

    # RF profile
    $profiles = @(Invoke-Meraki -Path "/networks/$($template.id)/wireless/rfProfiles")
    if (-not $profiles) {
        Write-Host "Template '$($template.name)' has no RF profiles. Create one in the template under Wireless > Radio settings first." -ForegroundColor Yellow
        return
    }
    $rf = Select-FromMenu -Items $profiles -Title "RF profiles in '$($template.name)'" -AllowBack -Label {
        param($p)
        $flags = @()
        if ($p.isIndoorDefault)  { $flags += 'indoor default' }
        if ($p.isOutdoorDefault) { $flags += 'outdoor default' }
        $suffix = if ($flags) { "  [$($flags -join ', ')]" } else { '' }
        "$($p.name)  (band: $($p.bandSelectionType))$suffix"
    }
    if (-not $rf) { return }

    # Options
    $exclude = @()
    if (Read-YesNo 'Skip outdoor APs (models MR7*, MR8*, CW917*)?' $true) {
        $exclude = @('MR7*', 'MR8*', 'CW917*')
    }
    $extra = Read-Host 'Other model patterns to skip, comma separated (Enter for none)'
    if ($extra) { $exclude += ($extra -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    $setDefault = Read-YesNo "Also try to set '$($rf.name)' as the template's indoor default (for new APs)?"

    # Bound networks + APs
    $bound = @(Get-WirelessNetworks $OrgId | Where-Object { $_.configTemplateId -eq $template.id })
    if (-not $bound) { Write-Host 'No wireless networks are bound to this template.' -ForegroundColor Yellow; return }
    $netById = @{}
    $bound | ForEach-Object { $netById[$_.id] = $_ }
    # Bound networks can have their own ID for the template's RF profile: look it up by name
    $rfIdByNet = @{}
    foreach ($net in $bound) {
        $local = $null
        try {
            $local = Invoke-Meraki -Path "/networks/$($net.id)/wireless/rfProfiles" |
                Where-Object { $_.name -eq $rf.name } | Select-Object -First 1
        } catch { Write-Warning "RF profiles for '$($net.name)': $_" }
        $rfIdByNet[$net.id] = if ($local) { $local.id } else { $rf.id }
    }

    $aps = Get-WirelessDevices $OrgId $netById
    Write-Host "Reading radio settings of $($aps.Count) AP(s) in $($bound.Count) network(s)..." -ForegroundColor DarkGray

    $i = 0
    $plan = foreach ($ap in $aps) {
        $i++
        Write-Progress -Activity 'Building plan' -Status $ap.serial -PercentComplete (100 * $i / [math]::Max(1, $aps.Count))
        $excluded = $false
        foreach ($pattern in $exclude) { if ($ap.model -like $pattern) { $excluded = $true } }
        $current  = if ($excluded) { $null } else { Get-ApRfProfileId $ap.serial }
        $targetId = $rfIdByNet[$ap.networkId]

        [pscustomobject]@{
            Network          = $netById[$ap.networkId].name
            AP               = if ($ap.name) { $ap.name } else { $ap.mac }
            Serial           = $ap.serial
            Model            = $ap.model
            CurrentProfileId = $current
            TargetProfileId  = $targetId
            Action           = if ($excluded) { 'Skip (excluded)' }
                               elseif ($current -eq $targetId -or $current -eq $rf.id) { 'Already set' }
                               else { 'Assign' }
            Result           = ''
        }
    }
    Write-Progress -Activity 'Building plan' -Completed

    $plan | Sort-Object Network, AP | Format-Table Network, AP, Model, Action -AutoSize | Out-Host
    $toChange = @($plan | Where-Object Action -eq 'Assign')
    Write-Host ("Template: {0}   Profile: {1}" -f $template.name, $rf.name) -ForegroundColor Cyan
    Write-Host ("Assign: {0}   Already set: {1}   Excluded: {2}" -f $toChange.Count,
        @($plan | Where-Object Action -eq 'Already set').Count,
        @($plan | Where-Object Action -like 'Skip*').Count) -ForegroundColor Cyan

    if (-not $toChange -and -not $setDefault) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    $answer = Read-Host "`nType YES to apply these changes (anything else cancels)"
    if ($answer -cne 'YES') { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    if ($setDefault) {
        try {
            Invoke-Meraki -Method PUT -Path "/networks/$($template.id)/wireless/rfProfiles/$($rf.id)" `
                -Body @{ isIndoorDefault = $true } | Out-Null
            Write-Host "Template indoor default set to '$($rf.name)'." -ForegroundColor Green
        } catch {
            Write-Warning "Could not set template default (the API may not allow this on templates): $_"
        }
    }

    $i = 0
    foreach ($item in $toChange) {
        $i++
        Write-Progress -Activity "Assigning '$($rf.name)'" -Status "$($item.AP) ($($item.Serial))" -PercentComplete (100 * $i / $toChange.Count)
        try {
            Invoke-Meraki -Method PUT -Path "/devices/$($item.Serial)/wireless/radio/settings" `
                -Body @{ rfProfileId = $item.TargetProfileId } | Out-Null
            $item.Result = 'OK'
        } catch {
            $item.Result = "FAILED: $_"
            Write-Warning "$($item.Serial): $_"
        }
    }
    Write-Progress -Activity "Assigning '$($rf.name)'" -Completed

    $ok     = @($toChange | Where-Object Result -eq 'OK').Count
    $failed = @($toChange | Where-Object Result -like 'FAILED*').Count
    Write-Host "`nDone. Changed: $ok   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })

    $log = Join-Path (Get-Location) ("rf-change-{0:yyyyMMdd-HHmmss}.csv" -f (Get-Date))
    $plan | Select-Object Network, AP, Serial, Model, CurrentProfileId, TargetProfileId, Action, Result,
        @{n = 'Template'; e = { $template.name } }, @{n = 'NewProfile'; e = { $rf.name } } |
        ConvertTo-SafeCsvRow | Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Log written to $log" -ForegroundColor Green
}

#endregion

#region ================= [3] Copy between organizations =================

function Get-RfLocations([string]$OrgId, [hashtable]$Headers) {
    # Places that own RF profiles: configuration templates and wireless networks that are
    # NOT bound to a template (bound networks get their profiles from the template).
    $items = @()
    try {
        $items += Invoke-Meraki -Path "/organizations/$OrgId/configTemplates" -Headers $Headers |
            ForEach-Object { [pscustomobject]@{ Kind = 'Template'; Name = $_.name; Id = $_.id } }
    } catch { Write-Warning "Could not read templates: $_" }
    $items += Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages -Headers $Headers |
        Where-Object { $_.productTypes -contains 'wireless' -and -not $_.isBoundToConfigTemplate } |
        ForEach-Object { [pscustomobject]@{ Kind = 'Network'; Name = $_.name; Id = $_.id } }
    return @($items | Sort-Object Kind, Name)
}

function ConvertTo-RfProfileBody([object]$RfProfile, [string]$NewName, [bool]$SetDefault) {
    # Copy every setting except read-only/identity fields and the default flags.
    $skip = @('id', 'networkId', 'isIndoorDefault', 'isOutdoorDefault')
    $body = [ordered]@{}
    foreach ($p in $RfProfile.PSObject.Properties) {
        if ($skip -notcontains $p.Name -and $null -ne $p.Value) { $body[$p.Name] = $p.Value }
    }
    # Per-SSID settings may contain the (read-only) SSID name; the target's SSIDs have their own.
    if ($body.Contains('perSsidSettings') -and $body['perSsidSettings']) {
        $clone = $body['perSsidSettings'] | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        foreach ($ssid in $clone.PSObject.Properties) {
            if ($ssid.Value -and $ssid.Value.PSObject.Properties['name']) {
                $ssid.Value.PSObject.Properties.Remove('name')
            }
        }
        $body['perSsidSettings'] = $clone
    }
    $body['name'] = $NewName
    if ($SetDefault) { $body['isIndoorDefault'] = $true }
    return $body
}

function Copy-RfProfileAcrossOrgs([object[]]$Orgs) {
    $srcHeaders = $script:Headers
    $kindLabel  = { param($l) "[$($l.Kind)] $($l.Name)" }

    # ---- Source ----
    $srcOrg = if ($Orgs.Count -eq 1) { $Orgs[0] } else {
        Select-FromMenu -Items $Orgs -Title 'SOURCE organization' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $srcOrg) { return }

    $srcLocs = Get-RfLocations $srcOrg.id $srcHeaders
    if (-not $srcLocs) { Write-Host 'No templates or wireless networks in this organization.' -ForegroundColor Yellow; return }
    $srcLoc = Select-FromMenu -Items $srcLocs -Title "SOURCE template/network in '$($srcOrg.name)'" -Label $kindLabel -AllowBack
    if (-not $srcLoc) { return }

    $profiles = @()
    try { $profiles = @(Invoke-Meraki -Path "/networks/$($srcLoc.Id)/wireless/rfProfiles" -Headers $srcHeaders) }
    catch { Write-Host "Could not read RF profiles: $_" -ForegroundColor Red; return }
    if (-not $profiles) { Write-Host "No custom RF profiles in '$($srcLoc.Name)'." -ForegroundColor Yellow; return }

    $rf = Select-FromMenu -Items $profiles -Title "RF profile to copy from '$($srcLoc.Name)'" -AllowBack `
        -Label { param($p) "$($p.name)  (band: $($p.bandSelectionType))" }
    if (-not $rf) { return }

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

    $dstLocs = @(Get-RfLocations $dstOrg.id $dstHeaders | Where-Object { $_.Id -ne $srcLoc.Id })
    if (-not $dstLocs) { Write-Host 'No templates or wireless networks in the target organization.' -ForegroundColor Yellow; return }
    $targets = Select-MultipleFromMenu -Items $dstLocs -Title "TARGET template(s)/network(s) in '$($dstOrg.name)'" -Label $kindLabel
    if (-not $targets) { return }

    $newName = Read-Host "Profile name in target (Enter = '$($rf.name)')"
    if ([string]::IsNullOrWhiteSpace($newName)) { $newName = $rf.name }
    $setDefault = Read-YesNo 'Set it as the indoor default in the target(s)?'

    $body = ConvertTo-RfProfileBody $rf $newName $setDefault

    # ---- Plan ----
    $plan = foreach ($t in $targets) {
        $existing = $null
        try {
            $existing = Invoke-Meraki -Path "/networks/$($t.Id)/wireless/rfProfiles" -Headers $dstHeaders |
                Where-Object { $_.name -eq $newName } | Select-Object -First 1
        } catch { Write-Warning "Could not read RF profiles of '$($t.Name)': $_" }
        [pscustomobject]@{
            Kind       = $t.Kind
            Target     = $t.Name
            TargetId   = $t.Id
            ExistingId = if ($existing) { $existing.id } else { $null }
            Action     = if ($existing) { 'Overwrite?' } else { 'Create' }
            Result     = ''
        }
    }

    $conflicts = @($plan | Where-Object { $_.ExistingId })
    if ($conflicts) {
        Write-Host "`n$($conflicts.Count) target(s) already have a profile named '$newName'." -ForegroundColor Yellow
        $overwrite = Read-YesNo 'Overwrite those with the copied settings?'
        foreach ($c in $conflicts) { $c.Action = if ($overwrite) { 'Overwrite' } else { 'Skip (exists)' } }
    }

    Write-Host "`nCopy '$($rf.name)' from [$($srcLoc.Kind)] $($srcLoc.Name) ($($srcOrg.name))" -ForegroundColor Cyan
    Write-Host "  -> as '$newName' in $($dstOrg.name)$(if ($setDefault) { ', set as indoor default' })" -ForegroundColor Cyan
    $plan | Format-Table Kind, Target, Action -AutoSize | Out-Host
    Write-Host 'Note: auto-channel lists are checked against the target country. Channels the target does not allow are removed automatically and reported in the result.' -ForegroundColor DarkGray

    $todo = @($plan | Where-Object { $_.Action -in 'Create', 'Overwrite' })
    if (-not $todo) { Write-Host 'Nothing to do.' -ForegroundColor Green; return }

    $answer = Read-Host "`nType YES to apply (anything else cancels)"
    if ($answer -cne 'YES') { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    # ---- Apply ----
    $bandKey = @{ '2.4' = 'twoFourGhzSettings'; '5' = 'fiveGhzSettings'; '6' = 'sixGhzSettings' }

    foreach ($item in $todo) {
        # Fresh deep copy per target, so channel adjustments don't leak to other targets
        $attemptBody = $body | ConvertTo-Json -Depth 10 | ConvertFrom-Json
        $notes = @()

        for ($try = 0; $try -lt 4; $try++) {
            try {
                if ($item.Action -eq 'Create') {
                    $new = Invoke-Meraki -Method POST -Path "/networks/$($item.TargetId)/wireless/rfProfiles" `
                        -Body $attemptBody -Headers $dstHeaders
                    $item.Result = "OK (id $($new.id))"
                } else {
                    Invoke-Meraki -Method PUT -Path "/networks/$($item.TargetId)/wireless/rfProfiles/$($item.ExistingId)" `
                        -Body $attemptBody -Headers $dstHeaders | Out-Null
                    $item.Result = 'OK (updated)'
                }
                if ($notes) { $item.Result += " - $($notes -join '; ')" }
                break
            } catch {
                $err = "$_"
                # Target country doesn't allow some auto channels: keep only the allowed ones and retry
                if ($err -match '(2\.4|5|6)\s?Ghz auto channels must be in \[([0-9,\s]+)\]') {
                    $band     = $Matches[1]
                    $allowed  = @($Matches[2] -split ',' | ForEach-Object { [int]$_.Trim() })
                    $settings = $attemptBody.($bandKey[$band])
                    if ($settings -and $settings.PSObject.Properties['validAutoChannels']) {
                        $orig    = @($settings.validAutoChannels | ForEach-Object { [int]$_ })
                        $keep    = @($orig | Where-Object { $allowed -contains $_ })
                        $removed = @($orig | Where-Object { $allowed -notcontains $_ })
                        if ($removed.Count -gt 0) {
                            if ($keep.Count -gt 0) {
                                $settings.validAutoChannels = $keep
                                $notes += "removed $band GHz ch $($removed -join ',')"
                            } else {
                                $settings.PSObject.Properties.Remove('validAutoChannels')
                                $notes += "no source $band GHz channels allowed, target default channel list used"
                            }
                            Write-Host "  $($item.Target): $band GHz channel(s) $($removed -join ', ') not allowed in target country - removed, retrying..." -ForegroundColor Yellow
                            continue
                        }
                    }
                }
                $item.Result = "FAILED: $err"
                Write-Warning "$($item.Target): $err"
                break
            }
        }
    }

    $plan | Format-Table Kind, Target, Action, Result -AutoSize -Wrap | Out-Host
    $failed = @($todo | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "Done. Succeeded: $($todo.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })

    $log = Join-Path (Get-Location) ("rf-copy-{0:yyyyMMdd-HHmmss}.csv" -f (Get-Date))
    $plan | Select-Object @{n = 'SourceOrg'; e = { $srcOrg.name } }, @{n = 'SourceLocation'; e = { $srcLoc.Name } },
        @{n = 'SourceProfile'; e = { $rf.name } }, @{n = 'TargetOrg'; e = { $dstOrg.name } },
        Kind, Target, @{n = 'TargetProfile'; e = { $newName } }, Action, Result |
        ConvertTo-SafeCsvRow | Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Log written to $log" -ForegroundColor Green
    Write-Host 'Tip: the copied profile is not yet assigned to any AP. Use option [2] (templates) to assign it.' -ForegroundColor DarkGray
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki RF Profile Tool'             -ForegroundColor Cyan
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
    Write-Host '  [1] View only   - show RF profile per AP'
    Write-Host '  [2] Change      - apply a template RF profile to all APs'
    Write-Host '  [3] Copy        - copy an RF profile to another organization / template / network'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-Report $org.id }
            '^2$'    { Invoke-Change $org.id }
            '^3$'    { Copy-RfProfileAcrossOrgs $orgs }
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
