"""Plays the game on a pseudo-terminal: walks, searches both ways, starts
a new maze, lets the agent learn and walk, stops it as it learns, gets out
of a small one, and quits; then checks that it stopped cleanly and put the
terminal back as it was.

    python3 -I tests/terminal.py tests/maze
"""

import fcntl
import os
import pty
import re
import select
import struct
import sys
import termios
import time

ESC = "\x1b"


def play(argv, keys, rows=24, cols=80):
    """Runs `argv` on a terminal `cols` by `rows`, typing `keys`, each a
    string, or a number of seconds to wait, or a pair of text to wait for
    and the most seconds to wait for it; gives its output, and how it
    stopped, and the terminal's settings before and after."""
    # It starts once the terminal's size is set, and how it was is known.
    ready, go = os.pipe()
    pid, fd = pty.fork()
    if pid == 0:
        os.close(go)
        os.read(ready, 1)
        os.execv(argv[0], argv)
    os.close(ready)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
    before = termios.tcgetattr(fd)
    os.close(go)
    out = bytearray()

    def read_for(seconds):
        nonlocal out
        end = time.time() + seconds
        while time.time() < end:
            ready, _, _ = select.select([fd], [], [], 0.05)
            if ready:
                try:
                    data = os.read(fd, 1 << 16)
                except OSError:
                    return
                if not data:
                    return
                out += data

    def read_until(text, seconds):
        end = time.time() + seconds
        while text.encode() not in out and time.time() < end:
            read_for(0.1)

    read_for(0.5)
    for k in keys:
        if isinstance(k, (int, float)):
            read_for(k)
        elif isinstance(k, tuple):
            read_until(*k)
        else:
            os.write(fd, k.encode())
            read_for(0.2)
    deadline = time.time() + 10
    while True:
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            break
        if time.time() > deadline:
            os.kill(pid, 9)
            sys.exit("FAIL: the game didn't stop when told to")
        read_for(0.1)
    # What it wrote last, up to the terminal's end, which stops the read.
    read_for(10)
    after = termios.tcgetattr(fd)
    os.close(fd)
    return out.decode("utf-8", "replace"), status, before, after


def frames(text):
    """The frames drawn, without colours: each starts at the top left."""
    plain = [re.sub(ESC + r"\[[0-9;?]*[A-Za-z]", "", f) for f in text.split(ESC + "[H")]
    return plain[1:]


def check(what, ok):
    if not ok:
        sys.exit("FAIL: " + what)


def main():
    exe = sys.argv[1]
    up, down, right = ESC + "[A", ESC + "[B", ESC + "[C"
    # A big maze: walk, watch both searches (a key cuts the second short),
    # then a new maze, and quit.
    text, status, before, after = play(
        [exe, "12", "6", "42"], [right, down, "l", up, "b", 2.5, "d", 0.5, "x", "n", "q"]
    )
    check("it stopped cleanly", os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0)
    check("it used the other screen", ESC + "[?1049h" in text)
    check("it went back to the first screen", text.rstrip().endswith(ESC + "[?1049l"))
    check("it showed the cursor again", ESC + "[?25h" in text)
    check("the terminal's as it was", before == after)
    shown = frames(text)
    check("it drew frames", len(shown) > 10)
    check("it said how far the fewest steps are", any("the fewest steps:" in f for f in shown))
    check("it searched for the quickest way", any("Searching for the quickest way" in f for f in shown))
    check("a new maze starts afresh", "Steps 0, time 0." in shown[-1])
    # The agent: it learns, saying how far it's got, then walks out of the
    # maze from where you are; any key but `q` is back to your walk.
    took = time.time()
    text, status, _, after = play(
        [exe, "12", "6", "42"], ["a", ("any other key: back to your walk", 300), "x", "q"]
    )
    took = time.time() - took
    check("it stopped cleanly", os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0)
    shown = frames(text)
    check("the agent learned", any("lesson 2950 of 3000" in f for f in shown))
    check("the agent walked", any("The agent walks" in f for f in shown))
    check("the agent got out", any("The agent got out in" in f for f in shown))
    check("it's back to your walk", "Steps 0, time 0." in shown[-1])
    check("the terminal's as it was", before == after)
    print(f"the agent learned and walked in {took:.0f} s")
    # `q` while it learns stops it there, not when its lessons end.
    text, status, _, after = play([exe, "12", "6", "42"], ["a", ("lesson 50 of 3000", 60), "q"])
    check("it stopped cleanly", os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0)
    check("it stopped as the agent learned", "lesson 2950 of 3000" not in text)
    check("the terminal's as it was", before == after)
    # A maze two squares wide and one high: one step east is the way out.
    # Then escape, on its own, quits.
    text, status, _, after = play([exe, "2", "1", "3"], [right, ESC])
    check("it stopped cleanly", os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0)
    check("it said you're out", any("Out, in 1 step, taking 1." in f for f in frames(text)))
    check("the terminal's as it was", before == after)
    print("terminal ok")


main()
