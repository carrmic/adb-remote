' Starts ADB Remote with no console / terminal window at all.
' Using wscript's hidden Run (window style 0) avoids the host PowerShell
' console window that otherwise shows up as a separate terminal window.
Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & scriptDir & "\ADB Remote.ps1"""
CreateObject("WScript.Shell").Run cmd, 0, False
