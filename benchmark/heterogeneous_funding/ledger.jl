# Observer only. A second price/time queue and signed transfers are driven by
# proposed decisions. Nothing here submits, cancels or settles a real order.
# Cash units are cents on the cent grid and 2^-1074 on the binary grid.
# BigInt also covers any stored subnormal and sums over the entire population.
const LedgerEvent = NTuple{9,Int}

mutable struct MirrorOrder
    id::Int
    owner::Int
    buy::Bool
    price::Float64
    qty::Int
    handle::Union{Nothing,Base.RefValue{Int}}
end

Base.@kwdef mutable struct MirrorAccount
    cash::BigInt
    shares::Int
    net_cash::BigInt = big(0)
    net_shares::Int = 0
    reserved_cash::BigInt = big(0)
    reserved_shares::Int = 0
    pending_cash::BigInt = big(0)
    pending_shares::Int = 0
end

mutable struct PassiveNote
    time::Int
    id::Int
    owner::Int
    buy::Bool
    price::Float64
    qty::Int
    left::Int
    message::Union{Nothing,Dict}
end

Base.@kwdef mutable struct Oracle
    scale::BigInt
    symbol::String
    agents::Vector{Agent}
    registry::Vector{Int}
    accounts::Vector{Union{Nothing,MirrorAccount}}
    bids::Vector{MirrorOrder} = MirrorOrder[]
    asks::Vector{MirrorOrder} = MirrorOrder[]
    live::Dict{Int,MirrorOrder} = Dict{Int,MirrorOrder}()
    counts::Vector{Int} = zeros(Int,length(agents))
    pending::Vector{PassiveNote} = PassiveNote[]
    outstanding::Int = 0
    touched::Vector{Int} = Int[]
    events::Vector{LedgerEvent} = LedgerEvent[]
    digest::SHA.SHA2_256_CTX = SHA.SHA2_256_CTX()
    event_count::Int = 0
    last_id::Int
    highest_id::Int = 0
    funded_claims::Int = 0
    unrestricted_updates::Int = 0
    cross_cash::BigInt = big(0)
    cross_shares::Int = 0
    cross_fills::Int = 0
    owner_checks::Int = 0
    opening_hash::String = ""
end

function exact_units(scale::BigInt, x::Float64)
    @assert x >= 0 && isfinite(x)
    if scale == 100
        n = round(Int,100*x)
        @assert n/100 === x
        return BigInt(n)
    end
    f,e = frexp(x)
    # A left shift by a negative count is exact here. Subnormal significands
    # have at least that many trailing zero bits.
    return BigInt(Int(ldexp(f,53))) << (e+1074-53)
end

function stored_units(scale, x::LOBABMSimulator.DecimalCash)
    @assert scale == x.scale == 100
    return x.units
end
function stored_units(scale, x::LOBABMSimulator.BinaryCash)
    @assert scale != 100
    return x.wide === nothing ? BigInt(x.units) << 1010 : x.wide
end

available_cash(a) = a.cash + a.net_cash - a.reserved_cash - a.pending_cash
available_shares(a) = a.shares + a.net_shares - a.reserved_shares - a.pending_shares

function Oracle(st)
    b = st.book
    @assert b.tick_size in (0.0,0.01)
    scale = iszero(b.tick_size) ? big(1) << 1074 : big(100)
    agents = Agent[st.agents[i] for i in 1:length(st.agents)]
    accounts = Union{Nothing,MirrorAccount}[]
    for a in agents
        # The public budget properties project currently free balances.
        # The original endowment is still in the two immutable input fields.
        budget = a.budget
        push!(accounts,isnothing(budget) ? nothing :
              MirrorAccount(cash=exact_units(scale,getfield(budget,:money)),
                            shares=getfield(budget,:shares)))
    end
    o = Oracle(;scale, symbol=b.symbol, agents, registry=collect(keys(st.agents)),
                accounts, last_id=st.params["first_id"])
    for side in (b.bids,b.asks), level in values(side), entry in level
        r = entry::LimitOrder{Int,Float64}
        mirror_rest!(o,MirrorOrder(r.id,r.agent,r.is_bid,r.price,get_size(r),r.size))
        o.highest_id = max(o.highest_id,r.id)
    end
    @assert o.highest_id == b.highest_id <= o.last_id
    @assert pending_credits(b) == 0
    full_ledger_check!(o,st)
    if b.ledger !== nothing && b.ledger.closed
        @assert stored_units(scale,b.ledger.opening_cash) == sum(a.cash for a in accounts)
        @assert b.ledger.opening_shares == sum(a.shares for a in accounts)
    end
    o.opening_hash = account_digest(o)
    return o
end

# Worst to best. At a shared price, the earliest ID is last and trades first.
# These agents never modify orders in place. Every fresh ID increases.
mirror_key(r) = (r.buy ? r.price : -r.price, -r.id)
mirror_side(o,buy) = buy ? o.bids : o.asks
quotes(o::Oracle) = (isempty(o.bids) ? NaN : last(o.bids).price,
                     isempty(o.asks) ? NaN : last(o.asks).price)

function reserve!(o,r,qty)
    a = o.accounts[r.owner]
    isnothing(a) && return
    if r.buy
        a.reserved_cash += exact_units(o.scale,r.price)*qty
        @assert a.reserved_cash >= 0 && available_cash(a) >= 0
    else
        a.reserved_shares += qty
        @assert a.reserved_shares >= 0 && available_shares(a) >= 0
    end
end

function mirror_rest!(o,r)
    @assert r.price > 0 && isfinite(r.price) && r.qty > 0 && !haskey(o.live,r.id)
    side = mirror_side(o,r.buy)
    insert!(side,searchsortedfirst(side,r;by=mirror_key),r)
    o.live[r.id] = r
    o.counts[r.owner] += 1
    reserve!(o,r,r.qty)
end

function mirror_remove!(o,r,k)
    side = mirror_side(o,r.buy)
    @assert side[k] === r && o.live[r.id] === r
    delete!(o.live,r.id)
    deleteat!(side,k)
    o.counts[r.owner] -= 1
end

function predict_event!(o,t,kind,id,qty,price,buy,owner,cross=-1,who=-1)
    push!(o.events,(t,kind,id,qty,reinterpret(Int,price),buy ? -1 : 1,owner,cross,who))
    o.event_count += 1
end

function cancel!(o::Oracle,t,owner,id)
    @assert o.outstanding == 0
    push!(o.touched,owner)
    r = get(o.live,id,nothing)
    isnothing(r) && return 0 # Stale expiration or a clock with no live target.
    @assert r.owner == owner
    reserve!(o,r,-r.qty)
    side = mirror_side(o,r.buy)
    mirror_remove!(o,r,searchsortedfirst(side,r;by=mirror_key))
    predict_event!(o,t,3,id,r.qty,r.price,r.buy,owner)
    return r.qty
end

# Traverse the actual counterfactual execution prefix of the mirror book,
# including levels made visible by a cancellation. A market buy has no
# executable tail. A buy limit pays its own limit for any resting units.
function mirror_capacity(o,a,buy,Q,price)
    market = isnothing(price)
    funded = !isnothing(a)
    cash = funded && buy ? available_cash(a) : big(0)
    need = big(0)
    xfree = affordable = 0
    for r in Iterators.reverse(mirror_side(o,!buy))
        if !market && (buy ? r.price > price : r.price < price)
            break
        end
        lot = min(Q-xfree,r.qty)
        xfree += lot
        if funded && buy
            p = exact_units(o.scale,r.price)
            cost = p*lot
            if need+cost <= cash
                affordable += lot
            elseif need < cash
                affordable += Int((cash-need) ÷ p)
            end
            need += cost
        end
        xfree == Q && break
    end
    U = funded && buy && market ? xfree : Q
    if !funded
        A, covered = Q, false
    elseif !buy
        free = available_shares(a)
        A = min(free,Q)
        covered = A < U <= free + a.reserved_shares
    else
        if !market && xfree < Q
            p = exact_units(o.scale,price)
            if need < cash
                affordable += Int(min(Q-xfree,(cash-need) ÷ p))
            end
            need += (Q-xfree)*p
        end
        A = affordable
        @assert (A < U) == (need > cash)
        covered = cash < need <= cash+a.reserved_cash
    end
    X = min(A,xfree)
    @assert 0 <= X <= A <= U <= Q
    return U,A,X,xfree,covered
end

function mirror_fill!(o,t,owner,id,r,qty)
    push!(o.touched,r.owner)
    reserve!(o,r,-qty)
    r.qty -= qty
    @assert r.qty >= 0
    cost = exact_units(o.scale,r.price)*qty
    buyer,seller = r.buy ? (r.owner,owner) : (owner,r.owner)
    b,s = o.accounts[buyer],o.accounts[seller]
    if !isnothing(b)
        b.net_cash -= cost
        b.net_shares += qty
    end
    if !isnothing(s)
        s.net_cash += cost
        s.net_shares -= qty
    end
    # Positive flows enter the funded population. Both legs are posted on
    # self-trades, but a passive receipt cannot finance the next ladder quote.
    if isnothing(b) != isnothing(s)
        o.cross_fills += 1
        o.cross_cash += isnothing(b) ? cost : -cost
        o.cross_shares += isnothing(b) ? -qty : qty
    end
    passive = o.accounts[r.owner]
    if !isnothing(passive)
        if r.buy
            passive.pending_shares += qty
        else
            passive.pending_cash += cost
        end
    end
    push!(o.pending,PassiveNote(t,r.id,r.owner,r.buy,r.price,qty,r.qty,nothing))
    predict_event!(o,t,4,r.id,qty,r.price,r.buy,r.owner,id,owner)
    if iszero(r.qty)
        mirror_remove!(o,r,length(mirror_side(o,r.buy)))
    end
end

function propose!(o::Oracle,t,owner,id,buy::Bool,Q::Int,price::Union{Float64,Nothing})
    @assert o.outstanding == 0 && Q > 0 && id == o.last_id+1
    market = isnothing(price)
    @assert market || (price > 0 && isfinite(price))
    o.last_id = id
    push!(o.touched,owner)
    a = o.accounts[owner]
    U,A,X,X_free,covered = mirror_capacity(o,a,buy,Q,price)
    L,E = market ? (0,A-X) : (A-X,0)
    @assert A == X+L+E && Q-A == (Q-U)+(U-A)
    fills = self_fills = partial_fills = 0
    left = X
    while left > 0
        r = last(mirror_side(o,!buy))
        qty = min(left,r.qty)
        fills += 1
        self_fills += r.owner == owner
        partial_fills += qty < r.qty
        mirror_fill!(o,t,owner,id,r,qty)
        left -= qty
    end
    if A > 0
        o.highest_id = id
        if L > 0
            mirror_rest!(o,MirrorOrder(id,owner,buy,price,L,nothing))
        end
        predict_event!(o,t,Int(!market),id,L+E,market ? NaN : price,buy,owner)
    end
    @assert isnothing(a) || (available_cash(a) >= 0 && available_shares(a) >= 0)
    return (;Q,U,A,X,L,E,X_free,fills,self_fills,partial_fills,covered)
end

function check_note(o,m,p)
    @assert length(m) == 10 && m["action"] == "UPDATE_ORDER" && m["book"] == o.symbol
    @assert (m["activation_time"],m["activation_priority"],m["recipient"],m["order_id"],
             m["is_bid"],m["exec_price"],m["exec_size"],m["order_size"]) ===
            (p.time,0,p.owner,p.id,p.buy,p.price,p.qty,p.left)
end

function notify!(o::Oracle,m)
    @assert o.outstanding == length(o.pending) > 0
    p = first(o.pending)
    check_note(o,m,p)
    a = o.accounts[p.owner]
    if isnothing(a)
        @assert isnothing(p.message)
        o.unrestricted_updates += 1
    else
        @assert p.message === m
        if p.buy
            a.pending_shares -= p.qty
        else
            a.pending_cash -= exact_units(o.scale,p.price)*p.qty
        end
        o.funded_claims += 1
    end
    popfirst!(o.pending)
    push!(o.touched,p.owner)
    return !isnothing(a)
end

function check_pending!(o,b)
    # Each funded claim binds to the actual message object. Unrestricted
    # updates remain in the FIFO of notices, but have no ledger entry.
    @assert iszero(o.outstanding) || length(o.pending) == o.outstanding-1
    n = count(p -> !isnothing(o.accounts[p.owner]),o.pending)
    @assert n == pending_credits(b)
    if n > 0
        for (key,c) in b.ledger.pending
            k = findfirst(p -> p.id == c.order_id && p.left == c.remainder,o.pending)
            @assert !isnothing(k)
            p = o.pending[k]
            @assert !isnothing(o.accounts[p.owner])
            @assert (p.time,p.owner,p.buy,p.qty,p.price) ===
                    (c.time,c.recipient,c.bid,c.size,c.price)
            @assert stored_units(o.scale,c.amount) == p.qty*exact_units(o.scale,p.price)
            check_note(o,key.message,p)
            @assert isnothing(p.message) || p.message === key.message
            p.message = key.message
        end
    end
    @assert all(p -> isnothing(o.accounts[p.owner]) == isnothing(p.message),o.pending)
    o.outstanding = length(o.pending)
end

function check_live!(o,b,r,x::LimitOrder{Int,Float64})
    @assert (r.id,r.owner,r.buy,r.price,r.qty) === (x.id,x.agent,x.is_bid,x.price,get_size(x))
    @assert x.symbol == o.symbol && x.size in b.live_sizes && r.qty > 0
    @assert b.owners[r.owner][r.id] === x
    if isnothing(r.handle)
        r.handle = x.size
    else
        @assert r.handle === x.size
    end
end

function check_owner!(o,st,i)
    b = st.book
    agent = st.agents[i]
    @assert agent === o.agents[i] && agent.id == i && agent.orders === b.owners[i]
    @assert length(agent.orders) == o.counts[i]
    for (id,x) in agent.orders
        r = o.live[id]
        @assert r.owner == i
        check_live!(o,b,r,x)
    end
    a = o.accounts[i]
    ledger = b.ledger
    @assert isnothing(ledger) || ledger.owners[i] === agent
    if isnothing(a)
        @assert isnothing(agent.budget) && (isnothing(ledger) || !haskey(ledger.accounts,i))
    else
        x = ledger.accounts[i]
        @assert x === agent.budget.account
        free = available_cash(a)
        shares = available_shares(a)
        @assert free >= 0 && shares >= 0 && a.reserved_cash >= 0 && a.reserved_shares >= 0
        @assert a.pending_cash >= 0 && a.pending_shares >= 0
        @assert free == stored_units(o.scale,x.free_cash) && shares == x.free_shares
        @assert a.reserved_cash == stored_units(o.scale,x.reserved_cash)
        @assert a.reserved_shares == x.reserved_shares
        @assert a.pending_cash == stored_units(o.scale,x.pending_cash)
        @assert a.pending_shares == x.pending_shares
    end
    o.owner_checks += 1
end

function check_quotes!(o,b)
    @assert b.symbol == o.symbol && b.highest_id == o.highest_id
    @assert length(o.live) == length(b.live_sizes)
    @assert isequal(quotes(o),(b.best_bid,b.best_ask))
    @assert !(b.best_bid >= b.best_ask)
    for (mirror,actual) in ((o.bids,b.bids),(o.asks,b.asks))
        @assert isempty(mirror) == isempty(actual)
        if !isempty(mirror)
            r = last(mirror)
            check_live!(o,b,r,first(actual[r.price]))
        end
    end
end

function full_ledger_check!(o,st)
    b = st.book
    check_quotes!(o,b)
    @assert b.registry === st.agents && length(b.owners) == length(o.agents)
    @assert collect(keys(st.agents)) == o.registry
    funded = count(!isnothing,o.accounts)
    @assert iszero(funded) == isnothing(b.ledger)
    if funded > 0
        l = b.ledger
        @assert length(l.accounts) == funded && l.closed == (funded == length(o.agents))
        @assert length(Base.IdSet{Any}(values(l.accounts))) == funded
    end
    handles = Base.IdSet{Base.RefValue{Int}}()
    cash = [big(0) for _ in o.agents]
    shares = zeros(Int,length(o.agents))
    for (buy,side) in ((true,b.bids),(false,b.asks))
        mirror = mirror_side(o,buy)
        k = length(mirror)
        for price in sort!(collect(keys(side));rev=buy)
            @assert !isempty(side[price])
            for x in side[price]
                r = mirror[k]
                @assert r.price === price && r.buy == buy
                check_live!(o,b,r,x)
                push!(handles,x.size)
                if buy
                    cash[x.agent] += exact_units(o.scale,x.price)*get_size(x)
                else
                    shares[x.agent] += get_size(x)
                end
                k -= 1
            end
        end
        @assert iszero(k)
    end
    @assert length(handles) == length(o.live)
    net_c = big(0)
    net_s = 0
    for (i,a) in enumerate(o.accounts)
        check_owner!(o,st,i)
        isnothing(a) && continue
        @assert a.reserved_cash == cash[i] && a.reserved_shares == shares[i]
        net_c += a.net_cash
        net_s += a.net_shares
    end
    @assert net_c == o.cross_cash && net_s == o.cross_shares
    if funded == length(o.agents)
        @assert net_c == net_s == o.cross_fills == 0
    end
end

# The small paths check all owners and all FIFO levels after every handler.
# On F, scan affected owners and both heads, then do a full terminal pass.
function check!(o::Oracle,st)
    check_pending!(o,st.book)
    if length(o.agents) <= 64
        full_ledger_check!(o,st)
    else
        check_quotes!(o,st.book)
        for i in unique!(o.touched)
            check_owner!(o,st,i)
        end
    end
    empty!(o.touched)
    n = length(o.events)
    hash = ""
    if n > 0
        bytes = reinterpret(UInt8,o.events)
        SHA.update!(o.digest,bytes)
        hash = bytes2hex(sha256(bytes))
        empty!(o.events)
    end
    return (;events=n,event_hash=hash)
end

# Stable records match the independent production-side holdings serializer
# in common.jl. These fingerprints use the observer's balances and queues.
function account_digest(o)
    io = IOBuffer()
    for i in o.registry
        a = o.accounts[i]
        if isnothing(a)
            println(io,i," unrestricted")
        else
            v = (available_cash(a)//o.scale,available_shares(a),
                 a.reserved_cash//o.scale,a.reserved_shares,
                 a.pending_cash//o.scale,a.pending_shares)
            println(io,i,' ',join(v," "))
        end
    end
    return bytes2hex(sha256(take!(io)))
end

function mirror_book_digest(o,b)
    io = IOBuffer()
    write(io,quotes(o)...,b.tick_size)
    for side in (o.bids,o.asks), r in Iterators.reverse(side)
        write(io,Int(r.buy),r.price,r.id,r.owner,r.qty)
    end
    return bytes2hex(sha256(take!(io)))
end

function event_hash(events)
    ctx = SHA.SHA2_256_CTX()
    buffer = Vector{LedgerEvent}(undef,4096)
    for start in 1:length(buffer):length(events)
        n = min(length(buffer),length(events)-start+1)
        for k in 1:n
            e = events[start+k-1]::Event{Int,Float64}
            buffer[k] = (e.time,e.type,e.order_id,e.size,reinterpret(Int,e.price),
                         e.direction,e.agent_id,e.cross_order,e.cross_agent)
        end
        SHA.update!(ctx,reinterpret(UInt8,buffer),72*n)
    end
    return bytes2hex(SHA.digest!(ctx))
end

function finish!(o::Oracle,st,sim)
    @assert isempty(o.touched) && isempty(o.events) && isempty(o.pending)
    @assert o.outstanding == pending_credits(st.book) == 0
    @assert o.last_id == sim["last_id"]
    ev = sim["events"]
    hash = event_hash(ev)
    @assert length(ev) == o.event_count && hash == bytes2hex(SHA.digest!(deepcopy(o.digest)))
    full_ledger_check!(o,st)
    # Rebuild signed transfers once more using only recorded passive rows.
    # The passive direction is the aggressor's signed inventory change.
    cash = [big(0) for _ in o.agents]
    shares = zeros(Int,length(o.agents))
    funded = unrestricted = 0
    for record in ev
        e = record::Event{Int,Float64}
        e.type == 4 || continue
        if isnothing(o.accounts[e.agent_id])
            unrestricted += 1
        else
            funded += 1
        end
        q = e.direction*e.size
        value = q*exact_units(o.scale,e.price)
        cash[e.cross_agent] -= value
        shares[e.cross_agent] += q
        cash[e.agent_id] += value
        shares[e.agent_id] -= q
    end
    @assert funded == o.funded_claims && unrestricted == o.unrestricted_updates
    @assert sum(cash) == sum(shares) == 0
    for (i,a) in enumerate(o.accounts)
        isnothing(a) && continue
        @assert a.net_cash == cash[i] && a.net_shares == shares[i]
        @assert a.pending_cash == a.pending_shares == 0
    end
    return (;events=o.event_count,event_hash=hash,book_hash=mirror_book_digest(o,st.book),
            account_hash=account_digest(o),o.opening_hash,o.funded_claims,
            o.unrestricted_updates,cross_cash=o.cross_cash//o.scale,o.cross_shares,
            o.cross_fills,o.owner_checks)
end
