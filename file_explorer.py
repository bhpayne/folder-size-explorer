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

# EOF
