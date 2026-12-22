#Requires -Version 5.1
<#
.SYNOPSIS
    Hides folders named .vscode (or any names you choose) on local fixed drives.

.DESCRIPTION
    Fast path: uses the Everything index through es.exe. Searching an index of
    millions of files takes milliseconds instead of walking every directory.

    Fallback: if es.exe or Everything is unavailable, uses a compiled C# scanner
    that walks the file system with multiple threads. It is much faster than a
    PowerShell directory loop, but it still has to read every directory.

.PARAMETER Root
    Optional roots to process. Default: all local fixed drives.

.PARAMETER Name
    Folder names to hide. Default: .vscode

.PARAMETER Threads
    Threads for the fallback scanner. 0 = auto (up to 8).

.PARAMETER Scan
    Force the file-system scanner even when Everything is available.

.PARAMETER DryRun
    Only report what would be hidden; do not change attributes.

.EXAMPLE
    .\vscode-fast.ps1

.EXAMPLE
    .\vscode-fast.ps1 -DryRun

.EXAMPLE
    .\vscode-fast.ps1 -Scan -Root 'D:\Projects' -Threads 8
#>
[CmdletBinding()]
param(
    [string[]]$Root,
    [string[]]$Name = @('.vscode'),
    [int]$Threads = 0,
    [switch]$Scan,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

function Get-FixedRoots {
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($drive in [System.IO.DriveInfo]::GetDrives()) {
        try {
            if ($drive.DriveType -eq [System.IO.DriveType]::Fixed -and $drive.IsReady) {
                $roots.Add($drive.RootDirectory.FullName)
            }
        } catch {
            # Ignore drives that disappear or are not ready.
        }
    }
    return $roots.ToArray()
}

function Resolve-RootPath {
    param([string]$Path)
    $p = $Path.Trim()
    if ($p -match '^[A-Za-z]:$') {
        $p += '\'
    }
    $full = [System.IO.Path]::GetFullPath($p)
    if ($full.Length -eq 2 -and $full[1] -eq ':') {
        $full += '\'
    }
    return $full
}

function Find-EsExe {
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($PSScriptRoot) {
        $candidates.Add((Join-Path $PSScriptRoot 'es.exe'))
        $candidates.Add((Join-Path $PSScriptRoot 'bin\es.exe'))
    }
    if ($env:ProgramFiles) {
        $candidates.Add((Join-Path $env:ProgramFiles 'Everything\es.exe'))
    }
    if (${env:ProgramFiles(x86)}) {
        $candidates.Add((Join-Path ${env:ProgramFiles(x86)} 'Everything\es.exe'))
    }

    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }

    $command = Get-Command es.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }
    return $null
}

function Get-EverythingPaths {
    param(
        [string]$EsExe,
        [string[]]$Names,
        [string[]]$Roots
    )

    $patterns = New-Object System.Collections.Generic.List[string]
    foreach ($n in $Names) {
        $patterns.Add([regex]::Escape($n))
    }
    $regex = '^(' + ($patterns -join '|') + ')$'

    $results = New-Object System.Collections.Generic.List[string]
    $tempFile = Join-Path ([System.IO.Path]::GetTempPath()) ('vscode-hide-' + [guid]::NewGuid().ToString('N') + '.txt')

    try {
        $targets = @($null)
        if ($Roots -and $Roots.Count -gt 0) {
            $targets = $Roots
        }

        foreach ($target in $targets) {
            if (Test-Path -LiteralPath $tempFile) {
                Remove-Item -LiteralPath $tempFile -Force
            }

            # /aD-H = directories whose Hidden attribute is NOT set.
            # Everything keeps attributes in its index, so already-hidden folders
            # are filtered out before we touch the disk.
            $esArgs = @('-r', $regex, '/aD-H', '-export-txt', $tempFile, '-utf8-bom')
            if ($target) {
                $esArgs = @('-path', $target) + $esArgs
            }

            & $EsExe @esArgs 2>$null | Out-Null
            $exitCode = $LASTEXITCODE
            if ($exitCode -ne 0) {
                throw "es.exe exited with code $exitCode."
            }

            if (Test-Path -LiteralPath $tempFile) {
                foreach ($line in (Get-Content -LiteralPath $tempFile -Encoding UTF8)) {
                    if ($line) {
                        $results.Add($line)
                    }
                }
            }
        }
    } finally {
        if (Test-Path -LiteralPath $tempFile) {
            Remove-Item -LiteralPath $tempFile -Force -ErrorAction SilentlyContinue
        }
    }

    return $results.ToArray()
}

function Hide-Folders {
    param(
        [string[]]$Paths,
        [string[]]$Names,
        [switch]$DryRun
    )

    $nameSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($n in $Names) {
        [void]$nameSet.Add($n)
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $found = 0
    $hidden = 0
    $alreadyHidden = 0
    $failed = 0
    $missing = 0

    foreach ($item in $Paths) {
        if (-not $item) {
            continue
        }

        $path = $item.TrimEnd([char]'\')
        if ($path.Length -eq 2 -and $path[1] -eq ':') {
            $path += '\'
        }
        if ($path.IndexOf('\$Recycle.Bin\', [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            $path.IndexOf('\System Volume Information\', [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
            continue
        }
        if (-not $seen.Add($path)) {
            continue
        }

        $leaf = [System.IO.Path]::GetFileName($path)
        if (-not $nameSet.Contains($leaf)) {
            continue
        }
        if (-not [System.IO.Directory]::Exists($path)) {
            $missing++
            continue
        }

        $found++
        try {
            $attributes = [System.IO.File]::GetAttributes($path)
            if (($attributes -band [System.IO.FileAttributes]::Hidden) -ne 0) {
                $alreadyHidden++
                continue
            }
            if ($DryRun) {
                $hidden++
                continue
            }

            [System.IO.File]::SetAttributes($path, $attributes -bor [System.IO.FileAttributes]::Hidden)
            $hidden++
        } catch {
            $failed++
        }
    }

    return [pscustomobject]@{
        Found         = [long]$found
        Hidden        = [long]$hidden
        AlreadyHidden = [long]$alreadyHidden
        Failed        = [long]$failed
        Missing       = [long]$missing
        DirsScanned   = [long]0
    }
}

function Invoke-FastScanner {
    param(
        [string[]]$Roots,
        [string[]]$Names,
        [int]$Threads,
        [bool]$DryRun
    )

    $code = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Threading;

public sealed class FastFolderHiderResult
{
    public long Found;
    public long Hidden;
    public long AlreadyHidden;
    public long Failed;
    public long DirsScanned;
}

public static class FastFolderHider
{
    public static FastFolderHiderResult Run(string[] roots, string[] names, int threadCount, bool dryRun)
    {
        FastFolderHiderResult result = new FastFolderHiderResult();
        HashSet<string> nameSet = new HashSet<string>(names, StringComparer.OrdinalIgnoreCase);
        ConcurrentStack<string> queue = new ConcurrentStack<string>();
        int pending = 0;

        for (int i = 0; i < roots.Length; i++)
        {
            if (String.IsNullOrEmpty(roots[i])) continue;
            Interlocked.Increment(ref pending);
            queue.Push(roots[i]);
        }
        if (pending == 0) return result;

        int workers = threadCount;
        if (workers <= 0) workers = Math.Min(Environment.ProcessorCount, 8);
        if (workers > 64) workers = 64;

        Thread[] threads = new Thread[workers];
        for (int i = 0; i < workers; i++)
        {
            Thread thread = new Thread(delegate()
            {
                SpinWait spin = new SpinWait();
                while (true)
                {
                    string dir;
                    if (!queue.TryPop(out dir))
                    {
                        if (Volatile.Read(ref pending) == 0) return;
                        spin.SpinOnce();
                        continue;
                    }

                    spin = new SpinWait();
                    Interlocked.Increment(ref result.DirsScanned);

                    try
                    {
                        DirectoryInfo info = new DirectoryInfo(dir);
                        foreach (DirectoryInfo child in info.EnumerateDirectories())
                        {
                            FileAttributes attributes;
                            try
                            {
                                // DirectoryInfo from enumeration carries attributes
                                // from the directory listing; this does not hit the disk again.
                                attributes = child.Attributes;
                            }
                            catch
                            {
                                continue;
                            }

                            // These are not useful places to look for project folders.
                            if (child.Name.Equals("$Recycle.Bin", StringComparison.OrdinalIgnoreCase) ||
                                child.Name.Equals("System Volume Information", StringComparison.OrdinalIgnoreCase))
                            {
                                continue;
                            }

                            bool isReparsePoint = (attributes & FileAttributes.ReparsePoint) != 0;

                            if (nameSet.Contains(child.Name))
                            {
                                Interlocked.Increment(ref result.Found);
                                if ((attributes & FileAttributes.Hidden) != 0)
                                {
                                    Interlocked.Increment(ref result.AlreadyHidden);
                                }
                                else if (dryRun)
                                {
                                    Interlocked.Increment(ref result.Hidden);
                                }
                                else
                                {
                                    try
                                    {
                                        child.Attributes = attributes | FileAttributes.Hidden;
                                        Interlocked.Increment(ref result.Hidden);
                                    }
                                    catch
                                    {
                                        Interlocked.Increment(ref result.Failed);
                                    }
                                }
                                // Keep walking: .vscode folders can contain nested
                                // .vscode folders (for example inside extensions).
                            }

                            // Do not follow junctions/symlinks: loops and duplicate work.
                            if (isReparsePoint) continue;

                            // Count before pushing, otherwise another worker can
                            // drain the queue and see pending == 0 too early.
                            Interlocked.Increment(ref pending);
                            queue.Push(child.FullName);
                        }
                    }
                    catch
                    {
                        // Inaccessible directory or enumeration failure.
                    }

                    if (Interlocked.Decrement(ref pending) == 0) return;
                }
            });
            thread.IsBackground = true;
            thread.Name = "vscode-hide-" + i;
            threads[i] = thread;
            thread.Start();
        }

        for (int i = 0; i < threads.Length; i++)
        {
            threads[i].Join();
        }

        return result;
    }
}
'@

    if (-not ('FastFolderHider' -as [type])) {
        Add-Type -TypeDefinition $code -Language CSharp
    }

    $result = [FastFolderHider]::Run($Roots, $Names, $Threads, $DryRun)
    return [pscustomobject]@{
        Found         = [long]$result.Found
        Hidden        = [long]$result.Hidden
        AlreadyHidden = [long]$result.AlreadyHidden
        Failed        = [long]$result.Failed
        Missing       = [long]0
        DirsScanned   = [long]$result.DirsScanned
    }
}

# --- Main -----------------------------------------------------------------

$names = @($Name | Where-Object { $_ -and $_.Trim() } | ForEach-Object { $_.Trim() } | Select-Object -Unique)
if ($names.Count -eq 0) {
    throw 'At least one folder name is required.'
}
foreach ($n in $names) {
    if ($n.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0 -or $n -match '[\\/]') {
        throw "Invalid folder name: $n"
    }
}

$stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
$fixedRoots = @(Get-FixedRoots)
$fixedRootSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($r in $fixedRoots) {
    [void]$fixedRootSet.Add($r)
}

$roots = @()
if ($Root -and $Root.Count -gt 0) {
    foreach ($r in $Root) {
        try {
            $resolved = Resolve-RootPath $r
            if ([System.IO.Directory]::Exists($resolved)) {
                $roots += $resolved
            } else {
                Write-Warning "Root does not exist: $r"
            }
        } catch {
            Write-Warning "Skipping invalid root: $r"
        }
    }
    $roots = @($roots | Select-Object -Unique)
} else {
    $roots = $fixedRoots
}

if ($roots.Count -eq 0) {
    throw 'No roots to process.'
}

$useScanner = [bool]$Scan
$esExe = $null
if (-not $useScanner) {
    $esExe = Find-EsExe
    if (-not $esExe) {
        Write-Warning 'es.exe was not found; falling back to the file-system scanner.'
        $useScanner = $true
    }
}

$result = $null
$mode = ''

if (-not $useScanner) {
    try {
        $queryRoots = @()
        if ($Root -and $Root.Count -gt 0) {
            $queryRoots = $roots
        }

        $rawPaths = @(Get-EverythingPaths -EsExe $esExe -Names $names -Roots $queryRoots)

        $paths = New-Object System.Collections.Generic.List[string]
        foreach ($raw in $rawPaths) {
            if (-not $raw) {
                continue
            }
            $path = $raw.TrimEnd([char]'\')
            if ($path.Length -eq 2 -and $path[1] -eq ':') {
                $path += '\'
            }

            if (-not ($Root -and $Root.Count -gt 0)) {
                # By default only touch local fixed drives. Everything may also
                # index network shares; do not change attributes there.
                $pathRoot = [System.IO.Path]::GetPathRoot($path)
                if (-not $pathRoot -or -not $fixedRootSet.Contains($pathRoot)) {
                    continue
                }
            }

            $paths.Add($path)
        }

        $result = Hide-Folders -Paths $paths.ToArray() -Names $names -DryRun:$DryRun
        $mode = 'Everything index'
    } catch {
        Write-Warning ("Everything search failed: {0}. Falling back to the file-system scanner." -f $_.Exception.Message)
        $useScanner = $true
    }
}

if ($useScanner) {
    $threadCount = $Threads
    if ($threadCount -le 0) {
        $threadCount = [Math]::Min([Environment]::ProcessorCount, 8)
    }
    $result = Invoke-FastScanner -Roots $roots -Names $names -Threads $threadCount -DryRun:$DryRun.IsPresent
    $mode = "file-system scan, $threadCount threads"
}

$stopwatch.Stop()
$elapsed = [Math]::Round($stopwatch.Elapsed.TotalSeconds, 2)
$action = 'hidden now'
if ($DryRun) {
    $action = 'would hide'
}

$line = 'Done in {0} s ({1}). Found: {2}; {3}: {4}; already hidden: {5}; failed: {6}; missing: {7}' -f `
    $elapsed, $mode, $result.Found, $action, $result.Hidden, $result.AlreadyHidden, $result.Failed, $result.Missing
if ($result.DirsScanned -gt 0) {
    $line += "; directories scanned: $($result.DirsScanned)"
}
$line += '.'
Write-Output $line
