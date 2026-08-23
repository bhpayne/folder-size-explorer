
# Prompt

help me brainstorm by interviewing me about the following.

I want to write a Python program using only built-in modules that recursively evaluates folder sizes and file sizes from a starting directory in linux. 
Once the program scans all the folders and files recursively, the user is presented with the following information in the terminal:
- linux permissions (e.g., rwxrwxrwx)
- owner
- group
- size of contents of folder or file (in GB or MB or other)
- if folder, number of recursive subfolders
- if folder, number of recursive subfiles
- folder or file name

These data should be sorted by the size

The user should then be able to interactively navigate folders, entering folders or going up a level (`..`) in the terminal. 


<HR>
# Response from Gemini 3.7 Flash 'medium' on 2026-08-22


This sounds like a great utility—essentially a custom, lightweight, pure-Python equivalent of tools like `ncdu` or `dust`. Using only built-in modules (`os`, `stat`, `pwd`, `grp`, `math`, `curses` or `cmd`) is completely doable.

To help you flesh out the architecture, design, and edge cases, here are a few targeted questions across key areas:

---

### 1. User Interface & Navigation Style
1. **Interactive Paradigm:** Do you prefer a **line-by-line REPL** (e.g., typing `cd 3` or `..` at an `input()` prompt) or a **live, full-screen TUI** (using Python’s built-in `curses` module with arrow-key navigation)?
2. **Selection Mechanism:** If listing items in a directory, do you want items indexed by number (e.g., typing `5` to enter item #5), or by typing part of the directory name with auto-complete?
3. **Paging / Screen Overflow:** If a directory contains 200 items, how should it handle terminal height? (e.g., show top 20 + "more", standard pagination, or scrollable)?

---

### 2. Scanning Strategy & Performance
4. **Upfront vs. Lazy Scan:** 
   - *Option A (Upfront):* Scan the entire sub-tree starting from the root at launch, caching all folder/file counts and cumulative sizes. (Takes longer on startup, but instant browsing afterwards).
   - *Option B (On-demand/Lazy):* Compute the current directory's direct children first, or background thread the deep scans?
5. **Scale Expectations:** What scale of filesystem are you planning to run this against? (e.g., hundreds of files, or entire root `/` partitions with millions of inodes where memory footprint and scan time become significant factors?)

---

### 3. Filesystem Edge Cases
6. **Symlinks:** How should symbolic links be handled?
   - Treat them as small pointer files (default `st_size`) to avoid infinite loops and double-counting?
   - Or should symlinked directories be followed?
7. **Permission Errors:** When encountering `PermissionError` on restricted directories, should it record a warning indicator (e.g., `[!] Access Denied`), aggregate what it can, or skip entirely?
8. **Apparent Size vs. Disk Usage:** Do you want **apparent file size** (`st_size`) or **actual allocated disk usage** (`st_blocks * 512` on Linux)? (These differ for sparse files, unallocated space, and compressed/block-aligned storage).
9. **Hard Links:** Should hard links sharing the same `(st_dev, st_ino)` be deduplicated so they aren't counted twice in the folder size?

---

### 4. Presentation & Customization
10. **Sorting:** You mentioned sorting by size—should directories and files be mixed together strictly by size, or separated (e.g., all subdirectories first sorted by size, then standalone files)?
11. **Configurability:** Do you want hotkeys/commands to toggle sort order (e.g., switch to sorting by recursive file count or name) while browsing?

---

**Feel free to answer these one-by-one or in broad strokes**, and we can start mapping out the data structures and control flow!


<HR>
# Prompt

a live, full-screen TUI would be nice

For Selection Mechanism, user should be able to use up/down arrow key to select folder or type part of the directory name with auto-complete

For Paging / Screen Overflow, have scrollable display of content. The up/down arrow key determines the user's focus. no scrollbar needed

Scanning should be upon startup - scan entire tree and gather all relevant information into an in-memory data structure. 

After the initial scan is complete provide the user a summary with the following info before transitioning to the interactive display. The summary of the scan should include:
- how long the scan took
- how many files were found
- total file size of scanned content
- number of inaccessible folders

The scale of this scanning will be 100GB to a few TB, with up to 10 million files to scan. Would that data structure be able to fit in a few GB of RAM?

symlinks should be treated as pointers

when there's a permission error provide an indicator (e.g., 'access denied')

For size default to using the actual allocated disk usage. The user should be able to provide a command-line argument during startup to choose between apparent file size (st_size) or actual allocated disk usage (st_blocks * 512 

Hard Links sharing the same (st_dev, st_ino) should be deduplicated so they aren't counted twice in the folder size

For sorting by size, sort directories and files in a folder such that they are mixed

No special hot keys or commands

What else should be considered?

<HR>
# Response from Gemini 3.7 Flash 'medium' on 2026-08-22

Here is an analysis of your requirements, with a deep dive into the **10-million-file memory footprint**, performance considerations, and additional edge cases to account for.

---

### 1. Memory Footprint for 10 Million Files (Can it fit in a few GB?)

**Yes, but only if you design the data structures carefully.**

In standard Python, regular class instances (which use a per-instance `__dict__`) and string duplicates will quickly exceed **6–8 GB** of RAM for 10 million objects. To keep the memory within **1.5 GB to 2.5 GB**, consider these optimizations using pure standard library tools:

* **Use `__slots__`:** Defining `__slots__` on your node class prevents Python from allocating a `__dict__` for every single file/folder, reducing per-object overhead from ~150+ bytes down to ~48 bytes.
* **Store Raw Values, Compute on Display:**
  * Do **not** store formatted strings like `"rwxr-xr-x"`, `"user1"`, or `"1.45 GB"` in the nodes.
  * Store raw integers: `size` (int), `mode` (int), `uid` (int), `gid` (int). 
  * Convert them to strings (`stat.filemode()`, `pwd.getpwuid()`, unit formatting) only for the ~30 items currently rendered on the screen.
* **Cache User/Group Lookups:**
  * Maintain a shared dictionary `uid_cache = {}` and `gid_cache = {}` so you only resolve each unique UID/GID once.
* **Free the Inode Deduplication Set After Scan:**
  * Deduplicating hard links requires tracking `(st_dev, st_ino)`. Storing 10 million tuples in a `set` takes ~800 MB of RAM. 
  * Because deduplication is only needed during the scan, you can delete this set (`del seen_inodes`) and call `gc.collect()` before launching the TUI to free that memory.
* **Store Basenames Only:**
  * Store only the file/dir name (e.g., `"photo.jpg"`), not full paths (`"/home/user/.../photo.jpg"`). Reconstruct full paths on demand by traversing up to the root node.

---

### 2. Scanning Performance & Progress Feedback

* **Use `os.scandir()`:** It yields `os.DirEntry` objects where `entry.stat(follow_symlinks=False)` retrieves inode and size metadata directly from directory entries without making additional system calls. This is significantly faster than `os.walk()` or `os.listdir() + os.stat()`.
* **Scan Progress Indicator:** Scanning 10 million files takes anywhere from 20 seconds (on fast NVMe) to several minutes (on HDDs/NFS). Providing a simple line refresh (e.g., `sys.stdout.write(f"\rScanned {count:,} items...")`) keeps the terminal responsive before transitioning to the summary screen.

---

### 3. Interactive TUI Details (`curses`)

* **Search / Auto-complete Interaction:**
  * How should typing work alongside arrow keys? 
  * A common pattern in TUIs is to press `/` to open a bottom search bar where typing filters/jumps to the closest match, pressing `Enter` selects it, and `Escape` cancels.
* **Key Mappings for Directory Traversal:**
  * **Enter** or **Right Arrow**: Enter selected directory.
  * **Backspace**, **Left Arrow**, or selecting `..`: Go up to parent directory.
  * **`q`**: Exit.
* **Terminal Resize (`curses.KEY_RESIZE`):**
  * When a user resizes the terminal window, `curses` throws a resize event. The display loop should catch this to recalculate available rows/columns and avoid crashing.
* **Column Truncation:**
  * For deep filenames or narrow terminal widths, ensure filenames are truncated gracefully (e.g., `very_long_file...name.txt`) so columns remain aligned.

---

### 4. Summary of Node Structure

An efficient structure using `__slots__` could look like this:

```python
class FSNode:
    __slots__ = (
        'name', 'is_dir', 'size', 'mode', 
        'uid', 'gid', 'file_count', 'dir_count', 
        'children', 'parent', 'access_denied'
    )
    def __init__(self, name, is_dir, mode=0, uid=0, gid=0, parent=None):
        self.name = name
        self.is_dir = is_dir
        self.size = 0            # Accumulated size for directories
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.file_count = 0      # Recursive subfiles
        self.dir_count = 0       # Recursive subfolders
        self.children = [] if is_dir else None
        self.parent = parent
        self.access_denied = False
```

---

### Next Step

Would you like to draft the **file scanning & bottom-up aggregation logic** first, or design the **`curses` TUI state machine and rendering loop**?


<HR>

# Prompt

Write out a detailed requirements document with all the nuances mentioned above. Be pedantic. 


<HR>
# Response from Gemini 3.7 Flash 'medium' on 2026-08-22


# Software Requirements Specification (SRS)
## High-Performance Pure-Python Terminal Disk Usage & Hierarchy Explorer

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


