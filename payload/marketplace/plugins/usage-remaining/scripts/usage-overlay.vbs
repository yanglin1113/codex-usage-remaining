Option Explicit

Dim shell, overlayScript, dataDirectory, command
Set shell = CreateObject("WScript.Shell")

If WScript.Arguments.Count < 2 Then
    WScript.Quit 2
End If

overlayScript = WScript.Arguments(0)
dataDirectory = WScript.Arguments(1)
command = "powershell.exe -NoProfile -NonInteractive -Sta -WindowStyle Hidden " & _
    "-ExecutionPolicy Bypass -File """ & overlayScript & """ " & _
    "-Manual -DataDirectory """ & dataDirectory & """"

' Wait only for the short-lived health checker. It detaches the WPF overlay,
' allowing Task Scheduler to finish and run the next daily check.
WScript.Quit shell.Run(command, 0, True)
