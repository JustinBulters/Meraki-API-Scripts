# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki device naming and tagging tool (bulk rename / re-tag).

.DESCRIPTION
    Run the script and follow the menus. Works on wireless devices (default) or on all
    device types of the selected organization.

      [1] Export        - write name, tags, address and notes of devices to a CSV file
                          (read-only). The CSV is the edit template for option [2].
      [2] Import        - read a CSV with the columns serial,name,tags,address,notes and apply
                          the changes with PUT /devices/{serial}. An empty cell means "leave
                          unchanged". Tags are separated by spaces.
      [3] Pattern rename - rename the access points of selected networks with a pattern.
                          Tokens: {network} {model} {nr} - {nr:2} = zero-padded to 2 digits.
                          Example: "{network}-AP-{nr:2}"  ->  HQ-AP-01, HQ-AP-02, ...
      [4] Add/remove tag - add or remove one tag on selected devices.
      [Q] Quit

    Options [2] to [4] show a preview, ask for confirmation and write a change log CSV
    (Timestamp, Org, Network/Target, Item, OldValue, NewValue, Result).

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-ApNamingTool.ps1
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

function Get-SafeName([string]$Text) { ($Text -replace '[^A-Za-z0-9]+', '-').Trim('-') }

function Get-OrgNetworks([string]$OrgId) {
    @(Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages)
}

function Get-OrgDevices([string]$OrgId, [bool]$WirelessOnly) {
    # GET /organizations/{id}/devices returns name, tags, address, notes, model, productType, networkId
    $path = "/organizations/$OrgId/devices?perPage=1000"
    if ($WirelessOnly) { $path += '&productTypes[]=wireless' }
    @(Invoke-Meraki -Path $path -AllPages)
}

function Get-TagList([object]$Device) {
    if ($null -eq $Device.tags) { return @() }
    return @($Device.tags | Where-Object { $_ })
}

function Get-DisplayName([object]$Device) { if ($Device.name) { $Device.name } else { $Device.mac } }

function Select-Scope([object]$Org) {
    # Returns @{ Devices; NetById } for the chosen device type, or $null when cancelled.
    $wirelessOnly = Read-YesNo 'Wireless devices only? (No = all device types)' $true
    Write-Host 'Reading networks and devices...' -ForegroundColor DarkGray
    $nets = Get-OrgNetworks $Org.id
    $netById = @{}
    $nets | ForEach-Object { $netById[$_.id] = $_ }
    $devices = @(Get-OrgDevices $Org.id $wirelessOnly | Where-Object { $_.networkId })
    if (-not $devices) { Write-Host 'No devices found.' -ForegroundColor Yellow; return $null }
    return @{ Devices = $devices; NetById = $netById }
}

function Select-NetworksWithDevices([hashtable]$Scope, [string]$Title) {
    $ids = @($Scope.Devices | Select-Object -ExpandProperty networkId -Unique)
    $netItems = @($ids | ForEach-Object {
        $id = $_
        $n = $Scope.NetById[$id]
        [pscustomobject]@{
            Id = $id
            Name = if ($n) { $n.name } else { $id }
            Count = @($Scope.Devices | Where-Object { $_.networkId -eq $id }).Count
        }
    } | Sort-Object Name)
    $sel = Select-MultipleFromMenu -Items $netItems -Title $Title -Label { param($n) "$($n.Name)  ($($n.Count) device(s))" }
    return $sel
}

function Write-ChangeLog([object[]]$Rows, [string]$OrgName) {
    $log = Join-Path (Get-Location) ("DeviceChangeLog_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $OrgName), (Get-Date))
    $Rows | Select-Object Timestamp, Org, Target, Item, OldValue, NewValue, Result |
        Export-Csv -Path $log -NoTypeInformation -Encoding UTF8
    Write-Host "Change log written to $log" -ForegroundColor Green
}

function Invoke-DeviceUpdates([object[]]$Plan, [string]$OrgName) {
    # Plan items: Serial, Network, Body (hashtable for PUT), Changes (array of @{Item;Old;New}), Result
    $logRows = @()
    $i = 0
    foreach ($item in $Plan) {
        $i++
        Write-Progress -Activity 'Updating devices' -Status $item.Serial -PercentComplete (100 * $i / [math]::Max(1, $Plan.Count))
        try {
            Invoke-Meraki -Method PUT -Path "/devices/$($item.Serial)" -Body $item.Body | Out-Null
            $item.Result = 'OK'
        } catch {
            $item.Result = "FAILED: $_"
            Write-Warning "$($item.Serial): $_"
        }
        foreach ($c in $item.Changes) {
            $logRows += [pscustomobject]@{
                Timestamp = (Get-Date).ToString('s'); Org = $OrgName; Target = "$($item.Network) / $($item.Serial)"
                Item = $c.Item; OldValue = $c.Old; NewValue = $c.New; Result = $item.Result
            }
        }
    }
    Write-Progress -Activity 'Updating devices' -Completed
    $failed = @($Plan | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "`nDone. Succeeded: $($Plan.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    Write-ChangeLog $logRows $OrgName
}

#endregion

#region ================= [1] Export =================

function Export-DeviceTemplate([object]$Org) {
    $scope = Select-Scope $Org
    if (-not $scope) { return }
    $rows = $scope.Devices | Sort-Object @{ e = { $scope.NetById[$_.networkId].name } }, name, serial | ForEach-Object {
        $n = $scope.NetById[$_.networkId]
        [pscustomobject][ordered]@{
            serial  = $_.serial
            name    = $_.name
            tags    = (Get-TagList $_) -join ' '
            address = $_.address
            notes   = $_.notes
            network = if ($n) { $n.name } else { '' }
            model   = $_.model
            mac     = $_.mac
        }
    }
    $rows | Select-Object -First 20 | Format-Table serial, name, tags, network, model -AutoSize | Out-Host
    Write-Host "$(@($rows).Count) device(s). Columns network, model and mac are for reference only and are ignored by the import." -ForegroundColor Cyan

    $path = Join-Path (Get-Location) ("DeviceNames_{0}_{1:yyyyMMdd-HHmmss}.csv" -f (Get-SafeName $Org.name), (Get-Date))
    $rows | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    Write-Host "Saved to $path" -ForegroundColor Green
    Write-Host 'Edit name/tags/address/notes in this file and load it with option [2].' -ForegroundColor DarkGray
}

#endregion

#region ================= [2] Import =================

function Import-DeviceCsv([object]$Org) {
    $path = Read-Host 'Path of the CSV file (empty = cancel)'
    if ([string]::IsNullOrWhiteSpace($path)) { return }
    $path = $path.Trim('"').Trim()
    if (-not (Test-Path -LiteralPath $path)) { Write-Host "File not found: $path" -ForegroundColor Red; return }
    $csv = @(Import-Csv -LiteralPath $path)
    if (-not $csv) { Write-Host 'The CSV is empty.' -ForegroundColor Yellow; return }
    if (-not $csv[0].PSObject.Properties['serial']) {
        Write-Host "The CSV needs a 'serial' column (columns: serial,name,tags,address,notes)." -ForegroundColor Red; return
    }

    Write-Host 'Reading current devices...' -ForegroundColor DarkGray
    $nets = Get-OrgNetworks $Org.id
    $netById = @{}
    $nets | ForEach-Object { $netById[$_.id] = $_ }
    $current = @{}
    Get-OrgDevices $Org.id $false | ForEach-Object { $current[$_.serial] = $_ }

    $plan = @()
    $skipped = @()
    foreach ($row in $csv) {
        $serial = "$($row.serial)".Trim()
        if (-not $serial) { continue }
        if (-not $current.ContainsKey($serial)) { $skipped += $serial; continue }
        $dev = $current[$serial]
        $body = @{}
        $changes = @()

        $newName = if ($row.PSObject.Properties['name']) { "$($row.name)".Trim() } else { '' }
        if ($newName -and $newName -cne "$($dev.name)") {
            $body['name'] = $newName
            $changes += @{ Item = 'name'; Old = "$($dev.name)"; New = $newName }
        }
        if ($row.PSObject.Properties['tags'] -and -not [string]::IsNullOrWhiteSpace($row.tags)) {
            $newTags = @("$($row.tags)" -split '\s+' | Where-Object { $_ })
            $oldTags = Get-TagList $dev
            $same = (@($newTags | Sort-Object) -join ' ') -ceq (@($oldTags | Sort-Object) -join ' ')
            if (-not $same) {
                $body['tags'] = @($newTags)
                $changes += @{ Item = 'tags'; Old = ($oldTags -join ' '); New = ($newTags -join ' ') }
            }
        }
        foreach ($f in 'address', 'notes') {
            if ($row.PSObject.Properties[$f] -and -not [string]::IsNullOrWhiteSpace($row.$f)) {
                $val = "$($row.$f)".Trim()
                if ($val -cne "$($dev.$f)") {
                    $body[$f] = $val
                    $changes += @{ Item = $f; Old = "$($dev.$f)"; New = $val }
                }
            }
        }
        if ($changes.Count -eq 0) { continue }
        $n = $netById[$dev.networkId]
        $plan += [pscustomobject]@{
            Serial = $serial; Network = if ($n) { $n.name } else { '' }
            Fields = (($changes | ForEach-Object { $_.Item }) -join ',')
            Body = $body; Changes = $changes; Result = ''
        }
    }

    if ($skipped.Count -gt 0) {
        Write-Host "$($skipped.Count) serial(s) not found in this organization (skipped): $($skipped -join ', ')" -ForegroundColor Yellow
    }
    if (-not $plan) { Write-Host 'No differences found, nothing to change.' -ForegroundColor Green; return }

    # Preview: one line per changed field
    $preview = foreach ($p in $plan) {
        foreach ($c in $p.Changes) {
            [pscustomobject]@{ Network = $p.Network; Serial = $p.Serial; Field = $c.Item; Old = $c.Old; New = $c.New }
        }
    }
    $preview | Format-Table -AutoSize -Wrap | Out-Host
    Write-Host "$($plan.Count) device(s) will be updated." -ForegroundColor Cyan

    if (-not (Read-YesNo 'Apply these changes?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }
    Invoke-DeviceUpdates $plan $Org.name
}

#endregion

#region ================= [3] Pattern rename =================

function Expand-NamePattern([string]$Pattern, [string]$Network, [string]$Model, [int]$Nr) {
    $name = $Pattern.Replace('{network}', $Network).Replace('{model}', $Model)
    while ($true) {
        $m = [regex]::Match($name, '\{nr(?::(\d+))?\}')
        if (-not $m.Success) { break }
        $width = 2
        if ($m.Groups[1].Success) { $width = [int]$m.Groups[1].Value }
        $num = $Nr.ToString(('0' * $width))
        $name = $name.Substring(0, $m.Index) + $num + $name.Substring($m.Index + $m.Length)
    }
    return $name
}

function Invoke-PatternRename([object]$Org) {
    $scope = Select-Scope $Org
    if (-not $scope) { return }
    $nets = Select-NetworksWithDevices $scope 'Networks whose devices should be renamed'
    if (-not $nets) { return }

    Write-Host "`nTokens: {network} {model} {nr}  ({nr:2} = zero-padded to 2 digits, default width 2)" -ForegroundColor DarkGray
    $pattern = Read-Host 'Name pattern, e.g. {network}-AP-{nr:2} (empty = cancel)'
    if ([string]::IsNullOrWhiteSpace($pattern)) { return }
    if ($pattern -notmatch '\{nr(:\d+)?\}') {
        Write-Host 'The pattern needs a {nr} token, otherwise all devices get the same name.' -ForegroundColor Yellow; return
    }
    $order = Select-FromMenu -Items @('Current name', 'Serial') -Title 'Number devices ordered by' -Label { param($o) $o } -AllowBack
    if (-not $order) { return }
    $startText = Read-Host 'First number (Enter = 1)'
    $start = 1
    if (-not [string]::IsNullOrWhiteSpace($startText)) {
        $n = 0
        if (-not ([int]::TryParse($startText, [ref]$n) -and $n -ge 0)) { Write-Host 'Invalid number.' -ForegroundColor Yellow; return }
        $start = $n
    }

    $plan = @()
    foreach ($net in $nets) {
        $devs = @($scope.Devices | Where-Object { $_.networkId -eq $net.Id })
        $devs = if ($order -eq 'Serial') { @($devs | Sort-Object serial) }
                else { @($devs | Sort-Object @{ e = { if ($_.name) { $_.name } else { $_.serial } } }) }
        $nr = $start
        foreach ($d in $devs) {
            $new = Expand-NamePattern $pattern $net.Name "$($d.model)" $nr
            $nr++
            if ($new -ceq "$($d.name)") { continue }
            $plan += [pscustomobject]@{
                Serial = $d.serial; Network = $net.Name; Model = $d.model
                OldName = "$($d.name)"; NewName = $new
                Body = @{ name = $new }
                Changes = @(@{ Item = 'name'; Old = "$($d.name)"; New = $new })
                Result = ''
            }
        }
    }
    if (-not $plan) { Write-Host 'All devices already have the target names, nothing to change.' -ForegroundColor Green; return }

    $dupes = @($plan | Group-Object Network, NewName | Where-Object Count -gt 1)
    if ($dupes) { Write-Host 'WARNING: some new names occur more than once in the same network.' -ForegroundColor Yellow }
    $plan | Sort-Object Network, NewName | Format-Table Network, Serial, Model, OldName, NewName -AutoSize | Out-Host
    Write-Host "$($plan.Count) device(s) will be renamed." -ForegroundColor Cyan

    if (-not (Read-YesNo 'Apply these names?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }
    Invoke-DeviceUpdates $plan $Org.name
}

#endregion

#region ================= [4] Add / remove tag =================

function Invoke-TagChange([object]$Org) {
    $scope = Select-Scope $Org
    if (-not $scope) { return }
    $nets = Select-NetworksWithDevices $scope 'Networks to select devices from'
    if (-not $nets) { return }
    $netIds = @($nets | ForEach-Object { $_.Id })
    $devs = @($scope.Devices | Where-Object { $netIds -contains $_.networkId })

    $modelPat = Read-Host 'Only models matching (wildcards, e.g. MR4*; Enter = all)'
    if ($modelPat) { $devs = @($devs | Where-Object { $_.model -like $modelPat }) }
    $namePat = Read-Host 'Only names/serials containing text (Enter = all)'
    if ($namePat) { $devs = @($devs | Where-Object { "$($_.name)" -like "*$namePat*" -or "$($_.serial)" -like "*$namePat*" }) }
    if (-not $devs) { Write-Host 'No devices match.' -ForegroundColor Yellow; return }

    if (Read-YesNo "$($devs.Count) device(s) match. Pick individual devices?") {
        $devs = Select-MultipleFromMenu -Items $devs -Title 'Devices' -Label {
            param($d) "$(Get-DisplayName $d)  ($($d.serial), $($d.model), tags: $((Get-TagList $d) -join ' '))"
        }
        if (-not $devs) { return }
    }

    $mode = Select-FromMenu -Items @('Add', 'Remove') -Title 'Action' -Label { param($m) "$m a tag" } -AllowBack
    if (-not $mode) { return }
    $tag = (Read-Host 'Tag (no spaces; empty = cancel)').Trim()
    if (-not $tag) { return }
    if ($tag -match '\s') { Write-Host 'A tag cannot contain spaces.' -ForegroundColor Yellow; return }

    $plan = @()
    foreach ($d in $devs) {
        $old = Get-TagList $d
        $has = $old -contains $tag
        if ($mode -eq 'Add' -and $has) { continue }
        if ($mode -eq 'Remove' -and -not $has) { continue }
        $new = if ($mode -eq 'Add') { @($old + $tag) } else { @($old | Where-Object { $_ -ne $tag }) }
        $n = $scope.NetById[$d.networkId]
        $plan += [pscustomobject]@{
            Serial = $d.serial; Network = if ($n) { $n.name } else { '' }; Name = "$($d.name)"
            OldTags = ($old -join ' '); NewTags = ($new -join ' ')
            Body = @{ tags = @($new) }
            Changes = @(@{ Item = 'tags'; Old = ($old -join ' '); New = ($new -join ' ') })
            Result = ''
        }
    }
    if (-not $plan) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }

    $plan | Sort-Object Network, Name | Format-Table Network, Name, Serial, OldTags, NewTags -AutoSize | Out-Host
    Write-Host "$mode tag '$tag': $($plan.Count) device(s) will be updated." -ForegroundColor Cyan
    if (-not (Read-YesNo 'Apply these changes?')) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }
    Invoke-DeviceUpdates $plan $Org.name
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki AP Naming Tool'              -ForegroundColor Cyan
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
    Write-Host '  [1] Export (read-only)  - names/tags/address/notes to CSV (edit template)'
    Write-Host '  [2] Import              - apply a CSV (serial,name,tags,address,notes)'
    Write-Host '  [3] Pattern rename      - rename APs per network with a pattern'
    Write-Host '  [4] Add/remove tag      - add or remove a tag on selected devices'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Export-DeviceTemplate $org }
            '^2$'    { Import-DeviceCsv $org }
            '^3$'    { Invoke-PatternRename $org }
            '^4$'    { Invoke-TagChange $org }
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
