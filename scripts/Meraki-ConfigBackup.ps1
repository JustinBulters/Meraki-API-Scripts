# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki configuration backup and compare tool (read-only).

.DESCRIPTION
    Run the script and follow the menus. Every option only uses GET requests:

      [1] Backup (read-only)           - pick one, many or all networks and configuration templates
                                         of an organization. For each one, the areas that apply to its
                                         product types are saved as JSON into
                                           MerakiBackup_<org>_<yyyyMMdd-HHmmss>\<network-name>\<area>.json
                                         Areas: network info, wireless ssids / rfProfiles / settings,
                                         switch settings / accessPolicies / port configs (one file per
                                         switch), appliance vlans / l3 + l7 firewall rules / site-to-site
                                         VPN, alerts settings, syslog servers, SNMP, group policies and
                                         devices (name, tags, address). Organization-level items
                                         (admins, policy objects, configuration templates) are saved in
                                         the _organization folder. Areas that return an error (for
                                         example because the feature is not enabled) are skipped and
                                         noted in backup_log.csv. A manifest.json describes the backup.
      [2] Compare two backups          - pick two MerakiBackup_* folders from the current folder and list
          (read-only)                    identical / changed / added / removed files, with a simple line
                                         diff for changed files. Exports a diff CSV.
      [3] Compare two live networks    - read the same areas live from two networks/templates (same or
          (read-only)                    another organization with a second API key) and report the
                                         differences. Exports a diff CSV.
      [Q] Quit

    Restore is planned for a later version and is NOT part of this script.

    Notes
      - The backup contains configuration data (admins, firewall rules, ...). Keep it private.
        It never contains the API key.
      - In the live compare, identifiers that always differ between networks (network id, organization
        id, name, URL) are left out of the network info area.
      - The API key is asked interactively every time it runs and is never stored on disk,
        so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-ConfigBackup.ps1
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

function Get-SafeName([string]$Name) {
    $s = ($Name -replace '[^A-Za-z0-9._-]+', '_').Trim('_')
    if (-not $s) { $s = 'unnamed' }
    return $s
}

function Get-MerakiList([string]$Path, [hashtable]$Headers, [switch]$AllPages) {
    # Always returns an array (also for 0 or 1 items), so single-item lists stay lists in the JSON.
    if ($AllPages) { $r = Invoke-Meraki -Path $Path -AllPages -Headers $Headers }
    else           { $r = Invoke-Meraki -Path $Path -Headers $Headers }
    return , @($r | Where-Object { $null -ne $_ })
}

function Get-BackupTargets([string]$OrgId, [hashtable]$Headers) {
    # Networks and configuration templates of an organization.
    $items = @()
    try {
        $items += Invoke-Meraki -Path "/organizations/$OrgId/configTemplates" -Headers $Headers |
            ForEach-Object { [pscustomobject]@{ Kind = 'Template'; Name = $_.name; Id = $_.id; ProductTypes = @($_.productTypes); Bound = $false } }
    } catch { Write-Warning "Could not read templates: $_" }
    $items += Invoke-Meraki -Path "/organizations/$OrgId/networks?perPage=1000" -AllPages -Headers $Headers |
        ForEach-Object { [pscustomobject]@{ Kind = 'Network'; Name = $_.name; Id = $_.id; ProductTypes = @($_.productTypes); Bound = [bool]$_.isBoundToConfigTemplate } }
    return @($items | Sort-Object Kind, Name)
}

function Get-TargetLabel([object]$t) {
    $bound = if ($t.Bound) { ', bound to template' } else { '' }
    return "[$($t.Kind)] $($t.Name)  ($(@($t.ProductTypes) -join ', ')$bound)"
}

# Per-network areas. Product = only read when the network has that product type.
# List = the endpoint returns a list. Device areas (devices, switch port configs) are handled separately.
$script:Areas = @(
    @{ Key = 'wireless_ssids';              Path = '/networks/{id}/wireless/ssids';                     Product = 'wireless';  List = $true }
    @{ Key = 'wireless_rfProfiles';         Path = '/networks/{id}/wireless/rfProfiles';                Product = 'wireless';  List = $true }
    @{ Key = 'wireless_settings';           Path = '/networks/{id}/wireless/settings';                  Product = 'wireless';  List = $false }
    @{ Key = 'switch_settings';             Path = '/networks/{id}/switch/settings';                    Product = 'switch';    List = $false }
    @{ Key = 'switch_accessPolicies';       Path = '/networks/{id}/switch/accessPolicies';              Product = 'switch';    List = $true }
    @{ Key = 'appliance_vlans';             Path = '/networks/{id}/appliance/vlans';                    Product = 'appliance'; List = $true }
    @{ Key = 'appliance_l3FirewallRules';   Path = '/networks/{id}/appliance/firewall/l3FirewallRules'; Product = 'appliance'; List = $false }
    @{ Key = 'appliance_l7FirewallRules';   Path = '/networks/{id}/appliance/firewall/l7FirewallRules'; Product = 'appliance'; List = $false }
    @{ Key = 'appliance_siteToSiteVpn';     Path = '/networks/{id}/appliance/vpn/siteToSiteVpn';        Product = 'appliance'; List = $false }
    @{ Key = 'alerts_settings';             Path = '/networks/{id}/alerts/settings';                    Product = $null;       List = $false }
    @{ Key = 'syslogServers';               Path = '/networks/{id}/syslogServers';                      Product = $null;       List = $false }
    @{ Key = 'snmp';                        Path = '/networks/{id}/snmp';                               Product = $null;       List = $false }
    @{ Key = 'groupPolicies';               Path = '/networks/{id}/groupPolicies';                      Product = $null;       List = $true }
)

function Get-NetworkSnapshot {
    # Reads every applicable area of a network/template. Returns
    #   @{ Data = ordered dictionary key -> object; Log = rows }.
    # Areas that return an error are skipped and noted in Log.
    param([object]$Org, [object]$Target, [hashtable]$Headers, [bool]$IncludeDevices = $true)
    $data = [ordered]@{}
    $log  = New-Object System.Collections.ArrayList
    $id   = $Target.Id
    $pt   = @($Target.ProductTypes | Where-Object { $_ })

    $note = {
        param($area, $status, $detail)
        $d = "$detail"
        if ($d.Length -gt 300) { $d = $d.Substring(0, 300) + '...' }
        [void]$log.Add([pscustomobject]@{
            Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Org = $Org.name; Network = $Target.Name
            Area = $area; Status = $status; Detail = $d })
    }

    # Network info
    try {
        if ($Target.Kind -eq 'Template') {
            # GET /organizations/{organizationId}/configTemplates/{configTemplateId}
            $data['network_info'] = Invoke-Meraki -Path "/organizations/$($Org.id)/configTemplates/$id" -Headers $Headers
        } else {
            # GET /networks/{networkId}
            $data['network_info'] = Invoke-Meraki -Path "/networks/$id" -Headers $Headers
        }
        & $note 'network_info' 'OK' ''
    } catch { & $note 'network_info' 'Skipped' $_ }

    foreach ($a in $script:Areas) {
        if ($a.Product -and $pt.Count -gt 0 -and $pt -notcontains $a.Product) { continue }
        try {
            $path = $a.Path.Replace('{id}', $id)
            if ($a.List) { $v = Get-MerakiList $path $Headers } else { $v = Invoke-Meraki -Path $path -Headers $Headers }
            $data[$a.Key] = $v
            & $note $a.Key 'OK' ''
        } catch { & $note $a.Key 'Skipped' $_ }
    }

    # Devices (name/tags/address) and switch port configs: not applicable to templates
    if ($IncludeDevices -and $Target.Kind -eq 'Network') {
        $devs = $null
        try {
            # GET /networks/{networkId}/devices
            $devs = Get-MerakiList "/networks/$id/devices" $Headers
            $data['devices'] = @($devs | Sort-Object serial | ForEach-Object {
                [pscustomobject]@{ serial = $_.serial; name = $_.name; model = $_.model; mac = $_.mac
                    tags = @($_.tags); address = $_.address; notes = $_.notes; lat = $_.lat; lng = $_.lng } })
            & $note 'devices' 'OK' ''
        } catch { & $note 'devices' 'Skipped' $_ }

        if ($devs) {
            $switches = @($devs | Where-Object { $_.productType -eq 'switch' -or (-not $_.productType -and $_.model -match '^(MS|C9)') })
            foreach ($sw in ($switches | Sort-Object serial)) {
                $key = "switch_ports_$($sw.serial)"
                try {
                    # GET /devices/{serial}/switch/ports
                    $data[$key] = Get-MerakiList "/devices/$($sw.serial)/switch/ports" $Headers
                    & $note $key 'OK' ''
                } catch { & $note $key 'Skipped' $_ }
            }
        }
    }
    return @{ Data = $data; Log = $log }
}

#endregion

#region ================= JSON helpers =================

function ConvertTo-Canonical {
    # Normalizes an object for comparison: properties sorted by name, dates as ISO text,
    # selected keys removed. Arrays keep their order.
    param([object]$Obj, [string[]]$Skip = @())
    if ($null -eq $Obj) { return $null }
    if ($Obj -is [string]) { return $Obj }
    if ($Obj -is [datetime]) { return $Obj.ToUniversalTime().ToString('o') }
    if ($Obj.GetType().IsValueType) { return $Obj }
    if ($Obj -is [System.Collections.IDictionary]) {
        $h = [ordered]@{}
        foreach ($k in ($Obj.Keys | Sort-Object)) {
            if ($Skip -contains [string]$k) { continue }
            $h[[string]$k] = ConvertTo-Canonical -Obj $Obj[$k] -Skip $Skip
        }
        return $h
    }
    if ($Obj -is [System.Collections.IEnumerable]) {
        $list = New-Object System.Collections.ArrayList
        foreach ($i in $Obj) { [void]$list.Add((ConvertTo-Canonical -Obj $i -Skip $Skip)) }
        return , $list.ToArray()
    }
    $h = [ordered]@{}
    foreach ($p in ($Obj.PSObject.Properties | Sort-Object Name)) {
        if ($Skip -contains $p.Name) { continue }
        $h[$p.Name] = ConvertTo-Canonical -Obj $p.Value -Skip $Skip
    }
    return $h
}

function Get-CanonicalText([object]$Obj, [string[]]$Skip = @()) {
    $c = ConvertTo-Canonical -Obj $Obj -Skip $Skip
    return (ConvertTo-Json -InputObject $c -Depth 20)
}

function Save-Json([string]$Path, [object]$Obj) {
    $json = ConvertTo-Json -InputObject $Obj -Depth 20
    [System.IO.File]::WriteAllText($Path, $json, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-BackupTexts([string]$Root) {
    # Reads every .json file below a backup folder (except manifest.json) as canonical pretty-printed text.
    $texts = @{}
    $rootFull = (Get-Item -LiteralPath $Root).FullName
    foreach ($f in (Get-ChildItem -LiteralPath $rootFull -Recurse -File -Filter '*.json')) {
        $rel = ($f.FullName.Substring($rootFull.Length).TrimStart('\', '/')) -replace '\\', '/'
        if ($rel -eq 'manifest.json') { continue }
        $raw = [System.IO.File]::ReadAllText($f.FullName)
        $o = $null
        if ($raw -match '^\s*\[\s*\]\s*$') { $o = @() }
        elseif ($raw -match '^\s*\[') { $o = @(ConvertFrom-Json -InputObject $raw) }
        elseif ($raw.Trim()) { $o = ConvertFrom-Json -InputObject $raw }
        $texts[$rel] = Get-CanonicalText $o
    }
    return $texts
}

#endregion

#region ================= Comparing =================

function Compare-TextSets {
    # A and B are hashtables key -> canonical text. Returns @{ Summary = rows; Diff = rows }.
    # Removed = only in A, Added = only in B.
    param([hashtable]$A, [hashtable]$B)
    $summary = @()
    $diff    = @()
    $keys = @($A.Keys) + @($B.Keys) | Sort-Object -Unique
    foreach ($k in $keys) {
        $inA = $A.ContainsKey($k)
        $inB = $B.ContainsKey($k)
        if ($inA -and -not $inB) {
            $summary += [pscustomobject]@{ File = $k; Status = 'Removed'; LinesOnlyInA = 0; LinesOnlyInB = 0 }
            $diff    += [pscustomobject]@{ File = $k; Status = 'Removed'; Side = ''; Line = '' }
        } elseif ($inB -and -not $inA) {
            $summary += [pscustomobject]@{ File = $k; Status = 'Added'; LinesOnlyInA = 0; LinesOnlyInB = 0 }
            $diff    += [pscustomobject]@{ File = $k; Status = 'Added'; Side = ''; Line = '' }
        } elseif ($A[$k] -ceq $B[$k]) {
            $summary += [pscustomobject]@{ File = $k; Status = 'Identical'; LinesOnlyInA = 0; LinesOnlyInB = 0 }
            $diff    += [pscustomobject]@{ File = $k; Status = 'Identical'; Side = ''; Line = '' }
        } else {
            $la = @($A[$k] -split "`r?`n")
            $lb = @($B[$k] -split "`r?`n")
            $d  = @(Compare-Object -ReferenceObject $la -DifferenceObject $lb -CaseSensitive)
            $onlyA = @($d | Where-Object { $_.SideIndicator -eq '<=' })
            $onlyB = @($d | Where-Object { $_.SideIndicator -eq '=>' })
            $summary += [pscustomobject]@{ File = $k; Status = 'Changed'; LinesOnlyInA = $onlyA.Count; LinesOnlyInB = $onlyB.Count }
            foreach ($x in $onlyA) { $diff += [pscustomobject]@{ File = $k; Status = 'Changed'; Side = 'A'; Line = $x.InputObject.Trim() } }
            foreach ($x in $onlyB) { $diff += [pscustomobject]@{ File = $k; Status = 'Changed'; Side = 'B'; Line = $x.InputObject.Trim() } }
            if ($d.Count -eq 0) {
                $diff += [pscustomobject]@{ File = $k; Status = 'Changed'; Side = ''; Line = '(same lines, different order)' }
            }
        }
    }
    return @{ Summary = $summary; Diff = $diff }
}

function Show-CompareResult {
    param([hashtable]$Result, [string]$LabelA, [string]$LabelB, [string]$Topic, [string]$NameForFile)
    $summary = @($Result.Summary)
    Write-Host "`nA = $LabelA" -ForegroundColor Cyan
    Write-Host "B = $LabelB" -ForegroundColor Cyan
    Write-Host '(Removed = only in A, Added = only in B, "-" = line only in A, "+" = line only in B)' -ForegroundColor DarkGray

    Write-Host "`nSummary" -ForegroundColor Cyan
    $summary | Group-Object Status | Select-Object @{n = 'Status'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host

    $notSame = @($summary | Where-Object { $_.Status -ne 'Identical' })
    if (-not $notSame) {
        Write-Host 'No differences found.' -ForegroundColor Green
    } else {
        $notSame | Format-Table File, Status, LinesOnlyInA, LinesOnlyInB -AutoSize | Out-Host
        $maxLines = 40
        foreach ($s in ($summary | Where-Object { $_.Status -eq 'Changed' })) {
            Write-Host "--- $($s.File)" -ForegroundColor Cyan
            $lines = @($Result.Diff | Where-Object { $_.File -eq $s.File -and $_.Side })
            foreach ($l in ($lines | Select-Object -First $maxLines)) {
                if ($l.Side -eq 'A') { Write-Host "  - $($l.Line)" -ForegroundColor Red }
                else                 { Write-Host "  + $($l.Line)" -ForegroundColor Green }
            }
            if ($lines.Count -gt $maxLines) { Write-Host "  ... $($lines.Count - $maxLines) more line(s) in the CSV" -ForegroundColor DarkGray }
            if ($lines.Count -eq 0) { Write-Host '  (same lines, different order)' -ForegroundColor DarkGray }
        }
    }

    if (Read-YesNo 'Export the diff to CSV?' $true) {
        $path = Join-Path (Get-Location).Path ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, (Get-SafeName $NameForFile), (Get-Date))
        $Result.Diff | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

#endregion

#region ================= [1] Backup (read-only) =================

function Invoke-Backup([object]$Org) {
    $targets = Get-BackupTargets $Org.id $script:Headers
    if (-not $targets) { Write-Host 'No networks or templates in this organization.' -ForegroundColor Yellow; return }
    $picked = Select-MultipleFromMenu -Items $targets -Title "Networks/templates in '$($Org.name)' to back up" -Label { param($t) Get-TargetLabel $t }
    if (-not $picked) { return }
    $picked = @($picked)

    $stamp = Get-Date
    $root  = Join-Path (Get-Location).Path ("MerakiBackup_{0}_{1:yyyyMMdd-HHmmss}" -f (Get-SafeName $Org.name), $stamp)
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    Write-Host "Backing up $($picked.Count) network(s)/template(s) to $root" -ForegroundColor Cyan

    $log      = New-Object System.Collections.ArrayList
    $manifest = @()
    $usedDirs = @{}

    $i = 0
    foreach ($t in $picked) {
        $i++
        Write-Progress -Activity 'Backing up' -Status $t.Name -PercentComplete (100 * $i / $picked.Count)

        $dirName = Get-SafeName $t.Name
        if ($usedDirs.ContainsKey($dirName.ToLower())) { $dirName = "{0}_{1}" -f $dirName, $t.Id }
        $usedDirs[$dirName.ToLower()] = $true
        $dir = Join-Path $root $dirName
        New-Item -ItemType Directory -Force -Path $dir | Out-Null

        $snap = Get-NetworkSnapshot -Org $Org -Target $t -Headers $script:Headers -IncludeDevices $true
        foreach ($k in $snap.Data.Keys) { Save-Json (Join-Path $dir "$k.json") $snap.Data[$k] }
        foreach ($r in $snap.Log) { [void]$log.Add($r) }

        $okAreas   = @($snap.Log | Where-Object { $_.Status -eq 'OK' } | ForEach-Object { $_.Area })
        $skipAreas = @($snap.Log | Where-Object { $_.Status -ne 'OK' } | ForEach-Object { $_.Area })
        $manifest += [ordered]@{
            id = $t.Id; name = $t.Name; kind = $t.Kind; productTypes = @($t.ProductTypes); folder = $dirName
            areasSaved = $okAreas; areasSkipped = $skipAreas
        }
        Write-Host ("  {0}: {1} area(s) saved, {2} skipped" -f $t.Name, $okAreas.Count, $skipAreas.Count)
    }
    Write-Progress -Activity 'Backing up' -Completed

    # Organization level
    $orgDir = Join-Path $root '_organization'
    New-Item -ItemType Directory -Force -Path $orgDir | Out-Null
    $orgAreas = @(
        @{ Key = 'org_admins';         Path = "/organizations/$($Org.id)/admins";         All = $false }
        @{ Key = 'org_policyObjects';  Path = "/organizations/$($Org.id)/policyObjects?perPage=1000"; All = $true }
        @{ Key = 'org_configTemplates'; Path = "/organizations/$($Org.id)/configTemplates"; All = $false }
    )
    $orgSaved = @()
    foreach ($a in $orgAreas) {
        $status = 'OK'; $detail = ''
        try {
            if ($a.All) { $v = Get-MerakiList $a.Path $script:Headers -AllPages } else { $v = Get-MerakiList $a.Path $script:Headers }
            Save-Json (Join-Path $orgDir "$($a.Key).json") $v
            $orgSaved += $a.Key
        } catch {
            $status = 'Skipped'; $detail = "$_"
            if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) + '...' }
        }
        [void]$log.Add([pscustomobject]@{ Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Org = $Org.name
            Network = '(organization)'; Area = $a.Key; Status = $status; Detail = $detail })
    }

    $log | Export-Csv -Path (Join-Path $root 'backup_log.csv') -NoTypeInformation -Encoding UTF8
    $mf = [ordered]@{
        tool = 'Meraki-ConfigBackup.ps1'; createdAt = $stamp.ToString('o')
        organization = [ordered]@{ id = $Org.id; name = $Org.name }
        networks = $manifest; organizationAreasSaved = $orgSaved
    }
    Save-Json (Join-Path $root 'manifest.json') $mf

    $ok = @($log | Where-Object { $_.Status -eq 'OK' }).Count
    $sk = @($log | Where-Object { $_.Status -ne 'OK' })
    Write-Host "`nBackup finished: $ok area(s) saved, $($sk.Count) skipped." -ForegroundColor $(if ($sk) { 'Yellow' } else { 'Green' })
    if ($sk) {
        $sk | Group-Object Area | Sort-Object Count -Descending |
            Select-Object @{n = 'Skipped area'; e = { $_.Name } }, Count | Format-Table -AutoSize | Out-Host
        Write-Host 'Skipped areas are usually features that are not enabled; details are in backup_log.csv.' -ForegroundColor DarkGray
    }
    Write-Host "Folder: $root" -ForegroundColor Green
    Write-Host 'Keep the backup private: it contains configuration data.' -ForegroundColor DarkGray
}

#endregion

#region ================= [2] Compare two backups (read-only) =================

function Compare-Backups {
    $dirs = @(Get-ChildItem -LiteralPath (Get-Location).Path -Directory -Filter 'MerakiBackup_*' | Sort-Object Name)
    if ($dirs.Count -lt 2) {
        Write-Host "Need at least two MerakiBackup_* folders in the current folder ($((Get-Location).Path)). Found $($dirs.Count)." -ForegroundColor Yellow
        return
    }
    $a = Select-FromMenu -Items $dirs -Title 'Backup A (baseline / older)' -Label { param($d) $d.Name } -AllowBack
    if (-not $a) { return }
    $b = Select-FromMenu -Items @($dirs | Where-Object { $_.FullName -ne $a.FullName }) -Title 'Backup B (to compare with A)' -Label { param($d) $d.Name } -AllowBack
    if (-not $b) { return }

    $orgName = 'backups'
    try {
        $mfA = [System.IO.File]::ReadAllText((Join-Path $a.FullName 'manifest.json')) | ConvertFrom-Json
        if ($mfA.organization.name) { $orgName = $mfA.organization.name }
    } catch {}

    Write-Host 'Reading and normalizing files...' -ForegroundColor DarkGray
    $ta = Get-BackupTexts $a.FullName
    $tb = Get-BackupTexts $b.FullName
    $res = Compare-TextSets $ta $tb
    Show-CompareResult -Result $res -LabelA $a.Name -LabelB $b.Name -Topic 'BackupCompare' -NameForFile $orgName
}

#endregion

#region ================= [3] Compare two live networks (read-only) =================

function Compare-LiveNetworks([object[]]$Orgs) {
    $hdrA = $script:Headers

    $orgA = if ($Orgs.Count -eq 1) { $Orgs[0] } else {
        Select-FromMenu -Items $Orgs -Title 'Organization of network A' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $orgA) { return }
    $tA = Get-BackupTargets $orgA.id $hdrA
    if (-not $tA) { Write-Host 'No networks or templates.' -ForegroundColor Yellow; return }
    $netA = Select-FromMenu -Items $tA -Title "Network/template A in '$($orgA.name)'" -Label { param($t) Get-TargetLabel $t } -AllowBack
    if (-not $netA) { return }

    if (Read-YesNo 'Is network B reachable with the same API key?' $true) {
        $hdrB = $hdrA; $orgsB = $Orgs
    } else {
        $session = New-MerakiSession 'Enter API key for network B'
        if (-not $session) { return }
        $hdrB = $session.Headers; $orgsB = $session.Orgs
    }
    $orgB = if ($orgsB.Count -eq 1) { $orgsB[0] } else {
        Select-FromMenu -Items $orgsB -Title 'Organization of network B' -Label { param($o) $o.name } -AllowBack
    }
    if (-not $orgB) { return }
    $tB = @(Get-BackupTargets $orgB.id $hdrB | Where-Object { $_.Id -ne $netA.Id })
    if (-not $tB) { Write-Host 'No other networks or templates.' -ForegroundColor Yellow; return }
    $netB = Select-FromMenu -Items $tB -Title "Network/template B in '$($orgB.name)'" -Label { param($t) Get-TargetLabel $t } -AllowBack
    if (-not $netB) { return }

    $withDevices = Read-YesNo 'Include device-level areas (devices list, switch port configs)? They normally differ between sites.' $false

    Write-Host "Reading '$($netA.Name)'..." -ForegroundColor DarkGray
    $snapA = Get-NetworkSnapshot -Org $orgA -Target $netA -Headers $hdrA -IncludeDevices $withDevices
    Write-Host "Reading '$($netB.Name)'..." -ForegroundColor DarkGray
    $snapB = Get-NetworkSnapshot -Org $orgB -Target $netB -Headers $hdrB -IncludeDevices $withDevices

    $baseSkip = @('networkId', 'organizationId')
    $infoSkip = $baseSkip + @('id', 'name', 'url', 'enrollmentString')
    $ta = @{}; $tb = @{}
    foreach ($k in $snapA.Data.Keys) { $ta["$k.json"] = Get-CanonicalText $snapA.Data[$k] $(if ($k -eq 'network_info') { $infoSkip } else { $baseSkip }) }
    foreach ($k in $snapB.Data.Keys) { $tb["$k.json"] = Get-CanonicalText $snapB.Data[$k] $(if ($k -eq 'network_info') { $infoSkip } else { $baseSkip }) }

    $skipped = @(@($snapA.Log) + @($snapB.Log) | Where-Object { $_.Status -ne 'OK' })
    if ($skipped) {
        Write-Host "`nAreas that could not be read (not compared where missing):" -ForegroundColor Yellow
        $skipped | Format-Table Network, Area, Detail -AutoSize -Wrap | Out-Host
    }
    Write-Host 'Note: an area that exists on only one side shows as Removed (only in A) or Added (only in B), e.g. when product types differ.' -ForegroundColor DarkGray

    $res = Compare-TextSets $ta $tb
    Show-CompareResult -Result $res -LabelA "$($netA.Name) ($($orgA.name))" -LabelB "$($netB.Name) ($($orgB.name))" -Topic 'LiveCompare' -NameForFile $orgA.name
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Config Backup and Compare'   -ForegroundColor Cyan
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
    Write-Host '  [1] Backup (read-only)                - save configuration of networks/templates as JSON'
    Write-Host '  [2] Compare two backups (read-only)   - differences between two MerakiBackup_* folders'
    Write-Host '  [3] Compare two live networks (read-only)'
    Write-Host '  (Restore is planned for a later version.)' -ForegroundColor DarkGray
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Invoke-Backup $org }
            '^2$'    { Compare-Backups }
            '^3$'    { Compare-LiveNetworks $orgs }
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
