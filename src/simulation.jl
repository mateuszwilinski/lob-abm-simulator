# Allocation can leave gaps (e.g. a NetTrader with insufficient budget).
# The book registers only orders that actually reach the engine.
function next_order_id!(simulation)
    id = get(simulation, "last_id", nothing)
    id isa Int && id >= 0 || throw(ArgumentError("last_id must be a nonnegative Int"))
    simulation["last_id"] = Base.checked_add(id, 1)
end

"""
    add_new_msgs(messages, new_msgs)

Add "new_msgs" to the messages queue with priority equal
to "activation_time" field for a given new message.
"""
function add_new_msgs!(messages::PriorityQueue, new_msgs::Vector{Dict})
    for msg in new_msgs
        enqueue!(messages, msg, (msg["activation_time"], msg["activation_priority"]))
    end
end

"""
    update_mid_price!(simulation, new_time, book)

Update the mid price state in the simulation state dictionary.
"""
function fill_mid_price!(simulation::Dict, new_time::Int64, book::Book)
    simulation["mid_price"][simulation["current_time"]:new_time] .= mid_price(book)
end

"""
    run_simulation(agents, book, messages, params)

Run the agents on `book` using a `DataStructures.PriorityQueue` of messages.
The agents, book and queue are mutated. Use fresh instances for independent runs.

The parameter dictionary supplies `"initial_time"`, `"end_time"`, `"first_id"`
(the initial order ID counter), `"fundamental_dynamics"` and `"save_events"`.
The counter starts at or above the highest accepted ID, or zero for an
empty book. Strategy allocations increment before submission, so gaps are legal.
Reusing a book preserves its original ID history and ownership binding.
When saving events, set `"snapshots"` and specify `"levels"` if snapshots are enabled.
The result contains the mid-price series, current time, last ID and any requested recordings.
"""
function run_simulation(agents::Dict{Int64, Agent}, book::Book,
                        messages::PriorityQueue, params::Dict)
    return _run_simulation(agents, book, messages, params, nothing)
end

# The private observer is specialized away for ordinary runs. Only completed
# actions count as processed, including those returning no new messages.
function _run_simulation(agents, book, messages, params, observer)
    counter = get(params, "first_id", nothing)
    counter isa Int && counter >= book.highest_id ||
        throw(ArgumentError("first_id must be an Int covering all accepted IDs (>= $(book.highest_id))"))

    # initiate simulation state dictionary
    simulation = Dict()
    simulation["mid_price"] = fill(NaN, params["end_time"])
    simulation["current_time"] = params["initial_time"]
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
    book.seeding = false

    # initiate agents
    for (_, agent) in agents
        new_msgs = initiate!(agent, book, params)
        add_new_msgs!(messages, new_msgs)
    end

    observer === nothing || observer(:initial, nothing, length(messages), length(messages))
    # start simulation
    while !isempty(messages) & (simulation["current_time"] < params["end_time"])
        # get the next message
        msg = dequeue!(messages)
        
        # check time and update simulation state if needed
        if msg["activation_time"] > simulation["current_time"]
            # check if the simulation should end already
            if msg["activation_time"] > params["end_time"]
                fill_mid_price!(simulation, params["end_time"], book)
                simulation["current_time"] = params["end_time"]
                observer === nothing || observer(:cutoff, msg, 0, length(messages))
                break
            end
            # update mid price and current time
            fill_mid_price!(simulation, msg["activation_time"]-1, book)
            simulation["current_time"] = msg["activation_time"]
        elseif msg["activation_time"] < simulation["current_time"]
            throw(error("Message activation time is in the past."))
        end

        # activate agent according to the priority message
        agent = agents[msg["recipient"]]
        new_msgs = action!(agent, book, agents, params, simulation, msg)
        add_new_msgs!(messages, new_msgs)
        observer === nothing || observer(:processed, msg, length(new_msgs), length(messages))
    end
    # make sure that the last message is included
    fill_mid_price!(simulation, params["end_time"], book)
    
    return simulation
end
