# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki switch port tool: report, bulk edit, and bulk edit from CSV.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Report         - all switch ports of the organization with configuration and live status
                           (read-only, GET requests only). Exports a CSV that can be edited and
                           re-imported with option [3].
      [2] Bulk edit      - pick a network, one or more switches, select ports (range such as
                           "1-24,48", by port tag, by current VLAN, or all) and choose what to change:
                           access VLAN, voice VLAN, trunk native VLAN, trunk allowed VLANs, PoE on/off,
                           enabled on/off, port name, add tags. Shows a preview of old -> new per port,
                           asks for confirmation, applies and writes a change log CSV.
      [3] Edit from CSV  - edit the CSV exported by [1] (Name, Enabled, Type, Vlan, VoiceVlan,
                           AllowedVlans, PoeEnabled, Tags) and import it again. Only fields that differ
                           from the current configuration are sent. Preview + confirmation + change log.
      [Q] Quit

    API endpoints used:
      GET /organizations                                          (list organizations)
      GET /organizations/{id}/switch/ports/bySwitch               (port configuration, paged)
      GET /organizations/{id}/switch/ports/statuses/bySwitch      (live status/speed/duplex, paged)
      GET /devices/{serial}/switch/ports/statuses                 (only for CDP/LLDP neighbors, or as a
                                                                   fallback when the org-wide status call fails)
      PUT /devices/{serial}/switch/ports/{portId}                 (options [2] and [3] only)

    Notes:
      - The org-wide status endpoint does not return CDP/LLDP neighbors. The report asks whether to
        fetch them (one extra request per switch).
      - Status/speed/duplex/neighbor are only shown in the report; they are ignored on CSV import.
      - In a CSV import a blank Vlan/VoiceVlan/AllowedVlans/Enabled/PoeEnabled/Type cell means "no
        change"; a blank Name/Tags cell means "clear". Type the word null in VoiceVlan to clear it.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-SwitchPortTool.ps1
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
    # Paged endpoints return either a bare array or {items, meta} per page: flatten both.
    $out = @()
    foreach ($r in @($Raw)) {
        if ($null -eq $r) { continue }
        if ($r.PSObject.Properties['items']) { $out += @($r.items) } else { $out += $r }
    }
    return $out
}

function Format-Val([object]$Value) {
    if ($null -eq $Value) { return '' }
    if ($Value -is [System.Array]) { return (@($Value) -join ';') }
    return "$Value"
}

function Get-OrgSwitches([string]$OrgId) {
    # One entry per switch: name, serial, mac, network {name,id}, model, ports[]
    $raw = Invoke-Meraki -Path "/organizations/$OrgId/switch/ports/bySwitch?perPage=50" -AllPages
    return @(Expand-Items $raw)
}

function Get-OrgPortStatusMap([string]$OrgId) {
    # Key "serial|portId" -> status object. Returns $null when the org-wide call fails.
    $map = @{}
    try {
        $raw = Invoke-Meraki -Path "/organizations/$OrgId/switch/ports/statuses/bySwitch?perPage=20" -AllPages
        foreach ($sw in (Expand-Items $raw)) {
            foreach ($p in @($sw.ports)) { $map["$($sw.serial)|$($p.portId)"] = $p }
        }
        return $map
    } catch {
        Write-Warning "Org-wide port status not available, falling back to per-switch status: $_"
        return $null
    }
}

function Get-DeviceStatusMap([string]$Serial, [hashtable]$Map) {
    # Fills $Map with "serial|portId" -> status (includes cdp/lldp neighbors).
    try {
        foreach ($p in @(Invoke-Meraki -Path "/devices/$Serial/switch/ports/statuses")) {
            $Map["$Serial|$($p.portId)"] = $p
        }
    } catch { Write-Warning "Port status for ${Serial}: $_" }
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

#region ================= [1] Report =================

function Get-PortReportRows([object]$Org, [bool]$WithNeighbors) {
    $switches = Get-OrgSwitches $Org.id
    if (-not $switches) { Write-Host "No switches with ports in '$($Org.name)'." -ForegroundColor Yellow; return @() }

    $statusMap = $null
    if (-not $WithNeighbors) { $statusMap = Get-OrgPortStatusMap $Org.id }
    if ($null -eq $statusMap) {
        # Per-switch statuses (gives neighbors too)
        $statusMap = @{}
        $i = 0
        foreach ($sw in $switches) {
            $i++
            Write-Progress -Activity 'Reading port status' -Status $sw.serial -PercentComplete (100 * $i / [math]::Max(1, $switches.Count))
            Get-DeviceStatusMap $sw.serial $statusMap
        }
        Write-Progress -Activity 'Reading port status' -Completed
    }

    $rows = @()
    foreach ($sw in $switches) {
        foreach ($p in @($sw.ports)) {
            $st = $statusMap["$($sw.serial)|$($p.portId)"]
            $rows += [pscustomobject]@{
                Org              = $Org.name
                Network          = $sw.network.name
                Switch           = $sw.name
                Serial           = $sw.serial
                Model            = $sw.model
                PortId           = $p.portId
                Name             = $p.name
                Enabled          = $p.enabled
                Type             = $p.type
                Vlan             = $p.vlan
                VoiceVlan        = $p.voiceVlan
                AllowedVlans     = $p.allowedVlans
                PoeEnabled       = $p.poeEnabled
                Tags             = (Format-Val $p.tags)
                AccessPolicyType = $p.accessPolicyType
                Status           = if ($st) { $st.status } else { '' }
                Speed            = if ($st) { $st.speed } else { '' }
                Duplex           = if ($st) { $st.duplex } else { '' }
                Neighbor         = (Get-NeighborText $st)
            }
        }
    }
    return $rows
}

function Show-PortReport([object[]]$Orgs, [object]$CurrentOrg) {
    $targetOrgs = @($CurrentOrg)
    if ($Orgs.Count -gt 1 -and (Read-YesNo 'Report on ALL organizations of this key?')) { $targetOrgs = $Orgs }

    $withNeighbors = Read-YesNo 'Include CDP/LLDP neighbors? (one extra request per switch, slower)'

    $report = @()
    foreach ($o in $targetOrgs) {
        Write-Host "Reading switch ports of '$($o.name)'..." -ForegroundColor DarkGray
        try { $report += @(Get-PortReportRows $o $withNeighbors) }
        catch { Write-Host "Error in '$($o.name)': $_" -ForegroundColor Red }
    }
    if (-not $report) { return }

    $report | Format-Table Network, Switch, PortId, Name, Enabled, Type, Vlan, VoiceVlan, PoeEnabled, Status, Speed, Neighbor -AutoSize | Out-Host

    Write-Host 'Summary per switch' -ForegroundColor Cyan
    $report | Group-Object Serial | ForEach-Object {
        $g = @($_.Group)
        [pscustomobject]@{
            Switch    = $g[0].Switch
            Model     = $g[0].Model
            Ports     = $g.Count
            Connected = @($g | Where-Object Status -eq 'Connected').Count
            Disabled  = @($g | Where-Object { $_.Enabled -eq $false }).Count
            Trunks    = @($g | Where-Object Type -eq 'trunk').Count
        }
    } | Sort-Object Switch | Format-Table -AutoSize | Out-Host

    if (Read-YesNo 'Export this report to CSV?' $true) {
        $orgPart = if ($targetOrgs.Count -gt 1) { 'AllOrgs' } else { Get-SafeName $targetOrgs[0].name }
        $path = Join-Path (Get-Location) ("SwitchPorts_{0}_{1:yyyyMMdd-HHmmss}.csv" -f $orgPart, (Get-Date))
        $report | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
        Write-Host 'Tip: edit Name/Enabled/Type/Vlan/VoiceVlan/AllowedVlans/PoeEnabled/Tags and re-import with option [3].' -ForegroundColor DarkGray
    }
}

#endregion

#region ================= Shared: plan + apply =================

function Test-PortInSpec([string]$PortId, [string]$Spec) {
    # Spec like "1-24,48". Numeric ranges match numeric port ids; other tokens must match exactly.
    foreach ($part in ($Spec -split ',')) {
        $part = $part.Trim()
        if (-not $part) { continue }
        if ($part -match '^(\d+)\s*-\s*(\d+)$') {
            $lo = [int]$Matches[1]; $hi = [int]$Matches[2]
            $n = 0
            if ([int]::TryParse($PortId, [ref]$n) -and $n -ge $lo -and $n -le $hi) { return $true }
        } elseif ($part -eq $PortId) { return $true }
    }
    return $false
}

function Invoke-PortPlan([object]$Org, [object[]]$Plan, [string]$LogTopic) {
    # $Plan rows: Network, Switch, Serial, PortId, Field, Old, New, Value, Result
    $Plan | Sort-Object Switch, @{ Expression = { $n = 0; if ([int]::TryParse($_.PortId, [ref]$n)) { $n } else { 9999 } } }, Field |
        Format-Table Switch, PortId, Field, @{n = 'Old'; e = { $_.Old } }, @{n = 'New'; e = { $_.New } } -AutoSize | Out-Host

    $groups = @($Plan | Group-Object { "$($_.Serial)|$($_.PortId)" })
    Write-Host ("{0} field change(s) on {1} port(s) on {2} switch(es)." -f $Plan.Count, $groups.Count,
        @($Plan | Select-Object -ExpandProperty Serial -Unique).Count) -ForegroundColor Cyan

    if (-not (Read-YesNo 'Apply these changes?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    $i = 0
    foreach ($g in $groups) {
        $i++
        $first = $g.Group[0]
        Write-Progress -Activity 'Updating switch ports' -Status "$($first.Switch) port $($first.PortId)" -PercentComplete (100 * $i / $groups.Count)
        $body = @{}
        foreach ($row in $g.Group) { $body[$row.Field] = $row.Value }
        $result = 'OK'
        try {
            Invoke-Meraki -Method PUT -Path "/devices/$($first.Serial)/switch/ports/$($first.PortId)" -Body $body | Out-Null
        } catch {
            $result = "FAILED: $_"
            Write-Warning "$($first.Switch) port $($first.PortId): $_"
        }
        foreach ($row in $g.Group) { $row.Result = $result }
    }
    Write-Progress -Activity 'Updating switch ports' -Completed

    $stamp  = Get-Date
    $okPorts   = @($groups | Where-Object { $_.Group[0].Result -eq 'OK' }).Count
    $failPorts = $groups.Count - $okPorts
    Write-Host "`nDone. Ports changed: $okPorts   Failed: $failPorts" -ForegroundColor $(if ($failPorts) { 'Yellow' } else { 'Green' })

    $log = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $LogTopic, (Get-SafeName $Org.name), $stamp)
    $Plan | Select-Object @{n = 'Timestamp'; e = { $stamp.ToString('s') } },
        @{n = 'Org'; e = { $Org.name } },
        @{n = 'Target'; e = { "$($_.Network) / $($_.Switch) ($($_.Serial))" } },
        @{n = 'Item'; e = { "port $($_.PortId) $($_.Field)" } },
        @{n = 'OldValue'; e = { $_.Old } }, @{n = 'NewValue'; e = { $_.New } }, Result |
        Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Change log written to $log" -ForegroundColor Green
}

#endregion

#region ================= [2] Bulk edit =================

function Read-Vlan([string]$Prompt, [bool]$AllowNone) {
    while ($true) {
        $v = (Read-Host $Prompt).Trim()
        if ($AllowNone -and $v -match '^(none|null|-)$') { return [pscustomobject]@{ Value = $null } }
        $n = 0
        if ([int]::TryParse($v, [ref]$n) -and $n -ge 1 -and $n -le 4094) { return [pscustomobject]@{ Value = $n } }
        Write-Host 'Enter a VLAN id 1-4094.' -ForegroundColor Yellow
    }
}

function Invoke-BulkEdit([object]$Org) {
    Write-Host 'Reading switch ports...' -ForegroundColor DarkGray
    $switches = Get-OrgSwitches $Org.id
    if (-not $switches) { Write-Host 'No switches found.' -ForegroundColor Yellow; return }

    # ---- Network -> switches ----
    $nets = @($switches | ForEach-Object { $_.network } | Sort-Object id -Unique | Sort-Object name)
    $net = Select-FromMenu -Items $nets -Title 'Select network' -Label { param($n) $n.name } -AllowBack
    if (-not $net) { return }
    $netSwitches = @($switches | Where-Object { $_.network.id -eq $net.id } | Sort-Object name)
    $selected = Select-MultipleFromMenu -Items $netSwitches -Title "Switches in '$($net.name)'" `
        -Label { param($s) "$($s.name)  [$($s.model), $(@($s.ports).Count) ports, $($s.serial)]" }
    if (-not $selected) { return }

    # ---- Port selection ----
    $modes = @(
        [pscustomobject]@{ Id = 'range'; Name = 'Port range (e.g. 1-24,48)' }
        [pscustomobject]@{ Id = 'tag';   Name = 'Ports with a given tag' }
        [pscustomobject]@{ Id = 'vlan';  Name = 'Ports with a given current VLAN (access VLAN or trunk native VLAN)' }
        [pscustomobject]@{ Id = 'all';   Name = 'All ports' }
    )
    $mode = Select-FromMenu -Items $modes -Title 'How to select ports' -Label { param($m) $m.Name } -AllowBack
    if (-not $mode) { return }
    $spec = $null
    switch ($mode.Id) {
        'range' { $spec = Read-Host 'Port range, e.g. 1-24,48'; if ([string]::IsNullOrWhiteSpace($spec)) { return } }
        'tag'   { $spec = (Read-Host 'Port tag').Trim(); if (-not $spec) { return } }
        'vlan'  { $spec = (Read-Vlan 'Current VLAN id' $false).Value }
    }

    # ---- What to change ----
    $options = @(
        [pscustomobject]@{ Id = 'accessVlan';   Field = 'vlan';         Label = 'Access VLAN (access ports only)';              Types = @('access') }
        [pscustomobject]@{ Id = 'voiceVlan';    Field = 'voiceVlan';    Label = 'Voice VLAN (access ports only)';               Types = @('access') }
        [pscustomobject]@{ Id = 'trunkNative';  Field = 'vlan';         Label = 'Trunk native VLAN (trunk ports only)';         Types = @('trunk') }
        [pscustomobject]@{ Id = 'trunkAllowed'; Field = 'allowedVlans'; Label = 'Trunk allowed VLANs (trunk ports only)';       Types = @('trunk') }
        [pscustomobject]@{ Id = 'poe';          Field = 'poeEnabled';   Label = 'PoE on/off';                                   Types = $null }
        [pscustomobject]@{ Id = 'enabled';      Field = 'enabled';      Label = 'Port enabled on/off';                          Types = $null }
        [pscustomobject]@{ Id = 'name';         Field = 'name';         Label = 'Port name (use {port} for the port number)';   Types = $null }
        [pscustomobject]@{ Id = 'tagsAdd';      Field = 'tags';         Label = 'Add tag(s) (existing tags are kept)';          Types = $null }
    )
    $chosen = Select-MultipleFromMenu -Items $options -Title 'What do you want to change?' -Label { param($o) $o.Label }
    if (-not $chosen) { return }

    $values = @{}
    foreach ($o in $chosen) {
        switch ($o.Id) {
            'accessVlan'   { $values[$o.Id] = (Read-Vlan 'New access VLAN' $false).Value }
            'voiceVlan'    { $values[$o.Id] = (Read-Vlan 'New voice VLAN (or "none" to clear)' $true).Value }
            'trunkNative'  { $values[$o.Id] = (Read-Vlan 'New trunk native VLAN' $false).Value }
            'trunkAllowed' {
                while ($true) {
                    $v = (Read-Host 'New trunk allowed VLANs ("all" or e.g. 1,10-20,100)').Trim()
                    if ($v -match '^(all|[0-9][0-9,\-]*)$') { $values[$o.Id] = $v; break }
                    Write-Host 'Use "all" or a list like 1,10-20,100.' -ForegroundColor Yellow
                }
            }
            'poe'     { $values[$o.Id] = Read-YesNo 'Enable PoE?' $true }
            'enabled' { $values[$o.Id] = Read-YesNo 'Enable the port?' $true }
            'name'    { $values[$o.Id] = (Read-Host 'New port name').Trim() }
            'tagsAdd' {
                $t = @((Read-Host 'Tag(s) to add, comma or space separated') -split '[,\s]+' | Where-Object { $_ })
                if (-not $t) { return }
                $values[$o.Id] = $t
            }
        }
    }

    # ---- Build plan ----
    $plan = @()
    $skippedType = 0
    $matchedPorts = 0
    foreach ($sw in $selected) {
        foreach ($p in @($sw.ports)) {
            $hit = $false
            switch ($mode.Id) {
                'range' { $hit = Test-PortInSpec "$($p.portId)" $spec }
                'tag'   { $hit = (@($p.tags) -contains $spec) }
                'vlan'  { $hit = ($null -ne $p.vlan -and "$($p.vlan)" -eq "$spec") }
                'all'   { $hit = $true }
            }
            if (-not $hit) { continue }
            $matchedPorts++

            foreach ($o in $chosen) {
                if ($o.Types -and ($o.Types -notcontains $p.type)) { $skippedType++; continue }
                $old = $p.($o.Field)
                $new = $values[$o.Id]
                if ($o.Id -eq 'name') { $new = ($new -replace '\{port\}', "$($p.portId)") }
                if ($o.Id -eq 'tagsAdd') {
                    $cur = @($p.tags | Where-Object { $_ })
                    $missing = @($new | Where-Object { $cur -notcontains $_ })
                    if (-not $missing) { continue }
                    $new = [string[]]@($cur + $missing)
                }
                if ((Format-Val $old) -ceq (Format-Val $new)) { continue }
                $plan += [pscustomobject]@{
                    Network = $sw.network.name; Switch = $sw.name; Serial = $sw.serial; PortId = "$($p.portId)"
                    Field = $o.Field; Old = (Format-Val $old); New = (Format-Val $new); Value = $new; Result = ''
                }
            }
        }
    }

    Write-Host "`nMatched ports: $matchedPorts   Changes: $($plan.Count)   Skipped (wrong port type for that setting): $skippedType" -ForegroundColor Cyan
    if (-not $plan) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    Invoke-PortPlan $Org $plan 'SwitchPortChange'
}

#endregion

#region ================= [3] Bulk edit from CSV =================

function Convert-CsvBool([string]$Text) {
    # Returns @{ Ok; Value }
    switch -Regex ($Text.Trim()) {
        '^(true|yes|y|1)$'  { return [pscustomobject]@{ Ok = $true; Value = $true } }
        '^(false|no|n|0)$'  { return [pscustomobject]@{ Ok = $true; Value = $false } }
    }
    return [pscustomobject]@{ Ok = $false; Value = $null }
}

function Invoke-CsvEdit([object]$Org) {
    $path = (Read-Host 'Path of the CSV (exported with option [1]), Enter to cancel').Trim().Trim('"')
    if (-not $path) { return }
    if (-not (Test-Path -LiteralPath $path)) { Write-Host 'File not found.' -ForegroundColor Red; return }

    $firstLine = Get-Content -LiteralPath $path -TotalCount 1
    $delim = ','
    if ($firstLine -match ';' -and $firstLine -notmatch ',') { $delim = ';' }
    $csv = @(Import-Csv -LiteralPath $path -Delimiter $delim)
    if (-not $csv) { Write-Host 'CSV is empty.' -ForegroundColor Yellow; return }

    $headers = @{}
    foreach ($h in $csv[0].PSObject.Properties.Name) { $headers[$h.ToLower()] = $h }
    if (-not $headers.ContainsKey('serial') -or -not $headers.ContainsKey('portid')) {
        Write-Host 'The CSV needs Serial and PortId columns.' -ForegroundColor Red; return
    }
    $editable = [ordered]@{
        name = 'name'; enabled = 'enabled'; type = 'type'; vlan = 'vlan'; voicevlan = 'voiceVlan'
        allowedvlans = 'allowedVlans'; poeenabled = 'poeEnabled'; tags = 'tags'
    }
    $cols = @($editable.Keys | Where-Object { $headers.ContainsKey($_) })
    if (-not $cols) { Write-Host 'No editable columns found in the CSV.' -ForegroundColor Red; return }
    Write-Host "Editable columns found: $(($cols | ForEach-Object { $editable[$_] }) -join ', ')" -ForegroundColor DarkGray

    Write-Host 'Reading current configuration...' -ForegroundColor DarkGray
    $switches = Get-OrgSwitches $Org.id
    $current = @{}
    $swBySerial = @{}
    foreach ($sw in $switches) {
        $swBySerial[$sw.serial] = $sw
        foreach ($p in @($sw.ports)) { $current["$($sw.serial)|$($p.portId)"] = $p }
    }

    $plan = @()
    $notFound = 0
    $warnings = 0
    $validTypes = @('access', 'trunk', 'dad', 'routed', 'stack', 'svl')
    foreach ($row in $csv) {
        $serial = "$($row.($headers['serial']))".Trim()
        $portId = "$($row.($headers['portid']))".Trim()
        $p = $current["$serial|$portId"]
        if (-not $p) { $notFound++; Write-Warning "Serial $serial port $portId not found in this organization - skipped."; continue }
        $sw = $swBySerial[$serial]

        # Decide new values per column
        $new = @{}
        foreach ($c in $cols) {
            $field = $editable[$c]
            $text = "$($row.($headers[$c]))"
            switch ($field) {
                'name' { $new[$field] = $text.Trim() }
                'tags' { $new[$field] = [string[]]@($text -split '[;,]' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
                { $_ -in 'enabled', 'poeEnabled' } {
                    if ($text.Trim()) {
                        $b = Convert-CsvBool $text
                        if ($b.Ok) { $new[$field] = $b.Value } else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid $field '$text' - ignored." }
                    }
                }
                'type' {
                    if ($text.Trim()) {
                        if ($validTypes -contains $text.Trim().ToLower()) { $new[$field] = $text.Trim().ToLower() }
                        else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid type '$text' - ignored." }
                    }
                }
                { $_ -in 'vlan', 'voiceVlan' } {
                    $t = $text.Trim()
                    $n = 0
                    if ($t -eq '') { }
                    elseif ($field -eq 'voiceVlan' -and $t -match '^(null|none)$') { $new[$field] = $null }
                    elseif ([int]::TryParse($t, [ref]$n) -and $n -ge 1 -and $n -le 4094) { $new[$field] = $n }
                    else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid $field '$text' - ignored." }
                }
                'allowedVlans' {
                    $t = $text.Trim()
                    if ($t -ne '') {
                        if ($t -match '^(all|[0-9][0-9,\-]*)$') { $new[$field] = $t }
                        else { $warnings++; Write-Warning "$($sw.name) port ${portId}: invalid allowedVlans '$text' - ignored." }
                    }
                }
            }
        }

        $effType = if ($new.ContainsKey('type')) { $new['type'] } else { $p.type }
        foreach ($field in @($new.Keys)) {
            if ($field -eq 'allowedVlans' -and $effType -ne 'trunk') { continue }
            if ($field -eq 'voiceVlan' -and $effType -ne 'access') { continue }
            $old = $p.$field
            $newVal = $new[$field]
            if ($field -eq 'tags') {
                $oldS = ((@($old | Where-Object { $_ }) | Sort-Object) -join ';')
                $newS = ((@($newVal) | Sort-Object) -join ';')
            } else {
                $oldS = Format-Val $old
                $newS = Format-Val $newVal
            }
            if ($oldS -ceq $newS) { continue }
            $plan += [pscustomobject]@{
                Network = $sw.network.name; Switch = $sw.name; Serial = $serial; PortId = $portId
                Field = $field; Old = $oldS; New = $newS; Value = $newVal; Result = ''
            }
        }
    }

    Write-Host "`nCSV rows: $($csv.Count)   Changes: $($plan.Count)   Rows not found: $notFound   Ignored values: $warnings" -ForegroundColor Cyan
    if (-not $plan) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    Invoke-PortPlan $Org $plan 'SwitchPortCsvChange'
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Switch Port Tool'            -ForegroundColor Cyan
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
    Write-Host '  [1] Report        - all switch ports + status, CSV export (read-only)'
    Write-Host '  [2] Bulk edit     - change VLAN / PoE / enabled / name / tags on selected ports'
    Write-Host '  [3] Edit from CSV - re-import the edited report CSV (only changed fields are sent)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-PortReport $orgs $org }
            '^2$'    { Invoke-BulkEdit $org }
            '^3$'    { Invoke-CsvEdit $org }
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
