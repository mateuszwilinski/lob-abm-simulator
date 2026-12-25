"""
    NetTrader(id, info_rate, limit_rate, market_rate, cancel_rate, sigma, size, size_sigma, budget)

Create a Net Trader agent with given parameters and both empty dictionary of orders
and empty vector of neighbors. The agent holds the supplied mutable `Budget` by reference.
"""
function NetTrader(
    id::T,
    info_rate::F,
    limit_rate::F,
    market_rate::F,
    cancel_rate::F,
    sigma::F,
    size::T,
    size_sigma::F,
    budget::Budget{T, F}
    ) where {T <: Integer, F <: Real}
    return NetTrader(
        id,
        Dict{Integer, LimitOrder}(),
        Vector{Tuple}(),
        info_rate,
        limit_rate,
        market_rate,
        cancel_rate,
        sigma,
        size,
        size_sigma,
        budget
        )
end

"""
    initiate!(agent, book, params)

Initiate NetTrader "agent" on the "book", for simulation with "params".
"""
function initiate!(agent::NetTrader, book::Book, params::Dict,
                   streams::NamedTuple=standalone_streams(agent))
    mrkt_msg = Dict{String, Union{String, Int64, Float64, Bool, Nothing}}()  # TODO: think about types
    mrkt_msg["recipient"] = agent.id
    mrkt_msg["book"] = book.symbol
    lmt_msg = copy(mrkt_msg)
    cncl_msg = copy(mrkt_msg)

    mrkt_msg["activation_time"] = ceil(Int64, params["initial_time"] +
                                       rand(streams.market_clock, Exponential(agent.market_rate)))
    lmt_msg["activation_time"] = ceil(Int64, params["initial_time"] +
                                      rand(streams.limit_clock, Exponential(agent.limit_rate)))
    cncl_msg["activation_time"] = ceil(Int64, params["initial_time"] +
                                       rand(streams.cancel_clock, Exponential(agent.cancel_rate)))
    
    mrkt_msg["activation_priority"] = 1
    lmt_msg["activation_priority"] = 1
    cncl_msg["activation_priority"] = 1
    
    mrkt_msg["action"] = "MARKET_ORDER"
    lmt_msg["action"] = "LIMIT_ORDER"
    cncl_msg["action"] = "CANCEL_ORDER"
    
    mrkt_msg["info"] = nothing
    lmt_msg["info"] = nothing
    
    msgs = Vector{Dict}()
    append!(msgs, [mrkt_msg, lmt_msg, cncl_msg])
    return msgs
end

"""
    action!(agent, book, agents, params, simulation, msg)

Activate an agent, trade or cancel an existing trade and send a new message.
"""
function action!(agent::NetTrader, book::Book, agents::Dict{Int64, Agent},
                 params::Dict, simulation::Dict, msg::Dict, calendar::Bool=false,
                 streams::NamedTuple=standalone_streams(agent), inputs=nothing)
    # initialise new messages
    msgs = Vector{Dict}()
    
    # agent trades
    if msg["action"] == "MARKET_ORDER"
        id = next_order_id!(simulation)
        source = isnothing(msg["info"])
        marks = source ? streams.market_marks : streams.follower_market
        size_z = randn(marks)
        expected_size = round(Int64, max(1, size_z * agent.size_sigma + agent.size))
        if source
            renewal = self_msg(msg, agent.market_rate, streams.market_clock)
            push!(msgs, renewal)
            side = rand(marks, Bool)
            observe_attempt(inputs, agent, msg, renewal, (size_z, side))
        else
            side = msg["is_bid"]
        end
        order_size = available_budget(agent.budget, side, book, expected_size, Inf)
        if order_size >= 1
            msg["is_bid"] = side
            append!(msgs, msgs_to_neigbors(agent, msg, calendar, streams))
            order = MarketOrder(order_size, side, id, agent.id, book.symbol)
            matching_msgs = pass_order!(book, order, agents, simulation, params)
            update_budget!(agent.budget, order, matching_msgs)
            append!(msgs, matching_msgs)
        end
    elseif msg["action"] == "LIMIT_ORDER"
        id = next_order_id!(simulation)
        source = isnothing(msg["info"])
        marks = source ? streams.limit_marks : streams.follower_limit
        size_z = randn(marks)
        expected_size = round(Int64, max(1, size_z * agent.size_sigma + agent.size))
        price = mid_price(book)
        if isnan(price)
            price = params["fundamental_dynamics"][simulation["current_time"]]
        end
        price_z = randn(marks)
        raw_price = price + price_z * agent.sigma
        price = proposal_price(book, raw_price, agent.id, (simulation, params))
        if source
            renewal = self_msg(msg, agent.limit_rate, streams.limit_clock)
            push!(msgs, renewal)
            side = rand(marks, Bool)
            observe_attempt(inputs, agent, msg, renewal, (size_z, price_z, side))
        else
            side = msg["is_bid"]
        end
        order_size = available_budget(agent.budget, side, book, expected_size, price)
        if order_size >= 1
            msg["is_bid"] = side
            append!(msgs, msgs_to_neigbors(agent, msg, calendar, streams))
            order = LimitOrder(price, order_size, side, id, agent.id, book.symbol)
            matching_msgs = pass_order!(book, order, agents, simulation, params)
            update_budget!(agent.budget, order, matching_msgs)
            append!(msgs, matching_msgs)
        end
    elseif msg["action"] == "CANCEL_ORDER"
        if !isempty(agent.orders)
            order_id = rand(streams.target, keys(agent.orders))
            order = agent.orders[order_id]
            
            update_budget!(agent.budget, order)
            cancel_order!(order, book, agent, simulation, params)
        end
        renewal = self_msg(msg, agent.cancel_rate, streams.cancel_clock)
        push!(msgs, renewal)
        observe_attempt(inputs, agent, msg, renewal, ())
    elseif msg["action"] == "UPDATE_ORDER"
        # that is the only case when net trader does not send a new message
        update_budget!(agent.budget, msg)
    else
        throw(error("Unknown action for a Net Trader."))
    end
    return msgs
end

"""
    msgs_to_neigbors(agent, msg)

Send messages to neighbors of the agent, propagating his actions.
"""
function msgs_to_neigbors(agent::NetTrader, msg::Dict, calendar::Bool=false,
                          streams::NamedTuple=standalone_streams(agent))
    msgs = Vector{Dict}()
    if msg["action"] in ["MARKET_ORDER", "LIMIT_ORDER"]
        for (i, w) in agent.neighbors
            iszero(w) && continue
            if (rand(streams.contact) < w) & (msg["info"] != i)
                response = copy(msg)
                activation_time_diff = ceil(Int64, rand(streams.delay, Exponential(agent.info_rate)))
                response["recipient"] = i
                response["activation_time"] += activation_time_diff
                response["info"] = agent.id
                # The calendar breaks ties at dispatch. Legacy callers sample here.
                response["activation_priority"] = calendar ? 2 : rand(streams.legacy_priority, 2:2000000000000)
                push!(msgs, response)
            end
        end
    end
    return msgs
end

"""
    self_msg(msg, rate)

Create a new message for the agent himself.
"""
function self_msg(msg::Dict, rate::Real, rng=default_rng())
    response = copy(msg)
    activation_time_diff = ceil(Int64, rand(rng, Exponential(rate)))
    response["activation_time"] += activation_time_diff
    return response
end
