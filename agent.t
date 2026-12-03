//! An agent that walks mazes it has never seen: what it sees of one as it
//! walks, and the networks that choose its steps and judge how it's
//! doing. `learn` teaches them.
//!
//! It sees what someone walking the maze in the dark with a lamp and a
//! piece of chalk would: the squares around it, 3 by 3, each with its
//! passages east and south, whether it's mud, and how often it's been
//! there; how far the way out is, across and down, as the way out is
//! always in the bottom right corner; and which way it last stepped. It
//! doesn't see the rest of the maze, so it can't plan a way out: it
//! learns what to make of what it sees.
// `Layer` is used only in refinements, which `unused_imports` doesn't see.
#![allow(unused_imports)]

use alloc::list::List;
use core::num::{Float, saturating_add};
use core::ops::Range;
use matrix::Matrix;
use nn::dense::{Linear, Relu};
use nn::Layer;
use nn::Seq;
use rand::Rng;

use crate::maze::{Dir, Maze};

/// How many squares it sees each way from its own: 3 by 3.
const VIEW: usize = 1;

/// How many squares it sees across, and down.
const SIDE: usize = 2 * VIEW + 1;

/// What it sees of each square: that it's in the maze, its passages east
/// and south, mud, whether it's been there, and how often, up to `OFTEN`
/// times, over `OFTEN`.
const PER_SQUARE: usize = 6;

/// How many visits to a square it tells apart.
const OFTEN: u32 = 8;

/// How many numbers it sees: each square's, row by row; then how far the
/// way out is across and down, up to 16 squares, over 16; then which way
/// it last stepped, a 1 among four 0s, or none before its first step.
pub const FEATURES: usize = SIDE * SIDE * PER_SQUARE + 2 + 4;

/// The ways it can step, as its networks number them.
pub const WAYS: [Dir; 4] = [Dir::Up, Dir::Down, Dir::Left, Dir::Right];

/// Its networks: from what it sees, through two layers of 128, to a value
/// for each way it can step, or to one value for how it's doing.
pub type Net = Seq<
    f32,
    Linear<f32>,
    Seq<f32, Relu<f32>, Seq<f32, Linear<f32>, Seq<f32, Relu<f32>, Linear<f32>>>>,
>;

/// How wide its networks' hidden layers are.
const HIDDEN: usize = 128;

/// A network from what the agent sees to `outputs` values, its weights
/// drawn from `rng`.
pub fn net(
    outputs: usize,
    rng: &mut Rng,
) -> { n: Net | n.inputs() == FEATURES && n.outputs() == outputs } with {alloc, panic} {
    let a = Linear::new(FEATURES, HIDDEN, rng);
    let b = Linear::new(HIDDEN, HIDDEN, rng);
    let c = Linear::new(HIDDEN, outputs, rng);
    Seq::new(a, Seq::new(Relu::new(HIDDEN), Seq::new(b, Seq::new(Relu::new(HIDDEN), c))))
}

/// A walk through a maze: where it's got to, and how often it's been on
/// each square.
#[derive(Discard)]
pub struct Walk {
    pub maze: Maze,
    /// The square it's on, by number.
    pub at: { v: usize | v < maze.width() * maze.height() },
    /// How often it's been on each square, by number, counting the start.
    pub visits: { l: List<u32> | l.len() == maze.width() * maze.height() },
    /// Which way it last stepped, by its number in `WAYS`.
    pub last: Option<{ d: usize | d < 4 }>,
    /// How many steps it's taken, and how long they took, mud and all.
    pub steps: u64,
    pub time: u64,
}

impl Walk {
    /// A walk from `maze`'s start.
    pub fn new(maze: Maze) -> Walk with alloc {
        let at = maze.start();
        Walk::from(maze, at)
    }

    /// A walk from square `at` of `maze`, by number.
    pub fn from(maze: Maze, at: { v: usize | v < maze.width() * maze.height() }) -> Walk
    with alloc
    {
        let mut visits = List::filled(maze.squares(), 0);
        visits.set(at, 1);
        Walk { at, visits, last: None, steps: 0, time: 0, maze }
    }

    /// Whether it's out: on the way out's square.
    pub fn out(&self) -> bool { self.at == self.maze.exit() }

    /// Whether there's a passage from where it is to the way `WAYS[d]`.
    pub fn can(&self, d: { d: usize | d < 4 }) -> bool {
        let (x, y) = self.maze.place(self.at);
        self.maze.step(x, y, WAYS[d]).is_some()
    }

    /// Takes a step the way `WAYS[d]`, if there's a passage: how long it
    /// took, or `None` if there's a wall, and it stays.
    pub fn go(&mut self, d: { d: usize | d < 4 }) -> Option<u64> {
        let (x, y) = self.maze.place(self.at);
        let (nx, ny) = self.maze.step(x, y, WAYS[d])?;
        let cost = self.maze.cost(nx, ny);
        self.at = self.maze.number(nx, ny);
        let k = self.visits[self.at];
        if k < OFTEN {
            self.visits.set(self.at, k + 1);
        }
        self.last = Some(d);
        self.steps = saturating_add(self.steps, 1);
        self.time = saturating_add(self.time, cost);
        Some(cost)
    }

    /// What it sees, written into `into`, as `FEATURES` says.
    pub fn see(&self, into: { s: &mut [f32] | s.len() == FEATURES }) {
        let w = self.maze.width();
        let h = self.maze.height();
        let (x, y) = self.maze.place(self.at);
        for i in 0..into.len() {
            into[i] = 0.0;
        }
        for sy in around(y, h) {
            for sx in around(x, w) {
                // The square `dx - VIEW` across from the agent's and `dy -
                // VIEW` down, `dx` and `dy` each less than `SIDE`.
                let (dx, dy) = (sx + VIEW - x, sy + VIEW - y);
                let s = self.maze.square(sx, sy);
                let k = self.visits[self.maze.number(sx, sy)];
                let at = (dy * SIDE + dx) * PER_SQUARE;
                {
                    into[at] = 1.0;
                    into[at + 1] = if s.east { 1.0 } else { 0.0 };
                    into[at + 2] = if s.south { 1.0 } else { 0.0 };
                    into[at + 3] = if s.mud { 1.0 } else { 0.0 };
                    into[at + 4] = if k > 0 { 1.0 } else { 0.0 };
                    into[at + 5] = f32::nearest(k) / f32::nearest(OFTEN);
                }
            }
        }
        let at = SIDE * SIDE * PER_SQUARE;
        into[at] = far(w - 1 - x);
        into[at + 1] = far(h - 1 - y);
        if let Some(d) = self.last {
            into[at + 2 + d] = 1.0;
        }
    }
}

/// The numbers from `VIEW` less than `c` to `VIEW` more, that are less
/// than `n`.
fn around(
    c: usize,
    n: { n: usize | c < n },
) -> { r: Range<usize> | r.end() <= n && r.start() + VIEW >= c && r.end() <= c + VIEW + 1 } {
    let start = if c >= VIEW { c - VIEW } else { 0 };
    let end = if n - c > VIEW { c + VIEW + 1 } else { n };
    start..end
}

/// How far `n` squares is, as the agent sees it: up to 16, over 16.
fn far(n: usize) -> f32 {
    if n < 16 { f32::nearest(n) / 16.0 } else { 1.0 }
}

/// What `walks` see, a row each.
pub fn seen(walks: &[Walk]) -> { m: Matrix<f32> | m.rows() == walks.len() && m.cols() == FEATURES }
with {alloc, panic}
{
    let mut m = Matrix::zeros(walks.len(), FEATURES);
    for i in 0..walks.len() {
        walks[i].see(m.row_mut(i));
    }
    m
}

/// Makes the logit of each way `walk` can't step minus infinity, in row
/// `row` of `logits`: a way it never takes.
pub fn forbid(
    logits: &mut { z: Matrix<f32> | z.cols() == 4 },
    row: { r: usize | r < logits.rows() },
    walk: &Walk,
) ensures logits.rows() == old(logits.rows()) {
    let z = logits.row_mut(row);
    for d in 0..4 {
        if !walk.can(d) {
            z[d] = -f32::infinity();
        }
    }
}

/// Which way to step, drawn from the softmax of row `row` of `logits`, by
/// a number from `rng` from 0 up to 1 in steps of 2^-24: the first way
/// whose sum of chances, from `Up`'s, is past it. A logit of minus
/// infinity is a way never drawn.
pub fn draw(
    logits: &{ z: Matrix<f32> | z.cols() == 4 },
    row: { r: usize | r < logits.rows() },
    rng: &mut Rng,
) -> { d: usize | d < 4 } {
    let z = logits.row(row);
    let mut m = z[0];
    for d in 1..4 {
        if z[d] > m {
            m = z[d];
        }
    }
    let mut e: [f32; 4] = [0.0; 4];
    let mut s: f32 = 0.0;
    for d in 0..4 {
        e[d] = (z[d] - m).exp();
        s = s + e[d];
    }
    let u = f32::nearest(rng.u64() >> 40) * 5.9604644775390625e-8 * s;
    let mut sum: f32 = 0.0;
    let mut last: { d: usize | d < 4 } = 0;
    for d in 0..4 {
        if e[d] > 0.0 {
            sum = sum + e[d];
            last = d;
            if u < sum {
                return d;
            }
        }
    }
    last
}

/// The agent, `actor`, walking `maze` from square `from`, its steps drawn
/// by `rng`, until it's out or has taken `trial::LIMIT` steps for each
/// square: the walk, and the squares it went through, in order, from the
/// first it stepped onto.
pub fn walk(
    actor: &mut { n: Net | n.inputs() == FEATURES && n.outputs() == 4 },
    maze: Maze,
    from: { v: usize | v < maze.width() * maze.height() },
    rng: &mut Rng,
) -> (Walk, List<usize>) with {alloc, panic} {
    let mut walk = Walk::from(maze, from);
    let mut way = List::new();
    let limit = walk.maze.squares() as u64;
    while !walk.out() && walk.steps / crate::trial::LIMIT < limit {
        let mut x = Matrix::zeros(1, FEATURES);
        walk.see(x.row_mut(0));
        if x.cols() != actor.inputs() {
            panic("a network for another view");
        }
        let mut z = actor.forward(x);
        forbid(&mut z, 0, &walk);
        let d = draw(&z, 0, rng);
        let _ = walk.go(d);
        way.push(walk.at);
    }
    (walk, way)
}

/// A maze two squares wide and one high, from a seed whose first maze of
/// that size has its passage east.
#[allow(implicit_panics)]
fn two() -> Maze {
    match Maze::new(&mut Rng::new(1), 2, 1, 0) {
        Some(m) => m,
        None => panic("no maze"),
    }
}

#[allow(implicit_panics)]
#[test]
fn it_sees_around_it() {
    let walk = Walk::new(two());
    let mut x: [f32; FEATURES] = [9.0; FEATURES];
    walk.see(&mut x);
    // Row 0 of the view is above the maze, and so is all of column 0.
    for i in 0..3 * PER_SQUARE {
        assert(x[i] == 0.0);
    }
    // Its own square, the middle one: in, a passage east, none south, not
    // mud, been there once.
    let me = 4 * PER_SQUARE;
    assert(x[me] == 1.0 && x[me + 1] == 1.0 && x[me + 2] == 0.0 && x[me + 3] == 0.0);
    assert(x[me + 4] == 1.0 && x[me + 5] == 1.0 / 8.0);
    // East of it, the way out: in, never been there.
    assert(x[me + PER_SQUARE] == 1.0 && x[me + PER_SQUARE + 4] == 0.0);
    // The way out is a square across, none down; no step yet.
    let at = SIDE * SIDE * PER_SQUARE;
    assert(x[at] == 1.0 / 16.0 && x[at + 1] == 0.0);
    for d in 0..4 {
        assert(x[at + 2 + d] == 0.0);
    }
}

#[allow(implicit_panics)]
#[test]
fn it_steps_only_through_passages() {
    let mut walk = Walk::new(two());
    assert(walk.can(3) && !walk.can(0) && !walk.can(1) && !walk.can(2));
    assert(walk.go(0).is_none());
    assert_eq(&walk.steps, &0);
    assert_eq(&walk.go(3), &Some(1));
    assert(walk.out());
    assert_eq(&walk.steps, &1);
    assert_eq(&walk.visits.get(1), &Some(&1));
    assert_eq(&walk.last, &Some(3));
}

#[allow(implicit_panics)]
#[test]
fn it_never_draws_a_way_it_cant_take() {
    let walk = Walk::new(two());
    let mut z = Matrix::zeros(1, 4);
    forbid(&mut z, 0, &walk);
    let mut rng = Rng::new(5);
    for _ in 0..50usize {
        assert_eq(&draw(&z, 0, &mut rng), &3);
    }
}
