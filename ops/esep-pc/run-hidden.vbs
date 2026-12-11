' ESEP: start a console program fully hidden (no window flash, no focus stealing). 11.12.2026
' Usage: wscript.exe //B //Nologo run-hidden.vbs "<exe>" "<arguments>"
Set sh = CreateObject("WScript.Shell")
If WScript.Arguments.Count = 0 Then WScript.Quit 2
cmd = Chr(34) & WScript.Arguments(0) & Chr(34)
If WScript.Arguments.Count > 1 Then cmd = cmd & " " & WScript.Arguments(1)
WScript.Quit sh.Run(cmd, 0, True)
