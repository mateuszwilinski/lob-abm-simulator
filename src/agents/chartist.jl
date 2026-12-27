"""
    Chartist(id, limit_rate, market_rate, coeff, sigma, horizon, size, size_sigma, [budget])

Create a Chartist agent with given parameters and an empty dictionary of orders.
An optional trailing `Budget` enables funded setup and direct exchange operations only.
"""
function Chartist(
    id::T,
    limit_rate::F,
    market_rate::F,
    coeff::F,
    sigma::F,
    horizon::T,
    size::T,
    size_sigma::F,
    budget::Union{Nothing,Budget{Int,F}}=nothing
    ) where {T <: Integer, F <: Real}
    return Chartist(
        id,
        Dict{Integer, LimitOrder}(),
        limit_rate,
        market_rate,
        coeff,
        sigma,
        horizon,
        size,
        size_sigma,
        budget
        )
end

"""
    initiate!(agent, book, params)

Initiate NoiseTrader "agent" on the "book", for simulation with "params".
"""
function initiate!(agent::Chartist, book::Book, params::Dict,
                   streams::NamedTuple=standalone_streams(agent))
    check_scheduled(agent)
    lmt_msg = Dict{String, Union{String, Int64, Float64, Bool}}()
    lmt_msg["recipient"] = agent.id
    lmt_msg["book"] = book.symbol

    lmt_msg["activation_time"] = ceil(Int64, params["initial_time"] + agent.horizon +
                                  rand(streams.limit_clock, Exponential(agent.limit_rate)))
    lmt_msg["activation_priority"] = 1
    lmt_msg["action"] = "LIMIT_ORDER"
    
    mkt_msg = Dict{String, Union{String, Int64, Float64, Bool}}()
    mkt_msg["recipient"] = agent.id
    mkt_msg["book"] = book.symbol

    mkt_msg["activation_time"] = ceil(Int64, params["initial_time"] + agent.horizon +
                                  rand(streams.market_clock, Exponential(agent.market_rate)))
    mkt_msg["activation_priority"] = 1
    mkt_msg["action"] = "MARKET_ORDER"
    
    msgs = Vector{Dict}()
    push!(msgs, mkt_msg)
    push!(msgs, lmt_msg)
    return msgs
end

"""
    action!(agent, book, agents, params, simulation, msg)

Activate an agent, trade or cancel an existing trade and send a new message.
"""
function action!(agent::Chartist, book::Book, agents::Dict{Int64, Agent},
                 params::Dict, simulation::Dict, msg::Dict,
                 streams::NamedTuple=standalone_streams(agent), inputs=nothing)
    check_scheduled(agent)
    # initialise new messages
    msgs = Vector{Dict}()
    
    # Agent trades
    if msg["action"] == "LIMIT_ORDER"
        # prepare limit order
        current_mid_price = mid_price(book)
        previous_mid_price = simulation["mid_price"][simulation["current_time"]-agent.horizon]
        fundamental_price = params["fundamental_dynamics"][simulation["current_time"]]  # TODO: try to get rid of it

        signal_z = randn(streams.limit_marks)
        expected_price = predict_price(
            current_mid_price,
            previous_mid_price,
            fundamental_price,
            agent.coeff,
            agent.sigma,
            signal_z
            )

        is_bid = (expected_price > current_mid_price)  # TODO: what to do when ret = 0.0 ???
        id = next_order_id!(simulation)
        size_z = randn(streams.limit_marks)
        order_size = round(Int64, max(1, size_z * agent.size_sigma + agent.size))

        order = LimitOrder(book, expected_price, order_size, is_bid, id, agent.id;
                           context=(simulation, params))

        # cancel inconsistent orders
        cancel_inconsistent_orders!(agent, book, is_bid, params, simulation, expected_price)

        # pass new limit order to the book
        matching_msgs = pass_order!(book, order, agents, simulation, params)
        append!(msgs, matching_msgs)

        # send expiration message
        expire = Dict{String, Union{String, Int64, Float64, Bool}}()
        expire["recipient"] = agent.id
        expire["book"] = book.symbol
        expire["activation_time"] = simulation["current_time"] + agent.horizon
        expire["activation_priority"] = 1
        expire["action"] = "CANCEL_ORDER"
        expire["order_id"] = order.id
        push!(msgs, expire)

        # prepare next limit order message
        renewal = self_msg(msg, agent.limit_rate, streams.limit_clock)
        push!(msgs, renewal)
        observe_attempt(inputs, agent, msg, renewal, (signal_z, size_z))
    elseif msg["action"] == "MARKET_ORDER"
        # send market order
        current_mid_price = mid_price(book)
        previous_mid_price = simulation["mid_price"][simulation["current_time"]-agent.horizon]
        signal_z = randn(streams.market_marks)
        ret = agent.coeff * (current_mid_price - previous_mid_price) + signal_z * agent.sigma

        # Reserve the size innovation even if this signal does not clear the spread.
        size_z = randn(streams.market_marks)
        if (book.best_ask - book.best_bid - 2.0 * abs(ret)) < 0.0
            # prepare market order
            is_bid = (ret > 0.0)
            id = next_order_id!(simulation)
            order_size = round(Int64, max(1, size_z * agent.size_sigma + agent.size))

            order = MarketOrder(order_size, is_bid, id, agent.id, book.symbol)

            # cancel inconsistent orders
            cancel_inconsistent_orders!(agent, book, is_bid, params, simulation)

            # match new market order
            matching_msgs = pass_order!(book, order, agents, simulation, params)
            append!(msgs, matching_msgs)
        end

        # prepare next market order message
        renewal = self_msg(msg, agent.market_rate, streams.market_clock)
        push!(msgs, renewal)
        observe_attempt(inputs, agent, msg, renewal, (signal_z, size_z))
    elseif msg["action"] == "CANCEL_ORDER"
        order_id = msg["order_id"]
        if order_id in keys(agent.orders)
            order = agent.orders[order_id]
            cancel_order!(order, book, agent, simulation, params)
        end
    elseif msg["action"] == "UPDATE_ORDER"
        nothing
    else
        throw(error("Unknown action for a Chartist Trader."))
    end
    return msgs
end

"""
    predict_price(current_mid_price, previous_mid_price, fundamental_price, coeff, sigma)

Predict future price using the chartist model.
"""
function predict_price(current_mid_price::F, previous_mid_price::F, fundamental_price::F, coeff::F, sigma::F,
                       signal_z=randn()) where {F <: Real}
    if isnan(current_mid_price) | isnan(previous_mid_price)
        ret = signal_z * sigma
        expected_price = fundamental_price + ret
    else
        ret = coeff * (current_mid_price - previous_mid_price) + signal_z * sigma
        expected_price = current_mid_price + ret
    end
    return expected_price
end
