# Allocation can leave gaps (e.g. a NetTrader with insufficient budget).
# The book registers only orders that actually reach the engine.
function next_order_id!(simulation)
    id = get(simulation, "last_id", nothing)
    id isa Int && id >= 0 || throw(ArgumentError("last_id must be a nonnegative Int"))
    simulation["last_id"] = Base.checked_add(id, 1)
end

"""
    fill_mid_price!(simulation, new_time, book)

Fill completed midpoint slots from the current time through `new_time`, inclusive.
"""
function fill_mid_price!(simulation::Dict, new_time::Int64, book::Book)
    simulation["mid_price"][simulation["current_time"]:new_time] .= mid_price(book)
end

"""
    run_simulation(agents, book, messages, params)

Run the agents on `book` using an `EventCalendar` or an ascending
`DataStructures.PriorityQueue` with priorities matching each message's
`(activation_time, activation_priority)`. The legacy queue requires unique
dictionary keys and native `Int` values in both message fields and stored
priority pairs. Ordinary `PriorityQueue()` works. Typed queues that convert
these fields to `Float64`, `UInt64` or `Int32` are unsupported.
Both queues are used in place, including preloaded messages.
Each built-in strategy with a `Budget` sizes its proposals against its own
free assets. Passive credits become available when their updates run.
The agents, book and queue are mutated. Use fresh instances for independent runs.

Built-in traders use private model-rng-v1 streams derived from the nonnegative
native Int `params["seed"]` (default 0), trader ID and draw role. The default
RNG is untouched. Custom agents are responsible for their own randomness.

An `EventCalendar` delivers priority-zero replies in emission order, then
chooses the lowest recipient type rank and the lowest decision priority.
Set `params["scheduler"]` to a dictionary with optional `"agent_priority"`
(type name to native integer rank, default zero), `"tie_break"` (`"random"`
or `"fifo"`) and `"tie_seed"` (nonnegative native integer). Random ties
use a dedicated Xoshiro seeded from the explicit tie seed or the simulation
seed (default 0) XOR 0x5343484544554c45. A legacy queue uses its own tie
order and does not accept a scheduler table.

The parameter dictionary supplies `"initial_time"`, `"end_time"`, `"first_id"`
(the initial order ID counter), `"fundamental_dynamics"` and `"save_events"`.
The counter starts at or above the highest accepted ID, or zero for an
empty book. Strategy allocations increment before submission, so gaps are legal.
Reusing a book preserves its original ID history and ownership binding.
When saving events, set `"snapshots"` and specify `"levels"` if snapshots are enabled.
The result contains the mid-price series, current time, last ID and any requested recordings.

The time bounds must be native `Int` values with `1 ≤ initial_time ≤ end_time`.
All activations through `end_time`, including replies at that time, run before
returning. Later messages remain queued. The returned clock is `end_time`
even when the queue empties earlier. Midpoints use absolute time indices and
reflect the final book at each time. Slots before `initial_time` remain NaN.
"""
function run_simulation(agents::Dict{Int64, Agent}, book::Book,
                        messages::Union{EventCalendar,PriorityQueue}, params::Dict)
    return _run_simulation(agents, book, messages, params, nothing)
end

# The private observer is specialized away for ordinary runs. Only completed
# actions count as processed, including those returning no new messages.
# :cutoff observes the first future message without removing it.
# Optional selection diagnostics run after removal, before the handler.
function _run_simulation(agents, book, messages, params, observer, selection=nothing;
                         inputs=nothing, capture=nothing)
    start = get(params, "initial_time", nothing)
    stop = get(params, "end_time", nothing)
    start isa Int && stop isa Int && 1 <= start <= stop ||
        throw(ArgumentError("Expected Int bounds with 1 ≤ initial_time ≤ end_time"))

    counter = get(params, "first_id", nothing)
    counter isa Int && counter >= book.highest_id ||
        throw(ArgumentError("first_id must be an Int covering all accepted IDs (>= $(book.highest_id))"))

    streams = model_streams(get(params, "seed", 0), agents)
    capture === nothing || capture(streams)
    policy = _scheduler(messages, agents, params)

    # initiate simulation state dictionary
    simulation = Dict()
    simulation["mid_price"] = fill(NaN, stop)
    simulation["current_time"] = start
    simulation["last_id"] = counter
    if get(params, "save_events", nothing) === true
        simulation["events"] = Vector{Event}()
        if get(params, "snapshots", nothing) === true
            simulation["snapshots"] = Vector{Snapshot}()
        end
    end

    check_recording(simulation, params; submission=true)
    isnothing(book.registry) && bind_empty!(book, agents)
    book.registry === agents || throw(ArgumentError("Different owner registry"))
    if book.ledger !== nothing
        length(book.ledger.owners) == length(agents) || throw(ArgumentError("Changed owner registry"))
        for (id, agent) in agents
            check_binding(book.ledger, agent, id)
        end
    end
    book.seeding = false

    # initiate agents
    for (id, agent) in agents
        new_msgs = initiate!(agent, book, params, streams[id])
        if inputs !== nothing
            for m in new_msgs
                inputs(:start, id, m["action"], 0, m["activation_time"], ())
            end
        end
        add_new_msgs!(messages, new_msgs)
    end

    observer === nothing || observer(:initial, nothing, length(messages), length(messages))
    # Replies can take precedence over a waiting decision, even at the horizon.
    while !isempty(messages)
        head = _head(messages)
        time = first(last(head))
        if time > stop
            observer === nothing || observer(:cutoff, first(head), 0, length(messages))
            break
        elseif time < simulation["current_time"]
            error("Message activation time is in the past.")
        end
        msg = _take!(messages, policy, selection)
        if time > simulation["current_time"]
            fill_mid_price!(simulation, time - 1, book)
            simulation["current_time"] = time
        end

        # activate agent according to the priority message
        id = msg["recipient"]
        agent = agents[id]
        new_msgs = if agent isa NetTrader
            action!(agent, book, agents, params, simulation, msg, messages isa EventCalendar, streams[id], inputs)
        else
            action!(agent, book, agents, params, simulation, msg, streams[id], inputs)
        end
        enqueue_replies!(messages, new_msgs, book.ledger)
        observer === nothing || observer(:processed, msg, length(new_msgs), length(messages))
    end
    fill_mid_price!(simulation, stop, book)
    simulation["current_time"] = stop

    return simulation
end
