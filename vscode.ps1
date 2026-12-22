# Hides every folder named .vscode on local fixed drives.
# Run from an elevated PowerShell window to include protected locations.

$ErrorActionPreference = 'SilentlyContinue'
$found = 0
$hidden = 0
$failed = 0
$visited = 0
$stack = [System.Collections.Generic.Stack[string]]::new()

$roots = Get-CimInstance Win32_LogicalDisk -Filter 'DriveType = 3' |
    Select-Object -ExpandProperty DeviceID

foreach ($root in $roots) {
    $stack.Push("$root\")
}

while ($stack.Count -gt 0) {
    $path = $stack.Pop()
    $visited++

    try {
        foreach ($dir in [System.IO.Directory]::EnumerateDirectories($path)) {
            try {
                $attributes = [System.IO.File]::GetAttributes($dir)
                if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    continue
                }

                if ([System.IO.Path]::GetFileName($dir) -ieq '.vscode') {
                    $found++
                    if (($attributes -band [System.IO.FileAttributes]::Hidden) -eq 0) {
                        [System.IO.File]::SetAttributes($dir, $attributes -bor [System.IO.FileAttributes]::Hidden)
                    }
                    $updated = [System.IO.File]::GetAttributes($dir)
                    if (($updated -band [System.IO.FileAttributes]::Hidden) -ne 0) {
                        $hidden++
                    } else {
                        $failed++
                    }
                    continue
                }

                $stack.Push($dir)
            } catch {
                # Skip folders that cannot be inspected or changed.
            }
        }
    } catch {
        # Skip inaccessible locations and continue with the remaining folders.
    }
}

Write-Output "Finished. Folders found: $found; hidden: $hidden; failed: $failed; directories scanned: $visited."
if ($roots.Count -eq 0) {
    Write-Output 'No local fixed drives were found.'
}
