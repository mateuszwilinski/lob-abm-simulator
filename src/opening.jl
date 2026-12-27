# Reserve from the same exact balances used by the live exchange. The ledger
# is private until adoption or generated setup succeeds. A later manual seed
# may operate on a live binding, so check capacity before either field changes.
function reserve_opening!(a::Account{M}, cost::M) where M
    isless(a.free_cash, cost) && return false
    free = money_sub(a.free_cash, cost)
    reserved = money_add(a.reserved_cash, cost)
    a.free_cash, a.reserved_cash = free, reserved
    return true
end

function reserve_opening!(a::Account, shares::Int)
    a.free_shares < shares && return false
    reserved = Base.checked_add(a.reserved_shares, shares)
    a.free_shares = Base.checked_sub(a.free_shares, shares)
    a.reserved_shares = reserved
    return true
end

function requirement(l, o)
    price = unit_price(l.context, o.price)
    return o.is_bid ? money_cost(price, get_size(o)) : get_size(o)
end

available(a, bid) = bid ? money_value(a.free_cash) : a.free_shares
required_value(amount::Int) = amount
required_value(amount) = money_value(amount)
function opening_error(o, amount, detail)
    side, asset = o.is_bid ? ("bid", "cash") : ("ask", "shares")
    throw(ArgumentError("Insufficient $asset for opening $side: id=$(o.id), owner=$(o.agent), " *
                        "price=$(o.price), size=$(get_size(o)), required=$(required_value(amount)), $detail"))
end

opening_reserve!(::Nothing, o) = nothing
function opening_reserve!(ledger::Ledger, o)
    a = get(ledger.accounts, o.agent, nothing)
    a === nothing && return
    amount = requirement(ledger, o)
    reserve_opening!(a, amount) ||
        opening_error(o, amount, "available=$(available(a, o.is_bid))")
end

# Exact sums for diagnostics only. A failed greedy assignment need not
# indicate insufficient aggregate endowments.
function allocation_error(l, orders, o, amount, seed, tick)
    bid = o.is_bid
    free = [available(a, bid) for a in values(l.accounts)]
    total = sum(a -> bid ? money_value(a.free_cash) + money_value(a.reserved_cash) :
                 big(a.free_shares) + a.reserved_shares, values(l.accounts))
    needed = sum(big(required_value(requirement(l, x))) for x in orders
                 if x.is_bid == bid && haskey(l.accounts, x.agent))
    reason = needed > total ? "aggregate insufficiency" : "no feasible owner after protecting originals"
    opening_error(o, amount, "seed=$seed, tick=$tick, max_free=$(maximum(free)), " *
                  "total_required=$needed, total_endowment=$total ($reason)")
end

function reassign_deferred!(final, original, l, indices, eligible, seed, tick)
    # Descending exact cost (bids) or quantity (asks), then ascending ID.
    # Indices have the same ordering as IDs, even with gaps.
    sort!(indices; lt=(x, y) -> x[2] == y[2] ? x[1] < y[1] : isless(y[2], x[2]))
    for (i, amount) in indices
        o = original[i]
        ids = copy(eligible)
        shuffle!(Xoshiro(UInt64[0x4c4f424f50454e52, 1, seed, o.id]), ids)
        k = findfirst(id -> reserve_opening!(l.accounts[id], amount), ids)
        k === nothing && allocation_error(l, original, o, amount, seed, tick)
        final[i] = LimitOrder(o.price, o.size, o.is_bid, o.id, ids[k], o.symbol)
    end
end

function allocate_opening!(l::Ledger{C,M}, orders, seed, tick) where {C,M}
    bids = Tuple{Int,M}[]
    asks = Tuple{Int,Int}[]
    for (i, o) in enumerate(orders)
        a = get(l.accounts, o.agent, nothing)
        a === nothing && continue
        amount = requirement(l, o)
        reserve_opening!(a, amount) && continue
        push!(o.is_bid ? bids : asks, (i, amount))
    end
    isempty(bids) && isempty(asks) && return orders
    eligible = sort!(collect(keys(l.accounts)))
    final = copy(orders)
    reassign_deferred!(final, orders, l, bids, eligible, seed, tick)
    reassign_deferred!(final, orders, l, asks, eligible, seed, tick)
    return final
end

# Private batch boundary for freshly generated orders after quote repair.
# Finish all checks on private state. Only then publish in original FIFO.
function seed_generated!(book::Book, agents::Dict{Int,Agent}, orders::Vector, seed; reassign=true)
    book.seeding || throw(ArgumentError("Seeding is closed for this book"))
    binding = prepare_empty(book, agents)
    best_bid, best_ask = -Inf, Inf
    previous = 0
    for o in orders
        o isa LimitOrder || throw(ArgumentError("Expected an opening limit order"))
        check_fields(book, o)
        o.id > previous || throw(ArgumentError("Generated IDs must increase"))
        previous = o.id
        haskey(agents, o.agent) || throw(ArgumentError("Unknown opening owner $(o.agent)"))
        o.size in binding.quantities && throw(ArgumentError("Seeds cannot share a size reference"))
        push!(binding.quantities, o.size)
        if o.is_bid
            best_bid = max(best_bid, o.price)
        else
            best_ask = min(best_ask, o.price)
        end
    end
    best_bid < best_ask || throw(ArgumentError("Locked or crossed generated book"))
    if binding.ledger !== nothing
        if reassign
            orders = allocate_opening!(binding.ledger, orders, seed, book.tick_size)
        else
            for o in orders
                opening_reserve!(binding.ledger, o)
            end
        end
    end
    publish_binding!(book, agents, binding)
    for o in orders
        register_id!(book, o.id)
        remaining_order!(o, agents[o.agent], book)
    end
    return nothing
end
