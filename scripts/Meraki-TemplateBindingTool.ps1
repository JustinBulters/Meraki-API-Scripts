# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki configuration template binding tool.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Report  - every configuration template with its bound networks, plus all
                    unbound networks. CSV export. (read-only, GET only)
      [2] Bind    - bind selected unbound networks to a template (autoBind question for switches)
      [3] Unbind  - unbind selected networks from their template (retainConfigs question, explained)
      [4] Rebind  - move networks from template A to template B: unbind with retainConfigs=false,
                    then bind to B. WARNING: this resets all template-driven configuration of
                    those networks to what template B defines.
      [O] Switch organization
      [Q] Quit

    Every change shows a preview, asks for confirmation and writes a change log CSV.

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-TemplateBindingTool.ps1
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

#region ================= Data collection =================

function Get-BindingData([object]$Org) {
    # Returns @{ Templates; Networks } with networks as flat objects (Name, Id, ProductTypes, Template...)
    $templates = @()
    try { $templates = @(Invoke-Meraki -Path "/organizations/$($Org.id)/configTemplates") }
    catch { Write-Warning "Could not read templates of '$($Org.name)': $_" }
    $tplById = @{}
    $templates | ForEach-Object { $tplById[$_.id] = $_ }

    $networks = @(Invoke-Meraki -Path "/organizations/$($Org.id)/networks?perPage=1000" -AllPages | ForEach-Object {
        $tid = if ($_.isBoundToConfigTemplate) { "$($_.configTemplateId)" } else { '' }
        [pscustomobject]@{
            Name         = $_.name
            Id           = $_.id
            ProductTypes = (@($_.productTypes) -join ' ')
            Tags         = (@($_.tags) -join ' ')
            TimeZone     = $_.timeZone
            Bound        = [bool]$_.isBoundToConfigTemplate
            TemplateId   = $tid
            Template     = if ($tid -and $tplById.ContainsKey($tid)) { $tplById[$tid].name } elseif ($tid) { "Unknown ($tid)" } else { '' }
        }
    } | Sort-Object Name)
    return @{ Templates = @($templates | Sort-Object name); Networks = $networks }
}

function Get-MissingProductTypes([object]$Template, [string]$NetworkProductTypes) {
    # Product types of the network that the template does not have (bind will usually fail)
    return @(($NetworkProductTypes -split ' ') | Where-Object { $_ -and @($Template.productTypes) -notcontains $_ })
}

function Select-Template([object[]]$Templates, [object[]]$Networks, [string]$Title) {
    if (-not $Templates) { Write-Host 'No configuration templates in this organization.' -ForegroundColor Yellow; return $null }
    return Select-FromMenu -Items $Templates -Title $Title -AllowBack -Label {
        param($t)
        $n = @($Networks | Where-Object { $_.TemplateId -eq $t.id }).Count
        "$($t.name)  [$(@($t.productTypes) -join ' ')]  ($n bound network(s))"
    }
}

function Read-AutoBind([object]$Template) {
    if (@($Template.productTypes) -notcontains 'switch') { return $false }
    Write-Host "`nautoBind (switches only):" -ForegroundColor Cyan
    Write-Host '  Yes = switches in the network are automatically bound to the template''s switch profile'
    Write-Host '        of the same model. Only valid if the template has at least one switch profile and at'
    Write-Host '        most one profile per switch model.'
    Write-Host '  No  = switches keep no profile binding; bind them to switch profiles yourself (API default).'
    return Read-YesNo 'Use autoBind?'
}

function Invoke-BindingPlan([object[]]$Plan, [string]$OrgName, [string]$Topic, [scriptblock]$Apply) {
    # Plan items need: Network, Action, Result. $Apply gets the item and returns the log entries.
    $todo = @($Plan | Where-Object { $_.Action -notlike 'Skip*' })
    if (-not $todo) { Write-Host 'Nothing to change.' -ForegroundColor Green; return }
    if (-not (Read-YesNo "Apply these $($todo.Count) change(s)?")) { Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return }

    $log = @()
    $i = 0
    foreach ($item in $todo) {
        $i++
        Write-Progress -Activity 'Applying' -Status $item.Network -PercentComplete (100 * $i / $todo.Count)
        $log += & $Apply $item
        if ($item.Result -like 'FAILED*') { Write-Warning "$($item.Network): $($item.Result)" }
    }
    Write-Progress -Activity 'Applying' -Completed
    foreach ($item in @($Plan | Where-Object { $_.Action -like 'Skip*' })) {
        $log += New-LogEntry $OrgName $item.Network $item.Action '' '' $item.Action
    }

    $failed = @($todo | Where-Object { $_.Result -like 'FAILED*' }).Count
    Write-Host "`nDone. Succeeded: $($todo.Count - $failed)   Failed: $failed" -ForegroundColor $(if ($failed) { 'Yellow' } else { 'Green' })
    if ($failed) { $todo | Where-Object { $_.Result -like 'FAILED*' } | Format-Table Network, Result -AutoSize -Wrap | Out-Host }
    $null = Export-Result $log $Topic $OrgName
}

$script:NetLabel = { param($n) "$($n.Name)  [$($n.ProductTypes)]$(if ($n.Template) { "  template: $($n.Template)" })$(if ($n.Tags) { "  tags: $($n.Tags)" })" }

#endregion

#region ================= [1] Report =================

function Show-Report([object]$Org, [object[]]$AllOrgs) {
    $orgList = if ($Org.id -eq '*') { $AllOrgs } else { @($Org) }
    $rows = @()
    $summary = @()
    foreach ($o in $orgList) {
        Write-Host "Organization '$($o.name)'..." -ForegroundColor DarkGray
        try { $data = Get-BindingData $o } catch { Write-Warning "'$($o.name)': $_"; continue }
        foreach ($t in $data.Templates) {
            $bound = @($data.Networks | Where-Object { $_.TemplateId -eq $t.id })
            $summary += [pscustomobject]@{ Org = $o.name; Template = $t.name; ProductTypes = (@($t.productTypes) -join ' '); BoundNetworks = $bound.Count }
            if (-not $bound) {
                $rows += [pscustomobject]@{ Org = $o.name; Template = $t.name; TemplateId = $t.id; TemplateProductTypes = (@($t.productTypes) -join ' ')
                    Status = 'Template without networks'; Network = ''; NetworkId = ''; NetworkProductTypes = ''; Tags = ''; TimeZone = '' }
            }
            foreach ($n in $bound) {
                $rows += [pscustomobject]@{ Org = $o.name; Template = $t.name; TemplateId = $t.id; TemplateProductTypes = (@($t.productTypes) -join ' ')
                    Status = 'Bound'; Network = $n.Name; NetworkId = $n.Id; NetworkProductTypes = $n.ProductTypes; Tags = $n.Tags; TimeZone = $n.TimeZone }
            }
        }
        # Bound to a template we could not read (should not happen, but do not lose them)
        foreach ($n in @($data.Networks | Where-Object { $_.Bound -and -not ($data.Templates | Where-Object { $_.id -eq $n.TemplateId }) })) {
            $rows += [pscustomobject]@{ Org = $o.name; Template = $n.Template; TemplateId = $n.TemplateId; TemplateProductTypes = ''
                Status = 'Bound'; Network = $n.Name; NetworkId = $n.Id; NetworkProductTypes = $n.ProductTypes; Tags = $n.Tags; TimeZone = $n.TimeZone }
        }
        $unbound = @($data.Networks | Where-Object { -not $_.Bound })
        foreach ($n in $unbound) {
            $rows += [pscustomobject]@{ Org = $o.name; Template = ''; TemplateId = ''; TemplateProductTypes = ''
                Status = 'Unbound'; Network = $n.Name; NetworkId = $n.Id; NetworkProductTypes = $n.ProductTypes; Tags = $n.Tags; TimeZone = $n.TimeZone }
        }
        $summary += [pscustomobject]@{ Org = $o.name; Template = '(unbound networks)'; ProductTypes = ''; BoundNetworks = $unbound.Count }
    }
    if (-not $rows) { Write-Host 'Nothing found.' -ForegroundColor Yellow; return }

    $rows | Where-Object { $_.Status -ne 'Unbound' } | Sort-Object Org, Template, Network |
        Format-Table Org, Template, Network, NetworkProductTypes, Status -AutoSize | Out-Host
    Write-Host 'Summary per template' -ForegroundColor Cyan
    $summary | Format-Table Org, Template, ProductTypes, @{n = 'Networks'; e = { $_.BoundNetworks } } -AutoSize | Out-Host
    Write-Host 'The unbound networks are listed in the CSV (Status = Unbound).' -ForegroundColor DarkGray

    $orgLabel = if ($Org.id -eq '*') { 'AllOrgs' } else { $Org.name }
    $null = Export-Result $rows 'TemplateBinding-Report' $orgLabel
}

#endregion

#region ================= [2] Bind =================

function Invoke-Bind([object]$Org) {
    $data = Get-BindingData $Org
    $tpl = Select-Template $data.Templates $data.Networks 'Template to bind networks to'
    if (-not $tpl) { return }
    $unbound = @($data.Networks | Where-Object { -not $_.Bound })
    if (-not $unbound) { Write-Host 'There are no unbound networks.' -ForegroundColor Yellow; return }

    $selected = Select-FilteredItems -Items $unbound -Title 'Unbound networks to bind' -Label $script:NetLabel `
        -Filters ([ordered]@{ 'product types' = 'ProductTypes'; 'tags' = 'Tags'; 'time zone' = 'TimeZone' })
    if (-not $selected) { return }
    $autoBind = Read-AutoBind $tpl

    $plan = @(foreach ($n in @($selected)) {
        $missing = Get-MissingProductTypes $tpl $n.ProductTypes
        [pscustomobject]@{
            Network      = $n.Name
            NetworkId    = $n.Id
            ProductTypes = $n.ProductTypes
            Warning      = if ($missing) { "template has no: $($missing -join ', ') - bind may fail" } else { '' }
            Action       = 'Bind'
            Result       = ''
        }
    })
    Write-Host "`nPreview: bind to '$($tpl.name)' (autoBind=$autoBind)" -ForegroundColor Cyan
    $plan | Format-Table Network, ProductTypes, Action, Warning -AutoSize | Out-Host
    Write-Host 'Binding replaces the network''s own settings with the template''s settings for everything the template manages.' -ForegroundColor Yellow

    $orgName = $Org.name
    Invoke-BindingPlan $plan $orgName 'TemplateBinding-BindLog' {
        param($item)
        $new = "$($tpl.name) (autoBind=$autoBind)"
        try {
            Invoke-Meraki -Method POST -Path "/networks/$($item.NetworkId)/bind" -Body @{ configTemplateId = $tpl.id; autoBind = [bool]$autoBind } | Out-Null
            $item.Result = 'OK'
        } catch { $item.Result = "FAILED: $_" }
        New-LogEntry $orgName $item.Network 'Template binding' 'unbound' $new $item.Result
    }
}

#endregion

#region ================= [3] Unbind =================

function Read-RetainConfigs {
    Write-Host "`nretainConfigs - what happens to the configuration the template gave these networks:" -ForegroundColor Cyan
    Write-Host '  Yes (retainConfigs=true)  - the network keeps a local copy of the current template settings'
    Write-Host '                              (SSIDs, VLANs, firewall rules, ...). It keeps working the same,'
    Write-Host '                              but later template changes no longer apply to it.'
    Write-Host '  No  (retainConfigs=false) - template-driven settings are REMOVED and the network falls back'
    Write-Host '                              to default settings. This usually causes an outage.'
    return Read-YesNo 'Retain the template configuration on the networks?' $true
}

function Invoke-Unbind([object]$Org) {
    $data = Get-BindingData $Org
    $bound = @($data.Networks | Where-Object { $_.Bound })
    if (-not $bound) { Write-Host 'No networks are bound to a template.' -ForegroundColor Yellow; return }

    $selected = Select-FilteredItems -Items $bound -Title 'Bound networks to unbind' -Label $script:NetLabel `
        -Filters ([ordered]@{ 'template' = 'Template'; 'product types' = 'ProductTypes'; 'tags' = 'Tags' })
    if (-not $selected) { return }
    $retain = Read-RetainConfigs

    $plan = @(foreach ($n in @($selected)) {
        [pscustomobject]@{
            Network   = $n.Name
            NetworkId = $n.Id
            Template  = $n.Template
            Action    = "Unbind (retainConfigs=$retain)"
            Result    = ''
        }
    })
    Write-Host "`nPreview: unbind" -ForegroundColor Cyan
    $plan | Format-Table Network, Template, Action -AutoSize | Out-Host
    if (-not $retain) {
        Write-Host 'WARNING: retainConfigs=false - template settings are removed from these networks!' -ForegroundColor Red
    }

    $orgName = $Org.name
    Invoke-BindingPlan $plan $orgName 'TemplateBinding-UnbindLog' {
        param($item)
        try {
            Invoke-Meraki -Method POST -Path "/networks/$($item.NetworkId)/unbind" -Body @{ retainConfigs = [bool]$retain } | Out-Null
            $item.Result = 'OK'
        } catch { $item.Result = "FAILED: $_" }
        New-LogEntry $orgName $item.Network 'Template binding' $item.Template "unbound (retainConfigs=$retain)" $item.Result
    }
}

#endregion

#region ================= [4] Rebind =================

function Invoke-Rebind([object]$Org) {
    $data = Get-BindingData $Org
    $withNets = @($data.Templates | Where-Object { $id = $_.id; @($data.Networks | Where-Object { $_.TemplateId -eq $id }).Count -gt 0 })
    if (-not $withNets) { Write-Host 'No template has bound networks.' -ForegroundColor Yellow; return }
    if ($data.Templates.Count -lt 2) { Write-Host 'At least two templates are needed to rebind.' -ForegroundColor Yellow; return }

    $from = Select-Template $withNets $data.Networks 'Template A - move networks AWAY from'
    if (-not $from) { return }
    $bound = @($data.Networks | Where-Object { $_.TemplateId -eq $from.id })
    $selected = Select-FilteredItems -Items $bound -Title "Networks bound to '$($from.name)' to move" -Label $script:NetLabel `
        -Filters ([ordered]@{ 'product types' = 'ProductTypes'; 'tags' = 'Tags' })
    if (-not $selected) { return }

    $to = Select-Template @($data.Templates | Where-Object { $_.id -ne $from.id }) $data.Networks 'Template B - move networks TO'
    if (-not $to) { return }
    $autoBind = Read-AutoBind $to

    $plan = @(foreach ($n in @($selected)) {
        $missing = Get-MissingProductTypes $to $n.ProductTypes
        [pscustomobject]@{
            Network      = $n.Name
            NetworkId    = $n.Id
            ProductTypes = $n.ProductTypes
            From         = $from.name
            To           = $to.name
            Warning      = if ($missing) { "template B has no: $($missing -join ', ')" } else { '' }
            Action       = if ($missing) { 'Skip (product types not in template B)' } else { 'Rebind' }
            Result       = ''
        }
    })
    Write-Host "`nPreview: rebind '$($from.name)' -> '$($to.name)' (autoBind=$autoBind)" -ForegroundColor Cyan
    $plan | Format-Table Network, ProductTypes, From, To, Action -AutoSize | Out-Host

    Write-Host '!!! WARNING !!!' -ForegroundColor Red
    Write-Host 'Each network is first UNBOUND with retainConfigs=false: everything template A configured' -ForegroundColor Red
    Write-Host '(SSIDs, VLANs, addressing, firewall, switch profiles, ...) is removed, then template B is' -ForegroundColor Red
    Write-Host 'bound and its configuration applied. Expect an outage on these networks while this happens.' -ForegroundColor Red
    Write-Host 'Local overrides on the networks are lost. If the bind to B fails, the network stays UNBOUND' -ForegroundColor Red
    Write-Host 'with default settings - check the log and fix it right away.' -ForegroundColor Red
    if (@($plan | Where-Object { $_.Action -eq 'Rebind' }).Count -gt 0 -and
        -not (Read-YesNo 'I understand that template-driven configuration is reset. Continue to the final confirmation?')) {
        Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow; return
    }

    $orgName = $Org.name
    Invoke-BindingPlan $plan $orgName 'TemplateBinding-RebindLog' {
        param($item)
        $entries = @()
        try {
            Invoke-Meraki -Method POST -Path "/networks/$($item.NetworkId)/unbind" -Body @{ retainConfigs = $false } | Out-Null
            $entries += New-LogEntry $orgName $item.Network 'Unbind (retainConfigs=false)' $from.name 'unbound' 'OK'
        } catch {
            $item.Result = "FAILED: unbind: $_"
            $entries += New-LogEntry $orgName $item.Network 'Unbind (retainConfigs=false)' $from.name 'unbound' $item.Result
            return $entries
        }
        try {
            Invoke-Meraki -Method POST -Path "/networks/$($item.NetworkId)/bind" -Body @{ configTemplateId = $to.id; autoBind = [bool]$autoBind } | Out-Null
            $item.Result = 'OK'
        } catch {
            $item.Result = "FAILED: bind to '$($to.name)' (network is now UNBOUND): $_"
        }
        $entries += New-LogEntry $orgName $item.Network 'Bind' 'unbound' "$($to.name) (autoBind=$autoBind)" $item.Result
        return $entries
    }
}

#endregion

#region ================= Main =================

function Select-SingleOrg([object]$Org, [object[]]$Orgs) {
    # Change options need one organization
    if ($Org.id -ne '*') { return $Org }
    return Select-FromMenu -Items $Orgs -Title 'This option works on one organization - select it' -AllowBack -Label { param($o) "$($o.name)  ($($o.id))" }
}

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Template Binding Tool'       -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$orgChoices = @($orgs)
if ($orgs.Count -gt 1) { $orgChoices += [pscustomobject]@{ name = 'All organizations (report only)'; id = '*' } }
$org = if ($orgs.Count -eq 1) { $orgs[0] } else {
    Select-FromMenu -Items $orgChoices -Title 'Select organization' -Label { param($o) if ($o.id -eq '*') { $o.name } else { "$($o.name)  ($($o.id))" } }
}
Write-Host "Organization: $($org.name)" -ForegroundColor Green

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Organization: $($org.name)"
    Write-Host '  [1] Report      - templates with bound networks + unbound networks (read-only)'
    Write-Host '  [2] Bind        - bind unbound networks to a template'
    Write-Host '  [3] Unbind      - unbind networks from their template'
    Write-Host '  [4] Rebind      - move networks from template A to template B (resets template config!)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Switch organization' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$' { Show-Report $org $orgs }
            '^2$' { $o = Select-SingleOrg $org $orgs; if ($o) { Invoke-Bind $o } }
            '^3$' { $o = Select-SingleOrg $org $orgs; if ($o) { Invoke-Unbind $o } }
            '^4$' { $o = Select-SingleOrg $org $orgs; if ($o) { Invoke-Rebind $o } }
            '^[oO]$' {
                if ($orgs.Count -gt 1) {
                    $org = Select-FromMenu -Items $orgChoices -Title 'Select organization' -Label { param($o) if ($o.id -eq '*') { $o.name } else { "$($o.name)  ($($o.id))" } }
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
