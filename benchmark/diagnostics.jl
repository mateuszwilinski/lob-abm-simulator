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
    decisions::Int
    tied_decisions::Int
    max_eligible::Int
end
SchedulerCounts(enqueued, dequeued, processed, max_queue, propagated, self_orders, actions, cutoff) =
    SchedulerCounts(enqueued, dequeued, processed, max_queue, propagated, self_orders, actions, cutoff, 0, 0, 0)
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

# Count dispatches where a choice exists, including FIFO choices. A fixed
# group of k decisions contributes k-1 ties. Settlements never compete.
function _selection_counter(c::SchedulerCounts, ::LOBABMSimulator.EventCalendar)
    return function (entry, rank, eligible, chosen)
        @assert 1 <= chosen <= eligible
        entry.key[2] == 0 && return
        c.decisions += 1
        c.tied_decisions += eligible > 1
        c.max_eligible = max(c.max_eligible, eligible)
    end
end
_selection_counter(observer, queue) = nothing

function diagnose(state, observer, selection=_selection_counter(observer, state.messages))
    return LOBABMSimulator._run_simulation(state.agents, state.book, state.messages, state.params,
                                          observer, selection)
end
