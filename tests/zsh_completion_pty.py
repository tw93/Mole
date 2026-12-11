"""Verify generated Analyze completions in an interactive Zsh."""

import os
import pty
import select
import signal
import subprocess
import tempfile
import time
from pathlib import Path


def wait_for_terminal(fd, ready):
    deadline = time.monotonic() + 15
    output = b""
    while time.monotonic() < deadline:
        if select.select([fd], [], [], 0.05)[0]:
            output += os.read(fd, 8192)
        if ready(output):
            return
    raise AssertionError(("Zsh fixture did not respond", output[-2000:]))


root = Path(__file__).resolve().parents[1]
with tempfile.TemporaryDirectory(prefix="mole-zsh-completion-") as directory:
    fixture = Path(directory)
    (fixture / "--json-folder").mkdir()
    (fixture / ".zshrc").write_text('''
PS1="READY> "
autoload -Uz compinit
compinit -D
source "$HOME/generated"
save_buffer() { print -r -- "$BUFFER" > "$HOME/observed"; }
zle -N save_buffer
bindkey "^X^B" save_buffer
''')
    env = dict(os.environ, HOME=directory, ZDOTDIR=directory, TERM="xterm-256color", MOLE_TEST_NO_AUTH="1")
    generated = subprocess.check_output([root / "bin/completion.sh", "zsh"], env=env, timeout=15)
    (fixture / "generated").write_bytes(generated)

    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(fixture)
        os.execve("/bin/zsh", ["zsh", "-i"], env)
    try:
        wait_for_terminal(fd, lambda output: b"READY> " in output)
        observed = fixture / "observed"
        for line, expected in [
            (b"mo analyze --j", "mo analyze --json"),
            (b"mo analyze -- --j", "mo analyze -- --json-folder/"),
            (b"mo history -- --l", "mo history -- --l"),
        ]:
            observed.unlink(missing_ok=True)
            os.write(fd, line + b"\t\x18\x02")
            wait_for_terminal(fd, lambda output: observed.exists() and observed.stat().st_size > 0)
            actual = observed.read_text().strip()
            assert actual == expected, (line, actual, expected)
            os.write(fd, b"\x03")
            wait_for_terminal(fd, lambda output: b"READY> " in output)
    finally:
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        os.waitpid(pid, 0)
        os.close(fd)
