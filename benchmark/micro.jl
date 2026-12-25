module Micro

using ArgParse
using DataStructures: PriorityQueue, dequeue!
using LOBABMSimulator
using StaticArrays: SVector, @MVector
using Statistics: quantile

include("run.jl")
using .DesktopBaseline: Experiments, append_row, graph_input, workload
const LOB = LOBABMSimulator

ns(seconds) = round(Int, seconds * 1e9)

# A fresh fixture, one timed operation or batch, then an untimed check.
function measure(ctx, case, prepare::P, operation::F, check::C;
                 batch=1, work=1, writer=false) where {P,F,C}
    samples = NamedTuple[]
    for rep in 0:ctx.reps
        input = prepare(rep)
        trial = @timed operation(input)
        @assert check(input, trial.value) case
        output_bytes = writer ? filesize(input) : 0
        writer && rm(input)
        rep == 0 && continue
        row = (; ns=ns(trial.time), allocated_bytes=trial.bytes,
               allocations=Base.gc_alloc_count(trial.gcstats), gc_ns=ns(trial.gctime),
               compile_ns=ns(trial.compile_time), output_bytes)
        append_row(joinpath(ctx.dir, "raw.csv"), (; case, rep, batch, work, row...))
        push!(samples, row)
    end
    for metric in keys(first(samples))
        q1, median, q3 = quantile([r[metric] for r in samples], [0.25, 0.5, 0.75])
        append_row(joinpath(ctx.dir, "summary.csv"),
                   (; case, reps=ctx.reps, batch, work, metric, median, q1, q3, iqr=q3-q1))
    end
end

function fixture(n, density=1; packed=false)
    book = Book("ABC", 0.01; id_policy=:increasing)
    agents = Dict{Int,Agent}(i => Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
    id = 0
    for bid in (false, true), i in 1:n, _ in 1:density
        id += 1
        level = packed && !bid && i <= 4 ? 1 : i
        price = (10000 + (bid ? -level : level)) / 100
        order = LimitOrder(price, 1, bid, id, 1, book.symbol)
        seed_order!(book, order, agents; update_quotes=false)
    end
    update_best_bid!(book)
    update_best_ask!(book)
    return (; book, agents, buy=MarketOrder(4, true, id+1, 2, book.symbol),
            sim=Dict{Any,Any}("current_time"=>1), params=Dict{Any,Any}("save_events"=>false))
end

function matching(ctx)
    for (name, packed) in (("single", true), ("across", false))
        measure(ctx, "match_$name", _ -> fixture(64; packed),
            x -> pass_order!(x.book, x.buy, x.agents, x.sim, x.params),
            (x, msgs) -> get_size(x.buy) == 0 && x.book.best_ask == 100.05 &&
                         [m["order_id"] for m in msgs] == 1:4 &&
                         all(i -> !haskey(x.agents[1].orders, i), 1:4); work=4)
    end
    measure(ctx, "cancel_best", _ -> fixture(64),
        x -> cancel_order!(x.agents[1].orders[1], x.book, x.agents[1], x.sim, x.params),
        (x, _) -> x.book.best_ask == 100.02 && !haskey(x.agents[1].orders, 1))
    for n in (64, 1000)
        b = fixture(n).book
        measure(ctx, "best_ask_n$n", _ -> (b.best_ask = NaN; b),
                update_best_ask!, (x, _) -> x.best_ask == 100.01; work=n)
    end
end

function queue(ctx, state)
    msgs = Dict[]
    for a in values(state.agents)
        append!(msgs, LOB.initiate!(a, state.book, state.params, LOB.agent_streams(17, a)))
    end
    @assert length(msgs) == 3000
    # Drain a fresh reference directly. Copying a PriorityQueue can reorder ties.
    reference = PriorityQueue()
    LOB.add_new_msgs!(reference, msgs)
    expected = [dequeue!(reference) for _ in eachindex(msgs)]
    queue_batches(ctx, "legacy", PriorityQueue, msgs, expected)
    # Raw calendar pops are stable at ties. They do not sample a trading winner.
    raw = sort(msgs; by=m -> (m["activation_time"], m["activation_priority"]), alg=Base.Sort.MergeSort)
    queue_batches(ctx, "calendar", EventCalendar, msgs, raw)
end

function queue_batches(ctx, name, ::Type{Q}, msgs, expected) where Q
    initial, extra = msgs[1:2808], msgs[2809:end]
    function prefill(ms)
        q = Q()
        LOB.add_new_msgs!(q, ms)
        return q
    end
    function check_remaining(q, removed)
        length(q) == length(expected) - removed || return false
        for i in (removed + 1):length(expected)
            LOB._remove_head!(q) === expected[i] || return false
        end
        return isempty(q)
    end
    measure(ctx, "enqueue_$name", _ -> prefill(initial), q -> LOB.add_new_msgs!(q, extra),
            (q, _) -> check_remaining(q, 0); batch=192, work=192)
    function pop_batch!(q)
        for _ in 1:192
            LOB._remove_head!(q)
        end
    end
    measure(ctx, "dequeue_$name", _ -> prefill(msgs), pop_batch!,
            (q, _) -> check_remaining(q, 192); batch=192, work=192)
end

function network(ctx, tmp)
    for case in ("B", "D")
        path = haskey(ENV, "LOB_REFERENCE") ?
            joinpath(ENV["LOB_REFERENCE"], case, "network_$case.csv") : graph_input(case, tmp).path
        cfg = workload(case, "smoke", "default", (; path))
        state = Experiments.setup(cfg)
        @assert state.edges == 4000
        case == "B" && queue(ctx, state)
        agent = argmax(a -> length(a.neighbors), values(state.agents))
        degree = length(agent.neighbors)
        @assert case == "B" ? degree == 8 : degree > 8
        msg = LOB.initiate!(agent, state.book, state.params, LOB.agent_streams(17, agent))[2]
        msg["is_bid"] = true
        reset = _ -> (agent, msg, LOB.agent_streams(17, agent))
        for (name, calendar) in (("legacy", false), ("calendar", true))
            send = x -> sum(length(LOB.msgs_to_neigbors(x[1], x[2], calendar, x[3])) for _ in 1:128)
            replies = send(reset(0))
            @assert replies > 0
            measure(ctx, "propagate_$(name)_$(case)_degree$degree", reset, send,
                    (_, y) -> y == replies; batch=128, work=replies)
        end
    end
end

# Independent probes of expressions in market_state.jl. These costs overlap
# the whole extraction and must not be added to it.
collect_prices(b) = (collect(keys(b.asks)), collect(keys(b.bids)))
sort_prices(p) = (sort(p[1]), sort(p[2]; rev=true))

function volume(b, prices, d)
    total = 0
    for i in 1:d
        total += sum(get_size(o) for o in b.asks[prices[1][i]])
        total += sum(get_size(o) for o in b.bids[prices[2][i]])
    end
    return total
end

function assemble(d)
    ap = @MVector fill(NaN, d)
    av = @MVector zeros(Int, d)
    bp = @MVector fill(NaN, d)
    bv = @MVector zeros(Int, d)
    return Snapshot(SVector(ap), SVector(av), SVector(bp), SVector(bv))
end

function store_batch(x)
    for _ in 1:128
        LOB.save_snapshot!(x.sim, x.snapshot)
    end
end

function snapshots(ctx)
    for (n, density) in ((10, 1), (100, 1), (1000, 1), (100, 20))
        b = fixture(n, density).book
        prices = collect_prices(b)
        sorted = sort_prices(prices)
        if density == 1
            measure(ctx, "collect_n$n", _ -> b, collect_prices,
                    (_, y) -> y == prices; work=2n)
            measure(ctx, "sort_n$n", _ -> prices, sort_prices,
                    (_, y) -> y == sorted; work=2n)
        end
        for d in (1, 5, 10)
            suffix = "n$(n)_d$(d)_density$density"
            measure(ctx, "snapshot_$suffix", _ -> (b, d), x -> take_snapshot(x...),
                (_, s) -> s.ask_prices == sorted[1][1:d] && s.bid_prices == sorted[2][1:d] &&
                          all(==(density), s.ask_volumes) && all(==(density), s.bid_volumes);
                work=2d)
            measure(ctx, "volume_$suffix", _ -> (b, sorted, d), x -> volume(x...),
                    (_, y) -> y == 2d*density; work=2d*density)
        end
    end
    for d in (1, 5, 10)
        measure(ctx, "construct_d$d", _ -> d, assemble,
                (_, y) -> y isa Snapshot{d} && all(isnan, y.ask_prices))
        snapshot = take_snapshot(fixture(100).book, d)
        measure(ctx, "store_d$d",
                _ -> (; sim=Dict{Any,Any}("snapshots"=>Snapshot[]), snapshot), store_batch,
                (x, _) -> length(x.sim["snapshots"]) == 128 && all(==(snapshot), x.sim["snapshots"]);
                batch=128, work=128)
    end
end

function writers(ctx, tmp)
    cfg = workload("F", "smoke", "snapshots", nothing)
    cfg["end_time"] = 10000
    result = Experiments.simulate(Experiments.setup(cfg))
    data = Dict{Any,Any}(k => result[k][1:1000] for k in ("mid_price", "events", "snapshots"))
    for (kind, fields) in ((:mid, 1), (:events, 9), (:snapshots, 40))
        measure(ctx, "csv_$kind", i -> joinpath(tmp, "$kind-$i.csv"),
                path -> Experiments.write_csv(kind, data, path),
                (path, _) -> countlines(path) == 1000 && length(split(readline(path), ',')) == fields;
                writer=true, work=1000)
    end
end

function main(args)
    s = ArgParseSettings(description="Run small, resettable simulator operations.")
    @add_arg_table! s begin
        "--out"
            required = true
        "--reps"
            arg_type = Int
            default = 51
            range_tester = x -> x > 0
    end
    opts = parse_args(args, s)
    Threads.nthreads() == 1 || error("Use --threads=1")
    ctx = (; dir=abspath(opts["out"]), reps=opts["reps"])
    mkpath(dirname(ctx.dir))
    mkdir(ctx.dir)
    mktempdir() do tmp
        matching(ctx)
        network(ctx, tmp)
        snapshots(ctx)
        writers(ctx, tmp)
    end
    println("Microbenchmarks saved in ", ctx.dir)
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    Micro.main(ARGS)
end
