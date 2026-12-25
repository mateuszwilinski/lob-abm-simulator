module WorkloadProfile

using Profile
using LOBABMSimulator
include("run.jl")
using .DesktopBaseline: Experiments, append_row

# Target roughly 1–2 thousand CPU stacks or 10–16 thousand allocation samples.
# Rates use the previous allocation counts, not a timer around instrumented code.
const SIMULATION = Dict("B" => (5, .0035), "D" => (2, .0014), "E" => (8, .007),
                        "E10" => (2, .002), "F" => (1, .0008))
const EXPORT = Dict("E" => (2, .00045), "E10" => (2, .0003), "F" => (2, .0004))

function capture(mode, rate, f::F, args...) where F
    if mode == "cpu"
        return Profile.@profile f(args...)
    elseif mode == "alloc"
        return Profile.Allocs.@profile sample_rate=rate f(args...)
    end
    return f(args...)
end

# One bucket per stack. Prefer specific nested operations over their callers.
function category(stack, phase)
    if phase == "export"
        for f in stack
            f.func == :save_events_to_csv && return "events"
            f.func == :save_snapshots_to_csv && return "snapshots"
            f.func == :writedlm && return "mid"
        end
        return "other"
    end
    for f in stack
        file = basename(String(f.file))
        if f.func == :take_snapshot
            # Source lines in src/market_state.jl. Collection and sort share a line.
            if f.line in (31, 32)
                any(s -> s.func == :collect, stack) && return "snapshot_collect"
                any(s -> occursin("sort", String(s.func)), stack) && return "snapshot_sort"
                return "snapshot_collect_or_sort"
            end
            f.line in (38, 45) && return "snapshot_volume"
            return "snapshot_build"
        end
        f.func == :save_snapshot! && return "snapshot_store"
        file == "model_rng.jl" && return "model_streams"
        f.func == :msgs_to_neigbors && return "propagation"
        f.func == :self_msg && return "self_message"
        if file == "priorityqueue.jl"
            return any(s -> s.func == :hash, stack) ? "queue_hash" : "queue_legacy"
        elseif file == "scheduler.jl"
            return f.func in (:_take!, :_winner, :_rank) ? "queue_selection" : "queue_setup"
        elseif f.func in (:add_new_msgs!, :_head, :_remove_head!, :_schedule!)
            return "queue_wrapper"
        elseif file in ("event_calendar.jl", "binary_heap.jl", "arrays_as_heaps.jl") ||
               f.func in (:heappush!, :heappop!, :percolate_up!, :percolate_down!)
            return "queue_calendar"
        end
        file == "saving_data.jl" && return "events"
        file == "books.jl" && return "book"
        file == "changing_order.jl" && return "cancel_modify"
        file == "handling_order.jl" && return "order_handling"
        file == "budget.jl" && return "budget"
        f.func in (:action!, :initiate!) && return "strategy"
        f.func == :fill_mid_price! && return "mid"
        file == "simulation.jl" && return "scheduler"
    end
    return "other"
end

function accumulate_stack!(frames, groups, stack, bytes, phase)
    filter!(f -> !f.from_c, stack)
    bucket = get!(groups, category(stack, phase), zeros(Int, 2))
    bucket[1] += 1
    bucket[2] += bytes
    # Julia self = innermost non-C frame. Recursive occurrences count once.
    if isempty(stack)
        row = get!(frames, ("none", "no_julia_frame", 0), zeros(Int, 4))
        row .+= (1, bytes, 1, bytes)
    end
    seen = Set{Tuple{String,String,Int}}()
    for (i, f) in enumerate(stack)
        key = (basename(String(f.file)), String(f.func), f.line)
        key in seen && continue
        push!(seen, key)
        row = get!(frames, key, zeros(Int, 4))
        if i == 1
            row[1] += 1
            row[2] += bytes
        end
        row[3] += 1
        row[4] += bytes
    end
end

function summarize(dir, id, repetitions, rate)
    frames = Dict{Tuple{String,String,Int},Vector{Int}}()
    groups = Dict{String,Vector{Int}}()
    cpu = id.mode == "cpu"
    sleeping = 0
    if cpu
        data, locations = Profile.retrieve()
        # Julia 1.12 Profile: leaf-first IPs, four metadata fields and two zeroes.
        start = 1
        for i in eachindex(data)
            Profile.is_block_end(data, i) || continue
            if data[i - Profile.META_OFFSET_SLEEPSTATE] == 1
                stack = [f for j in start:(i - Profile.nmeta - 2) for f in locations[data[j]]]
                accumulate_stack!(frames, groups, stack, 0, id.phase)
            else
                sleeping += 1
            end
            start = i + 1
        end
        start == length(data) + 1 || error("Partial CPU backtrace")
    else
        sampled = Profile.Allocs.fetch()
        Profile.Allocs.clear()
        for a in sampled.allocs
            accumulate_stack!(frames, groups, a.stacktrace, a.size, id.phase)
        end
    end
    isempty(groups) && error("No active samples")
    if id.phase == "simulation" && !any(k -> startswith(k, "queue_"), keys(groups))
        @warn "No queue frames identified. Queue cost is unavailable. Check sampling and frame attribution."
    end
    samples, bytes = sum(values(groups))
    append_row(joinpath(dir, "profiles.csv"),
               (; id..., repetitions, samples, bytes, sleeping, delay_s=cpu ? Profile.init()[2] : 0,
                sample_rate=cpu ? 0 : rate, buffer_full=cpu ? Profile.is_buffer_full() : "n/a"))
    for (group, (n, b)) in sort(collect(groups); by=p -> -last(p)[1])
        append_row(joinpath(dir, "categories.csv"), (; id..., group, samples=n, bytes=b))
    end
    for ((file, func, line), (self, self_bytes, inclusive, inclusive_bytes)) in
            sort(collect(frames); by=p -> -last(p)[3])
        # Generated Julia function names can contain commas or quotes.
        name = replace(func, ',' => '_', '"' => '_', '\n' => '_')
        append_row(joinpath(dir, "frames.csv"), (; id..., file, name, line,
                   self, self_bytes, inclusive, inclusive_bytes))
    end
end

# Compact unoptimized inference evidence for the types observed in a real run.
function inference(io, state, result)
    L = LOBABMSimulator
    (; agents, book, messages, params) = state
    msg = first(L._head(messages))
    agent = agents[msg["recipient"]]
    function inspect(f, args...)
        sig = Tuple{map(typeof, args)...}
        ir, ret = only(code_typed(f, sig; optimize=false))
        println(io, f, " ", sig, " -> ", ret)
        for (slot, T) in zip(ir.slotnames, ir.slottypes)
            isempty(String(slot)) && continue
            isconcretetype(T) || println(io, "  ", slot, " :: ", T)
        end
    end
    inspect(L._head, messages)
    inspect(L._remove_head!, messages)
    inspect(L.add_new_msgs!, messages, Dict[msg])
    inspect(L._scheduler, messages, agents, params)
    if messages isa EventCalendar
        # Construct only the policy on a fresh calendar. Preserve the observed
        # queue, its pending entries and the post-run tie RNG state.
        policy = L._scheduler(EventCalendar(), agents, params)
        inspect(L._take!, messages, policy, nothing)
        inspect(L._winner, messages, policy)
        inspect(push!, messages, msg)
        inspect(pop!, messages)
    else
        inspect(L._take!, messages, nothing, nothing)
        inspect(L.dequeue!, messages)
        inspect(L.enqueue!, messages, msg, last(peek(messages)))
    end
    inspect(getindex, msg, "activation_time")
    inspect(getindex, msg, "activation_priority")
    inspect(getindex, agents, agent.id)
    inspect(getindex, params, "levels")
    streams = L.agent_streams(params["seed"], agent)
    inspect(L.agent_streams, params["seed"], agent)
    inspect(L.initiate!, agent, book, params, streams)
    if agent isa NetTrader
        calendar = messages isa EventCalendar
        inspect(L.action!, agent, book, agents, params, result, msg, calendar, streams, nothing)
        inspect(L.msgs_to_neigbors, agent, msg, calendar, streams)
        inspect(L.self_msg, msg, agent.limit_rate, streams.limit_clock)
    else
        inspect(L.action!, agent, book, agents, params, result, msg, streams, nothing)
    end
    for k in ("events", "snapshots")
        haskey(result, k) || continue
        inspect(getindex, result[k], 1)
        println(io, "  observed ", typeof(first(result[k])))
    end
    haskey(result, "snapshots") && inspect(take_snapshot, book, params["levels"])
end

function sample(dir, id, rep, cfg, rate)
    mktempdir() do tmp
        mode = rep == 0 ? "warm" : id.mode
        state = Experiments.setup(cfg)
        result = capture(id.phase == "simulation" ? mode : "off", rate, Experiments.simulate, state)
        result["current_time"] == cfg["end_time"] || error("Short run")
        capture(id.phase == "export" ? mode : "off", rate, Experiments.export_csv, cfg, result, tmp)
        if mode == "inference"
            open(io -> inference(io, state, result), joinpath(dir, "inference.txt"), "w")
        end
        digests = Dict{String,String}()
        for file in readdir(tmp)
            path = joinpath(tmp, file)
            digests[file] = Experiments.checksum(path)
            append_row(joinpath(dir, "hashes.csv"), (; id..., rep, file, bytes=filesize(path), sha256=digests[file]))
        end
        digests
    end
end

function main(args)
    Threads.nthreads() == 1 || error("Use --threads=1")
    length(args) in (4, 5) || error("CASE simulation|export cpu|alloc|inference NEW_DIR [REPS_OR_RATE]")
    case, phase, mode, dir = args
    phase in ("simulation", "export") && mode in ("cpu", "alloc", "inference") || error("Unknown target")
    count, rate = (phase == "simulation" ? SIMULATION : EXPORT)[case]
    if length(args) == 5
        mode == "alloc" ? (rate = parse(Float64, args[5])) : (count = parse(Int, args[5]))
    end
    0 < rate <= .01 && count > 0 || error("Use a positive count and allocation rate in (0, 0.01]")
    repetitions = mode == "cpu" ? count : 1
    dir = abspath(dir)
    mkpath(dirname(dir))
    mkdir(dir)
    graph = case in DesktopBaseline.NETWORKS ? DesktopBaseline.graph_input(case, dir) : nothing
    if graph !== nothing && haskey(ENV, "LOB_REFERENCE")
        original = joinpath(ENV["LOB_REFERENCE"], case, basename(graph.path))
        Experiments.checksum(original) == graph.hash || error("Network mismatch for $case")
    end
    cfg = DesktopBaseline.workload(case, "standard", "default", graph)
    id = (; case, phase, mode)
    expected = sample(dir, id, 0, cfg, rate)
    mode == "cpu" && Profile.init(n=1_000_000, delay=.001)
    mode == "cpu" && Profile.clear()
    mode == "alloc" && Profile.Allocs.clear()
    for rep in 1:repetitions
        GC.gc()
        observed = sample(dir, id, rep, cfg, rate)
        observed == expected || error("Output differs from warm-up, see hashes.csv")
    end
    GC.gc()
    mode == "inference" || summarize(dir, id, repetitions, rate)
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    WorkloadProfile.main(ARGS)
end
