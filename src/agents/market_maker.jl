"""
    MarketMaker(id, rate, K, q, size, [budget])

Create a Market Maker agent with given parameters and an empty dictionary of orders.
An optional trailing `Budget` enables funded setup and direct exchange operations only.
"""
function MarketMaker(
    id::T,
    rate::F,
    K::T,
    q::F,
    size::T,
    budget::Union{Nothing,Budget{Int,F}}=nothing
    ) where {T <: Integer, F <: Real}
    return MarketMaker(
        id,
        Dict{Integer, LimitOrder}(),
        rate,
        K,
        q,
        size,
        budget
        )
end

"""
    initiate!(agent, book, params)

Initiate MarketMaker "agent" on the "book", for simulation with "params".
"""
function initiate!(agent::MarketMaker, book::Book, params::Dict,
                   streams::NamedTuple=standalone_streams(agent))
    check_scheduled(agent)
    msg = Dict{String, Union{String, Int64, Float64, Bool}}()
    msg["recipient"] = agent.id
    msg["book"] = book.symbol

    msg["activation_time"] = params["initial_time"]
    msg["activation_priority"] = 1
    
    msg["action"] = "LADDER_ORDERS"
    
    msgs = Vector{Dict}()
    push!(msgs, msg)
    return msgs
end

"""
    action!(agent, book, agents, params, simulation, msg)

Activate an agent, trade or cancel an existing trade and send a new message.
"""
function action!(agent::MarketMaker, book::Book, agents::Dict{Int64, Agent},
                 params::Dict, simulation::Dict, msg::Dict,
                 streams::NamedTuple=standalone_streams(agent), inputs=nothing)
    check_scheduled(agent)
    # initialise new messages
    msgs = Vector{Dict}()
    
    # agent trades
    if msg["action"] == "LADDER_ORDERS"
        # cancel previous ladder
        for o in collect(values(agent.orders))
            cancel_order!(o, book, agent, simulation, params)
        end

        # build new ladder
        ask = book.best_ask
        bid = book.best_bid
        if isnan(ask) | isnan(bid)
            ask = params["fundamental_dynamics"][simulation["current_time"]] + agent.q
            bid = params["fundamental_dynamics"][simulation["current_time"]] - agent.q
        end
        for k in 0:agent.K
            # ask ladder step
            id = next_order_id!(simulation)
            order = LimitOrder(book, ask + k * agent.q, agent.size, false, id, agent.id;
                               context=(simulation, params))
            matching_msgs = pass_order!(book, order, agents, simulation, params)
            append!(msgs, matching_msgs)

            # bid ladder step
            id = next_order_id!(simulation)
            order = LimitOrder(book, bid - k * agent.q, agent.size, true, id, agent.id;
                               context=(simulation, params))
            matching_msgs = pass_order!(book, order, agents, simulation, params)
            append!(msgs, matching_msgs)
        end

        # send next ladder message
        renewal = self_msg(msg, agent.rate, streams.maker_clock)
        push!(msgs, renewal)
        observe_attempt(inputs, agent, msg, renewal, ())
    elseif msg["action"] == "UPDATE_ORDER"
        nothing
    else
        throw(error("Unknown action for a Market Maker."))
    end
    return msgs
end
