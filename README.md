# t-maze

Find the way out of a maze, and watch two searches find it. A terminal
game written in [T](https://github.com/lkurcak/t-lang), partly to find out
what writing an interactive program in T is like, and to use t-libs'
[graph](https://github.com/lkurcak/t-libs/tree/main/graph). What got in the
way is in [FRICTION.md](FRICTION.md).

```text
$ maze 12 6 42 > maze.txt
A maze 12 squares wide and 6 high, from seed 42.
#########################
#@#~  #ooooO#OoooOOOOO# #
#o#~# #o# #o#o###~###o# #
#OOOoooo# #ooo# #~~~#ooo#
#~##### ### ### ### # #o#
...
```

You start in the top left corner; the way out is in the bottom right. Some
squares are mud (brown, or `~` as text): stepping onto one takes 4, and
onto any other square 1. So the way with the fewest steps isn't always the
quickest.

On a terminal, the maze fills it:

- the arrow keys, or `hjkl`, walk;
- `b` shows a breadth-first search spreading out from where you are, the
  edge it's got to in cyan, until it reaches the way out, and then the way
  with the fewest steps, in gold (orange through mud);
- `d` does the same with Dijkstra's algorithm, which finds the quickest
  way: it spreads more slowly through mud;
- `a` lets an agent that learned to walk mazes walk from where you are
  (below);
- `n` is a new maze, and `q`, Escape or Ctrl-C stops.

Once you're out, it says how long you took, against the quickest way.

`maze [WIDTH HEIGHT [SEED]]`: a maze of that many squares, from that seed,
the same each time; with no seed, a new one each run; with no size, as big
as the terminal. When its output isn't a terminal, it writes the maze as
text, with the way with the fewest steps, and the quickest.

The game can't panic: `main.t` asks for the `implicit_panics` lint, and
the checker proves every index and every bit of arithmetic in range. The
agent's networks, t-libs' `nn`, say they can, if a batch is the wrong
shape, and their shapes are proved too, so they don't.

## An agent that learns to walk it

`a` lets an agent walk from where you are. It sees what someone walking
the maze in the dark with a lamp and a piece of chalk would: the squares
around it, 3 by 3, with their passages and mud and how often it's been
on each; how far the way out is, across and down; and which way it last
stepped. It doesn't see the rest, so it can't plan a way out: it learned
what to make of what it sees, by trial and error, on thousands of mazes
of every size up to 20 by 12. The first `a` teaches it, which takes about
20 seconds, and it's kept until you quit.

`maze learn [LESSONS [SEED]]` teaches it and says how it does as it
learns, on 100 mazes 20 by 10 it never learns on, against someone keeping
a hand on the wall, and a random walk:

```text
$ maze learn
A hand on the wall gets out of 100, taking 4.23 times as long as the quickest way (the median 4.08).
A random walk gets out of 26, taking 54.89 times as long (the median 56.04).
After 500 lessons, 256000 steps of 1322 walks (805 out): out of 95, taking 11.48 times as long (the median 6.63).
After 1000 lessons, 512000 steps of 4743 walks (4095 out): out of 100, taking 3.33 times as long (the median 2.53).
...
After 3000 lessons, 1536000 steps of 27519 walks (26769 out): out of 100, taking 2.93 times as long (the median 2.09).
```

That's 17 seconds on one core, and the same to the bit on every machine.
From seeds 1 to 8, after 3000 lessons it gets out of 99 or 100, taking
2.65 to 3.28 times as long as the quickest way (the median 1.90 to 2.52).
A hand on the wall always gets out (from the start, a corner, it follows
the outer wall, which the way out's corner is on), at 4.23.

It's an actor-critic, A2C with GAE, on t-libs'
[nn](https://github.com/lkurcak/t-libs/tree/main/nn): two networks of two
hidden layers of 128, one giving a chance for each way to step, the other
guessing how long the rest of the walk will take; each step costs the time
it takes. `learn.t` says how, `agent.t` what it sees, `trial.t` how it's
tried.

The design was chosen with a prototype in PyTorch first. DQN didn't learn
it: a greedy policy of what it sees goes round in circles, as two squares
can look the same, and with a step costing 1, everything more than a few
hundred steps from the way out is worth the same to it. A policy that draws
its steps doesn't, and does better than any rule that picks one. A view 5
by 5 learned more slowly than 3 by 3, and from one seed in three, not at
all.

## How it works

- `maze.t`: the maze, a `Grid` (t-libs) of squares, each knowing whether
  there's a passage east and south. It's made by Kruskal's algorithm: the
  walls in a random order, each knocked down if it's between two parts not
  yet joined, which a union-find keeps track of; then a few more walls come
  down (`LOOPS`, 8 in a hundred), so there's sometimes more than one way.
  Mud comes in patches. `graph()` gives the maze as a t-libs `Graph`, a
  node for each square and an edge each way along each passage, its value
  what stepping onto the square it goes to takes.
- `search.t`: the graph's `distances` (Dijkstra) and `shortest_path` /
  `cheapest_path`: how far each square is, in steps or in time, and the way.
  The fewest steps are Dijkstra's with each step counting 1, which is what
  a breadth-first search finds.
- `draw.t`: the picture, `2 * width + 1` places by `2 * height + 1`, each
  square, wall or passage two characters wide in colour, or one as text.
- `play.t`: the game. The terminal's in raw mode (`std::io::Raw`) and on
  its other screen (t-libs' `term::Screen`), which goes back when it's
  dropped; a search
  spreads over 60 frames 30 ms apart, `raw.wait(deadline)` waiting for the
  next frame or a key, whichever comes first.
- `keys.t`: what the keys do; t-libs' `term` reads them, arrows included.
  Random numbers are t-libs' `rand`.
- `agent.t`, `learn.t`, `trial.t`: the agent, above.

## Running it

```sh
t main.t              # compile through C, and play
t main.t 30 15 7      # a 30 by 15 maze, from seed 7
t build -o maze main.t
```

`tests/run.sh` runs what CI runs: `t check --deny-warnings`, `t fmt
--check`, `t test`, which runs the text output for a few mazes against
`main.run`, the transcript (compiled, then again interpreted), the agent
learning for 1000 lessons against `tests/learn.txt` (compiled), and
`tests/terminal.py`, which plays the compiled game on a pseudo-terminal,
the agent too, and checks the terminal's put back as it was. `BLESS=1
tests/run.sh` rewrites the transcript and `tests/learn.txt`.
