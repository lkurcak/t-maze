//! Teaching the agent to walk mazes, by trial and error: an actor-critic
//! (A2C, Mnih et al. 2016) with generalized advantage estimation (GAE,
//! Schulman et al. 2015). The actor is a policy: from what the agent sees,
//! a chance for each way it can step. The critic guesses how long the rest
//! of the walk will take from there. Each step costs the time it takes,
//! so the quicker the way out, the better.
//!
//! The agent walks `WALKS` mazes at once, each a new one of a random size
//! once it's out, or once it has taken `LIMIT` steps for each square. After
//! `ROLL` steps of each, the critic's guesses say which steps went better
//! than expected, which the actor then makes likelier, and the critic
//! learns from what each walk took. Both learn by Adam.
//!
//! Every number is an `f32`, and every sum in order, so a run from a seed
//! is the same to the bit on every machine.

use alloc::list::List;
use core::num::saturating_add;
use matrix::Matrix;
use nn::Layer;
use nn::loss::{policy_gradient, squared_error};
use nn::optim::Adam;
use rand::Rng;

use crate::agent::{self, FEATURES, Net, Walk, draw, forbid, seen};
use crate::maze::Maze;

/// How many lessons the agent has, unless it's told otherwise.
pub const LESSONS: u64 = 3000;

/// How many mazes it walks at once.
const WALKS: usize = 16;

/// How many steps of each it takes between lessons.
const ROLL: usize = 32;

/// How much less a cost a step later counts for, each step: a cost 140
/// steps away counts half.
const GAMMA: f32 = 0.995;

/// How far GAE looks ahead: how much of the next step's surprise a step's
/// advantage takes on, besides its own.
const LAMBDA: f32 = 0.97;

/// How big a step Adam takes, for the actor and for the critic.
const ACTOR_RATE: f32 = 0.0003;
const CRITIC_RATE: f32 = 0.001;

/// How much the actor is asked to keep its chances spread out: the weight
/// of their entropy.
const ENTROPY: f32 = 0.01;

/// What a step costs, for each unit of the time it takes: 1 onto a square
/// that isn't mud, 4 onto mud.
const COST: f32 = 0.1;

/// The widest maze it learns on, and the highest; the narrowest is 2 each
/// way.
const WIDEST: usize = 20;
const HIGHEST: usize = 12;

/// How many steps it may take for each square of a maze it's learning on
/// before it stops and starts another.
const LIMIT: u64 = 4;

/// An agent learning: its networks, Adam for each, and the walks it's on.
#[derive(Discard)]
pub struct Learner {
    actor: { n: Net | n.inputs() == FEATURES && n.outputs() == 4 },
    critic: { n: Net | n.inputs() == FEATURES && n.outputs() == 1 },
    adam_actor: Adam<f32>,
    adam_critic: Adam<f32>,
    walks: { w: List<Walk> | w.len() == WALKS },
    rng: Rng,
    /// How many steps it's taken, how many walks it has finished, and of
    /// those, how many got out.
    pub steps: u64,
    pub walked: u64,
    pub out: u64,
}

impl Learner {
    /// An agent that hasn't learned anything, its weights and its mazes
    /// drawn from `rng`.
    pub fn new(mut rng: Rng) -> Learner with {alloc, panic} {
        let actor = agent::net(4, &mut rng);
        let critic = agent::net(1, &mut rng);
        let mut walks = List::new();
        for _ in 0..WALKS {
            walks.push(Walk::new(maze(&mut rng)));
        }
        if walks.len() != WALKS {
            panic("another number of walks");
        }
        Learner {
            actor,
            critic,
            adam_actor: Adam::new(ACTOR_RATE),
            adam_critic: Adam::new(CRITIC_RATE),
            walks,
            rng,
            steps: 0,
            walked: 0,
            out: 0,
        }
    }

    /// The actor: the chance of each way to step, from what it sees.
    pub fn actor(&mut self) -> &mut { n: Net | n.inputs() == FEATURES && n.outputs() == 4 } {
        &mut self.actor
    }

    /// The actor, once it's done learning.
    pub fn into_actor(self) -> { n: Net | n.inputs() == FEATURES && n.outputs() == 4 } {
        self.actor
    }

    /// `ROLL` steps of each walk, then a lesson from them.
    pub fn update(&mut self) with {alloc, panic} {
        let rows = ROLL * WALKS;
        let mut views = Matrix::zeros(rows, FEATURES);
        let mut can = List::filled(rows * 4, false);
        let mut ways = List::filled(rows, 0u8);
        let mut costs = List::filled(rows, 0.0f32);
        // Whether the walk ended after the step: it got out, or ran out
        // of steps; and the value of where it ended, 0 if it's out, the
        // critic's guess where it stopped if not.
        let mut ended = List::filled(rows, false);
        let mut after = List::filled(rows, 0.0f32);
        for t in 0..ROLL {
            let x = seen(self.walks.as_slice());
            for i in 0..WALKS {
                views.row_mut(t * WALKS + i).copy_from_slice(x.row(i));
            }
            if x.cols() != self.actor.inputs() {
                panic("a network for another view");
            }
            let mut z: { z: Matrix<f32> | z.rows() == WALKS && z.cols() == 4 } = self.actor.forward(
                x,
            );
            for i in 0..WALKS {
                let r = t * WALKS + i;
                forbid(&mut z, i, &self.walks[i]);
                for d in 0..4 {
                    can[r * 4 + d] = self.walks[i].can(d);
                }
                let d = draw(&z, i, &mut self.rng);
                ways[r] = d as u8;
                let (time, end) = self.go(i, d);
                costs[r] = -(COST * f32::nearest(time));
                if let Some(value) = end {
                    ended[r] = true;
                    after[r] = value;
                }
            }
        }
        // What the critic guesses of where each walk is now, then of each
        // step's view: the last batch it's given, so its lesson is from
        // these.
        let x = seen(self.walks.as_slice());
        let last = self.guess(x);
        let values = self.guess(views.copy());
        let mut advantages = List::filled(rows, 0.0f32);
        let mut returns = Matrix::zeros(rows, 1);
        for i in 0..WALKS {
            let mut gae: f32 = 0.0;
            let mut t = ROLL;
            while t > 0 invariant t <= ROLL {
                t = t - 1;
                let r = t * WALKS + i;
                let next = if ended[r] {
                    after[r]
                } else if t + 1 == ROLL {
                    last.get(i, 0)
                } else {
                    values.get(r + WALKS, 0)
                };
                let delta = costs[r] + GAMMA * next - values.get(r, 0);
                gae = if ended[r] { delta } else { delta + GAMMA * LAMBDA * gae };
                advantages[r] = gae;
                returns.set(r, 0, gae + values.get(r, 0));
            }
        }
        let (_, dv) = squared_error(&values, &returns);
        self.critic.learn(dv);
        self.adam_critic.step(&mut self.critic);
        if views.cols() != self.actor.inputs() {
            panic("a network for another view");
        }
        let mut z = self.actor.forward(views);
        for r in 0..rows {
            let zr = z.row_mut(r);
            for d in 0..4 {
                if !can[r * 4 + d] {
                    zr[d] = -f32::infinity();
                }
            }
        }
        let (_, dz) = policy_gradient(&z, ways.as_slice(), advantages.as_slice(), ENTROPY);
        self.actor.learn(dz);
        self.adam_actor.step(&mut self.actor);
    }

    /// Walk `i` takes a step the way `d`, which it can: how long it took,
    /// and if the walk ended, the value of where it ended, 0 if it's out,
    /// the critic's guess if it ran out of steps. An ended walk is followed
    /// by one of a new maze.
    fn go(&mut self, i: { i: usize | i < WALKS }, d: { d: usize | d < 4 }) -> (u64, Option<f32>)
    with {alloc, panic}
    {
        let Some(time) = self.walks[i].go(d) else { panic("a step through a wall") };
        self.steps = saturating_add(self.steps, 1);
        let walk = &self.walks[i];
        let end = if walk.out() {
            self.out = saturating_add(self.out, 1);
            Some(0.0)
        } else if walk.steps / LIMIT >= walk.maze.squares() as u64 {
            Some(self.value(i))
        } else {
            None
        };
        if end.is_some() {
            self.walked = saturating_add(self.walked, 1);
            let next = Walk::new(maze(&mut self.rng));
            self.walks.set(i, next);
        }
        (time, end)
    }

    /// The critic's guesses of `views`, a row each.
    fn guess(
        &mut self,
        views: { x: Matrix<f32> | x.cols() == FEATURES },
    ) -> { v: Matrix<f32> | v.rows() == views.rows() && v.cols() == 1 } with {alloc, panic} {
        if views.cols() != self.critic.inputs() {
            panic("a network for another view");
        }
        self.critic.forward(views)
    }

    /// The critic's guess of where walk `i` is.
    fn value(&mut self, i: { i: usize | i < WALKS }) -> f32 with {alloc, panic} {
        let mut x = Matrix::zeros(1, FEATURES);
        self.walks[i].see(x.row_mut(0));
        self.guess(x).get(0, 0)
    }
}

/// A maze to learn on, from 2 to `WIDEST` squares wide and 2 to `HIGHEST`
/// high, each size as likely.
fn maze(rng: &mut Rng) -> Maze with {alloc, panic} {
    let w = 2 + rng.below(WIDEST - 1);
    let h = 2 + rng.below(HIGHEST - 1);
    match Maze::new(rng, w, h, crate::LOOPS) {
        Some(m) => m,
        None => panic("a maze too big to make"),
    }
}

/// A lesson in the interpreter, which checks as it goes what the checker
/// proved; and the agent's steps are the walks', which stay in the mazes.
#[allow(implicit_panics)]
#[test]
fn a_lesson() {
    let mut learner = Learner::new(Rng::new(1));
    learner.update();
    assert_eq(&learner.steps, &((ROLL * WALKS) as u64));
}
