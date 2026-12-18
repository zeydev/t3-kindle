# One supervisor per installation. Never enumerate or terminate other apps.
$ErrorActionPreference = 'Stop'
$wd = $PSScriptRoot
$scriptPath = Join-Path $wd 'companion.py'
$guardLog = Join-Path $wd 'companion-guard.log'
$port = if ($env:KINDLE_COMPANION_PORT) { [int]$env:KINDLE_COMPANION_PORT } else { 8765 }

function Write-GuardStatus([string]$Message) {
    Add-Content -LiteralPath $guardLog -Value ("$(Get-Date -Format s) $Message")
}

. (Join-Path $wd 'python-path.ps1')
$stopFile = Join-Path $wd 'companion-stop.flag'

try {
    $lock = [IO.File]::Open((Join-Path $wd 'companion-guard.lock'), 'OpenOrCreate', 'ReadWrite', 'None')
} catch [IO.IOException] {
    if (($_.Exception.HResult -band 65535) -ne 32) { throw }
    return
}
try {
    $python = Find-CompanionPython
    $waiting = $false
    while (-not (Test-Path -LiteralPath $stopFile)) {
        $listeners = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        if ($listeners.Port -contains $port) {
            if (-not $waiting) { Write-GuardStatus "Port $port in use. Waiting for it to become free." }
            $waiting = $true
        } else {
            $waiting = $false
            $child = Start-Process -FilePath $python -ArgumentList "-u -B ""$scriptPath"" --guard" -WorkingDirectory $wd -PassThru -WindowStyle Hidden
            Write-GuardStatus "Started companion PID $($child.Id)"
            while (-not $child.WaitForExit(1000)) {
                if (Test-Path -LiteralPath $stopFile) {
                    # Only stop the child held by this guard's own process handle.
                    if (-not $child.HasExited) { $child.Kill() }
                    $child.WaitForExit()
                    break
                }
            }
            if (Test-Path -LiteralPath $stopFile) { $child.Dispose(); break }
            Write-GuardStatus "Companion exited ($($child.ExitCode)). Retrying."
            $child.Dispose()
        }
        Start-Sleep -Seconds 4
    }
} catch {
    Write-GuardStatus $_.Exception.Message
    throw
} finally {
    $lock.Dispose()
}
