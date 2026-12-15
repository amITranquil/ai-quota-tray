' Starts AI Quota Tray without a console window.
' Any arguments are passed through, e.g.:  Start-QuotaTray.vbs -IntervalSeconds 120
Set fso = CreateObject("Scripting.FileSystemObject")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & dir & "\QuotaTray.ps1"""
For Each a In WScript.Arguments
    cmd = cmd & " """ & a & """"
Next
CreateObject("WScript.Shell").Run cmd, 0, False
