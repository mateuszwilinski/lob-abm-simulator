"""
    pass_order!(book, order, agents, sim, params)

Submit a market or limit order constructed with its own quantity. Validate
the request and recording settings before matching. Every accepted ID stays
reserved even when the order never rests. A constrained direct request must
be fully fundable. Return updates in fill order. A direct caller must deliver
each genuine reply once via `settle_update!(book, agents[msg["recipient"]], msg)`.
A simulation handler returns the replies to the scheduler instead.
"""
function pass_order!(book::Book, order::Order, agents::Dict{Int64, Agent}, sim::Dict, params::Dict)
    submit_order!(book, order, agents, sim, params, false)
end

# Strategy entry. No approval escapes the call. A suppressed attempt keeps
# its allocated strategy ID gap but has no exchange side effects.
fund_order!(book, order, agents, sim, params) =
    submit_order!(book, order, agents, sim, params, true)

function submit_order!(book, order, agents, sim, params, resize)
    check_recording(sim, params; submission=true)
    binding = check_new_order!(book, order, agents)
    # An unpublished first binding can otherwise widen the hot path to abstract Ledger.
    ledger = (binding === nothing ? book.ledger : binding.ledger)::Union{Nothing,BookLedger}
    if ledger !== nothing
        qty = funded_quantity(ledger, book, order)
        if qty < get_size(order)
            resize || throw(ArgumentError("Insufficient funds, inventory or priced depth for order $(order.id)"))
            iszero(qty) && return nothing
            order.size[] = qty
        end
    end
    binding === nothing || publish_binding!(book, agents, binding)
    msgs = add_order!(book, order, sim, params)

    # remove the matched orders from the agent's orders
    remove_matched_orders!(msgs, agents)
    register_id!(book, order.id)
    book.seeding = false

    # decide what to do with the remaining order
    if get_size(order) > 0
        if ledger !== nothing && order isa LimitOrder
            change_reserve!(ledger, order, get_size(order), true)
        end
        remaining_order!(order, agents[order.agent], book)
    end

    # save order if requested
    if params["save_events"]
        save_order!(sim, order)
        if params["snapshots"]
            snapshot = take_snapshot(book, params["levels"])
            save_snapshot!(sim, snapshot)
        end
    end
    
    return msgs
end

"""
    seed_order!(book, order, agents; update_quotes=true)

Register one initial limit without matching or recording. A constrained
owner must fund it in full. Reject locks and crosses. The legacy
`update_quotes` keyword is accepted for batches. Both quotes stay current
after each insertion. Seeding ends when trading starts.
"""
function seed_order!(book::Book, order::Order, agents::Dict{Int,Agent}; update_quotes::Bool=true)
    order isa LimitOrder || throw(ArgumentError("Seed must be a limit order"))
    binding = check_new_order!(book, order, agents)
    book.seeding || throw(ArgumentError("Seeding is closed for this book"))
    (order.is_bid ? order.price >= book.best_ask : order.price <= book.best_bid) &&
        throw(ArgumentError("Locked or crossed initial book at seed $(order.id)"))
    opening_reserve!(binding === nothing ? book.ledger : binding.ledger, order)
    binding === nothing || publish_binding!(book, agents, binding)
    register_id!(book, order.id)
    remaining_order!(order, agents[order.agent], book)
end

# Internal insertion for a validated seed or accepted limit remainder.
function remaining_order!(order::LimitOrder, agent::Agent, book::Book)
    if order.is_bid
        place_order!(book.bids, order)
        if isnan(book.best_bid) || order.price > book.best_bid
            book.best_bid = order.price
        end
    else
        place_order!(book.asks, order)
        if isnan(book.best_ask) || order.price < book.best_ask
            book.best_ask = order.price
        end
    end
    push!(book.live_sizes, order.size)
    agent.orders[order.id] = order
end

remaining_order!(::MarketOrder, ::Agent, ::Book) = nothing

function checked_level(side, price)
    level = get(side, price, nothing)
    !isnothing(level) && !isempty(level) || error("Missing or empty best level at $price")
    return level
end

"""
    add_order!(book, order, sim, params)

Internal matching stage for a validated request on a bound book. The caller
handles ID registration, owner cleanup and any remainder.
"""
function add_order!(book::Book, order::Order, sim::Dict, params::Dict)
    msgs = Vector{Dict}()
    if order.is_bid
        isnan(book.best_ask) == isempty(book.asks) || error("Inconsistent best ask")
        while is_buy_volume_available(book, order)
            append!(msgs, match_order!(
                                checked_level(book.asks, book.best_ask),
                                book.asks,
                                book,
                                update_best_ask!,
                                order,
                                sim,
                                params
                                ))
        end
    else
        isnan(book.best_bid) == isempty(book.bids) || error("Inconsistent best bid")
        while is_sell_volume_available(book, order)
            append!(msgs, match_order!(
                                checked_level(book.bids, book.best_bid),
                                book.bids,
                                book,
                                update_best_bid!,
                                order,
                                sim,
                                params
                                ))
        end
    end
    return msgs
end

"""
    is_buy_volume_available(book, order)

Check whether there is enough volume at the best price to buy in
the book and if the limit order is not fulfilled already.
"""
function is_buy_volume_available(book::Book, order::LimitOrder)
    return (order.price >= book.best_ask) & (get_size(order) > 0)
end

"""
    is_buy_volume_available(book, order)

Check whether there is enough volume at the best price to buy in
the book and if the market order is not fulfilled already.
"""
function is_buy_volume_available(book::Book, order::MarketOrder)
    return !isnan(book.best_ask) & (get_size(order) > 0)
end

"""
    is_sell_volume_available(book, order)

Check whether there is enough volume at the best price to sell in
the book and if the limit order is not fulfilled already.
"""
function is_sell_volume_available(book::Book, order::LimitOrder)
    return (order.price <= book.best_bid) & (get_size(order) > 0)
end

"""
    is_sell_volume_available(book, order)

Check whether there is enough volume at the best price to sell in
the book and if the market order is not fulfilled already.
"""
function is_sell_volume_available(book::Book, order::MarketOrder)
    return !isnan(book.best_bid) & (get_size(order) > 0)
end

"""
    match_order!(book_level, book_side, book, update_side, order, sim, params)

Match a validated incoming order at the selected best price, checking
the ownership and location of each passive order before its execution.
"""
function match_order!(
                book_level::OrderedSet{LimitOrder},
                book_side::Dict{Float64, OrderedSet{LimitOrder}},
                book::Book,
                update_side::Function,
                order::Order,
                sim::Dict,
                params::Dict
                )
    msgs = Vector{Dict}()
    price = order.is_bid ? book.best_ask : book.best_bid
    while !isempty(book_level) && get_size(order) > 0
        passive = first(book_level)
        passive isa LimitOrder{Int,Float64} || error("Invalid passive order type at $price")
        check_passive(book, passive, !order.is_bid, price)
        execution_size = min(get_size(order), get_size(passive))
        order.size[] -= execution_size
        passive.size[] -= execution_size

        filled = get_size(passive) == 0
        filled && delete!(book.live_sizes, passive.size)
        level_exhausted = filled && length(book_level) == 1
        if level_exhausted
            delete!(book_side, passive.price)
            update_side(book)
        elseif filled
            delete!(book_level, passive)
        end

        msg = process_execution_information!(execution_size, order, passive, book, sim, params)
        ledger = book.ledger
        ledger === nothing || post_fill!(ledger, order, passive, execution_size, msg, sim["current_time"]::Int)
        push!(msgs, msg)
        # The detached level still contains its final order.
        level_exhausted && break
    end
    return msgs
end

"""
    process_execution_information!(execution_size, agressive, passive, book, sim, params)

Process information about the execution of "execution_size" of "agressive" order
against "passive" order in the "book". Save the event if requested.
"""
function process_execution_information!(
                            execution_size::Int64,
                            agressive::Order,
                            passive::LimitOrder,
                            book::Book,
                            sim::Dict,
                            params::Dict
                            )
    #create message for affected agent
    msg = Dict{String, Union{String, Int64, Float64, Bool}}()
    msg["recipient"] = passive.agent
    msg["book"] = book.symbol
    msg["activation_time"] = sim["current_time"]
    msg["activation_priority"] = 0  # TODO: think through how this priority should work(!!!)
    msg["action"] = "UPDATE_ORDER"
    msg["order_id"] = passive.id
    msg["order_size"] = get_size(passive)
    msg["is_bid"] = passive.is_bid
    msg["exec_size"] = execution_size
    msg["exec_price"] = passive.price

    # save event if requested
    if params["save_events"]
        event = Event(  # TODO: why not separate function save_execution?
            sim["current_time"],
            4,
            passive.id,
            execution_size,
            passive.price,
            passive.is_bid,
            passive.agent,
            agressive.id,
            agressive.agent
            )
        push!(sim["events"], event)
        if params["snapshots"]
            snapshot = take_snapshot(book, params["levels"])
            save_snapshot!(sim, snapshot)
        end
    end
    return msg
end

"""
    place_order!(book_side, order)

Low-level queue insertion only. Does not validate the side, update quotes,
register IDs or update ownership. Prefer `seed_order!` for setup. For manual
setup, populate the corresponding owner maps and call `adopt_book!` once.
"""
function place_order!(book_side::Dict{Float64, OrderedSet{LimitOrder}},
                      order::LimitOrder)
    if !haskey(book_side, order.price)
        book_side[order.price] = OrderedSet()
    end
    push!(book_side[order.price], order)
end

"""
    remove_matched_orders!(msgs, agents)

Remove matched orders from "agents" orders.
"""
function remove_matched_orders!(msgs::Vector{Dict}, agents::Dict{Int64, Agent})
    # Delete the last match first, then the rest in order. Later cancellations
    # sample from these dictionaries and depend on their deletion history.
    n = length(msgs)
    for i in 0:(n - 1)
        msg = msgs[i == 0 ? n : i]
        if msg["order_size"] == 0
            removed = pop!(agents[msg["recipient"]].orders, msg["order_id"], nothing)
            isnothing(removed) && error("Missing matched order during owner cleanup")
        end
    end
end
