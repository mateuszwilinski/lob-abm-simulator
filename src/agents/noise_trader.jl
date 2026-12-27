"""
    NoiseTrader(id, limit_rate, market_rate, cancel_rate, sigma, size, size_sigma, [budget])

Create a Noise Trader agent with given parameters and an empty dictionary of orders.
An optional trailing `Budget` enables funded setup and direct exchange operations only.
"""
function NoiseTrader(
    id::T,
    limit_rate::F,
    market_rate::F,
    cancel_rate::F,
    sigma::F,
    size::T,
    size_sigma::F,
    budget::Union{Nothing,Budget{Int,F}}=nothing
    ) where {T <: Integer, F <: Real}
    return NoiseTrader(
        id,
        Dict{Integer, LimitOrder}(),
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

Initiate NoiseTrader "agent" on the "book", for simulation with "params".
"""
function initiate!(agent::NoiseTrader, book::Book, params::Dict,
                   streams::NamedTuple=standalone_streams(agent))
    check_scheduled(agent)
    mrkt_msg = Dict{String, Union{String, Int64, Float64, Bool}}()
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
    
    msgs = Vector{Dict}()
    append!(msgs, [mrkt_msg, lmt_msg, cncl_msg])
    return msgs
end

"""
    action!(agent, book, agents, params, simulation, msg)

Activate an agent, trade or cancel an existing trade and send a new message.
"""
function action!(agent::NoiseTrader, book::Book, agents::Dict{Int64, Agent},
                 params::Dict, simulation::Dict, msg::Dict,
                 streams::NamedTuple=standalone_streams(agent), inputs=nothing)
    check_scheduled(agent)
    # initialise new messages
    msgs = Vector{Dict}()
    
    # agent trades
    if msg["action"] == "MARKET_ORDER"
        id = next_order_id!(simulation)
        size_z = randn(streams.market_marks)
        order_size = round(Int64, max(1, size_z * agent.size_sigma + agent.size))
        side = rand(streams.market_marks, Bool)
        order = MarketOrder(order_size, side, id, agent.id, book.symbol)
        matching_msgs = pass_order!(book, order, agents, simulation, params)
        append!(msgs, matching_msgs)

        renewal = self_msg(msg, agent.market_rate, streams.market_clock)
        observe_attempt(inputs, agent, msg, renewal, (size_z, side))
    elseif msg["action"] == "LIMIT_ORDER"
        price = mid_price(book)
        if isnan(price)
            price = params["fundamental_dynamics"][simulation["current_time"]]
        end
        price_z = randn(streams.limit_marks)
        price += price_z * agent.sigma
        id = next_order_id!(simulation)
        size_z = randn(streams.limit_marks)
        order_size = round(Int64, max(1, size_z * agent.size_sigma + agent.size))
        side = rand(streams.limit_marks, Bool)
        order = LimitOrder(book, price, order_size, side, id, agent.id;
                           context=(simulation, params))
        matching_msgs = pass_order!(book, order, agents, simulation, params)
        append!(msgs, matching_msgs)

        renewal = self_msg(msg, agent.limit_rate, streams.limit_clock)
        observe_attempt(inputs, agent, msg, renewal, (size_z, price_z, side))
    elseif msg["action"] == "CANCEL_ORDER"
        if !isempty(agent.orders)
            order_id = rand(streams.target, keys(agent.orders))
            order = agent.orders[order_id]
            cancel_order!(order, book, agent, simulation, params)
        end

        renewal = self_msg(msg, agent.cancel_rate, streams.cancel_clock)
        observe_attempt(inputs, agent, msg, renewal, ())
    elseif msg["action"] == "UPDATE_ORDER"
        # that is the only case when noise trader does not send a new message
        return msgs
    else
        throw(error("Unknown action for a Noise Trader."))
    end

    push!(msgs, renewal)
    return msgs
end
