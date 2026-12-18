function Find-CompanionPython {
    $candidates = @(
        Get-ChildItem -Path "$env:LOCALAPPDATA\Python\pythoncore-*\python.exe" -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | Select-Object -ExpandProperty FullName
        Get-Command python.exe,py.exe -All -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty Source
    )
    foreach ($candidate in $candidates) {
        try {
            $exe = & $candidate -c "import sys; print(sys.executable) if sys.version_info >= (3,11) else sys.exit(1)" 2>$null
            if ($LASTEXITCODE -eq 0 -and $exe -and (Test-Path -LiteralPath $exe -PathType Leaf)) {
                return $exe
            }
        } catch { continue }
    }
    throw 'Python 3.11 or newer was not found.'
}
