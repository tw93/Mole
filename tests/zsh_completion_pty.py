"""Verify generated completions in an interactive Zsh."""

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


def check_completions(load, cases):
    with tempfile.TemporaryDirectory(prefix="mole-zsh-completion-") as directory:
        fixture = Path(directory)
        (fixture / "--json-folder").mkdir()
        (fixture / "site-functions").mkdir()
        (fixture / ".zshrc").write_text(f'''
PS1="READY> "
autoload -Uz compinit
{load}
save_buffer() {{
    print -r -- "$BUFFER" > "$HOME/observed"
    # Cancel the line inside ZLE so the driver needs no separate Ctrl-C.
    zle .send-break
}}
zle -N save_buffer
bindkey "^X^B" save_buffer
''')
        env = dict(os.environ, HOME=directory, ZDOTDIR=directory, TERM="xterm-256color", MOLE_TEST_NO_AUTH="1")
        generated = subprocess.check_output([root / "bin/completion.sh", "zsh"], env=env, timeout=15)
        (fixture / "site-functions/_mole").write_bytes(generated)

        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(fixture)
            os.execve("/bin/zsh", ["zsh", "-i"], env)
        try:
            wait_for_terminal(fd, lambda output: b"READY> " in output)
            observed = fixture / "observed"
            for line, expected in cases:
                observed.unlink(missing_ok=True)
                os.write(fd, line + b"\t\x18\x02")
                wait_for_terminal(
                    fd,
                    lambda output: b"READY> " in output and observed.exists() and observed.stat().st_size > 0,
                )
                actual = observed.read_text().strip()
                assert actual == expected, (load, line, actual, expected)
        finally:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            os.waitpid(pid, 0)
            os.close(fd)


root = Path(__file__).resolve().parents[1]
check_completions('compinit -D; eval "$(<"$HOME/site-functions/_mole")"', [
    (b"mo analyze --j", "mo analyze --json"),
    (b"mo analyze -- --j", "mo analyze -- --json-folder/"),
    (b"mo history -- --l", "mo history -- --l"),
    (b"mo clean --w", "mo clean --whitelist"),
    (b"mo clean -n --w", "mo clean -n --whitelist"),
    (b"mo purge --i", "mo purge --include-empty"),
    (b"mo history --j", "mo history --json"),
    (b"mo completion z", "mo completion zsh"),
])
check_completions('fpath=("$HOME/site-functions" $fpath); compinit -D', [
    (b"mo hi", "mo history"),
    (b"mo clean --w", "mo clean --whitelist"),
])
