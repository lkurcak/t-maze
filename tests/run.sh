#!/bin/sh
# Checks t-maze: it type-checks with no warnings (so nothing in it can
# panic: main.t asks for `implicit_panics`), it's formatted, its tests
# pass, with its transcript: what it writes for the mazes in main.run is
# what main.run says, compiled and interpreted; the agent learns as
# tests/learn.txt says, and the game plays on a terminal
# (tests/terminal.py). Run from anywhere; `t` must be on PATH, and python3,
# for the terminal.
# BLESS=1 rewrites main.run and tests/learn.txt with what it writes now.
set -eu
cd "$(dirname "$0")/.."

t check --deny-warnings main.t
t fmt --check ./*.t

if [ "${BLESS:-}" = 1 ]; then
    t test --bless main.t
    t build -o tests/maze main.t
    tests/maze learn 1000 1 > tests/learn.txt
    echo "wrote tests/learn.txt"
    rm tests/maze
    exit 0
fi

t test --deny-warnings main.t

# The transcript again, in the interpreter, which checks as it goes what
# the checker proved: the compiled game must do just what it does.
t test --interp main.t main.run

# The agent learning to walk mazes, compiled only, so not in the
# transcript, which the interpreter runs too: it would take minutes for
# its trials (`t test` runs a lesson there). A run from a seed is the same
# to the bit on every machine. Then play on a terminal.
t build -o tests/maze main.t
tests/maze learn 1000 1 > tests/actual.txt
if ! diff -u tests/learn.txt tests/actual.txt; then
    echo "FAIL: the agent's learning differs from tests/learn.txt"
    exit 1
fi
python3 -I tests/terminal.py tests/maze
rm tests/actual.txt tests/maze
echo "ok"
