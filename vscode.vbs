Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")
script = fso.GetParentFolderName(WScript.ScriptFullName) & "\vscode.ps1"
command = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File """ & script & """"
Set process = shell.Exec(command)

Do While process.Status = 0
    WScript.Sleep 250
Loop

result = process.StdOut.ReadAll()
errors = process.StdErr.ReadAll()
If Len(errors) > 0 Then result = result & vbCrLf & errors
If Len(result) = 0 Then result = "The script finished without output."
MsgBox result, 64, "Hide .vscode folders"
