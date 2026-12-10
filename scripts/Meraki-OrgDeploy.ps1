# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Justin Bulters
# https://github.com/JustinBulters/Meraki-API-Scripts

<#
.SYNOPSIS
    Interactive wizard that deploys a new Meraki organization with one configuration template per
    device type (MR / MS / MX, optional MG / MV / MT).

.DESCRIPTION
    Run the script and follow the menus:

      [1] Deployment wizard - asks every important question, step by step:
            1. Organization   - create a new organization, clone an existing one, or use an
                                existing (empty) organization
            2. Org settings   - admins, organization-wide SNMP, login security (2FA, password
                                expiry, idle timeout)
            3. Templates      - which device-type templates to create, name prefix, time zone
            4. MR template    - SSIDs, a NEW custom RF profile that becomes the INDOOR default
                                (optionally a second one for the OUTDOOR default), wireless settings.
                                The built-in "Basic Indoor" / "Basic Outdoor" profiles are never
                                touched: the default flag is moved to our own profile.
            5. MS template    - management VLAN, power, STP, 802.1X access policies, QoS rules
            6. MX template    - VLANs + DHCP, L3 outbound firewall, content filtering, site-to-site VPN
            7. Networks       - optionally create networks, bind them to the templates and claim
                                serials / order numbers
          Nothing is changed until all answers are collected. Then a full summary of what will be
          created is shown and has to be confirmed. During execution progress is shown, and at the
          end a change log CSV and an answers JSON are written to the current folder:
            OrgDeploy_<org>_<yyyyMMdd-HHmmss>.csv   (Timestamp, Org, Target, Item, OldValue, NewValue, Result)
            OrgDeploy_<org>_<yyyyMMdd-HHmmss>.json  (all answers, secrets replaced by ***)
      [2] Load answers   - pick a previous OrgDeploy_*.json; its answers become the defaults of the
                           wizard (secrets such as PSKs and RADIUS secrets must be typed again)
      [3] Organizations  - list the organizations this API key can access (read-only)
      [Q] Quit

    While answering: press Enter to accept the [default], type < to go back to the previous step
    and !q to abort. After every step you can also redo it.

    About templates: a Meraki configuration template holds settings for ALL product types. This
    script creates one template per device type (TPL-MR, TPL-MS, TPL-MX, ...) purely by convention,
    so wireless, switching and security settings can be managed separately. Because a network can
    be bound to only ONE template, the networks created in step 7 are one network per device type
    per site (for example "Amsterdam-MR" bound to TPL-MR and "Amsterdam-MX" bound to TPL-MX).

    About switch port configuration: inside a template switch settings are per switch MODEL
    ("switch profiles"). Those profiles appear once a switch model is added to the template in
    Dashboard, so port configuration is done later via the switch profiles, not by this script.

    The API key must belong to an admin with full organization access. Creating an organization
    through the API is not allowed for every account (licensing / MSP); if it fails the error is
    explained and you can create the organization in Dashboard and re-run with "existing".

    The API key is asked interactively every time it runs and is never stored on disk.
    Works on Windows PowerShell 5.1 and PowerShell 7+.

    Faster: the organization's networks / configTemplates lists are cached for the session (refreshed
    after a create), and VLANs / SSIDs are read once per template as a list instead of one GET per item.

.EXAMPLE
    .\Meraki-OrgDeploy.ps1
#>

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol       = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
[Net.ServicePointManager]::DefaultConnectionLimit = 32     # 5.1 default is 2 per host
[Net.ServicePointManager]::Expect100Continue      = $false

$script:BaseUrl = 'https://api.meraki.com/api/v1'
$script:Headers = $null
$script:Cache   = @{}                  # session cache: "networks|<org>", "templates|<org>", "vlans|<net>", "ssids|<net>"

$script:Orgs     = @()                # organizations this API key can access
$script:A         = [ordered]@{}       # answers of this run (never contains secrets)
$script:Loaded    = $null              # answers loaded from a previous OrgDeploy JSON (defaults)
$script:Secrets   = @{}                # PSKs / RADIUS secrets / SNMP passwords, in memory only
$script:Ctx       = @{}                # ids created during execution ('org', 'tpl:MR', 'rf:Indoor', 'net:<name>')
$script:OrgName   = ''
$script:RunStamp  = ''
$script:Followups = @()
$script:Mask      = '***'

$script:TypeInfo = [ordered]@{
    MR = [pscustomobject]@{ Type = 'MR'; Label = 'MR - wireless (access points)';     ProductType = 'wireless' }
    MS = [pscustomobject]@{ Type = 'MS'; Label = 'MS - switches';                     ProductType = 'switch' }
    MX = [pscustomobject]@{ Type = 'MX'; Label = 'MX - security appliance / SD-WAN';  ProductType = 'appliance' }
    MG = [pscustomobject]@{ Type = 'MG'; Label = 'MG - cellular gateway (optional)';  ProductType = 'cellularGateway' }
    MV = [pscustomobject]@{ Type = 'MV'; Label = 'MV - cameras (optional)';           ProductType = 'camera' }
    MT = [pscustomobject]@{ Type = 'MT'; Label = 'MT - sensors (optional)';           ProductType = 'sensor' }
}

$script:TimeZones = @(
    'Europe/Amsterdam', 'Europe/Brussels', 'Europe/Luxembourg', 'Europe/Berlin', 'Europe/Paris', 'Europe/London',
    'Europe/Dublin', 'Europe/Madrid', 'Europe/Lisbon', 'Europe/Rome', 'Europe/Zurich', 'Europe/Vienna',
    'Europe/Copenhagen', 'Europe/Oslo', 'Europe/Stockholm', 'Europe/Helsinki', 'Europe/Warsaw', 'Europe/Prague',
    'Europe/Budapest', 'Europe/Athens', 'Europe/Bucharest', 'Europe/Istanbul', 'Europe/Kiev', 'Europe/Moscow',
    'America/New_York', 'America/Chicago', 'America/Denver', 'America/Phoenix', 'America/Los_Angeles',
    'America/Toronto', 'America/Vancouver', 'America/Mexico_City', 'America/Sao_Paulo', 'America/Bogota',
    'Asia/Dubai', 'Asia/Kolkata', 'Asia/Singapore', 'Asia/Hong_Kong', 'Asia/Shanghai', 'Asia/Tokyo',
    'Asia/Seoul', 'Australia/Sydney', 'Australia/Perth', 'Pacific/Auckland', 'Africa/Johannesburg',
    'Africa/Cairo', 'UTC', 'Etc/UTC'
)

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

#region ================= Wizard input helpers =================

# Navigation: answers "<" (back) and "!q" (abort) are turned into exceptions that the step runner handles.
function Invoke-WizardNav([string]$Text) {
    if ($Text -eq '<')               { throw 'WIZARD-BACK' }
    if ($Text -match '^!q(uit)?$')   { throw 'WIZARD-ABORT' }
}

function Read-Answer {
    # Free text with a [default]. Enter = default. With -AllowEmpty, "-" (or Enter without default) = empty.
    param([string]$Prompt, [object]$Default, [scriptblock]$Validate, [string]$Hint = 'Invalid value.', [switch]$AllowEmpty)
    while ($true) {
        $raHasDefault = ($null -ne $Default -and "$Default" -ne '')
        $raShow = if ($raHasDefault) { " [$Default]" } else { '' }
        $raRaw = "$(Read-Host "$Prompt$raShow")".Trim()
        Invoke-WizardNav $raRaw
        if ($raRaw -eq '') {
            if ($raHasDefault)    { $raRaw = "$Default" }
            elseif ($AllowEmpty)  { return '' }
            else { Write-Host 'A value is required.' -ForegroundColor Yellow; continue }
        } elseif ($AllowEmpty -and $raRaw -eq '-') {
            return ''
        }
        if ($Validate -and -not (& $Validate $raRaw)) { Write-Host $Hint -ForegroundColor Yellow; continue }
        return $raRaw
    }
}

function Read-Bool([string]$Question, [bool]$Default = $false) {
    # Like Read-YesNo, but supports < (back) and !q (abort) and insists on y/n.
    $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
    while ($true) {
        $a = "$(Read-Host "$Question $hint")".Trim()
        Invoke-WizardNav $a
        if ($a -eq '')           { return $Default }
        if ($a -match '^[yYjJ]') { return $true }
        if ($a -match '^[nN]')   { return $false }
        Write-Host 'Please answer y or n.' -ForegroundColor Yellow
    }
}

function Read-Int {
    param([string]$Prompt, [object]$Default, [int]$Min = 0, [int]$Max = 2147483647, [int[]]$Allowed, [switch]$AllowEmpty)
    $riHint = if ($Allowed) { "Allowed: $($Allowed -join ', ')" } else { "Enter a whole number from $Min to $Max." }
    if ($AllowEmpty) { $riHint += ' ("-" = none)' }
    $riValue = Read-Answer -Prompt $Prompt -Default $Default -AllowEmpty:$AllowEmpty -Hint $riHint -Validate {
        param($x)
        $n = 0
        if (-not [int]::TryParse($x, [ref]$n)) { return $false }
        if ($n -lt $Min -or $n -gt $Max) { return $false }
        if ($Allowed -and $Allowed -notcontains $n) { return $false }
        return $true
    }
    if ($riValue -eq '') { return $null }
    return [int]$riValue
}

function Resolve-Choice([string]$Value, [string[]]$Options, [bool]$Numbers = $true) {
    $n = 0
    if ($Numbers -and [int]::TryParse($Value, [ref]$n) -and $n -ge 1 -and $n -le $Options.Count) { return $Options[$n - 1] }
    foreach ($o in $Options) { if ($o -ieq $Value) { return $o } }
    return $null
}

function Read-Choice {
    # Pick one value. Numbered list (1..n or the value itself), or with -ValuesOnly a compact "a / b / c" list.
    param([string]$Prompt, [string[]]$Options, [object]$Default, [string[]]$Labels, [switch]$ValuesOnly)
    $rcNumbers = -not $ValuesOnly
    if ($ValuesOnly) {
        $Prompt = "$Prompt ($($Options -join ' / '))"
    } else {
        for ($i = 0; $i -lt $Options.Count; $i++) {
            $text = if ($Labels -and $Labels.Count -gt $i) { $Labels[$i] } else { $Options[$i] }
            Write-Host ("    {0}) {1}" -f ($i + 1), $text)
        }
    }
    if ($null -ne $Default -and $null -eq (Resolve-Choice "$Default" $Options $false)) { $Default = $null }
    $rcValue = Read-Answer -Prompt $Prompt -Default $Default -Hint "Choose one of: $($Options -join ', ')" -Validate {
        param($x) $null -ne (Resolve-Choice $x $Options $rcNumbers)
    }
    return (Resolve-Choice $rcValue $Options $rcNumbers)
}

function Read-List {
    # Comma separated list. Outputs the items (wrap the call in @()). Outputs nothing when empty.
    param([string]$Prompt, [object[]]$Default, [scriptblock]$ItemValidate, [string]$Hint = 'Invalid entry.', [switch]$AllowEmpty, [switch]$Upper)
    $rlDefault = if ($Default) { (@($Default) -join ',') } else { $null }
    $rlValue = Read-Answer -Prompt $Prompt -Default $rlDefault -AllowEmpty:$AllowEmpty -Hint $Hint -Validate {
        param($x)
        $parts = @($x -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($parts.Count -eq 0) { return $false }
        if ($ItemValidate) { foreach ($part in $parts) { if (-not (& $ItemValidate $part)) { return $false } } }
        return $true
    }
    if ($rlValue -eq '') { return }
    $rlItems = @($rlValue -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($Upper) { $rlItems = @($rlItems | ForEach-Object { $_.ToUpper() }) }
    return $rlItems
}

function ConvertFrom-SecureText($Secure) {
    if ($null -eq $Secure) { return '' }
    return (New-Object System.Net.NetworkCredential('', $Secure)).Password
}

function Read-SecretInto([string]$Key, [string]$Prompt, [int]$MinLength = 1, [int]$MaxLength = 0) {
    # Secure input, typed twice. Stored in $script:Secrets only (never in answers, logs or files).
    $have = $script:Secrets.ContainsKey($Key)
    while ($true) {
        $p  = if ($have) { "$Prompt (Enter = keep the one typed earlier)" } else { $Prompt }
        $s1 = ConvertFrom-SecureText (Read-Host -Prompt $p -AsSecureString)
        if ($have -and $s1 -eq '') { return }
        if ($s1.Length -lt $MinLength) { Write-Host "Must be at least $MinLength character(s)." -ForegroundColor Yellow; continue }
        if ($MaxLength -gt 0 -and $s1.Length -gt $MaxLength) { Write-Host "Must be at most $MaxLength characters." -ForegroundColor Yellow; continue }
        $s2 = ConvertFrom-SecureText (Read-Host -Prompt '  Type it again to confirm' -AsSecureString)
        if ($s1 -cne $s2) { Write-Host 'The two entries do not match.' -ForegroundColor Yellow; continue }
        $script:Secrets[$Key] = $s1
        return
    }
}

function Get-Secret([string]$Key) {
    if (-not $script:Secrets.ContainsKey($Key)) { throw "Secret '$Key' was not entered." }
    return $script:Secrets[$Key]
}

function Read-ItemList {
    # Generic loop "add another X?". Previous items (from loaded/earlier answers) are offered one by one
    # as defaults. $ReadItem = { param($prev, $current) ... returns one item }.
    param([string]$What, [object[]]$Previous, [scriptblock]$ReadItem, [scriptblock]$Describe,
          [int]$Max = 100, [bool]$AddFirstDefault = $false, [int]$MinCount = 0)
    $rilList = New-Object System.Collections.ArrayList
    $rilPrev = @($Previous | Where-Object { $null -ne $_ })
    if ($rilPrev.Count -gt 0) {
        Write-Host "Previous answers contain $($rilPrev.Count) $What(s):" -ForegroundColor DarkGray
        foreach ($rilP in $rilPrev) { Write-Host "  - $(& $Describe $rilP)" -ForegroundColor DarkGray }
        if (Read-Bool "Go through them one by one (Enter keeps each value)?" $true) {
            foreach ($rilP in $rilPrev) {
                if ($rilList.Count -ge $Max) { break }
                if (Read-Bool "Keep $What '$(& $Describe $rilP)'?" $true) {
                    Write-Host "-- $What $($rilList.Count + 1) --" -ForegroundColor Cyan
                    [void]$rilList.Add((& $ReadItem $rilP @($rilList)))
                }
            }
        }
    }
    while ($rilList.Count -lt $Max) {
        if ($rilList.Count -lt $MinCount) {
            Write-Host "At least $MinCount $What(s) needed." -ForegroundColor DarkGray
        } else {
            $q = if ($rilList.Count -eq 0) { "Add a $What?" } else { "Add another $What? ($($rilList.Count) so far)" }
            if (-not (Read-Bool $q ($rilList.Count -eq 0 -and $AddFirstDefault))) { break }
        }
        Write-Host "-- $What $($rilList.Count + 1) --" -ForegroundColor Cyan
        [void]$rilList.Add((& $ReadItem $null @($rilList)))
    }
    return @($rilList)
}

function Get-PathValue($Obj, [string]$Path) {
    # Reads "A.B.C" from nested hashtables / PSCustomObjects. Returns $null when missing.
    foreach ($seg in ($Path -split '\.')) {
        if ($null -eq $Obj) { return $null }
        if ($Obj -is [System.Collections.IDictionary]) {
            if ($Obj.Contains($seg)) { $Obj = $Obj[$seg] } else { return $null }
        } else {
            $prop = $Obj.PSObject.Properties[$seg]
            if ($prop) { $Obj = $prop.Value } else { return $null }
        }
    }
    return $Obj
}

function Get-Prev([string]$Path, $Fallback = $null) {
    # Default for a question: this run's earlier answer, else the loaded JSON, else the fallback.
    foreach ($src in @($script:A, $script:Loaded)) {
        $v = Get-PathValue $src $Path
        if ($null -ne $v) { return $v }
    }
    return $Fallback
}

function Get-Or($Value, $Fallback) {
    if ($null -ne $Value -and "$Value" -ne '') { return $Value }
    return $Fallback
}

function Get-PrevList([string]$Path) {
    $v = Get-Prev $Path
    if ($null -ne $v) { $v }
}

function Test-TemplateSelected([string]$Type) {
    return (@(Get-PathValue $script:A 'Templates.Types') -contains $Type)
}

function Show-StepAnswers($Answers) {
    Write-Host "`nAnswers of this step (secrets shown as $script:Mask):" -ForegroundColor DarkGray
    Write-Host ($Answers | ConvertTo-Json -Depth 8) -ForegroundColor DarkGray
}

#endregion

#region ================= Validation helpers =================

function Test-IPv4([string]$Ip) {
    if ($Ip -notmatch '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') { return $false }
    foreach ($i in 1..4) { if ([int]$Matches[$i] -gt 255) { return $false } }
    return $true
}

function ConvertTo-IpNumber([string]$Ip) {
    $p = $Ip.Split('.')
    return ([int64]$p[0] * 16777216) + ([int64]$p[1] * 65536) + ([int64]$p[2] * 256) + [int64]$p[3]
}

function Get-PrefixMask([int]$Prefix) {
    return [int64]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $Prefix))
}

function Test-Cidr([string]$Cidr, [switch]$NetworkAddress) {
    if ($Cidr -notmatch '^([\d.]+)/(\d{1,2})$') { return $false }
    $ip = $Matches[1]; $len = [int]$Matches[2]
    if ($len -gt 32 -or -not (Test-IPv4 $ip)) { return $false }
    if ($NetworkAddress) {
        $n = ConvertTo-IpNumber $ip
        if (($n -band (Get-PrefixMask $len)) -ne $n) { return $false }
    }
    return $true
}

function Test-IpInSubnet([string]$Ip, [string]$Cidr) {
    # True when $Ip is a usable host address inside $Cidr (not the network or broadcast address).
    if (-not (Test-IPv4 $Ip) -or -not (Test-Cidr $Cidr)) { return $false }
    $net, $len = $Cidr.Split('/')
    $len  = [int]$len
    $mask = Get-PrefixMask $len
    $n    = ConvertTo-IpNumber $Ip
    $base = (ConvertTo-IpNumber $net) -band $mask
    if (($n -band $mask) -ne $base) { return $false }
    if ($len -le 30) {
        $bcast = $base + [int64][math]::Pow(2, 32 - $len) - 1
        if ($n -eq $base -or $n -eq $bcast) { return $false }
    }
    return $true
}

function Test-HostName([string]$Name) {
    if (Test-IPv4 $Name) { return $true }
    return $Name -match '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$'
}

function Test-IpOrCidrList([string]$Value, [switch]$AllowFqdn) {
    if ($Value -ieq 'any') { return $true }
    foreach ($part in ($Value -split ',')) {
        $part = $part.Trim()
        if (Test-IPv4 $part) { continue }
        if (Test-Cidr $part) { continue }
        if ($AllowFqdn -and (Test-HostName $part)) { continue }
        return $false
    }
    return $true
}

function Test-PortList([string]$Value) {
    if ($Value -ieq 'any') { return $true }
    foreach ($part in ($Value -split ',')) {
        $part = $part.Trim()
        if ($part -notmatch '^(\d{1,5})(-(\d{1,5}))?$') { return $false }
        if ([int]$Matches[1] -lt 1 -or [int]$Matches[1] -gt 65535) { return $false }
        if ($Matches[3] -and ([int]$Matches[3] -gt 65535 -or [int]$Matches[3] -lt [int]$Matches[1])) { return $false }
    }
    return $true
}

function Test-Serial([string]$Serial) {
    return $Serial.ToUpper() -match '^[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}$'
}

function Get-SafeName([string]$Name) {
    $s = ($Name -replace '[^A-Za-z0-9_-]', '_').Trim('_')
    if (-not $s) { $s = 'org' }
    return $s
}

#endregion

#region ================= Step 0: load previous answers =================

function Import-PreviousAnswers {
    $files = @(Get-ChildItem -Path (Get-Location) -Filter 'OrgDeploy_*.json' -File -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending)
    $items = @($files | ForEach-Object { [pscustomobject]@{ Name = $_.Name; Path = $_.FullName; Time = $_.LastWriteTime } })
    $items += [pscustomobject]@{ Name = 'Enter a path manually'; Path = $null; Time = $null }
    $pick = Select-FromMenu -Items $items -Title 'Load answers from a previous OrgDeploy JSON' -AllowBack -Label {
        param($f) if ($f.Time) { "{0}  ({1:yyyy-MM-dd HH:mm})" -f $f.Name, $f.Time } else { $f.Name }
    }
    if (-not $pick) { return $false }
    $path = $pick.Path
    if (-not $path) {
        $path = (Read-Host 'Full path of the JSON file').Trim().Trim('"')
    }
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { Write-Host 'File not found.' -ForegroundColor Red; return $false }
    try {
        $data = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    } catch {
        Write-Host "Could not read JSON: $_" -ForegroundColor Red; return $false
    }
    if (-not $data.PSObject.Properties['Org'] -or $data.Script -ne 'Meraki-OrgDeploy') {
        Write-Host 'This is not an OrgDeploy answers file.' -ForegroundColor Red; return $false
    }
    $script:Loaded = $data
    $script:A      = [ordered]@{}
    Write-Host "Loaded answers from $path (saved $($data.SavedAt))." -ForegroundColor Green
    Write-Host 'They are used as defaults; secrets (PSKs, RADIUS secrets, SNMP passwords) must be typed again.' -ForegroundColor DarkGray
    return $true
}

#endregion

#region ================= Step 1: organization =================

function Read-StepOrganization {
    Write-Host 'The API key must belong to an admin with FULL organization access.' -ForegroundColor DarkGray
    Write-Host 'Creating an organization via the API is not allowed for every account (licensing / MSP);' -ForegroundColor DarkGray
    Write-Host 'if that fails, create it in Dashboard and re-run this wizard with "existing".' -ForegroundColor DarkGray

    $ans = [ordered]@{ Mode = $null; Name = $null; SourceId = $null; SourceName = $null; ExistingId = $null }
    $ans.Mode = Read-Choice -Prompt 'Organization' -Options @('new', 'clone', 'existing') -Default (Get-Prev 'Org.Mode' 'new') -Labels @(
        'new      - create a new, empty organization (POST /organizations)',
        'clone    - clone an existing organization (copies its settings, networks and templates)',
        'existing - use an existing, preferably empty organization')

    switch ($ans.Mode) {
        'new' {
            $ans.Name = Read-Answer -Prompt 'Name of the new organization' -Default (Get-Prev 'Org.Name') `
                -Validate { param($x) $x.Length -le 255 } -Hint 'Max 255 characters.'
            if ($script:Orgs | Where-Object { $_.name -eq $ans.Name }) {
                Write-Host "Note: you already have access to an organization named '$($ans.Name)'." -ForegroundColor Yellow
            }
        }
        'clone' {
            if (-not $script:Orgs) { Write-Host 'This API key has no organizations to clone.' -ForegroundColor Yellow; throw 'WIZARD-REDO' }
            $prevSrc = Get-Prev 'Org.SourceName'
            if ($prevSrc) { Write-Host "Previously: $prevSrc" -ForegroundColor DarkGray }
            $src = Select-FromMenu -Items $script:Orgs -Title 'Organization to clone' -Label { param($o) "$($o.name)  ($($o.id))" } -AllowBack
            if (-not $src) { throw 'WIZARD-BACK' }
            $ans.SourceId   = $src.id
            $ans.SourceName = $src.name
            $ans.Name = Read-Answer -Prompt 'Name of the new (cloned) organization' -Default (Get-Prev 'Org.Name' "$($src.name) - copy")
            Write-Host 'Note: a clone already contains the source networks/templates. Templates with the same name as the ones' -ForegroundColor DarkGray
            Write-Host 'this wizard creates are re-used, not duplicated.' -ForegroundColor DarkGray
        }
        'existing' {
            if (-not $script:Orgs) { Write-Host 'This API key has no organizations.' -ForegroundColor Yellow; throw 'WIZARD-REDO' }
            $prevName = Get-Prev 'Org.Name'
            if ($prevName) { Write-Host "Previously: $prevName" -ForegroundColor DarkGray }
            $org = Select-FromMenu -Items $script:Orgs -Title 'Existing organization' -Label { param($o) "$($o.name)  ($($o.id))" } -AllowBack
            if (-not $org) { throw 'WIZARD-BACK' }
            $nets = @(); $tpls = @()
            try {
                $ck = "networks|$($org.id)"
                if (-not $script:Cache.ContainsKey($ck)) { $script:Cache[$ck] = @(Invoke-Meraki -Path "/organizations/$($org.id)/networks?perPage=1000" -AllPages) }
                $nets = @($script:Cache[$ck])
                $ck = "templates|$($org.id)"
                if (-not $script:Cache.ContainsKey($ck)) { $script:Cache[$ck] = @(Invoke-Meraki -Path "/organizations/$($org.id)/configTemplates") }
                $tpls = @($script:Cache[$ck])
            } catch { Write-Warning "Could not read the organization contents: $_" }
            if ($nets.Count -or $tpls.Count) {
                Write-Host "'$($org.name)' is not empty: $($nets.Count) network(s), $($tpls.Count) template(s)." -ForegroundColor Yellow
                if (-not (Read-Bool 'Use it anyway (existing items are not changed, same-named templates are re-used)?' $false)) {
                    throw 'WIZARD-REDO'
                }
            } else {
                Write-Host "'$($org.name)' is empty." -ForegroundColor Green
            }
            $ans.ExistingId = $org.id
            $ans.Name       = $org.name
        }
    }
    Show-StepAnswers $ans
    $script:A['Org'] = $ans
}

#endregion

#region ================= Step 2: organization settings =================

function Read-Admin($Prev, [object[]]$Current) {
    $taken = @($Current | ForEach-Object { $_.Email })
    $a = [ordered]@{}
    $a.Name  = Read-Answer -Prompt '  Admin name' -Default (Get-PathValue $Prev 'Name')
    $a.Email = Read-Answer -Prompt '  Admin e-mail' -Default (Get-PathValue $Prev 'Email') -Hint 'Enter a valid, unique e-mail address.' `
        -Validate { param($x) $x -match '^[^@\s]+@[^@\s]+\.[^@\s]+$' -and $taken -notcontains $x }
    $a.OrgAccess = Read-Choice -Prompt '  Organization access' -Options @('full', 'read-only') -ValuesOnly `
        -Default (Get-Or (Get-PathValue $Prev 'OrgAccess') 'full')
    return $a
}

function Read-StepOrgSettings {
    $ans = [ordered]@{ Admins = @(); Snmp = $null; LoginSecurity = $null }

    # ---- Admins ----
    Write-Host 'Admins (POST /organizations/{id}/admins). Meraki e-mails each new admin an invitation.' -ForegroundColor Cyan
    Write-Host 'The admin who owns this API key is already an admin of a new organization.' -ForegroundColor DarkGray
    $ans.Admins = @(Read-ItemList -What 'admin' -Previous @(Get-PrevList 'OrgSettings.Admins') `
        -ReadItem { param($p, $c) Read-Admin $p $c } `
        -Describe { param($x) "$($x.Name) <$($x.Email)> $($x.OrgAccess)" })

    # ---- SNMP ----
    Write-Host "`nOrganization-wide SNMP (PUT /organizations/{id}/snmp)" -ForegroundColor Cyan
    $snmp = [ordered]@{ Configure = $false }
    $snmp.Configure = Read-Bool 'Configure organization-wide SNMP?' ([bool](Get-Prev 'OrgSettings.Snmp.Configure' $false))
    if ($snmp.Configure) {
        Write-Host 'Note: the SNMP v2c community string is generated by Meraki and shown in Dashboard.' -ForegroundColor DarkGray
        $snmp.V2c = Read-Bool 'Enable SNMP v2c?' ([bool](Get-Prev 'OrgSettings.Snmp.V2c' $false))
        $snmp.V3  = Read-Bool 'Enable SNMP v3?'  ([bool](Get-Prev 'OrgSettings.Snmp.V3' $true))
        if ($snmp.V3) {
            $snmp.AuthMode = Read-Choice -Prompt 'SNMP v3 authentication' -Options @('SHA', 'SHA256', 'SHA384', 'SHA512', 'MD5') `
                -Default (Get-Prev 'OrgSettings.Snmp.AuthMode' 'SHA') -ValuesOnly
            Read-SecretInto -Key 'SNMP.AuthPass' -Prompt 'SNMP v3 authentication password (min 8)' -MinLength 8
            $snmp.AuthPass = $script:Mask
            $snmp.PrivMode = Read-Choice -Prompt 'SNMP v3 privacy' -Options @('AES128', 'DES') `
                -Default (Get-Prev 'OrgSettings.Snmp.PrivMode' 'AES128') -ValuesOnly
            Read-SecretInto -Key 'SNMP.PrivPass' -Prompt 'SNMP v3 privacy password (min 8)' -MinLength 8
            $snmp.PrivPass = $script:Mask
        }
        $snmp.PeerIps = @(Read-List -Prompt 'IPv4 addresses allowed to poll SNMP (comma separated, "-" = none)' `
            -Default @(Get-PrevList 'OrgSettings.Snmp.PeerIps') -AllowEmpty -ItemValidate { param($x) Test-IPv4 $x } `
            -Hint 'Enter IPv4 addresses separated by commas.')
    }
    $ans.Snmp = $snmp

    # ---- Login security ----
    Write-Host "`nLogin security (PUT /organizations/{id}/loginSecurity)" -ForegroundColor Cyan
    $ls = [ordered]@{ Configure = $false }
    $ls.Configure = Read-Bool 'Configure login security?' ([bool](Get-Prev 'OrgSettings.LoginSecurity.Configure' $true))
    if ($ls.Configure) {
        $ls.EnforceTwoFactor = Read-Bool 'Enforce two-factor authentication for all admins?' ([bool](Get-Prev 'OrgSettings.LoginSecurity.EnforceTwoFactor' $true))
        $ls.PasswordExpiration = Read-Bool 'Force password changes after a number of days?' ([bool](Get-Prev 'OrgSettings.LoginSecurity.PasswordExpiration' $false))
        if ($ls.PasswordExpiration) {
            $ls.PasswordExpirationDays = Read-Int -Prompt 'Days before a password must be changed' -Default (Get-Prev 'OrgSettings.LoginSecurity.PasswordExpirationDays' 90) -Min 1 -Max 365
        }
        $ls.IdleTimeout = Read-Bool 'Log out idle admins?' ([bool](Get-Prev 'OrgSettings.LoginSecurity.IdleTimeout' $true))
        if ($ls.IdleTimeout) {
            $ls.IdleTimeoutMinutes = Read-Int -Prompt 'Idle minutes before logout' -Default (Get-Prev 'OrgSettings.LoginSecurity.IdleTimeoutMinutes' 30) -Min 1 -Max 1440
        }
    }
    $ans.LoginSecurity = $ls

    Show-StepAnswers $ans
    $script:A['OrgSettings'] = $ans
}

#endregion

#region ================= Step 3: templates =================

function Read-StepTemplates {
    Write-Host 'A Meraki configuration template holds settings for all product types. This wizard creates one' -ForegroundColor DarkGray
    Write-Host 'template per device type purely by convention (wireless, switching, security managed separately).' -ForegroundColor DarkGray
    $ans = [ordered]@{ Types = @(); Prefix = ''; Names = [ordered]@{}; TimeZone = $null }

    $prevTypes = @(Get-PrevList 'Templates.Types')
    if ($prevTypes) { Write-Host "Previously selected: $($prevTypes -join ', ')" -ForegroundColor DarkGray }
    $sel = Select-MultipleFromMenu -Items @($script:TypeInfo.Values) -Title 'Which device-type templates do you want to create?' -Label { param($t) $t.Label }
    if (-not $sel) { throw 'WIZARD-BACK' }
    $ans.Types = @($sel | ForEach-Object { $_.Type })

    $ans.Prefix = Read-Answer -Prompt 'Optional name prefix, e.g. a customer code ("-" = none)' -Default (Get-Prev 'Templates.Prefix') -AllowEmpty `
        -Validate { param($x) $x -match '^[A-Za-z0-9 _.-]{1,30}$' } -Hint 'Max 30 characters: letters, digits, space, _ . -'
    $prevPrefix = Get-Prev 'Templates.Prefix' ''
    $lead = if ($ans.Prefix) { "$($ans.Prefix)-" } else { '' }
    foreach ($t in $ans.Types) {
        $def = "{0}TPL-{1}" -f $lead, $t
        $prevName = Get-Prev "Templates.Names.$t"
        if ($prevName -and $prevPrefix -eq $ans.Prefix) { $def = $prevName }
        $taken = @($ans.Names.Values)
        $ans.Names[$t] = Read-Answer -Prompt "Name of the $t template" -Default $def -Hint 'Names must be unique.' `
            -Validate { param($x) $taken -notcontains $x -and $x.Length -le 255 }
    }

    while ($true) {
        $tz = Read-Answer -Prompt 'Time zone of the templates (IANA name)' -Default (Get-Prev 'Templates.TimeZone' 'Europe/Amsterdam') `
            -Validate { param($x) $x -match '^[A-Za-z_]+(/[A-Za-z0-9_+-]+){0,2}$' } -Hint 'Use an IANA name such as Europe/Amsterdam.'
        $known = $script:TimeZones | Where-Object { $_ -ieq $tz } | Select-Object -First 1
        if ($known) { $ans.TimeZone = $known; break }
        if (Read-Bool "'$tz' is not in the built-in list. Use it anyway?" $false) { $ans.TimeZone = $tz; break }
    }

    Show-StepAnswers $ans
    $script:A['Templates'] = $ans
}

#endregion

#region ================= Step 4: MR template =================

function Read-RadiusServer([string]$KeyPrefix, $Prev, [int]$DefaultPort) {
    $r = [ordered]@{}
    $r.Host = Read-Answer -Prompt '  RADIUS server IP or FQDN' -Default (Get-PathValue $Prev 'Host') `
        -Validate { param($x) Test-HostName $x } -Hint 'Enter an IPv4 address or a host name.'
    $port = Get-PathValue $Prev 'Port'
    if ($null -eq $port) { $port = $DefaultPort }
    $r.Port = Read-Int -Prompt '  RADIUS port' -Default $port -Min 1 -Max 65535
    Read-SecretInto -Key "$KeyPrefix.RADIUS.$($r.Host):$($r.Port)" -Prompt "  Shared secret for $($r.Host)"
    $r.Secret = $script:Mask
    return $r
}

function Read-Ssid($Prev, [object[]]$Current) {
    $taken = @($Current | ForEach-Object { $_.Name })
    $s = [ordered]@{}
    $s.Name = Read-Answer -Prompt '  SSID name' -Default (Get-PathValue $Prev 'Name') -Hint '1-32 characters, unique.' `
        -Validate { param($x) $x.Length -le 32 -and $taken -notcontains $x }
    $s.AuthMode = Read-Choice -Prompt '  Authentication' -Options @('psk', '8021x-radius', 'open') `
        -Default (Get-Or (Get-PathValue $Prev 'AuthMode') 'psk') -Labels @(
            'psk           - pre-shared key (WPA2/WPA3 personal)',
            '8021x-radius  - WPA2/WPA3 enterprise with your RADIUS servers',
            'open          - no encryption')
    $s.RadiusServers = @()
    if ($s.AuthMode -ne 'open') {
        $wpaDefault = Get-PathValue $Prev 'WpaEncryptionMode'
        if (-not $wpaDefault) { $wpaDefault = 'WPA2 only' }
        $s.WpaEncryptionMode = Read-Choice -Prompt '  WPA encryption mode' -Default $wpaDefault `
            -Options @('WPA2 only', 'WPA3 Transition Mode', 'WPA3 only', 'WPA1 and WPA2')
    }
    if ($s.AuthMode -eq 'psk') {
        Read-SecretInto -Key "SSID.$($s.Name).PSK" -Prompt '  Pre-shared key (8-63 characters)' -MinLength 8 -MaxLength 63
        $s.Psk = $script:Mask
    }
    if ($s.AuthMode -eq '8021x-radius') {
        $keyPrefix = "SSID.$($s.Name)"
        $s.RadiusServers = @(Read-ItemList -What 'RADIUS server' -Previous @(Get-PathValue $Prev 'RadiusServers') -MinCount 1 -Max 3 `
            -ReadItem { param($p, $c) Read-RadiusServer $keyPrefix $p 1812 } `
            -Describe { param($x) "$($x.Host):$($x.Port)" })
    }
    $s.IpAssignmentMode = Read-Choice -Prompt '  Client IP assignment' -Options @('Bridge mode', 'NAT mode') `
        -Default (Get-Or (Get-PathValue $Prev 'IpAssignmentMode') 'Bridge mode') -Labels @(
            'Bridge mode - clients get an IP from your LAN / VLAN',
            'NAT mode    - Meraki DHCP, clients isolated behind the AP')
    $s.VlanTagging = $false
    if ($s.IpAssignmentMode -eq 'Bridge mode') {
        $tagDefault = Get-PathValue $Prev 'VlanTagging'
        if ($null -eq $tagDefault) { $tagDefault = $true }
        $s.VlanTagging = Read-Bool '  Tag the client traffic with a VLAN?' ([bool]$tagDefault)
        if ($s.VlanTagging) {
            $s.VlanId = Read-Int -Prompt '  VLAN ID' -Default (Get-PathValue $Prev 'VlanId') -Min 1 -Max 4094
        }
    }
    $bsDefault = Get-PathValue $Prev 'BandSelection'
    if (-not $bsDefault) { $bsDefault = 'Dual band operation with Band Steering' }
    $s.BandSelection = Read-Choice -Prompt '  Band selection' -Default $bsDefault `
        -Options @('Dual band operation with Band Steering', 'Dual band operation', '5 GHz band only')
    $visDefault = Get-PathValue $Prev 'Visible'
    if ($null -eq $visDefault) { $visDefault = $true }
    $s.Visible = Read-Bool '  Broadcast (visible) SSID?' ([bool]$visDefault)
    return $s
}

function Read-RfProfile([string]$Kind, [string]$PrevPath, [string]$DefaultName, $Base) {
    # Questions for one custom RF profile. Defaults: previous answers, then $Base (e.g. the indoor profile).
    function Get-RfDefault([string]$Key, $Fallback) {
        $v = Get-Prev "$PrevPath.$Key"
        if ($null -ne $v) { return $v }
        $v = Get-PathValue $Base $Key
        if ($null -ne $v) { return $v }
        return $Fallback
    }
    $rf = [ordered]@{}
    $rf.Name = Read-Answer -Prompt "  $Kind RF profile name" -Default (Get-Prev "$PrevPath.Name" $DefaultName) `
        -Validate { param($x) $x -notmatch '^Basic (Indoor|Outdoor)' -and $x.Length -le 255 } -Hint 'Use your own name (not "Basic Indoor/Outdoor").'
    $rf.BandSelectionType = Read-Choice -Prompt '  Band selection type' -Options @('ap', 'ssid') -Default (Get-RfDefault 'BandSelectionType' 'ap') -Labels @(
        'ap   - the same band settings for all SSIDs on the AP',
        'ssid - band settings per SSID (configure them per SSID in Dashboard)')
    $rf.Bands = @(Read-List -Prompt '  Bands enabled (2.4, 5, 6)' -Default @(Get-RfDefault 'Bands' @('2.4', '5')) `
        -ItemValidate { param($x) @('2.4', '5', '6') -contains $x } -Hint 'Use 2.4, 5 and/or 6, comma separated.' |
        Sort-Object -Unique)
    if ($rf.Bands -contains '6') {
        Write-Host '  Note: 6 GHz is only used where the country allows it and the AP supports it.' -ForegroundColor DarkGray
    }
    $rf.BandSteering = $false
    if ($rf.BandSelectionType -eq 'ap' -and $rf.Bands.Count -gt 1) {
        $rf.BandSteering = Read-Bool '  Band steering?' ([bool](Get-RfDefault 'BandSteering' $true))
    }
    $rf.ClientBalancing = Read-Bool '  Client balancing?' ([bool](Get-RfDefault 'ClientBalancing' $true))

    if ($rf.Bands -contains '2.4') {
        Write-Host '  -- 2.4 GHz --' -ForegroundColor DarkGray
        $b = [ordered]@{}
        $b.MinBitrate = [double](Read-Choice -Prompt '  Minimum bitrate (Mbps)' -ValuesOnly -Default (Get-RfDefault 'Band24.MinBitrate' 12) `
            -Options @('1', '2', '5.5', '6', '9', '11', '12', '18', '24', '36', '48', '54'))
        $b.MinPower = Read-Int -Prompt '  Minimum power (dBm, 2-30)' -Default (Get-RfDefault 'Band24.MinPower' 5) -Min 2 -Max 30
        $b.MaxPower = Read-Int -Prompt "  Maximum power (dBm, $($b.MinPower)-30)" -Default (Get-RfDefault 'Band24.MaxPower' 30) -Min $b.MinPower -Max 30
        $rf.Band24 = $b
    }
    if ($rf.Bands -contains '5') {
        Write-Host '  -- 5 GHz --' -ForegroundColor DarkGray
        $b = [ordered]@{}
        $b.MinBitrate = [int](Read-Choice -Prompt '  Minimum bitrate (Mbps)' -ValuesOnly -Default (Get-RfDefault 'Band5.MinBitrate' 12) `
            -Options @('6', '9', '12', '18', '24', '36', '48', '54'))
        $b.ChannelWidth = Read-Choice -Prompt '  Channel width (MHz)' -ValuesOnly -Default (Get-RfDefault 'Band5.ChannelWidth' 'auto') `
            -Options @('auto', '20', '40', '80')
        $b.MinPower = Read-Int -Prompt '  Minimum power (dBm, 2-30)' -Default (Get-RfDefault 'Band5.MinPower' 8) -Min 2 -Max 30
        $b.MaxPower = Read-Int -Prompt "  Maximum power (dBm, $($b.MinPower)-30)" -Default (Get-RfDefault 'Band5.MaxPower' 30) -Min $b.MinPower -Max 30
        $rf.Band5 = $b
    }
    if ($rf.Bands -contains '6') {
        Write-Host '  -- 6 GHz --' -ForegroundColor DarkGray
        $b = [ordered]@{}
        $b.MinBitrate = [int](Read-Choice -Prompt '  Minimum bitrate (Mbps)' -ValuesOnly -Default (Get-RfDefault 'Band6.MinBitrate' 12) `
            -Options @('6', '9', '12', '18', '24', '36', '48', '54'))
        $b.ChannelWidth = Read-Choice -Prompt '  Channel width (MHz)' -ValuesOnly -Default (Get-RfDefault 'Band6.ChannelWidth' 'auto') `
            -Options @('auto', '20', '40', '80', '160', '320')
        $b.MinPower = Read-Int -Prompt '  Minimum power (dBm, 2-30)' -Default (Get-RfDefault 'Band6.MinPower' 8) -Min 2 -Max 30
        $b.MaxPower = Read-Int -Prompt "  Maximum power (dBm, $($b.MinPower)-30)" -Default (Get-RfDefault 'Band6.MaxPower' 30) -Min $b.MinPower -Max 30
        $rf.Band6 = $b
    }
    return $rf
}

function Read-StepMR {
    if (-not (Test-TemplateSelected 'MR')) { Write-Host 'No MR template selected - step skipped.' -ForegroundColor DarkGray; return 'skip' }
    $tplName = $script:A.Templates.Names['MR']
    $prefix  = $script:A.Templates.Prefix
    $ans = [ordered]@{ Ssids = @(); CreateRf = $false; RfIndoor = $null; CreateOutdoor = $false; RfOutdoor = $null; Wireless = $null }

    # ---- SSIDs ----
    Write-Host "SSIDs in '$tplName' (PUT /networks/{templateId}/wireless/ssids/{number}, max 15)" -ForegroundColor Cyan
    $ans.Ssids = @(Read-ItemList -What 'SSID' -Previous @(Get-PrevList 'MR.Ssids') -Max 15 -AddFirstDefault $true `
        -ReadItem { param($p, $c) Read-Ssid $p $c } `
        -Describe { param($x) "$($x.Name) ($($x.AuthMode))" })

    # ---- RF profile ----
    Write-Host "`nRF profile (POST /networks/{templateId}/wireless/rfProfiles)" -ForegroundColor Cyan
    Write-Host 'A NEW custom profile is created and set as the INDOOR default of the template, so the built-in' -ForegroundColor DarkGray
    Write-Host '"Basic Indoor" / "Basic Outdoor" profiles are left untouched.' -ForegroundColor DarkGray
    $ans.CreateRf = Read-Bool 'Create a custom RF profile and make it the indoor default?' ([bool](Get-Prev 'MR.CreateRf' $true))
    if ($ans.CreateRf) {
        $rfLead = if ($prefix) { "RF-$prefix" } else { 'RF' }
        $ans.RfIndoor = Read-RfProfile -Kind 'Indoor' -PrevPath 'MR.RfIndoor' -DefaultName "$rfLead-Indoor" -Base $null
        $ans.CreateOutdoor = Read-Bool 'Also create a second profile and make it the OUTDOOR default?' ([bool](Get-Prev 'MR.CreateOutdoor' $false))
        if ($ans.CreateOutdoor) {
            do {
                $ans.RfOutdoor = Read-RfProfile -Kind 'Outdoor' -PrevPath 'MR.RfOutdoor' -DefaultName "$rfLead-Outdoor" -Base $ans.RfIndoor
                if ($ans.RfOutdoor.Name -eq $ans.RfIndoor.Name) { Write-Host 'The outdoor profile needs a different name.' -ForegroundColor Yellow }
            } while ($ans.RfOutdoor.Name -eq $ans.RfIndoor.Name)
        }
    }

    # ---- Wireless settings ----
    Write-Host "`nWireless settings (PUT /networks/{templateId}/wireless/settings)" -ForegroundColor Cyan
    $w = [ordered]@{ Configure = $false }
    $w.Configure = Read-Bool 'Set wireless settings (meshing, IPv6 bridge, LEDs)?' ([bool](Get-Prev 'MR.Wireless.Configure' $true))
    if ($w.Configure) {
        $w.Meshing     = Read-Bool 'Enable meshing?' ([bool](Get-Prev 'MR.Wireless.Meshing' $false))
        $w.Ipv6Bridge  = Read-Bool 'Enable IPv6 bridging (SSIDs must use bridge mode)?' ([bool](Get-Prev 'MR.Wireless.Ipv6Bridge' $false))
        $w.LedLightsOn = Read-Bool 'AP LED lights on?' ([bool](Get-Prev 'MR.Wireless.LedLightsOn' $true))
    }
    $ans.Wireless = $w

    Show-StepAnswers $ans
    $script:A['MR'] = $ans
}

#endregion

#region ================= Step 5: MS template =================

function Read-PowerException($Prev, [object[]]$Current) {
    $taken = @($Current | ForEach-Object { $_.Serial })
    $e = [ordered]@{}
    $e.Serial = (Read-Answer -Prompt '  Switch serial (QXXX-XXXX-XXXX)' -Default (Get-PathValue $Prev 'Serial') -Hint 'Format QXXX-XXXX-XXXX, unique.' `
        -Validate { param($x) (Test-Serial $x) -and $taken -notcontains $x.ToUpper() }).ToUpper()
    $e.PowerType = Read-Choice -Prompt '  Power type' -Options @('combined', 'redundant', 'useNetworkSetting') -ValuesOnly `
        -Default (Get-PathValue $Prev 'PowerType')
    return $e
}

function Read-AccessPolicy($Prev, [object[]]$Current) {
    $taken = @($Current | ForEach-Object { $_.Name })
    $p = [ordered]@{}
    $p.Name = Read-Answer -Prompt '  Access policy name' -Default (Get-PathValue $Prev 'Name') -Hint 'Name must be unique.' `
        -Validate { param($x) $taken -notcontains $x }
    $p.AccessPolicyType = Read-Choice -Prompt '  Policy type' -Options @('802.1x', 'MAC authentication bypass', 'Hybrid authentication') `
        -Default (Get-Or (Get-PathValue $Prev 'AccessPolicyType') '802.1x')
    $p.HostMode = Read-Choice -Prompt '  Host mode' -Options @('Single-Host', 'Multi-Domain', 'Multi-Host', 'Multi-Auth') `
        -Default (Get-Or (Get-PathValue $Prev 'HostMode') 'Single-Host')
    $keyPrefix = "ACL.$($p.Name)"
    $p.RadiusServers = @(Read-ItemList -What 'RADIUS server' -Previous @(Get-PathValue $Prev 'RadiusServers') -MinCount 1 -Max 3 `
        -ReadItem { param($x, $c) Read-RadiusServer $keyPrefix $x 1812 } `
        -Describe { param($x) "$($x.Host):$($x.Port)" })
    $acct = Get-PathValue $Prev 'AccountingEnabled'
    $p.AccountingEnabled = Read-Bool '  RADIUS accounting (same servers and secrets)?' ([bool]$acct)
    if ($p.AccountingEnabled) {
        $ap = Get-PathValue $Prev 'AccountingPort'
        if ($null -eq $ap) { $ap = 1813 }
        $p.AccountingPort = Read-Int -Prompt '  Accounting port' -Default $ap -Min 1 -Max 65535
    }
    $t = Get-PathValue $Prev 'RadiusTesting'; if ($null -eq $t) { $t = $true }
    $p.RadiusTesting = Read-Bool '  RADIUS server testing?' ([bool]$t)
    $p.CoaSupport = Read-Bool '  RADIUS CoA support?' ([bool](Get-PathValue $Prev 'CoaSupport'))
    $v = Get-PathValue $Prev 'VoiceVlanClients'; if ($null -eq $v) { $v = $true }
    $p.VoiceVlanClients = Read-Bool '  Allow voice VLAN clients?' ([bool]$v)
    $p.GuestVlanId = Read-Int -Prompt '  Guest VLAN ID ("-" = none)' -Default (Get-PathValue $Prev 'GuestVlanId') -Min 1 -Max 4094 -AllowEmpty
    return $p
}

function Read-QosRule($Prev, [object[]]$Current) {
    $q = [ordered]@{}
    $q.Vlan = Read-Int -Prompt '  Match VLAN ("-" = any VLAN)' -Default (Get-PathValue $Prev 'Vlan') -Min 1 -Max 4094 -AllowEmpty
    $q.Protocol = Read-Choice -Prompt '  Protocol' -Options @('ANY', 'TCP', 'UDP') -ValuesOnly -Default (Get-Or (Get-PathValue $Prev 'Protocol') 'ANY')
    $q.DstPort = $null
    if ($q.Protocol -ne 'ANY') {
        $q.DstPort = Read-Int -Prompt '  Destination port ("-" = any)' -Default (Get-PathValue $Prev 'DstPort') -Min 1 -Max 65535 -AllowEmpty
    }
    $d = Get-PathValue $Prev 'Dscp'; if ($null -eq $d) { $d = 46 }
    $q.Dscp = Read-Int -Prompt '  DSCP value to set (-1 = trust incoming DSCP, 0-63)' -Default $d -Min -1 -Max 63
    return $q
}

function Read-StepMS {
    if (-not (Test-TemplateSelected 'MS')) { Write-Host 'No MS template selected - step skipped.' -ForegroundColor DarkGray; return 'skip' }
    Write-Host 'Note: inside a template, port settings are per switch MODEL ("switch profiles"). Those appear once a' -ForegroundColor DarkGray
    Write-Host 'switch model is added to the template in Dashboard; configure ports there later.' -ForegroundColor DarkGray
    $ans = [ordered]@{}

    Write-Host "`nSwitch settings (PUT /networks/{templateId}/switch/settings)" -ForegroundColor Cyan
    $ans.ManagementVlan   = Read-Int -Prompt 'Management VLAN' -Default (Get-Prev 'MS.ManagementVlan' 1) -Min 1 -Max 4094
    $ans.UseCombinedPower = Read-Bool 'Use combined power (secondary power supplies add capacity instead of redundancy)?' ([bool](Get-Prev 'MS.UseCombinedPower' $false))
    $ans.PowerExceptions  = @()
    $prevExc = @(Get-PrevList 'MS.PowerExceptions')
    if (Read-Bool 'Add power exceptions for specific switch serials?' ($prevExc.Count -gt 0)) {
        $ans.PowerExceptions = @(Read-ItemList -What 'power exception' -Previous $prevExc -AddFirstDefault $true `
            -ReadItem { param($p, $c) Read-PowerException $p $c } -Describe { param($x) "$($x.Serial) $($x.PowerType)" })
    }

    Write-Host "`nSpanning tree (PUT /networks/{templateId}/switch/stp)" -ForegroundColor Cyan
    $ans.RstpEnabled = Read-Bool 'Enable RSTP?' ([bool](Get-Prev 'MS.RstpEnabled' $true))
    Write-Host 'Bridge priority is applied to the switch profiles of the template. A new template has none yet,' -ForegroundColor DarkGray
    Write-Host 'so it is only applied if profiles exist at execution time (otherwise set it later).' -ForegroundColor DarkGray
    $ans.BridgePriority = Read-Int -Prompt 'STP bridge priority ("-" = do not set)' -Default (Get-Prev 'MS.BridgePriority') -AllowEmpty `
        -Allowed @(0, 4096, 8192, 12288, 16384, 20480, 24576, 28672, 32768, 36864, 40960, 45056, 49152, 53248, 57344, 61440)

    Write-Host "`n802.1X access policies (POST /networks/{templateId}/switch/accessPolicies)" -ForegroundColor Cyan
    $ans.AccessPolicies = @(Read-ItemList -What 'access policy' -Previous @(Get-PrevList 'MS.AccessPolicies') `
        -ReadItem { param($p, $c) Read-AccessPolicy $p $c } -Describe { param($x) "$($x.Name) ($($x.AccessPolicyType))" })

    Write-Host "`nQoS rules (POST /networks/{templateId}/switch/qosRules) - optional, Enter to skip" -ForegroundColor Cyan
    $ans.QosRules = @(Read-ItemList -What 'QoS rule' -Previous @(Get-PrevList 'MS.QosRules') `
        -ReadItem { param($p, $c) Read-QosRule $p $c } `
        -Describe { param($x) "vlan $(if ($null -ne $x.Vlan) { $x.Vlan } else { 'any' }) $($x.Protocol) port $(if ($x.DstPort) { $x.DstPort } else { 'any' }) -> DSCP $($x.Dscp)" })

    Show-StepAnswers $ans
    $script:A['MS'] = $ans
}

#endregion

#region ================= Step 6: MX template =================

function Read-MxVlan($Prev, [object[]]$Current) {
    $taken = @($Current | ForEach-Object { [int]$_.Id })
    $v = [ordered]@{}
    $v.Id = Read-Int -Prompt '  VLAN ID' -Default (Get-PathValue $Prev 'Id') -Min 1 -Max 4094
    while ($taken -contains $v.Id) {
        Write-Host '  That VLAN ID is already in the list.' -ForegroundColor Yellow
        $v.Id = Read-Int -Prompt '  VLAN ID' -Min 1 -Max 4094
    }
    $v.Name = Read-Answer -Prompt '  VLAN name' -Default (Get-PathValue $Prev 'Name')
    $v.SubnetType = Read-Choice -Prompt '  Subnetting for bound networks' -Options @('same', 'unique') `
        -Default (Get-Or (Get-PathValue $Prev 'SubnetType') 'same') -Labels @(
            'same   - every bound network uses the same subnet',
            'unique - every bound network gets its own subnet from a pool')
    if ($v.SubnetType -eq 'same') {
        $v.Subnet = Read-Answer -Prompt '  Subnet (e.g. 192.168.10.0/24)' -Default (Get-PathValue $Prev 'Subnet') `
            -Validate { param($x) Test-Cidr $x -NetworkAddress } -Hint 'Enter a network address with prefix, e.g. 192.168.10.0/24 (host bits must be 0).'
        $subnet = $v.Subnet
        $v.ApplianceIp = Read-Answer -Prompt '  MX (appliance) IP in this subnet' -Default (Get-PathValue $Prev 'ApplianceIp') `
            -Validate { param($x) Test-IpInSubnet $x $subnet } -Hint "Must be a usable host address inside $subnet."
    } else {
        $v.Cidr = Read-Answer -Prompt '  Subnet pool (e.g. 10.10.0.0/16)' -Default (Get-PathValue $Prev 'Cidr') `
            -Validate { param($x) (Test-Cidr $x -NetworkAddress) -and [int]($x.Split('/')[1]) -le 29 } `
            -Hint 'Enter a network address with prefix /29 or larger, e.g. 10.10.0.0/16.'
        $poolLen = [int]($v.Cidr.Split('/')[1])
        $v.Mask = Read-Int -Prompt "  Subnet size per network (prefix length $($poolLen + 1)-30)" -Default (Get-PathValue $Prev 'Mask') -Min ($poolLen + 1) -Max 30
    }
    $v.DhcpHandling = Read-Choice -Prompt '  DHCP' -Default (Get-Or (Get-PathValue $Prev 'DhcpHandling') 'Run a DHCP server') `
        -Options @('Run a DHCP server', 'Do not respond to DHCP requests', 'Relay DHCP to another server')
    if ($v.DhcpHandling -eq 'Run a DHCP server') {
        $lt = Get-PathValue $Prev 'DhcpLeaseTime'; if (-not $lt) { $lt = '1 day' }
        $v.DhcpLeaseTime = Read-Choice -Prompt '  Lease time' -Default $lt -Options @('30 minutes', '1 hour', '4 hours', '12 hours', '1 day', '1 week')
        $dns = Get-PathValue $Prev 'DnsNameservers'; if (-not $dns) { $dns = 'upstream_dns' }
        $v.DnsNameservers = Read-Choice -Prompt '  DNS servers handed out' -Default $dns -Options @('upstream_dns', 'google_dns', 'opendns') `
            -Labels @('upstream_dns - proxy to the MX upstream DNS', 'google_dns   - Google public DNS', 'opendns      - OpenDNS')
    }
    if ($v.DhcpHandling -eq 'Relay DHCP to another server') {
        $v.DhcpRelayServerIps = @(Read-List -Prompt '  DHCP server IPs to relay to (comma separated)' -Default @(Get-PathValue $Prev 'DhcpRelayServerIps') `
            -ItemValidate { param($x) Test-IPv4 $x } -Hint 'Plain IPv4 addresses only (no CIDR, no host names).')
    }
    return $v
}

function Read-FirewallRule($Prev, [object[]]$Current) {
    $r = [ordered]@{}
    $r.Comment  = Read-Answer -Prompt '  Comment' -Default (Get-PathValue $Prev 'Comment' ) -AllowEmpty
    $pol = Get-PathValue $Prev 'Policy'; if (-not $pol) { $pol = 'deny' }
    $r.Policy   = Read-Choice -Prompt '  Policy' -Options @('deny', 'allow') -ValuesOnly -Default $pol
    $pro = Get-PathValue $Prev 'Protocol'; if (-not $pro) { $pro = 'any' }
    $r.Protocol = Read-Choice -Prompt '  Protocol' -Options @('any', 'tcp', 'udp', 'icmp') -ValuesOnly -Default $pro
    $src = Get-PathValue $Prev 'SrcCidr'; if (-not $src) { $src = 'any' }
    $r.SrcCidr  = Read-Answer -Prompt '  Source (any, or IPs/CIDRs comma separated)' -Default $src `
        -Validate { param($x) Test-IpOrCidrList $x } -Hint 'Use any, or IPv4 addresses / CIDRs separated by commas.'
    $r.DestCidr = Read-Answer -Prompt '  Destination (any, or IPs/CIDRs/FQDNs comma separated)' -Default (Get-PathValue $Prev 'DestCidr') `
        -Validate { param($x) Test-IpOrCidrList $x -AllowFqdn } -Hint 'Use any, or IPv4 addresses / CIDRs / host names separated by commas.'
    $r.DestPort = 'any'
    if ($r.Protocol -eq 'tcp' -or $r.Protocol -eq 'udp') {
        $dp = Get-PathValue $Prev 'DestPort'; if (-not $dp) { $dp = 'any' }
        $r.DestPort = Read-Answer -Prompt '  Destination port(s) (any, 443, 80,443 or 1000-2000)' -Default $dp `
            -Validate { param($x) Test-PortList $x } -Hint 'Use any, a port, a range or a comma separated list.'
    }
    return $r
}

function Read-StepMX {
    if (-not (Test-TemplateSelected 'MX')) { Write-Host 'No MX template selected - step skipped.' -ForegroundColor DarkGray; return 'skip' }
    Write-Host 'Only settings that can be set on a template are asked. If an endpoint is not supported on a' -ForegroundColor DarkGray
    Write-Host 'template, the error is logged and explained and the other items continue.' -ForegroundColor DarkGray
    $ans = [ordered]@{}

    Write-Host "`nVLANs (PUT /networks/{templateId}/appliance/vlans/settings, POST .../appliance/vlans)" -ForegroundColor Cyan
    $ans.VlansEnabled = Read-Bool 'Enable VLANs on the MX?' ([bool](Get-Prev 'MX.VlansEnabled' $true))
    $ans.Vlans = @()
    if ($ans.VlansEnabled) {
        Write-Host 'VLAN 1 exists by default; entering VLAN ID 1 updates it instead of creating it.' -ForegroundColor DarkGray
        $ans.Vlans = @(Read-ItemList -What 'VLAN' -Previous @(Get-PrevList 'MX.Vlans') -AddFirstDefault $true `
            -ReadItem { param($p, $c) Read-MxVlan $p $c } `
            -Describe { param($x) "$($x.Id) $($x.Name) $(if ($x.Subnet) { $x.Subnet } else { "pool $($x.Cidr) /$($x.Mask)" })" })
    }

    Write-Host "`nL3 outbound firewall (PUT /networks/{templateId}/appliance/firewall/l3FirewallRules)" -ForegroundColor Cyan
    $ans.FirewallMode = Read-Choice -Prompt 'Outbound firewall' -Options @('keep', 'rules') -Default (Get-Prev 'MX.FirewallMode' 'keep') -Labels @(
        'keep  - keep the default "allow any" (no change)',
        'rules - add rules (e.g. deny rules) above the default allow rule')
    $ans.FirewallRules = @()
    if ($ans.FirewallMode -eq 'rules') {
        $ans.FirewallRules = @(Read-ItemList -What 'firewall rule' -Previous @(Get-PrevList 'MX.FirewallRules') -MinCount 1 `
            -ReadItem { param($p, $c) Read-FirewallRule $p $c } `
            -Describe { param($x) "$($x.Policy) $($x.Protocol) $($x.SrcCidr) -> $($x.DestCidr):$($x.DestPort)" })
    }

    Write-Host "`nContent filtering (PUT /networks/{templateId}/appliance/contentFiltering)" -ForegroundColor Cyan
    $cf = [ordered]@{ Configure = $false }
    $cf.Configure = Read-Bool 'Block content categories (needs an Advanced Security license)?' ([bool](Get-Prev 'MX.ContentFiltering.Configure' $false))
    if ($cf.Configure) {
        Write-Host 'Type category names as shown in Dashboard (e.g. Adult, Gambling, Malware Sites). They are matched' -ForegroundColor DarkGray
        Write-Host 'against the category list of the template at execution time (exact, then partial match).' -ForegroundColor DarkGray
        $cf.Categories = @(Read-List -Prompt 'Categories to block (comma separated)' -Default @(Get-PrevList 'MX.ContentFiltering.Categories'))
        $cf.ListSize = Read-Choice -Prompt 'Category list size' -Options @('topSites', 'fullList') -Default (Get-Prev 'MX.ContentFiltering.ListSize' 'topSites') -ValuesOnly
        $cf.BlockedUrlPatterns = @(Read-List -Prompt 'Extra blocked URL patterns (comma separated, "-" = none)' `
            -Default @(Get-PrevList 'MX.ContentFiltering.BlockedUrlPatterns') -AllowEmpty)
    }
    $ans.ContentFiltering = $cf

    Write-Host "`nSite-to-site VPN (PUT /networks/{templateId}/appliance/vpn/siteToSiteVpn)" -ForegroundColor Cyan
    $vpn = [ordered]@{ Mode = 'none'; Hubs = @(); UseDefaultRoute = $false }
    while ($true) {
        $vpn.Mode = Read-Choice -Prompt 'Site-to-site VPN mode' -Options @('none', 'spoke', 'hub') -Default (Get-Prev 'MX.Vpn.Mode' 'none') -Labels @(
            'none  - no Auto VPN', 'spoke - connect to one or more hub networks', 'hub   - full mesh hub')
        if ($vpn.Mode -ne 'spoke') { break }
        if ($script:A.Org.Mode -ne 'existing') {
            Write-Host 'Spoke mode needs at least one existing hub (MX network). A new/cloned organization has no hub that can' -ForegroundColor Yellow
            Write-Host 'be chosen now. Choose none or hub, and configure the spoke hubs later.' -ForegroundColor Yellow
            continue
        }
        $hubs = @()
        try {
            $ck = "networks|$($script:A.Org.ExistingId)"
            if (-not $script:Cache.ContainsKey($ck)) { $script:Cache[$ck] = @(Invoke-Meraki -Path "/organizations/$($script:A.Org.ExistingId)/networks?perPage=1000" -AllPages) }
            $hubs = @($script:Cache[$ck] |
                Where-Object { $_.productTypes -contains 'appliance' -and -not $_.isBoundToConfigTemplate })
        } catch { Write-Warning "Could not read networks: $_" }
        if (-not $hubs) { Write-Host 'No MX networks found that could act as hub.' -ForegroundColor Yellow; continue }
        $sel = Select-MultipleFromMenu -Items $hubs -Title 'Hub network(s) - they must be in hub mode' -Label { param($n) $n.name }
        if (-not $sel) { continue }
        $vpn.Hubs = @($sel | ForEach-Object { [ordered]@{ Id = $_.id; Name = $_.name } })
        $vpn.UseDefaultRoute = Read-Bool 'Send all internet traffic through the hub (default route)?' ([bool](Get-Prev 'MX.Vpn.UseDefaultRoute' $false))
        break
    }
    $ans.Vpn = $vpn

    Show-StepAnswers $ans
    $script:A['MX'] = $ans
}

#endregion

#region ================= Step 7: networks and claiming =================

function Get-PlannedNetworks {
    # One network per site per template type (a network can be bound to only one template).
    $n = $script:A.Networks
    $list = @()
    if (-not $n -or -not $n.Create) { return $list }
    foreach ($site in @($n.Sites)) {
        foreach ($t in @($script:A.Templates.Types)) {
            $list += [pscustomobject]@{
                Name         = $n.Pattern.Replace('{site}', $site).Replace('{type}', $t)
                Site         = $site
                Type         = $t
                ProductType  = $script:TypeInfo[$t].ProductType
                TemplateName = $script:A.Templates.Names[$t]
            }
        }
    }
    return $list
}

function Read-StepNetworks {
    $ans = [ordered]@{ Create = $false; Sites = @(); Pattern = '{site}-{type}'; Tags = @(); Claim = $false; Serials = @(); Orders = @(); Assign = @() }

    Write-Host 'Networks (POST /organizations/{id}/networks + POST /networks/{id}/bind)' -ForegroundColor Cyan
    Write-Host 'A network can be bound to only ONE template, so one network per device type per site is created,' -ForegroundColor DarkGray
    Write-Host 'e.g. "Amsterdam-MR" (wireless) bound to the MR template and "Amsterdam-MX" (appliance) to the MX template.' -ForegroundColor DarkGray
    $ans.Create = Read-Bool 'Create networks now and bind them to the templates?' ([bool](Get-Prev 'Networks.Create' $false))
    if ($ans.Create) {
        $ans.Sites = @(Read-List -Prompt 'Site names (comma separated)' -Default @(Get-PrevList 'Networks.Sites') `
            -ItemValidate { param($x) $x.Length -le 100 })
        $ans.Pattern = Read-Answer -Prompt 'Network name pattern ({site} and {type} are replaced)' -Default (Get-Prev 'Networks.Pattern' '{site}-{type}') `
            -Validate { param($x) $x.Contains('{site}') -and $x.Contains('{type}') } -Hint 'The pattern must contain {site} and {type}.'
        $ans.Tags = @(Read-List -Prompt 'Network tags (comma separated, "-" = none)' -Default @(Get-PrevList 'Networks.Tags') -AllowEmpty `
            -ItemValidate { param($x) $x -notmatch '\s' } -Hint 'Tags cannot contain spaces.')
        $script:A['Networks'] = $ans    # Get-PlannedNetworks reads it
        Write-Host 'Networks that will be created:' -ForegroundColor DarkGray
        Get-PlannedNetworks | Format-Table Name, ProductType, TemplateName -AutoSize | Out-Host
    }

    Write-Host 'Claiming (POST /organizations/{id}/inventory/claim, POST /networks/{id}/devices/claim)' -ForegroundColor Cyan
    $ans.Claim = Read-Bool 'Claim serials and/or order numbers into the organization inventory?' ([bool](Get-Prev 'Networks.Claim' $false))
    if ($ans.Claim) {
        while ($true) {
            $ans.Serials = @(Read-List -Prompt 'Serials (comma separated, "-" = none)' -Default @(Get-PrevList 'Networks.Serials') -AllowEmpty -Upper `
                -ItemValidate { param($x) Test-Serial $x } -Hint 'Format QXXX-XXXX-XXXX, comma separated.' | Select-Object -Unique)
            $ans.Orders = @(Read-List -Prompt 'Order numbers (comma separated, "-" = none)' -Default @(Get-PrevList 'Networks.Orders') -AllowEmpty -Upper `
                -ItemValidate { param($x) $x -match '^[A-Za-z0-9]{4,20}$' } -Hint 'Letters and digits only.')
            if ($ans.Serials.Count -or $ans.Orders.Count) { break }
            Write-Host 'Enter at least one serial or order number (or < to go back).' -ForegroundColor Yellow
        }
        $planned = @(Get-PlannedNetworks)
        if ($ans.Serials.Count -and $planned.Count) {
            if (Read-Bool 'Also add the claimed serials to the new networks?' ([bool](@(Get-PrevList 'Networks.Assign').Count))) {
                Write-Host 'The device type must match the network (MR -> wireless network, MS -> switch network, ...).' -ForegroundColor DarkGray
                $choices = @([pscustomobject]@{ Name = '(inventory only)'; ProductType = '' }) + $planned
                $assign = @()
                foreach ($serial in $ans.Serials) {
                    $prevNet = (@(Get-PrevList 'Networks.Assign') | Where-Object { $_.Serial -eq $serial } | Select-Object -First 1)
                    if ($prevNet) { Write-Host "Previously: $serial -> $($prevNet.Network)" -ForegroundColor DarkGray }
                    $net = Select-FromMenu -Items $choices -Title "Network for $serial" -AllowBack -Label {
                        param($x) if ($x.ProductType) { "$($x.Name)  ($($x.ProductType))" } else { $x.Name }
                    }
                    if (-not $net) { throw 'WIZARD-REDO' }
                    if ($net.ProductType) { $assign += [ordered]@{ Serial = $serial; Network = $net.Name } }
                }
                $ans.Assign = $assign
            }
        }
    }

    Show-StepAnswers $ans
    $script:A['Networks'] = $ans
}

#endregion

#region ================= Plan (summary) =================

function New-PlanItem([string]$Step, [string]$Target, [string]$Item, [string]$NewValue, [string]$Kind, $Data,
                      [string[]]$Requires = @(), [string]$Provides = '') {
    [pscustomobject]@{
        Step = $Step; Target = $Target; Item = $Item; OldValue = ''; NewValue = $NewValue
        Kind = $Kind; Data = $Data; Requires = $Requires; Provides = $Provides
        Result = ''; Note = ''; Time = $null
    }
}

function Format-RfProfile($Rf) {
    $parts = @("bands $(@($Rf.Bands) -join '/')", "selection $($Rf.BandSelectionType)")
    if ($Rf.Band24) { $parts += "2.4: min $($Rf.Band24.MinBitrate) Mbps, $($Rf.Band24.MinPower)-$($Rf.Band24.MaxPower) dBm" }
    if ($Rf.Band5)  { $parts += "5: min $($Rf.Band5.MinBitrate) Mbps, width $($Rf.Band5.ChannelWidth), $($Rf.Band5.MinPower)-$($Rf.Band5.MaxPower) dBm" }
    if ($Rf.Band6)  { $parts += "6: min $($Rf.Band6.MinBitrate) Mbps, width $($Rf.Band6.ChannelWidth), $($Rf.Band6.MinPower)-$($Rf.Band6.MaxPower) dBm" }
    $parts += "client balancing $($Rf.ClientBalancing)"
    return ($parts -join '; ')
}

function New-DeployPlan {
    $plan = New-Object System.Collections.ArrayList
    $o  = $script:A.Org
    $os = $script:A.OrgSettings
    $t  = $script:A.Templates

    # ---- Organization ----
    switch ($o.Mode) {
        'new'      { [void]$plan.Add((New-PlanItem 'Organization' $o.Name 'Create organization' $o.Name 'OrgCreate' $o -Provides 'org')) }
        'clone'    { [void]$plan.Add((New-PlanItem 'Organization' $o.Name 'Clone organization' "clone of $($o.SourceName)" 'OrgClone' $o -Provides 'org')) }
        'existing' { [void]$plan.Add((New-PlanItem 'Organization' $o.Name 'Use existing organization' $o.ExistingId 'OrgUse' $o -Provides 'org')) }
    }

    # ---- Org settings ----
    foreach ($ad in @($os.Admins)) {
        [void]$plan.Add((New-PlanItem 'Org settings' $o.Name 'Add admin' "$($ad.Name) <$($ad.Email)> $($ad.OrgAccess)" 'AdminCreate' $ad -Requires 'org'))
    }
    if ($os.Snmp -and $os.Snmp.Configure) {
        $s = $os.Snmp
        $desc = "v2c $($s.V2c), v3 $($s.V3)"
        if ($s.V3) { $desc += " ($($s.AuthMode)/$($s.PrivMode), passwords $script:Mask)" }
        if (@($s.PeerIps).Count) { $desc += ", peers $(@($s.PeerIps) -join ',')" }
        [void]$plan.Add((New-PlanItem 'Org settings' $o.Name 'SNMP' $desc 'Snmp' $s -Requires 'org'))
    }
    if ($os.LoginSecurity -and $os.LoginSecurity.Configure) {
        $l = $os.LoginSecurity
        $desc = "2FA $($l.EnforceTwoFactor), password expiry $(if ($l.PasswordExpiration) { "$($l.PasswordExpirationDays) days" } else { 'off' }), idle timeout $(if ($l.IdleTimeout) { "$($l.IdleTimeoutMinutes) min" } else { 'off' })"
        [void]$plan.Add((New-PlanItem 'Org settings' $o.Name 'Login security' $desc 'LoginSecurity' $l -Requires 'org'))
    }

    # ---- Templates ----
    foreach ($type in @($t.Types)) {
        [void]$plan.Add((New-PlanItem 'Templates' $t.Names[$type] "Create $type template" "time zone $($t.TimeZone)" 'TemplateCreate' `
            ([ordered]@{ Type = $type; Name = $t.Names[$type]; TimeZone = $t.TimeZone }) -Requires 'org' -Provides "tpl:$type"))
    }

    # ---- MR ----
    $mr = $script:A.MR
    if ((Test-TemplateSelected 'MR') -and $mr) {
        $tn = $t.Names['MR']
        $num = 0
        foreach ($s in @($mr.Ssids)) {
            $desc = "$($s.Name), $($s.AuthMode)"
            if ($s.WpaEncryptionMode) { $desc += " ($($s.WpaEncryptionMode))" }
            if ($s.AuthMode -eq 'psk') { $desc += ", PSK $script:Mask" }
            if ($s.AuthMode -eq '8021x-radius') { $desc += ", RADIUS $((@($s.RadiusServers) | ForEach-Object { $_.Host }) -join ',')" }
            $desc += ", $($s.IpAssignmentMode)"
            if ($s.VlanTagging) { $desc += " VLAN $($s.VlanId)" }
            $desc += ", $($s.BandSelection), visible $($s.Visible)"
            [void]$plan.Add((New-PlanItem 'MR template' $tn "SSID $num" $desc 'SsidUpdate' ([ordered]@{ Number = $num; Ssid = $s }) -Requires 'tpl:MR'))
            $num++
        }
        if ($mr.CreateRf -and $mr.RfIndoor) {
            [void]$plan.Add((New-PlanItem 'MR template' $tn "Create RF profile '$($mr.RfIndoor.Name)'" (Format-RfProfile $mr.RfIndoor) 'RfCreate' `
                ([ordered]@{ Kind = 'Indoor'; Rf = $mr.RfIndoor }) -Requires 'tpl:MR' -Provides 'rf:Indoor'))
            [void]$plan.Add((New-PlanItem 'MR template' $tn 'Indoor default RF profile' "$($mr.RfIndoor.Name) (Basic Indoor untouched)" 'RfDefault' `
                ([ordered]@{ Kind = 'Indoor'; Name = $mr.RfIndoor.Name }) -Requires @('tpl:MR', 'rf:Indoor')))
            if ($mr.CreateOutdoor -and $mr.RfOutdoor) {
                [void]$plan.Add((New-PlanItem 'MR template' $tn "Create RF profile '$($mr.RfOutdoor.Name)'" (Format-RfProfile $mr.RfOutdoor) 'RfCreate' `
                    ([ordered]@{ Kind = 'Outdoor'; Rf = $mr.RfOutdoor }) -Requires 'tpl:MR' -Provides 'rf:Outdoor'))
                [void]$plan.Add((New-PlanItem 'MR template' $tn 'Outdoor default RF profile' "$($mr.RfOutdoor.Name) (Basic Outdoor untouched)" 'RfDefault' `
                    ([ordered]@{ Kind = 'Outdoor'; Name = $mr.RfOutdoor.Name }) -Requires @('tpl:MR', 'rf:Outdoor')))
            }
        }
        if ($mr.Wireless -and $mr.Wireless.Configure) {
            $w = $mr.Wireless
            [void]$plan.Add((New-PlanItem 'MR template' $tn 'Wireless settings' "meshing $($w.Meshing), IPv6 bridge $($w.Ipv6Bridge), LEDs on $($w.LedLightsOn)" `
                'WirelessSettings' $w -Requires 'tpl:MR'))
        }
    }

    # ---- MS ----
    $ms = $script:A.MS
    if ((Test-TemplateSelected 'MS') -and $ms) {
        $tn = $t.Names['MS']
        $desc = "management VLAN $($ms.ManagementVlan), combined power $($ms.UseCombinedPower)"
        if (@($ms.PowerExceptions).Count) { $desc += ", exceptions $((@($ms.PowerExceptions) | ForEach-Object { "$($_.Serial)=$($_.PowerType)" }) -join ',')" }
        [void]$plan.Add((New-PlanItem 'MS template' $tn 'Switch settings' $desc 'SwitchSettings' $ms -Requires 'tpl:MS'))
        $desc = "RSTP $($ms.RstpEnabled)"
        if ($null -ne $ms.BridgePriority) { $desc += ", bridge priority $($ms.BridgePriority) (switch profiles, if any)" }
        [void]$plan.Add((New-PlanItem 'MS template' $tn 'Spanning tree' $desc 'SwitchStp' $ms -Requires 'tpl:MS'))
        foreach ($ap in @($ms.AccessPolicies)) {
            $desc = "$($ap.AccessPolicyType), $($ap.HostMode), RADIUS $((@($ap.RadiusServers) | ForEach-Object { "$($_.Host):$($_.Port)" }) -join ',') (secrets $script:Mask)"
            if ($ap.AccountingEnabled) { $desc += ", accounting port $($ap.AccountingPort)" }
            if ($ap.GuestVlanId) { $desc += ", guest VLAN $($ap.GuestVlanId)" }
            [void]$plan.Add((New-PlanItem 'MS template' $tn "Access policy '$($ap.Name)'" $desc 'AccessPolicy' $ap -Requires 'tpl:MS'))
        }
        foreach ($q in @($ms.QosRules)) {
            $desc = "vlan $(if ($null -ne $q.Vlan) { $q.Vlan } else { 'any' }), $($q.Protocol) dst port $(if ($q.DstPort) { $q.DstPort } else { 'any' }) -> DSCP $($q.Dscp)"
            [void]$plan.Add((New-PlanItem 'MS template' $tn 'QoS rule' $desc 'QosRule' $q -Requires 'tpl:MS'))
        }
    }

    # ---- MX ----
    $mx = $script:A.MX
    if ((Test-TemplateSelected 'MX') -and $mx) {
        $tn = $t.Names['MX']
        [void]$plan.Add((New-PlanItem 'MX template' $tn 'VLANs enabled' "$($mx.VlansEnabled)" 'VlansSettings' $mx -Requires 'tpl:MX' -Provides 'mx:vlans'))
        foreach ($v in @($mx.Vlans)) {
            $desc = "$($v.Name), "
            if ($v.SubnetType -eq 'same') { $desc += "$($v.Subnet) MX $($v.ApplianceIp)" } else { $desc += "unique /$($v.Mask) from $($v.Cidr)" }
            $desc += ", DHCP: $($v.DhcpHandling)"
            if ($v.DhcpLeaseTime) { $desc += " ($($v.DhcpLeaseTime), $($v.DnsNameservers))" }
            if (@($v.DhcpRelayServerIps).Count) { $desc += " to $(@($v.DhcpRelayServerIps) -join ',')" }
            [void]$plan.Add((New-PlanItem 'MX template' $tn "VLAN $($v.Id)" $desc 'VlanCreate' $v -Requires @('tpl:MX', 'mx:vlans')))
        }
        if ($mx.FirewallMode -eq 'rules') {
            $desc = (@($mx.FirewallRules) | ForEach-Object { "$($_.Policy) $($_.Protocol) $($_.SrcCidr) -> $($_.DestCidr):$($_.DestPort)" }) -join ' | '
            [void]$plan.Add((New-PlanItem 'MX template' $tn 'L3 outbound firewall' "$desc | (default allow any)" 'L3Firewall' $mx -Requires 'tpl:MX'))
        }
        if ($mx.ContentFiltering -and $mx.ContentFiltering.Configure) {
            $cf = $mx.ContentFiltering
            $desc = "block $(@($cf.Categories) -join ', ') ($($cf.ListSize))"
            if (@($cf.BlockedUrlPatterns).Count) { $desc += "; URLs $(@($cf.BlockedUrlPatterns) -join ', ')" }
            [void]$plan.Add((New-PlanItem 'MX template' $tn 'Content filtering' $desc 'ContentFiltering' $cf -Requires 'tpl:MX'))
        }
        if ($mx.Vpn) {
            $desc = $mx.Vpn.Mode
            if ($mx.Vpn.Mode -eq 'spoke') { $desc += " to $((@($mx.Vpn.Hubs) | ForEach-Object { $_.Name }) -join ', '), default route $($mx.Vpn.UseDefaultRoute)" }
            [void]$plan.Add((New-PlanItem 'MX template' $tn 'Site-to-site VPN' $desc 'SiteToSiteVpn' $mx.Vpn -Requires 'tpl:MX'))
        }
    }

    # ---- Networks / claim ----
    $nw = $script:A.Networks
    foreach ($n in @(Get-PlannedNetworks)) {
        $desc = "$($n.ProductType), $($t.TimeZone)"
        if (@($nw.Tags).Count) { $desc += ", tags $(@($nw.Tags) -join ' ')" }
        [void]$plan.Add((New-PlanItem 'Networks' $n.Name 'Create network' $desc 'NetworkCreate' $n -Requires 'org' -Provides "net:$($n.Name)"))
        [void]$plan.Add((New-PlanItem 'Networks' $n.Name 'Bind to template' $n.TemplateName 'NetworkBind' $n -Requires @("net:$($n.Name)", "tpl:$($n.Type)")))
    }
    if ($nw -and $nw.Claim) {
        $desc = @()
        if (@($nw.Serials).Count) { $desc += "serials $(@($nw.Serials) -join ', ')" }
        if (@($nw.Orders).Count)  { $desc += "orders $(@($nw.Orders) -join ', ')" }
        [void]$plan.Add((New-PlanItem 'Claim' $o.Name 'Claim into inventory' ($desc -join '; ') 'InventoryClaim' $nw -Requires 'org' -Provides 'claimed'))
        foreach ($g in @(@($nw.Assign) | Group-Object { $_.Network })) {
            $serials = @($g.Group | ForEach-Object { $_.Serial })
            [void]$plan.Add((New-PlanItem 'Claim' $g.Name 'Add devices to network' ($serials -join ', ') 'NetworkClaim' `
                ([ordered]@{ Network = $g.Name; Serials = $serials }) -Requires @('claimed', "net:$($g.Name)")))
        }
    }
    return @($plan)
}

function Show-DeployPlan([object[]]$Plan) {
    Write-Host "`n================ Summary: what will be created / changed ================" -ForegroundColor Cyan
    $o = $script:A.Org
    Write-Host ("Organization: {0} ({1})" -f $o.Name, $o.Mode) -ForegroundColor Cyan
    $Plan | Format-Table Step, Target, Item, NewValue -AutoSize -Wrap | Out-Host
    Write-Host "$($Plan.Count) item(s). Secrets are shown as $script:Mask." -ForegroundColor Cyan
    if (@($script:A.OrgSettings.Admins).Count) {
        Write-Host 'Note: Meraki sends an invitation e-mail to each new admin.' -ForegroundColor DarkGray
    }
}

#endregion

#region ================= Execution =================

function Get-Summary($Obj, [string[]]$Props) {
    # Short "a=1; b=2" text of selected properties (used for OldValue; never pass secret properties).
    if ($null -eq $Obj) { return '' }
    $parts = foreach ($p in $Props) {
        $v = Get-PathValue $Obj $p
        if ($v -is [array]) { $v = $v -join ',' }
        "$p=$v"
    }
    return ($parts -join '; ')
}

function Get-OrgId {
    return $script:Ctx['org']
}

function Set-DeployOrg($Item, $Org) {
    $script:Ctx['org'] = $Org.id
    $script:OrgName    = $Org.name
    $Item.Note = "id $($Org.id)"
    if ($Org.PSObject.Properties['api'] -and $Org.api -and $Org.api.enabled -eq $false) {
        try {
            Invoke-Meraki -Method PUT -Path "/organizations/$($Org.id)" -Body @{ api = @{ enabled = $true } } | Out-Null
            $Item.Note += ', Dashboard API access enabled'
        } catch {
            $Item.Note += ", API access is disabled and could not be enabled: $_"
        }
    }
}

function Get-OrgCreateHint {
    return 'Creating an organization through the API needs an API key of an admin with full organization access, ' +
           'and is not allowed for every account (licensing model / MSP). Create the organization in Dashboard ' +
           '(Organization > Create new organization) and re-run this wizard with "existing".'
}

function Get-BandOperationMode([string[]]$Bands) {
    $b = @($Bands | Sort-Object)
    if ($b.Count -eq 1) { return @{ '2.4' = '2.4ghz'; '5' = '5ghz'; '6' = '6ghz' }[$b[0]] }
    if ($b.Count -eq 2 -and $b -contains '2.4' -and $b -contains '5') { return 'dual' }
    return 'multi'
}

function New-RfProfileBody($Rf) {
    $bands = @($Rf.Bands)
    $body = [ordered]@{
        name                   = $Rf.Name
        bandSelectionType      = $Rf.BandSelectionType
        clientBalancingEnabled = [bool]$Rf.ClientBalancing
        minBitrateType         = 'band'
    }
    if ($Rf.BandSelectionType -eq 'ap') {
        $mode = Get-BandOperationMode $bands
        $aps = [ordered]@{ bandOperationMode = $mode; bandSteeringEnabled = [bool]$Rf.BandSteering }
        if ($mode -eq 'multi') { $aps.bands = @{ enabled = $bands } }
        $body.apBandSettings = $aps
    }
    if ($Rf.Band24) {
        $body.twoFourGhzSettings = [ordered]@{ minBitrate = [double]$Rf.Band24.MinBitrate; minPower = [int]$Rf.Band24.MinPower; maxPower = [int]$Rf.Band24.MaxPower }
    }
    if ($Rf.Band5) {
        $body.fiveGhzSettings = [ordered]@{ minBitrate = [int]$Rf.Band5.MinBitrate; channelWidth = "$($Rf.Band5.ChannelWidth)"
                                            minPower = [int]$Rf.Band5.MinPower; maxPower = [int]$Rf.Band5.MaxPower }
    }
    if ($Rf.Band6) {
        $body.sixGhzSettings = [ordered]@{ minBitrate = [int]$Rf.Band6.MinBitrate; channelWidth = "$($Rf.Band6.ChannelWidth)"
                                           minPower = [int]$Rf.Band6.MinPower; maxPower = [int]$Rf.Band6.MaxPower }
    }
    return $body
}

function New-SsidBody($S) {
    $body = [ordered]@{
        name             = $S.Name
        enabled          = $true
        authMode         = $S.AuthMode
        ipAssignmentMode = $S.IpAssignmentMode
        bandSelection    = $S.BandSelection
        visible          = [bool]$S.Visible
    }
    if ($S.AuthMode -eq 'psk') {
        $body.encryptionMode    = 'wpa'
        $body.wpaEncryptionMode = $S.WpaEncryptionMode
        $body.psk               = Get-Secret "SSID.$($S.Name).PSK"
    }
    if ($S.AuthMode -eq '8021x-radius') {
        $body.wpaEncryptionMode = $S.WpaEncryptionMode
        $body.radiusServers = @(@($S.RadiusServers) | ForEach-Object {
            [ordered]@{ host = $_.Host; port = [int]$_.Port; secret = (Get-Secret "SSID.$($S.Name).RADIUS.$($_.Host):$($_.Port)") }
        })
    }
    if ($S.IpAssignmentMode -eq 'Bridge mode') {
        $body.useVlanTagging = [bool]$S.VlanTagging
        if ($S.VlanTagging) { $body.defaultVlanId = [int]$S.VlanId }
    }
    return $body
}

function New-AccessPolicyBody($P) {
    $servers = @(@($P.RadiusServers) | ForEach-Object {
        [ordered]@{ host = $_.Host; port = [int]$_.Port; secret = (Get-Secret "ACL.$($P.Name).RADIUS.$($_.Host):$($_.Port)") }
    })
    $body = [ordered]@{
        name                           = $P.Name
        radiusServers                  = $servers
        radiusTestingEnabled           = [bool]$P.RadiusTesting
        radiusCoaSupportEnabled        = [bool]$P.CoaSupport
        radiusAccountingEnabled        = [bool]$P.AccountingEnabled
        hostMode                       = $P.HostMode
        accessPolicyType               = $P.AccessPolicyType
        urlRedirectWalledGardenEnabled = $false
        voiceVlanClients               = [bool]$P.VoiceVlanClients
    }
    if ($P.AccountingEnabled) {
        $body.radiusAccountingServers = @($servers | ForEach-Object {
            [ordered]@{ host = $_.host; port = [int]$P.AccountingPort; secret = $_.secret }
        })
    }
    if ($P.GuestVlanId) { $body.guestVlanId = [int]$P.GuestVlanId }
    return $body
}

function New-VlanBody($V) {
    $body = [ordered]@{ name = $V.Name; dhcpHandling = $V.DhcpHandling }
    if ($V.SubnetType -eq 'same') {
        $body.subnet           = $V.Subnet
        $body.applianceIp      = $V.ApplianceIp
        $body.templateVlanType = 'same'
    } else {
        $body.templateVlanType = 'unique'
        $body.cidr             = $V.Cidr
        $body.mask             = [int]$V.Mask
    }
    if ($V.DhcpHandling -eq 'Run a DHCP server') {
        $body.dhcpLeaseTime  = $V.DhcpLeaseTime
        $body.dnsNameservers = $V.DnsNameservers
    }
    if ($V.DhcpHandling -eq 'Relay DHCP to another server') {
        $body.dhcpRelayServerIps = @($V.DhcpRelayServerIps)
    }
    return $body
}

function Invoke-PlanItem($It) {
    # Executes one plan item. Sets $It.OldValue / $It.Note; throws on error.
    $d   = $It.Data
    $org = Get-OrgId
    switch ($It.Kind) {
        'OrgCreate' {
            try { $new = Invoke-Meraki -Method POST -Path '/organizations' -Body @{ name = $d.Name } }
            catch { throw "$_ -- $(Get-OrgCreateHint)" }
            Set-DeployOrg $It $new
        }
        'OrgClone' {
            try { $new = Invoke-Meraki -Method POST -Path "/organizations/$($d.SourceId)/clone" -Body @{ name = $d.Name } }
            catch { throw "$_ -- $(Get-OrgCreateHint)" }
            Set-DeployOrg $It $new
        }
        'OrgUse' {
            $script:Ctx['org'] = $d.ExistingId
            $script:OrgName    = $d.Name
            $It.Note = "id $($d.ExistingId)"
        }
        'AdminCreate' {
            $new = Invoke-Meraki -Method POST -Path "/organizations/$org/admins" -Body @{ name = $d.Name; email = $d.Email; orgAccess = $d.OrgAccess }
            $It.Note = "admin id $($new.id), invitation e-mailed by Meraki"
        }
        'Snmp' {
            try { $It.OldValue = Get-Summary (Invoke-Meraki -Path "/organizations/$org/snmp") @('v2cEnabled', 'v3Enabled', 'peerIps') } catch {}
            $body = [ordered]@{ v2cEnabled = [bool]$d.V2c; v3Enabled = [bool]$d.V3; peerIps = @($d.PeerIps) }
            if ($d.V3) {
                $body.v3AuthMode = $d.AuthMode
                $body.v3AuthPass = Get-Secret 'SNMP.AuthPass'
                $body.v3PrivMode = $d.PrivMode
                $body.v3PrivPass = Get-Secret 'SNMP.PrivPass'
            }
            Invoke-Meraki -Method PUT -Path "/organizations/$org/snmp" -Body $body | Out-Null
        }
        'LoginSecurity' {
            try {
                $It.OldValue = Get-Summary (Invoke-Meraki -Path "/organizations/$org/loginSecurity") `
                    @('enforceTwoFactorAuth', 'enforcePasswordExpiration', 'passwordExpirationDays', 'enforceIdleTimeout', 'idleTimeoutMinutes')
            } catch {}
            $body = [ordered]@{
                enforceTwoFactorAuth      = [bool]$d.EnforceTwoFactor
                enforcePasswordExpiration = [bool]$d.PasswordExpiration
                enforceIdleTimeout        = [bool]$d.IdleTimeout
            }
            if ($d.PasswordExpiration) { $body.passwordExpirationDays = [int]$d.PasswordExpirationDays }
            if ($d.IdleTimeout)        { $body.idleTimeoutMinutes     = [int]$d.IdleTimeoutMinutes }
            Invoke-Meraki -Method PUT -Path "/organizations/$org/loginSecurity" -Body $body | Out-Null
        }
        'TemplateCreate' {
            $ck = "templates|$org"
            if (-not $script:Cache.ContainsKey($ck)) { $script:Cache[$ck] = @(Invoke-Meraki -Path "/organizations/$org/configTemplates") }
            $existing = @($script:Cache[$ck]) | Where-Object { $_.name -eq $d.Name } | Select-Object -First 1
            if ($existing) {
                $script:Ctx["tpl:$($d.Type)"] = $existing.id
                $It.OldValue = 'exists'
                $It.Note = "already existed, re-used (id $($existing.id))"
            } else {
                $new = Invoke-Meraki -Method POST -Path "/organizations/$org/configTemplates" -Body @{ name = $d.Name; timeZone = $d.TimeZone }
                $script:Ctx["tpl:$($d.Type)"] = $new.id
                $script:Cache.Remove($ck)
                $It.Note = "id $($new.id)"
            }
        }
        'SsidUpdate' {
            $tpl = $script:Ctx['tpl:MR']
            try {
                $ck = "ssids|$tpl"
                if (-not $script:Cache.ContainsKey($ck)) { $script:Cache[$ck] = @(Invoke-Meraki -Path "/networks/$tpl/wireless/ssids") }
                $It.OldValue = (@($script:Cache[$ck]) | Where-Object { "$($_.number)" -eq "$($d.Number)" } | Select-Object -First 1).name
            } catch {}
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/wireless/ssids/$($d.Number)" -Body (New-SsidBody $d.Ssid) | Out-Null
            $script:Cache.Remove("ssids|$tpl")
        }
        'RfCreate' {
            $tpl  = $script:Ctx['tpl:MR']
            $body = New-RfProfileBody $d.Rf
            $existing = @(Invoke-Meraki -Path "/networks/$tpl/wireless/rfProfiles") | Where-Object { $_.name -eq $d.Rf.Name } | Select-Object -First 1
            if ($existing) {
                Invoke-Meraki -Method PUT -Path "/networks/$tpl/wireless/rfProfiles/$($existing.id)" -Body $body | Out-Null
                $script:Ctx["rf:$($d.Kind)"] = $existing.id
                $It.OldValue = 'exists'
                $It.Note = "already existed, settings updated (id $($existing.id))"
            } else {
                $new = Invoke-Meraki -Method POST -Path "/networks/$tpl/wireless/rfProfiles" -Body $body
                $script:Ctx["rf:$($d.Kind)"] = $new.id
                $It.Note = "id $($new.id)"
            }
        }
        'RfDefault' {
            # The default is a flag on the custom profile itself (isIndoorDefault / isOutdoorDefault on
            # PUT /networks/{networkId}/wireless/rfProfiles/{rfProfileId}). The create call does not accept
            # these flags, so it is a separate PUT. Basic Indoor / Basic Outdoor are not modified.
            $tpl  = $script:Ctx['tpl:MR']
            $id   = $script:Ctx["rf:$($d.Kind)"]
            $flag = if ($d.Kind -eq 'Indoor') { 'isIndoorDefault' } else { 'isOutdoorDefault' }
            $It.OldValue = "Basic $($d.Kind) (built-in)"
            try {
                Invoke-Meraki -Method PUT -Path "/networks/$tpl/wireless/rfProfiles/$id" -Body @{ $flag = $true } | Out-Null
            } catch {
                $script:Followups += "RF profile '$($d.Name)' could NOT be set as $($d.Kind.ToLower()) default via the API. Set it in Dashboard " +
                    "(template > Wireless > Radio settings > RF profiles), or assign it to the APs later with Meraki-RfProfileTool-v2.ps1 option [2]."
                throw
            }
            try {
                $check = Invoke-Meraki -Path "/networks/$tpl/wireless/rfProfiles/$id"
                if ($check.$flag -eq $true) { $It.Note = "verified: $flag = true" }
                else { $It.Note = "API accepted the change, but $flag does not read back as true - check in Dashboard" }
            } catch { $It.Note = 'set (could not read back to verify)' }
        }
        'WirelessSettings' {
            $tpl = $script:Ctx['tpl:MR']
            try { $It.OldValue = Get-Summary (Invoke-Meraki -Path "/networks/$tpl/wireless/settings") @('meshingEnabled', 'ipv6BridgeEnabled', 'ledLightsOn') } catch {}
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/wireless/settings" -Body ([ordered]@{
                meshingEnabled = [bool]$d.Meshing; ipv6BridgeEnabled = [bool]$d.Ipv6Bridge; ledLightsOn = [bool]$d.LedLightsOn }) | Out-Null
        }
        'SwitchSettings' {
            $tpl = $script:Ctx['tpl:MS']
            try { $It.OldValue = Get-Summary (Invoke-Meraki -Path "/networks/$tpl/switch/settings") @('vlan', 'useCombinedPower') } catch {}
            $body = [ordered]@{ vlan = [int]$d.ManagementVlan; useCombinedPower = [bool]$d.UseCombinedPower }
            if (@($d.PowerExceptions).Count) {
                $body.powerExceptions = @(@($d.PowerExceptions) | ForEach-Object { [ordered]@{ serial = $_.Serial; powerType = $_.PowerType } })
            }
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/switch/settings" -Body $body | Out-Null
        }
        'SwitchStp' {
            $tpl = $script:Ctx['tpl:MS']
            try { $It.OldValue = Get-Summary (Invoke-Meraki -Path "/networks/$tpl/switch/stp") @('rstpEnabled') } catch {}
            $body = [ordered]@{ rstpEnabled = [bool]$d.RstpEnabled }
            if ($null -ne $d.BridgePriority) {
                $profiles = @()
                try { $profiles = @(Invoke-Meraki -Path "/organizations/$org/configTemplates/$tpl/switch/profiles") } catch {}
                if ($profiles.Count) {
                    $body.stpBridgePriority = @([ordered]@{ switchProfiles = @($profiles | ForEach-Object { $_.switchProfileId }); stpPriority = [int]$d.BridgePriority })
                    $It.Note = "bridge priority applied to $($profiles.Count) switch profile(s)"
                } else {
                    $It.Note = 'bridge priority NOT set: the template has no switch profiles yet - set it after adding switch models'
                    $script:Followups += "STP bridge priority $($d.BridgePriority) was not set on '$($script:A.Templates.Names['MS'])' (no switch profiles yet)."
                }
            }
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/switch/stp" -Body $body | Out-Null
        }
        'AccessPolicy' {
            $tpl = $script:Ctx['tpl:MS']
            $new = Invoke-Meraki -Method POST -Path "/networks/$tpl/switch/accessPolicies" -Body (New-AccessPolicyBody $d)
            $It.Note = "policy number $($new.accessPolicyNumber)"
        }
        'QosRule' {
            $tpl = $script:Ctx['tpl:MS']
            $body = [ordered]@{ vlan = $null; protocol = $d.Protocol; dscp = [int]$d.Dscp }
            if ($null -ne $d.Vlan) { $body.vlan = [int]$d.Vlan }
            if ($d.DstPort) { $body.dstPort = [int]$d.DstPort }
            $new = Invoke-Meraki -Method POST -Path "/networks/$tpl/switch/qosRules" -Body $body
            $It.Note = "rule id $($new.id)"
        }
        'VlansSettings' {
            $tpl = $script:Ctx['tpl:MX']
            try { $It.OldValue = Get-Summary (Invoke-Meraki -Path "/networks/$tpl/appliance/vlans/settings") @('vlansEnabled') } catch {}
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/appliance/vlans/settings" -Body @{ vlansEnabled = [bool]$d.VlansEnabled } | Out-Null
            if ($d.VlansEnabled) { $script:Ctx['mx:vlans'] = $true }
        }
        'VlanCreate' {
            $tpl  = $script:Ctx['tpl:MX']
            $body = New-VlanBody $d
            $existing = $null
            $ck = "vlans|$tpl"
            try {
                if (-not $script:Cache.ContainsKey($ck)) { $script:Cache[$ck] = @(Invoke-Meraki -Path "/networks/$tpl/appliance/vlans") }
                $existing = @($script:Cache[$ck]) | Where-Object { "$($_.id)" -eq "$($d.Id)" } | Select-Object -First 1
            } catch {}
            if ($existing) {
                $It.OldValue = Get-Summary $existing @('name', 'subnet', 'applianceIp')
                Invoke-Meraki -Method PUT -Path "/networks/$tpl/appliance/vlans/$($d.Id)" -Body $body | Out-Null
                $script:Cache.Remove($ck)
                $It.Note = 'existing VLAN updated'
            } else {
                $body.id = "$($d.Id)"
                Invoke-Meraki -Method POST -Path "/networks/$tpl/appliance/vlans" -Body $body | Out-Null
                $script:Cache.Remove($ck)
            }
        }
        'L3Firewall' {
            $tpl = $script:Ctx['tpl:MX']
            try {
                $old = Invoke-Meraki -Path "/networks/$tpl/appliance/firewall/l3FirewallRules"
                $It.OldValue = "$(@($old.rules).Count) rule(s) incl. default"
            } catch {}
            $rules = @(@($d.FirewallRules) | ForEach-Object {
                $r = [ordered]@{ comment = $_.Comment; policy = $_.Policy; protocol = $_.Protocol; srcCidr = $_.SrcCidr; destCidr = $_.DestCidr; syslogEnabled = $false }
                if ($_.Protocol -eq 'tcp' -or $_.Protocol -eq 'udp') { $r.srcPort = 'any'; $r.destPort = $_.DestPort }
                $r
            })
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/appliance/firewall/l3FirewallRules" -Body @{ rules = $rules } | Out-Null
        }
        'ContentFiltering' {
            $tpl  = $script:Ctx['tpl:MX']
            $cats = @((Invoke-Meraki -Path "/networks/$tpl/appliance/contentFiltering/categories").categories)
            $ids = @(); $names = @(); $missing = @()
            foreach ($want in @($d.Categories)) {
                $hit = @($cats | Where-Object { $_.name -ieq $want })
                if (-not $hit) { $hit = @($cats | Where-Object { $_.name -like "*$want*" }) }
                if ($hit) { $ids += @($hit | ForEach-Object { $_.id }); $names += @($hit | ForEach-Object { $_.name }) }
                else { $missing += $want }
            }
            $ids = @($ids | Select-Object -Unique)
            if (-not $ids -and -not @($d.BlockedUrlPatterns).Count) { throw "No category matched: $($missing -join ', ')" }
            $body = [ordered]@{ blockedUrlCategories = $ids; urlCategoryListSize = $d.ListSize }
            if (@($d.BlockedUrlPatterns).Count) { $body.blockedUrlPatterns = @($d.BlockedUrlPatterns) }
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/appliance/contentFiltering" -Body $body | Out-Null
            $It.Note = "blocked: $(@($names | Select-Object -Unique) -join ', ')"
            if ($missing) {
                $It.Note += "; NOT found: $($missing -join ', ')"
                $script:Followups += "Content filtering categories not found: $($missing -join ', ')."
            }
        }
        'SiteToSiteVpn' {
            $tpl = $script:Ctx['tpl:MX']
            try { $It.OldValue = Get-Summary (Invoke-Meraki -Path "/networks/$tpl/appliance/vpn/siteToSiteVpn") @('mode') } catch {}
            $body = [ordered]@{ mode = $d.Mode }
            if ($d.Mode -eq 'spoke') {
                $body.hubs = @(@($d.Hubs) | ForEach-Object { [ordered]@{ hubId = $_.Id; useDefaultRoute = [bool]$d.UseDefaultRoute } })
            }
            Invoke-Meraki -Method PUT -Path "/networks/$tpl/appliance/vpn/siteToSiteVpn" -Body $body | Out-Null
        }
        'NetworkCreate' {
            $nw   = $script:A.Networks
            $body = [ordered]@{ name = $d.Name; productTypes = @($d.ProductType); timeZone = $script:A.Templates.TimeZone }
            if (@($nw.Tags).Count) { $body.tags = @($nw.Tags) }
            $new = Invoke-Meraki -Method POST -Path "/organizations/$org/networks" -Body $body
            $script:Ctx["net:$($d.Name)"] = $new.id
            $script:Cache.Remove("networks|$org")
            $It.Note = "id $($new.id)"
        }
        'NetworkBind' {
            $netId = $script:Ctx["net:$($d.Name)"]
            Invoke-Meraki -Method POST -Path "/networks/$netId/bind" -Body @{ configTemplateId = $script:Ctx["tpl:$($d.Type)"] } | Out-Null
            $script:Cache.Remove("networks|$org")   # isBoundToConfigTemplate changed
        }
        'InventoryClaim' {
            $body = [ordered]@{}
            if (@($d.Serials).Count) { $body.serials = @($d.Serials) }
            if (@($d.Orders).Count)  { $body.orders  = @($d.Orders) }
            Invoke-Meraki -Method POST -Path "/organizations/$org/inventory/claim" -Body $body | Out-Null
            $script:Ctx['claimed'] = $true
        }
        'NetworkClaim' {
            $netId = $script:Ctx["net:$($d.Network)"]
            $resp  = Invoke-Meraki -Method POST -Path "/networks/$netId/devices/claim" -Body @{ serials = @($d.Serials) }
            if ($resp -and $resp.PSObject.Properties['errors'] -and @($resp.errors).Count) {
                $errs = @($resp.errors | ForEach-Object { "$($_.serial): $(@($_.errors) -join ' ')" })
                throw "Some devices were not added: $($errs -join '; ')"
            }
        }
        default { throw "Unknown plan item kind '$($It.Kind)'" }
    }
}

function Get-FailureHint($It, [string]$ErrorText) {
    if ($It.Kind -like 'Org*') { return $null }
    if ($It.Step -like '*template' -and $ErrorText -match '\((400|403|404)\)') {
        return "This setting may not be supported on configuration templates. Configure '$($It.Item)' in Dashboard on the template or on the bound networks."
    }
    if ($It.Kind -eq 'ContentFiltering') { return 'Content filtering needs an MX with an Advanced Security license.' }
    return $null
}

function Invoke-DeployPlan([object[]]$Plan) {
    $script:Ctx       = @{}
    $script:Followups = @()
    $script:OrgName   = $script:A.Org.Name
    $i = 0
    foreach ($it in $Plan) {
        $i++
        Write-Progress -Activity 'Deploying organization' -Status "$($it.Step): $($it.Item)" -PercentComplete (100 * $i / [math]::Max(1, $Plan.Count))
        $it.Time = Get-Date
        $missing = @($it.Requires | Where-Object { $_ -and -not $script:Ctx.ContainsKey($_) })
        if ($missing.Count) {
            $it.Result = "SKIPPED: needs $($missing -join ', ') (an earlier item failed or was not run)"
        } else {
            try {
                Invoke-PlanItem $it
                $it.Result = if ($it.Note) { "OK - $($it.Note)" } else { 'OK' }
            } catch {
                $err = "$_"
                $it.Result = "FAILED: $err"
                $hint = Get-FailureHint $it $err
                if ($hint) { $it.Result += " -- $hint" }
            }
        }
        $color = if ($it.Result -like 'OK*') { 'Green' } elseif ($it.Result -like 'SKIPPED*') { 'DarkYellow' } else { 'Red' }
        Write-Host ("[{0}/{1}] {2} | {3} | {4}: {5}" -f $i, $Plan.Count, $it.Step, $it.Target, $it.Item, $it.Result) -ForegroundColor $color
    }
    Write-Progress -Activity 'Deploying organization' -Completed
}

function Write-DeployLog([object[]]$Plan) {
    $path = Join-Path (Get-Location) ("OrgDeploy_{0}_{1}.csv" -f (Get-SafeName $script:OrgName), $script:RunStamp)
    $Plan | ForEach-Object {
        [pscustomobject]@{
            Timestamp = if ($_.Time) { $_.Time.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
            Org       = $script:OrgName
            Target    = $_.Target
            Item      = $_.Item
            OldValue  = $_.OldValue
            NewValue  = $_.NewValue
            Result    = if ($_.Result) { $_.Result } else { 'Not run' }
        }
    } | ConvertTo-SafeCsvRow | Export-Csv -Path $path -NoTypeInformation -Encoding UTF8
    return $path
}

function Save-Answers {
    # Answers only. Secrets were never stored in $script:A (they are '***'), so the file is safe to share.
    $orgName = if ($script:OrgName) { $script:OrgName } elseif ($script:A.Org) { $script:A.Org.Name } else { 'org' }
    $path = Join-Path (Get-Location) ("OrgDeploy_{0}_{1}.json" -f (Get-SafeName $orgName), $script:RunStamp)
    $doc = [ordered]@{
        Script  = 'Meraki-OrgDeploy'
        Version = 1
        SavedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        Note    = "Secrets are replaced by $script:Mask and must be typed again when these answers are re-used."
    }
    foreach ($k in $script:A.Keys) { $doc[$k] = $script:A[$k] }
    $json = $doc | ConvertTo-Json -Depth 12
    Set-Content -Path $path -Value $json -Encoding UTF8
    return $path
}

#endregion

#region ================= Wizard runner =================

function Read-StepEnd {
    while ($true) {
        $a = "$(Read-Host 'Step done. Enter = next step, R = redo this step, < = previous step, !q = abort')".Trim()
        if ($a -eq '')              { return 'next' }
        if ($a -match '^[rR]$')     { return 'redo' }
        if ($a -eq '<')             { return 'back' }
        if ($a -match '^!q(uit)?$') { return 'abort' }
    }
}

function Invoke-WizardSteps([object[]]$Steps, [int]$Start) {
    # Runs the steps from $Start; returns $true when all are answered, $false when aborted.
    $i   = $Start
    $dir = 1
    while ($i -lt $Steps.Count) {
        if ($i -lt 0) { $i = 0; $dir = 1 }
        $step = $Steps[$i]
        Write-Host ("`n========== Step {0}/{1}: {2} ==========" -f ($i + 1), $Steps.Count, $step.Name) -ForegroundColor Cyan
        Write-Host '(Enter = accept the [default], < = previous step, !q = abort)' -ForegroundColor DarkGray
        $nav = 'next'
        try {
            $r = & $step.Fn
            if (@($r) -contains 'skip') {
                $nav = if ($dir -lt 0) { 'back' } else { 'next' }
            } else {
                $nav = Read-StepEnd
            }
        } catch {
            $msg = "$_"
            if     ($msg -eq 'WIZARD-BACK')  { $nav = 'back' }
            elseif ($msg -eq 'WIZARD-ABORT') { $nav = 'abort' }
            elseif ($msg -eq 'WIZARD-REDO')  { $nav = 'redo' }
            else { Write-Host "Error: $msg" -ForegroundColor Red; $nav = 'redo' }
        }
        switch ($nav) {
            'next'  { $dir = 1;  $i++ }
            'back'  { $dir = -1; if ($i -gt 0) { $i-- } else { $dir = 1 } }
            'redo'  { }
            'abort' { return $false }
        }
    }
    return $true
}

function Invoke-Wizard {
    $script:RunStamp = '{0:yyyyMMdd-HHmmss}' -f (Get-Date)
    $script:OrgName  = ''
    $steps = @(
        [pscustomobject]@{ Name = 'Organization';          Fn = 'Read-StepOrganization' }
        [pscustomobject]@{ Name = 'Organization settings'; Fn = 'Read-StepOrgSettings' }
        [pscustomobject]@{ Name = 'Templates';             Fn = 'Read-StepTemplates' }
        [pscustomobject]@{ Name = 'MR template';           Fn = 'Read-StepMR' }
        [pscustomobject]@{ Name = 'MS template';           Fn = 'Read-StepMS' }
        [pscustomobject]@{ Name = 'MX template';           Fn = 'Read-StepMX' }
        [pscustomobject]@{ Name = 'Networks and claiming'; Fn = 'Read-StepNetworks' }
    )
    $start = 0
    while ($true) {
        if (-not (Invoke-WizardSteps $steps $start)) {
            Write-Host 'Wizard aborted, nothing was changed.' -ForegroundColor Yellow
            if ($script:A.Count -and (Read-YesNo 'Save the answers given so far to a JSON file?' $false)) {
                Write-Host "Answers saved to $(Save-Answers)" -ForegroundColor Green
            }
            return
        }

        $plan = @(New-DeployPlan)
        Show-DeployPlan $plan

        if (Read-YesNo "`nCreate / change everything listed above?" $false) {
            Invoke-DeployPlan $plan
            $ok      = @($plan | Where-Object { $_.Result -like 'OK*' }).Count
            $failed  = @($plan | Where-Object { $_.Result -like 'FAILED*' }).Count
            $skipped = @($plan | Where-Object { $_.Result -like 'SKIPPED*' }).Count

            Write-Host "`n================ Result ================" -ForegroundColor Cyan
            $plan | Format-Table Step, Target, Item, Result -AutoSize -Wrap | Out-Host
            Write-Host "OK: $ok   Failed: $failed   Skipped: $skipped" -ForegroundColor $(if ($failed -or $skipped) { 'Yellow' } else { 'Green' })
            foreach ($f in $script:Followups) { Write-Host "To do: $f" -ForegroundColor Yellow }
            Write-Host "Change log written to $(Write-DeployLog $plan)" -ForegroundColor Green
            Write-Host "Answers written to $(Save-Answers)" -ForegroundColor Green
            return
        }

        if (Read-YesNo 'Nothing changed. Go back and change answers?' $true) {
            $pick = Select-FromMenu -Items $steps -Title 'Go back to step' -AllowBack -Label { param($s) $s.Name }
            if ($pick) { $start = [array]::IndexOf($steps, $pick); continue }
        }
        if (Read-YesNo 'Save the answers to a JSON file for later?' $true) {
            Write-Host "Answers saved to $(Save-Answers)" -ForegroundColor Green
        }
        Write-Host 'Cancelled, nothing changed.' -ForegroundColor Yellow
        return
    }
}

#endregion

#region ================= Main =================

Write-Host '=====================================' -ForegroundColor Cyan
Write-Host '   Meraki Organization Deployment'      -ForegroundColor Cyan
Write-Host '=====================================' -ForegroundColor Cyan

$script:Orgs = @(Connect-Meraki)
if ($script:Orgs.Count -eq 0) {
    Write-Host 'This key has no organizations yet. You can still try to create a new one.' -ForegroundColor Yellow
}

try {
while ($true) {
    Write-Host "`n------------- Main menu -------------" -ForegroundColor Cyan
    if ($script:Loaded) { Write-Host "  Loaded answers: $($script:Loaded.Org.Name) (saved $($script:Loaded.SavedAt))" }
    Write-Host '  [1] Deployment wizard   - deploy a new organization step by step'
    Write-Host '  [2] Load answers        - use a previous OrgDeploy JSON as defaults, then start the wizard'
    Write-Host '  [3] Organizations       - list the organizations of this API key (read-only)'
    Write-Host '  [Q] Quit'
    $choice = Read-Host 'Choice'

    try {
        switch -Regex ($choice) {
            '^1$' { $script:A = [ordered]@{}; $script:Secrets = @{}; Invoke-Wizard }
            '^2$' { if (Import-PreviousAnswers) { $script:Secrets = @{}; Invoke-Wizard } }
            '^3$' { $script:Orgs | Select-Object name, id, url | Sort-Object name | Format-Table -AutoSize | Out-Host }
            '^[qQ]$' { $script:Headers = $null; $script:Secrets = @{}; Write-Host 'Bye.'; return }
            default  { Write-Host 'Invalid choice.' -ForegroundColor Yellow }
        }
    } catch {
        Write-Host "Error: $_" -ForegroundColor Red
    }
}
} finally {
    $script:Headers = $null
    $script:Secrets = $null
    $script:Cache   = @{}
}

#endregion
