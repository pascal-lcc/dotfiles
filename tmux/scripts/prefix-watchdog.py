#!/usr/bin/env python3
"""Single-instance per-user tmux prefix/menu timeout watchdog."""

import fcntl
import os
import signal
import stat
import subprocess
import sys
import time
from pathlib import Path

TIMEOUT_SEC = float(os.environ.get("TMUX_PREFIX_TIMEOUT_MS", "1000")) / 1000.0
WATCH_TABLES = set(os.environ.get("TMUX_PREFIX_WATCH_TABLES", "prefix y-menu").split())
ACTIVE_POLL = 0.10
IDLE_POLL = 0.25


def main() -> int:
    try:
        os.setsid()
    except OSError:
        pass
    signal.signal(signal.SIGHUP, signal.SIG_IGN)

    sock_dir = Path(os.environ.get("TMUX_TMPDIR") or "/tmp") / f"tmux-{os.getuid()}"
    sock_dir.mkdir(parents=True, exist_ok=True)
    lock_path = sock_dir / ".prefix-watch.lock"

    lock_fd = open(lock_path, "w")
    try:
        fcntl.flock(lock_fd.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return 0

    lock_fd.write(f"{os.getpid()}\n")
    lock_fd.flush()

    # key: (sock_str, client_name) -> (table_name, deadline_monotonic)
    state: dict[tuple[str, str], tuple[str, float]] = {}
    zero_alive = 0

    while True:
        now = time.monotonic()
        alive_servers = 0
        any_active = False
        seen: set[tuple[str, str]] = set()

        try:
            entries = list(sock_dir.iterdir())
        except OSError:
            entries = []

        for entry in entries:
            try:
                if not stat.S_ISSOCK(entry.stat().st_mode):
                    continue
            except OSError:
                continue

            sock = str(entry)
            try:
                res = subprocess.run(
                    ["tmux", "-S", sock, "list-clients", "-F", "#{client_name}\t#{client_key_table}"],
                    capture_output=True,
                    text=True,
                    timeout=1.0,
                )
            except (OSError, subprocess.SubprocessError):
                continue

            if res.returncode != 0:
                continue

            alive_servers += 1
            for line in res.stdout.splitlines():
                if "\t" not in line:
                    continue
                cname, tbl = line.split("\t", 1)
                key = (sock, cname)
                seen.add(key)

                if tbl in WATCH_TABLES:
                    any_active = True
                    prev = state.get(key)
                    if prev is None or prev[0] != tbl:
                        state[key] = (tbl, now + TIMEOUT_SEC)
                    elif now >= prev[1]:
                        try:
                            subprocess.run(
                                ["tmux", "-S", sock, "switch-client", "-c", cname, "-T", "root"],
                                stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL,
                                timeout=1.0,
                            )
                        except (OSError, subprocess.SubprocessError):
                            pass
                        state.pop(key, None)
                else:
                    state.pop(key, None)

        for k in list(state.keys()):
            if k not in seen:
                state.pop(k, None)

        if alive_servers == 0:
            zero_alive += 1
            if zero_alive >= 2:
                return 0
        else:
            zero_alive = 0

        time.sleep(ACTIVE_POLL if any_active else IDLE_POLL)


if __name__ == "__main__":
    sys.exit(main())
