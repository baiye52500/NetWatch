' NetWatch hidden launcher: run a PowerShell script with no console window at all.
' Usage: wscript.exe //nologo run-hidden.vbs launch.ps1
Option Explicit
Dim fso, sh, dir, arg, scriptPath, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
If WScript.Arguments.Count = 0 Then WScript.Quit 1
dir = fso.GetParentFolderName(WScript.ScriptFullName)
arg = WScript.Arguments(0)
If InStr(arg, "\") > 0 Then
  scriptPath = arg
Else
  scriptPath = dir & "\" & arg
End If
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & scriptPath & """"
sh.Run cmd, 0, False
