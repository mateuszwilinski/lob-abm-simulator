module SchedulerReference

using LOBABMSimulator
using Random: Xoshiro

struct Request
    seq::Int
    time::Int
    priority::Int
    rank::Int
    parent::Bool
    msg::Dict{String,Any}
end

# The vector is always in insertion order. Updates take the first slot in
# emission order. Only genuine decision ties use the separate choice stream.
function choose(live, rng, random)
    t = minimum(x -> x.time, live)
    update = findfirst(x -> x.time == t && x.priority == 0, live)
    isnothing(update) || return (update, 1, 1)
    rank = minimum(x.rank for x in live if x.time == t)
    priority = minimum(x.priority for x in live if x.time == t && x.rank == rank)
    eligible = findall(x -> x.time == t && x.rank == rank && x.priority == priority, live)
    n = length(eligible)
    index = random && n > 1 ? rand(rng, 1:n) : 1
    return eligible[index], n, index
end

raw_key(x) = (x.time, x.priority, x.seq)

function check_pending(q, live)
    @assert length(q) == length(live)
    # Inspect the two stores for membership only. Use a linear minimum for
    # raw peek order, independent of both heap layout and policy selection.
    remaining = Dict(x.seq => x for x in live)
    for entry in Iterators.flatten((q.active, q.heap.valtree))
        x = pop!(remaining, entry.sequence)
        @assert entry.message === x.msg && entry.key == (x.time, x.priority)
    end
    @assert isempty(remaining)
    if !isempty(live)
        next = argmin(raw_key, live)
        @assert first(first(q)) === next.msg && last(first(q)) == (next.time, next.priority)
    end
end

"""Replay a bounded script. A shorter count reproduces the same command prefix."""
function trial(seed, count)
    mode = isodd(seed) ? "random" : "fifo"
    script, choices = Xoshiro(100_000 + seed), Xoshiro(seed)
    agents = Dict{Int,Agent}(1 => MarketMaker(1, 5.0, 0, 1.0, 1),
                             2 => MarketTaker(2, 5.0, 2, 1.0, 2, 1, 1.0),
                             3 => NoiseTrader(3, 5.0, 5.0, 5.0, 1.0, 1, 1.0),
                             4 => MarketMaker(4, 9.0, 1, 0.5, 2))
    ranks = (-2, 2, 0, -2)
    settings = Dict("tie_break" => mode, "tie_seed" => seed,
                    "agent_priority" => Dict("MarketMaker" => -2, "MarketTaker" => 2))
    q = EventCalendar()
    live = Request[]
    seq = 0
    function schedule(time, priority, id, parent=false)
        seq += 1
        msg = Dict{String,Any}("activation_time" => time, "activation_priority" => priority,
                               "recipient" => id, "action" => (priority == 0 ? "UPDATE_ORDER" : "decide"))
        rank = priority == 0 ? 0 : ranks[id]
        push!(live, Request(seq, time, priority, rank, parent, msg))
        push!(q, msg)
    end

    # Two indistinguishable future payloads remain throughout every script.
    for _ in 1:2
        schedule(typemax(Int), 1, 3)
    end
    policy = LOBABMSimulator._scheduler(q, agents, Dict("scheduler" => settings))
    updates = tied = children = 0
    duplicates = 1
    time = 0
    for step in 1:count
        try
            # Only the original decisions can spawn children. Refill once a
            # batch drains so each script stays small even in the long replay.
            if length(live) == 2
                for _ in 1:6
                    t = time + rand(script, 1:3)
                    p = rand(script, (1, 1, 2, 7))
                    id = rand(script, 1:4)
                    schedule(t, p, id, true)
                    schedule(t, p, id, true)
                    duplicates += 1
                end
            end
            check_pending(q, live)
            @assert rand(copy(q.rng), UInt64) == rand(copy(choices), UInt64)
            i, n, index = choose(live, choices, mode == "random")
            x = live[i]
            @assert x.time >= time
            time = x.time
            calls = Ref(0)
            function selected(entry, rank, eligible, chosen)
                calls[] += 1
                @assert entry.sequence == x.seq && entry.message === x.msg
                @assert (rank, eligible, chosen) == (x.rank, n, index)
            end
            actual = LOBABMSimulator._take!(q, policy, selected)
            @assert calls[] == 1 && actual === x.msg
            deleteat!(live, i)
            updates += x.priority == 0
            tied += n > 1
            if x.parent
                for _ in 1:rand(script, 0:2)
                    schedule(time, 0, rand(script, 1:4))
                    children += 1
                end
                if rand(script, Bool)
                    schedule(time, rand(script, 1:2), rand(script, 1:4))
                    children += 1
                end
            end
            check_pending(q, live)
        catch
            @error "Replay SchedulerReference.trial($seed, $step)" mode time live
            rethrow()
        end
    end
    remaining = length(live)
    for x in sort(live; by=raw_key)
        @assert first(first(q)) === x.msg && pop!(q) === x.msg
    end
    @assert isempty(q) && rand(copy(q.rng), UInt64, 4) == rand(choices, UInt64, 4)
    return (; seed, mode, processed=count, updates, tied, draws=mode == "random" ? tied : 0,
            children, duplicates, remaining)
end

end
