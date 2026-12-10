# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki tool to create many networks from a CSV file.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Template  - write an example CSV to the current folder. Columns:
                        name          network name (required, must not exist yet)
                        productTypes  space separated: appliance switch wireless camera sensor
                                      cellularGateway systemsManager wirelessController
                                      campusGateway secureConnect (required)
                        timeZone      IANA name, e.g. Europe/Amsterdam, America/New_York
                        tags          space separated (optional)
                        templateName  configuration template to bind to (optional)
                        autoBind      true/false - switch auto-bind when binding (optional)
                        serials       space separated serials to claim into the network (optional)
                        address       street address set on the claimed devices (optional)
                        notes         network notes (optional)
      [2] Validate  - dry run: checks names, product types, time zones, templates and that
                      serials are in the organization inventory and unused. (read-only, GET only)
      [3] Apply     - validates again, shows a preview, asks confirmation, then per row:
                        create network, bind template, claim serials, set device address.
                      Per-row result log (CSV). On an error you are asked to stop or continue.
      [O] Switch organization
      [Q] Quit

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-NetworkBulkCreate.ps1
#>

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol       = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::DefaultConnectionLimit = 32     # 5.1 default is 2 per host
[Net.ServicePointManager]::Expect100Continue      = $false

$script:BaseUrl = 'https://api.meraki.com/api/v1'
$script:Headers = $null

$script:ValidProductTypes = @('appliance', 'camera', 'campusGateway', 'cellularGateway', 'secureConnect',
    'sensor', 'switch', 'systemsManager', 'wireless', 'wirelessController')
$script:Columns = @('name', 'productTypes', 'timeZone', 'tags', 'templateName', 'autoBind', 'serials', 'address', 'notes')
$script:TemplateFile = 'NetworkBulkCreate-Template.csv'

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

#region ================= Common =================

function Get-SafeName([string]$Name) {
    $s = ($Name -replace '[^A-Za-z0-9_-]+', '_').Trim('_')
    if (-not $s) { $s = 'org' }
    return $s
}

function Export-Result([object[]]$Rows, [string]$Topic, [string]$OrgName) {
    # File name: <ScriptTopic>_<orgname-sanitized>_<yyyyMMdd-HHmmss>.csv in the current folder
    $path = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, (Get-SafeName $OrgName), (Get-Date))
    $Rows | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    Write-Host "Saved to $path" -ForegroundColor Green
    return $path
}

function New-LogEntry([string]$Org, [string]$Target, [string]$Item, [string]$OldValue, [string]$NewValue, [string]$Result) {
    [pscustomobject]@{
        Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Org       = $Org
        Target    = $Target
        Item      = $Item
        OldValue  = $OldValue
        NewValue  = $NewValue
        Result    = $Result
    }
}

function Select-FilteredItems {
    # Narrow a (possibly long) list with optional filters, then multi-select from what is left.
    # $Filters: ordered hashtable  'Display name' = 'PropertyName'
    param([object[]]$Items, [scriptblock]$Label, [string]$Title, [System.Collections.IDictionary]$Filters)
    $current = @($Items)
    while ($true) {
        Write-Host "`n$Title - $($current.Count) of $($Items.Count) in selection" -ForegroundColor Cyan
        $menu = @('Choose from the current selection')
        if ($Filters) { foreach ($k in $Filters.Keys) { $menu += "Filter by $k" } }
        $menu += 'Filter by name (contains text)'
        $menu += 'Reset filters'
        $pick = Select-FromMenu -Items $menu -Title 'Filter options' -Label { param($s) $s } -AllowBack
        if (-not $pick) { return $null }
        if ($pick -eq 'Choose from the current selection') {
            if (-not $current) { Write-Host 'Selection is empty - reset or change the filters.' -ForegroundColor Yellow; continue }
            return Select-MultipleFromMenu -Items $current -Label $Label -Title $Title
        }
        if ($pick -eq 'Reset filters') { $current = @($Items); continue }
        if ($pick -eq 'Filter by name (contains text)') {
            $text = Read-Host 'Text to search for in the name'
            if ($text) { $current = @($current | Where-Object { $_.Name -like "*$text*" }) }
            continue
        }
        $prop = $Filters[$pick.Substring(10)]
        $groups = @($current | Group-Object -Property $prop | Sort-Object Name)
        if (-not $groups) { continue }
        $g = Select-FromMenu -Items $groups -Title $pick -AllowBack `
            -Label { param($x) "$(if ($x.Name) { $x.Name } else { '(none)' })  ($($x.Count))" }
        if ($g) { $current = @($g.Group) }
    }
}

#endregion

#region ================= CSV helpers =================

function Split-List([string]$Text) {
    # Space separated list (commas and semicolons are accepted too)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
    return @($Text -split '[\s,;]+' | Where-Object { $_ })
}

function Get-CsvValue([object]$Row, [string]$Column) {
    $p = $Row.PSObject.Properties | Where-Object { $_.Name -eq $Column } | Select-Object -First 1
    if ($p -and $null -ne $p.Value) { return "$($p.Value)".Trim() }
    return ''
}

function Test-TimeZoneName([string]$Name) {
    # Returns 'OK', 'UNVERIFIED' (plausible IANA name, cannot be checked locally) or 'INVALID'
    if ($Name -in 'UTC', 'GMT', 'Etc/UTC', 'Etc/GMT') { return 'OK' }
    $tz = $null
    try { $tz = [TimeZoneInfo]::FindSystemTimeZoneById($Name) } catch {}   # PS7 (.NET 6+) knows IANA names
    if ($tz -and $Name -match '/') { return 'OK' }
    if ($Name -match '^[A-Za-z]+(/[A-Za-z0-9_+\-]+){1,2}$') { return 'UNVERIFIED' }
    return 'INVALID'
}

function Read-CsvFile {
    $path = Read-Host "Path to the CSV file (Enter = .\$script:TemplateFile, B = back)"
    if ($path -match '^[bB]$') { return $null }
    if ([string]::IsNullOrWhiteSpace($path)) { $path = Join-Path (Get-Location) $script:TemplateFile }
    $path = $path.Trim().Trim('"')
    if (-not (Test-Path -LiteralPath $path)) { Write-Host "File not found: $path" -ForegroundColor Red; return $null }

    # Excel in some regions saves with ';' as separator
    $first = Get-Content -LiteralPath $path -TotalCount 1
    $delim = ','
    if ($first -match ';' -and $first -notmatch ',') { $delim = ';' }
    $rows = @(Import-Csv -LiteralPath $path -Delimiter $delim)
    # Undo the ConvertTo-SafeCsvRow guard for values this script exported itself (template)
    foreach ($r in $rows) {
        foreach ($p in $r.PSObject.Properties) {
            if ($p.Value -is [string] -and $p.Value -match "^'[=+\-@\t\r]") { $p.Value = $p.Value.Substring(1) }
        }
    }
    if (-not $rows) { Write-Host 'The CSV has no data rows.' -ForegroundColor Yellow; return $null }

    $have = @($rows[0].PSObject.Properties | ForEach-Object { $_.Name })
    $missing = @('name', 'productTypes') | Where-Object { $have -notcontains $_ }
    if ($missing) { Write-Host "Missing required column(s): $($missing -join ', ')" -ForegroundColor Red; return $null }
    $unknown = @($have | Where-Object { $script:Columns -notcontains $_ })
    if ($unknown) { Write-Host "Ignoring unknown column(s): $($unknown -join ', ')" -ForegroundColor Yellow }
    Write-Host "Read $($rows.Count) row(s) from $path" -ForegroundColor Green
    return $rows
}

#endregion

#region ================= [1] Template =================

function Write-CsvTemplate {
    $path = Join-Path (Get-Location) $script:TemplateFile
    if ((Test-Path -LiteralPath $path) -and -not (Read-YesNo "$path exists. Overwrite?")) { return }
    $rows = @(
        [pscustomobject][ordered]@{
            name = 'Branch-Example-1'; productTypes = 'appliance switch wireless'; timeZone = 'Europe/Amsterdam'
            tags = 'branch example'; templateName = 'Branch-Template'; autoBind = 'false'
            serials = 'Q2XX-XXXX-XXX1 Q2XX-XXXX-XXX2'; address = 'Example street 1, 1000 AA City, Country'
            notes = 'Example row with template binding and devices - replace or delete'
        }
        [pscustomobject][ordered]@{
            name = 'Warehouse-Example-2'; productTypes = 'wireless'; timeZone = 'America/New_York'
            tags = 'warehouse'; templateName = ''; autoBind = ''
            serials = ''; address = ''
            notes = 'Example row without template and without devices - replace or delete'
        }
    )
    $rows | Select-Object $script:Columns | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    Write-Host "Example CSV written to $path" -ForegroundColor Green
    Write-Host 'Lists (productTypes, tags, serials) are space separated. autoBind: true/false (switch profiles, only with a template).' -ForegroundColor DarkGray
}

#endregion

#region ================= [2] Validate =================

function Test-CsvRows([object]$Org, [object[]]$Rows) {
    Write-Host 'Reading networks, templates and inventory...' -ForegroundColor DarkGray
    $existing = @{}
    Invoke-Meraki -Path "/organizations/$($Org.id)/networks?perPage=1000" -AllPages | ForEach-Object { $existing[$_.name.ToLower()] = $_ }
    $templates = @{}
    try { Invoke-Meraki -Path "/organizations/$($Org.id)/configTemplates" | ForEach-Object { $templates[$_.name.ToLower()] = $_ } }
    catch { Write-Warning "Could not read templates: $_" }
    $inventory = @{}
    Invoke-Meraki -Path "/organizations/$($Org.id)/inventory/devices?perPage=1000" -AllPages | ForEach-Object { $inventory[$_.serial.ToUpper()] = $_ }

    $seenNames   = @{}
    $seenSerials = @{}
    $rowNo = 1   # header is line 1
    $result = foreach ($r in $Rows) {
        $rowNo++
        $errors   = @()
        $warnings = @()

        $name = Get-CsvValue $r 'name'
        if (-not $name) { $errors += 'name is empty' }
        elseif ($existing.ContainsKey($name.ToLower())) { $errors += 'a network with this name already exists' }
        elseif ($seenNames.ContainsKey($name.ToLower())) { $errors += "duplicate name (also on line $($seenNames[$name.ToLower()]))" }
        if ($name) { $seenNames[$name.ToLower()] = $rowNo }

        $pts = @(Split-List (Get-CsvValue $r 'productTypes'))
        $ptsFixed = @()
        if (-not $pts) { $errors += 'productTypes is empty' }
        foreach ($p in $pts) {
            $match = $script:ValidProductTypes | Where-Object { $_ -eq $p } | Select-Object -First 1   # case-insensitive
            if ($match) { $ptsFixed += $match } else { $errors += "invalid productType '$p'" }
        }

        $tzName = Get-CsvValue $r 'timeZone'
        if (-not $tzName) { $warnings += 'timeZone empty - Dashboard default is used' }
        else {
            switch (Test-TimeZoneName $tzName) {
                'INVALID'    { $errors += "invalid timeZone '$tzName' (use an IANA name like Europe/Amsterdam)" }
                'UNVERIFIED' { $warnings += "timeZone '$tzName' could not be verified on this PowerShell" }
            }
        }

        $tplName = Get-CsvValue $r 'templateName'
        $tpl = $null
        if ($tplName) {
            if ($templates.ContainsKey($tplName.ToLower())) {
                $tpl = $templates[$tplName.ToLower()]
                $notInTpl = @($ptsFixed | Where-Object { @($tpl.productTypes) -notcontains $_ })
                if ($notInTpl) { $warnings += "template '$($tpl.name)' does not contain product type(s): $($notInTpl -join ', ')" }
            } else { $errors += "template '$tplName' not found" }
        }

        $abText = (Get-CsvValue $r 'autoBind').ToLower()
        $autoBind = $false
        if ($abText -in 'true', 'yes', 'y', '1') { $autoBind = $true }
        elseif ($abText -in '', 'false', 'no', 'n', '0') { $autoBind = $false }
        else { $errors += "autoBind '$abText' must be true or false" }
        if ($autoBind -and -not $tplName) { $warnings += 'autoBind ignored (no template)' }

        $serials = @(Split-List (Get-CsvValue $r 'serials') | ForEach-Object { $_.ToUpper() })
        foreach ($s in $serials) {
            if ($seenSerials.ContainsKey($s)) { $errors += "serial $s also on line $($seenSerials[$s])"; continue }
            $seenSerials[$s] = $rowNo
            if (-not $inventory.ContainsKey($s)) { $errors += "serial $s not in organization inventory"; continue }
            $dev = $inventory[$s]
            if ($dev.networkId) { $errors += "serial $s is already used in a network ($($dev.networkId))"; continue }
            if ($dev.productType -and $ptsFixed -and $ptsFixed -notcontains $dev.productType) {
                $warnings += "serial $s is a $($dev.productType) device but the network has no '$($dev.productType)' product type"
            }
        }

        $address = Get-CsvValue $r 'address'
        if ($address -and -not $serials) { $warnings += 'address ignored (no serials)' }

        [pscustomobject]@{
            Line         = $rowNo
            Name         = $name
            ProductTypes = $ptsFixed
            TimeZone     = $tzName
            Tags         = @(Split-List (Get-CsvValue $r 'tags'))
            Template     = $tpl
            TemplateName = if ($tpl) { $tpl.name } else { $tplName }
            AutoBind     = $autoBind
            Serials      = $serials
            Address      = $address
            Notes        = Get-CsvValue $r 'notes'
            Status       = if ($errors) { 'ERROR' } elseif ($warnings) { 'WARN' } else { 'OK' }
            Issues       = (@($errors) + @($warnings)) -join '; '
        }
    }
    return @($result)
}

function Show-ValidationTable([object[]]$Checked) {
    $Checked | Format-Table Line, Name, Status, Issues -AutoSize -Wrap | Out-Host
    $err  = @($Checked | Where-Object Status -eq 'ERROR').Count
    $warn = @($Checked | Where-Object Status -eq 'WARN').Count
    Write-Host ("Rows: {0}   OK: {1}   Warnings: {2}   Errors: {3}" -f $Checked.Count, ($Checked.Count - $err - $warn), $warn, $err) `
        -ForegroundColor $(if ($err) { 'Yellow' } else { 'Green' })
}

function ConvertTo-ValidationExport([object[]]$Checked) {
    $Checked | Select-Object Line, Name, @{n = 'ProductTypes'; e = { $_.ProductTypes -join ' ' } }, TimeZone,
        @{n = 'Tags'; e = { $_.Tags -join ' ' } }, TemplateName, AutoBind, @{n = 'Serials'; e = { $_.Serials -join ' ' } },
        Address, Notes, Status, Issues
}

function Invoke-Validate([object]$Org) {
    $rows = Read-CsvFile
    if (-not $rows) { return }
    $checked = Test-CsvRows $Org $rows
    Show-ValidationTable $checked
    $null = Export-Result (ConvertTo-ValidationExport $checked) 'NetworkBulkCreate-Validation' $Org.name
}

#endregion

#region ================= [3] Apply =================

function Invoke-Apply([object]$Org) {
    $rows = Read-CsvFile
    if (-not $rows) { return }
    $checked = Test-CsvRows $Org $rows
    Show-ValidationTable $checked

    $todo = @($checked | Where-Object Status -ne 'ERROR')
    if (-not $todo) { Write-Host 'No valid rows - fix the CSV and try again.' -ForegroundColor Yellow; return }
    if ($todo.Count -lt $checked.Count) {
        Write-Host "$($checked.Count - $todo.Count) row(s) with errors will be SKIPPED." -ForegroundColor Yellow
    }

    Write-Host "`nPreview: these networks will be created in '$($Org.name)'" -ForegroundColor Cyan
    $todo | Select-Object Line, Name, @{n = 'ProductTypes'; e = { $_.ProductTypes -join ' ' } }, TimeZone,
        @{n = 'Template'; e = { $_.TemplateName } }, AutoBind, @{n = 'Devices'; e = { $_.Serials.Count } },
        @{n = 'Steps'; e = {
            $s = @('create')
            if ($_.Template) { $s += 'bind' }
            if ($_.Serials.Count) { $s += "claim $($_.Serials.Count)" }
            if ($_.Address -and $_.Serials.Count) { $s += 'address' }
            $s -join ', '
        } } | Format-Table -AutoSize | Out-Host

    $moveMarker = $false
    if (@($todo | Where-Object { $_.Address -and $_.Serials.Count }).Count -gt 0) {
        $moveMarker = Read-YesNo 'Also move the devices'' map markers to the address?' $true
    }
    if (-not (Read-YesNo "Create $($todo.Count) network(s) now?")) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    $log = @()
    $summary = @()
    $stopped = $false
    foreach ($row in $todo) {
        if ($stopped) {
            $log += New-LogEntry $Org.name $row.Name 'Create network' '' '' 'Not run (stopped by user)'
            $summary += [pscustomobject]@{ Line = $row.Line; Name = $row.Name; NetworkId = ''; Result = 'Not run (stopped)' }
            continue
        }
        Write-Host "Line $($row.Line): $($row.Name)" -ForegroundColor Cyan
        $rowFailed = $false
        $netId = $null

        # 1. Create network
        $body = @{ name = $row.Name; productTypes = [string[]]$row.ProductTypes }
        if ($row.TimeZone)   { $body.timeZone = $row.TimeZone }
        if ($row.Tags.Count) { $body.tags = [string[]]$row.Tags }
        if ($row.Notes)      { $body.notes = $row.Notes }
        $newDesc = "productTypes=$($row.ProductTypes -join ' '); timeZone=$($row.TimeZone); tags=$($row.Tags -join ' ')"
        try {
            $net = Invoke-Meraki -Method POST -Path "/organizations/$($Org.id)/networks" -Body $body
            $netId = $net.id
            $log += New-LogEntry $Org.name $row.Name 'Create network' '' $newDesc "OK ($netId)"
        } catch {
            $rowFailed = $true
            $log += New-LogEntry $Org.name $row.Name 'Create network' '' $newDesc "FAILED: $_"
            Write-Warning "Create '$($row.Name)': $_"
        }

        if ($netId) {
            # 2. Bind template
            if ($row.Template) {
                try {
                    Invoke-Meraki -Method POST -Path "/networks/$netId/bind" `
                        -Body @{ configTemplateId = $row.Template.id; autoBind = [bool]$row.AutoBind } | Out-Null
                    $log += New-LogEntry $Org.name $row.Name 'Bind template' 'unbound' "$($row.Template.name) (autoBind=$($row.AutoBind))" 'OK'
                } catch {
                    $rowFailed = $true
                    $log += New-LogEntry $Org.name $row.Name 'Bind template' 'unbound' "$($row.Template.name) (autoBind=$($row.AutoBind))" "FAILED: $_"
                    Write-Warning "Bind '$($row.Name)': $_"
                }
            }

            # 3. Claim devices
            $claimed = @()
            if ($row.Serials.Count) {
                try {
                    $resp = Invoke-Meraki -Method POST -Path "/networks/$netId/devices/claim" -Body @{ serials = [string[]]$row.Serials }
                    $failedSerials = @{}
                    foreach ($e in @($resp.errors | Where-Object { $_ })) {
                        $failedSerials["$($e.serial)".ToUpper()] = (@($e.errors) -join ' ')
                    }
                    foreach ($s in $row.Serials) {
                        if ($failedSerials.ContainsKey($s)) {
                            $rowFailed = $true
                            $log += New-LogEntry $Org.name $row.Name 'Claim device' '' $s "FAILED: $($failedSerials[$s])"
                        } else {
                            $claimed += $s
                            $log += New-LogEntry $Org.name $row.Name 'Claim device' '' $s 'OK'
                        }
                    }
                } catch {
                    $rowFailed = $true
                    $log += New-LogEntry $Org.name $row.Name 'Claim device' '' ($row.Serials -join ' ') "FAILED: $_"
                    Write-Warning "Claim into '$($row.Name)': $_"
                }
            }

            # 4. Device address
            if ($row.Address) {
                foreach ($s in $claimed) {
                    try {
                        Invoke-Meraki -Method PUT -Path "/devices/$s" -Body @{ address = $row.Address; moveMapMarker = [bool]$moveMarker } | Out-Null
                        $log += New-LogEntry $Org.name $row.Name "Address $s" '' $row.Address 'OK'
                    } catch {
                        $rowFailed = $true
                        $log += New-LogEntry $Org.name $row.Name "Address $s" '' $row.Address "FAILED: $_"
                        Write-Warning "Address $s : $_"
                    }
                }
            }
        }

        $summary += [pscustomobject]@{
            Line = $row.Line; Name = $row.Name; NetworkId = $netId
            Result = if ($rowFailed) { 'Errors (see log)' } else { 'OK' }
        }
        if ($rowFailed -and $row -ne $todo[-1]) {
            if (-not (Read-YesNo 'This row had an error. Continue with the next rows?' $true)) { $stopped = $true }
        }
    }

    foreach ($row in @($checked | Where-Object Status -eq 'ERROR')) {
        $log += New-LogEntry $Org.name $row.Name 'Create network' '' '' "Skipped (validation: $($row.Issues))"
    }

    $summary | Format-Table -AutoSize | Out-Host
    $ok = @($summary | Where-Object Result -eq 'OK').Count
    $bad = $summary.Count - $ok
    Write-Host "Done. Rows OK: $ok   Rows with errors / not run: $bad   Skipped by validation: $($checked.Count - $todo.Count)" `
        -ForegroundColor $(if ($bad) { 'Yellow' } else { 'Green' })
    $null = Export-Result $log 'NetworkBulkCreate-Log' $Org.name
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Network Bulk Create'         -ForegroundColor Cyan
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
    Write-Host "  [1] Template    - write an example CSV ($script:TemplateFile) to the current folder"
    Write-Host '  [2] Validate    - dry run of a CSV against this organization (read-only)'
    Write-Host '  [3] Apply       - create the networks from a CSV'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Write-CsvTemplate }
            '^2$'    { Invoke-Validate $org }
            '^3$'    { Invoke-Apply $org }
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
