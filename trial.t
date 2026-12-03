//! Trying walkers on mazes none of them has seen: the agent, someone
//! keeping a hand on the wall, and a random walk, each against the
//! quickest way out of each maze.

use alloc::list::List;
use matrix::Matrix;
use nn::Layer;
use rand::Rng;

use crate::agent::{FEATURES, Net, Walk, draw, forbid};
use crate::maze::Maze;
use crate::search::{self, Kind};

/// How many mazes each walker is tried on.
pub const TRIALS: usize = 100;

/// How big they are: the game's own size, when it isn't on a terminal.
pub const WIDTH: usize = 20;
pub const HEIGHT: usize = 10;

/// How many steps a walk may take, for each square, before it's stopped.
pub const LIMIT: u64 = 10;

/// The seed of the mazes tried on: not one the agent learns from.
const SEED: u64 = 1_000_000;

/// How a walker did: how many of the mazes it got out of, and how long it
/// took over how long the quickest way takes, on average and the median.
/// A walk that was stopped counts the time it took until then.
#[derive(Copy, Discard)]
pub struct Score { pub out: usize, pub mean: f64, pub median: f64 }

/// The mazes tried on, the same each time.
pub fn mazes() -> List<Maze> with alloc {
    let mut rng = Rng::new(SEED);
    let mut all = List::new();
    while all.len() < TRIALS {
        if let Some(m) = Maze::new(&mut rng, WIDTH, HEIGHT, crate::LOOPS) {
            all.push(m);
        }
    }
    all
}

/// How long the quickest way out of each of `mazes` takes.
pub fn quickest(mazes: &List<Maze>) -> List<u64> with alloc {
    let mut times = List::new();
    for m in mazes.iter() {
        let graph = m.graph();
        times.push(search::search(m, &graph, m.start(), Kind::Quickest).time);
    }
    times
}

/// Whether `walk` is done: out, or out of steps.
fn done(walk: &Walk) -> bool { walk.out() || walk.steps >= LIMIT * (WIDTH * HEIGHT) as u64 }

/// How `walks` did, against `quickest`, the time of the quickest way out
/// of each.
pub fn score(walks: &List<Walk>, quickest: &List<u64>) -> Score with {alloc, panic} {
    let mut ratios: List<f64> = List::new();
    let mut out: usize = 0;
    let mut i: usize = 0;
    while i < walks.len() invariant out <= i {
        let w = &walks[i];
        if w.out() {
            out = out + 1;
        }
        let Some(q) = quickest.get(i) else { panic("a maze with no quickest way") };
        ratios.push(f64::nearest(w.time) / f64::nearest(*q));
        i = i + 1;
    }
    let n = ratios.len();
    if n == 0 {
        return Score { out, mean: 0.0, median: 0.0 };
    }
    let mut sum = 0.0;
    for i in 0..n {
        sum = sum + ratios[i];
    }
    sort(ratios.as_mut_slice());
    let median = if n % 2 == 1 { ratios[n / 2] } else { (ratios[n / 2 - 1] + ratios[n / 2]) / 2.0 };
    Score { out, mean: sum / f64::nearest(n), median }
}

/// Puts `s` in order, least first: an insertion sort, as there are few.
fn sort(s: &mut [f64]) {
    for i in 1..s.len() {
        let mut j = i;
        while j > 0 && s[j - 1] > s[j] invariant j < s.len() {
            s.swap(j - 1, j);
            j = j - 1;
        }
    }
}

/// The agent, `actor`, walking each of `mazes`, all at once, its steps
/// drawn by `rng`. Gives the walks, as they ended.
pub fn agent(
    actor: &mut { n: Net | n.inputs() == FEATURES && n.outputs() == 4 },
    mazes: List<Maze>,
    rng: &mut Rng,
) -> List<Walk> with {alloc, panic} {
    let mut walks: List<Walk> = List::new();
    for m in mazes.into_iter() {
        walks.push(Walk::new(m));
    }
    let n = walks.len();
    loop {
        // The walks still going, by number.
        let mut going: List<{ i: usize | i < n }> = List::new();
        for i in 0..n {
            if i < walks.len() && !done(&walks[i]) {
                going.push(i);
            }
        }
        if going.len() == 0 {
            return walks;
        }
        let mut x = Matrix::zeros(going.len(), FEATURES);
        for k in 0..going.len() {
            let i = going[k];
            if i >= walks.len() {
                panic("a walk past the last");
            }
            walks[i].see(x.row_mut(k));
        }
        if x.cols() != actor.inputs() {
            panic("a network for another view");
        }
        // Declared, as the loop lends it to `forbid`, and a loop forgets
        // what it lends of what was known before.
        let m = going.len();
        let mut z: { z: Matrix<f32> | z.rows() == m && z.cols() == 4 } = actor.forward(x);
        for k in 0..going.len() {
            let i = going[k];
            if i >= walks.len() {
                panic("a walk past the last");
            }
            forbid(&mut z, k, &walks[i]);
            let d = draw(&z, k, rng);
            let _ = walks[i].go(d);
        }
    }
}

/// Someone keeping their right hand on the wall, walking each of `mazes`:
/// at each square they turn right if they can, or else go on, or else
/// turn left, or else go back. From the start, a corner, that's along the
/// outer wall, which the way out's corner is on, so they always get out.
pub fn wall(mazes: List<Maze>) -> List<Walk> with alloc {
    let mut walks = List::new();
    for m in mazes.into_iter() {
        let mut walk = Walk::new(m);
        // Facing right, the way into the maze.
        let mut facing: { d: usize | d < 4 } = 3;
        while !done(&walk) {
            let order: [{ d: usize | d < 4 }; 4] = [
                right(facing),
                facing,
                right(right(right(facing))),
                right(right(facing)),
            ];
            for d in order.iter() {
                if walk.can(*d) {
                    facing = *d;
                    break;
                }
            }
            let _ = walk.go(facing);
        }
        walks.push(walk);
    }
    walks
}

/// The way to the right of way `d`, both numbered as in `agent::WAYS`: up,
/// down, left, right.
fn right(d: { d: usize | d < 4 }) -> { r: usize | r < 4 } {
    match d {
        0 => 3,
        3 => 1,
        1 => 2,
        _ => 0,
    }
}

/// A random walk of each of `mazes`: each step any way there's a passage,
/// each as likely, drawn by `rng`.
pub fn random(mazes: List<Maze>, rng: &mut Rng) -> List<Walk> with alloc {
    let mut walks = List::new();
    for m in mazes.into_iter() {
        let mut walk = Walk::new(m);
        while !done(&walk) {
            let mut open: List<{ d: usize | d < 4 }> = List::new();
            for d in 0..4 {
                if walk.can(d) {
                    open.push(d);
                }
            }
            if open.len() == 0 {
                break;
            }
            let _ = walk.go(open[rng.below(open.len())]);
        }
        walks.push(walk);
    }
    walks
}

#[allow(implicit_panics)]
#[test]
fn a_hand_on_the_wall_gets_out() {
    let walks = wall(crate::maze::some(8));
    for w in walks.iter() {
        assert(w.out());
    }
}

#[allow(implicit_panics)]
#[test]
fn sort_puts_in_order() {
    let mut s: [f64; 5] = [3.0, -1.0, 2.5, 3.0, 0.0];
    sort(&mut s);
    assert(s[0] == -1.0 && s[1] == 0.0 && s[2] == 2.5 && s[3] == 3.0 && s[4] == 3.0);
}
