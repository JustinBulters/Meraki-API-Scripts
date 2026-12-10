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

    Faster:
      - Devices of all picked networks are read with one org-wide call (chunks of 50 networks),
        and switch port configs with one org-wide call (bySwitch). If an org-wide call fails
        or misses a switch, it falls back to per-network / per-switch calls, run in parallel.
      - All network x area reads run in parallel (runspace pool, see -MaxParallel), with
        Retry-After aware 429 handling.
      - Invoke-WebRequest's own progress bar is suppressed (a big slowdown on PowerShell 5.1),
        and the .NET connection limit (2 per host on 5.1) is raised.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.PARAMETER MaxParallel
    Number of API calls in flight at once. Meraki allows ~10 requests/second per
    organization; all calls share one pacer that stays just under that, so a higher value does
    not cause rate-limit errors. The default of 6 is enough to reach that speed (max 10).

.EXAMPLE
    .\Meraki-ConfigBackup.ps1

.EXAMPLE
    .\Meraki-ConfigBackup.ps1 -MaxParallel 4
#>
param(
    [ValidateRange(1, 10)][int]$MaxParallel = 6
)

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol       = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::DefaultConnectionLimit = 32     # 5.1 default is 2 per host
[Net.ServicePointManager]::Expect100Continue      = $false

$script:BaseUrl     = 'https://api.meraki.com/api/v1'
$script:Headers     = $null
$script:MaxParallel = $MaxParallel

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

function Invoke-MerakiParallel {
    <#
        Runs many Meraki calls concurrently in a runspace pool (works on 5.1 and 7+).
        Requests: objects/hashtables with Key, Path and optional Method, Body, AllPages.
        Returns a hashtable Key -> [pscustomobject]@{ Ok; Data; Error }.
    #>
    param(
        [object[]]$Requests,
        [hashtable]$Headers,
        [string]$Activity = 'Calling Meraki API'
    )
    $results = @{}
    if (-not $Requests -or $Requests.Count -eq 0) { return $results }

    $useHeaders = if ($Headers) { $Headers } else { $script:Headers }
    $def        = ${function:Invoke-Meraki}.ToString()
    $worker = {
        param($Def, $BaseUrl, $Headers, $Method, $Path, $Body, $AllPages, $RateLimiter)
        $ErrorActionPreference = 'Stop'
        $ProgressPreference    = 'SilentlyContinue'
        $script:BaseUrl     = $BaseUrl
        $script:Headers     = $Headers
        $script:RateLimiter = $RateLimiter   # the same pacer object as the main script, shared by all workers
        ${function:Invoke-Meraki} = [scriptblock]::Create($Def)
        try {
            [pscustomobject]@{ Ok = $true; Data = (Invoke-Meraki -Method $Method -Path $Path -Body $Body -AllPages:$AllPages); Error = $null }
        } catch {
            [pscustomobject]@{ Ok = $false; Data = $null; Error = "$_" }
        }
    }

    if (-not $script:RateLimiter) {
        $script:RateLimiter = [hashtable]::Synchronized(@{ Next = [datetime]::UtcNow; IntervalMs = 110 })
    }
    $maxParallel = if ($script:MaxParallel) { $script:MaxParallel } else { 6 }
    $pool = [runspacefactory]::CreateRunspacePool(1, [math]::Max(1, [math]::Min($maxParallel, $Requests.Count)))
    $pool.Open()
    $jobs = New-Object System.Collections.Generic.List[object]
    try {
        foreach ($req in $Requests) {
            $method = if ($req.Method) { $req.Method } else { 'GET' }
            $ps = [powershell]::Create()
            $ps.RunspacePool = $pool
            [void]$ps.AddScript($worker).AddArgument($def).AddArgument($script:BaseUrl).AddArgument($useHeaders).
                AddArgument($method).AddArgument($req.Path).AddArgument($req.Body).AddArgument([bool]$req.AllPages).AddArgument($script:RateLimiter)
            $jobs.Add([pscustomobject]@{ Key = $req.Key; PS = $ps; Handle = $ps.BeginInvoke() })
        }

        $total = $jobs.Count
        $done  = 0
        foreach ($j in $jobs) {
            $out = $j.PS.EndInvoke($j.Handle)
            $results[$j.Key] = if ($out -and $out.Count -gt 0) { $out[0] } else {
                $err = if ($j.PS.Streams.Error.Count) { "$($j.PS.Streams.Error[0])" } else { 'No result' }
                [pscustomobject]@{ Ok = $false; Data = $null; Error = $err }
            }
            $j.PS.Dispose()
            $j.PS = $null
            $done++
            if ($done -eq $total -or $done % 5 -eq 0) {
                Write-Progress -Activity $Activity -Status "$done / $total" -PercentComplete (100 * $done / $total)
            }
        }
    } finally {
        foreach ($j in $jobs) { if ($j.PS) { try { $j.PS.Stop(); $j.PS.Dispose() } catch {} } }
        $pool.Close()
        $pool.Dispose()
        Write-Progress -Activity $Activity -Completed
    }
    return $results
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

function Get-SafeName([string]$Name) {
    $s = ($Name -replace '[^A-Za-z0-9._-]+', '_').Trim('_')
    if (-not $s) { $s = 'unnamed' }
    # '.' and '..' would point at the current / parent folder
    if ($s -match '^\.+$') { $s = '_' + $s }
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

function ConvertTo-List($Data) {
    # Always an array (also for 0 or 1 items), so single-item lists stay lists in the JSON.
    # Use: $v = ConvertTo-List $x
    return , @($Data | Where-Object { $null -ne $_ })
}

function Get-NetworkSnapshots {
    # Reads every applicable area of the given networks/templates, as few calls as possible:
    #   1. devices of all networks in one org-wide call per 50 networks (fallback: per network, parallel)
    #   2. switch port configs in one org-wide bySwitch call (fallback: per switch, parallel)
    #   3. every network x area read in one parallel run
    # Returns a hashtable target id -> @{ Data = ordered dictionary key -> object; Log = rows }.
    # Areas that return an error are skipped and noted in Log.
    param([object]$Org, [object[]]$Targets, [hashtable]$Headers, [bool]$IncludeDevices = $true)
    $Targets = @($Targets)
    $hp = @{}
    if ($Headers) { $hp.Headers = $Headers }

    # ---- 1. devices ----
    $devInfo = @{}      # network id -> @{ Ok; Devs; Error }
    $swByNet = @{}      # network id -> switches (sorted by serial)
    $portInfo = @{}     # switch serial -> @{ Ok; Data; Error }
    $netIds = @()
    if ($IncludeDevices) { $netIds = @($Targets | Where-Object { $_.Kind -eq 'Network' } | ForEach-Object { $_.Id }) }

    if ($netIds.Count -gt 0) {
        $failed = New-Object System.Collections.Generic.List[string]
        for ($i = 0; $i -lt $netIds.Count; $i += 50) {
            $chunk = @($netIds[$i..([math]::Min($i + 49, $netIds.Count - 1))])
            try {
                Write-Host "Reading devices of $($chunk.Count) network(s) (org-wide)..." -ForegroundColor DarkGray
                $q = ($chunk | ForEach-Object { "networkIds[]=$_" }) -join '&'
                $rows = @(Invoke-Meraki -Path "/organizations/$($Org.id)/devices?$q&perPage=1000" -AllPages @hp)
                foreach ($id in $chunk) { $devInfo[$id] = @{ Ok = $true; Devs = (New-Object System.Collections.ArrayList); Error = '' } }
                foreach ($d in $rows) {
                    if ($d -and $d.networkId -and $devInfo.ContainsKey($d.networkId)) { [void]$devInfo[$d.networkId].Devs.Add($d) }
                }
            } catch {
                Write-Host "Org-wide device read failed ($($_.ToString().Split([Environment]::NewLine)[0])); reading per network in parallel." -ForegroundColor DarkYellow
                foreach ($id in $chunk) { $failed.Add($id) }
            }
        }
        if ($failed.Count -gt 0) {
            $res = Invoke-MerakiParallel -Activity 'Reading devices' @hp -Requests @(
                $failed | ForEach-Object { @{ Key = $_; Path = "/networks/$_/devices" } })
            foreach ($id in $failed) {
                $r = $res[$id]
                if ($r -and $r.Ok) {
                    $l = ConvertTo-List $r.Data
                    $devInfo[$id] = @{ Ok = $true; Devs = $l; Error = '' }
                } else {
                    $devInfo[$id] = @{ Ok = $false; Devs = @(); Error = $(if ($r) { $r.Error } else { 'No result' }) }
                }
            }
        }

        # ---- 2. switch ports ----
        $swIds = @()
        foreach ($id in $netIds) {
            $di = $devInfo[$id]
            if (-not $di -or -not $di.Ok) { continue }
            $sw = @(@($di.Devs) | Where-Object { $_.productType -eq 'switch' -or (-not $_.productType -and $_.model -match '^(MS|C9)') } | Sort-Object serial)
            if ($sw.Count -gt 0) { $swByNet[$id] = $sw; $swIds += $id }
        }
        if ($swIds.Count -gt 0) {
            for ($i = 0; $i -lt $swIds.Count; $i += 50) {
                $chunk = @($swIds[$i..([math]::Min($i + 49, $swIds.Count - 1))])
                try {
                    Write-Host "Reading switch port configs of $($chunk.Count) network(s) (org-wide)..." -ForegroundColor DarkGray
                    $q = ($chunk | ForEach-Object { "networkIds[]=$_" }) -join '&'
                    $pages = Invoke-Meraki -Path "/organizations/$($Org.id)/switch/ports/bySwitch?perPage=50&$q" -AllPages @hp
                    # The response can be a plain array or wrapped as { items: [...], meta: {...} } per page
                    foreach ($pg in @($pages)) {
                        $items = if ($pg -and $pg.PSObject.Properties['items']) { @($pg.items) } else { @($pg) }
                        foreach ($row in $items) {
                            if ($row -and $row.serial -and $row.PSObject.Properties['ports']) {
                                $l = ConvertTo-List $row.ports
                                $portInfo[[string]$row.serial] = @{ Ok = $true; Data = $l; Error = '' }
                            }
                        }
                    }
                } catch {
                    Write-Host "Org-wide switch port read failed ($($_.ToString().Split([Environment]::NewLine)[0])); reading per switch in parallel." -ForegroundColor DarkYellow
                }
            }
            # Any switch the bulk call did not return: read it individually
            $missing = @(foreach ($id in $swIds) { foreach ($sw in $swByNet[$id]) { if (-not $portInfo.ContainsKey([string]$sw.serial)) { $sw.serial } } })
            if ($missing.Count -gt 0) {
                $res = Invoke-MerakiParallel -Activity 'Reading switch ports' @hp -Requests @(
                    $missing | Sort-Object -Unique | ForEach-Object { @{ Key = $_; Path = "/devices/$_/switch/ports" } })
                foreach ($s in $missing) {
                    $r = $res[$s]
                    if ($r -and $r.Ok) {
                        $l = ConvertTo-List $r.Data
                        $portInfo[[string]$s] = @{ Ok = $true; Data = $l; Error = '' }
                    } else {
                        $portInfo[[string]$s] = @{ Ok = $false; Data = $null; Error = $(if ($r) { $r.Error } else { 'No result' }) }
                    }
                }
            }
        }
    }

    # ---- 3. all network x area reads ----
    $reqs = New-Object System.Collections.Generic.List[object]
    foreach ($t in $Targets) {
        $pt = @($t.ProductTypes | Where-Object { $_ })
        $infoPath = if ($t.Kind -eq 'Template') { "/organizations/$($Org.id)/configTemplates/$($t.Id)" } else { "/networks/$($t.Id)" }
        $reqs.Add(@{ Key = "$($t.Id)|network_info"; Path = $infoPath })
        foreach ($a in $script:Areas) {
            if ($a.Product -and $pt.Count -gt 0 -and $pt -notcontains $a.Product) { continue }
            $reqs.Add(@{ Key = "$($t.Id)|$($a.Key)"; Path = $a.Path.Replace('{id}', $t.Id) })
        }
    }
    $areaRes = Invoke-MerakiParallel -Activity 'Reading configuration' @hp -Requests $reqs.ToArray()

    # ---- assemble per target (same order as before: info, areas, devices, switch ports) ----
    $out = @{}
    foreach ($t in $Targets) {
        $data = [ordered]@{}
        $log  = New-Object System.Collections.ArrayList
        $pt   = @($t.ProductTypes | Where-Object { $_ })
        $note = {
            param($area, $status, $detail)
            $d = "$detail"
            if ($d.Length -gt 300) { $d = $d.Substring(0, 300) + '...' }
            [void]$log.Add([pscustomobject]@{
                Timestamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); Org = $Org.name; Network = $t.Name
                Area = $area; Status = $status; Detail = $d })
        }

        $r = $areaRes["$($t.Id)|network_info"]
        if ($r -and $r.Ok) { $data['network_info'] = $r.Data; & $note 'network_info' 'OK' '' }
        else { & $note 'network_info' 'Skipped' $(if ($r) { $r.Error } else { 'No result' }) }

        foreach ($a in $script:Areas) {
            if ($a.Product -and $pt.Count -gt 0 -and $pt -notcontains $a.Product) { continue }
            $r = $areaRes["$($t.Id)|$($a.Key)"]
            if ($r -and $r.Ok) {
                if ($a.List) { $v = ConvertTo-List $r.Data } else { $v = $r.Data }
                $data[$a.Key] = $v
                & $note $a.Key 'OK' ''
            } else { & $note $a.Key 'Skipped' $(if ($r) { $r.Error } else { 'No result' }) }
        }

        # Devices (name/tags/address) and switch port configs: not applicable to templates
        if ($IncludeDevices -and $t.Kind -eq 'Network') {
            $di = $devInfo[$t.Id]
            if ($di -and $di.Ok) {
                $devs = @($di.Devs)
                $data['devices'] = @($devs | Sort-Object serial | ForEach-Object {
                    [pscustomobject]@{ serial = $_.serial; name = $_.name; model = $_.model; mac = $_.mac
                        tags = @($_.tags); address = $_.address; notes = $_.notes; lat = $_.lat; lng = $_.lng } })
                & $note 'devices' 'OK' ''
                if ($swByNet.ContainsKey($t.Id)) {
                    foreach ($sw in $swByNet[$t.Id]) {
                        $key = "switch_ports_$($sw.serial)"
                        $pi = $portInfo[[string]$sw.serial]
                        if ($pi -and $pi.Ok) { $data[$key] = $pi.Data; & $note $key 'OK' '' }
                        else { & $note $key 'Skipped' $(if ($pi) { $pi.Error } else { 'No result' }) }
                    }
                }
            } else {
                & $note 'devices' 'Skipped' $(if ($di) { $di.Error } else { 'No result' })
            }
        }
        $out[$t.Id] = @{ Data = $data; Log = $log }
    }
    return $out
}

function Get-NetworkSnapshot {
    # Single network/template (live compare). Returns @{ Data; Log }.
    param([object]$Org, [object]$Target, [hashtable]$Headers, [bool]$IncludeDevices = $true)
    $all = Get-NetworkSnapshots -Org $Org -Targets @($Target) -Headers $Headers -IncludeDevices $IncludeDevices
    return $all[$Target.Id]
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
        $Result.Diff | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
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

    # Read everything first (org-wide + parallel), then write the files
    $snaps = Get-NetworkSnapshots -Org $Org -Targets $picked -Headers $script:Headers -IncludeDevices $true

    foreach ($t in $picked) {
        $dirName = Get-SafeName $t.Name
        if ($usedDirs.ContainsKey($dirName.ToLower())) { $dirName = Get-SafeName ("{0}_{1}" -f $dirName, $t.Id) }
        $usedDirs[$dirName.ToLower()] = $true
        $dir = Join-Path $root $dirName
        New-Item -ItemType Directory -Force -Path $dir | Out-Null

        $snap = $snaps[$t.Id]
        foreach ($k in $snap.Data.Keys) { Save-Json (Join-Path $dir ("{0}.json" -f (Get-SafeName $k))) $snap.Data[$k] }
        foreach ($r in $snap.Log) { [void]$log.Add($r) }

        $okAreas   = @($snap.Log | Where-Object { $_.Status -eq 'OK' } | ForEach-Object { $_.Area })
        $skipAreas = @($snap.Log | Where-Object { $_.Status -ne 'OK' } | ForEach-Object { $_.Area })
        $manifest += [ordered]@{
            id = $t.Id; name = $t.Name; kind = $t.Kind; productTypes = @($t.ProductTypes); folder = $dirName
            areasSaved = $okAreas; areasSkipped = $skipAreas
        }
        Write-Host ("  {0}: {1} area(s) saved, {2} skipped" -f $t.Name, $okAreas.Count, $skipAreas.Count)
    }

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

    $log | ConvertTo-SafeCsvRow | Export-Csv -Path (Join-Path $root 'backup_log.csv') -NoTypeInformation -Encoding UTF8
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

try {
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
} finally {
    $script:Headers = $null
}

#endregion
