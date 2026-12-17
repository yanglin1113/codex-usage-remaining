Option Explicit

Dim shell, pluginRoot, scriptPath, command
Set shell = CreateObject("WScript.Shell")

pluginRoot = shell.ExpandEnvironmentStrings("%PLUGIN_ROOT%")
scriptPath = pluginRoot & "\scripts\start-overlay-task.ps1"
command = "powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden " & _
    "-ExecutionPolicy Bypass -File """ & scriptPath & """"

' Window style 0 prevents Windows from creating a visible console for the hook.
WScript.Quit shell.Run(command, 0, True)
