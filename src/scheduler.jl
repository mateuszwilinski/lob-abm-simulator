const SCHEDULER_TYPES = (MarketMaker, MarketTaker, Chartist, Fundamentalist, NoiseTrader, NetTrader)

# ASCII "SCHEDULE". XOR is a bijection on nonnegative Int64 seeds.
const TIE_DOMAIN = Int(0x5343484544554c45)

function scheduler_settings(table, seed)
    seed isa Int && seed >= 0 || throw(ArgumentError("seed must be a nonnegative Int"))
    table isa AbstractDict || throw(ArgumentError("scheduler must be a table"))
    for name in keys(table)
        name isa String && name in ("tie_break", "tie_seed", "agent_priority") ||
            throw(ArgumentError("Unknown scheduler field '$name'"))
    end
    mode = get(table, "tie_break", "random")
    mode isa String && mode in ("random", "fifo") ||
        throw(ArgumentError("scheduler.tie_break must be random or fifo"))
    tie_seed = get(table, "tie_seed", xor(seed, TIE_DOMAIN))
    tie_seed isa Int && tie_seed >= 0 ||
        throw(ArgumentError("scheduler.tie_seed must be a nonnegative Int"))
    overrides = get(table, "agent_priority", Dict())
    overrides isa AbstractDict || throw(ArgumentError("scheduler.agent_priority must be a table"))
    ranks = Dict(string(nameof(T)) => 0 for T in SCHEDULER_TYPES)
    for (name, rank) in overrides
        name isa String && haskey(ranks, name) ||
            throw(ArgumentError("Unknown scheduler agent type '$name'"))
        rank isa Int || throw(ArgumentError("Rank for $name must be an Int"))
        ranks[name] = rank
    end
    return (; tie_break=mode, tie_seed, explicit=haskey(table, "tie_seed"), agent_priority=ranks)
end

function scheduler_metadata(table, seed)
    s = scheduler_settings(table, seed)
    return Dict("version"=>"activation-v1", "tie_break"=>s.tie_break,
                "agent_priority"=>s.agent_priority, "tie_seed"=>s.tie_seed,
                "explicit"=>s.explicit, "generator"=>"Random.Xoshiro",
                "derivation"=>s.explicit ? "explicit" : "xor-0x5343484544554c45-v1")
end

function _scheduler(q::EventCalendar, agents, params)
    settings = scheduler_settings(get(params, "scheduler", Dict()), get(params, "seed", 0))
    ranks = Dict{Int,Int}()
    for T in SCHEDULER_TYPES
        rank = settings.agent_priority[string(nameof(T))]
        iszero(rank) && continue
        for (id, agent) in agents
            agent isa T && (ranks[id] = rank)
        end
    end
    q.rng = Xoshiro(settings.tie_seed)
    return (; ranks, random=settings.tie_break == "random")
end

function _scheduler(::PriorityQueue, agents, params)
    haskey(params, "scheduler") &&
        throw(ArgumentError("scheduler settings require EventCalendar"))
    return nothing
end

_rank(ranks, e) = isempty(ranks) || e.key[2] == 0 ? 0 : get(ranks, e.message["recipient"], 0)

# The buffer is in raw order. Equal (rank, priority) decisions therefore appear
# in relative insertion order, even after a removal or an immediate reply.
function _winner(q, policy)
    active, ranks = q.active, policy.ranks
    best, count = 1, 0
    rank, priority = 0, 0
    for (i, entry) in enumerate(active)
        p = entry.key[2]
        p == 0 && return (i, 0, 1, 1) # first pending settlement, regardless of ranks
        r = _rank(ranks, entry)
        if count == 0 || (r, p) < (rank, priority)
            best, count, rank, priority = i, 1, r, p
        elseif (r, p) == (rank, priority)
            count += 1
        end
    end
    choice = policy.random && count > 1 ? rand(q.rng, 1:count) : 1
    seen = 1
    while seen < choice
        best += 1
        e = active[best]
        seen += e.key[2] == priority && _rank(ranks, e) == rank
    end
    return (best, rank, count, choice)
end

# Only pull work at the due timestamp. A singleton bypasses the buffer.
function _take!(q::EventCalendar, policy, selection)
    if isempty(q.active)
        e = pop!(q.heap)
        if isempty(q.heap) || first(q.heap).key[1] != e.key[1]
            selection === nothing || selection(e, _rank(policy.ranks, e), 1, 1)
            return e.message
        end
        push!(q.active, e)
        while !isempty(q.heap) && first(q.heap).key[1] == e.key[1]
            push!(q.active, pop!(q.heap))
        end
    end
    i, rank, eligible, chosen = _winner(q, policy)
    entry = popat!(q.active, i)
    selection === nothing || selection(entry, rank, eligible, chosen)
    return entry.message
end

_take!(q::PriorityQueue, ::Nothing, ::Nothing) = dequeue!(q)
