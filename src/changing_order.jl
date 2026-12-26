"""
    cancel_order!(order, book, agent, simulation, parameters)

Cancel the registered owner's original live order and record its remainder.
A stale or substituted handle is an invalid direct request.
"""
function cancel_order!(order::Order, book::Book, agent::Agent, simulation::Dict, parameters::Dict)
    live, level = live_order(book, order, agent)
    check_recording(simulation, parameters)
    book.ledger === nothing || change_reserve!(book.ledger, live, get_size(live), false)
    book.seeding = false
    side = live.is_bid ? book.bids : book.asks
    delete!(level, live)
    if isempty(level)
        delete!(side, live.price)
        if live.is_bid && book.best_bid == live.price
            update_best_bid!(book)
        elseif !live.is_bid && book.best_ask == live.price
            update_best_ask!(book)
        end
    end
    delete!(book.live_sizes, live.size)
    delete!(agent.orders, live.id)
    if parameters["save_events"]
        save_cancel!(simulation, live)
        if parameters["snapshots"]
            save_snapshot!(simulation, take_snapshot(book, parameters["levels"]))
        end
    end
end

"""Cancel inconsistent orders in their original dictionary traversal order."""
function cancel_inconsistent_orders!(agent::Agent, book::Book, is_bid::Bool,
                                     parameters::Dict, simulation::Dict,
                                     expected_price::Union{Nothing,Real}=nothing)
    function inconsistent(o)
        o.is_bid != is_bid && return true
        isnothing(expected_price) && return false
        return o.is_bid ? o.price > expected_price : o.price < expected_price
    end
    targets = [o for o in values(agent.orders) if inconsistent(o)]
    for o in targets
        cancel_order!(o, book, agent, simulation, parameters)
    end
end

"""
    modify_order!(order, new_size, book, agent, parameters, simulation)

Reduce the registered owner's original live order to a positive smaller size.
An explicit reduction moves it to the back of its price queue.
"""
function modify_order!(order::Order, new_size, book::Book, agent::Agent,
                       parameters::Dict, simulation::Dict)
    live, level = live_order(book, order, agent)
    new_size isa Int && 0 < new_size < get_size(live) ||
        throw(ArgumentError("New size must be a positive Int below the live size"))
    check_recording(simulation, parameters)
    book.ledger === nothing || change_reserve!(book.ledger, live, get_size(live) - new_size, false)
    book.seeding = false
    delete!(level, live)
    push!(level, live)
    live.size[] = new_size
    if parameters["save_events"]
        save_modify!(simulation, live)
        if parameters["snapshots"]
            save_snapshot!(simulation, take_snapshot(book, parameters["levels"]))
        end
    end
end
