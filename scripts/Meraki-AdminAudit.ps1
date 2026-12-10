# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive Meraki dashboard administrator audit. Read-only.

.DESCRIPTION
    Run the script and follow the menus:

      [1] Admins per organization       - (read-only) every dashboard admin with access,
                                          2FA, API key, last activity and privilege counts
      [2] Admins without 2FA            - (read-only) admins with two-factor authentication off
      [3] Inactive admins               - (read-only) admins not active for more than N days
                                          (default 90); admins that never logged in are included
      [4] Cross-org matrix              - (read-only) which admin email exists in which
                                          organization; flags admins present in some orgs
                                          but not all. Always uses all organizations of the key.
      [O] Change organization selection (only if the key has more than one organization)
      [Q] Quit

    Organization choice: a single organization or "All organizations".

    Endpoints used (all GET):
      GET /organizations
      GET /organizations/{organizationId}/admins   (one call per organization)

    The API key is asked interactively every time it runs and is never stored on disk,
    so the script can be shared safely.

    Works on Windows PowerShell 5.1 and PowerShell 7+.

.EXAMPLE
    .\Meraki-AdminAudit.ps1
#>

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol       = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::DefaultConnectionLimit = 32     # 5.1 default is 2 per host
[Net.ServicePointManager]::Expect100Continue      = $false

$script:BaseUrl = 'https://api.meraki.com/api/v1'
$script:Headers = $null
$script:Cache = @{}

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

function Get-AdminRows([object[]]$Orgs) {
    $rows = @()
    foreach ($o in $Orgs) {
        $key = "admins|$($o.id)"
        if (-not $script:Cache.ContainsKey($key)) {
            try {
                $script:Cache[$key] = @(Invoke-Meraki -Path "/organizations/$($o.id)/admins" -AllPages | Where-Object { $_ })
            } catch {
                Write-Warning "Admins of '$($o.name)': $_"
                continue
            }
        }
        foreach ($a in $script:Cache[$key]) {
            $rows += [pscustomobject]@{
                Org                   = $o.name
                Name                  = $a.name
                Email                 = $a.email
                OrgAccess             = $a.orgAccess
                AccountStatus         = $a.accountStatus
                TwoFactorAuthEnabled  = [bool]$a.twoFactorAuthEnabled
                HasApiKey             = [bool]$a.hasApiKey
                LastActive            = $a.lastActive
                AuthenticationMethod  = $a.authenticationMethod
                NetworkPrivileges     = @($a.networks | Where-Object { $_ }).Count
                TagPrivileges         = @($a.tags | Where-Object { $_ }).Count
            }
        }
    }
    return @($rows)
}

function Get-DaysSinceActive($LastActive) {
    # Returns whole days since the last activity (UTC), or $null if never / unknown
    if (-not $LastActive) { return $null }
    try {
        $t = [datetime]::Parse([string]$LastActive, [Globalization.CultureInfo]::InvariantCulture,
                               [Globalization.DateTimeStyles]::AdjustToUniversal)
        return [int][math]::Floor(((Get-Date).ToUniversalTime() - $t).TotalDays)
    } catch {
        return $null
    }
}

#endregion

#region ================= Menus and reports =================

function Select-OrgScope([object[]]$Orgs) {
    # One organization, or "All organizations". Returns an array of organizations.
    if ($Orgs.Count -eq 1) { return @($Orgs[0]) }
    $choices = @([pscustomobject]@{ Name = 'All organizations'; Orgs = @($Orgs) }) +
        @($Orgs | ForEach-Object { $o = $_; [pscustomobject]@{ Name = "$($o.name)  ($($o.id))"; Orgs = @($o) } })
    $c = Select-FromMenu -Items $choices -Title 'Select organization(s)' -Label { param($x) $x.Name }
    return @($c.Orgs)
}

function Get-ScopeLabel([object[]]$Scope) {
    if ($Scope.Count -eq 1) { return $Scope[0].name }
    return "All organizations ($($Scope.Count))"
}

function Get-ScopeFileName([object[]]$Scope) {
    if ($Scope.Count -eq 1) { return $Scope[0].name }
    return 'AllOrgs'
}

function Export-ReportCsv($Data, [string]$Topic, [string]$OrgName) {
    if (Read-YesNo 'Export this report to CSV?') {
        $safeOrg = ($OrgName -replace '[^A-Za-z0-9._-]', '_')
        $path = Join-Path (Get-Location) ("{0}_{1}_{2:yyyyMMdd-HHmmss}.csv" -f $Topic, $safeOrg, (Get-Date))
        $Data | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
        Write-Host "Saved to $path" -ForegroundColor Green
    }
}

$script:AdminColumns = @('Org', 'Name', 'Email', 'OrgAccess', 'AccountStatus', 'TwoFactorAuthEnabled',
                         'HasApiKey', 'LastActive', 'AuthenticationMethod', 'NetworkPrivileges', 'TagPrivileges')

function Show-AdminsPerOrg([object[]]$Scope) {
    $rows = Get-AdminRows $Scope
    if (-not $rows) { Write-Host 'No administrators found.' -ForegroundColor Yellow; return }
    Write-Host "`nAdministrators: $($rows.Count)" -ForegroundColor Cyan
    $rows | Sort-Object Org, Email | Format-Table -Property $script:AdminColumns -AutoSize | Out-Host
    Export-ReportCsv $rows 'AdminAudit' (Get-ScopeFileName $Scope)
}

function Show-AdminsWithout2FA([object[]]$Scope) {
    $rows = Get-AdminRows $Scope
    $list = @($rows | Where-Object { -not $_.TwoFactorAuthEnabled } | Sort-Object Org, Email)
    if (-not $list) { Write-Host 'Every administrator has two-factor authentication enabled.' -ForegroundColor Green; return }
    Write-Host "`nAdministrators WITHOUT two-factor authentication: $($list.Count) of $($rows.Count)" -ForegroundColor Yellow
    $list | Format-Table -Property $script:AdminColumns -AutoSize | Out-Host
    Export-ReportCsv $list 'AdminAudit-No2FA' (Get-ScopeFileName $Scope)
}

function Show-InactiveAdmins([object[]]$Scope) {
    $nText = Read-Host 'Inactive for more than how many days? [90]'
    $n = 90
    if (-not [string]::IsNullOrWhiteSpace($nText)) {
        $parsed = 0
        if ([int]::TryParse($nText.Trim(), [ref]$parsed) -and $parsed -ge 0) { $n = $parsed }
        else { Write-Host 'Not a valid number, using 90.' -ForegroundColor Yellow }
    }

    $rows = Get-AdminRows $Scope
    $list = foreach ($r in $rows) {
        $days = Get-DaysSinceActive $r.LastActive
        if ($null -eq $days -or $days -gt $n) {
            $daysLabel = if ($null -eq $days) { 'never' } else { $days }
            [pscustomobject]@{
                Org               = $r.Org
                Name              = $r.Name
                Email             = $r.Email
                OrgAccess         = $r.OrgAccess
                AccountStatus     = $r.AccountStatus
                LastActive        = $r.LastActive
                DaysSinceActive   = $daysLabel
                HasApiKey         = $r.HasApiKey
            }
        }
    }
    $list = @($list | Sort-Object Org, Email)
    if (-not $list) { Write-Host "No administrator inactive for more than $n day(s)." -ForegroundColor Green; return }
    Write-Host "`nAdministrators inactive for more than $n day(s): $($list.Count) of $($rows.Count)" -ForegroundColor Yellow
    $list | Format-Table Org, Name, Email, OrgAccess, AccountStatus, LastActive, DaysSinceActive, HasApiKey -AutoSize | Out-Host
    Export-ReportCsv $list 'AdminAudit-Inactive' (Get-ScopeFileName $Scope)
}

function Show-CrossOrgMatrix([object[]]$AllOrgs) {
    # Always uses every organization the key can see, so the matrix is complete.
    if ($AllOrgs.Count -lt 2) {
        Write-Host 'The cross-org matrix needs at least two organizations.' -ForegroundColor Yellow
        return
    }
    $rows     = Get-AdminRows $AllOrgs
    $orgNames = @($AllOrgs | ForEach-Object { $_.name })

    $byEmail = @{}
    foreach ($r in $rows) {
        $key = ([string]$r.Email).ToLowerInvariant()
        if (-not $byEmail.ContainsKey($key)) {
            $byEmail[$key] = @{ Email = $r.Email; Name = $r.Name; Cells = @{} }
        }
        $byEmail[$key].Cells[$r.Org] = $r.OrgAccess
    }

    $matrix = foreach ($k in ($byEmail.Keys | Sort-Object)) {
        $e       = $byEmail[$k]
        $present = @($orgNames | Where-Object { $e.Cells.ContainsKey($_) }).Count
        $obj = [ordered]@{ Email = $e.Email; Name = $e.Name }
        foreach ($on in $orgNames) {
            $obj[$on] = if ($e.Cells.ContainsKey($on)) { $e.Cells[$on] } else { '-' }
        }
        $obj['OrgsPresent'] = "$present of $($orgNames.Count)"
        $obj['Flag']        = if ($present -lt $orgNames.Count) { 'MISSING IN SOME ORGS' } else { '' }
        [pscustomobject]$obj
    }
    $matrix = @($matrix)

    $cols = @('Email', 'Name') + $orgNames + @('OrgsPresent', 'Flag')
    $flagged = @($matrix | Where-Object { $_.Flag })
    Write-Host "`nAdministrator emails: $($matrix.Count)   Present in only some orgs: $($flagged.Count)" -ForegroundColor Cyan
    $show = if ($flagged.Count) { $flagged } else { $matrix }
    $show | Sort-Object Flag -Descending | Format-Table -Property $cols -AutoSize | Out-Host
    if ($flagged.Count) {
        Write-Host 'Flagged = the email exists in some organizations but not in all of them. "-" means no access there.' -ForegroundColor Yellow
    } else {
        Write-Host 'Every administrator exists in all organizations.' -ForegroundColor Green
    }
    Export-ReportCsv $matrix 'AdminAudit-Matrix' 'AllOrgs'
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Admin Audit (read-only)'     -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$orgs = Connect-Meraki
if ($orgs.Count -eq 0) { Write-Host 'This key has no organizations.' -ForegroundColor Red; exit 1 }
$scope = Select-OrgScope $orgs

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    Write-Host "  Organization(s): $(Get-ScopeLabel $scope)"
    Write-Host '  [1] Admins per organization        (read-only)'
    Write-Host '  [2] Admins without 2FA             (read-only)'
    Write-Host '  [3] Inactive admins (N days)       (read-only)'
    Write-Host '  [4] Cross-org matrix (all orgs)    (read-only)'
    if ($orgs.Count -gt 1) { Write-Host '  [O] Change organization selection' }
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$'    { Show-AdminsPerOrg $scope }
            '^2$'    { Show-AdminsWithout2FA $scope }
            '^3$'    { Show-InactiveAdmins $scope }
            '^4$'    { Show-CrossOrgMatrix $orgs }
            '^[oO]$' { if ($orgs.Count -gt 1) { $scope = Select-OrgScope $orgs } }
            '^[qQ]$' { $script:Headers = $null; Write-Host 'Bye.'; return }
            default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $_" -ForegroundColor Red
    }
}
} finally { $script:Headers = $null }

#endregion
