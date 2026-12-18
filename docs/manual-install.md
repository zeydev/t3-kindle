# Manual Windows installation

Most people can use [Install.cmd](../README.md#install). Use this route for an existing T3 profile, custom firewall policy or manual configuration.

Start T3 Code on Windows. Use Python 3.11 or newer and a permanent local folder for the complete package. Open PowerShell in the folder with `setup.ps1`. Keep the PC and Kindle on a trusted network.

## Authorize the PC

Run `Renew-Session.cmd` to create and validate a 30-day session. It also works before the first installation. If you manage sessions yourself, the equivalent command for a fresh profile is below. It requires the CLI supplied by T3 Code.

```powershell
$t3Home = if ($env:T3CODE_HOME) { $env:T3CODE_HOME } else { "$HOME\.t3" }
$t3 = Join-Path $t3Home 'bin\t3.cmd'
if (!(Test-Path $t3)) { throw 'Check the T3 Code CLI installation and T3CODE_HOME.' }
if (Test-Path .\t3_bearer.txt) { throw 'A session already exists. Use Renew-Session.cmd.' }
$session = & $t3 auth session issue --label "T3 Kindle" --ttl 30d --token-only `
    --scope orchestration:read --scope orchestration:operate --scope diagnostics:read
if ($LASTEXITCODE -ne 0 -or !$session) { throw 'T3 did not issue a session.' }
Set-Content .\t3_bearer.txt -Value $session.Trim() -Encoding ascii -NoNewline
Remove-Variable session
```

Keep `t3_bearer.txt` on the PC. A separate token in `token.txt` authenticates the Kindle.

## Start the companion

```powershell
# Pick one IPv4 address assigned to this PC. Prefer the Tailscale adapter.
Get-NetIPAddress -AddressFamily IPv4 | Select-Object InterfaceAlias, IPAddress
$ip = Read-Host 'Enter your Tailscale IP or trusted Private LAN IP'
Set-Content .\listen-ip.txt -Value ([ipaddress]$ip).ToString() -Encoding ascii
powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Restart
```

Setup creates the Kindle token if missing, installs a Startup shortcut and checks that the local companion responds. This local check alone cannot verify T3 access. Run `Check-Setup.cmd` for the authenticated check. To print private configuration lines again without changing Startup, processes or the firewall, use `setup.ps1 -ConfigOnly`. This option still creates a Kindle token if none exists.

Run the firewall script in an administrator PowerShell if you need the default LAN rule. Elevated manual setup already runs this script.

```powershell
powershell -ExecutionPolicy Bypass -File .\add-firewall.ps1
```

The script restricts the rule to the selected Tailscale adapter or to the local subnet on the Private Windows profile. LAN mode exposes the token and chats in clear text. Check for broad rules left by earlier installations, including rules for Python.

## Configure the Kindle

Copy the entire `agentcompanion.koplugin` folder into `koreader/plugins/` on the Kindle. Create `config.lua` inside the copied plugin folder as plain text. Paste the matching configuration line printed by setup, replacing any address placeholder with your PC's private LAN IPv4 address.

```lua
return { base_url = "http://<PC-LAN-IP>:8765/<KINDLE-TOKEN>" }
```

See the [example config](../agentcompanion.koplugin/config.example.lua) for multiple profiles and [Tailscale](../TAILSCALE-SETUP.md) for remote access. Eject the Kindle and [open the plugin](koreader.md#4-open-t3-kindle-for-the-first-time).
