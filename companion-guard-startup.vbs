' Starts the hidden Kindle companion guard at logon (normal priority,
' unlike the old scheduled task). setup.ps1 puts a SHORTCUT to this
' file in the Startup folder (not a copy) so the derived path below
' always points at the repo folder this file lives in.
Set sh = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
guardPath = fso.BuildPath(fso.GetParentFolderName(WScript.ScriptFullName), "companion-guard.ps1")
sh.Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & guardPath & """", 0, False
