# LOBABMSimulator

LOBABMSimulator is a Julia package for numerical experiments with a continuous
double auction. Agents submit and cancel orders in a shared limit order book.
The simulator matches orders, schedules agent actions and records market activity.

The two main experiments study how information spreads through networks of
zero-intelligence traders and how to generate synthetic order flow with agent
identities for learning individual trading strategies.

## Getting started

Install [Julia](https://julialang.org/downloads/). The checked-in manifest and
Linux CI use **Julia 1.12.4**. If you have multiple Julia installations, check
`julia --version` first. With [Juliaup](https://github.com/JuliaLang/juliaup)
you can install this release with `juliaup add 1.12.4` and
use `julia +1.12.4` in place of `julia` below.

```sh
git clone https://github.com/mateuszwilinski/lob-abm-simulator.git
cd lob-abm-simulator
julia --project=. -e 'using Pkg; Pkg.instantiate()'
julia --project=. -e 'using LOBABMSimulator'
```

Run the remaining commands from the repository root. The project includes the
dependencies for the simulator, experiments, network generator and converters.
For batch scripts that invoke Julia without `--project`, set `JULIA_PROJECT` to
the absolute path of this checkout before submitting the job.

For reproducible runs keep `Manifest.toml`, the Julia
version, CLI arguments and network input together. A seed alone does not ensure
identical output across Julia versions. In particular, sampling agent IDs from
dictionary keys during network book initialization can differ across versions.

## Examples

These examples run for 100 time steps with seed 42. They require no input files
and print a short summary without saving results.

```sh
julia --project=. examples/network_traders.jl
julia --project=. examples/heterogeneous_traders.jl
```

- [Network traders](examples/network_traders.jl) connects four agents in a ring
  and checks total cash and shares across all four accounts.
- [Heterogeneous traders](examples/heterogeneous_traders.jl) runs all five
  non-network strategies and records three book levels per side for each event.

For a single trade, run `julia --project=. examples/direct_settlement.jl`.
It shows how to fund an opening ask, settle a passive credit and cancel
the buyer's remaining bid.

Two more examples print small accounting traces and accept an optional CSV
destination. The first runs the network handler with and without a budget.
The second sets up a heterogeneous population and uses direct settlement.

```sh
julia --project=. examples/unrestricted_network.jl
julia --project=. examples/funded_setup.jl
```

The four original examples build on the same six resting orders. They accept
optional positional arguments for the number of agents per family and the
simulation horizon. The last example always uses two fundamentalists.

```sh
julia --project=. examples/noise_traders.jl
julia --project=. examples/market_makers.jl
julia --project=. examples/market_takers.jl
julia --project=. examples/chart_fundamental.jl
```

## Agents

| Type | Role |
| --- | --- |
| [`NetTrader`](#how-nettraders-share-decisions) | Places random orders with optional funding constraints and can share buy or sell decisions with neighbors. |
| `NoiseTrader` | Submits random limit and market orders and cancels resting orders. |
| `MarketMaker` | Posts and refreshes ladders of quotes on both sides. |
| `MarketTaker` | Splits a large order into a sequence of smaller market orders. |
| `Chartist` | Uses recent mid-price changes to form a price expectation. |
| `Fundamentalist` | Uses the difference between the fundamental value and the mid-price. |

For a custom simulation, build a `Dict{Int, Agent}`, a `Book(symbol, tick_size)`
and an `EventCalendar()`. Pass these and a parameter dictionary to
`run_simulation`, as shown in the examples. Construct a fresh book, queue, agents
and budgets for each independent run. Give each individually funded trader its own
[`Budget`](#funding-and-passive-settlement), even for equal endowments.

The direct API uses integer time bounds (`Int`) with
`1 ≤ initial_time ≤ end_time`. The simulation runs all activations due
through the final timestamp, including replies generated at that time.
The clock finishes at `end_time` even if the queue empties early. Each
midpoint is the last book midpoint at its timestamp. Entries before
`initial_time` and times with a missing quote are NaN. Later activations
stay queued. Calling `run_simulation` again initializes agents again and
does not resume a prior run. The experiment presets retain their existing
horizon restrictions.

### Pending activations

The experiments use an `EventCalendar`. Each push schedules one activation.
The calendar reads `activation_time` and `activation_priority` once on insertion.
Both must be native `Int` values. At the earliest due time the scheduler
selects **one occurrence** and runs its entire handler. A maker renews its
whole ladder in one turn. Scheduled chunks and expiries each take their
own turn. The next selection includes every new reply and sees the live book.

1. Priority zero is reserved for immediate updates. Settle executions in
   emission order, including across requests in a handler. Ranks never delay
   these credits.
2. Among decisions, the lowest recipient type rank goes first. All types
   default to zero. A negative rank acts earlier, a positive rank later.
3. Within that rank, lower numeric priority wins. Ordinary actions including
   expiry use 1, network followers use 2. Custom priorities retain their value.
4. Choose uniformly among remaining tied occurrences, or choose the earliest
   scheduled one in FIFO mode. Two messages for one trader give it two
   chances. Neither agent ID nor the layout of future work breaks ties.

An expiry can therefore find an already filled order and do nothing.
Price and arrival priority within the order book are unchanged.

#### Configuring simultaneous decisions

Both experiment drivers accept an optional scheduler table via `--config`.
Place it after top-level scalar fields and outside the `[[groups]]` entries.
This example gives makers the first turn and takers the last.

```toml
[scheduler]
tie_break = "random"
tie_seed = 42

[scheduler.agent_priority]
MarketMaker = -1
MarketTaker = 1
```

Only the six built-in [agent types](#agents) are configurable. Ranks are
native integers and apply to every parameter group of that type. Direct
custom agent types have rank zero. For a direct calendar call set the same
options in the parameters passed to `run_simulation`, for example

```julia
params["scheduler"] = Dict("tie_break" => "fifo",
                           "agent_priority" => Dict("MarketMaker" => -1, "MarketTaker" => 1))
```

The default `"random"` mode uses a fresh `Random.Xoshiro`. For each genuine
tie, draw one index from `1:k` in relative scheduling order among the k
eligible occurrences. Remove that occurrence while preserving order. FIFO
(`"fifo"`), settlement, singleton selections, peeks and cutoff use no draws.
The seed domain is `0:typemax(Int)`. In `activation-v1`, an omitted tie seed
is the effective simulation seed XOR `0x5343484544554c45` (ASCII "SCHEDULE").
For direct calls without `params["seed"]` the base seed is zero. An explicit
tie seed overrides derivation, including when `--seed` changes. This stream
is separate from model randomness, even for equal explicit seeds.

#### Paired experiments and model-rng-v1

Set the simulation seed with TOML `seed`, `--seed`, or a native nonnegative
`Int` in `params["seed"]` for direct calls. Both queue backends default to 0
for direct calls with no seed. Each setup creates private book generators.
Each simulation creates private generators for its built-in agents. Neither
operation consumes or reseeds Julia's default RNG. A direct run can use

```julia
params["seed"] = 17
result = run_simulation(agents, book, messages, params)
```

For reproducible comparisons, keep the same Julia version, manifest,
population and enumeration, parameters, initial conditions, seed and
fundamental path. Match by **trader ID, action family and attempt number**.
Changing graph, scheduler or funding preserves source clocks and raw innovations.
This includes suppressed orders, failed spread tests and cancellation
attempts with no live orders. A chartist or fundamentalist draws signal and
latent size on every market attempt. A skipped signal creates no order.
The taker plan includes side, chunk delays and sizes, with its next parent
scheduled after the accumulated chunk delays and the independent gap.

A price or trading side can depend on the current book. Fills, realized
sizes, cancellations, budgets, propagation opportunities and cascades can
change. Positive links are visited in input order. Zero weights consume
no trials. Individual cascades across different active graphs are unpaired.
The graph generator and its seed remain separate. Initiation follows agent
dictionary order. Network seeds sample its keys directly. Heterogeneous
seeds sample a filtered vector of eligible IDs in that same order.

On 64-bit Julia each role uses
`Random.Xoshiro(UInt64[0x4c4f4241424d524e, 1, seed, reinterpret(UInt64, id), role])`.
The stable codes in [model_rng.jl](src/model_rng.jl) use the actual trader
ID, except for the initial book, which uses ID 0.

| Role | Draws in order within an attempt |
| --- | --- |
| 1, 2 | Limit and market clocks respectively, from initiation through renewal |
| 3 | Stochastic cancellation clock |
| 4 | Limit marks. NetTrader draws size, price, side. NoiseTrader draws price, size, side. Chartist and Fundamentalist draw signal and size. |
| 5 | Market marks. NetTrader and NoiseTrader draw size and side. Chartist and Fundamentalist draw signal and latent size. |
| 6 | Uniform target from live order keys when available |
| 7, 8 | Network contact trials and transmission delays respectively |
| 9, 10 | Follower limit size and price, or follower market size. Side is inherited. |
| 11 | Legacy queue follower priority. The calendar uses 2. |
| 12 | Maker renewal after deterministic opening |
| 13, 14 | Taker parent clock and order plan respectively |
| 15, 16 | Initial price proposals and owner sampling respectively |

This changes seeded trajectories from 1.3c. The scheduler still uses
`activation-v1`. Low-level strategy calls without an explicit stream bundle
retain their standalone default RNG behavior. Custom agents, callbacks and
injected price samplers control their own randomness. Avoid drawing from
a shared generator in these extensions when pairing experiments.

#### Preloading and inspecting work

Use an independent dictionary for each pending occurrence, even for identical
payloads. Leave it unchanged until removal. The calendar retains the original
dictionary, which the handler can then modify.

```julia
using LOBABMSimulator

messages = EventCalendar()
msg = Dict("recipient" => 1, "action" => "CANCEL_ORDER", "book" => "ABC",
           "activation_time" => 20, "activation_priority" => 1)
push!(messages, msg)
# With the agents, book and params from an example, run
# result = run_simulation(agents, book, messages, params)
if !isempty(messages)
    next_message, (time, priority) = first(messages)  # leaves the head queued
end
```

`length(messages)` counts all pending occurrences. Raw `first` and `pop!`
use time, numeric priority and insertion order. Without intervening changes,
`pop!` removes and returns the dictionary just inspected. A raw peek does
not predict the next winner under ranks or random selection.

Existing callers can supply an ascending
`DataStructures.PriorityQueue` in the same argument position. The simulator
uses the supplied queue in place. Keys must be distinct by dictionary value.
The stored priority pair must match both scheduling fields exactly, with
native `Int` values throughout. Ordinary `PriorityQueue()` works with native
messages. Typed queues that convert timestamps or priorities to `Float64`,
`UInt64` or `Int32` are unsupported. This legacy path retains heap-dependent
ties and sampled follower priorities. Omit the scheduler table for this path.

```julia
using DataStructures: PriorityQueue, enqueue!

legacy = PriorityQueue()
other = copy(msg)
enqueue!(legacy, other, (other["activation_time"], other["activation_priority"]))
next_message, (time, priority) = peek(legacy)
# result = run_simulation(agents, book, legacy, params)
```

### Order identity and ownership

`Book(symbol, tick_size)` accepts positive `Int` IDs in any arrival order
and remembers every accepted ID in a per-book set. The experiment drivers
use `Book(symbol, tick_size; id_policy=:increasing)`. Each new ID
must exceed the highest accepted ID, so this policy needs only one counter
for ID history. Both policies allow gaps. A seed, a fully executed order
and an unfilled market order all consume their IDs permanently. FIFO follows
arrival order. The policy stays fixed for the life of the book.

Use the same `Dict{Int,Agent}` throughout a run. Keys must match positive
agent IDs and each agent must own a distinct orders dictionary. Construct
each new order with its own positive `Int` quantity and the book symbol.
Supply positive finite `Float64` limit prices. Keep the original handles and let
the engine mutate their quantities. The book tracks which mutable quantities
are live. A raw constructor that reuses a resting order's size reference for
a different submission is rejected before matching.

```julia
using LOBABMSimulator
agents = Dict{Int,Agent}(i => Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
book = Book("ABC", 0.01)
ask = LimitOrder(book, 101.0, 5, false, 41, 1)
seed_order!(book, ask, agents)
sim = Dict("current_time" => 1)
params = Dict("save_events" => false)
pass_order!(book, MarketOrder(1, true, 7, 2, book.symbol), agents, sim, params)
modify_order!(ask, 2, book, agents[1], params, sim)
cancel_order!(ask, book, agents[1], sim, params)
```

`seed_order!` adds initial liquidity without trading or recording events.
It updates quotes immediately, including for batches using `update_quotes=false`.
Seeding closes permanently on entry to a valid simulation or on the first
accepted submission, cancellation or reduction. This includes an unfilled
market order. Emptying the book cannot reopen seeding.
The low-level `place_order!(side, order)` only inserts into a queue. For
manual setup put the same orders into their owners' dictionaries and call
`adopt_book!(book, agents)` once before trading. This checks both sides and
ownership, registers IDs and refreshes quotes. A first submission on an empty
book binds the registry automatically. Set `first_id` at least as high as
every seed ID for `run_simulation`. Strategies increment it before use.

Direct cancellation and reduction require the registered owner and original
live order. A reduction moves the order to the back of the queue. A partial
execution keeps its priority. On a consistent book, invalid requests raise
`ArgumentError` before changing the book or history. This guarantee starts
at the engine call. Earlier strategy decisions, random draws and allocated
IDs stand. If a damaged queue or passive order is detected, stop the run.
Earlier fills may already have executed. See the [matching checks](benchmark/MATCHING.md).

Use a single depth in each snapshot buffer. To change depth, start fresh
event and snapshot buffers. A requested depth that differs from the first
snapshot in a nonempty buffer is rejected before the order changes the book.

### Funding and passive settlement

Each `[[groups]]` table can set `funding` independently. Omission keeps
network traders individually funded and the five heterogeneous strategies
unrestricted, including in the classification preset.

| Effective funding | Required endowment | Scheduled trading |
| --- | --- | --- |
| `"individual"` | `money` (finite nonnegative Float64) and `shares` (nonnegative Int) | All six strategies |
| `"unrestricted"` | Omit both fields | All six strategies |

For example, to run an unrestricted network, remove `money` and `shares`
from the NetTrader group in a copy of a network preset and add
`funding = "unrestricted"`. Pass that copy with `--config`. A count override
keeps the policy. For networks, `--setting` replaces the entire group,
including funding, with the selected preset and keeps the configured count
until any `--agents` override. Validation includes zero-count groups.

For direct use, pass `nothing` as NetTrader's final argument to trade without
constraints. The other five constructors accept an optional trailing
`Budget`. For example, each of the two makers below starts with
500,000 cash and 5,000 shares. These values are illustrative.

```toml
[[groups]]
label = "MarketMaker(1)"
count = 2
rate = 3000.0
K = 5
q = 0.25
size = 5
funding = "individual"
money = 500000.0
shares = 5000
```

[This short market](examples/scheduled_funding.toml) runs all five heterogeneous
strategies, with one unrestricted chartist group and another using individual
accounts. It saves events and three levels per side. Run it twice from the
repository root to verify strict replay in a fresh directory.

```sh
work=$(mktemp -d)
julia --startup-file=no --project=. experiments/run_simple_abm.jl --config examples/scheduled_funding.toml --run-dir "$work/mixed"
julia --startup-file=no --project=. experiments/run_simple_abm.jl --replay "$work/mixed" --run-dir "$work/replay"
```

See [funded setup](examples/funded_setup.jl) for a direct exchange example.
Zero initial cash or inventory is a real constraint. Unrestricted trading
allows sales without inventory, including in the classification preset.

Each funded owner receives the **full configured endowment**. The exchange
binds each supplied `Budget(shares::Int, money::Float64)` to one owner on
one book. Supplying the same mutable object for two IDs or reusing it on
another book raises `ArgumentError` before binding. Equal amounts are valid.

| Network setting | Starting cash per trader | Starting shares per trader |
| --- | ---: | ---: |
| `default` | 500,000 | 5,000 |
| `active` | 10,000 | 100 |
| `budget` | 200 | 2 |

An opening bid reserves its final price times quantity from the owner's
cash. An opening ask reserves its quantity from that owner's shares.
Only the remaining free balances can fund new orders. Pending receipts
start at zero. For example, 1,000 default traders have 500,000,000 cash
and 5,000,000 shares **including** their reservations. Historical network
runs through 1.4b-II pooled resources by group. The 1.4b-II exchange also
added opening commitments to wealth. Both aggregate resources and trading
activity can therefore change for the same configuration.

For every strategy, the exchange sizes each proposed order against the
owner’s free resources. Unrestricted traders submit the full demand. An
entirely unrestricted book has no ledger. In the following rules only
funded sides are constrained.
Direct `pass_order!` requires full funding and rejects an oversized request
before trading. A buy uses free cash at passive prices in execution order,
including self-fills. A limit remainder reserves its limit value. Market buys
also require ask depth. A sale requires free shares and a market sale can
expire without bids. A cancellation or size reduction releases just the
removed commitment. A mixed trade accounts for each constrained side.

A **suppressed proposal** has zero funded quantity. It leaves a gap in
strategy IDs and generates no submission, expiry, snapshot or passive reply.
The strategy clock still renews. An accepted order can execute in full or
receive no fills. The submission row records its remaining quantity. Add
preceding executions linked by `cross_order` to recover the accepted size.

- Chartists and fundamentalists cancel inconsistent orders using the raw
  forecast before funding a replacement. Cancellations stand even when
  funding fails. Each accepted limit gets one expiry, harmless if already
  gone. A failed market signal consumes both innovations without allocating
  an ID or cancelling anything.
- Makers cancel the old ladder, fix both anchors and work nearest first,
  ask then bid at each level. Each quote uses the latest free balances.
  Suppression leaves later levels eligible. All passive credits wait until
  the complete refresh returns, including those from self-trades.
- A taker schedules its entire plan without reserving assets. Each child
  uses the resources and depth available at its own time. Unfilled or
  unfunded units never carry into the next child.

A funded aggressor pays and receives assets immediately. A funded passive
owner receives an outstanding credit for each fill. Return all genuine replies
in order from a simulation handler. The scheduler delivers them at priority
zero. Outside a simulation, handle the original dictionaries once before
the next decision, as in [the executable example](examples/direct_settlement.jl).

```julia
replies = pass_order!(book, order, agents, sim, params)
for msg in replies
    settle_update!(book, agents[msg["recipient"]], msg)
end
@assert pending_credits(book) == 0
```

Leave pending messages untouched. A copied, altered or replayed reply
cannot transfer assets. Only the scheduler can transfer a genuine reply to
a converted key during typed legacy queue insertion. Avoid manually
converting messages. An unrestricted notification has no financial effect.

`account_state(book, id)` returns free, reserved and pending cash as exact
rationals and shares as integers, or `nothing` for an unbound or unrestricted
owner. Network setup binds all owners even when `init_volume = 0`. After
binding, `budget.shares` and `budget.money` report free balances only. The
latter rounds to Float64 for display. Direct edits of internal fields,
registries, queues, live sizes or accounts are unsupported.

Positive ticks use checked Int128 units derived from the shortest decimal
spellings of the tick and all starting balances. Zero tick preserves stored
binary values exactly and widens to arbitrary precision when needed.
The exchange checks closed-market totals at setup, counting each endowment
once. This conservative bound can reject otherwise feasible individual
endowments. Mixed books check incoming assets across the affected fills
before commitment. Unrepresentable values can raise `OverflowError`.
See [settlement diagnostics](benchmark/SETTLEMENT.md) for reproduction and
historical comparisons. Reproduce earlier trajectories at their recorded
revision, since sizing can change orders and subsequent cascades.

### Prices and initial liquidity

The book tick is fixed, finite and nonnegative. Use
`LimitOrder(book, raw_price, size, is_bid, id, owner)` to apply the book's
symbol and tick. The standalone constructor defaults to tick zero. Submission,
seeding and adoption require a prebuilt limit's stored price to match the
book grid exactly. For example, on a cent book the book-aware constructor
rounds 100.006 to 100.01. Submitting 100.006 unchanged raises an error.

Tick zero preserves the exact positive finite Float64. Positive ticks use
`round(round(price / tick) * tick, sigdigits=15)` for both sides. Ties in
the floating-point quotient round to even. Limit prices must remain positive
and finite. A nonfinite quotient, a zero result or loss of tick resolution
raises an error. For normal prices below 10¹³ ticks, the 15 significant
digits leave two digits of margin. At larger indices and extreme scales
the engine checks both neighboring keys and their round trips to tick
indices. Midpoints can fall between ticks. A missing side gives a NaN midpoint.

Manual seeds and adopted books must have a positive spread whenever both
sides exist. Each constrained owner must fund its orders in full.
`seed_order!` rejects an unfunded order and leaves earlier seeds intact.
`adopt_book!` checks the entire raw book before binding any owner. Both
preserve the supplied owner, order handle and quantity.

The experiment initializer draws each price and owner in the
original order and assigns bids below the fundamental value and asks at or
above it. If rounding locks both sides at one price, only orders at that
price can move. Bids take the nearest grid point strictly below the
fundamental and asks the nearest strictly above. At a fundamental of 100
and tick 0.01, a lock at 100 opens to 99.99 / 100.01. Draw order determines
FIFO even when levels merge. An impossible repair fails before placement.
Previously locked runs may therefore produce different histories.

#### Generated openings

After price repair the exchange assigns complete orders before publishing
the book. Replacements must belong to the original **full group label**,
even when two groups have identical parameters. Setup checks owner IDs,
strategy types and funding against the final configured ranges, including
possible recipients that were never sampled. Failure publishes no part of
the opening batch. The simple sampler keeps
its `init_owners` filter. Makers and takers never receive generated openings.
Manual `seed_order!` and `adopt_book!` require the specified owner to fund
its own orders where applicable and never redirect an order.

1. Visit orders by increasing ID and protect each sampled assignment the
   owner can fund. Defer an unaffordable order without reserving any part of it.
   The same trader can still fund later orders. Unrestricted owners keep
   their assignments.
2. Place deferred bids by descending exact cash requirement, then
   asks by descending quantity. Break equal requirements by increasing
   order ID. For each order take the first constrained trader in a fresh
   random ranking who can fund it from remaining resources.
3. If all orders fit, insert them in original ID order. Only deferred
   orders can change owners. Prices, sizes, sides, IDs and FIFO stay fixed. No
   seed produces a trade, event or settlement message.

For each deferred order, shuffle a fresh ascending list of **all**
eligible constrained owner IDs in that group, including those without
remaining capacity. Sparse IDs work in the private allocator with explicit
membership. Missing or inconsistent membership on deferral fails setup.
The shuffle uses Julia 1.12.4's `Random.shuffle!` and
`Random.Xoshiro(UInt64[0x4c4f424f50454e52, 1, seed, order_id])`.
The domain word is ASCII `LOBOPENR`. This uses the simulation seed and
original order ID independently of the model, tie and default RNGs.
The sampled owner remains visible to the `:seed` observer. Read the
committed handles for final ownership.

Traders with more spare capacity can receive more excess orders. Protecting
earlier assignments also means setup can fail even with enough aggregate
wealth. With two traders holding 10 cash each and bids costing 4, 4, 6, 6
all sampled for the first, the first two bids stay there. The second trader
can fund only one of the sixes. Setup reports the failed order, maximum free capacity, demand and starting
resources within the original group and commits no part of the batch. It never repacks protected orders.

## Research experiments

Use `--help` on either experiment script for all options. These short runs use
a smaller horizon than the research defaults. The default horizon is 36,000,000
for the heterogeneous experiment and 360,000 for the network experiment.
Recording full runs can require substantial memory and disk space.

The [presets](experiments/configs/) are complete TOML files. Use `--config PATH`
to select one. Only explicit CLI options override its values. Keep integer
fields as integers and floating-point fields as decimals. Agent IDs follow
`[[groups]]` order, with consecutive IDs starting at 1. Group labels connect
population flags to their groups even if the file is reordered. The Julia
constructors and validation rules live in [config.jl](experiments/config.jl).
Parameters named `rate` or ending in `_rate` are exponential **mean waiting
times** in the stated time unit. The original presets use simulation units.

The drivers can be included without running them. For programmatic runs,
include [Experiments.jl](experiments/Experiments.jl) and use the same path
as the command line and [desktop benchmarks](benchmark/README.md).

```julia
include("experiments/Experiments.jl")
cfg = Experiments.resolve(:simple, ["--seed", "17", "-e", "4000", "-s"]).config
state = Experiments.setup(cfg)
result = Experiments.simulate(state)
```

Call `setup` afresh for each run. You can prepare multiple independent states
before simulating them in either order. Each network run creates fresh
accounts for all its traders.

### Heterogeneous population

```sh
julia --project=. experiments/run_simple_abm.jl --end_time 4000 --tick_size 0.01 --seed 1 -s -p --levels 3
```

Use a horizon divisible by four and at least eight. The fundamental price
changes at quarter intervals.
See [simple.toml](experiments/configs/simple.toml) for the
strategy variants. Population sizes can be changed with flags such as `--mm1`,
`--mt1`, `--fund1`, `--chart1` and `--nois1`.

### Published classification setting

```sh
julia --project=. experiments/run_simple_abm.jl --config experiments/configs/classification_2026.toml --seed 17 --run-dir results/classification-17
```

[Classification 2026](experiments/configs/classification_2026.toml) follows
[Wilinski et al. (2026)](https://doi.org/10.1080/14697688.2026.2651768),
§§2.1–2.2, Eq. (3), §3 and Table 2. This targets setup compatibility.
Exact regeneration of the published trajectories is unverified.

- The 15 groups contain 1,590 traders in one asset without social links or
  budget constraints. The fastest fundamentalist group has 10 agents,
  consistent with the total and Table 2. The printed zero on p. 883 appears
  to be a typo.
- The horizon is 720,000 steps of 0.1 seconds (20 hours). The fundamental
  value starts at 100 and changes to 70, 100 and 70 starting at indices
  180,000, 360,000 and 540,000. Changing `--end_time` moves the switches.
- The preset stores the historical time parameters explicitly. Waiting times,
  horizons, market-taker chunk intervals and interval standard deviations are
  1/100 of the current heterogeneous values. Changing only the current horizon
  to 720,000 would leave all chartists inactive.
- Repository conventions supply the initial book. The default has 100 one-unit
  orders around 100 with price SD 4 and unrounded prices. The TOML fields
  `init_volume`, `init_size`, `fundamental_price`, `init_book_sigma` and
  `tick_size` control these choices. Use `init_owners` to select a subset
  of the three default owner families (chartists, fundamentalists and
  noise traders). Mid-prices and events are saved by
  default. Add `-p` for snapshots.

The raw events retain their order and original IDs. The paper's additional
noise settings combine histories after simulation. The 40-run campaign,
identity merging, feature construction and statistical analyses are separate.

### Network population

Generate a network first. The generator takes a topology, node count, edge
count, edge weight, seed and optional rewiring probability. The following
commands create and use `data/nets/erdos_renyi_20_40_1.csv`.

```sh
julia --project=. scripts/generate_network.jl erdos_renyi 20 40 0.25 1
julia --project=. experiments/run_net_abm.jl --agents 20 --net erdos_renyi_20_40_1 --setting active --end_time 4000 --seed 1 -s -p --levels 3
```

The experiment accepts a network name under `data/nets/` or an absolute CSV
path. Provide one undirected edge per line as `i,j,weight` without a header,
using agent IDs from 1 through `--agents`. The default network is
`erdos_renyi_1000_4000_1` with 1,000 agents. The generator's filename omits
the edge weight, so preserve the input file when comparing different weights.
The `--setting` choices are [default](experiments/configs/net_default.toml),
[active](experiments/configs/net_active.toml) and [budget](experiments/configs/net_budget.toml).
With `--config`, an explicit `--setting` replaces the group's strategy parameters
and [per-trader endowment](#funding-and-passive-settlement). Its count stays
as configured unless `--agents` is given.
The TOML `net` path resolves relative to its file. Supply `graph_seed` as an
integer if known. An explicit `--net` replaces the graph and clears its old
provenance. The graph is simple and undirected. Each row connects distinct IDs
with a probability in [0, 1]. Each pair may appear only once, in either
orientation, even if the weights differ. Row order determines neighbour
order. An empty file represents isolated traders.

#### How NetTraders share decisions

A NetTrader communicates “I have decided to buy” or “I have decided to sell.”
An attempt becomes a submission when the exchange admits the full quantity
or a smaller positive quantity. Each submission gets **one contact round**
regardless of size, fill count or self-trading. A suppressed attempt stays
private. In the handler, `fund_order!` returns `nothing` for suppression and an
empty vector for a valid submission with no immediate executions.

A limit can rest and spread immediately. A later passive fill, settlement
update or cancellation starts no new round. Filling or cancelling the parent
leaves scheduled responses intact. Without asks, a funded market buy is
suppressed because no units can be priced. A seller with free shares can
submit without bids, expire unfilled and spread. Unrestricted market orders
can do so on either side.

The trader visits neighbours in input order and skips zero-weight links.
Each positive link gets one contact trial at the stated probability, even
for the immediate sender, who cannot receive a direct reply. Each successful
contact with an eligible neighbour draws a delay and schedules one message.
A round can send zero, one or several messages. Longer loops and repeated
visits are possible.

Delivery starts a new attempt with the same order kind and side. The recipient
draws its own size and, for limits, a price around the current midpoint or
the fundamental if the midpoint is missing. Its current constraints apply.
A suppressed follower has no children. Source clocks continue after suppression.

The ordinary event log alone cannot reconstruct ancestry. In the
[cascade audit](benchmark/cascades/README.md), an outstanding descendant at
cutoff keeps a cascade open. Carry ancestry through warm-up to distinguish
activity inside a window from descendants of sources that started there.

### Structured runs and replay

Use `--run-dir` with a **new** directory. It is mutually exclusive with
`--dir`. The following example makes a small ring without modifying data/nets.

```sh
mkdir -p results
printf '1,2,0.25\n2,3,0.25\n3,4,0.25\n4,1,0.25\n' > results/ring-example.csv
julia --project=. experiments/run_net_abm.jl --net "$PWD/results/ring-example.csv" --agents 4 --setting active --seed 17 -e 4000 -s -p --run-dir results/ring-17
julia --project=. experiments/run_net_abm.jl --replay results/ring-17 --run-dir results/ring-replay
```

Each directory contains the resolved `config.toml`, an ordered `groups.toml`
mapping of labels to ID ranges, and `metadata.toml`. A network run also
archives the input bytes as `network.csv`. The saved configuration points
to that file and checks its SHA-256 digest. Edge order affects the simulation.

**Strict replay** takes only `--replay SOURCE_RUN --run-dir NEW_RUN`. Use a
fresh directory outside the source run and the same driver as the original.
For the [classification example](#published-classification-setting), run

```sh
julia --project=. experiments/run_simple_abm.jl --replay results/classification-17 --run-dir results/classification-replay
```

Replay verifies the completed run's metadata, resolved configuration,
ordered group map, archived network when applicable and any retained simulation CSVs.
Keep `groups.toml` as a regular file alongside `config.toml`. Its bytes must
match the recorded SHA-256 digest. The ordered labels, counts and both ID
endpoints must also agree with the configuration, including empty groups.
Replay checks the map again before creating the destination. The
original simulation CSVs can be removed to save space if their SHA-256
digests remain in the metadata. Keep all other files together. The new
run records its source and outcome, and completes only when each expected
CSV matches the recorded digest. A mismatch reports the file and both hashes.

The saved configuration preserves an omitted tie seed. Metadata records the
scheduler version, generator, derivation, mode, effective seed, whether it
was explicit and all six ranks. The separate `model_rng` table records
the version, generator, seed, derivation and role map version.
Funded networks require `network_funding = "individual-funded-openings-v1"`.
Unrestricted networks require `"unrestricted-network-v1"`. Whenever any
group specifies funding, strict replay also requires `group_funding` with
version `"exact-group-openings-v1"` and all resolved groups, counts and
applicable endowments, including empty groups. Replay validates these
records against the saved configuration before creating a destination.
Implicit 1.4c networks and older unrestricted simple runs can omit
`group_funding`. Use the recorded revision for historical pooled networks.
Older presets remain usable with `--config` under the current rules.

**Starting a variation** with `--config results/ring-17/config.toml` allows
overrides such as `--seed 18`. This checks the saved configuration and
retained network input but skips output comparisons. A standalone TOML file
may also be named `config.toml`. When `groups.toml` sits alongside it,
the drivers require the run's metadata.

Only `status = "complete"` denotes a finished run. Treat missing metadata,
`running` after interruption or `failed` as incomplete. Metadata records the
requested overrides, version and platform, Git state when available, manifest
hash, counts, elapsed seconds, file sizes and checksums. Compare deterministic
CSVs only. Timestamps, paths, compilation and elapsed times can differ.

### Results

Both scripts create `results/` in the repository by default. Use `--dir PATH`
to select a directory relative to your working directory or an absolute path.
File names include the experiment family (`simple` or `net`), seed and
`--experiment` number. Reusing these identifiers in the same directory
overwrites the corresponding files.

| Headerless CSV example | Contents |
| --- | --- |
| `mid_simple_1_1.csv` | One mid-price per time step. A missing side of the book yields `NaN`. |
| `events_simple_1_1.csv` | With `-s` or `--save_events`, each row gives time, type, order ID, size, price, direction, agent ID, crossing order ID and crossing agent ID. |
| `snapshots_simple_1_1.csv` | With `-s -p` (`--snapshots`), one row per event. Each level gives ask price, ask volume, bid price and bid volume, starting at the best quotes. |

Event types are 0 for market orders, 1 for limit orders, 2 for modifications,
3 for cancellations and 4 for executions. Direction is −1 for buy and +1 for
sell. Incoming orders are recorded after matching, so their recorded size is
the remainder. Execution rows give the executed size. Snapshot depth defaults
to five levels. Drivers create an empty snapshot CSV for an empty event stream.

For the recording review in stage 1.6, submitted size reconstruction requires
joining all execution rows to the incoming order's remainder. Execution rows
identify the passive order and agent and carry the crossing IDs. A single
submission row cannot identify all counterparties. Seeded orders lack submission
rows, and modification records omit the previous size. Full histories require
initial-state information and ordered updates. The legacy
[feature script](scripts/compute_features.jl) expects separate semicolon-delimited
orders, cancellations, trades and mid-price files under `../plots/results`.
It cannot directly consume the current event stream.

## Testing

```sh
julia --project=. -e 'using Pkg; Pkg.test()'
```

The suite checks matching, agents, experiment validation, structured replay,
fresh processes, recording independence and the classification setup. It
needs no external datasets or persistent output. To exclude
global Julia environments on macOS or Linux, set `JULIA_LOAD_PATH="@:@stdlib"`
and start Julia with `--startup-file=no`.

## Repository layout

- [src/](src/) contains the [package entry point](src/LOBABMSimulator.jl),
  agent definitions and strategies, order management, simulation and recording.
- [experiments/](experiments/) contains the two command-line drivers and
  [research configurations](experiments/configs/).
- [examples/](examples/) contains small runnable simulations.
- [scripts/](scripts/) contains network generation, CSV, HDF5 and NumPy
  conversion tools. The legacy feature script expects separate historical inputs.
- [test/](test/) contains the [test runner](test/runtests.jl) and component tests.
- [benchmark/](benchmark/README.md) contains the opt-in desktop measurements.
- `Project.toml` declares dependencies and compatibility. `Manifest.toml`
  records the resolved versions.

## References

The two experiments accompany preprints by Mateusz Wilinski and Juho Kanniainen.

- [Agent-based model of information diffusion in the limit order book trading](https://arxiv.org/abs/2508.20672) (2025).
- [Prospects of Imitating Trading Agents in the Stock Market](https://arxiv.org/abs/2509.00982) (2025).

If you find this repository useful, please also cite the following article.

```bibtex
@article{wilinski2026classifying,
  title={Classifying and clustering trading agents},
  author={Wilinski, Mateusz and Goel, Anubha and Iosifidis, Alexandros and Kanniainen, Juho},
  journal={Quantitative Finance},
  year={2026},
  volume={26},
  pages={879--901},
  doi={10.1080/14697688.2026.2651768}
}
```

## License

[MIT](LICENSE)
