#!/usr/bin/env python3
"""checkout-watch.py - run a command and fail when it changes the checkout.

Usage: checkout-watch.py [--allow FILE] ROOT -- COMMAND [ARGUMENT...]

Two test files run at the same time in a shard and read the same checkout. A
test that moves a script away for a moment makes another test fail, and a
comparison of `git status` before and after does not show it. So the kernel
(inotify, Linux) reports every change below ROOT while COMMAND runs: a file or
folder that is created, written, moved, deleted or gets other rights, also when
everything is put back at once. In .git, HEAD, the settings, refs and worktrees
are watched; the index and the objects are not.

Each change is named with its path, its kind and the test files that ran at
that moment. FILE lists the paths that may change, one `<pattern><TAB><reason>`
on a line; a pattern without a reason is an error. `*` also matches `/`.

Exit codes: that of COMMAND when it is not 0; otherwise
  1  the checkout was changed
  3  not everything could be watched, or a wrong call or list
"""
import ctypes
import fnmatch
import os
import select
import signal
import struct
import subprocess
import sys
import time

ATTRIB, WRITTEN, MOVED_FROM, MOVED_TO = 0x4, 0x8, 0x40, 0x80
CREATE, DELETE, OVERFLOW, IS_DIR = 0x100, 0x200, 0x4000, 0x40000000
KINDS = [(CREATE, "created"), (WRITTEN, "written"), (MOVED_FROM, "moved away"),
         (MOVED_TO, "moved here"), (DELETE, "deleted"), (ATTRIB, "rights or times changed")]
ONLY_DIR, NO_FOLLOW = 0x1000000, 0x2000000
MASK = sum(bit for bit, _ in KINDS) | ONLY_DIR | NO_FOLLOW
GIT_FILES = ("HEAD", "config", "packed-refs", "refs", "worktrees")
MOST_SHOWN = 50


def stop(text):
    print("checkout-watch: " + text, file=sys.stderr)
    sys.exit(3)


def read_allow(path):
    """Read the patterns; every one needs a reason."""
    patterns = []
    try:
        with open(path, encoding="utf-8") as handle:
            for number, line in enumerate(handle, 1):
                line = line.rstrip("\n")
                if not line.strip() or line.startswith("#"):
                    continue
                pattern, _, reason = line.partition("\t")
                if not pattern.strip() or not reason.strip():
                    stop(f"{path}, line {number}: expected <pattern><TAB><reason>")
                patterns.append(pattern)
    except (OSError, UnicodeError) as error:
        stop(f"cannot read the list {path}: {error}")
    return patterns


def running_tests(top):
    """Name the .bats files that run below process `top` at this moment."""
    parents, files = {}, {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{pid}/stat", "rb") as handle:
                parents[int(pid)] = int(handle.read().rpartition(b")")[2].split()[1])
            with open(f"/proc/{pid}/cmdline", "rb") as handle:
                words = handle.read().decode("utf-8", "replace").split("\0")
        except (OSError, ValueError, IndexError):
            continue
        if any(os.path.basename(word) in ("bats-exec-file", "bats-exec-test") for word in words[:3]):
            files[int(pid)] = {word for word in words if word.endswith(".bats")}
    names = set()
    for pid, found in files.items():
        step = pid
        while step in parents and step != top:
            step = parents[step]
        if step == top:
            names |= found
    return names


class Watch:
    def __init__(self, root):
        self.root = root
        self.libc = ctypes.CDLL(None, use_errno=True)
        if not hasattr(self.libc, "inotify_init1"):
            stop("this system has no inotify")
        self.handle = self.libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
        if self.handle < 0:
            stop("no inotify: " + os.strerror(ctypes.get_errno()))
        self.folders = {}
        self.lost = []
        self.add_tree(root)
        if self.lost:
            stop("cannot watch everything: " + self.lost[0])

    def add_tree(self, top):
        for folder, below, _ in os.walk(top, onerror=lambda error: self.lost.append(str(error))):
            if folder == self.root and ".git" in below:
                below.remove(".git")
                self.add(os.path.join(folder, ".git"))
                for part in ("refs", "worktrees"):
                    if os.path.isdir(os.path.join(folder, ".git", part)):
                        self.add_tree(os.path.join(folder, ".git", part))
            self.add(folder)

    def add(self, folder):
        number = self.libc.inotify_add_watch(self.handle, os.fsencode(folder), MASK)
        if number < 0:
            self.lost.append(f"{folder}: {os.strerror(ctypes.get_errno())}")
        else:
            self.folders[number] = folder

    def read(self):
        """Return (path, kind) for each change that waits."""
        changes = []
        while select.select([self.handle], [], [], 0)[0]:
            data, at = os.read(self.handle, 1 << 20), 0
            while at < len(data):
                number, mask, _, size = struct.unpack_from("iIII", data, at)
                name = os.fsdecode(data[at + 16:at + 16 + size].rstrip(b"\0"))
                at += 16 + size
                if mask & OVERFLOW:
                    self.lost.append("the kernel dropped events")
                kind = next((text for bit, text in KINDS if mask & bit), None)
                if kind is None or number not in self.folders:
                    continue
                path = os.path.relpath(os.path.join(self.folders[number], name), self.root)
                inside = path.split(os.sep)
                if inside[0] == ".git" and len(inside) > 1 and inside[1] not in GIT_FILES:
                    continue
                changes.append((path, kind))
                if mask & IS_DIR and mask & (CREATE | MOVED_TO) and inside[0] != ".git":
                    before = len(self.lost)
                    self.add_tree(os.path.join(self.root, path))
                    # A folder that is gone again needs no watch.
                    if not os.path.isdir(os.path.join(self.root, path)):
                        del self.lost[before:]
        return changes


def main():
    words, allow = sys.argv[1:], []
    if words[:1] in (["-h"], ["--help"]):
        print(__doc__)
        return 0
    if words[:1] == ["--allow"] and len(words) > 1:
        allow, words = read_allow(words[1]), words[2:]
    if len(words) < 3 or words[1] != "--":
        stop("usage: checkout-watch.py [--allow FILE] ROOT -- COMMAND [ARGUMENT...]")
    if not os.path.isdir(words[0]):
        stop("no such folder: " + words[0])
    watch = Watch(os.path.realpath(words[0]))
    try:
        command = subprocess.Popen(words[2:])
    except OSError as error:
        stop(f"cannot start {words[2]}: {error}")
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, lambda got, _: command.send_signal(got))

    found = {}
    ended = False
    while not ended:
        ended = command.poll() is not None
        if not ended:
            select.select([watch.handle], [], [], 0.2)
        fresh = [change for change in watch.read()
                 if not any(fnmatch.fnmatchcase(change[0], pattern) for pattern in allow)]
        if fresh:
            tests = running_tests(command.pid)
            for change in fresh:
                found.setdefault(change, (time.strftime("%H:%M:%S"), set()))[1].update(tests)

    in_ci = os.environ.get("GITHUB_ACTIONS") == "true"
    for (path, kind), (moment, tests) in list(found.items())[:MOST_SHOWN]:
        names = ", ".join(sorted({os.path.basename(test) for test in tests})) or "no test file"
        text = f"{path!r} was {kind} in the checkout at {moment}; running then: {names}"
        print("checkout-watch: " + text, file=sys.stderr)
        if in_ci:
            text = text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
            print(f"::error title=A test changed the checkout::{text}", flush=True)
    if len(found) > MOST_SHOWN:
        print(f"checkout-watch: and {len(found) - MOST_SHOWN} more changes", file=sys.stderr)
    if found:
        print("checkout-watch: let the test work on a copy; other tests read the same files at the same time",
              file=sys.stderr)
    for text in sorted(set(watch.lost)):
        print(f"checkout-watch: not everything was watched: {text}", file=sys.stderr)
    code = command.returncode
    if code:
        return code if code > 0 else 128 - code
    return 3 if watch.lost else 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
