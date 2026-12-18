param([ValidateSet('install','check','update','uninstall','renew')][string]$Action = 'install')
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'python-path.ps1')
try { $python = Find-CompanionPython }
catch { Write-Host 'Install Python 3.11+ from https://www.python.org/downloads/windows/ and retry.'; exit 1 }
Write-Host '[OK] Python 3.11 or newer'
& $python -B (Join-Path $PSScriptRoot 'installer.py') $Action
exit $LASTEXITCODE
