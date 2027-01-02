#!/usr/bin/env python3
"""Check that menu search keeps a pasted term under the system Bash."""
import fcntl
import os
import pty
import select
import signal
import subprocess
import tempfile
import termios
import time
import unicodedata
from pathlib import Path

root = Path(__file__).resolve().parents[1]

child_script = r'''
source "$TEST_ROOT/lib/core/common.sh"
source "$TEST_ROOT/lib/ui/menu_paginated.sh"
set +e
items=()
for ((i = 1; i <= 40; i++)); do items+=("App $i"); done
items+=("zebra target")
paginated_multi_select "Pick" "${items[@]}"
'''


def read_until(master, output, marker, timeout):
    deadline = time.monotonic() + timeout
    while marker not in output:
        assert time.monotonic() < deadline, ('missing ' + repr(marker), output[-2000:])
        if select.select([master], [], [], .02)[0]:
            output += os.read(master, 65536)
    return output


def check_search(keys):
    with tempfile.TemporaryDirectory(prefix="mole-menu-search-") as home:
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, b'\x28\x00\x78\x00\x00\x00\x00\x00')
        env = dict(os.environ, HOME=home, TERM="xterm-256color",
                   MOLE_TEST_MODE="1", MOLE_TEST_NO_AUTH="1", TEST_ROOT=str(root))

        def own_terminal():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        process = subprocess.Popen(
            ["/bin/bash", "--noprofile", "--norc", "-c", child_script],
            stdin=slave, stdout=slave, stderr=slave, env=env,
            preexec_fn=own_terminal)
        output = b''
        try:
            output = read_until(master, output, b'selected', 10)
            os.write(master, b'/')
            output = read_until(master, output, b'type to search', 5)
            keys(master)
            output = read_until(master, output, b'Search: zebra_', 5)
            print('PASS: search kept the full term')
        finally:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except PermissionError:
                    process.kill()
                # Darwin holds an exiting session leader until its terminal
                # output drains, so keep reading while waiting for the exit.
                deadline = time.monotonic() + 5
                while process.poll() is None and time.monotonic() < deadline:
                    if select.select([master], [], [], .02)[0]:
                        try:
                            os.read(master, 65536)
                        except OSError:
                            break
                process.wait(timeout=5)
            os.close(slave)
            os.close(master)


def paste(master):
    os.write(master, b'zebra')


def fast_typing(master):
    for char in b'zebra':
        os.write(master, bytes([char]))
        time.sleep(.02)


def after_partial_escape(master):
    # Shift+Up is only partly decoded; its tail must not become search text.
    # Keep reading while waiting: a blocked redraw would delay the drain past
    # the next write and flush it too.
    os.write(master, b'\x1b[1;2A')
    deadline = time.monotonic() + .5
    while time.monotonic() < deadline:
        if select.select([master], [], [], .02)[0]:
            os.read(master, 65536)
    os.write(master, b'zebra')


def check_term_without_keypress():
    # A TERM sent to the menu process alone (not the terminal's process
    # group) used to wait for the next keypress before the trap ran.
    with tempfile.TemporaryDirectory(prefix="mole-menu-term-") as home:
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, b'\x28\x00\x78\x00\x00\x00\x00\x00')
        env = dict(os.environ, HOME=home, TERM="xterm-256color",
                   MOLE_TEST_MODE="1", MOLE_TEST_NO_AUTH="1", TEST_ROOT=str(root))

        def own_terminal():
            # bash cannot trap a signal it inherited ignored.
            signal.signal(signal.SIGTERM, signal.SIG_DFL)
            signal.signal(signal.SIGINT, signal.SIG_DFL)
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        process = subprocess.Popen(
            ["/bin/bash", "--noprofile", "--norc", "-c", child_script],
            stdin=slave, stdout=slave, stderr=slave, env=env,
            preexec_fn=own_terminal)
        output = b''
        try:
            output = read_until(master, output, b'selected', 10)
            time.sleep(.3)
            os.kill(process.pid, signal.SIGTERM)
            deadline = time.monotonic() + 4
            while process.poll() is None:
                assert time.monotonic() < deadline, 'menu ignored TERM until a keypress'
                if select.select([master], [], [], .05)[0]:
                    try:
                        output += os.read(master, 65536)
                    except OSError:
                        break
            print('PASS: menu stopped on TERM without a keypress')
        finally:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except PermissionError:
                    process.kill()
                process.wait(timeout=5)
            os.close(slave)
            os.close(master)


def check_paging():
    # A short window splits 41 items across several pages; paging right
    # advances the page number from 1/N to 2/N.
    with tempfile.TemporaryDirectory(prefix="mole-menu-paging-") as home:
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, bytes([12, 0, 120, 0, 0, 0, 0, 0]))
        env = dict(os.environ, HOME=home, TERM="xterm-256color",
                   MOLE_TEST_MODE="1", MOLE_TEST_NO_AUTH="1", TEST_ROOT=str(root))

        def own_terminal():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        # Measure just the redraws, excluding the initial menu setup.
        probes = Path(home, 'probes')
        trace = r'''
unset COLUMNS
stty() {
    if [[ "${1:-}" == size ]]; then echo size >> "$HOME/probes"; fi
    command stty "$@"
}
tput() {
    if [[ "${1:-}" == cols ]]; then echo cols >> "$HOME/probes"; fi
    command tput "$@"
}
'''
        process = subprocess.Popen(
            ["/bin/bash", "--noprofile", "--norc", "-c", trace + child_script],
            stdin=slave, stdout=slave, stderr=slave, env=env,
            preexec_fn=own_terminal)
        output = b''
        try:
            output = read_until(master, output, b'\x1b[J', 10)
            assert b' | 1/' in output, ('missing first-page marker', output[-500:])
            os.write(master, b'\x1b[C')  # RIGHT arrow -> next page
            output = read_until(master, b'', b'\x1b[J', 5)
            assert b' | 2/' in output, ('missing second-page marker', output[-500:])
            # A taller, narrower window fits more rows but fewer hints.
            for rows, cols, key, page, hint in (
                    (16, 40, b'\x1b[D', b' | 1/4 page', False),
                    (12, 120, b'\x1b[C', b' | 2/6 page', True)):
                probes.write_text('')
                fcntl.ioctl(slave, termios.TIOCSWINSZ, bytes([rows, 0, cols, 0, 0, 0, 0, 0]))
                os.write(master, key)
                output = read_until(master, b'', b'\x1b[J', 5)
                assert page in output and (b'h/l Page' in output) == hint, output
                calls = probes.read_text().splitlines()
                assert calls.count('size') == 1 and calls.count('cols') <= 1, calls
            print('PASS: paging uses fresh terminal dimensions once per redraw')
        finally:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except PermissionError:
                    process.kill()
                deadline = time.monotonic() + 5
                while process.poll() is None and time.monotonic() < deadline:
                    if select.select([master], [], [], .02)[0]:
                        try:
                            os.read(master, 65536)
                        except OSError:
                            break
                process.wait(timeout=5)
            os.close(slave)
            os.close(master)


def check_word_search():
    # Words match in any order; one missing word empties the list; an extra
    # space, and a glob character, stay literal.
    cases = [(b'target zebra', True), (b'zebra  target', True),
             (b'zebra nope', False), (b'z*a', False)]
    for term, found in cases:
        with tempfile.TemporaryDirectory(prefix="mole-menu-words-") as home:
            master, slave = pty.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, b'\x28\x00\x78\x00\x00\x00\x00\x00')
            env = dict(os.environ, HOME=home, TERM="xterm-256color",
                       MOLE_TEST_MODE="1", MOLE_TEST_NO_AUTH="1", TEST_ROOT=str(root))

            def own_terminal():
                os.setsid()
                fcntl.ioctl(0, termios.TIOCSCTTY, 0)

            process = subprocess.Popen(
                ["/bin/bash", "--noprofile", "--norc", "-c", child_script],
                stdin=slave, stdout=slave, stderr=slave, env=env,
                preexec_fn=own_terminal)
            output = b''
            try:
                output = read_until(master, output, b'selected', 10)
                os.write(master, b'/')
                output = read_until(master, output, b'type to search', 5)
                mark = len(output)
                os.write(master, term)
                output = read_until(master, output, b'Search: ' + term + b'_', 5)
                output = read_until(master, output[mark:], b'selected', 5)
                # The header counts the matches of the 41 rows; the list follows it.
                assert (b'(1/41;' if found else b'(0/41;') in output, (term, output[-200:])
                # One page of results: no noisy 1/1 page fragment.
                assert b' | 1/1 page' not in output, (term, output[-200:])
                print('PASS: search for', term.decode(), 'found' if found else 'empty')
            finally:
                if process.poll() is None:
                    try:
                        os.killpg(process.pid, signal.SIGKILL)
                    except PermissionError:
                        process.kill()
                    deadline = time.monotonic() + 5
                    while process.poll() is None and time.monotonic() < deadline:
                        if select.select([master], [], [], .02)[0]:
                            try:
                                os.read(master, 65536)
                            except OSError:
                                break
                    process.wait(timeout=5)
                os.close(slave)
                os.close(master)


def check_search_steps(label, steps, script=child_script, total=41, extra_env=(), cols=120):
    with tempfile.TemporaryDirectory(prefix="mole-menu-steps-") as home:
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, bytes([40, 0, cols, 0, 0, 0, 0, 0]))
        env = dict(os.environ, HOME=home, TERM="xterm-256color",
                   MOLE_TEST_MODE="1", MOLE_TEST_NO_AUTH="1", TEST_ROOT=str(root))
        env.update(extra_env)

        def own_terminal():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        process = subprocess.Popen(
            ["/bin/bash", "--noprofile", "--norc", "-c", script],
            stdin=slave, stdout=slave, stderr=slave, env=env,
            preexec_fn=own_terminal)
        output = b''
        try:
            output = read_until(master, output, b'selected', 10)
            os.write(master, b'/')
            output = read_until(master, output, b'type to search', 5)
            for key, shown, count in steps:
                mark = len(output)
                # A list arrives over separate reads, past an idle menu tick.
                for part in key[:-1] if isinstance(key, list) else []:
                    os.write(master, part)
                    pause = time.monotonic() + 1.5
                    while time.monotonic() < pause:
                        if select.select([master], [], [], .02)[0]:
                            output += os.read(master, 65536)
                os.write(master, key[-1] if isinstance(key, list) else key)
                marker = b'Search: ' + shown + b'_' if shown else b'type to search'
                deadline = time.monotonic() + 5
                while marker not in output[mark:]:
                    assert time.monotonic() < deadline, ('missing', marker, output[-800:])
                    if select.select([master], [], [], .02)[0]:
                        output += os.read(master, 65536)
                if not shown:
                    continue
                # The header counts the matches; the list follows it.
                output = read_until(master, output[output.rindex(marker):], b'selected', 5)
                assert b'(%d/%d;' % (count, total) in output, (shown, output[-200:])
            print('PASS:', label)
        finally:
            if process.poll() is None:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except PermissionError:
                    process.kill()
                deadline = time.monotonic() + 5
                while process.poll() is None and time.monotonic() < deadline:
                    if select.select([master], [], [], .02)[0]:
                        try:
                            os.read(master, 65536)
                        except OSError:
                            break
                process.wait(timeout=5)
            os.close(slave)
            os.close(master)


def check_word_search_steps():
    # Each step reuses or rebuilds the filter cache: extending narrows, and a
    # backspace has to bring back what the longer text hid.
    check_search_steps(
        'search steps kept the filter cache honest',
        [(b'app', b'app', 40), (b' ', b'app ', 40), (b'1', b'app 1', 13),
         (b'x', b'app 1x', 0), (b'\x7f', b'app 1', 13), (b'\x7f', b'app ', 40)])


def check_non_ascii_search():
    # Bash 3.2 reads one byte at a time, and a folder can keep "é" or a Korean
    # syllable decomposed while the keyboard sends it composed.
    names = ['\u5fae\u4fe1', '\u5fae\u535a', unicodedata.normalize('NFD', 'Caf\u00e9'),
             unicodedata.normalize('NFD', '\uba54\ubaa8'), 'Pok\u00e9mon \U00020bb7', 'Pokemon',
             '\u00c9lan', unicodedata.normalize('NFD', '\u00c9lan 2'), '\u212a\u00e9']
    quoted = ['"%s"' % n for n in names]
    # One name that is not UTF-8 must not stop the others being composed, so it
    # sits between two that need it.
    quoted.insert(3, "$'bad\\377'")
    script = child_script.replace(
        'items+=("zebra target")',
        'items+=("zebra target" %s)' % ' '.join(quoted))
    wei, xin, e, ji = (c.encode() for c in '\u5fae\u4fe1\u00e9\U00020bb7')
    cafe, memo = 'caf\u00e9'.encode(), '\uba54\ubaa8'.encode()
    # Ctrl+U and arrows drain what is queued behind them, so they go alone.
    clear = (b'\x15', None, 0)
    steps = [
        ([wei[:1], wei[1:2], wei[2:]], wei, 2), (xin, wei + xin, 1),
        (b'\x7f', wei, 2), clear, (memo, memo, 1), clear,
        (cafe, cafe, 1), (b'\x7f', b'caf', 1), clear,
        (b'cafe\xcc\x81', b'cafe\xcc\x81', 1), clear,
        (b'pok' + e, b'pok' + e, 1), (b'\x7f', b'pok', 2), clear,
        (ji, ji, 1), (b'\x7fz', b'z', 1), clear,
        # Only ASCII letters ignore case, in either form of the name.
        ('\u00c9lan'.encode(), '\u00c9lan'.encode(), 2), clear,
        # Stray and cut-off bytes and a C1 control never reach the search text,
        # and an arrow key leaves it alone.
        (b'\xff\x80' + wei[:2] + b'ze' + wei[2:] + b'\xc2\x9bbr', b'zebr', 1),
        ([b'\x1b[B', b'a'], b'zebra', 1), clear,
        # Overlong, surrogate and past-U+10FFFF sequences are not characters.
        (b'z\xe0\x80\x80\xed\xa0\x80\xf0\x80\x80\x80\xf4\x90\x80\x80e', b'ze', 1), clear,
        # U+212A composes to "K": a list narrowed without the composed names
        # cannot seed a search that reads them, and ASCII never reads them.
        (b'k', b'k', 2), (e, b'k' + e, 2), (b'\x7f', b'k', 2), clear,
        # Ctrl+U and Backspace drop a half-typed character.
        (b'z', b'z', 1), ([xin[:2], b'\x15'], None, 0),
        (xin[2:] + b'zebr', b'zebr', 1), clear,
        (b'za', b'za', 0), ([xin[:2], b'\x7f'], b'z', 1),
        (xin[2:] + b'ebr', b'zebr', 1),
    ]
    for locale in ('C', 'en_US.UTF-8'):
        check_search_steps('non-ASCII search under ' + locale, steps, script,
                           42 + len(names), {'LC_ALL': locale})
    # A long search is cut between characters, keeping the newest. At 41
    # columns one spare column would let a stray byte through. Bash 3.2 takes
    # the width from COLUMNS, newer Bash resets that from the terminal.
    check_search_steps('long non-ASCII search cut between characters',
                       [(wei * 19 + xin, b'...' + wei * 2 + xin, 0)],
                       extra_env={'LC_ALL': 'C', 'COLUMNS': '41'}, cols=41)


def check_failed_composing():
    # A perl that fails, or loses a line, leaves the stored names in place for
    # the whole menu: it is not started again, and no row is matched by the
    # name of its neighbour.
    names = [unicodedata.normalize('NFD', 'Caf\u00e9Pro'), 'Caf\u00e9Pro']
    e = '\u00e9'.encode()
    steps = [(b'caf', b'caf', 2), (e, b'caf' + e, 1), (b'p', b'caf' + e + b'p', 1),
             (b'\x7f', b'caf' + e, 1), (b'p', b'caf' + e + b'p', 1)]
    for label, failure in (('fails', 'return 1'),
                           ('loses a line', 'command /usr/bin/perl "$@" | sed 1d')):
        # Only the first run goes wrong, so a second one would show.
        stub = ('/usr/bin/perl() { if [[ -e "$HOME/ran" ]]; then command /usr/bin/perl "$@"; '
                'else : > "$HOME/ran"; %s; fi; }\n' % failure)
        script = child_script.replace('set +e\n', 'set +e\n' + stub).replace(
            'items+=("zebra target")',
            'items+=("zebra target" %s)' % ' '.join('"%s"' % n for n in names))
        check_search_steps('stored names kept when perl ' + label, steps, script, 43,
                           {'LC_ALL': 'C'})


check_search(paste)
check_search(fast_typing)
check_search(after_partial_escape)
check_word_search()
check_word_search_steps()
check_non_ascii_search()
check_failed_composing()
check_term_without_keypress()
check_paging()
