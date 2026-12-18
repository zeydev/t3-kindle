# Run with powershell -ExecutionPolicy Bypass -File .\setup.ps1
# ConfigOnly skips the firewall, Startup and process changes.
param([switch]$ConfigOnly, [switch]$Guided, [switch]$Restart, [switch]$Uninstall)
$ErrorActionPreference = 'Stop'
$wd = $PSScriptRoot
$port = if ($env:KINDLE_COMPANION_PORT) { [int]$env:KINDLE_COMPANION_PORT } else { 8765 }
$stopFile = Join-Path $wd 'companion-stop.flag'
if (-not $ConfigOnly) {
    $startup = [Environment]::GetFolderPath('Startup')
    $vbsSrc = Join-Path $wd 'companion-guard-startup.vbs'
    $lnkDst = Join-Path $startup 'T3 Kindle Companion.lnk'
    $wsShell = New-Object -ComObject WScript.Shell
    $sc = $wsShell.CreateShortcut($lnkDst)
    $linkExists = Test-Path -LiteralPath $lnkDst
    if ($linkExists -and ($sc.Arguments.Trim('"') -ne $vbsSrc)) {
        throw 'A different installation owns the Startup shortcut. Run this command in its original folder.'
    }
    if ($Restart -or $Uninstall) {
        Set-Content -LiteralPath $stopFile -Value 'stop' -Encoding ascii
        $free = $false
        for ($i=0; $i -lt 24; $i++) {
            try {
                $handle = [IO.File]::Open((Join-Path $wd 'companion-guard.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
                $handle.Dispose()
                $free = $true
                break
            } catch [IO.IOException] { Start-Sleep -Milliseconds 400 }
        }
        if ($Uninstall -and $linkExists) { Remove-Item -LiteralPath $lnkDst }
        if (-not $free) { throw 'Older guard still running. Sign out and back in, then retry.' }
        if ($Uninstall) { Write-Host 'Startup disabled for this installation.'; return }
    }
    if (Test-Path -LiteralPath $stopFile) { Remove-Item -LiteralPath $stopFile }
}
$tokenFile = Join-Path $wd 'token.txt'
if (Test-Path -LiteralPath $tokenFile) {
    $token = ([string](Get-Content -LiteralPath $tokenFile -Raw)).Trim()
    if ($token -notmatch '^[A-Za-z0-9._~-]+$') {
        throw 'Existing token.txt is empty or contains invalid URL characters. It was left unchanged.'
    }
} else {
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    $bytes = New-Object byte[] 24
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $token = [Convert]::ToBase64String($bytes).Replace('+','-').Replace('/','_')
    Set-Content -LiteralPath $tokenFile -Value $token -Encoding ascii -NoNewline
}

$lanIp = Get-NetIPConfiguration -ErrorAction SilentlyContinue |
    Where-Object { $_.IPv4DefaultGateway } |
    ForEach-Object { $_.IPv4Address.IPAddress } |
    Where-Object { $_ -match '^(192\.168\.|10\.|172\.(1[6-9]|2[0-9]|3[01])\.)' } |
    Select-Object -First 1
if (-not $lanIp) { $lanIp = '<YOUR-PC-LAN-IP>' }

$listenFile = Join-Path $wd 'listen-ip.txt'
if (Test-Path -LiteralPath $listenFile) { $lanIp = (Get-Content -LiteralPath $listenFile -Raw).Trim() }
if (-not $ConfigOnly) {
    if (-not $Guided -and -not (Test-Path -LiteralPath $listenFile)) {
        throw 'Select a connection with Install.cmd or follow docs/manual-install.md first.'
    }
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $Guided -and $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        & (Join-Path $wd 'add-firewall.ps1')
    } elseif (-not $Guided) {
        Write-Host "If the Kindle cannot connect, run add-firewall.ps1 from an administrator PowerShell."
    }
    # 3. Startup launcher + start now
    # A SHORTCUT (not a copy): the VBS derives the guard path from its
    # own folder, so it must run from the repo folder. Copying it into
    # Startup would point it at the wrong directory.
    $sc.TargetPath = Join-Path $env:WINDIR 'System32\wscript.exe'
    $sc.Arguments = "`"$vbsSrc`""
    $sc.WorkingDirectory = $wd
    $sc.WindowStyle = 7
    $sc.Description = 'T3 Kindle companion guard'
    $sc.Save()
    Write-Host "[ok] Startup launcher installed: $lnkDst"

    $guard = Join-Path $wd 'companion-guard.ps1'
    # The installation lock makes concurrent logon and setup runs safe.
    Start-Process powershell.exe -ArgumentList "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$guard`"" -WindowStyle Hidden
    $ready = $false
    for ($i = 0; $i -lt 12; $i++) {
        Start-Sleep -Milliseconds 500
        try {
            $sync = Invoke-RestMethod -Uri "http://127.0.0.1:${port}/api/sync" -Headers @{ Authorization = "Bearer $token" } -MaximumRedirection 0 -TimeoutSec 2 -ErrorAction Stop
            if ($null -ne $sync.version -and $sync.deviceAddress -eq $lanIp) { $ready = $true; break }
        } catch { continue }
    }
    if (-not $ready) {
        throw "No matching companion answered on port $port. Check companion-guard.log and port ownership."
    }
    Write-Host "[ok] Companion responded on port $port."
}
if (-not (Test-Path -LiteralPath (Join-Path $wd 't3_bearer.txt'))) {
    Write-Host 'Save the scoped T3 session token in t3_bearer.txt next to companion.py.'
}
if ($Guided) { return }
if ($lanIp -like '100.*') {
    Write-Host 'Private Tailscale configuration. Do not share this line.'
    Write-Host ('return { base_url = "http://' + $lanIp + ':' + $port + '/' + $token + '", proxy = "http://127.0.0.1:1056" }')
    return
}
Write-Host 'Private Kindle config.lua for LAN access. Do not share these lines.'
Write-Host ('return { base_url = "http://' + $lanIp + ':' + $port + '/' + $token + '" }')
Write-Host 'Alternatively, for Tailscale replace the PC address in this line.'
Write-Host ('return { base_url = "http://<PC-TAILNET-IP>:' + $port + '/' + $token + '", proxy = "http://127.0.0.1:1056" }')
