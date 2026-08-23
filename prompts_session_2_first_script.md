
# Prompt

The following are Software Requirements Specification for a High-Performance Pure-Python Terminal Disk Usage & Hierarchy Explorer. Based on these requirements write out a single Python file that satisfies these requirements.

---

## 1. System Overview & Objectives
The software is an interactive, full-screen Terminal User Interface (TUI) utility for Linux environments designed to inspect and analyze directory structures and disk space consumption. It operates strictly using Python’s standard library, requiring zero external dependencies.

The tool executes in three discrete phases:
1. **Full Upfront Recursive Scan**: Traverses the targeted directory tree, recording metadata and calculating aggregated recursive sizes and counts while staying within a strict memory budget for up to 10 million filesystem nodes.
2. **Pre-TUI Summary Presentation**: Outputs high-level scan analytics (duration, file totals, data volume, and access errors) before switching the terminal context.
3. **Interactive Navigation Viewport (Curses TUI)**: Renders a scrollable, size-sorted hierarchy allowing seamless traversal, fast-jump auto-completion, and per-item metadata inspection.

---

## 2. Environment & Constraints

| Parameter | Specification |
| :--- | :--- |
| **Language Runtime** | Python 3.8+ (Standard Library ONLY). |
| **Operating System** | Linux (POSIX compliant). |
| **Target Scale** | $10^7$ (10,000,000) filesystem entries; total capacities from 100 GB to several TBs. |
| **Max Memory Budget** | $\le 2.5\text{ GB}$ Peak Resident Set Size (RSS) during scan; $\le 1.8\text{ GB}$ steady-state in TUI. |
| **External Dependencies** | Strictly forbidden. All functionality must resolve through built-in packages: `os`, `sys`, `stat`, `pwd`, `grp`, `time`, `math`, `curses`, `argparse`, `gc`. |

---

## 3. Command-Line Interface (CLI) Specification

```
usage: disk_explorer.py [-h] [-a] [PATH]

Positional Arguments:
  PATH                  The root directory path to scan. Defaults to the current 
                        working directory ('.') if omitted.

Optional Arguments:
  -h, --help            Show this help message and exit.
  -a, --apparent-size   Compute apparent file size (st_size) instead of the default 
                        actual allocated disk space (st_blocks * 512).
```

---

## 4. Phase 1: Filesystem Discovery & In-Memory Data Model

### 4.1. In-Memory Node Representation (`FSNode`)
To fit 10 million nodes in $< 2\text{ GB}$ of RAM, generic Python dictionaries and `__dict__` overhead are prohibited. All nodes must use an explicit `__slots__` memory layout.

```python
class FSNode:
    __slots__ = (
        'name',           # str: Basename of the file/dir only (not full path)
        'is_dir',         # bool: True if directory, False otherwise
        'size',           # int: Own size (files) or cumulative subtree size (dirs)
        'mode',           # int: Raw POSIX st_mode integer (permissions & file type)
        'uid',            # int: Owner User ID
        'gid',            # int: Owner Group ID
        'file_count',     # int: Total recursive files contained (0 for regular files)
        'dir_count',      # int: Total recursive subdirectories contained (0 for regular files)
        'children',       # list[FSNode] | None: Child nodes if directory; None if file
        'parent',         # FSNode | None: Pointer to parent directory node
        'access_denied'   # bool: True if directory could not be opened/read
    )
```

#### Memory Architecture Rules:
1. **Basename Storage Only**: Nodes must only store `entry.name` as `self.name`. Absolute paths must be resolved dynamically by traversing `node.parent` pointers up to the root.
2. **Raw Primitive Types**: No formatted strings (e.g., `"rwxr-xr-x"`, `"root"`, `"1.4 GB"`) may be stored on the node. String conversions occur lazily at rendering time.
3. **Child Containers**: `self.children` is initialized as a Python list for directories and `None` for non-directories.

### 4.2. Scanning Mechanics
1. **Directory Traversal**: Traversal must use `os.scandir()` recursively to avoid redundant `stat` system calls.
2. **Live Scan Progress**: A single-line standard output status update must be emitted (e.g., throttled to update every 10,000 files or 250ms) to indicate progress:
   $$\text{Progress: } N \text{ items discovered...}$$
3. **Symlink Policy**: 
   * Symbolic links must **not** be followed (`follow_symlinks=False`).
   * Symlinks are treated as leaf pointer files. Their size is taken from the symlink itself (the size of the target path string).
4. **Hard Link Deduplication**:
   * A tracking set containing `(st_dev, st_ino)` tuples must be maintained during the scan.
   * If a `(st_dev, st_ino)` key has already been observed, the file’s size is counted as `0` bytes toward the cumulative folder size to prevent duplicate disk usage calculations. The file entry itself remains present in the directory tree.
5. **Permission & Access Error Handling**:
   * If `os.scandir()` raises `PermissionError` (or `OSError` with `EACCES`/`EPERM`), the directory must still be added to the tree.
   * The node must set `access_denied = True`, `children = []`, and increment the global inaccessible folder counter. The scan must continue without aborting.

### 4.3. Size Calculation Metric
* **Default Mode (Allocated Disk Space)**:
  $$\text{size} = \text{stat\_result.st\_blocks} \times 512$$
* **Apparent Size Mode (`-a` / `--apparent-size`)**:
  $$\text{size} = \text{stat\_result.st\_size}$$

### 4.4. Bottom-Up Aggregation Algorithm
After a directory’s immediate children are scanned, a post-order traversal aggregates metrics upward:
$$\text{dir.size} = \sum_{c \in \text{children}} c\text{.size}$$
$$\text{dir.file\_count} = \sum_{c \in \text{children}} \begin{cases} 1 + c\text{.file\_count}, & \text{if } c\text{.is\_dir} = \text{False} \\ c\text{.file\_count}, & \text{if } c\text{.is\_dir} = \text{True} \end{cases}$$
$$\text{dir.dir\_count} = \sum_{c \in \text{children}} \begin{cases} 0, & \text{if } c\text{.is\_dir} = \text{False} \\ 1 + c\text{.dir\_count}, & \text{if } c\text{.is\_dir} = \text{True} \end{cases}$$

### 4.5. Post-Scan Memory Cleanup
Immediately upon completing the recursive aggregation:
1. The `seen_inodes` deduplication set must be explicitly destroyed (`del seen_inodes`).
2. `gc.collect()` must be called to reclaim memory before initializing the TUI.

---

## 5. Phase 2: Pre-TUI Summary Screen

Before entering curses mode, the program must write a summary report to standard output and pause briefly or await a keypress:

```
======================================================================
SCAN SUMMARY
======================================================================
Path Scanned         : /var/log
Execution Time       : 14.82 seconds
Total Items Found    : 4,129,481 files | 342,109 directories
Total Volume         : 487.34 GB (Allocated Space)
Inaccessible Folders : 12 [Access Denied]
======================================================================
Press [ENTER] to launch interactive explorer...
```

---

## 6. Phase 3: Interactive Terminal User Interface (TUI)

The interactive interface must use Python's built-in `curses` module, standard raw mode, and handle display restoration cleanly via `curses.wrapper()`.

```
====================================================================================================
 Path: /usr/lib (Total: 4.82 GB | 14,203 Subfiles | 1,842 Subdirs)
====================================================================================================
 PERMS       OWNER     GROUP         SIZE     SUBDIRS    SUBFILES  NAME
 --------------------------------------------------------------------------------------------------
 drwxr-xr-x  root      root       1.85 GB         412        8219  x86_64-linux-gnu/
 drwxr-xr-x  root      root       1.12 GB         120        2194  modules/
 -rwxr-xr-x  root      root     482.10 MB           -           -  libLLVM-14.so.1
 drwxr-xr-x  root      root     120.40 MB          45         980  jvm/
 drwx------  root      root       0.00  B           0           0  [Access Denied] private/
 -rw-r--r--  root      root      12.45 KB           -           -  os-release
====================================================================================================
 [UP/DOWN] Move  [ENTER/RIGHT] Open  [BACKSPACE/LEFT] Up  [/] Quick Jump  [q] Quit
```

### 6.1. Display & Formatting Specifications

1. **Sorting**: Items in the current directory view must be sorted **strictly by `size` descending**. Files and directories are mixed together based on their computed volume.
2. **Column Layout**:
   * **PERMS**: 10-character standard POSIX string (e.g., `drwxr-xr-x`, `-rw-r--r--`) generated via `stat.filemode(node.mode)`.
   * **OWNER**: Resolved username via `pwd.getpwuid(node.uid)`. If unresolvable, display numeric UID. Lookups must be cached in a runtime `dict`.
   * **GROUP**: Resolved group name via `grp.getgrgid(node.gid)`. If unresolvable, display numeric GID. Lookups must be cached in a runtime `dict`.
   * **SIZE**: Human-readable IEC/SI-formatted string right-aligned to a fixed width (e.g., `  1.85 GB`, `512.00 KB`, `  4.00  B`).
   * **SUBDIRS**: Formatted integer with comma separators for directories; hyphen (`-`) for regular files.
   * **SUBFILES**: Formatted integer with comma separators for directories; hyphen (`-`) for regular files.
   * **NAME**: Display name. If `is_dir=True`, append a trailing slash `/`. If `access_denied=True`, prefix with `[Access Denied] `.
3. **Text Truncation**: If the terminal width cannot accommodate long filenames, the filename must be truncated with trailing ellipsis (`...`) to prevent line wrapping and display corruption.

### 6.2. Navigation & Viewport State Machine
The UI maintains three state variables per directory view:
* `current_dir`: The `FSNode` pointer representing the open directory.
* `cursor_index`: Integer $[0, N-1]$ tracking the currently highlighted line.
* `viewport_top`: Integer $[0, N-1]$ tracking the first visible row on screen.

#### Viewport Scrolling Logic:
* When `cursor_index < viewport_top`: `viewport_top = cursor_index`
* When `cursor_index >= viewport_top + visible_rows`: `viewport_top = cursor_index - visible_rows + 1`

#### Keybindings:

| Key Input | Action | Behavior |
| :--- | :--- | :--- |
| `KEY_UP` / `k` | Move Selection Up | Decrement `cursor_index` (clamped at `0`). Adjust viewport. |
| `KEY_DOWN` / `j` | Move Selection Down | Increment `cursor_index` (clamped at $N-1$). Adjust viewport. |
| `KEY_ENTER` / `\n` / `KEY_RIGHT` / `l` | Enter Directory | If selected item is a directory, set `current_dir = selected_node`, reset `cursor_index = 0`, `viewport_top = 0`. |
| `KEY_BACKSPACE` / `KEY_LEFT` / `h` | Ascend Directory | If `current_dir.parent` is not `None`, set `current_dir = current_dir.parent`. Restore cursor focus to the directory just exited. |
| `/` | Quick Jump Mode | Opens an inline search prompt on the bottom status bar. |
| `KEY_RESIZE` | Window Resize | Read new terminal bounds via `curses.getmaxyx()`, clamp viewport/cursor indices, and trigger immediate full-screen redraw. |
| `q` / `Q` | Exit Application | Gracefully exit curses mode, restore terminal state, and terminate process. |

### 6.3. Quick Jump / Search Subsystem
1. Pressing `/` activates interactive prompt mode at the bottom row.
2. As the user types characters:
   * The program performs a case-insensitive prefix match (fallback to substring match) against `node.name` for all items in `current_dir.children`.
   * The selection cursor immediately jumps to the first matching index, scrolling the viewport if necessary.
3. Pressing `KEY_ENTER` or `ESCAPE` exits Search Mode and returns input focus to regular navigation.

---

## 7. Formatting & Conversion Reference

### 7.1. Dynamic Unit Conversion Table
Sizes are formatted into binary units ($1024$ base):

$$\text{Unit} = \begin{cases} 
\text{B}, & \text{size} < 1024^1 \\
\text{KB}, & 1024^1 \le \text{size} < 1024^2 \\
\text{MB}, & 1024^2 \le \text{size} < 1024^3 \\
\text{GB}, & 1024^3 \le \text{size} < 1024^4 \\
\text{TB}, & \text{size} \ge 1024^4 
\end{cases}$$

Format string: `f"{val:.2f} {unit:>2}"`

### 7.2. User & Group ID Lookup Caches
Lookups must be wrapped with memoized handlers to avoid repeated C library calls:

```python
UID_CACHE = {}
GID_CACHE = {}

def get_owner(uid: int) -> str:
    if uid not in UID_CACHE:
        try:
            UID_CACHE[uid] = pwd.getpwuid(uid).pw_name
        except KeyError:
            UID_CACHE[uid] = str(uid)
    return UID_CACHE[uid]

def get_group(gid: int) -> str:
    if gid not in GID_CACHE:
        try:
            GID_CACHE[gid] = grp.getgrgid(gid).gr_name
        except KeyError:
            GID_CACHE[gid] = str(gid)
    return GID_CACHE[gid]
```

---

## 8. Non-Functional & Robustness Requirements

1. **Terminal Cleanup Guarantee**: All `curses` initialization must be enclosed within `curses.wrapper()` or a `try...finally` block that unconditionally invokes `curses.nocbreak()`, `curses.echo()`, `curses.endwin()`, and `curses.curs_set(1)` to ensure the user's terminal is never left in a corrupted state upon crash or exit.
2. **Terminal Size Minimums**: If the terminal window is smaller than $80 \times 10$ columns/rows, the TUI must display a centered warning: `"Terminal window too small (Minimum: 80x10)"` until resized.
3. **Encoding & Special Characters**: Filenames with unprintable characters, emojis, or invalid UTF-8 sequences must be rendered safely (e.g., using `repr()` escaping or `surrogateescape` handling) without causing `curses.addstr()` to throw exceptions.
4. **Recursion Safety**: The recursive aggregation must not exceed Python’s recursion limit for deep structures. The recursion limit must be raised safely (`sys.setrecursionlimit(max(10000, new_depth))`) or executed using an explicit iterative stack.


<HR>
# Response from Gemini 3.7 Flash 'medium' on 2026-08-22


Here is the complete, high-performance, single-file implementation adhering strictly to all requirements and constraints specified in the Software Requirements Specification.

```python
#!/usr/bin/env python3
"""
High-Performance Pure-Python Terminal Disk Usage & Hierarchy Explorer.
Zero external dependencies. Designed for scale and strict memory budgets.
"""

import argparse
import curses
import gc
import grp
import os
import pwd
import stat
import sys
import time

# Safely elevate the recursion limit to support deep directory trees
sys.setrecursionlimit(max(100000, sys.getrecursionlimit()))

# ---------------------------------------------------------------------------
# Caches for User and Group resolution
# ---------------------------------------------------------------------------
UID_CACHE = {}
GID_CACHE = {}


def get_owner(uid: int) -> str:
    """Resolve numeric UID to username with caching."""
    if uid not in UID_CACHE:
        try:
            UID_CACHE[uid] = pwd.getpwuid(uid).pw_name
        except (KeyError, OverflowError):
            UID_CACHE[uid] = str(uid)
    return UID_CACHE[uid]


def get_group(gid: int) -> str:
    """Resolve numeric GID to group name with caching."""
    if gid not in GID_CACHE:
        try:
            GID_CACHE[gid] = grp.getgrgid(gid).gr_name
        except (KeyError, OverflowError):
            GID_CACHE[gid] = str(gid)
    return GID_CACHE[gid]


# ---------------------------------------------------------------------------
# In-Memory Filesystem Node Representation
# ---------------------------------------------------------------------------
class FSNode:
    __slots__ = (
        'name',           # str: Basename only (or root path for root node)
        'is_dir',         # bool: True if directory, False otherwise
        'size',           # int: Own size (files) or cumulative subtree size (dirs)
        'mode',           # int: Raw POSIX st_mode integer
        'uid',            # int: Owner User ID
        'gid',            # int: Owner Group ID
        'file_count',     # int: Total recursive files contained
        'dir_count',      # int: Total recursive subdirectories contained
        'children',       # list[FSNode] | None: Child nodes if directory; None if file
        'parent',         # FSNode | None: Pointer to parent node
        'access_denied'   # bool: True if directory could not be opened/read
    )

    def __init__(self, name: str, is_dir: bool, mode: int, uid: int, gid: int,
                 size: int = 0, parent: 'FSNode | None' = None):
        self.name = name
        self.is_dir = is_dir
        self.size = size
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.file_count = 0
        self.dir_count = 0
        self.children = [] if is_dir else None
        self.parent = parent
        self.access_denied = False


def get_full_path(node: FSNode) -> str:
    """Dynamically reconstruct the absolute/full path by ascending parent pointers."""
    parts = []
    curr = node
    while curr is not None:
        parts.append(curr.name)
        curr = curr.parent
    parts.reverse()
    if not parts:
        return ""
    if len(parts) == 1:
        return parts[0]
    return os.path.join(parts[0], *parts[1:])


def format_size(size_bytes: int) -> str:
    """Format byte size into binary IEC units."""
    if size_bytes < 1024:
        return f"{float(size_bytes):6.2f}  B"
    elif size_bytes < 1024 ** 2:
        return f"{size_bytes / 1024:6.2f} KB"
    elif size_bytes < 1024 ** 3:
        return f"{size_bytes / (1024 ** 2):6.2f} MB"
    elif size_bytes < 1024 ** 4:
        return f"{size_bytes / (1024 ** 3):6.2f} GB"
    else:
        return f"{size_bytes / (1024 ** 4):6.2f} TB"


def sanitize_str(s: str) -> str:
    """Sanitize string for curses display, replacing control characters."""
    return "".join(c if c.isprintable() else "?" for c in s)


# ---------------------------------------------------------------------------
# Phase 1: Filesystem Discovery & Aggregation
# ---------------------------------------------------------------------------
class Scanner:
    def __init__(self, root_path: str, apparent_size: bool):
        self.root_path = os.path.abspath(root_path)
        self.apparent_size = apparent_size
        self.seen_inodes = set()
        self.discovered_count = 0
        self.inaccessible_count = 0
        self.last_progress_time = 0.0
        self.last_progress_count = 0

    def calc_size(self, st: os.stat_result) -> int:
        if self.apparent_size:
            return st.st_size
        if hasattr(st, 'st_blocks'):
            return st.st_blocks * 512
        return st.st_size

    def update_progress(self):
        self.discovered_count += 1
        now = time.time()
        if (self.discovered_count - self.last_progress_count >= 10000) or (now - self.last_progress_time >= 0.25):
            sys.stdout.write(f"\rProgress: {self.discovered_count:,} items discovered...")
            sys.stdout.flush()
            self.last_progress_time = now
            self.last_progress_count = self.discovered_count

    def scan(self) -> FSNode:
        self.last_progress_time = time.time()
        try:
            root_st = os.stat(self.root_path, follow_symlinks=False)
        except OSError as e:
            sys.stderr.write(f"Error accessing root path {self.root_path}: {e}\n")
            sys.exit(1)

        is_dir = stat.S_ISDIR(root_st.st_mode)
        root_node = FSNode(
            name=self.root_path,
            is_dir=is_dir,
            mode=root_st.st_mode,
            uid=root_st.st_uid,
            gid=root_st.st_gid,
            size=0,
            parent=None
        )

        if not is_dir:
            root_node.size = self.calc_size(root_st)
            root_node.file_count = 1
            return root_node

        self.seen_inodes.add((root_st.st_dev, root_st.st_ino))
        self._scan_dir(root_node, self.root_path)

        # Clear progress line
        sys.stdout.write(f"\rProgress: {self.discovered_count:,} items discovered... Done.\n")
        sys.stdout.flush()

        # Post-scan memory cleanup
        del self.seen_inodes
        self.seen_inodes = None
        gc.collect()

        return root_node

    def _scan_dir(self, parent_node: FSNode, dir_path: str):
        try:
            with os.scandir(dir_path) as it:
                for entry in it:
                    self.update_progress()
                    try:
                        is_symlink = entry.is_symlink()
                        # Treat symlinks as leaf pointer files without following target
                        st = entry.stat(follow_symlinks=False)
                        is_dir = stat.S_ISDIR(st.st_mode) and not is_symlink
                    except OSError:
                        # Fallback default if stat fails
                        st = None
                        is_dir = False

                    mode = st.st_mode if st else 0
                    uid = st.st_uid if st else 0
                    gid = st.st_gid if st else 0

                    # Hard link deduplication & size calculation
                    allocated_size = 0
                    if st is not None:
                        inode_key = (st.st_dev, st.st_ino)
                        if inode_key in self.seen_inodes:
                            allocated_size = 0
                        else:
                            self.seen_inodes.add(inode_key)
                            allocated_size = self.calc_size(st)

                    node = FSNode(
                        name=entry.name,
                        is_dir=is_dir,
                        mode=mode,
                        uid=uid,
                        gid=gid,
                        size=allocated_size,
                        parent=parent_node
                    )
                    parent_node.children.append(node)

                    if is_dir:
                        self._scan_dir(node, entry.path)

        except (PermissionError, OSError):
            parent_node.access_denied = True
            self.inaccessible_count += 1

        # Post-order bottom-up aggregation
        total_size = 0
        total_files = 0
        total_dirs = 0

        for child in parent_node.children:
            total_size += child.size
            if child.is_dir:
                total_dirs += 1 + child.dir_count
                total_files += child.file_count
            else:
                total_files += 1

        parent_node.size = total_size
        parent_node.file_count = total_files
        parent_node.dir_count = total_dirs

        # Pre-sort children descending by size
        parent_node.children.sort(key=lambda x: x.size, reverse=True)


# ---------------------------------------------------------------------------
# Phase 2: Pre-TUI Summary Presentation
# ---------------------------------------------------------------------------
def display_summary(root_node: FSNode, duration: float, apparent_size: bool, inaccessible_count: int):
    mode_label = "Apparent Size" if apparent_size else "Allocated Space"
    total_volume_str = format_size(root_node.size).strip()
    
    print("=" * 70)
    print("SCAN SUMMARY")
    print("=" * 70)
    print(f"Path Scanned         : {root_node.name}")
    print(f"Execution Time       : {duration:.2f} seconds")
    print(f"Total Items Found    : {root_node.file_count:,} files | {root_node.dir_count:,} directories")
    print(f"Total Volume         : {total_volume_str} ({mode_label})")
    print(f"Inaccessible Folders : {inaccessible_count} [Access Denied]")
    print("=" * 70)
    
    try:
        input("Press [ENTER] to launch interactive explorer...")
    except (EOFError, KeyboardInterrupt):
        sys.exit(0)


# ---------------------------------------------------------------------------
# Phase 3: Interactive Terminal User Interface (Curses TUI)
# ---------------------------------------------------------------------------
class DiskExplorerTUI:
    def __init__(self, root_node: FSNode):
        self.root_node = root_node
        self.current_dir = root_node
        self.cursor_index = 0
        self.viewport_top = 0
        self.search_mode = False
        self.search_query = ""

    def run(self, stdscr):
        self.stdscr = stdscr
        curses.use_default_colors()
        curses.curs_set(0)
        self.stdscr.keypad(True)
        self.stdscr.timeout(100)  # Non-blocking poll for responsive resizing

        while True:
            self.draw()
            try:
                ch = self.stdscr.getch()
            except curses.error:
                continue

            if ch == -1:
                continue

            if self.search_mode:
                self.handle_search_input(ch)
            else:
                if self.handle_nav_input(ch):
                    break

    def handle_nav_input(self, ch: int) -> bool:
        items = self.current_dir.children or []
        num_items = len(items)

        if ch in (ord('q'), ord('Q')):
            return True  # Exit application

        elif ch in (curses.KEY_UP, ord('k'), ord('K')):
            if self.cursor_index > 0:
                self.cursor_index -= 1
                self.adjust_viewport()

        elif ch in (curses.KEY_DOWN, ord('j'), ord('J')):
            if self.cursor_index < num_items - 1:
                self.cursor_index += 1
                self.adjust_viewport()

        elif ch in (curses.KEY_ENTER, 10, 13, curses.KEY_RIGHT, ord('l'), ord('L')):
            if num_items > 0 and 0 <= self.cursor_index < num_items:
                selected = items[self.cursor_index]
                if selected.is_dir and not selected.access_denied:
                    self.current_dir = selected
                    self.cursor_index = 0
                    self.viewport_top = 0

        elif ch in (curses.KEY_BACKSPACE, curses.KEY_LEFT, ord('h'), ord('H'), 8, 127, curses.KEY_DC):
            if self.current_dir.parent is not None:
                exited_dir = self.current_dir
                self.current_dir = self.current_dir.parent
                # Restore cursor focus to exited directory
                parent_children = self.current_dir.children or []
                try:
                    self.cursor_index = parent_children.index(exited_dir)
                except ValueError:
                    self.cursor_index = 0
                self.viewport_top = 0
                self.adjust_viewport()

        elif ch == ord('/'):
            self.search_mode = True
            self.search_query = ""
            curses.curs_set(1)

        elif ch == curses.KEY_RESIZE:
            self.adjust_viewport()

        return False

    def handle_search_input(self, ch: int):
        if ch in (10, 13, curses.KEY_ENTER, 27):  # Enter or ESC
            self.search_mode = False
            self.search_query = ""
            curses.curs_set(0)
            return

        if ch in (curses.KEY_BACKSPACE, 8, 127, curses.KEY_DC):
            if self.search_query:
                self.search_query = self.search_query[:-1]
                self.perform_search()
        elif 32 <= ch <= 126:
            self.search_query += chr(ch)
            self.perform_search()

    def perform_search(self):
        if not self.search_query:
            return
        items = self.current_dir.children or []
        query_lower = self.search_query.lower()

        # Step 1: Prefix match
        for idx, child in enumerate(items):
            if child.name.lower().startswith(query_lower):
                self.cursor_index = idx
                self.adjust_viewport()
                return

        # Step 2: Substring match fallback
        for idx, child in enumerate(items):
            if query_lower in child.name.lower():
                self.cursor_index = idx
                self.adjust_viewport()
                return

    def adjust_viewport(self):
        max_y, _ = self.stdscr.getmaxyx()
        visible_rows = max(1, max_y - 6)  # 3 top header rows + 2 table header rows + 1 footer row
        items = self.current_dir.children or []
        num_items = len(items)

        if num_items == 0:
            self.cursor_index = 0
            self.viewport_top = 0
            return

        self.cursor_index = max(0, min(self.cursor_index, num_items - 1))

        if self.cursor_index < self.viewport_top:
            self.viewport_top = self.cursor_index
        elif self.cursor_index >= self.viewport_top + visible_rows:
            self.viewport_top = self.cursor_index - visible_rows + 1

    def draw(self):
        self.stdscr.erase()
        max_y, max_x = self.stdscr.getmaxyx()

        # Terminal minimum size enforcement (80x10)
        if max_x < 80 or max_y < 10:
            warning = "Terminal window too small (Minimum: 80x10)"
            row = max(0, max_y // 2)
            col = max(0, (max_x - len(warning)) // 2)
            try:
                self.stdscr.addnstr(row, col, warning, max_x)
            except curses.error:
                pass
            self.stdscr.refresh()
            return

        # Header 1: Current Path & Metadata
        curr_path = get_full_path(self.current_dir)
        total_vol = format_size(self.current_dir.size).strip()
        header_text = (f" Path: {curr_path} (Total: {total_vol} | "
                       f"{self.current_dir.file_count:,} Subfiles | {self.current_dir.dir_count:,} Subdirs)")
        
        self._safe_addstr(0, 0, "=" * max_x)
        self._safe_addstr(1, 0, header_text[:max_x])
        self._safe_addstr(2, 0, "=" * max_x)

        # Table Column Headers
        col_header = " PERMS       OWNER       GROUP             SIZE    SUBDIRS   SUBFILES  NAME"
        col_divider = " " + "-" * (max_x - 2)
        self._safe_addstr(3, 0, col_header[:max_x], curses.A_BOLD)
        self._safe_addstr(4, 0, col_divider[:max_x])

        # Table Rows Viewport
        items = self.current_dir.children or []
        visible_rows = max_y - 6
        num_items = len(items)

        for i in range(visible_rows):
            row_idx = self.viewport_top + i
            screen_y = 5 + i

            if row_idx >= num_items:
                break

            node = items[row_idx]
            is_highlighted = (row_idx == self.cursor_index) and not self.search_mode

            perms_str = stat.filemode(node.mode)
            owner_str = get_owner(node.uid)[:10].ljust(10)
            group_str = get_group(node.gid)[:10].ljust(10)
            size_str = format_size(node.size).rjust(10)
            subdirs_str = (f"{node.dir_count:,}" if node.is_dir else "-").rjust(10)
            subfiles_str = (f"{node.file_count:,}" if node.is_dir else "-").rjust(10)

            # Name formatting with dir slash and access denied notice
            if node.is_dir:
                if node.access_denied:
                    name_str = f"[Access Denied] {node.name}/"
                else:
                    name_str = f"{node.name}/"
            else:
                name_str = node.name

            name_str = sanitize_str(name_str)
            fixed_columns = f" {perms_str}  {owner_str}  {group_str}  {size_str} {subdirs_str} {subfiles_str}  "
            avail_name_width = max_x - len(fixed_columns)

            if avail_name_width > 0:
                if len(name_str) > avail_name_width:
                    name_display = name_str[:max(0, avail_name_width - 3)] + "..." if avail_name_width > 3 else name_str[:avail_name_width]
                else:
                    name_display = name_str
            else:
                name_display = ""

            line_text = (fixed_columns + name_display).ljust(max_x)[:max_x]
            attr = curses.A_REVERSE if is_highlighted else curses.A_NORMAL
            self._safe_addstr(screen_y, 0, line_text, attr)

        # Footer / Command Status Line
        footer_y = max_y - 1
        self._safe_addstr(footer_y - 1, 0, "=" * max_x)
        
        if self.search_mode:
            prompt = f" Quick Jump: {self.search_query}"
            self._safe_addstr(footer_y, 0, prompt.ljust(max_x)[:max_x], curses.A_BOLD)
            try:
                self.stdscr.move(footer_y, min(max_x - 1, len(prompt)))
            except curses.error:
                pass
        else:
            footer_text = " [UP/DOWN] Move  [ENTER/RIGHT] Open  [BACKSPACE/LEFT] Up  [/] Quick Jump  [q] Quit"
            self._safe_addstr(footer_y, 0, footer_text[:max_x], curses.A_DIM)

        self.stdscr.refresh()

    def _safe_addstr(self, y: int, x: int, text: str, attr: int = curses.A_NORMAL):
        max_y, max_x = self.stdscr.getmaxyx()
        if 0 <= y < max_y and 0 <= x < max_x:
            try:
                self.stdscr.addnstr(y, x, text, max_x - x, attr)
            except curses.error:
                pass


# ---------------------------------------------------------------------------
# CLI Argument Parser & Entry Point
# ---------------------------------------------------------------------------
def main():
    parser = argparse.ArgumentParser(
        description="High-Performance Pure-Python Terminal Disk Usage & Hierarchy Explorer."
    )
    parser.add_argument(
        "PATH",
        nargs="?",
        default=".",
        help="The root directory path to scan. Defaults to the current working directory ('.') if omitted."
    )
    parser.add_argument(
        "-a", "--apparent-size",
        action="store_true",
        help="Compute apparent file size (st_size) instead of the default actual allocated disk space (st_blocks * 512)."
    )

    args = parser.parse_args()

    # Phase 1: Scan
    scanner = Scanner(root_path=args.PATH, apparent_size=args.apparent_size)
    start_time = time.time()
    root_node = scanner.scan()
    duration = time.time() - start_time

    # Phase 2: Pre-TUI Summary Presentation
    display_summary(
        root_node=root_node,
        duration=duration,
        apparent_size=args.apparent_size,
        inaccessible_count=scanner.inaccessible_count
    )

    # Phase 3: Interactive Curses TUI
    try:
        explorer = DiskExplorerTUI(root_node=root_node)
        curses.wrapper(explorer.run)
    finally:
        # Guarantee full terminal restoration
        try:
            curses.nocbreak()
            curses.echo()
            curses.curs_set(1)
            curses.endwin()
        except Exception:
            pass


if __name__ == "__main__":
    main()
```

