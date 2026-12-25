# Test-only accounting oracle for a sequence of fully settled decisions.
# Each constrained trader receives the FULL listed (cash, shares), including
# resources backing opening orders. No pooling, borrowing or short positions.
# The unrestricted case keeps signed balances for inspection and has no cap.
# Inputs are already priced. Use integer cents or rationals for decimal money.
# Rational{BigInt}(x::Float64) instead means the exact stored binary value.
module BudgetReference

const Money = Rational{BigInt}

mutable struct Account
    cash::Money
    shares::BigInt
    reserved_cash::Money
    reserved_shares::BigInt
end

mutable struct Resting
    id::Int
    owner::Int
    bid::Bool
    qty::Int
    price::Money
end

struct Market
    constrained::Bool
    initial::Dict{Int,Tuple{Money,BigInt}}
    accounts::Dict{Int,Account}
    live::Vector{Resting}  # vector position is arrival order, including after reduction
    used::Set{Int}
    fills::Vector{NamedTuple}
end

function Market(endowments; constrained=true)
    initial = Dict(id => (Money(cash), big(qty)) for (id, (cash, qty)) in endowments)
    accounts = Dict(id => Account(cash, qty, 0, 0) for (id, (cash, qty)) in initial)
    m = Market(constrained, initial, accounts, Resting[], Set{Int}(), NamedTuple[])
    check(m)
    return m
end

function balance(m, id)
    a = m.accounts[id]
    return (; a.cash, a.shares, a.reserved_cash, a.reserved_shares)
end

# Ordered (price, quantity) asks, exact units. The affordable prefix is
# maximal because no more expensive unit can be taken past an unfunded one.
# For integer cents, take * price <= cash even if qty * price would overflow.
function buy_capacity(cash, requested::Int, limit, asks)
    left = requested
    for (price, qty) in asks
        limit !== nothing && price > limit && break
        need = min(qty, left)
        take = Int(min(need, fld(cash, price)))
        left -= take
        (left == 0 || take < need) && return requested - left
        cash -= take * convert(typeof(cash), price)
    end
    rest = limit === nothing ? 0 : Int(min(left, fld(cash, limit)))
    return requested - left + rest
end

# A negative quantity releases existing collateral.
function reserve!(a, bid, price, qty)
    if bid
        a.cash -= price * qty
        a.reserved_cash += price * qty
    else
        a.shares -= qty
        a.reserved_shares += qty
    end
end

# Capacity uses only resources free before the decision, even for self-fills.
# A market buy is priced only over executable depth. A sale can be funded
# without any bids. An unexecuted market remainder expires in either case.
function submit!(m, id::Int, owner::Int, bid::Bool, requested::Int, limit=nothing; seed=false)
    haskey(m.accounts, owner) || throw(ArgumentError("unknown owner"))
    id > 0 && id ∉ m.used || throw(ArgumentError("invalid or reused order ID"))
    requested > 0 || throw(ArgumentError("nonpositive request"))
    price = limit === nothing ? nothing : Money(limit)
    price === nothing || price > 0 || throw(ArgumentError("nonpositive limit"))
    eligible = findall(m.live) do o
        o.bid != bid && (price === nothing || (bid ? o.price <= price : o.price >= price))
    end
    sort!(eligible; by=i -> (bid ? m.live[i].price : -m.live[i].price, i))
    depth = sum((big(m.live[i].qty) for i in eligible); init=big(0))
    a = m.accounts[owner]
    affordable = if !m.constrained
        requested
    elseif bid
        buy_capacity(a.cash, requested, price, ((m.live[i].price, m.live[i].qty) for i in eligible))
    else
        Int(min(a.shares, requested))
    end
    if seed && (price === nothing || depth > 0 || affordable != requested)
        throw(ArgumentError("opening order must rest and be fully funded"))
    end

    submitted = affordable
    submitted > 0 && push!(m.used, id)
    left = submitted
    fills = NamedTuple[]
    for i in eligible
        left == 0 && break
        p = m.live[i]
        qty = min(left, p.qty)
        buyer, seller = bid ? (owner, p.owner) : (p.owner, owner)
        reserve!(m.accounts[p.owner], p.bid, p.price, -qty)
        m.accounts[buyer].cash -= p.price * qty
        m.accounts[buyer].shares += qty
        m.accounts[seller].cash += p.price * qty
        m.accounts[seller].shares -= qty
        left -= qty
        p.qty -= qty
        push!(fills, (; p.id, p.owner, p.price, qty, left=p.qty, buyer, seller))
    end
    append!(m.fills, fills)
    filter!(o -> o.qty > 0, m.live)
    resting = price === nothing ? 0 : left
    if resting > 0
        reserve!(a, bid, price, resting)
        push!(m.live, Resting(id, owner, bid, resting, price))
    end
    check(m)
    return (; requested, depth, affordable, submitted, executed=submitted-left, resting,
            expired=left-resting, fills)
end

function amend!(m, id, owner, new)
    i = findfirst(o -> o.id == id, m.live)
    i === nothing && throw(ArgumentError("stale order"))
    o = m.live[i]
    owner == o.owner || throw(ArgumentError("wrong owner"))
    new === nothing || 0 < new < o.qty || throw(ArgumentError("invalid reduction"))
    release = o.qty - something(new, 0)
    reserve!(m.accounts[owner], o.bid, o.price, -release)
    deleteat!(m.live, i)
    if new !== nothing
        o.qty = new
        push!(m.live, o)
    end
    check(m)
    return release
end
cancel!(m, id, owner) = amend!(m, id, owner, nothing)
reduce!(m, id, owner, new::Int) = amend!(m, id, owner, new)

# Reconstruct totals independently from signed fills. Check reservations
# against live orders and conserve cash and inventory separately.
function check(m)
    @assert all(o -> o.qty > 0 && o.price > 0, m.live)
    @assert allunique(o.id for o in m.live)
    totals = copy(m.initial)
    for f in m.fills, (id, sign) in ((f.buyer, 1), (f.seller, -1))
        cash, shares = totals[id]
        totals[id] = (cash - sign * f.price * f.qty, shares + sign * f.qty)
    end
    cash = shares = big(0)
    for (id, a) in m.accounts
        owned = [o for o in m.live if o.owner == id]
        @assert a.reserved_cash == sum((o.price * o.qty for o in owned if o.bid); init=0)
        @assert a.reserved_shares == sum((big(o.qty) for o in owned if !o.bid); init=0)
        @assert !m.constrained || (a.cash >= 0 && a.shares >= 0)
        @assert totals[id] == (a.cash + a.reserved_cash, a.shares + a.reserved_shares)
        cash += a.cash + a.reserved_cash
        shares += a.shares + a.reserved_shares
    end
    @assert cash == sum(first, values(m.initial))
    @assert shares == sum(last, values(m.initial))
    return true
end

end
