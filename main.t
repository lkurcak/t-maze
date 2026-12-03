//! t-maze: find the way out of a maze, and watch two searches find it.
//!
//! On a terminal it's a game: the arrow keys walk you from the top left
//! corner to the way out in the bottom right, through mud, which takes
//! longer to cross; `b` shows a breadth-first search spreading out from
//! where you are to find the way with the fewest steps, and `d` Dijkstra's
//! algorithm finding the quickest. Otherwise, as when its output goes to a
//! file, it writes a maze, and both ways, as text.
//!
//! `maze [WIDTH HEIGHT [SEED]]`: a maze of that many squares, from that
//! seed, the same maze each time; with no seed, a new one each time; with
//! no size, on a terminal, one that fills it.
//!
//! Nothing in it panics: `implicit_panics` warns of any arithmetic, or
//! index, the checker can't prove is in range, and CI denies warnings.
#![warn(implicit_panics)]

use alloc::string::String;
use std::io::{Error, Stdout};
use std::Os;

use maze::Maze;
use rand::Rng;
use search::{Found, Kind};

mod agent;
mod draw;
mod keys;
mod learn;
mod maze;
mod play;
mod search;
mod trial;

/// How many passages in a hundred, beyond those of a perfect maze, to
/// knock through: enough that there's more than one way, so mud can make
/// the one with the fewest steps slower than another.
const LOOPS: u64 = 8;

/// What the command line says: how big a maze, and from what seed.
#[derive(Copy, Discard)]
struct Asked { size: Option<(usize, usize)>, seed: Option<u64> }

fn main(os: Os) -> Result<(), Error> {
    let mut input = os.stdin;
    let mut out = os.stdout;
    let mut err = os.stderr;
    if os.args.get(0) == Some("learn") {
        let Some((lessons, seed)) = lessons(os.args) else {
            return err.line("usage: maze learn [LESSONS [SEED]], each a whole number");
        };
        return teach(&mut out, lessons, seed);
    }
    let Some(asked) = asked(os.args) else {
        return err.line(
            "usage: maze [WIDTH HEIGHT [SEED]], each a whole number, WIDTH and HEIGHT at least 1",
        );
    };
    let seed = match asked.seed {
        Some(seed) => seed,
        None => os.entropy.u64()?,
    };
    let mut rng = Rng::new(seed);
    if input.is_terminal() && out.is_terminal() {
        let mut raw = input.raw()?;
        return play::play(&mut out, &mut raw, os.clock, &mut rng, asked.size);
    }
    let (width, height) = asked.size.unwrap_or((20, 10));
    print(&mut out, &mut rng, width, height, seed)
}

/// Reads the command line: `None` if it's not as `usage` says.
fn asked(args: std::env::Args) -> Option<Asked> {
    let mut words = args.iter();
    let Some(w) = words.next() else { return Some(Asked { size: None, seed: None }) };
    let h = words.next()?;
    let size = (w.parse::<usize>().ok()?, h.parse::<usize>().ok()?);
    let seed = match words.next() {
        Some(s) => Some(s.parse::<u64>().ok()?),
        None => None,
    };
    if words.next().is_some() {
        return None;
    }
    Some(Asked { size: Some(size), seed })
}

/// Reads `learn`'s command line: how many lessons, and from what seed.
fn lessons(args: std::env::Args) -> Option<(u64, u64)> {
    let mut words = args.iter().skip(1);
    let lessons = match words.next() {
        Some(n) => n.parse::<u64>().ok()?,
        None => learn::LESSONS,
    };
    let seed = match words.next() {
        Some(s) => s.parse::<u64>().ok()?,
        None => 1,
    };
    if words.next().is_some() {
        return None;
    }
    Some((lessons, seed))
}

/// How often it's tried on the mazes it never learns on, in lessons.
const EVERY: u64 = 500;

/// Teaches an agent to walk mazes, `lessons` lessons from `seed`, saying
/// how it does as it learns, against a hand on the wall and a random walk;
/// then shows a walk of its.
fn teach(out: &mut Stdout, lessons: u64, seed: u64) -> Result<(), Error> {
    let w = trial::WIDTH;
    let h = trial::HEIGHT;
    let n = trial::TRIALS;
    let limit = trial::LIMIT * (w * h) as u64;
    out.line(&f"An agent learns to walk mazes it has never seen, from seed {seed}.")?;
    out.line(
        &f"It's tried on {n} new mazes {w} squares wide and {h} high, each walk stopped after {limit} steps.",
    )?;
    let quickest = trial::quickest(&trial::mazes());
    let s = trial::score(&trial::wall(trial::mazes()), &quickest);
    out.line(
        &f"A hand on the wall gets out of {s.out}, taking {s.mean:.2} times as long as the quickest way (the median {s.median:.2}).",
    )?;
    let s = trial::score(&trial::random(trial::mazes(), &mut Rng::new(seed)), &quickest);
    out.line(
        &f"A random walk gets out of {s.out}, taking {s.mean:.2} times as long (the median {s.median:.2}).",
    )?;
    let mut learner = learn::Learner::new(Rng::new(seed));
    let mut tries = Rng::new(seed);
    let mut lesson: u64 = 0;
    while lesson < lessons {
        learner.update();
        lesson = lesson + 1;
        if lesson % EVERY == 0 || lesson == lessons {
            let walks = trial::agent(learner.actor(), trial::mazes(), &mut tries);
            let s = trial::score(&walks, &quickest);
            let steps = learner.steps;
            let walked = learner.walked;
            let got = learner.out;
            out.line(
                &f"After {lesson} lessons, {steps} steps of {walked} walks ({got} out): out of {s.out}, taking {s.mean:.2} times as long (the median {s.median:.2}).",
            )?;
        }
    }
    let walks = trial::agent(learner.actor(), trial::mazes(), &mut tries);
    let Some(walk) = walks.first() else { return Ok(()) };
    let maze = &walk.maze;
    let mut lit = draw::lights(maze, None, 0, 0, false);
    for v in 0..lit.len() {
        if v < walk.visits.len() && walk.visits[v] > 0 {
            lit.set(v, draw::Lit::Way);
        }
    }
    let mut text = String::new();
    draw::picture(&mut text, maze, &lit, maze.start(), false);
    out.put(text.as_str())?;
    let q = match quickest.first() {
        Some(q) => *q,
        None => 0,
    };
    let steps = walk.steps;
    let time = walk.time;
    out.line(&f"Its walk of the first: {steps} steps, taking {time}; the quickest way takes {q}.")
}

/// Writes a maze `width` by `height` from `rng`, as text, and the way with
/// the fewest steps through it, and the quickest.
fn print(
    out: &mut Stdout,
    rng: &mut Rng,
    width: usize,
    height: usize,
    seed: u64,
) -> Result<(), Error> {
    if width == 0 || height == 0 {
        return out.line("A maze has at least one square each way.");
    }
    let Some(maze) = Maze::new(rng, width, height, LOOPS) else {
        return out.line("That maze is too big.");
    };
    let graph = maze.graph();
    out.line(&f"A maze {width} squares wide and {height} high, from seed {seed}.")?;
    let fewest = search::search(&maze, &graph, maze.start(), Kind::Fewest);
    let quickest = search::search(&maze, &graph, maze.start(), Kind::Quickest);
    show(out, &maze, &fewest)?;
    out.line(&f"The fewest steps: {fewest.steps}, taking {fewest.time}.")?;
    show(out, &maze, &quickest)?;
    let s = search::plural(quickest.steps == 1);
    out.line(&f"The quickest way: {quickest.steps} step{s}, taking {quickest.time}.")
}

/// Writes `maze` as text, with the way `found` found.
fn show(
    out: &mut Stdout,
    maze: &Maze,
    found: &{ f: Found | f.squares == maze.width() * maze.height() },
) -> Result<(), Error> {
    let lit = draw::lights(maze, Some(found), 0, 0, true);
    let mut text = String::new();
    draw::picture(&mut text, maze, &lit, maze.start(), false);
    out.put(text.as_str())
}
