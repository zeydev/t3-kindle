# Only manage rules owned by this installation. CheckOnly performs no writes.
param([switch]$RemoveOwned, [int]$ListenPort, [switch]$CheckOnly)
$ErrorActionPreference = 'Stop'
$port = if ($ListenPort) { $ListenPort } elseif ($env:KINDLE_COMPANION_PORT) { [int]$env:KINDLE_COMPANION_PORT } else { 8765 }
if ($port -lt 1 -or $port -gt 65535) { throw 'Invalid port.' }
$name = "Kindle Companion $port"
$owner = "T3 Kindle installer at $PSScriptRoot"
$rules = @(Get-NetFirewallRule -Direction Inbound | Where-Object {
    $_.DisplayName -in @($name, "$name Tailscale")
})
$owned = @($rules | Where-Object { $_.Description -eq $owner })
if ($RemoveOwned) {
    if ($CheckOnly) { throw 'Invalid options.' }
    $owned | Remove-NetFirewallRule
    return
}
$ip = (Get-Content -LiteralPath (Join-Path $PSScriptRoot 'listen-ip.txt') -Raw).Trim()
if ($ip -notmatch '^\d{1,3}(\.\d{1,3}){3}$' -or ([ipaddress]$ip).ToString() -ne $ip) { throw 'Invalid listen address.' }
$vpn = $ip -match '^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.'
if ($vpn) {
    if (-not (Get-NetIPAddress -IPAddress $ip -InterfaceAlias Tailscale -AddressFamily IPv4)) { throw 'Connect Tailscale first.' }
    $label = "$name Tailscale"
    $profile = 'Any'
    $remote = '100.64.0.0/10'
    # Windows can return a dotted subnet mask for a rule created from CIDR.
    $allowedRemote = @($remote, '100.64.0.0/255.192.0.0')
} else {
    if ($ip -notmatch '^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)') { throw 'Expected a private LAN address.' }
    $label = $name
    $profile = 'Private'
    $remote = 'LocalSubnet'
    $allowedRemote = @($remote)
}
if ($rules | Where-Object { $_.Description -ne $owner -and $_.Enabled -eq 'True' }) {
    throw 'Review conflicting Kindle Companion rules in Windows Firewall. No unrelated rule was changed.'
}
if ($CheckOnly) {
    if ($owned.Count -ne 1) { exit 1 }
    $rule = $owned[0]
    $ports = $rule | Get-NetFirewallPortFilter
    $addresses = $rule | Get-NetFirewallAddressFilter
    if ($rule.DisplayName -ne $label -or $rule.Enabled -ne 'True' -or $rule.Action -ne 'Allow' -or
        $rule.Profile -ne $profile -or "$($ports.Protocol)" -ne 'TCP' -or "$($ports.LocalPort)" -ne "$port" -or
        "$($addresses.LocalAddress)" -ne $ip -or "$($addresses.RemoteAddress)" -notin $allowedRemote) { exit 1 }
    if ($vpn -and "$(($rule | Get-NetFirewallInterfaceFilter).InterfaceAlias)" -ne 'Tailscale') { exit 1 }
    exit 0
}
$options = @{}
if ($vpn) { $options.InterfaceAlias = 'Tailscale' }
$owned | Remove-NetFirewallRule
New-NetFirewallRule -Description $owner -DisplayName $label -Direction Inbound -LocalAddress $ip -LocalPort $port -Protocol TCP -Action Allow -Profile $profile -RemoteAddress $remote -Enabled True @options | Out-Null
