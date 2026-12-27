# The event and update constructors require native Int fields. Check them
# here, even when recording is disabled or the request would fill completely.
function check_fields(book, o)
    o isa Union{LimitOrder,MarketOrder} || throw(ArgumentError("Unsupported order type"))
    o isa Union{LimitOrder{Int},MarketOrder{Int}} ||
        throw(ArgumentError("Order ID, owner and size must use Int"))
    o.id > 0 || throw(ArgumentError("Order ID must be positive"))
    o.agent > 0 || throw(ArgumentError("Order owner ID must be positive"))
    get_size(o) > 0 || throw(ArgumentError("Order size must be positive"))
    o.symbol == book.symbol || throw(ArgumentError("Order symbol must match $(book.symbol)"))
    if o isa LimitOrder
        o isa LimitOrder{Int,Float64} || throw(ArgumentError("Limit price must use Float64"))
        o.price == round_to_tick(o.price, book.tick_size) ||
            throw(ArgumentError("Off-grid limit price $(o.price) for tick $(book.tick_size)"))
    end
end

# Compare the depth without constructing a new parametric type on every call.
matches_depth(::Snapshot{N}, levels) where N = N === levels
matches_depth(_, levels) = false

function check_recording(sim, params; submission=false)
    save = get(params, "save_events", nothing)
    save isa Bool || throw(ArgumentError("save_events must be a Bool"))
    snapshots = get(params, "snapshots", save ? nothing : false)
    snapshots isa Bool || throw(ArgumentError("snapshots must be a Bool"))
    snapshots && !save && throw(ArgumentError("snapshots require save_events"))
    if submission || save
        time = get(sim, "current_time", nothing)
        time isa Int && time > 0 || throw(ArgumentError("current_time must be a positive Int"))
    end
    save || return
    events = get(sim, "events", nothing)
    events isa Vector{Event} || (events isa Vector && Event{Int,Float64} <: eltype(events)) ||
        throw(ArgumentError("events must be a vector accepting Event{Int,Float64}"))
    snapshots || return
    levels = get(params, "levels", nothing)
    # Four inline 64-bit values per level must fit in one Snapshot.
    levels isa Int && 0 < levels <= typemax(Int) ÷ (4 * sizeof(Float64)) ||
        throw(ArgumentError("levels must be a positive Int with a representable snapshot size"))
    storage = get(sim, "snapshots", nothing)
    storage isa Vector && storage !== events &&
        (storage isa Vector{Snapshot} || Snapshot <: eltype(storage) || Snapshot{levels} <: eltype(storage)) ||
        throw(ArgumentError("snapshots must be a separate vector accepting Snapshot{$levels}"))
    # Snapshot[] accepts any depth, but its CSV schema comes from the first row.
    isempty(storage) || (isassigned(storage, 1) && matches_depth(first(storage), levels)) ||
        throw(ArgumentError("Snapshot depth must match the first snapshot in the buffer"))
end

"""
    adopt_book!(book, agents)

Bind a manually populated initial book once. Populate both the queues and
the corresponding owner's `orders` with the same limit orders first. Validate
the entire initial state and fund all constrained orders from their original
owners before committing the binding, ID history and quotes.
Never call this to reconstruct a running book from its remaining orders.
"""
function adopt_book!(book::Book, agents::Dict{Int,Agent})
    publish_binding!(book, agents, prepare_binding(book, agents))
end

function prepare_binding(book, agents)
    isnothing(book.registry) || throw(ArgumentError("Book already has an owner registry"))
    owners = Dict{Int,OwnerOrders}()
    seen = Base.IdSet()
    total = 0
    for (id, agent) in agents
        id > 0 && hasproperty(agent, :id) && agent.id === id && hasproperty(agent, :orders) ||
            throw(ArgumentError("Invalid owner registry entry at key $id"))
        orders = agent.orders
        orders isa OwnerOrders || throw(ArgumentError("Unsupported orders dictionary for owner $id"))
        orders in seen && throw(ArgumentError("Owners must have distinct order dictionaries"))
        push!(seen, orders)
        owners[id] = orders
        total += length(orders)
    end
    ids = Set{Int}()
    quantities = Base.IdSet{Base.RefValue{Int}}()
    for (bid, side) in ((true, book.bids), (false, book.asks)), (price, level) in side
        isempty(level) && throw(ArgumentError("Empty seed level at $price"))
        for o in level
            check_fields(book, o)
            o.is_bid == bid && isequal(o.price, price) ||
                throw(ArgumentError("Seed $(o.id) at wrong side or price"))
            o.id in ids && throw(ArgumentError("Duplicate seed ID $(o.id)"))
            haskey(owners, o.agent) && get(owners[o.agent], o.id, nothing) === o ||
                throw(ArgumentError("Missing or detached owner entry for seed $(o.id)"))
            o.size in quantities && throw(ArgumentError("Seeds cannot share a size reference"))
            push!(quantities, o.size)
            push!(ids, o.id)
        end
    end
    length(ids) == total || throw(ArgumentError("Surplus owner orders in initial registry"))
    bid = isempty(book.bids) ? NaN : maximum(keys(book.bids))
    ask = isempty(book.asks) ? NaN : minimum(keys(book.asks))
    bid >= ask && throw(ArgumentError("Locked or crossed initial book ($bid / $ask)"))

    ledger = prepare_ledger(book, agents)
    if ledger !== nothing
        for side in (book.bids, book.asks), level in values(side), order in level
            opening_reserve!(ledger, order)
        end
    end
    return (; owners, quantities, ids, bid, ask, ledger)
end

function publish_binding!(book, agents, binding)
    (; owners, quantities, ids, bid, ask, ledger) = binding
    publish_accounts!(ledger)
    book.ledger = ledger
    book.live_sizes = quantities
    book.registry = agents
    book.owners = owners
    book.highest_id = maximum(ids; init=0)
    isnothing(book.accepted_ids) || union!(book.accepted_ids, ids)
    book.best_bid, book.best_ask = bid, ask
    return book
end

# Only a pristine empty book can bind implicitly. Raw setup needs explicit
# adoption, so a failed submission never commits a partial binding.
bind_empty!(book, agents) = publish_binding!(book, agents, prepare_empty(book, agents))

function prepare_empty(book, agents)
    isempty(book.bids) && isempty(book.asks) ||
        throw(ArgumentError("Call adopt_book! before trading on a manually populated book"))
    return prepare_binding(book, agents)
end

function check_new_order!(book, o, agents)
    check_fields(book, o)
    ids = book.accepted_ids
    if isnothing(ids)
        o.id > book.highest_id || throw(ArgumentError("Order ID must exceed $(book.highest_id)"))
    elseif o.id in ids
        throw(ArgumentError("Order ID $(o.id) already accepted"))
    end
    o.size in book.live_sizes && throw(ArgumentError("Order size reference already in use"))
    agent = get(agents, o.agent, nothing)
    isnothing(agent) && throw(ArgumentError("Unknown order owner $(o.agent)"))
    if isnothing(book.registry)
        return prepare_empty(book, agents)
    else
        book.registry === agents || throw(ArgumentError("Different owner registry"))
        agent.id === o.agent && get(book.owners, o.agent, nothing) === agent.orders ||
            error("Corrupt owner binding for $(o.agent)")
    end
    check_binding(book.ledger, agent, o.agent)
    return nothing
end

function register_id!(book, id)
    ids = book.accepted_ids
    isnothing(ids) || push!(ids, id)
    book.highest_id = max(book.highest_id, id)
end

# Check only the selected FIFO head. A later damaged level stops the run,
# without rolling back earlier executions.
function check_passive(book, passive, bid, price)
    get_size(passive) > 0 && passive.size in book.live_sizes &&
        passive.is_bid == bid && isequal(passive.price, price) && passive.symbol == book.symbol ||
        error("Invalid passive order $(passive.id) at $price")
    orders = get(book.owners, passive.agent, nothing)
    agent = get(book.registry, passive.agent, nothing)
    !isnothing(orders) && !isnothing(agent) && agent.id === passive.agent &&
        agent.orders === orders && get(orders, passive.id, nothing) === passive ||
        error("Missing or detached passive owner entry for order $(passive.id)")
    check_binding(book.ledger, agent, passive.agent)
end

function live_order(book, order, agent)
    order isa LimitOrder{Int,Float64} || throw(ArgumentError("Expected a live limit order"))
    owners = book.owners
    !isnothing(owners) && hasproperty(agent, :id) && hasproperty(agent, :orders) &&
        order.agent === agent.id &&
        get(owners, order.agent, nothing) === agent.orders ||
        throw(ArgumentError("Expected the registered owner of order $(order.id)"))
    live = get(agent.orders, order.id, nothing)
    live isa LimitOrder{Int,Float64} || throw(ArgumentError("No live order $(order.id)"))
    live === order && live.size === order.size ||
        throw(ArgumentError("Expected the original live order $(order.id)"))
    registered = get(book.registry, order.agent, nothing)
    !isnothing(registered) && registered.id === order.agent && registered.orders === agent.orders ||
        error("Corrupt owner binding for $(order.agent)")
    registered === agent || throw(ArgumentError("Expected registered owner for $(live.id)"))
    check_binding(book.ledger, agent, live.agent)
    side = live.is_bid ? book.bids : book.asks
    level = get(side, live.price, nothing)
    isnothing(level) && error("Missing price queue for live order $(live.id)")
    live.symbol == book.symbol && get_size(live) > 0 && live.size in book.live_sizes && live in level ||
        error("Corrupt live order $(live.id) or price queue")
    return live, level
end
