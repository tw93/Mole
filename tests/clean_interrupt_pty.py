"""Ctrl-C while one of clean's long commands runs must stop clean at once.

Usage: clean_interrupt_pty.py <bash code> <file the stand-in command creates>
Runs the code in a pseudo-terminal with bin/clean.sh sourced, presses Ctrl-C
once the command has started, and prints the exit status and the output.
"""

import os
import pty
import select
import signal
import sys
import time

code, started = sys.argv[1], sys.argv[2]
prelude = 'SCRIPT_DIR="$MOLE_TEST_REPO"; source "$MOLE_TEST_REPO/bin/clean.sh"\n'

pid, master = pty.fork()
if pid == 0:
    os.execvp('bash', ['bash', '-c', prelude + code + '\necho NEXT-STEP'])

output = b''
status = None


def pump(seconds, until):
    global output, status
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if until():
            return True
        if select.select([master], [], [], 0.05)[0]:
            try:
                output += os.read(master, 1024)
            except OSError:
                time.sleep(0.05)
        done, raw = os.waitpid(pid, os.WNOHANG) if status is None else (0, 0)
        if done:
            status = os.waitstatus_to_exitcode(raw)
    return until()


if not pump(20, lambda: os.path.exists(started) or status is not None) or status is not None:
    print('the command never started')
else:
    time.sleep(0.3)
    os.write(master, b'\x03')
    if not pump(10, lambda: status is not None):
        print('still running 10 s after Ctrl-C')
if status is None:
    os.kill(pid, signal.SIGKILL)
    os.waitpid(pid, 0)
print(f'status={status}')
print(output.decode('utf-8', 'replace'))
