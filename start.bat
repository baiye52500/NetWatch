@echo off
rem Start NetWatch. wscript launches launch.ps1 fully hidden, so this console closes immediately.
start "" wscript.exe //nologo "%~dp0run-hidden.vbs" "launch.ps1"
exit /b
