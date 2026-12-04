#!/usr/bin/env python3
"""tmux-resurrect post-save hook — creates timestamped snapshots of Claude,
pi and Codex sessions paired with their live structural addresses.

PERFORMANCE: previously this was a bash script that ran `pgrep -P` 2-3x
per pane to detect Claude/Codex children. At 70 panes that meant 140-210
fork+execs per save, taking ~8 seconds. This rewrite reads /proc once
into in-memory maps and does the per-pane work as dict lookups, dropping
hook runtime to ~200ms.

Output is byte-identical to the previous bash+python-heredoc version:
same snapshot JSON shape, same `latest` symlink behavior, same
backward-compat `claude-sessions.json` copy, same MAX_SNAPSHOTS pruning,
same fingerprint dedup.
"""

import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path

HOME = Path.home()
CACHE_DIR = HOME / ".cache" / "tmux-claude-resurrect"
PANES_DIR = CACHE_DIR / "panes"
SNAPSHOTS_DIR = CACHE_DIR / "snapshots"
RESURRECT_DIR = HOME / ".tmux" / "resurrect"
MAX_SNAPSHOTS = 100
MAX_PANE_CACHE_AGE = 7 * 24 * 60 * 60  # seconds
PI_SESSIONS_DIR = HOME / ".pi" / "agent" / "sessions"

# Linux exposes the process tree under /proc; macOS/BSD do not. When absent we
# fall back to `ps`/`lsof`, which are slower but portable.
HAS_PROC = os.path.isdir("/proc")


def _read_proc_table_ps():
    """No-/proc (macOS/BSD) fallback for read_proc_table() built from `ps`."""
    proc = {}
    children = {}
    try:
        out = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,comm="],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
    except (subprocess.CalledProcessError, FileNotFoundError):
        return proc, children
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3:
            continue
        pid_s, ppid_s, comm = parts
        try:
            pid, ppid = int(pid_s), int(ppid_s)
        except ValueError:
            continue
        # Match the /proc comm semantics: bare executable name. ps reports
        # argv[0] — often a full path, login shells prefixed with "-".
        comm = os.path.basename(comm).lstrip("-")
        proc[pid] = (ppid, comm)
        children.setdefault(ppid, []).append(pid)
    return proc, children


def read_proc_table():
    """Single /proc walk → (proc_by_pid, children_by_ppid).
    proc_by_pid:    {pid: (ppid, comm)}
    children_by_pp: {ppid: [pids]}
    """
    if not HAS_PROC:
        return _read_proc_table_ps()
    proc = {}
    children = {}
    try:
        entries = os.listdir("/proc")
    except OSError:
        return proc, children
    for name in entries:
        if not name.isdigit():
            continue
        pid = int(name)
        try:
            with open(f"/proc/{pid}/stat") as f:
                content = f.read()
        except OSError:
            continue
        # Format: pid (comm) state ppid pgrp ...
        # comm may contain spaces and `)`; the kernel wraps it with the
        # FIRST `(` and LAST `)` of the line.
        try:
            l_paren = content.index("(")
            r_paren = content.rindex(")")
        except ValueError:
            continue
        comm = content[l_paren + 1 : r_paren]
        rest = content[r_paren + 2 :].split()
        if len(rest) < 2:
            continue
        try:
            ppid = int(rest[1])
        except ValueError:
            continue
        proc[pid] = (ppid, comm)
        children.setdefault(ppid, []).append(pid)
    return proc, children


def _read_cmdline_ps(pid):
    """No-/proc fallback for read_cmdline()."""
    try:
        return subprocess.run(
            ["ps", "-p", str(pid), "-o", "command="],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return ""


def read_cmdline(pid):
    if not HAS_PROC:
        return _read_cmdline_ps(pid)
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            return f.read().decode("utf-8", errors="replace").replace("\0", " ").rstrip()
    except OSError:
        return ""


def find_codex_pid(pane_pid, proc_by_pid, children):
    """Match the bash version's two-pass priority:
    1) any direct child with comm == "codex"        (strict, fast)
    2) any direct child whose cmdline mentions codex (catches `node …/codex`)
    """
    kids = children.get(pane_pid, [])
    for child in kids:
        _, comm = proc_by_pid.get(child, (None, ""))
        if comm == "codex":
            return child
    for child in kids:
        if "codex" in read_cmdline(child):
            return child
    return None


def _find_codex_session_id_lsof(pid):
    """No-/proc fallback for find_codex_session_id() via `lsof`."""
    marker = "/.codex/sessions/"
    try:
        out = subprocess.run(
            ["lsof", "-p", str(pid), "-Fn"],
            capture_output=True,
            text=True,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return ""
    for line in out.splitlines():
        # lsof -F output: name fields are prefixed with 'n'.
        if line.startswith("n") and marker in line:
            return line[1:].split(marker, 1)[1].split("/", 1)[0]
    return ""


def find_codex_session_id(pid):
    """Look at the codex process's open fds for ~/.codex/sessions/<id>/..."""
    if not HAS_PROC:
        return _find_codex_session_id_lsof(pid)
    fd_dir = f"/proc/{pid}/fd"
    try:
        fds = os.listdir(fd_dir)
    except OSError:
        return ""
    marker = "/.codex/sessions/"
    for fd in fds:
        try:
            target = os.readlink(f"{fd_dir}/{fd}")
        except OSError:
            continue
        if marker in target:
            return target.split(marker, 1)[1].split("/", 1)[0]
    return ""


def read_argv(pid):
    """argv as a list (Linux only; pi detection is skipped without /proc)."""
    try:
        with open(f"/proc/{pid}/cmdline", "rb") as f:
            return [a.decode("utf-8", errors="replace") for a in f.read().split(b"\0") if a]
    except OSError:
        return []


def find_pi_launcher(pane_pid, proc_by_pid, children):
    """Return the shell command that started pi in this pane, or None.

    Plain pi shows up as comm "pi". pi-sandbox is a Python script (comm
    "pi-sandbox") with pi hidden inside bwrap; its own options (before `--`)
    are kept so restore re-creates the same sandbox, and pi's arguments are
    dropped because restore passes `--session` itself.
    """
    for pid in [pane_pid] + children.get(pane_pid, []):
        comm = proc_by_pid.get(pid, (None, ""))[1]
        if comm == "pi":
            return "pi"
        if comm == "pi-sandbox":
            argv = read_argv(pid)
            idx = next(
                (i for i, a in enumerate(argv) if os.path.basename(a) == "pi-sandbox"),
                None,
            )
            if idx is None:
                continue
            own = argv[idx + 1 :]
            if "--" in own:
                own = own[: own.index("--")]
            if "--exec" in own:
                return None  # a shell in the sandbox, not pi
            return " ".join(["pi-sandbox"] + [shlex.quote(a) for a in own])
    return None


def read_pi_marker(pane_number, server_pid):
    """Newest marker the pi tmux-resurrect extension wrote for this pane under
    the current tmux server (pane ids are reused across server restarts)."""
    best = None
    for path in PI_SESSIONS_DIR.glob(f"*/.tmux-pane-{pane_number}.json"):
        try:
            data = json.loads(path.read_text())
        except (OSError, json.JSONDecodeError):
            continue
        if data.get("tmux_server_pid") != server_pid:
            continue
        if best is None or data.get("timestamp", 0) > best.get("timestamp", 0):
            best = data
    return best


def tmux_server_pid():
    try:
        out = subprocess.run(
            ["tmux", "display-message", "-p", "#{pid}"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        return int(out)
    except (subprocess.CalledProcessError, FileNotFoundError, ValueError):
        return None


def read_grouped_leaders(resurrect_file_basename):
    """Map clone_session_name → leader_session_name from the paired resurrect
    file's grouped_session lines.

    Why we need this: tmux exposes a session_group "name" that's frequently
    just a string with no matching session (the original session got
    renamed/killed but the group lingers). If we encode that as the snapshot
    address, restore can't look it up — `tmux list-panes -t claude:0` returns
    "can't find session: claude" with no fuzzy fallback. The resurrect file's
    grouped_session lines DO record a real leader (column 3 = the session
    that holds the actual pane lines), so we use that as the canonical name.
    """
    leaders = {}
    if not resurrect_file_basename:
        return leaders
    full = RESURRECT_DIR / resurrect_file_basename
    if not full.exists():
        return leaders
    try:
        with open(full) as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 3 and parts[0] == "grouped_session":
                    leaders[parts[1]] = parts[2]
    except OSError:
        pass
    return leaders


def list_panes(group_leaders):
    """Yield (pane_pid:int, pane_id:str, pane_cmd, addr, cwd) for each unique
    pane, collapsing grouped-session clones to one entry per pane_id.

    `group_leaders` maps clone session names to leader names (from the paired
    resurrect file). If a pane's session is a clone, we rewrite the address
    to use the leader's name so it resolves at restore time.
    """
    fmt = (
        "#{pane_pid}\t#{pane_id}\t#{pane_current_command}\t#{session_name}\t"
        "#{?session_grouped,1,0}\t#{window_index}\t#{pane_index}\t"
        "#{pane_current_path}"
    )
    try:
        out = subprocess.run(
            ["tmux", "list-panes", "-a", "-F", fmt],
            capture_output=True,
            text=True,
            check=True,
        ).stdout
    except (subprocess.CalledProcessError, FileNotFoundError):
        return
    seen = set()
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) != 8:
            continue
        pid_s, pane_id, cmd, sess, grouped, win, pane, cwd = parts
        if pane_id in seen:
            continue
        seen.add(pane_id)
        # Canonicalize grouped clones to the resurrect-file leader's name.
        # Sessions that are themselves leaders (or ungrouped) pass through.
        if grouped == "1":
            sess = group_leaders.get(sess, sess)
        addr = f"{sess}:{win}.{pane}"
        try:
            yield int(pid_s), pane_id, cmd, addr, cwd
        except ValueError:
            continue


def session_fingerprint(sessions):
    """Stable hashable representation, excluding the volatile `timestamp`."""
    return sorted(
        json.dumps({k: v for k, v in s.items() if k != "timestamp"}, sort_keys=True)
        for s in sessions
    )


def paired_resurrect_file():
    last_link = RESURRECT_DIR / "last"
    if not last_link.is_symlink():
        return ""
    try:
        return os.path.basename(os.path.realpath(last_link))
    except OSError:
        return ""


def main():
    SNAPSHOTS_DIR.mkdir(parents=True, exist_ok=True)
    RESURRECT_DIR.mkdir(parents=True, exist_ok=True)

    proc_by_pid, children = read_proc_table()
    now = time.time()
    paired = paired_resurrect_file()
    group_leaders = read_grouped_leaders(paired)
    server_pid = tmux_server_pid()
    sessions = []

    for pane_pid, pane_id, pane_cmd, addr, cwd in list_panes(group_leaders):
        pane_number = pane_id.lstrip("%")

        # ---- Claude detection ----
        is_claude = pane_cmd == "claude" or any(
            proc_by_pid.get(c, (None, ""))[1] == "claude"
            for c in children.get(pane_pid, [])
        )

        if is_claude:
            pane_file = PANES_DIR / f"{pane_number}.json"
            if not pane_file.exists():
                print(
                    f"tmux-claude-resurrect: WARNING: Claude in pane %{pane_number} has no cache file",
                    file=sys.stderr,
                )
                continue
            try:
                if now - pane_file.stat().st_mtime > MAX_PANE_CACHE_AGE:
                    continue
                pane_data = json.loads(pane_file.read_text())
            except (OSError, json.JSONDecodeError):
                continue
            pane_data["structural_address"] = addr
            pane_data["type"] = "claude"
            sessions.append(pane_data)
            continue

        # ---- pi detection ----
        pi_launcher = find_pi_launcher(pane_pid, proc_by_pid, children)
        if pi_launcher:
            marker = read_pi_marker(pane_number, server_pid)
            if marker is None:
                print(
                    f"tmux-claude-resurrect: WARNING: pi in pane %{pane_number} has no marker file",
                    file=sys.stderr,
                )
                continue
            sessions.append(
                {
                    "type": "pi",
                    "structural_address": addr,
                    "cwd": marker.get("cwd") or cwd,
                    "command": pi_launcher,
                    "session_id": marker.get("session_id", ""),
                    "transcript_path": marker.get("session_file", ""),
                    "pane_id": pane_number,
                    "timestamp": marker.get("timestamp", now),
                }
            )
            continue

        # ---- Codex detection ----
        if pane_cmd == "codex":
            codex_pid = pane_pid
        else:
            codex_pid = find_codex_pid(pane_pid, proc_by_pid, children)

        if codex_pid:
            cmdline = read_cmdline(codex_pid)
            cmd = re.sub(r"^node\s+\S*/codex", "codex", cmdline)
            sessions.append(
                {
                    "type": "codex",
                    "structural_address": addr,
                    "cwd": cwd,
                    "command": cmd,
                    "session_id": find_codex_session_id(codex_pid),
                    "pane_id": pane_number,
                    "timestamp": now,
                }
            )

    # ---- Dedup against last snapshot ----
    latest_link = SNAPSHOTS_DIR / "latest"
    fingerprint = session_fingerprint(sessions)
    compat_path = RESURRECT_DIR / "claude-sessions.json"

    if latest_link.exists():
        try:
            prev = json.loads(latest_link.read_text())
            if session_fingerprint(prev.get("sessions", [])) == fingerprint:
                # No change — refresh timestamp + paired file, write through
                prev["timestamp"] = now
                prev["resurrect_file"] = paired
                payload = json.dumps(prev, indent=2)
                latest_link.write_text(payload)
                compat_path.write_text(payload)
                return
        except (OSError, json.JSONDecodeError, KeyError):
            pass  # fall through and write fresh

    # ---- Write fresh snapshot ----
    snapshot = {
        "version": 2,
        "timestamp": now,
        "resurrect_file": paired,
        "sessions": sessions,
    }
    payload = json.dumps(snapshot, indent=2)
    ts = time.strftime("%Y%m%d-%H%M%S")
    snapshot_file = SNAPSHOTS_DIR / f"snapshot-{ts}.json"
    snapshot_file.write_text(payload)

    # Atomic symlink update
    tmp_link = SNAPSHOTS_DIR / "latest.tmp"
    try:
        tmp_link.unlink()
    except FileNotFoundError:
        pass
    tmp_link.symlink_to(snapshot_file.name)
    tmp_link.replace(latest_link)

    compat_path.write_text(payload)

    # Prune
    snaps = sorted(
        (
            f
            for f in SNAPSHOTS_DIR.iterdir()
            if f.name.startswith("snapshot-") and f.name.endswith(".json")
        ),
        key=lambda f: f.name,
        reverse=True,
    )
    for old in snaps[MAX_SNAPSHOTS:]:
        try:
            old.unlink()
        except OSError:
            pass


if __name__ == "__main__":
    main()
