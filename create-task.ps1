# Alternative launcher (scheduled task, BelowNormal priority — slower;
# the Startup-folder guard in companion-guard.ps1 is the recommended
# path, see README Notes). R21: relative paths, python from PATH.
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$action = 'cmd /c cd /d "' + $dir + '" && python -u companion.py >> companion-task.log 2>&1'
& schtasks.exe /create /tn KindleCompanion /tr $action /sc ONLOGON /rl LIMITED /f
& schtasks.exe /query /tn KindleCompanion /fo LIST > (Join-Path $dir 'create-task-result.txt') 2>&1
