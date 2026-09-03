<#
.SYNOPSIS
    High-Performance Pure-PowerShell Terminal Disk Usage & Hierarchy Explorer.
.DESCRIPTION
    Scans directory structures, computes recursive disk usage, and presents an interactive
    full-screen console TUI. Designed for high performance and low memory overhead.
.PARAMETER Path
    The root path to scan. Defaults to current directory ('.').
.EXAMPLE
    .\DiskExplorer.ps1 -Path "C:\Windows"
#>
[CmdletBinding()]
param (
    [Parameter(Position = 0)]
    [string]$Path = "."
)

# ---------------------------------------------------------------------------
# 1. High-Performance C# Node Definition (Zero PSCustomObject Overhead)
# ---------------------------------------------------------------------------
$csharpCode = @"
using System;
using System.IO;
using System.Collections.Generic;

public class FSNode {
    public string Name;
    public bool IsDir;
    public long Size;
    public FileAttributes Attributes;
    public int FileCount;
    public int DirCount;
    public List<FSNode> Children;
    public FSNode Parent;
    public bool AccessDenied;

    public FSNode(string name, bool isDir, FileAttributes attrs, long size, FSNode parent) {
        this.Name = name;
        this.IsDir = isDir;
        this.Attributes = attrs;
        this.Size = size;
        this.FileCount = 0;
        this.DirCount = 0;
        this.Children = isDir ? new List<FSNode>() : null;
        this.Parent = parent;
        this.AccessDenied = false;
    }
}
"@
Add-Type -TypeDefinition $csharpCode -Language CSharp

# ---------------------------------------------------------------------------
# 2. Helpers: Path Reconstruction and Size Formatting
# ---------------------------------------------------------------------------
function Get-NodeFullPath([FSNode]$node) {
    $parts = [System.Collections.Generic.List[string]]::new()
    $curr = $node
    while ($curr -ne $null) {
        $parts.Add($curr.Name)
        $curr = $curr.Parent
    }
    $parts.Reverse()
    if ($parts.Count -eq 1) { return $parts[0] }
    return [System.IO.Path]::Combine($parts.ToArray())
}

function Format-ByteSize([long]$bytes) {
    if ($bytes -lt 1KB) { return "{0,6:F2}  B" -f [double]$bytes }
    if ($bytes -lt 1MB) { return "{0,6:F2} KB" -f ($bytes / 1KB) }
    if ($bytes -lt 1GB) { return "{0,6:F2} MB" -f ($bytes / 1MB) }
    if ($bytes -lt 1TB) { return "{0,6:F2} GB" -f ($bytes / 1GB) }
    return "{0,6:F2} TB" -f ($bytes / 1TB)
}

function Sanitize-String([string]$str) {
    if ([string]::IsNullOrEmpty($str)) { return "" }
    $chars = $str.ToCharArray() | ForEach-Object { if ([char]::IsControl($_)) { '?' } else { $_ } }
    return -join $chars
}

# ---------------------------------------------------------------------------
# 3. Scanning Engine
# ---------------------------------------------------------------------------
class Scanner {
    [string]$RootPath
    [long]$DiscoveredCount = 0
    [int]$InaccessibleCount = 0
    [datetime]$LastProgressTime = [datetime]::MinValue
    [long]$LastProgressCount = 0

    Scanner([string]$path) {
        $this.RootPath = [System.IO.Path]::GetFullPath($path)
    }

    [void]UpdateProgress() {
        $this.DiscoveredCount++
        $now = [datetime]::UtcNow
        if (($this.DiscoveredCount - $this.LastProgressCount -ge 5000) -or (($now - $this.LastProgressTime).TotalMilliseconds -ge 200)) {
            [System.Console]::Write("`rProgress: {0:N0} items discovered...", $this.DiscoveredCount)
            $this.LastProgressTime = $now
            $this.LastProgressCount = $this.DiscoveredCount
        }
    }

    [FSNode]Scan() {
        $this.LastProgressTime = [datetime]::UtcNow

        if (-not (Test-Path -LiteralPath $this.RootPath)) {
            [System.Console]::Error.WriteLine("Target path does not exist: $($this.RootPath)")
            exit 1
        }

        $fInfo = [System.IO.FileInfo]::new($this.RootPath)
        $isDir = ($fInfo.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0

        $rootNode = [FSNode]::new($this.RootPath, $isDir, $fInfo.Attributes, 0, $null)

        if (-not $isDir) {
            $rootNode.Size = $fInfo.Length
            $rootNode.FileCount = 1
            return $rootNode
        }

        $this.ScanDirectory($rootNode, $this.RootPath)

        [System.Console]::WriteLine("`rProgress: {0:N0} items discovered... Done.", $this.DiscoveredCount)
        [System.GC]::Collect()

        return $rootNode
    }

    [void]ScanDirectory([FSNode]$parentNode, [string]$dirPath) {
        try {
            $dirInfo = [System.IO.DirectoryInfo]::new($dirPath)
            foreach ($entry in $dirInfo.EnumerateFileSystemInfos()) {
                $this.UpdateProgress()
                
                $isSubDir = ($entry.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0
                $isReparse = ($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
                
                $size = 0
                if (-not $isSubDir) {
                    try { $size = ([System.IO.FileInfo]$entry).Length } catch { $size = 0 }
                }

                $node = [FSNode]::new($entry.Name, $isSubDir, $entry.Attributes, $size, $parentNode)
                $parentNode.Children.Add($node)

                # Do not recurse into reparse points (symlinks/junctions) to avoid infinite cycles
                if ($isSubDir -and (-not $isReparse)) {
                    $this.ScanDirectory($node, $entry.FullName)
                }
            }
        }
        catch [System.UnauthorizedAccessException], [System.Security.SecurityException], [System.IO.IOException] {
            $parentNode.AccessDenied = $true
            $this.InaccessibleCount++
        }

        # Bottom-up post-order aggregation
        $totSize = 0L
        $totFiles = 0
        $totDirs = 0

        foreach ($child in $parentNode.Children) {
            $totSize += $child.Size
            if ($child.IsDir) {
                $totDirs += 1 + $child.DirCount
                $totFiles += $child.FileCount
            } else {
                $totFiles += 1
            }
        }

        $parentNode.Size = $totSize
        $parentNode.FileCount = $totFiles
        $parentNode.DirCount = $totDirs

        # Pre-sort items descending by size
        $parentNode.Children.Sort([System.Comparison[FSNode]]{
            param([FSNode]$x, [FSNode]$y)
            return $y.Size.CompareTo($x.Size)
        })
    }
}

# ---------------------------------------------------------------------------
# 4. Interactive Terminal User Interface (Console TUI)
# ---------------------------------------------------------------------------
class DiskExplorerTUI {
    [FSNode]$RootNode
    [FSNode]$CurrentDir
    [int]$CursorIndex = 0
    [int]$ViewportTop = 0
    [bool]$SearchMode = $false
    [string]$SearchQuery = ""
    [bool]$Running = $true

    DiskExplorerTUI([FSNode]$root) {
        $this.RootNode = $root
        $this.CurrentDir = $root
    }

    [void]Run() {
        # Configure Console
        $oldCursorVisible = [System.Console]::CursorVisible
        [System.Console]::CursorVisible = $false
        [System.Console]::Clear()

        try {
            while ($this.Running) {
                $this.Draw()

                $key = [System.Console]::ReadKey($true)
                if ($this.SearchMode) {
                    $this.HandleSearchInput($key)
                } else {
                    $this.HandleNavInput($key)
                }
            }
        }
        finally {
            [System.Console]::ResetColor()
            [System.Console]::Clear()
            [System.Console]::CursorVisible = $oldCursorVisible
        }
    }

    [void]HandleNavInput([System.ConsoleKeyInfo]$keyInfo) {
        $items = $this.CurrentDir.Children
        $count = if ($items -ne $null) { $items.Count } else { 0 }

        switch ($keyInfo.Key) {
            { $_ -in [System.ConsoleKey]::Q } {
                $this.Running = $false
            }
            { $_ -in [System.ConsoleKey]::UpArrow, [System.ConsoleKey]::K } {
                if ($this.CursorIndex -gt 0) {
                    $this.CursorIndex--
                    $this.AdjustViewport()
                }
            }
            { $_ -in [System.ConsoleKey]::DownArrow, [System.ConsoleKey]::J } {
                if ($this.CursorIndex -lt $count - 1) {
                    $this.CursorIndex++
                    $this.AdjustViewport()
                }
            }
            { $_ -in [System.ConsoleKey]::Enter, [System.ConsoleKey]::RightArrow, [System.ConsoleKey]::L } {
                if ($count -gt 0 -and $this.CursorIndex -ge 0 -and $this.CursorIndex -lt $count) {
                    $selected = $items[$this.CursorIndex]
                    if ($selected.IsDir -and (-not $selected.AccessDenied)) {
                        $this.CurrentDir = $selected
                        $this.CursorIndex = 0
                        $this.ViewportTop = 0
                    }
                }
            }
            { $_ -in [System.ConsoleKey]::Backspace, [System.ConsoleKey]::LeftArrow, [System.ConsoleKey]::H } {
                if ($this.CurrentDir.Parent -ne $null) {
                    $exited = $this.CurrentDir
                    $this.CurrentDir = $this.CurrentDir.Parent
                    $idx = $this.CurrentDir.Children.IndexOf($exited)
                    $this.CursorIndex = if ($idx -ge 0) { $idx } else { 0 }
                    $this.ViewportTop = 0
                    $this.AdjustViewport()
                }
            }
            { $keyInfo.KeyChar -eq '/' } {
                $this.SearchMode = $true
                $this.SearchQuery = ""
                [System.Console]::CursorVisible = $true
            }
        }
    }

    [void]HandleSearchInput([System.ConsoleKeyInfo]$keyInfo) {
        if ($keyInfo.Key -in [System.ConsoleKey]::Enter, [System.ConsoleKey]::Escape) {
            $this.SearchMode = $false
            $this.SearchQuery = ""
            [System.Console]::CursorVisible = $false
            return
        }

        if ($keyInfo.Key -eq [System.ConsoleKey]::Backspace) {
            if ($this.SearchQuery.Length -gt 0) {
                $this.SearchQuery = $this.SearchQuery.Substring(0, $this.SearchQuery.Length - 1)
                $this.PerformSearch()
            }
        }
        elseif ($keyInfo.KeyChar -ge 32 -and $keyInfo.KeyChar -le 126) {
            $this.SearchQuery += $keyInfo.KeyChar
            $this.PerformSearch()
        }
    }

    [void]PerformSearch() {
        if ([string]::IsNullOrEmpty($this.SearchQuery)) { return }
        $items = $this.CurrentDir.Children
        if ($null -eq $items) { return }

        $q = $this.SearchQuery.ToLower()

        # Prefix Match
        for ($i = 0; $i -lt $items.Count; $i++) {
            if ($items[$i].Name.ToLower().StartsWith($q)) {
                $this.CursorIndex = $i
                $this.AdjustViewport()
                return
            }
        }

        # Substring Match
        for ($i = 0; $i -lt $items.Count; $i++) {
            if ($items[$i].Name.ToLower().Contains($q)) {
                $this.CursorIndex = $i
                $this.AdjustViewport()
                return
            }
        }
    }

    [void]AdjustViewport() {
        $maxH = [System.Console]::WindowHeight
        $visibleRows = [System.Math]::Max(1, $maxH - 6)
        $items = $this.CurrentDir.Children
        $count = if ($items -ne $null) { $items.Count } else { 0 }

        if ($count -eq 0) {
            $this.CursorIndex = 0
            $this.ViewportTop = 0
            return
        }

        $this.CursorIndex = [System.Math]::Max(0, [System.Math]::Min($this.CursorIndex, $count - 1))

        if ($this.CursorIndex -lt $this.ViewportTop) {
            $this.ViewportTop = $this.CursorIndex
        }
        elseif ($this.CursorIndex -ge ($this.ViewportTop + $visibleRows)) {
            $this.ViewportTop = $this.CursorIndex - $visibleRows + 1
        }
    }

    [void]Draw() {
        $maxW = [System.Console]::WindowWidth
        $maxH = [System.Console]::WindowHeight

        if ($maxW -lt 80 -or $maxH -lt 10) {
            [System.Console]::SetCursorPosition(0, 0)
            [System.Console]::Write("Terminal window too small (Minimum: 80x10)".PadRight($maxW))
            return
        }

        $buffer = [System.Text.StringBuilder]::new()

        # Header 1: Path & Info
        $pathStr = Get-NodeFullPath $this.CurrentDir
        $volStr = (Format-ByteSize $this.CurrentDir.Size).Trim()
        $headerText = " Path: $pathStr (Total: $volStr | {0:N0} Files | {1:N0} Dirs)" -f $this.CurrentDir.FileCount, $this.CurrentDir.DirCount
        if ($headerText.Length -gt $maxW) { $headerText = $headerText.Substring(0, $maxW) }

        [System.Console]::SetCursorPosition(0, 0)
        [System.Console]::Write(("=" * $maxW))
        [System.Console]::SetCursorPosition(0, 1)
        [System.Console]::Write($headerText.PadRight($maxW))
        [System.Console]::SetCursorPosition(0, 2)
        [System.Console]::Write(("=" * $maxW))

        # Table Column Headers
        $colHeader = " ATTR          SIZE    SUBDIRS   SUBFILES  NAME"
        $colDivider = " " + ("-" * ($maxW - 2))
        [System.Console]::SetCursorPosition(0, 3)
        [System.Console]::Write($colHeader.PadRight($maxW))
        [System.Console]::SetCursorPosition(0, 4)
        [System.Console]::Write($colDivider.PadRight($maxW))

        # Table Rows
        $items = $this.CurrentDir.Children
        $visibleRows = $maxH - 6
        $count = if ($items -ne $null) { $items.Count } else { 0 }

        for ($i = 0; $i -lt $visibleRows; $i++) {
            $rowIdx = $this.ViewportTop + $i
            $screenY = 5 + $i
            [System.Console]::SetCursorPosition(0, $screenY)

            if ($rowIdx -ge $count) {
                [System.Console]::Write("".PadRight($maxW))
                continue
            }

            $node = $items[$rowIdx]
            $isHighlighted = ($rowIdx -eq $this.CursorIndex) -and (-not $this.SearchMode)

            # Format Windows Attributes (Directory, ReadOnly, Hidden, System, Archive)
            $attrStr = "{0}{1}{2}{3}" -f `
                $(if (($node.Attributes -band [System.IO.FileAttributes]::Directory) -ne 0) {'d'} else {'-'}), `
                $(if (($node.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {'r'} else {'-'}), `
                $(if (($node.Attributes -band [System.IO.FileAttributes]::Hidden) -ne 0) {'h'} else {'-'}), `
                $(if (($node.Attributes -band [System.IO.FileAttributes]::Archive) -ne 0) {'a'} else {'-'})

            $attrStr = $attrStr.PadRight(6)
            $sizeStr = (Format-ByteSize $node.Size).PadLeft(10)
            $subdirsStr = $(if ($node.IsDir) { "{0:N0}" -f $node.DirCount } else { "-" }).PadLeft(10)
            $subfilesStr = $(if ($node.IsDir) { "{0:N0}" -f $node.FileCount } else { "-" }).PadLeft(10)

            $nameStr = if ($node.IsDir) {
                if ($node.AccessDenied) { "[Access Denied] $($node.Name)/" } else { "$($node.Name)/" }
            } else {
                $node.Name
            }
            $nameStr = Sanitize-String $nameStr

            $fixedPart = " $attrStr $sizeStr $subdirsStr $subfilesStr  "
            $availWidth = $maxW - $fixedPart.Length

            $nameDisplay = ""
            if ($availWidth -gt 0) {
                if ($nameStr.Length -gt $availWidth) {
                    $nameDisplay = if ($availWidth -gt 3) { $nameStr.Substring(0, $availWidth - 3) + "..." } else { $nameStr.Substring(0, $availWidth) }
                } else {
                    $nameDisplay = $nameStr
                }
            }

            $lineText = ($fixedPart + $nameDisplay).PadRight($maxW)
            if ($lineText.Length -gt $maxW) { $lineText = $lineText.Substring(0, $maxW) }

            if ($isHighlighted) {
                [System.Console]::BackgroundColor = [System.ConsoleColor]::White
                [System.Console]::ForegroundColor = [System.ConsoleColor]::Black
                [System.Console]::Write($lineText)
                [System.Console]::ResetColor()
            } else {
                [System.Console]::Write($lineText)
            }
        }

        # Footer
        $footerY = $maxH - 1
        [System.Console]::SetCursorPosition(0, $footerY - 1)
        [System.Console]::Write(("=" * $maxW))

        [System.Console]::SetCursorPosition(0, $footerY)
        if ($this.SearchMode) {
            $prompt = " Quick Jump: $($this.SearchQuery)"
            [System.Console]::Write($prompt.PadRight($maxW))
            [System.Console]::SetCursorPosition([System.Math]::Min($maxW - 1, $prompt.Length), $footerY)
        } else {
            $footerText = " [UP/DOWN] Move  [ENTER/RIGHT] Open  [BACKSPACE/LEFT] Up  [/] Search  [q] Quit"
            [System.Console]::Write($footerText.PadRight($maxW))
        }
    }
}

# ---------------------------------------------------------------------------
# 5. Script Entry Point
# ---------------------------------------------------------------------------
$sw = [System.Diagnostics.Stopwatch]::StartNew()

$scanner = [Scanner]::new($Path)
$rootNode = $scanner.Scan()
$sw.Stop()

# Pre-TUI Summary
$totalVolStr = (Format-ByteSize $rootNode.Size).Trim()
[System.Console]::WriteLine("`n" + ("=" * 70))
[System.Console]::WriteLine("SCAN SUMMARY")
[System.Console]::WriteLine("=" * 70)
[System.Console]::WriteLine("Path Scanned         : $($rootNode.Name)")
[System.Console]::WriteLine("Execution Time       : {0:F2} seconds" -f $sw.Elapsed.TotalSeconds)
[System.Console]::WriteLine("Total Items Found    : {0:N0} files | {1:N0} directories" -f $rootNode.FileCount, $rootNode.DirCount)
[System.Console]::WriteLine("Total Volume         : $totalVolStr")
[System.Console]::WriteLine("Inaccessible Folders : $($scanner.InaccessibleCount) [Access Denied]")
[System.Console]::WriteLine("=" * 70)
[System.Console]::Write("Press [ENTER] to launch interactive explorer...")
[void][System.Console]::ReadLine()

# Launch TUI
$explorer = [DiskExplorerTUI]::new($rootNode)
$explorer.Run()