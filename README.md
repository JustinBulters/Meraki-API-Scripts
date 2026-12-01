# Meraki API Scripts

PowerShell scripts for the Cisco Meraki Dashboard API.

All scripts ask for the API key interactively and never store it on disk.
They run on Windows PowerShell 5.1 and PowerShell 7+.

## Scripts

| Script | What it does |
|---|---|
| [`scripts/Meraki-RfProfileTool.ps1`](scripts/Meraki-RfProfileTool.ps1) | Interactive RF profile tool: report which RF profile every AP uses, assign a template RF profile to all APs in its bound networks, and copy RF profiles between organizations, templates and networks. |

## Usage

```powershell
.\scripts\Meraki-RfProfileTool.ps1
```

Reports and change logs are written as CSV files to the current folder. These are ignored by git, because they contain serial numbers and network names.
