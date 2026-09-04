param (
    [string]$Path = "."
)

# ---------------------------------------------------------------------------
# Helper: Create a standard Node Hashtable
# ---------------------------------------------------------------------------
function New-Node {
    param($Name, $IsDir, $Size, $Mode, $Parent)
    return @{
        Name         = $Name
        IsDir        = $IsDir
        Size         = [int64]$Size
        Mode         = $Mode
        FileCount    = 0
        DirCount     = 0
        Children     = [System.Collections.ArrayList]@()
        Parent       = $Parent
        AccessDenied = $false
    }
}

function Format-ByteSize([int64]$bytes) {
    if ($bytes -ge 1TB) { return ("{0,7:N2} TB" -f ($bytes / 1TB)) }
    if ($bytes -ge 1GB) { return ("{0,7:N2} GB" -f ($bytes / 1GB)) }
    if ($bytes -ge 1MB) { return ("{0,7:N2} MB" -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ("{0,7:N2} KB" -f ($bytes / 1KB)) }
    return ("{0,7:N2}  B" -f [double]$bytes)
}

function Get-FullPath($node) {
    $parts = [System.Collections.ArrayList]@()
    $curr = $node
    while ($null -ne $curr) {
        [void]$parts.Add($curr.Name)
        $curr = $curr.Parent
    }
    $parts.Reverse()
    return [System.IO.Path]::Combine([string[]]$parts)
}

# ---------------------------------------------------------------------------
# Phase 1: Directory Scanning & Aggregation Functions
# ---------------------------------------------------------------------------
$script:DiscoveredCount = 0
$script:InaccessibleCount = 0

function Scan-Directory($parentNode, $currentPath) {
    try {
        $entries = Get-ChildItem -LiteralPath $currentPath -Force -ErrorAction Stop
        foreach ($entry in $entries) {
            $script:DiscoveredCount++
            if ($script:DiscoveredCount % 200 -eq 0) {
                Write-Host ("`rProgress: {0:N0} items discovered..." -f $script:DiscoveredCount) -NoNewline
            }

            $isDir = $entry.PSIsContainer
            $size = if ($isDir) { 0 } else { $entry.Length }
            $mode = if ($entry.Mode) { $entry.Mode } else { "------" }

            $childNode = New-Node -Name $entry.Name -IsDir $isDir -Size $size -Mode $mode -Parent $parentNode
            [void]$parentNode.Children.Add($childNode)

            if ($isDir) {
                Scan-Directory -parentNode $childNode -currentPath $entry.FullName
            }
        }
    }
    catch {
        $parentNode.AccessDenied = $true
        $script:InaccessibleCount++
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

    # Sort children descending by size
    $sorted = $parentNode.Children | Sort-Object -Property { $_.Size } -Descending
    $parentNode.Children = [System.Collections.ArrayList]@($sorted)
}

function Start-Scan($targetPath) {
    $resolvedPath = (Resolve-Path -LiteralPath $targetPath).Path
    $item = Get-Item -LiteralPath $resolvedPath -Force -ErrorAction Stop

    $rootNode = New-Node -Name $item.FullName -IsDir $item.PSIsContainer -Size 0 -Mode $item.Mode -Parent $null

    if (-not $item.PSIsContainer) {
        $rootNode.Size = $item.Length
        $rootNode.FileCount = 1
        return $rootNode
    }

    Scan-Directory -parentNode $rootNode -currentPath $item.FullName
    Write-Host ("`rProgress: {0:N0} items discovered... Done.`n" -f $script:DiscoveredCount)
    return $rootNode
}

# ---------------------------------------------------------------------------
# Phase 2: Summary Presentation
# ---------------------------------------------------------------------------
function Show-Summary($rootNode, [double]$durationSec) {
    $vol = (Format-ByteSize $rootNode.Size).Trim()
    
    Write-Host ("=" * 70) -ForegroundColor Cyan
    Write-Host "SCAN SUMMARY" -ForegroundColor Cyan
    Write-Host ("=" * 70) -ForegroundColor Cyan
    Write-Host ("Path Scanned         : {0}" -f $rootNode.Name)
    Write-Host ("Execution Time       : {0:N2} seconds" -f $durationSec)
    Write-Host ("Total Items Found    : {0:N0} files | {1:N0} directories" -f $rootNode.FileCount, $rootNode.DirCount)
    Write-Host ("Total Volume         : {0}" -f $vol)
    Write-Host ("Inaccessible Folders : {0} [Access Denied]" -f $script:InaccessibleCount)
    Write-Host ("=" * 70) -ForegroundColor Cyan
    
    Write-Host "`nPress [ENTER] to launch interactive explorer..." -ForegroundColor Yellow
    [void][Console]::ReadLine()
}

# ---------------------------------------------------------------------------
# Phase 3: Interactive TUI Loop
# ---------------------------------------------------------------------------
function Start-TUI($rootNode) {
    $currentDir = $rootNode
    $cursorIndex = 0
    $viewportTop = 0
    $searchMode = $false
    $searchQuery = ""

    try { [Console]::CursorVisible = $false } catch {}

    while ($true) {
        $winW = [Console]::WindowWidth
        $winH = [Console]::WindowHeight

        if ($winW -lt 70 -or $winH -lt 10) {
            Clear-Host
            Write-Host "Terminal window too small (Minimum: 70x10)" -ForegroundColor Red
            Start-Sleep -Milliseconds 200
            continue
        }

        # Clamp & adjust viewport
        $items = $currentDir.Children
        $count = $items.Count
        $visibleRows = [Math]::Max(1, $winH - 6)

        if ($count -eq 0) {
            $cursorIndex = 0
            $viewportTop = 0
        } else {
            $cursorIndex = [Math]::Max(0, [Math]::Min($cursorIndex, $count - 1))
            if ($cursorIndex -lt $viewportTop) {
                $viewportTop = $cursorIndex
            } elseif ($cursorIndex -ge $viewportTop + $visibleRows) {
                $viewportTop = $cursorIndex - $visibleRows + 1
            }
        }

        # Build Screen Buffer
        $sb = [System.Text.StringBuilder]::new()

        $pathStr = Get-FullPath $currentDir
        $volStr = (Format-ByteSize $currentDir.Size).Trim()
        $headerText = " Path: $pathStr (Total: $volStr | {0:N0} Subfiles | {1:N0} Subdirs)" -f $currentDir.FileCount, $currentDir.DirCount
        if ($headerText.Length -gt $winW) { $headerText = $headerText.Substring(0, $winW) }

        [void]$sb.AppendLine(("=" * $winW))
        [void]$sb.AppendLine($headerText.PadRight($winW))
        [void]$sb.AppendLine(("=" * $winW))

        $colHeader = " MODE          SIZE     SUBDIRS    SUBFILES  NAME"
        [void]$sb.AppendLine($colHeader.PadRight($winW))
        [void]$sb.AppendLine((" " + ("-" * ($winW - 2))))

        for ($i = 0; $i -lt $visibleRows; $i++) {
            $rowIdx = $viewportTop + $i
            if ($rowIdx -ge $count) {
                [void]$sb.AppendLine("".PadRight($winW))
                continue
            }

            $node = $items[$rowIdx]
            $isHighlighted = ($rowIdx -eq $cursorIndex) -and (-not $searchMode)
            
            $prefix = if ($isHighlighted) { ">" } else { " " }
            $modeStr = $node.Mode.PadRight(8)
            $sizeStr = (Format-ByteSize $node.Size).PadLeft(10)
            $subdirsStr = if ($node.IsDir) { "{0,10:N0}" -f $node.DirCount } else { "         -" }
            $subfilesStr = if ($node.IsDir) { "{0,10:N0}" -f $node.FileCount } else { "         -" }

            $nameStr = $node.Name
            if ($node.IsDir) {
                $nameStr = if ($node.AccessDenied) { "[Access Denied] $nameStr/" } else { "$nameStr/" }
            }

            $line = "$prefix {0} {1} {2} {3}  {4}" -f $modeStr, $sizeStr, $subdirsStr, $subfilesStr, $nameStr
            if ($line.Length -gt $winW) { $line = $line.Substring(0, [Math]::Max(0, $winW - 3)) + "..." }
            
            [void]$sb.AppendLine($line.PadRight($winW))
        }

        [void]$sb.AppendLine(("=" * $winW))
        $footer = if ($searchMode) { " Quick Jump: $searchQuery" } else { " [UP/DOWN] Move  [ENTER/RIGHT] Open  [BACKSPACE/LEFT] Up  [/] Quick Jump  [q] Quit" }
        if ($footer.Length -gt $winW) { $footer = $footer.Substring(0, $winW) }
        [void]$sb.Append($footer.PadRight($winW))

        # Render buffer
        [Console]::SetCursorPosition(0, 0)
        Write-Host $sb.ToString() -NoNewline

        # Handle Key Inputs
        $key = [Console]::ReadKey($true)

        if ($searchMode) {
            if ($key.Key -in @([ConsoleKey]::Enter, [ConsoleKey]::Escape)) {
                $searchMode = $false
                $searchQuery = ""
            } elseif ($key.Key -eq [ConsoleKey]::Backspace) {
                if ($searchQuery.Length -gt 0) {
                    $searchQuery = $searchQuery.Substring(0, $searchQuery.Length - 1)
                }
            } elseif (-not [char]::IsControl($key.KeyChar)) {
                $searchQuery += $key.KeyChar
                # Prefix search
                $q = $searchQuery.ToLower()
                for ($idx = 0; $idx -lt $count; $idx++) {
                    if ($items[$idx].Name.ToLower().StartsWith($q)) {
                        $cursorIndex = $idx
                        break
                    }
                }
            }
        } else {
            switch ($key.Key) {
                ([ConsoleKey]::Q) { 
                    try { [Console]::CursorVisible = $true } catch {}
                    Clear-Host
                    return 
                }
                ([ConsoleKey]::UpArrow)   { if ($cursorIndex -gt 0) { $cursorIndex-- } }
                ([ConsoleKey]::DownArrow) { if ($cursorIndex -lt $count - 1) { $cursorIndex++ } }
                ([ConsoleKey]::Enter)     { 
                    if ($count -gt 0 -and $items[$cursorIndex].IsDir -and -not $items[$cursorIndex].AccessDenied) {
                        $currentDir = $items[$cursorIndex]
                        $cursorIndex = 0
                        $viewportTop = 0
                    }
                }
                ([ConsoleKey]::RightArrow) { 
                    if ($count -gt 0 -and $items[$cursorIndex].IsDir -and -not $items[$cursorIndex].AccessDenied) {
                        $currentDir = $items[$cursorIndex]
                        $cursorIndex = 0
                        $viewportTop = 0
                    }
                }
                ([ConsoleKey]::Backspace) { 
                    if ($null -ne $currentDir.Parent) {
                        $prev = $currentDir
                        $currentDir = $currentDir.Parent
                        $cursorIndex = [Math]::Max(0, $currentDir.Children.IndexOf($prev))
                        $viewportTop = 0
                    }
                }
                ([ConsoleKey]::LeftArrow) { 
                    if ($null -ne $currentDir.Parent) {
                        $prev = $currentDir
                        $currentDir = $currentDir.Parent
                        $cursorIndex = [Math]::Max(0, $currentDir.Children.IndexOf($prev))
                        $viewportTop = 0
                    }
                }
                ([ConsoleKey]::Oem2)   { $searchMode = $true; $searchQuery = "" } # '/' key
                ([ConsoleKey]::Divide) { $searchMode = $true; $searchQuery = "" }
            }
        }
    }
}

# ---------------------------------------------------------------------------
# Main Execution
# ---------------------------------------------------------------------------
try {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $root = Start-Scan -targetPath $Path
    $sw.Stop()

    Show-Summary -rootNode $root -durationSec $sw.Elapsed.TotalSeconds
    Start-TUI -rootNode $root
}
catch {
    Write-Error $_
}
