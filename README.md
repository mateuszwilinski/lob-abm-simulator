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
  and counts executions among the recorded events.
- [Heterogeneous traders](examples/heterogeneous_traders.jl) runs all five
  non-network strategies and records three book levels per side for each event.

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
| `NetTrader` | Places random orders subject to a budget and can pass trading information to neighbors. |
| `NoiseTrader` | Submits random limit and market orders and cancels resting orders. |
| `MarketMaker` | Posts and refreshes ladders of quotes on both sides. |
| `MarketTaker` | Splits a large order into a sequence of smaller market orders. |
| `Chartist` | Uses recent mid-price changes to form a price expectation. |
| `Fundamentalist` | Uses the difference between the fundamental value and the mid-price. |

For a custom simulation, build a `Dict{Int, Agent}`, a `Book(symbol, tick_size)`
and a `DataStructures.PriorityQueue()`. Pass these and a parameter dictionary to
`run_simulation`, as shown in the examples. Construct a fresh book, queue, agents
and budgets for each independent run. The network experiment retains its original
configuration, where agents in a setting share the supplied mutable `Budget`.
The small network example gives each agent a separate budget.

## Research experiments

Use `--help` on either experiment script for all options. These short runs use
a smaller horizon than the research defaults. The default horizon is 36,000,000
for the heterogeneous experiment and 360,000 for the network experiment.
Recording full runs can require substantial memory and disk space.

### Heterogeneous population

```sh
julia --project=. experiments/run_simple_abm.jl --end_time 4000 --tick_size 0.01 --seed 1 -s -p --levels 3
```

Use a horizon divisible by four and at least eight. The existing price schedule
changes at quarter intervals, and the script prints the final six mid-prices.
See [simple_abm_params.jl](experiments/configs/simple_abm_params.jl) for the
strategy variants. Population sizes can be changed with flags such as `--mm1`,
`--mt1`, `--fund1`, `--chart1` and `--nois1`.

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
See [net_abm_params.jl](experiments/configs/net_abm_params.jl) for the
`default`, `active` and `budget` settings.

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
to five levels. The current snapshot writer requires at least one recorded event.

## Testing

```sh
julia --project=. -e 'using Pkg; Pkg.test()'
```

The suite checks matching and market-taker behavior and runs two short,
seeded simulations without external datasets or persistent output. To exclude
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
- `Project.toml` declares dependencies and compatibility. `Manifest.toml`
  records the resolved versions.

## References

The two experiments accompany preprints by Mateusz Wilinski and Juho Kanniainen.

- [Agent-based model of information diffusion in the limit order book trading](https://arxiv.org/abs/2508.20672) (2025).
- [Prospects of Imitating Trading Agents in the Stock Market](https://arxiv.org/abs/2509.00982) (2025).

If you find this repository useful, please also cite the following article.

```bibtex
@article{wilinski2025classifying,
  title={Classifying and Clustering Trading Agents},
  author={Wilinski, Mateusz and Goel, Anubha and Iosifidis, Alexandros and Kanniainen, Juho},
}
```

## License

[MIT](LICENSE)
