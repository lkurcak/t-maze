//! The game, on a terminal: the maze, drawn again after each key, and
//! searches spreading over it a frame at a time.
// `Layer` is used only in a refinement, which `unused_imports` doesn't see.
#![allow(unused_imports)]

use alloc::string::String;
use core::fmt::Write;
use core::num::{checked_mul, saturating_add};
use core::time::Duration;
use graph::Graph;
use nn::Layer;
use std::io::{Error, Raw, Size, Stdout};
use std::time::Clock;

use crate::agent::{self, FEATURES, Net};
use crate::draw::{self, Lit};
use crate::keys::{self, Key};
use crate::learn::{self, Learner};
use crate::maze::Maze;
use crate::search::{self, plural, Found, Kind};
use alloc::list::List;
use rand::Rng;
use term::Screen;

/// How many frames a search takes to reach the way out, and how long each
/// is shown, in milliseconds.
const FRAMES: u64 = 60;
const FRAME_MS: u64 = 30;

/// What the keys do, under the maze.
const HELP: &str = "arrows/hjkl: walk  b: fewest steps  d: quickest  a: agent  n: new  q: quit";

/// The agent, once it has learned: its actor, which chooses its steps.
type Actor = { n: Net | n.inputs() == FEATURES && n.outputs() == 4 };

/// Plays mazes on the terminal until you quit: each `size` squares, if
/// that's given, or as big as fits. Keys come from `raw`, and `clock`
/// times the frames.
pub fn play(
    out: &mut Stdout,
    raw: &mut Raw<'_>,
    clock: Clock,
    rng: &mut Rng,
    size: Option<(usize, usize)>,
) -> Result<(), Error> {
    let mut screen = Screen::enter(out)?;
    // The agent learns the first time it's asked to walk, and is kept.
    let mut agent: Option<Actor> = None;
    loop {
        let (width, height) = match size {
            Some(s) => s,
            None => fit(screen.out().size()?),
        };
        if width == 0 || height == 0 {
            screen.out().put("The terminal's too small for a maze; any key to stop.")?;
            screen.out().flush()?;
            let _ = keys::read(raw, clock)?;
            return Ok(());
        }
        let Some(maze) = Maze::new(rng, width, height, crate::LOOPS) else { return Ok(()) };
        let graph = maze.graph();
        let you = maze.start();
        let mut game = Game { maze, graph, you, steps: 0, time: 0, found: None };
        screen.clear()?;
        if !game.play(screen.out(), raw, clock, &mut agent, rng)? {
            return Ok(());
        }
    }
}

/// How many squares wide and high a maze fits on a terminal `size` big,
/// with two lines under it: each square and each wall is two characters
/// wide and a line high.
fn fit(size: Size) -> (usize, usize) {
    let cols = size.cols as usize;
    let rows = size.rows as usize;
    let width = if cols >= 6 { (cols / 2 - 1) / 2 } else { 0 };
    let height = if rows >= 5 { (rows - 3) / 2 } else { 0 };
    (width, height)
}

/// A maze being played.
#[derive(Discard)]
struct Game {
    maze: Maze,
    graph: { g: Graph<(), u64> | g.node_count() == maze.width() * maze.height() },
    /// The square you're on, by number.
    you: { v: usize | v < maze.width() * maze.height() },
    /// How many steps you've taken, and how long they took.
    steps: u64,
    time: u64,
    /// What the last search found, shown until you take a step.
    found: Option<{ f: Found | f.squares == maze.width() * maze.height() }>,
}

impl Game {
    /// Plays this maze until you're out, or a key says to stop: `true` for
    /// another maze, `false` to stop.
    fn play(
        &mut self,
        out: &mut Stdout,
        raw: &mut Raw<'_>,
        clock: Clock,
        agent: &mut Option<Actor>,
        rng: &mut Rng,
    ) -> Result<bool, Error> {
        loop {
            let lit = draw::lights(&self.maze, self.found.as_ref(), 0, 0, true);
            let mut line = String::new();
            line.put(&f"Steps {self.steps}, time {self.time}.").unwrap();
            if let Some(f) = &self.found {
                line.put(
                    &f"  From here, {about(f.kind)}: {f.steps} step{plural(f.steps == 1)}, taking {f.time}.",
                ).unwrap();
            }
            self.show(out, &lit, self.you, line.as_str(), HELP)?;
            match keys::read(raw, clock)? {
                Key::Go(d) => {
                    let (x, y) = self.maze.place(self.you);
                    if let Some((x, y)) = self.maze.step(x, y, d) {
                        self.you = self.maze.number(x, y);
                        self.steps = saturating_add(self.steps, 1);
                        self.time = saturating_add(self.time, self.maze.cost(x, y));
                        self.found = None;
                        if self.you == self.maze.exit() {
                            return self.out(out, raw, clock);
                        }
                    }
                },
                Key::Fewest => {
                    if !self.search(out, raw, clock, Kind::Fewest)? {
                        return Ok(false);
                    }
                },
                Key::Quickest => {
                    if !self.search(out, raw, clock, Kind::Quickest)? {
                        return Ok(false);
                    }
                },
                Key::Agent => {
                    if agent.is_none() {
                        *agent = self.learn(out, raw, clock)?;
                    }
                    let Some(actor) = agent else { return Ok(false) };
                    if !self.agent(out, raw, clock, actor, rng)? {
                        return Ok(false);
                    }
                },
                Key::New => return Ok(true),
                Key::Quit => return Ok(false),
                Key::Other => {},
            }
        }
    }

    /// Searches from where you are for the way `kind` says, showing it
    /// spread out a frame at a time until it reaches the way out, then the
    /// way it found, until you take a step: `false` if a key said to stop.
    /// A key stops the spreading.
    fn search(
        &mut self,
        out: &mut Stdout,
        raw: &mut Raw<'_>,
        clock: Clock,
        kind: Kind,
    ) -> Result<bool, Error> {
        let found = search::search(&self.maze, &self.graph, self.you, kind);
        // How far the way out is: the search is done when it gets there.
        let top = found.far[self.maze.exit()].unwrap_or(0);
        // The squares it reached in the last `band` are its edge.
        let band = top / 32 + 1;
        let line = String::of(&f"Searching for {about(found.kind)}...");
        let start = clock.now();
        let mut go_on = true;
        let mut k: u64 = 1;
        while k <= FRAMES {
            let upto = match checked_mul(top, k) {
                Some(t) => t / FRAMES,
                None => top,
            };
            let since = if upto > band { upto - band } else { 0 };
            let lit = draw::lights(&self.maze, Some(&found), upto, since, false);
            self.show(out, &lit, self.you, line.as_str(), HELP)?;
            if raw.wait(start.add(Duration::from_millis(k * FRAME_MS)))? {
                go_on = keys::read(raw, clock)? != Key::Quit;
                break;
            }
            k = k + 1;
        }
        self.found = Some(found);
        Ok(go_on)
    }

    /// Teaches the agent, saying how far it's got: its actor, or `None`
    /// if a key said to stop.
    fn learn(
        &mut self,
        out: &mut Stdout,
        raw: &mut Raw<'_>,
        clock: Clock,
    ) -> Result<Option<Actor>, Error> with {alloc, panic} {
        let lit = draw::lights(&self.maze, None, 0, 0, false);
        let mut learner = Learner::new(Rng::new(1));
        for lesson in 0..learn::LESSONS {
            if lesson % 50 == 0 {
                let line = String::of(
                    &f"The agent is learning to walk mazes it hasn't seen: lesson {lesson} of {learn::LESSONS}.",
                );
                self.show(out, &lit, self.you, line.as_str(), "q: quit")?;
                if raw.wait(clock.now())? && keys::read(raw, clock)? == Key::Quit {
                    return Ok(None);
                }
            }
            learner.update();
        }
        Ok(Some(learner.into_actor()))
    }

    /// The agent walks from where you are, a frame at a time, until it's
    /// out, or has walked too long; then shows its way until a key:
    /// `false` if that key said to stop.
    fn agent(
        &mut self,
        out: &mut Stdout,
        raw: &mut Raw<'_>,
        clock: Clock,
        actor: &mut Actor,
        rng: &mut Rng,
    ) -> Result<bool, Error> with {alloc, panic} {
        let (walk, way) = agent::walk(actor, self.maze.copy(), self.you, rng);
        // Several steps a frame, for a long walk, so it takes a few seconds
        // at most.
        let per = way.len() / 150 + 1;
        let line = String::from("The agent walks, seeing only the squares around it...");
        let start = clock.now();
        let mut shown: usize = 0;
        let mut frame: u64 = 1;
        while shown < way.len() {
            shown = if way.len() - shown > per { shown + per } else { way.len() };
            let (lit, at) = self.trail(&way, shown);
            self.show(out, &lit, at, line.as_str(), HELP)?;
            // A walk has no more frames than 151, but the checker can't
            // count them.
            let ms = if frame < 10_000 { frame * FRAME_MS } else { 300_000 };
            if raw.wait(start.add(Duration::from_millis(ms)))? {
                if keys::read(raw, clock)? == Key::Quit {
                    return Ok(false);
                }
                break;
            }
            frame = saturating_add(frame, 1);
        }
        let (lit, at) = self.trail(&way, way.len());
        let best = search::search(&self.maze, &self.graph, self.you, Kind::Quickest);
        let mut line = String::new();
        if walk.out() {
            line.put(
                &f"The agent got out in {walk.steps} step{plural(walk.steps == 1)}, taking {walk.time}; ",
            ).unwrap();
        } else {
            line.put(&f"The agent didn't get out in {walk.steps} steps; ").unwrap();
        }
        line.put(&f"the quickest way from here takes {best.time}.").unwrap();
        self.show(out, &lit, at, line.as_str(), "q: quit   any other key: back to your walk")?;
        Ok(keys::read(raw, clock)? != Key::Quit)
    }

    /// The squares lit for the first `k` squares of `way`, and the last of
    /// them, where the agent's got to: where you are, if none.
    fn trail(
        &self,
        way: &List<usize>,
        k: usize,
    ) -> (
        { l: List<Lit> | l.len() == self.maze.width() * self.maze.height() },
        { v: usize | v < self.maze.width() * self.maze.height() },
    ) with alloc {
        let n = self.maze.squares();
        let mut lit = draw::lights(&self.maze, None, 0, 0, false);
        let mut at: { v: usize | v < n } = self.you;
        for i in 0..way.len() {
            let v = way[i];
            if i < k && v < n {
                lit.set(v, Lit::Seen);
                at = v;
            }
        }
        (lit, at)
    }

    /// You're out: says how quick that was, against the quickest way,
    /// which it shows, and waits for a key: `true` for another maze,
    /// `false` to stop.
    fn out(&mut self, out: &mut Stdout, raw: &mut Raw<'_>, clock: Clock) -> Result<bool, Error> {
        let best = search::search(&self.maze, &self.graph, self.maze.start(), Kind::Quickest);
        let lit = draw::lights(&self.maze, Some(&best), 0, 0, true);
        let mut line = String::new();
        line.put(
            &f"Out, in {self.steps} step{plural(self.steps == 1)}, taking {self.time}. ",
        ).unwrap();
        if self.time <= best.time {
            line.push_str("That's as quick as it gets!");
        } else {
            line.put(
                &f"The quickest way takes {best.time}, in {best.steps} step{plural(best.steps == 1)}.",
            ).unwrap();
        }
        self.show(out, &lit, self.you, line.as_str(), "q: quit   any other key: another maze")?;
        Ok(keys::read(raw, clock)? != Key::Quit)
    }

    /// Draws the maze lit as `lit` says, with you, or the agent, on square
    /// `at`, and the lines `status` and `help` under it.
    fn show(
        &self,
        out: &mut Stdout,
        lit: &{ l: List<Lit> | l.len() == self.maze.width() * self.maze.height() },
        at: { v: usize | v < self.maze.width() * self.maze.height() },
        status: &str,
        help: &str,
    ) -> Result<(), Error> {
        // To the top left corner, and draw over what's there.
        let mut s = String::from("\u{1b}[H");
        draw::picture(&mut s, &self.maze, lit, at, true);
        s.push_str(status);
        // Clear the rest of each line.
        s.push_str("\u{1b}[K\n");
        s.push_str(help);
        s.push_str("\u{1b}[K");
        out.put(s.as_str())?;
        out.flush()
    }
}

/// What the way a search of `kind` looks for is called.
fn about(kind: Kind) -> &'static str {
    match kind {
        Kind::Fewest => "the fewest steps",
        Kind::Quickest => "the quickest way",
    }
}
