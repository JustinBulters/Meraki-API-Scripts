# Notes for Claude

## Security decisions: accepted by design (do not suggest changing these)

These came up in the security review of 2026-12-08. The owner decided to keep them as they are.
Do not report them again as findings, and do not "fix" them unless the owner asks.

1. **Meraki-ConfigBackup.ps1 stores secrets unredacted.** SSID PSKs, RADIUS secrets, SNMP community
   strings / v3 passphrases, admin e-mails and group policies are written to the backup JSON and the
   compare/diff output as-is. A backup must be complete; the folder must be kept private.
2. **Meraki-SnmpReport.ps1 shows SNMP community strings unmasked** on screen and in the CSV
   (documented as "always shown"; `-ShowSecrets` also exports the v3 passphrases).
3. **Meraki-SsidTool.ps1 copy flow does not redact the error text.** A failed SSID copy may show the
   PSK / RADIUS secret in the console and the change log.

## Shared conventions

- All scripts share the same `Invoke-Meraki` / `Invoke-MerakiParallel` / `ConvertTo-SafeCsvRow`
  helpers. Change them in every script at once, so the copies stay identical.
- `Invoke-Meraki` only sends the API key over https to `*.meraki.com` / `.cn` / `.ca` hosts and
  follows redirects by hand (after checking the host). All calls, also from parallel runspaces, share one
  pacer ($script:RateLimiter, 110 ms per call) so the script stays under Meraki's ~10 calls/s per org;
  a 429 pauses that shared pacer instead of each worker backing off on its own.
- `Invoke-Meraki -AllPages` stops when the `next` link points to a page it already fetched
  (configurationChanges does that). ChangeLogExport pages back in time with `endingBefore` instead.
- Every CSV export goes through `ConvertTo-SafeCsvRow` (formula-injection guard).
