module DesktopStudy

using LOBABMSimulator
include("run.jl")
using .DesktopBaseline: Experiments as X, append_row
include("diagnostics.jl")
include("../test/final_state.jl")

const LATTICES = Dict("N500" => (20, 25), "N2000" => (40, 50))
const DURATIONS = Dict("T36" => 36_000, "T144" => 144_000)
const RECORDING = Dict("Em" => 0, "E1" => 1, "E5" => 5)

function workload(case, dir, pilot)
    base = if haskey(LATTICES, case) || haskey(DURATIONS, case)
        "B"
    elseif haskey(RECORDING, case)
        "E"
    elseif case == "Ae"
        "A"
    else
        case
    end
    base in DesktopBaseline.CASES || error("Unknown case $case")
    graph = nothing
    if base in DesktopBaseline.NETWORKS
        dims = get(LATTICES, case, (25, 40))
        graph = DesktopBaseline.graph_input(base, dir; dims)
        if haskey(ENV, "LOB_REFERENCE") && !haskey(LATTICES, case)
            path = joinpath(ENV["LOB_REFERENCE"], base, basename(graph.path))
            graph.hash == X.checksum(path) || error("Unexpected graph for $case")
        end
    end
    cfg = DesktopBaseline.workload(base, pilot ? "smoke" : "standard", "default", graph)
    haskey(LATTICES, case) && (only(cfg["groups"])["count"] = prod(LATTICES[case]))
    !pilot && haskey(DURATIONS, case) && (cfg["end_time"] = DURATIONS[case])
    case == "Ae" && (cfg["save_events"] = true)
    if haskey(RECORDING, case)
        depth = RECORDING[case]
        cfg["save_events"] = cfg["snapshots"] = depth > 0
        depth > 0 && (cfg["levels"] = depth)
    end
    saved = copy(cfg)
    if !isnothing(graph)
        saved["net"] = basename(graph.path)
        saved["network_sha256"] = graph.hash
        saved["graph_seed"] = DesktopBaseline.GRAPH_SEED
    end
    X.save_toml(joinpath(dir, "config.toml"), saved)
    return cfg
end

function record(dir, id, phase, timed)
    append_row(joinpath(dir,"times.csv"), (; id..., phase, seconds=timed.time,
        bytes=timed.bytes, allocations=Base.gc_alloc_count(timed.gcstats),
        gc_s=timed.gctime, compile_s=timed.compile_time, recompile_s=timed.recompile_time))
end

function verify(dir, id, path, stream, source, expected)
    digest = X.checksum(path)
    append_row(joinpath(dir,"hashes.csv"), (; id..., source, file=basename(path),
               bytes=filesize(path), sha256=digest))
    get!(expected, stream, digest) == digest || error("Output mismatch $id $stream $source")
end

function sample(dir, id, cfg, hashes)
    mktempdir() do tmp
        setup = @timed X.setup(cfg)
        sim = @timed X.simulate(setup.value)
        result = sim.value
        result["current_time"] == cfg["end_time"] || error("Incomplete simulation")
        export_all = @timed X.export_csv(cfg, result, tmp)
        for (phase, timing) in (("setup", setup), ("simulation", sim), ("export", export_all))
            record(dir, id, phase, timing)
        end
        names = X.csv_names(cfg)
        for stream in ("mid", "snapshots", "events")
            haskey(names, stream) || continue
            path = joinpath(tmp, names[stream])
            verify(dir, id, path, stream, "aggregate", hashes)
            # Close and hash each stream again on the same immutable output.
            key = Symbol(stream)
            file = @timed X.write_csv(key, result, path)
            record(dir, id, stream, file)
            verify(dir, id, path, stream, "writer", hashes)
        end
        if id.rep == 0
            return final_state(setup.value)
        end
        return nothing
    end
end

function diagnostic(dir, case, cfg, hashes, expected_final)
    c = SchedulerCounts()
    state = X.setup(cfg)
    result = diagnose(state, c)
    @assert result["current_time"] == cfg["end_time"]
    @assert c.enqueued == c.processed + length(state.messages)
    @assert sum(values(c.actions)) == c.processed == c.dequeued
    if isempty(state.messages)
        @assert isnothing(c.cutoff_time)
    else
        next_time = first(last(LOBABMSimulator._head(state.messages)))
        @assert c.cutoff_time == next_time > cfg["end_time"]
    end
    @assert isequal(expected_final, final_state(state))
    mktempdir() do tmp
        X.export_csv(cfg, result, tmp)
        for (stream, name) in X.csv_names(cfg)
            verify(dir, (; case, rep=-1), joinpath(tmp, name), stream, "diagnostic", hashes)
        end
    end
    n = X.counts(result)
    chartists = cfg["save_events"] ? count(e -> e.type in (0,1) && e.order_id > cfg["init_volume"] &&
        state.agents[e.agent_id] isa Chartist, result["events"]) : "unavailable"
    getcount(key) = get(c.actions, key, 0)
    @assert c.decisions + getcount("UPDATE_ORDER") == c.processed
    @assert 0 <= c.tied_decisions <= c.decisions
    @assert iszero(c.tied_decisions) == (c.max_eligible < 2)
    append_row(joinpath(dir, "activity.csv"), (; case, horizon=cfg["end_time"],
        agents=length(state.agents), edges=state.edges, processed=c.processed,
        enqueued=c.enqueued, dequeued=c.dequeued, max_queue=c.max_queue,
        remaining=length(state.messages), self_orders=c.self_orders, propagated=c.propagated,
        market=getcount("MARKET_ORDER"), limit=getcount("LIMIT_ORDER"),
        cancel=getcount("CANCEL_ORDER"), update=getcount("UPDATE_ORDER"),
        ladder=getcount("LADDER_ORDERS"), big=getcount("BIG_ORDER"),
        events=n["events"], submissions=n["submissions"], cancellations=n["cancellations"],
        executions=n["executions"], snapshots=n["snapshots"], chartists, final_state_match=true,
        decisions=c.decisions, tied_decisions=c.tied_decisions, max_eligible=c.max_eligible))
end

function main(args)
    length(args) == 3 || error("CASE NEW_DIR REPS|pilot")
    Threads.nthreads() == 1 || error("Use --threads=1")
    case, output, mode = args
    pilot = mode == "pilot"
    reps = pilot ? 1 : parse(Int, mode)
    reps > 0 || error("Repetitions must be positive")
    dir = abspath(output)
    mkpath(dirname(dir))
    mkdir(dir)
    cfg = workload(case, dir, pilot)
    hashes = Dict{String,String}()
    expected_final = sample(dir, (; case, rep=0), cfg, hashes)
    for rep in 1:reps
        GC.gc()
        sample(dir, (; case, rep), cfg, hashes)
        println("$case completed $rep/$reps")
        flush(stdout)
    end
    GC.gc()
    diagnostic(dir, case, cfg, hashes, expected_final)
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    DesktopStudy.main(ARGS)
end
