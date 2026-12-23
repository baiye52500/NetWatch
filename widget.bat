@echo off
rem Open the NetWatch floating widget. wscript launches widget.ps1 fully hidden, so this console closes immediately.
start "" wscript.exe //nologo "%~dp0run-hidden.vbs" "widget.ps1"
exit /b
