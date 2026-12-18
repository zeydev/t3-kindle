"""Run the read-only firewall validator with fake Windows rules only."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
mock = r"""
function Get-NetFirewallRule {
    param($Direction)
    if ($Direction -ne "Inbound") { throw "Direction" }
    [pscustomobject]@{ DisplayName=$label; Description=$owner; Enabled='True'; Action='Allow'; Profile=$testProfile }
}
function Get-NetFirewallPortFilter { process { [pscustomobject]@{ Protocol=$protocol; LocalPort=8765 } } }
function Get-NetFirewallAddressFilter { process { [pscustomobject]@{ LocalAddress=$testIP; RemoteAddress=$scope } } }
function Get-NetFirewallInterfaceFilter { process { [pscustomobject]@{ InterfaceAlias=$alias } } }
function Get-NetIPAddress { return $true }
function Remove-NetFirewallRule { throw 'Unexpected write' }
function New-NetFirewallRule { throw 'Unexpected write' }
"""
with tempfile.TemporaryDirectory() as tmp:
    folder = Path(tmp)
    script = folder / "mock.ps1"
    original = (root / "add-firewall.ps1").read_text()
    for vpn, profile, remote, protocol, alias, expected in [
        (False, "Private", "LocalSubnet", "TCP", "Any", 0),
        (False, "Any", "LocalSubnet", "TCP", "Any", 1),
        (False, "Private", "Any", "TCP", "Any", 1),
        (False, "Private", "LocalSubnet", "UDP", "Any", 1),
        (True, "Any", "100.64.0.0/10", "TCP", "Tailscale", 0),
        (True, "Any", "100.64.0.0/255.192.0.0", "TCP", "Tailscale", 0),
        (True, "Any", "100.64.0.0/255.128.0.0", "TCP", "Tailscale", 1),
        (True, "Any", "100.64.0.0/10", "TCP", "Wi-Fi", 1),
    ]:
        ip = "100.64.0.7" if vpn else "192.168.1.42"
        (folder / "listen-ip.txt").write_text(ip)
        label = "Kindle Companion 8765" + (" Tailscale" if vpn else "")
        fixture = mock + f"""
$label='{label}'
$testProfile='{profile}'
$testIP='{ip}'
$scope='{remote}'
$protocol='{protocol}'
$alias='{alias}'
"""
        script.write_text(original.replace("$rules = @(", fixture + "$rules = @(", 1))
        result = subprocess.run(["powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy",
                                 "Bypass", "-File", str(script), "-CheckOnly", "-ListenPort", "8765"],
                                capture_output=True, timeout=15)
        assert not result.stderr and result.returncode == expected, (profile, remote, alias, result.stderr)
print("PASS firewall policy, eight mocked Windows cases")
