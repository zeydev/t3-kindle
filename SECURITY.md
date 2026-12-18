# Security

Security fixes target the latest release. If you have version 1.1.0 or earlier, update the computer and Kindle together before connecting. Older plugins put credentials in remote request URLs.

## Report a problem privately

Use **Security > Report a vulnerability** on the [repository](https://github.com/zeydev/t3-kindle/security) when available. Include the affected version, impact and steps using fictional data. If the button is missing, open a general issue asking the maintainer to enable private reporting. Keep all technical details private until you have a private channel. Never attach credentials, configuration, chat transcripts, database files or raw logs.

## Verify the download

Download both T3-Kindle.zip and T3-Kindle.zip.sha256 from the same [release](https://github.com/zeydev/t3-kindle/releases/latest). On Mac, [verify with shasum](docs/macos.md#verify-the-zip). In PowerShell, open the download folder and run the following before extracting.

```powershell
$expected = ((Get-Content .\T3-Kindle.zip.sha256 -Raw).Trim() -split '\s+')[0]
if ($expected -notmatch '^[0-9a-fA-F]{64}$' -or (Get-FileHash .\T3-Kindle.zip -Algorithm SHA256).Hash -ne $expected) {
    throw 'Checksum mismatch. Do not install.'
}
'Checksum matches'
```

A matching checksum checks the file against the release manifest. It cannot establish who published both files. Use the original project page.

## Network access

- Prefer [Tailscale](TAILSCALE-SETUP.md) and limit access in your tailnet policy. The proxy runs locally on the Kindle. If it is unavailable, the plugin stops instead of switching to LAN.
- Direct LAN is unencrypted. Use only on a trusted home network with the Windows Private profile. Never expose the port to the internet. A token holder with network access can read chats, run agents, respond to approvals and change thread settings.
- Install in a folder writable only by your account and trusted administrators. Approve elevation only for the firewall script. Review Windows Firewall for overlapping Python or third-party rules. Check-Setup.cmd checks the named companion rule, not every policy on the machine.
- Keep the Kindle's screen lock enabled. Use only trusted plugins and settings. KOReader executes config.lua as code.
- See [lost device or exposed credentials](PRIVACY.md#lost-device-or-exposed-credentials) for recovery.
