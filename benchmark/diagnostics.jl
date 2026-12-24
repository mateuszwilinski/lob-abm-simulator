# Observer for a separate, untimed pass through the package's simulation loop.
mutable struct SchedulerCounts
    enqueued::Int
    dequeued::Int
    processed::Int
    max_queue::Int
    propagated::Int
    self_orders::Int
    actions::Dict{String,Int}
    cutoff_time::Union{Nothing,Int}
end
SchedulerCounts() = SchedulerCounts(0, 0, 0, 0, 0, 0, Dict{String,Int}(), nothing)

function (c::SchedulerCounts)(stage, msg, added, depth)
    if stage == :cutoff
        @assert isnothing(c.cutoff_time) && added == 0 && depth == c.enqueued - c.dequeued
        c.cutoff_time = msg["activation_time"]
        return
    end
    c.max_queue = max(c.max_queue, depth)
    c.enqueued += added
    stage == :initial && return
    @assert stage == :processed
    c.dequeued += 1
    c.processed += 1
    key = msg["action"]
    c.actions[key] = get(c.actions, key, 0) + 1
    if key in ("LIMIT_ORDER", "MARKET_ORDER") && haskey(msg, "info")
        if isnothing(msg["info"])
            c.self_orders += 1
        else
            c.propagated += 1
        end
    end
end

function diagnose(state, counts)
    return LOBABMSimulator._run_simulation(state.agents, state.book, state.messages, state.params, counts)
end
