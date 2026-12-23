//! Non-locational redstone wire: a behavioral port of Alternate Current's wire
//! algorithm (MIT, Space Walker: <https://github.com/SpaceWalkerRS/alternate-current>).
//!
//! Vanilla updates wire power recursively: every wire recalculates its own
//! power in isolation, so a grid of wires can change power half a dozen times
//! before settling, and each intermediate change emits a full round of block
//! updates. This evaluator instead:
//!
//! 1. collects the connected wire network around the changed wire,
//! 2. computes the power each wire receives from non-wire components once,
//! 3. spreads power through the network from the sources (highest first),
//! 4. writes each wire's final power exactly once, and
//! 5. emits block updates in an order derived from the direction of power
//!    flow rather than from world position (fixing MC-11193).
//!
//! Unlike AC this port does not keep its node cache across updates: each pass
//! rebuilds the network from the world, which avoids stale-cache invalidation
//! entirely. The observable algorithm (final powers, deterministic update
//! order, minimal writes) is the same. Selected by
//! `HORIZON_REDSTONE_NONLOCATIONAL=1`; the vanilla evaluator stays the default.
use super::*;
use crate::level::orientation::Orientation;
use std::cell::RefCell;
use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap, HashSet, VecDeque};
use std::sync::OnceLock;

const POWER_MIN: i32 = 0;
const POWER_MAX: i32 = 15;
const POWER_STEP: i32 = 1;

// Direction indices in AC's order: the four horizontals clockwise, then down
// and up. `(i + 1) & 3` is a right turn, `i ^ 2` the opposite horizontal.
const WEST: usize = 0;
const NORTH: usize = 1;
const EAST: usize = 2;
const SOUTH: usize = 3;
const DOWN: usize = 4;
const UP: usize = 5;
const HORIZONTAL_DIRS: [usize; 4] = [WEST, NORTH, EAST, SOUTH];

fn direction(index: usize) -> Direction {
    match index {
        WEST => Direction::West,
        NORTH => Direction::North,
        EAST => Direction::East,
        SOUTH => Direction::South,
        DOWN => Direction::Down,
        _ => Direction::Up,
    }
}

fn opposite(index: usize) -> usize {
    index ^ (0b10 >> (index >> 2))
}

fn index_of(dir: Direction) -> usize {
    match dir {
        Direction::West => WEST,
        Direction::North => NORTH,
        Direction::East => EAST,
        Direction::South => SOUTH,
        Direction::Down => DOWN,
        Direction::Up => UP,
    }
}

/// `WireHandler.FLOW_IN_TO_FLOW_OUT`: a 4-bit mask of incoming directions to a
/// single outgoing direction, or -1 when ambiguous.
const FLOW_IN_TO_FLOW_OUT: [i32; 16] = [
    -1,          // 0b0000: -
    WEST as i32, // 0b0001: west
    NORTH as i32,
    NORTH as i32, // west/north
    EAST as i32,
    -1, // west/east
    EAST as i32,
    NORTH as i32, // west/north/east
    SOUTH as i32,
    WEST as i32,
    -1, // north/south
    WEST as i32,
    SOUTH as i32,
    SOUTH as i32,
    EAST as i32,
    -1, // all
];

/// Whether the non-locational evaluator is enabled, read once.
pub(super) fn enabled() -> bool {
    static ENABLED: OnceLock<bool> = OnceLock::new();
    *ENABLED.get_or_init(|| {
        std::env::var_os("HORIZON_REDSTONE_NONLOCATIONAL")
            .is_some_and(|value| matches!(value.to_str(), Some("1" | "true" | "yes" | "on")))
    })
}

/// The world queries a network pass needs. `Sim` backs the real one and the
/// tests use a small in-memory grid.
trait WireWorld {
    fn is_wire(&self, pos: BlockPos) -> bool;
    fn is_conductor(&self, pos: BlockPos) -> bool;
    /// Power the wire at `pos` receives from non-wire components.
    fn external_power(&self, pos: BlockPos) -> i32;
    /// The power of the wire at `pos`, or `None` when it is not a wire.
    fn wire_power(&self, pos: BlockPos) -> Option<i32>;
}

/// Per-wire scratch data of one network pass.
#[derive(Default)]
struct WireData {
    /// Power the wire should end up with.
    power: i32,
    /// 4-bit mask of directions power came from.
    flow_in: u8,
    /// 4-bit mask of directions with wire connections.
    connections: u8,
}

/// One non-locational network pass. Reused across calls from a thread-local
/// pool so steady-state updates do not allocate.
#[derive(Default)]
struct Pass {
    wires: Vec<BlockPos>,
    data: HashMap<BlockPos, WireData>,
    /// Propagation heap of `(power, insertion sequence)`; the sequence makes
    /// equal powers FIFO, like AC's priority queue.
    heap: BinaryHeap<(i32, Reverse<usize>)>,
    order: Vec<BlockPos>,
    changed: Vec<(i32, usize)>,
    updated: HashSet<BlockPos>,
    seeds: Vec<BlockPos>,
}

thread_local! {
    static PASSES: RefCell<Vec<Pass>> = const { RefCell::new(Vec::new()) };
}

struct PassLease(Option<Pass>);

impl PassLease {
    fn take() -> Self {
        Self(Some(
            PASSES
                .try_with(|pool| pool.borrow_mut().pop())
                .ok()
                .flatten()
                .unwrap_or_default(),
        ))
    }
}

impl Drop for PassLease {
    fn drop(&mut self) {
        if let Some(mut pass) = self.0.take() {
            pass.clear();
            let _ = PASSES.try_with(|pool| pool.borrow_mut().push(pass));
        }
    }
}

/// AC's `UpdateOrder.HORIZONTAL_FIRST_OUTWARD.forEachNeighbor`: direct
/// neighbors, then diagonals, then far neighbors, each group ordered
/// `{front, back, right, left, down, up}` relative to the flow direction.
fn for_each_neighbor(pos: BlockPos, forward: usize, mut action: impl FnMut(BlockPos)) {
    let rightward = (forward + 1) & 3;
    let backward = (forward + 2) & 3;
    let leftward = (forward + 3) & 3;
    let step = |p: BlockPos, index: usize| rel(p, direction(index));

    let front = step(pos, forward);
    let right = step(pos, rightward);
    let back = step(pos, backward);
    let left = step(pos, leftward);
    let below = step(pos, DOWN);
    let above = step(pos, UP);

    for p in [front, back, right, left, below, above] {
        action(p);
    }
    for p in [
        step(front, rightward),
        step(back, leftward),
        step(front, leftward),
        step(back, rightward),
        step(front, DOWN),
        step(back, UP),
        step(front, UP),
        step(back, DOWN),
        step(right, DOWN),
        step(left, UP),
        step(right, UP),
        step(left, DOWN),
    ] {
        action(p);
    }
    for p in [
        step(front, forward),
        step(back, backward),
        step(right, rightward),
        step(left, leftward),
        step(below, DOWN),
        step(above, UP),
    ] {
        action(p);
    }
}

impl Pass {
    fn clear(&mut self) {
        self.wires.clear();
        self.data.clear();
        self.heap.clear();
        self.order.clear();
        self.changed.clear();
        self.updated.clear();
        self.seeds.clear();
    }

    /// Wires that can exchange power with `pos`: the exact receiving set when
    /// `pos` holds a wire, and an over-approximation of the wires it was
    /// powering when it does not (a removed wire).
    fn seed<W: WireWorld>(&mut self, world: &W, pos: BlockPos) {
        self.seeds.clear();
        if world.is_wire(pos) {
            self.seeds.push(pos);
            return;
        }
        for index in HORIZONTAL_DIRS {
            let neighbor = rel(pos, direction(index));
            for candidate in [neighbor, above(neighbor), below(neighbor)] {
                if world.is_wire(candidate) {
                    self.seeds.push(candidate);
                }
            }
        }
    }

    /// Collect the connected wire network around the seeds. Two wires belong
    /// to the same network if either can receive power from the other; this
    /// walks the union of both directed relations.
    fn collect<W: WireWorld>(&mut self, world: &W) {
        let mut queue = VecDeque::new();
        for &seed in &self.seeds {
            if self.data.contains_key(&seed) {
                continue;
            }
            self.data.insert(seed, WireData::default());
            self.wires.push(seed);
            queue.push_back(seed);
        }
        while let Some(pos) = queue.pop_front() {
            let above_is_conductor = world.is_conductor(above(pos));
            let mut connections = 0u8;
            for index in HORIZONTAL_DIRS {
                let neighbor = rel(pos, direction(index));
                let neighbor_is_conductor = world.is_conductor(neighbor);
                let mut candidates = [None; 3];
                if world.is_wire(neighbor) {
                    candidates[0] = Some(neighbor);
                }
                if !above_is_conductor {
                    let candidate = above(neighbor);
                    if world.is_wire(candidate) {
                        candidates[1] = Some(candidate);
                    }
                }
                if !neighbor_is_conductor {
                    let candidate = below(neighbor);
                    if world.is_wire(candidate) {
                        candidates[2] = Some(candidate);
                    }
                }
                for candidate in candidates.into_iter().flatten() {
                    connections |= 1 << index;
                    if !self.data.contains_key(&candidate) {
                        self.data.insert(candidate, WireData::default());
                        self.wires.push(candidate);
                        queue.push_back(candidate);
                    }
                }
            }
            if let Some(entry) = self.data.get_mut(&pos) {
                entry.connections = connections;
            }
        }
    }

    /// Find the external power of every wire and seed the propagation heap.
    fn initialize<W: WireWorld>(&mut self, world: &W) {
        for index in 0..self.wires.len() {
            let pos = self.wires[index];
            let external = world.external_power(pos);
            let entry = self.data.get_mut(&pos).expect("collected wire");
            entry.power = external;
            if external > POWER_MIN {
                self.order.push(pos);
                self.heap.push((external, Reverse(self.order.len() - 1)));
            }
        }
    }

    /// Spread power through the network. `power[y] = max(external[y],
    /// max power[x] - 1)` over wires `x` that can power `y`, highest power
    /// first so every wire settles at most once per increase.
    fn propagate<W: WireWorld>(&mut self, world: &W) {
        while let Some((power, Reverse(sequence))) = self.heap.pop() {
            let pos = self.order[sequence];
            if power < self.data[&pos].power {
                continue; // stale heap entry
            }
            let above_is_conductor = world.is_conductor(above(pos));
            let below_is_conductor = world.is_conductor(below(pos));
            for index in HORIZONTAL_DIRS {
                let neighbor = rel(pos, direction(index));
                let neighbor_is_conductor = world.is_conductor(neighbor);
                let mut targets = [None; 3];
                if world.is_wire(neighbor) {
                    targets[0] = Some(neighbor);
                }
                if !above_is_conductor {
                    let candidate = above(neighbor);
                    if world.is_wire(candidate) {
                        targets[1] = Some(candidate);
                    }
                }
                if below_is_conductor && !neighbor_is_conductor {
                    let candidate = below(neighbor);
                    if world.is_wire(candidate) {
                        targets[2] = Some(candidate);
                    }
                }
                for target in targets.into_iter().flatten() {
                    let offer = (power - POWER_STEP).max(POWER_MIN);
                    let from = opposite(index);
                    let entry = self.data.get_mut(&target).expect("network wire");
                    if offer > entry.power {
                        entry.power = offer;
                        entry.flow_in = 1 << from;
                        self.order.push(target);
                        self.heap.push((offer, Reverse(self.order.len() - 1)));
                    } else if offer == entry.power {
                        entry.flow_in |= 1 << from;
                    }
                }
            }
        }
    }

    /// Wires whose final power differs from the world, highest power first.
    fn find_changes<W: WireWorld>(&mut self, world: &W) {
        for index in 0..self.wires.len() {
            let pos = self.wires[index];
            let Some(current) = world.wire_power(pos) else {
                continue;
            };
            let target = self.data[&pos].power.clamp(POWER_MIN, POWER_MAX);
            if target != current {
                self.changed.push((target, index));
            }
        }
        self.changed
            .sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
    }

    fn compute<W: WireWorld>(&mut self, world: &W) {
        self.collect(world);
        self.initialize(world);
        self.propagate(world);
        self.find_changes(world);
    }

    /// Write the new powers once per wire and emit block updates in flow order.
    fn apply<L: LevelAccess + ?Sized>(
        &mut self,
        sim: &mut Sim<'_, L>,
        orientation: Option<Orientation>,
    ) {
        let wire = sim.b.named.redstone_wire;
        let backup = orientation.map_or(WEST, |orientation| {
            let dir = if axis_of(orientation.front()) == Axis::Y {
                orientation.up()
            } else {
                orientation.front()
            };
            index_of(dir)
        });
        for change in 0..self.changed.len() {
            let (target, index) = self.changed[change];
            let pos = self.wires[index];
            let state = sim.state(pos);
            if !sim.b.is_block(state, wire) {
                continue;
            }
            let next = sim.b.table.set_int(state, sim.b.props.power, target);
            if !sim.set_block(pos, next, 2) {
                continue;
            }
            let entry = &self.data[&pos];
            let mut flow = FLOW_IN_TO_FLOW_OUT[entry.flow_in as usize];
            if flow < 0 {
                flow = FLOW_IN_TO_FLOW_OUT[entry.connections as usize];
            }
            if flow < 0 {
                flow = backup as i32;
            }
            self.queue_neighbors(sim, pos, flow as usize);
        }
    }

    /// AC's `queueNeighbors`: block updates to the 24 surrounding positions,
    /// skipping wires and air, deduplicated across the pass.
    fn queue_neighbors<L: LevelAccess + ?Sized>(
        &mut self,
        sim: &mut Sim<'_, L>,
        pos: BlockPos,
        forward: usize,
    ) {
        let wire = sim.b.named.redstone_wire;
        for_each_neighbor(pos, forward, |neighbor| {
            let state = sim.state(neighbor);
            if sim.b.is_block(state, wire) || sim.b.is_air(state) {
                return;
            }
            if self.updated.insert(neighbor) {
                sim.neighbor_changed_at(neighbor, wire);
            }
        });
    }

    fn run<L: LevelAccess + ?Sized>(
        &mut self,
        sim: &mut Sim<'_, L>,
        pos: BlockPos,
        orientation: Option<Orientation>,
    ) {
        {
            let world = SimWorld(&*sim);
            self.seed(&world, pos);
            if self.seeds.is_empty() {
                return;
            }
            self.compute(&world);
        }
        if self.changed.is_empty() {
            return;
        }
        self.apply(sim, orientation);
    }
}

/// `Sim` as a [`WireWorld`] for the network pass.
struct SimWorld<'a, 'b, L: LevelAccess + ?Sized>(&'a Sim<'b, L>);

impl<L: LevelAccess + ?Sized> WireWorld for SimWorld<'_, '_, L> {
    fn is_wire(&self, pos: BlockPos) -> bool {
        let sim = self.0;
        sim.b.is_block(sim.state(pos), sim.b.named.redstone_wire)
    }

    fn is_conductor(&self, pos: BlockPos) -> bool {
        let sim = self.0;
        sim.is_redstone_conductor(sim.state(pos), pos)
    }

    fn external_power(&self, pos: BlockPos) -> i32 {
        self.0.wire_block_signal(pos)
    }

    fn wire_power(&self, pos: BlockPos) -> Option<i32> {
        let sim = self.0;
        let state = sim.state(pos);
        sim.b
            .is_block(state, sim.b.named.redstone_wire)
            .then(|| sim.b.table.int(state, sim.b.props.power))
    }
}

impl<L: LevelAccess + ?Sized> Sim<'_, L> {
    /// Entry point for the non-locational evaluator, called instead of
    /// `DefaultRedstoneWireEvaluator.updatePowerStrength` when enabled.
    pub(super) fn non_locational_wire_update(
        &mut self,
        pos: BlockPos,
        _state: BlockStateId,
        orientation: Option<Orientation>,
        _update_shape: bool,
    ) {
        let mut lease = PassLease::take();
        let pass = lease.0.as_mut().expect("leased pass");
        pass.run(self, pos, orientation);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Clone, Copy, Debug)]
    enum Cell {
        Wire(i32),
        Stone,
        Source(i32),
    }

    /// A small in-memory world for the network algorithm.
    #[derive(Default)]
    struct Grid(HashMap<BlockPos, Cell>);

    impl Grid {
        fn wire(mut self, pos: BlockPos, power: i32) -> Self {
            self.0.insert(pos, Cell::Wire(power));
            self
        }
        fn stone(mut self, pos: BlockPos) -> Self {
            self.0.insert(pos, Cell::Stone);
            self
        }
        fn source(mut self, pos: BlockPos, power: i32) -> Self {
            self.0.insert(pos, Cell::Source(power));
            self
        }
        fn power(&self, pos: BlockPos) -> i32 {
            match self.0.get(&pos) {
                Some(Cell::Wire(power)) => *power,
                _ => panic!("not a wire: {pos:?}"),
            }
        }
    }

    impl WireWorld for Grid {
        fn is_wire(&self, pos: BlockPos) -> bool {
            matches!(self.0.get(&pos), Some(Cell::Wire(_)))
        }
        fn is_conductor(&self, pos: BlockPos) -> bool {
            matches!(self.0.get(&pos), Some(Cell::Stone))
        }
        fn external_power(&self, pos: BlockPos) -> i32 {
            Direction::ALL
                .iter()
                .filter_map(|&dir| match self.0.get(&rel(pos, dir)) {
                    Some(Cell::Source(power)) => Some(*power),
                    _ => None,
                })
                .max()
                .unwrap_or(0)
        }
        fn wire_power(&self, pos: BlockPos) -> Option<i32> {
            match self.0.get(&pos) {
                Some(Cell::Wire(power)) => Some(*power),
                _ => None,
            }
        }
    }

    fn run(world: &Grid, pos: BlockPos) -> Pass {
        let mut pass = Pass::default();
        pass.seed(world, pos);
        pass.compute(world);
        pass
    }

    #[test]
    fn a_chain_loses_one_power_per_wire() {
        let mut world = Grid::default();
        for x in 0..5 {
            world = world.wire(BlockPos::new(x, 0, 0), 0);
        }
        world = world.source(BlockPos::new(-1, 0, 0), 15);
        let pass = run(&world, BlockPos::new(0, 0, 0));
        for (x, expected) in [15, 14, 13, 12, 11].into_iter().enumerate() {
            assert_eq!(
                pass.data[&BlockPos::new(x as i32, 0, 0)].power,
                expected,
                "wire {x}"
            );
        }
    }

    #[test]
    fn two_sources_meet_at_the_stronger_power() {
        let mut world = Grid::default();
        for x in 0..5 {
            world = world.wire(BlockPos::new(x, 0, 0), 0);
        }
        world = world
            .source(BlockPos::new(-1, 0, 0), 15)
            .source(BlockPos::new(5, 0, 0), 15);
        let pass = run(&world, BlockPos::new(2, 0, 0));
        let powers: Vec<_> = (0..5)
            .map(|x| pass.data[&BlockPos::new(x, 0, 0)].power)
            .collect();
        assert_eq!(powers, [15, 14, 13, 14, 15]);
    }

    #[test]
    fn a_wire_powers_the_one_above_a_neighbour_but_not_the_one_below_air() {
        // A at (0,0,0), B at (1,1,0): A powers B through the air beside it.
        let mut world = Grid::default()
            .wire(BlockPos::new(0, 0, 0), 0)
            .wire(BlockPos::new(1, 1, 0), 0)
            .source(BlockPos::new(-1, 0, 0), 15);
        let pass = run(&world, BlockPos::new(0, 0, 0));
        assert_eq!(pass.data[&BlockPos::new(1, 1, 0)].power, 14);
        // The other way round B cannot power A down through air.
        world = Grid::default()
            .wire(BlockPos::new(0, 0, 0), 0)
            .wire(BlockPos::new(1, 1, 0), 0)
            .source(BlockPos::new(2, 1, 0), 15);
        let pass = run(&world, BlockPos::new(1, 1, 0));
        assert_eq!(pass.data[&BlockPos::new(0, 0, 0)].power, 0);
        // With a conductor below B power can flow down as well.
        world = world.stone(BlockPos::new(1, 0, 0));
        let pass = run(&world, BlockPos::new(1, 1, 0));
        assert_eq!(pass.data[&BlockPos::new(0, 0, 0)].power, 14);
    }

    #[test]
    fn a_cycle_without_a_source_decays_to_zero() {
        let world = Grid::default()
            .wire(BlockPos::new(0, 0, 0), 15)
            .wire(BlockPos::new(1, 0, 0), 15);
        let pass = run(&world, BlockPos::new(0, 0, 0));
        assert_eq!(pass.data[&BlockPos::new(0, 0, 0)].power, 0);
        assert_eq!(pass.data[&BlockPos::new(1, 0, 0)].power, 0);
        assert_eq!(pass.changed.len(), 2);
    }

    #[test]
    fn a_single_incoming_direction_flows_that_way() {
        for index in HORIZONTAL_DIRS {
            assert_eq!(FLOW_IN_TO_FLOW_OUT[1 << index], index as i32);
        }
        assert_eq!(FLOW_IN_TO_FLOW_OUT[0], -1);
        assert_eq!(FLOW_IN_TO_FLOW_OUT[0b1111], -1);
    }

    #[test]
    fn opposite_turns_the_direction_around() {
        for index in 0..6 {
            assert_eq!(opposite(opposite(index)), index);
            assert_eq!(direction(opposite(index)), direction(index).opposite());
        }
    }

    #[test]
    fn update_order_visits_each_neighbor_of_a_horizontal_flow_once() {
        let origin = BlockPos::new(8, 64, 8);
        for forward in HORIZONTAL_DIRS {
            let mut visited = Vec::new();
            for_each_neighbor(origin, forward, |pos| visited.push(pos));
            assert_eq!(visited.len(), 24);
            let unique: HashSet<_> = visited.iter().copied().collect();
            assert_eq!(unique.len(), 24, "forward {forward}");
            // Direct neighbors first, in {front, back, right, left, down, up}.
            assert_eq!(
                &visited[..6],
                &[
                    rel(origin, direction(forward)),
                    rel(origin, direction((forward + 2) & 3)),
                    rel(origin, direction((forward + 1) & 3)),
                    rel(origin, direction((forward + 3) & 3)),
                    rel(origin, Direction::Down),
                    rel(origin, Direction::Up),
                ]
            );
        }
    }

    #[test]
    fn update_order_covers_all_direct_neighbors_for_horizontal_flow() {
        let origin = BlockPos::new(8, 64, 8);
        let direct: HashSet<_> = Direction::ALL.map(|d| rel(origin, d)).into();
        // AC only guarantees the direct neighbours first for horizontal flow;
        // a vertical backup flow repeats 'front' as 'below' instead.
        for forward in HORIZONTAL_DIRS {
            let mut visited = HashSet::new();
            for_each_neighbor(origin, forward, |pos| {
                visited.insert(pos);
            });
            assert!(direct.is_subset(&visited), "forward {forward}");
        }
    }
}
