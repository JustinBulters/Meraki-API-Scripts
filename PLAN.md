# Plan: Security Appliance (MX) scripts

These scripts are planned but not built yet. They follow the same rules as the rest of the repo:

- One PowerShell `.ps1` file per script. It runs on Windows PowerShell 5.1 and PowerShell 7+.
- The API key is asked for on every run and is never stored.
- Menus include read-only "View" options and "Change" options.
- Change options always show a preview, ask for confirmation (default No), and write a change log CSV.
- Reports are exported as CSV to the current folder.

## 1. `Meraki-MxFirewallTool.ps1` - firewall rules

| Option | Type | What it does |
|---|---|---|
| Export | read-only | L3 outbound rules, L7 rules, inbound rules, port forwarding, 1:1 NAT, and cellular firewall rules per network or template, exported to CSV. |
| Compare | read-only | Compares two networks or templates rule by rule and shows rules that were added, removed or changed. |
| Copy | change | Copies a rule set (L3 / L7 / inbound) from a source network or template to one or more targets, in the same org or another org (second API key). Choose between replacing the target rules or adding to them at the top or bottom. |
| Import | change | Imports L3 rules from a CSV that was made with Export. |

Endpoints:
- `GET/PUT /networks/{id}/appliance/firewall/l3FirewallRules`
- `GET/PUT /networks/{id}/appliance/firewall/l7FirewallRules`
- `GET/PUT /networks/{id}/appliance/firewall/inboundFirewallRules`
- `GET/PUT /networks/{id}/appliance/firewall/portForwardingRules`
- `GET/PUT /networks/{id}/appliance/firewall/oneToOneNatRules`
- `GET/PUT /networks/{id}/appliance/firewall/cellularFirewallRules`

Notes:
- The default allow rule at the end of the L3 list is added by the API itself. Remove it before a PUT.
- Policy objects and groups (`/organizations/{id}/policyObjects`) have different IDs in each org. A copy between orgs must map them by name, or create the objects that are missing.

## 2. `Meraki-MxVlanTool.ps1` - VLANs and DHCP

| Option | Type | What it does |
|---|---|---|
| Report | read-only | VLAN ID, name, subnet, appliance IP, DHCP mode, DHCP options, reserved ranges and fixed IP assignments per network, exported to CSV. |
| Overlap check | read-only | Finds subnets that overlap between networks in an org. This matters for site-to-site VPN. |
| Copy | change | Copies VLANs from a source to targets. You can change the subnet per target, for example with the pattern `10.{site}.x.0/24`. |
| Bulk DHCP edit | change | Changes DNS servers, lease time or DHCP options on many VLANs at the same time. |

Endpoints:
- `GET/PUT /networks/{id}/appliance/vlans/settings`
- `GET/POST /networks/{id}/appliance/vlans`
- `GET/PUT/DELETE /networks/{id}/appliance/vlans/{vlanId}`
- `GET /organizations/{id}/appliance/vlans` (org-wide; check if this is available)

## 3. `Meraki-MxVpnOverview.ps1` - site-to-site VPN

| Option | Type | What it does |
|---|---|---|
| Overview | read-only | VPN mode (hub, spoke or none) per network, the hubs of each spoke, the subnets in VPN, and the peer status. Exported to CSV. |
| Status | read-only | Peers that are unreachable, and the latency and loss of each peer. |
| Topology | read-only | A text overview of hubs and their spokes. |
| Bulk change | change | Sets the VPN mode and hubs for selected spokes, and turns `useVpn` on or off per subnet. |

Endpoints:
- `GET/PUT /networks/{id}/appliance/vpn/siteToSiteVpn`
- `GET /organizations/{id}/appliance/vpn/statuses`
- `GET /organizations/{id}/appliance/vpn/stats`
- `GET/PUT /organizations/{id}/appliance/vpn/thirdPartyVPNPeers` (report only; never export the secrets)

## 4. Later ideas

- **Content filtering and threat protection report and copy:** `/appliance/contentFiltering` and `/appliance/security/intrusion|malware`.
- **Traffic shaping report and copy:** `/appliance/trafficShaping/*`.
- **Uplink settings report:** `/appliance/uplinks/settings` and `/appliance/uplinks/usageHistory`.
- **Restore for `Meraki-ConfigBackup.ps1`:** restore MX areas (VLANs, firewall, VPN) from a backup folder, with a preview and confirmation.

## Order

1. VLAN tool. Its report and overlap check are needed before VPN changes can be made safely.
2. Firewall tool.
3. VPN overview.
4. Later ideas, as needed.
