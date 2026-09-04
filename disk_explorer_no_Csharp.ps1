<#
.SYNOPSIS
    Interactive Disk Usage & Hierarchy Explorer for Windows PowerShell.
.DESCRIPTION
    Uses pure, built-in PowerShell and .NET Console features to scan,
    aggregate disk usage, and interactively explore directory trees.
.PARAMETER Path
    The root path to scan. Defaults to current directory ('.').
#>

[CmdletBinding()]
param (
    [string]$Path = "."
)

# ---------------------------------------------------------------------------
# Data Model
# ---------------------------------------------------------------------------
class FSNode {
    [string]$Name
    [bool]$IsDir
    [int64]$Size
    [string]$Mode
    [int]$FileCount
    [int]$DirCount
    [System.Collections.Generic.List[FSNode]]$Children
    [FSNode]$Parent
    [bool]$AccessDenied

    FSNode([string]$name, [bool]$isDir, [int64]$size, [string]$mode, [FSNode]$parent) {
        $this.Name = $name
        $this.IsDir = $isDir
        $this.Size = $size
        $this.Mode = $mode
        $this.FileCount = 0
        $this.DirCount = 0
        $this.Children = [System.Collections.Generic.List[FSNode]]::new()
        $this.Parent = $parent
        $this.AccessDenied = $false
    }
}

# ---------------------------------------------------------------------------
# Utility Functions
# ---------------------------------------------------------------------------
function Format-ByteSize([int64]$bytes) {
    if ($bytes -ge 1TB) { return ("{0,7:N2} TB" -f ($bytes / 1TB)) }
    if ($bytes -ge 1GB) { return ("{0,7:N2} GB" -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ("{0,7:N2} MB" -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ("{0,7:N2} KB" -f ($bytes / 1KB)) }
    return ("{0,7:N2}  B" -f [double]$bytes)
}

function Get-NodeFullPath([FSNode]$node) {
    $parts = [System.Collections.Generic.List[string]]::new()
    $curr = $node
    while ($null -ne $curr) {
        $parts.Add($curr.Name)
        $curr = $curr.Parent
    }
    $parts.Reverse()
    return [System.IO.Path]::Combine($parts.ToArray())
}

# ---------------------------------------------------------------------------
# Phase 1: Recursive Scanner & Aggregator
# ---------------------------------------------------------------------------
class Scanner {
    [int]$DiscoveredCount = 0
    [int]$InaccessibleCount = 0
    [datetime]$LastProgressTime = [datetime]::MinValue

    [void]UpdateProgress() {
        $this.DiscoveredCount++
        $now = [datetime]::Now
        if (($now - $this.LastProgressTime).TotalMilliseconds -ge 200) {
            Write-Host ("`rProgress: {0:N0} items discovered..." -f $this.DiscoveredCount) -NoNewline
            $this.LastProgressTime = $now
        }
    }

    [FSNode]Scan([string]$targetPath) {
        $resolvedPath = (Resolve-Path -LiteralPath $targetPath).Path
        $item = Get-Item -LiteralPath $resolvedPath -Force -ErrorAction Stop

        $rootNode = [FSNode]::new(
            $item.FullName,
            $item.PSIsContainer,
            0,
            $item.Mode,
            $null
        )

        if (-not $item.PSIsContainer) {
            $rootNode.Size = $item.Length
            $rootNode.FileCount = 1
            return $rootNode
        }

        $this.ScanDirectory($rootNode, $item.FullName)
        Write-Host ("`rProgress: {0:N0} items discovered... Done.`n" -f $this.DiscoveredCount)
        return $rootNode
    }

    [void]ScanDirectory([FSNode]$parentNode, [string]$currentPath) {
        try {
            $entries = Get-ChildItem -LiteralPath $currentPath -Force -ErrorAction Stop
            foreach ($entry in $entries) {
                $this.UpdateProgress()
                $isDir = $entry.PSIsContainer
                $size = if ($isDir) { 0 } else { $entry.Length }
                $mode = if ($entry.Mode) { $entry.Mode } else { "------" }

                $childNode = [FSNode]::new($entry.Name, $isDir, $size, $mode, $parentNode)
                $parentNode.Children.Add($childNode)

                if ($isDir) {
                    $this.ScanDirectory($childNode, $entry.FullName)
                }
            }
        }
        catch {
            $parentNode.AccessDenied = $true
            $this.InaccessibleCount++
        }

        # Bottom-up post-order aggregation
        [int64]$totalSize = 0
        [int]$totalFiles = 0
        [int]$totalDirs = 0

        foreach ($child in $parentNode.Children) {
            $totalSize += $child.Size
            if ($child.IsDir) {
                $totalDirs += 1 + $child.DirCount
                $totalFiles += $child.FileCount
            } else {
                $totalFiles += 1
            }
        }

        $parentNode.Size = $totalSize
        $parentNode.FileCount = $totalFiles
        $parentNode.DirCount = $totalDirs

        # Sort children descending by aggregated size
        $sorted = [System.Linq.Enumerable]::OrderByDescending($parentNode.Children, [Func[FSNode, int64]]{ param($n) $n.Size })
        $parentNode.Children = [System.Collections.Generic.List[FSNode]]::new($sorted)
    }
}

# ---------------------------------------------------------------------------
# Phase 2: Pre-TUI Summary
# ---------------------------------------------------------------------------
function Show-Summary([FSNode]$rootNode, [double]$durationSec, [int]$inaccessibleCount) {
    $vol = (Format-ByteSize $rootNode.Size).Trim()
    
    Write-Host ("=" * 70) -ForegroundColor Cyan
    Write-Host "SCAN SUMMARY" -ForegroundColor Cyan
    Write-Host ("=" * 70) -ForegroundColor Cyan
    Write-Host ("Path Scanned         : {0}" -f $rootNode.Name)
    Write-Host ("Execution Time       : {0:N2} seconds" -f $durationSec)
    Write-Host ("Total Items Found    : {0:N0} files | {1:N0} directories" -f $rootNode.FileCount, $rootNode.DirCount)
    Write-Host ("Total Volume         : {0}" -f $vol)
    Write-Host ("Inaccessible Folders : {0} [Access Denied]" -f $inaccessibleCount)
    Write-Host ("=" * 70) -ForegroundColor Cyan
    
    Write-Host "`nPress [ENTER] to launch interactive explorer..." -ForegroundColor Yellow
    [void][Console]::ReadLine()
}

# ---------------------------------------------------------------------------
# Phase 3: Interactive Navigation TUI
# ---------------------------------------------------------------------------
class DiskExplorerTUI {
    [FSNode]$CurrentDir
    [int]$CursorIndex = 0
    [int]$ViewportTop = 0
    [bool]$SearchMode = $false
    [string]$SearchQuery = ""

    DiskExplorerTUI([FSNode]$root) {
        $this.CurrentDir = $root
    }

    [void]Run() {
        # Hide cursor and prepare console
        try { [Console]::CursorVisible = $false } catch {}
        
        while ($true) {
            $this.Draw()

            $keyInfo = [Console]::ReadKey($true)

            if ($this.SearchMode) {
                if ($this.HandleSearchInput($keyInfo)) { break }
            } else {
                if ($this.HandleNavInput($keyInfo)) { break }
            }
        }

        # Restore cursor and clean screen
        try { [Console]::CursorVisible = $true } catch {}
        Clear-Host
    }

    [bool]HandleNavInput([System.ConsoleKeyInfo]$key) {
        $items = $this.CurrentDir.Children
        $count = $items.Count

        switch ($key.Key) {
            ([ConsoleKey]::Q) { return $true }
            
            ([ConsoleKey]::UpArrow) {
                if ($this.CursorIndex > 0) {
                    $this.CursorIndex--
                    $this.AdjustViewport()
                }
            }
            ([ConsoleKey]::DownArrow) {
                if ($this.CursorIndex < $count - 1) {
                    $this.CursorIndex++
                    $this.AdjustViewport()
                }
            }
            ([ConsoleKey]::Enter) {
                if ($count -gt 0 -and $this.CursorIndex -lt $count) {
                    $selected = $items[$this.CursorIndex]
                    if ($selected.IsDir -and -not $selected.AccessDenied) {
                        $this.CurrentDir = $selected
                        $this.CursorIndex = 0
                        $this.ViewportTop = 0
                    }
                }
            }
            ([ConsoleKey]::RightArrow) {
                if ($count -gt 0 -and $this.CursorIndex -lt $count) {
                    $selected = $items[$this.CursorIndex]
                    if ($selected.IsDir -and -not $selected.AccessDenied) {
                        $this.CurrentDir = $selected
                        $this.CursorIndex = 0
                        $this.ViewportTop = 0
                    }
                }
            }
            ([ConsoleKey]::Backspace) { $this.Ascend() }
            ([ConsoleKey]::LeftArrow) { $this.Ascend() }
            
            ([ConsoleKey]::Divide) { 
                $this.SearchMode = $true
                $this.SearchQuery = ""
            }
            ([ConsoleKey]::Oem2) { # '/' key on standard US keyboards
                $this.SearchMode = $true
                $this.SearchQuery = ""
            }
        }
        return $false
    }

    [void]Ascend() {
        if ($null -ne $this.CurrentDir.Parent) {
            $prev = $this.CurrentDir
            $this.CurrentDir = $this.CurrentDir.Parent
            $this.CursorIndex = [Math]::Max(0, $this.CurrentDir.Children.IndexOf($prev))
            $this.ViewportTop = 0
            $this.AdjustViewport()
        }
    }

    [bool]HandleSearchInput([System.ConsoleKeyInfo]$key) {
        if ($key.Key -in @([ConsoleKey]::Enter, [ConsoleKey]::Escape)) {
            $this.SearchMode = $false
            $this.SearchQuery = ""
            return $false
        }

        if ($key.Key -eq [ConsoleKey]::Backspace) {
            if ($this.SearchQuery.Length -gt 0) {
                $this.SearchQuery = $this.SearchQuery.Substring(0, $this.SearchQuery.Length - 1)
                $this.PerformSearch()
            }
        }
        elseif (-not [char]::IsControl($key.KeyChar)) {
            $this.SearchQuery += $key.KeyChar
            $this.PerformSearch()
        }
        return $false
    }

    [void]PerformSearch() {
        if ([string]::IsNullOrEmpty($this.SearchQuery)) { return }
        $items = $this.CurrentDir.Children
        $q = $this.SearchQuery.ToLower()

        for ($i = 0; $i -lt $items.Count; $i++) {
            if ($items[$i].Name.ToLower().StartsWith($q)) {
                $this.CursorIndex = $i
                $this.AdjustViewport()
                return
            }
        }
        for ($i = 0; $i -lt $items.Count; $i++) {
            if ($items[$i].Name.ToLower().Contains($q)) {
                $this.CursorIndex = $i
                $this.AdjustViewport()
                return
            }
        }
    }

    [void]AdjustViewport() {
        $winH = [Console]::WindowHeight
        $visibleRows = [Math]::Max(1, $winH - 6)
        $count = $this.CurrentDir.Children.Count

        if ($count -eq 0) {
            $this.CursorIndex = 0
            $this.ViewportTop = 0
            return
        }

        $this.CursorIndex = [Math]::Max(0, [Math]::Min($this.CursorIndex, $count - 1))

        if ($this.CursorIndex -lt $this.ViewportTop) {
            $this.ViewportTop = $this.CursorIndex
        } elseif ($this.CursorIndex -ge $this.ViewportTop + $visibleRows) {
            $this.ViewportTop = $this.CursorIndex - $visibleRows + 1
        }
    }

    [void]Draw() {
        $winW = [Console]::WindowWidth
        $winH = [Console]::WindowHeight

        if ($winW -lt 70 -or $winH -lt 10) {
            Clear-Host
            Write-Host "Terminal window too small (Minimum: 70x10)" -ForegroundColor Red
            return
        }

        $sb = [System.Text.StringBuilder]::new()

        # Header 1: Path & Info
        $pathStr = Get-NodeFullPath $this.CurrentDir
        $volStr = (Format-ByteSize $this.CurrentDir.Size).Trim()
        $headerText = " Path: $pathStr (Total: $volStr | {0:N0} Subfiles | {1:N0} Subdirs)" -f $this.CurrentDir.FileCount, $this.CurrentDir.DirCount
        if ($headerText.Length -gt $winW) { $headerText = $headerText.Substring(0, $winW) }

        [void]$sb.AppendLine(("=" * $winW))
        [void]$sb.AppendLine($headerText.PadRight($winW))
        [void]$sb.AppendLine(("=" * $winW))

        # Table Column Headers
        $colHeader = " MODE          SIZE     SUBDIRS    SUBFILES  NAME"
        [void]$sb.AppendLine($colHeader.PadRight($winW))
        [void]$sb.AppendLine((" " + ("-" * ($winW - 2))))

        # Rows
        $items = $this.CurrentDir.Children
        $visibleRows = [Math]::Max(1, $winH - 6)

        for ($i = 0; $i -lt $visibleRows; $i++) {
            $rowIdx = $this.ViewportTop + $i
            if ($rowIdx -ge $items.Count) {
                [void]$sb.AppendLine("".PadRight($winW))
                continue
            }

            $node = $items[$rowIdx]
            $isHighlighted = ($rowIdx -eq $this.CursorIndex) -and (-not $this.SearchMode)
            
            $prefix = if ($isHighlighted) { ">" } else { " " }
            $modeStr = $node.Mode.PadRight(8)
            $sizeStr = (Format-ByteSize $node.Size).PadLeft(10)
            $subdirsStr = (if ($node.IsDir) { "{0,10:N0}" -f $node.DirCount } else { "         -" })
            $subfilesStr = (if ($node.IsDir) { "{0,10:N0}" -f $node.FileCount } else { "         -" })

            $nameStr = $node.Name
            if ($node.IsDir) {
                $nameStr = if ($node.AccessDenied) { "[Access Denied] $nameStr/" } else { "$nameStr/" }
            }

            $line = "$prefix {0} {1} {2} {3}  {4}" -f $modeStr, $sizeStr, $subdirsStr, $subfilesStr, $nameStr
            if ($line.Length -gt $winW) { $line = $line.Substring(0, [Math]::Max(0, $winW - 3)) + "..." }
            
            [void]$sb.AppendLine($line.PadRight($winW))
        }

        # Footer
        [void]$sb.AppendLine(("=" * $winW))
        if ($this.SearchMode) {
            $footer = " Quick Jump: $($this.SearchQuery)"
        } else {
            $footer = " [UP/DOWN] Move  [ENTER/RIGHT] Open  [BACKSPACE/LEFT] Up  [/] Quick Jump  [q] Quit"
        }
        if ($footer.Length -gt $winW) { $footer = $footer.Substring(0, $winW) }
        [void]$sb.Append($footer.PadRight($winW))

        # Atomic screen write to prevent flickering
        [Console]::SetCursorPosition(0, 0)
        Write-Host $sb.ToString() -NoNewline
    }
}

# ---------------------------------------------------------------------------
# Main Execution Entry Point
# ---------------------------------------------------------------------------
try {
    # Phase 1: Scan
    $scanner = [Scanner]::new()
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $rootNode = $scanner.Scan($Path)
    $stopwatch.Stop()

    # Phase 2: Summary
    Show-Summary -rootNode $rootNode -durationSec $stopwatch.Elapsed.TotalSeconds -inaccessibleCount $scanner.InaccessibleCount

    # Phase 3: Interactive TUI
    $tui = [DiskExplorerTUI]::new($rootNode)
    $tui.Run()
}
catch {
    Write-Error $_
}
