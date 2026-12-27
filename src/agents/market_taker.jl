"""
    MarketTaker(id, rate, exit_time, time_sigma, size, chunk, chunk_sigma, [budget])

Create a Market Taker agent with given parameters and an empty dictionary of orders.
A trailing `Budget` funds each proposal from this owner’s free assets. Omit it for unrestricted trading.
"""
function MarketTaker(
    id::T,
    rate::F,
    exit_time::T,
    time_sigma::F,
    size::T,
    chunk::T,
    chunk_sigma::F,
    budget::Union{Nothing,Budget{Int,F}}=nothing
    ) where {T <: Integer, F <: Real}
    return MarketTaker(
        id,
        Dict{Integer, LimitOrder}(),
        rate,
        exit_time,
        time_sigma,
        size,
        chunk,
        chunk_sigma,
        budget
        )
end

"""
    initiate!(agent, book, params)

Initiate MarketTaker "agent" on the "book", for simulation with "params".
"""
function initiate!(agent::MarketTaker, book::Book, params::Dict,
                   streams::NamedTuple=standalone_streams(agent))
    msg = Dict{String, Union{String, Int64, Float64}}()
    msg["recipient"] = agent.id
    msg["book"] = book.symbol

    msg["activation_time"] = ceil(Int64, params["initial_time"] +
                                  rand(streams.parent_clock, Exponential(agent.rate)))
    msg["activation_priority"] = 1
    
    msg["action"] = "BIG_ORDER"
    
    msgs = Vector{Dict}()
    push!(msgs, msg)
    return msgs
end

"""
    action!(agent, book, agents, params, simulation, msg)

Activate an agent, trade or cancel an existing trade and send a new message.
"""
function action!(agent::MarketTaker, book::Book, agents::Dict{Int64, Agent},
                 params::Dict, simulation::Dict, msg::Dict,
                 streams::NamedTuple=standalone_streams(agent), inputs=nothing)
    check_actor(agents, agent)
    # initialise new messages
    msgs = Vector{Dict}()
    
    # agent trades
    if msg["action"] == "BIG_ORDER"
        # smaller market orders
        is_bid = rand(streams.plan, Bool)  # TODO: maybe this should be done at the message creation?
        order_time = 0
        chunk_sum = 0
        while chunk_sum < agent.size
            delay_z = randn(streams.plan)
            order_time += round(Int64, max(1, delay_z * agent.time_sigma + agent.exit_time))
            chunk_activation_time = msg["activation_time"] + order_time

            size_z = randn(streams.plan)
            chunk_size = round(Int64, max(1, size_z * agent.chunk_sigma + agent.chunk))
            chunk_size = min(agent.size - chunk_sum, chunk_size)
            chunk_sum += chunk_size

            chunk_msg = create_next_chunk_msgs(agent.id, book.symbol, is_bid, chunk_activation_time, chunk_size)
            push!(msgs, chunk_msg)
            inputs === nothing || inputs(:chunk, agent.id, msg["action"], msg["activation_time"],
                                        chunk_activation_time, (delay_z, size_z, chunk_size, is_bid))
        end

        # next big order
        activation_time_diff = ceil(Int64, order_time + rand(streams.parent_clock, Exponential(agent.rate)))
        response = copy(msg)
        response["activation_time"] += activation_time_diff
        push!(msgs, response)
        observe_attempt(inputs, agent, msg, response, (is_bid,))
    elseif msg["action"] == "MARKET_ORDER"
        id = next_order_id!(simulation)
        order = MarketOrder(msg["chunk"], msg["is_bid"], id, agent.id, book.symbol)
        propose!(msgs, book, order, agents, simulation, params)
    elseif msg["action"] == "UPDATE_ORDER"
        settle_update!(book, agent, msg)
    else
        throw(error("Unknown action for a Market Taker."))
    end
    return msgs
end

"""
    create_next_chunk_msgs(agent_id, symbol, is_bid, chunk_activation_time, chunk_size)

Create a message for the next chunk of a big order.
"""
function create_next_chunk_msgs(
                        agent_id::T,
                        symbol::String,
                        is_bid::Bool,
                        chunk_activation_time::T,
                        chunk_size::T
                        ) where {T <: Integer}
    msg = Dict{String, Union{String, Int64, Float64, Bool}}()
    msg["recipient"] = agent_id
    msg["book"] = symbol
    msg["activation_priority"] = 1
    msg["action"] = "MARKET_ORDER"
    msg["is_bid"] = is_bid
    msg["activation_time"] = chunk_activation_time
    msg["chunk"] = chunk_size

    return msg
end
