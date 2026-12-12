#!/usr/bin/env python3
"""Exercise the actual mo launcher with a terminal that never replies."""

from contextlib import suppress
import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import subprocess
import sys
import tempfile
import termios
import time


def own_terminal():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


def read_json(command, env):
    color_query = re.compile(rb"\x1b\](?:10|11);\?")
    data = bytearray()
    deadline = time.monotonic() + 15
    master_fd, slave_fd = pty.openpty()
    with os.fdopen(master_fd, "rb", buffering=0) as master, tempfile.TemporaryFile() as stderr:
        with os.fdopen(slave_fd, "rb", buffering=0) as slave:
            process = subprocess.Popen(command, env=env, stdin=slave, stdout=slave,
                                       stderr=stderr, preexec_fn=own_terminal)
        try:
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([master], [], [], remaining)[0]:
                    raise AssertionError("JSON command did not finish on a silent PTY")
                try:
                    chunk = master.read(65536)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
                if not chunk:
                    break
                data.extend(chunk)
                assert not color_query.search(data), "JSON command emitted a terminal color query"
            status = process.wait(timeout=max(0, deadline - time.monotonic()))
        finally:
            if process.poll() is None:
                with suppress(ProcessLookupError):
                    os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=5)
        stderr.seek(0)
        assert status == 0, stderr.read().decode(errors="replace")
    return json.loads(data)


def main():
    launcher = Path(__file__).resolve().parents[1] / "mo"
    subcommand = sys.argv[1]
    home = Path.home().resolve()
    env = {"HOME": str(home), "PATH": os.environ["PATH"], "TERM": "xterm-256color"}
    command = [str(launcher), subcommand, "--json"]
    if subcommand == "analyze":
        fixture = home / "fixture"
        fixture.mkdir()
        sample = fixture / "sample.bin"
        sample.write_bytes(b"a" * 16384)
        result = read_json(command + [str(fixture)], env)
        assert result["path"] == str(fixture), result
        assert result["total_files"] == 1, result
        assert result["total_size"] == sample.stat().st_blocks * 512, result
    else:
        result = read_json(command, env)
        assert "cpu" in result and "memory" in result, "expected a status snapshot"


if __name__ == "__main__":
    main()
