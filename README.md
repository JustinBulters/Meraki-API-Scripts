# Meraki API Scripts

PowerShell scripts for the Cisco Meraki Dashboard API.

All scripts ask for the API key interactively and never store it on disk.
They run on Windows PowerShell 5.1 and PowerShell 7+. Each script is one self-contained `.ps1` file.

Every script is menu-driven:

- **(read-only)** options only send GET requests.
- **Change** options show a preview, ask for confirmation (default No), and write a change log CSV.

## Scripts

### Reports (read-only)

| Script | What it does |
|---|---|
| [`Meraki-DeviceInventory.ps1`](scripts/Meraki-DeviceInventory.ps1) | Inventory of every device in one or all organizations (model, serial, network, tags, firmware, status, IPs), plus counts per model and type. |
| [`Meraki-DeviceStatusReport.ps1`](scripts/Meraki-DeviceStatusReport.ps1) | Devices that are offline, alerting or dormant, with when each was last seen. Can be filtered by network and product type. |
| [`Meraki-LicenseReport.ps1`](scripts/Meraki-LicenseReport.ps1) | License overview (co-term, per-device and subscription), licenses that expire within N days, and end-of-sale / end-of-support status. |
| [`Meraki-ClientReport.ps1`](scripts/Meraki-ClientReport.ps1) | Clients per network over a chosen time span, and the top 20 clients by usage. |
| [`Meraki-UplinkHealthReport.ps1`](scripts/Meraki-UplinkHealthReport.ps1) | MX/Z/MG uplink status, loss and latency. Flags devices running on a backup or cellular uplink. |
| [`Meraki-AdminAudit.ps1`](scripts/Meraki-AdminAudit.ps1) | Dashboard admins: admins without 2FA, inactive admins, and a cross-organization matrix. |
| [`Meraki-ChangeLogExport.ps1`](scripts/Meraki-ChangeLogExport.ps1) | Exports the configuration change log for a date range. Can be filtered by admin and network. |
| [`Meraki-WirelessHealthReport.ps1`](scripts/Meraki-WirelessHealthReport.ps1) | Per AP: channel utilization, client count, connection failures and RF profile. |
| [`Meraki-OutdoorApReport.ps1`](scripts/Meraki-OutdoorApReport.ps1) | Shows in which organizations, networks and templates outdoor APs are used, with model, status, RF profile and address. Outdoor is detected by model (editable list). |
| [`Meraki-SnmpReport.ps1`](scripts/Meraki-SnmpReport.ps1) | SNMP per organization (Dashboard polling) and per network (device polling): enabled, v2c/v3, community string, v3 user, authentication and privacy. |
| [`Meraki-PoeReport.ps1`](scripts/Meraki-PoeReport.ps1) | PoE energy use per switch and per port, and the top consumers. |

### Wireless

| Script | What it does |
|---|---|
| [`Meraki-RfProfileTool.ps1`](scripts/Meraki-RfProfileTool.ps1) | Reports which RF profile every AP uses. Assigns a template RF profile to all APs in its bound networks, and copies RF profiles between organizations, templates and networks. Legacy: use v2 below. |
| [`Meraki-RfProfileTool-v2.ps1`](scripts/Meraki-RfProfileTool-v2.ps1) | Faster version of the RF profile tool: reads all AP RF profiles with one org-wide call and runs lookups and changes in parallel (`-MaxParallel`). Same menus and logs. |
| [`Meraki-SsidTool.ps1`](scripts/Meraki-SsidTool.ps1) | Views SSIDs. Copies SSIDs between networks, templates and organizations. Changes a PSK, or turns an SSID on or off, across many networks. |
| [`Meraki-ApNamingTool.ps1`](scripts/Meraki-ApNamingTool.ps1) | Bulk-renames and re-tags devices from a CSV or a naming pattern (`{network}-AP-{nr:2}`), and adds or removes tags. |

### Switching

| Script | What it does |
|---|---|
| [`Meraki-SwitchPortTool.ps1`](scripts/Meraki-SwitchPortTool.ps1) | Report of all switch ports. Bulk-edits ports by range, tag or VLAN, or from an edited CSV. |
| [`Meraki-SwitchPortCopy.ps1`](scripts/Meraki-SwitchPortCopy.ps1) | Copies the port configuration from one switch to others. Saves a switch's port configuration to JSON and restores it later. |

### Organization admin

| Script | What it does |
|---|---|
| [`Meraki-OrgDeploy.ps1`](scripts/Meraki-OrgDeploy.ps1) | Wizard that deploys a new organization. It creates a template per device type (MR / MS / MX) and asks every important question along the way. It also creates a custom RF profile and makes it the default, so the built-in Basic profiles are not touched. |
| [`Meraki-FirmwareTool.ps1`](scripts/Meraki-FirmwareTool.ps1) | Firmware report, and scheduling or rescheduling upgrades for many networks. Bulk-sets upgrade windows. |
| [`Meraki-NetworkBulkCreate.ps1`](scripts/Meraki-NetworkBulkCreate.ps1) | Creates networks from a CSV: binds them to a template, claims serials and sets addresses. Includes a dry-run validation. |
| [`Meraki-TemplateBindingTool.ps1`](scripts/Meraki-TemplateBindingTool.ps1) | Template binding report. Binds, unbinds or rebinds networks in bulk. |
| [`Meraki-AlertSettingsCopy.ps1`](scripts/Meraki-AlertSettingsCopy.ps1) | Views alert settings. Copies them between networks, templates and organizations, and remaps webhook servers. |
| [`Meraki-ConfigBackup.ps1`](scripts/Meraki-ConfigBackup.ps1) | Backs up network and template configuration to JSON. Compares two backups, or two live networks. |

Security appliance (MX) scripts are planned in [PLAN.md](PLAN.md).

### Speed

The scripts use org-wide API calls where Meraki offers them. Where a call per network, switch or
port is unavoidable, the scripts that need it run those calls in parallel. Set how many run at once
with `-MaxParallel` (1-10, default 6). Meraki allows about 10 calls per second per organization: all calls
share one pacer that stays just under that, so rate-limit (429) errors are rare. If one happens anyway
(for example because another tool uses the API at the same time), all calls pause for Meraki's
`Retry-After` time and the call is retried automatically.

## Getting started

### 1. Get an API key

1. In the Meraki Dashboard, open **your profile** (top right) → **My profile**.
2. Under **API access**, click **Generate new API key** and copy it. The Dashboard shows the key only once.
3. Make sure API access is enabled for the organization: **Organization → Settings → Dashboard API access**.

The key has the same rights as the Dashboard admin account it belongs to. Give each script only what it needs:

| Scripts | Admin access needed |
|---|---|
| Reports (read-only), and the read-only options of the other scripts | **Read-only** organization admin |
| Change options (Wireless, Switching, Organization admin) | **Full** organization admin, or full network admin for the networks you change |

The safest way is to create a separate Dashboard admin with read-only access and use that key for the report scripts.
Keep a full-access key for the times you actually make changes, and revoke keys you no longer use.

### 2. Allow the scripts to run

Windows blocks `.ps1` files that were downloaded from the internet. After downloading or cloning the repo, run this once in the repo folder:

```powershell
Get-ChildItem .\scripts\*.ps1 | Unblock-File
```

If PowerShell still refuses to run scripts, allow local and signed scripts for your user account only:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

### 3. Run a script

```powershell
.\scripts\Meraki-DeviceInventory.ps1
```

Reports, change logs, JSON exports and `MerakiBackup_*` folders are written to the current folder. They are ignored by git, because they contain serial numbers, network names and configuration.

### Rate limits

The Meraki Dashboard API allows about 10 requests per second per organization. The scripts handle this for you: when the API answers with HTTP 429 (too many requests), they wait and retry.
Large organizations can still take a while, and other API integrations on the same organization share the same limit.

## Status

On 2026-12-10 the **read-only options** of every script were run against 4 live organizations
(1,241 devices: access points and MS / Catalyst switches) on Windows PowerShell 5.1 and PowerShell 7.
A test harness answered the menus and blocked every request other than GET, so nothing was changed.
The **change options were not run**: try each change option on a test network or organization first.

| Script | Read-only options tested live | Result |
|---|---|---|
| `Meraki-DeviceInventory.ps1` | 1, 2, 3 | OK |
| `Meraki-DeviceStatusReport.ps1` | 1, 2 | OK |
| `Meraki-LicenseReport.ps1` | 1, 2 | OK after fixes (co-term, subscription) |
| `Meraki-ClientReport.ps1` | 1, 2 | OK after fix |
| `Meraki-UplinkHealthReport.ps1` | 1, 2 | Runs; not verified with data (no MX / Z / MG in the test orgs) |
| `Meraki-AdminAudit.ps1` | 1, 2, 3, 4 | OK |
| `Meraki-ChangeLogExport.ps1` | 1 | OK after fix |
| `Meraki-WirelessHealthReport.ps1` | 1, 2, 3 | OK |
| `Meraki-OutdoorApReport.ps1` | 1, 2 | OK |
| `Meraki-PoeReport.ps1` | 1 | OK |
| `Meraki-SnmpReport.ps1` | 1, 2 | OK |
| `Meraki-RfProfileTool.ps1` | 1 (view) | OK |
| `Meraki-RfProfileTool-v2.ps1` | 1 (view) | OK |
| `Meraki-SsidTool.ps1` | 1 (view) | OK |
| `Meraki-ApNamingTool.ps1` | 1 (export) | OK |
| `Meraki-SwitchPortTool.ps1` | 1 (report) | OK |
| `Meraki-SwitchPortCopy.ps1` | 2 (save to JSON) | OK |
| `Meraki-OrgDeploy.ps1` | 3 (list organizations) | OK |
| `Meraki-FirmwareTool.ps1` | 1 (report) | OK |
| `Meraki-NetworkBulkCreate.ps1` | 1 (template), 2 (validate) | OK |
| `Meraki-TemplateBindingTool.ps1` | 1 (report) | OK |
| `Meraki-AlertSettingsCopy.ps1` | 1 (view) | OK |
| `Meraki-ConfigBackup.ps1` | 1 (backup), 3 (compare live) | OK. Option 2 (compare two backups on disk) not run |

Fixed during this test:

- **All scripts:** paging could loop forever when the API kept returning a `next` link to a page it had
  already sent (the change log does this). Paging now stops there.
- **ChangeLogExport:** hung on every organization with changes; now pages back in time and drops duplicates.
- **LicenseReport:** crashed on inventory devices that are not in a network, showed no co-term expiry date,
  and showed only an error for organizations on subscription licensing. Subscriptions (status, dates, seats)
  are now part of the report.
- **ClientReport:** both reports failed on PowerShell 7 because of how first/last-seen times were read.

Ran a script successfully against a real organization? Open an issue with the script name and your PowerShell version, so this table can be updated.

## Security

Found a security problem, for example a script that leaks an API key or writes sensitive data where it shouldn't? Please don't open a public issue. See [SECURITY.md](SECURITY.md).

## How these scripts were made

These scripts were written with AI assistance (Claude Code). I designed them, chose the API
endpoints and safety rules (read-only by default, preview, confirmation, change log), and
reviewed the code. As with any script from the internet, read it and test it on a lab
network or organization before using it in production.

## Disclaimer

This project is not affiliated with, endorsed by, or supported by Cisco Systems or Cisco Meraki.
"Meraki" is a trademark of Cisco Systems, Inc.

These scripts make changes to live network configurations. They are provided as-is, without
warranty of any kind (see [LICENSE](LICENSE)). Always test change options on a lab network or organization
first, and use an API key with the minimum access level needed. A read-only key is enough
for all report scripts.

## License

[MIT](LICENSE) © 2026 Justin Bulters. You can use, change and share these scripts, also commercially, as long as you keep the copyright and license notice.
