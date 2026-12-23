module DesktopBaseline

using ArgParse
using Graphs
using Random: Xoshiro
using Statistics: quantile

include("../experiments/Experiments.jl")
module Networks
include("../scripts/generate_network.jl")
end

const NETWORKS = ("A", "B", "C", "D")
const CASES = (NETWORKS..., "E", "E10", "F")
const GRAPH_SEED = 1

function options(args)
    s = ArgParseSettings(description="Run seeded desktop workloads sequentially.")
    @add_arg_table! s begin
        "--mode"
            default = "smoke"
            range_tester = x -> x in ("smoke", "standard", "extended")
        "--cases"
            help = "comma-separated selection of A,B,C,D,E,E10,F"
            default = "A,B,E,E10,F"
        "--reps"
            arg_type = Int
            range_tester = x -> x > 0
            help = "measured repetitions (standard 5, otherwise 1)"
        "--recording"
            default = "default"
            range_tester = x -> x in ("default", "mid", "events", "snapshots")
            help = "optional override for a recording comparison (snapshots uses depth 10)"
        "--out"
            required = true
            help = "new directory for measurements and generated graph inputs"
    end
    return parse_args(args, s)
end

function graph_input(case, dir; dims=(25, 40))
    rng = Xoshiro(GRAPH_SEED)
    g = if case == "A"
        SimpleGraph(1000)
    elseif case == "B"
        Networks.extended_lattice(dims...)
    elseif case == "C"
        erdos_renyi(1000, 4000; rng)
    else
        # Same complete starting graph as scripts/generate_network.jl.
        barabasi_albert(1000, 9, 4; complete=true, rng)
    end
    nodes = case == "B" ? prod(dims) : 1000
    @assert nv(g) == nodes && ne(g) == (case == "A" ? 0 : 4 * nodes)
    @assert !is_directed(g) && !has_self_loops(g)
    case == "B" && @assert all(==(8), degree(g))
    path = joinpath(dir, "network_$case.csv")
    open(path, "w") do io
        for e in edges(g)
            println(io, src(e), ",", dst(e), ",0.0625")
        end
    end
    open(path) do io
        for e in edges(g)
            @assert readline(io) == "$(src(e)),$(dst(e)),0.0625"
        end
        @assert eof(io)
    end
    return (; path, edges=ne(g), hash=Experiments.checksum(path))
end

function workload(case, mode, recording, graph)
    args = ["--seed", "17"]
    if case == "F"
        append!(args, ["--config", joinpath(@__DIR__, "../experiments/configs/classification_2026.toml")])
        mode == "smoke" && append!(args, ["-e", "50000"])
    else
        horizon = if case in NETWORKS
            append!(args, ["--agents", "1000", "--net", graph.path])
            mode == "smoke" ? 4000 : mode == "standard" ? 72000 : 720000
        else
            mode == "smoke" ? 80000 : mode == "standard" ? 8000000 : 36000000
        end
        append!(args, ["-e", string(horizon), "--tick_size", "0.01"])
    end
    cfg = Experiments.resolve(case in NETWORKS ? :net : :simple, args).config
    if recording == "default"
        recording = case == "A" ? "mid" : case == "E10" ? "snapshots" : "events"
    end
    cfg["save_events"] = recording != "mid"
    cfg["snapshots"] = recording == "snapshots"
    cfg["snapshots"] && (cfg["levels"] = 10)
    return cfg
end

# Only fixed labels, numbers and hexadecimal checksums enter these tables.
function append_row(path, row)
    header = !isfile(path)
    open(path, "a") do io
        header && println(io, join(keys(row), ','))
        println(io, join(values(row), ','))
    end
end

function group_submissions(dir, rep, groups, events)
    totals = zeros(Int, sum(g["count"] for g in groups))
    for e in events
        e.type in (0, 1) && (totals[e.agent_id] += 1)
    end
    for g in Experiments.group_map(groups)
        first_id, last_id = g["first_id"], g["last_id"]
        append_row(joinpath(dir, "groups.csv"),
                   (; rep, label=g["label"], first_id, last_id,
                    submissions=sum(@view totals[first_id:last_id])))
    end
end

# Only return scalar statistics. In particular no @timed.value survives the sample.
function sample(cfg, case, dir, rep)
    mktempdir() do tmp
        setup = @timed Experiments.setup(cfg)
        sim = @timed Experiments.simulate(setup.value)
        result = sim.value
        result["current_time"] == cfg["end_time"] || error("Incomplete simulation")
        writeout = @timed Experiments.export_csv(cfg, result, tmp)
        counts = Experiments.counts(result)
        if case == "F" && rep > 0 && cfg["save_events"]
            group_submissions(dir, rep, cfg["groups"], result["events"])
        end
        metrics = (; setup_s=setup.time, simulation_s=sim.time, export_s=writeout.time,
                    units_per_s=cfg["end_time"] / sim.time,
                    setup_bytes=setup.bytes, simulation_bytes=sim.bytes, export_bytes=writeout.bytes,
                    setup_allocs=Base.gc_alloc_count(setup.gcstats),
                    simulation_allocs=Base.gc_alloc_count(sim.gcstats),
                    export_allocs=Base.gc_alloc_count(writeout.gcstats),
                    setup_gc_s=setup.gctime, simulation_gc_s=sim.gctime, export_gc_s=writeout.gctime,
                    output_bytes=sum(filesize, readdir(tmp; join=true)))
        activity = (; messages=counts["scheduler_messages"], submissions=counts["submissions"],
                     cancellations=counts["cancellations"], executions=counts["executions"],
                     events=counts["events"], snapshots=counts["snapshots"], mid_prices=counts["mid_prices"])
        return metrics, activity
    end
end

function run_case(case, mode, recording, reps, dir)
    graph = case in NETWORKS ? graph_input(case, dir) : nothing
    cfg = workload(case, mode, recording, graph)
    info = (; case, mode, end_time=cfg["end_time"], seed=cfg["seed"], tick_size=cfg["tick_size"],
             agents=sum(g["count"] for g in cfg["groups"]),
             save_events=cfg["save_events"], levels=cfg["snapshots"] ? cfg["levels"] : 0,
             graph_seed=isnothing(graph) ? "none" : GRAPH_SEED,
             edges=isnothing(graph) ? "none" : graph.edges,
             graph_sha256=isnothing(graph) ? "none" : graph.hash)
    # Include the longest chartist horizon in the shortened E warm-up.
    warm = copy(cfg)
    warm["end_time"] = min(cfg["end_time"], case in NETWORKS ? 4000 : case == "F" ? 50000 : 4100000)
    println("Warm-up $case at T=$(warm["end_time"])")
    sample(warm, case, dir, 0)
    samples = NamedTuple[]
    for rep in 1:reps
        GC.gc()
        metrics, activity = sample(cfg, case, dir, rep)
        append_row(joinpath(dir, "raw.csv"), (; info..., rep, metrics..., activity...))
        push!(samples, metrics)
        println("$case $rep/$reps simulation $(metrics.simulation_s) s")
        flush(stdout)
    end
    for metric in keys(first(samples))
        q1, median, q3 = quantile([r[metric] for r in samples], [0.25, 0.5, 0.75])
        append_row(joinpath(dir, "summary.csv"), (; case, mode, reps, metric, median, q1, q3, iqr=q3-q1))
    end
    GC.gc()
end

function main(args)
    opts = options(args)
    Threads.nthreads() == 1 || error("Run with julia --threads=1")
    cases = split(opts["cases"], ',')
    all(in(CASES), cases) && allunique(cases) || error("Select distinct cases from $CASES")
    mode = opts["mode"]
    reps = something(opts["reps"], mode == "standard" ? 5 : 1)
    dir = abspath(opts["out"])
    mkpath(dirname(dir))
    mkdir(dir)
    for case in cases
        run_case(case, mode, opts["recording"], reps, dir)
    end
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    DesktopBaseline.main(ARGS)
end
