# State independent of the exchange ledger. Flows include both legs of a
# self-fill. Orders and in-transit passive credits encumber the totals.
Base.@kwdef mutable struct Holdings
    cash_flow::Int = 0
    share_flow::Int = 0
    bids::Int = 0
    asks::Int = 0
    due_cash::Int = 0
    due_shares::Int = 0
    since::Int = 1
    elapsed::Vector{Int} = zeros(Int,12)
    dirty::Bool = false
end

Base.@kwdef mutable struct MarketWindow
    slots::Int = 0
    two::Int = 0
    bid_only::Int = 0
    ask_only::Int = 0
    empty::Int = 0
    gap::Int = 0
    longest::Int = 0
    spread::Int = 0
    top_bid::Int = 0
    top_ask::Int = 0
    bids::Int = 0
    asks::Int = 0
    imbalance::Float64 = 0.0
end

Base.@kwdef mutable struct Accounts
    B::Union{Nothing,Int}
    owners::Vector{Holdings}
    touched::Vector{Int} = Int[]
    pending::Int = 0
    bids::Int = 0
    asks::Int = 0
    time::Int = 1
    stops::Vector{Int}
    windows::Vector{MarketWindow}
    midpoint::Vector{Float64}
    rows::Vector{NTuple{26,Int}} = NTuple{26,Int}[]
    touched_checks::Int = 0
    owner_checks::Int = 0
    full_checks::Int = 0
end

function Accounts(state, B::Union{Nothing,Int})
    T = state.params["end_time"]::Int
    @assert state.params["initial_time"] == 1 && T > 0
    stops = T % 4 == 0 ? collect((T ÷ 4):(T ÷ 4):T) : [T]
    ac = Accounts(; B, stops, owners=[Holdings() for _ in state.agents],
                  midpoint=Vector{Float64}(undef,T),
                  windows=[MarketWindow() for _ in 0:length(stops)])
    for side in (state.book.bids,state.book.asks), level in values(side), entry in level
        o = entry::LimitOrder{Int,Float64}
        rest!(ac,o.agent,o.is_bid,O.cents(o.price),get_size(o))
    end
    check_touched!(ac,state)
    checkpoint!(ac,state,0)
    return ac
end

function free_assets(h::Holdings, B::Int)
    return (10000B + h.cash_flow - h.bids - h.due_cash,
            B + h.share_flow - h.asks - h.due_shares)
end

# End-of-timestamp exposure. The previous free balances apply to [since,t).
function accrue!(h, B, t)
    dt = t - h.since
    @assert dt >= 0
    h.since = t
    (dt == 0 || isnothing(B)) && return
    cash, shares = free_assets(h,B)
    for (offset,lowcash,lowshares) in ((0,cash == 0,shares == 0),
                                       (4,cash < 10000,shares < 1),
                                       (8,cash < 50000,shares < 5))
        h.elapsed[offset+1] += lowcash * dt
        h.elapsed[offset+2] += lowshares * dt
        h.elapsed[offset+3] += (lowcash || lowshares) * dt
        h.elapsed[offset+4] += (lowcash && lowshares) * dt
    end
end

function touch!(ac::Accounts, id::Int)
    h = ac.owners[id]
    if !h.dirty
        accrue!(h,ac.B,ac.time)
        h.dirty = true
        push!(ac.touched,id)
    end
    return h
end

function rest!(ac::Accounts, id::Int, bid::Bool, price::Int, qty::Int)
    h = touch!(ac,id)
    if bid
        h.bids += price * qty
        ac.bids += qty
    else
        h.asks += qty
        ac.asks += qty
    end
    @assert min(h.bids,h.asks,ac.bids,ac.asks) >= 0
end

release!(ac::Accounts,id,bid,price,qty) = rest!(ac,id,bid,price,-qty)

function handle_fill!(ac::Accounts, agg::Int, passive::Int, passive_bid::Bool, price::Int, qty::Int)
    @assert price > 0 && qty > 0
    active, resting = touch!(ac,agg), touch!(ac,passive)
    buyer, seller = passive_bid ? (resting,active) : (active,resting)
    cost = price * qty
    buyer.cash_flow -= cost
    buyer.share_flow += qty
    seller.cash_flow += cost
    seller.share_flow -= qty
    release!(ac,passive,passive_bid,price,qty)
    if passive_bid
        resting.due_shares += qty
    else
        resting.due_cash += cost
    end
    ac.pending += 1
end

function credit!(ac::Accounts, id::Int, bid::Bool, price::Int, qty::Int)
    h = touch!(ac,id)
    if bid
        h.due_shares -= qty
    else
        h.due_cash -= price * qty
    end
    ac.pending -= 1
    @assert min(h.due_cash,h.due_shares,ac.pending) >= 0
end

function check_holder!(ac, state, id)
    a = state.agents[id]::NetTrader
    book = state.book
    @assert a.id == id && book.owners[id] === a.orders "Owner binding mismatch at owner $id"
    h = ac.owners[id]
    if isnothing(ac.B)
        @assert a.budget === nothing && book.ledger === nothing
    else
        # The D ledger is denominated in cents. Compare stored integer units
        # directly so no Float64 projection is involved.
        ledger = book.ledger::L.Ledger{L.DecimalContext,L.DecimalCash}
        account = ledger.accounts[id]
        @assert ledger.owners[id] === a && a.budget.account === account
        @assert account.free_cash.scale == account.reserved_cash.scale == account.pending_cash.scale == 100
        expected = (free_assets(h,ac.B)...,h.bids,h.asks,h.due_cash,h.due_shares)
        actual = (account.free_cash.units, account.free_shares, account.reserved_cash.units,
                  account.reserved_shares, account.pending_cash.units, account.pending_shares)
        @assert actual == expected && minimum(expected) >= 0 ("Balance mismatch",ac.time,id,expected,actual)
    end
    ac.owner_checks += 1
end

function check_touched!(ac::Accounts, state)
    for id in ac.touched
        check_holder!(ac,state,id)
        ac.owners[id].dirty = false
    end
    ac.touched_checks += length(ac.touched)
    empty!(ac.touched)
    @assert pending_credits(state.book) == (isnothing(ac.B) ? 0 : ac.pending)
end

function checkpoint!(ac,state,window)
    @assert ac.pending == pending_credits(state.book) == 0 && isempty(ac.touched)
    book = state.book
    n = length(ac.owners)
    @assert book.registry === state.agents && length(book.owners) == n
    live = Set{Int}()
    counts = zeros(Int,n)
    bids = zeros(Int,n)
    asks = zeros(Int,n)
    bid_units = 0
    for (bid,side) in ((true,book.bids),(false,book.asks)), (p,level) in side
        previous = 0
        @assert !isempty(level)
        for entry in level
            o = entry::LimitOrder{Int,Float64}
            id = o.agent
            q = get_size(o)
            @assert q > 0 && o.price === p && o.is_bid == bid && o.symbol == book.symbol
            # This workload has no explicit reduction requests.
            @assert o.id > previous && !(o.id in live) && o.size in book.live_sizes
            @assert book.owners[id][o.id] === o
            previous = o.id
            push!(live,o.id)
            counts[id] += 1
            if bid
                bids[id] += O.cents(p)*q
                bid_units += q
            else
                asks[id] += q
            end
        end
    end
    # Inclusion and equal cardinality exclude surplus and missing handles.
    @assert length(live) == length(book.live_sizes)
    @assert (ac.bids,ac.asks) == (bid_units,sum(asks))
    @assert isequal(book.best_bid,isempty(book.bids) ? NaN : maximum(keys(book.bids)))
    @assert isequal(book.best_ask,isempty(book.asks) ? NaN : minimum(keys(book.asks)))
    total_cash = total_shares = 0
    for (id,h) in enumerate(ac.owners)
        check_holder!(ac,state,id)
        @assert length(book.owners[id]) == counts[id]
        @assert (h.bids,h.asks,h.due_cash,h.due_shares) == (bids[id],asks[id],0,0)
        accrue!(h,ac.B,ac.time)
        total_cash += h.cash_flow
        total_shares += h.share_flow
        free = isnothing(ac.B) ? (0,0) : free_assets(h,ac.B)
        wealth = isnothing(ac.B) ? 0 : 20000 * ac.B + h.cash_flow + 10000 * h.share_flow
        push!(ac.rows,(window,ac.time-1,id,h.cash_flow,h.share_flow,h.bids,h.asks,free...,
                       h.bids,h.asks,h.due_cash,h.due_shares,wealth,h.elapsed...))
        fill!(h.elapsed,0)
    end
    @assert total_cash == total_shares == 0
    ac.full_checks += 1
end

function best_units(side, price)
    isnan(price) && return 0
    depth = 0
    for o in side[price]
        depth += get_size(o::LimitOrder{Int,Float64})
    end
    return depth
end

function count_slots!(w, dt, bids, asks, topbid, topask, spread)
    w.slots += dt
    if bids > 0 && asks > 0
        w.two += dt
        w.gap = 0
        w.spread += spread*dt
    else
        w.bid_only += (bids > 0)*dt
        w.ask_only += (asks > 0)*dt
        w.empty += (asks == bids == 0)*dt
        w.gap += dt
        w.longest = max(w.gap,w.longest)
    end
    w.bids += bids*dt
    w.asks += asks*dt
    w.top_bid += topbid*dt
    w.top_ask += topask*dt
    if bids+asks > 0
        w.imbalance += dt * ((bids-asks)/(bids+asks))
    end
end

# Selection can run before the simulation clock is updated. Use the actual
# selected time. A checkpoint inside an idle gap splits the elapsed interval.
function advance!(ac::Accounts, state, t::Int)
    @assert ac.time <= t <= last(ac.stops)+1
    t == ac.time && return
    @assert ac.pending == 0
    b = state.book
    bid, ask = b.best_bid, b.best_ask
    left, right = best_units(b.bids,bid), best_units(b.asks,ask)
    @assert (left>0) == (ac.bids>0) && (right>0) == (ac.asks>0)
    spread = left>0 && right>0 ? O.cents(ask)-O.cents(bid) : 0
    @assert left == 0 || right == 0 || spread > 0
    fill!(view(ac.midpoint,ac.time:t-1),(bid + ask)/2)
    while ac.time < t
        k = ac.full_checks
        stop = min(ac.stops[k]+1,t)
        for w in (ac.windows[k+1],ac.windows[1])
            count_slots!(w,stop-ac.time,ac.bids,ac.asks,left,right,spread)
        end
        ac.time = stop
        stop == ac.stops[k]+1 && checkpoint!(ac,state,k)
    end
    return
end

function finish!(ac::Accounts, state, sim)
    t = last(ac.stops)
    advance!(ac,state,t+1)
    @assert sim["current_time"] == t && ac.windows[1].slots == t
    @assert ac.full_checks == 1 + length(ac.stops)
    @assert ac.owner_checks == ac.touched_checks + ac.full_checks * length(ac.owners)
    observed = sim["mid_price"]::Vector{Float64}
    @assert length(observed) == t
    for i in eachindex(observed)
        @assert isequal(ac.midpoint[i],observed[i]) (i,ac.midpoint[i],observed[i])
    end
    @assert count(isnan,ac.midpoint) == t-ac.windows[1].two
    return
end

function write_accounts(ac::Accounts, dest)
    open(joinpath(dest,"accounts.csv"),"w") do io
        println(io,"window,through,owner,cash_flow,share_flow,bid_cents,ask_units,free_cash,free_shares,reserved_cash,reserved_shares,pending_cash,pending_shares,wealth,t_zero_cash,t_zero_shares,t_zero_either,t_zero_both,t_low_cash1,t_low_shares1,t_low_either1,t_low_both1,t_low_cash5,t_low_shares5,t_low_either5,t_low_both5")
        for r in ac.rows
            if ac.B === nothing
                println(io,join(r[1:7],','),repeat(",",19))
            else
                row(io,r...)
            end
        end
    end
    open(joinpath(dest,"market.csv"),"w") do io
        println(io,"window,through,slots,two_sided,bid_only,ask_only,empty,longest_gap,spread_cents_sum,best_bid_depth_sum,best_ask_depth_sum,bid_depth_sum,ask_depth_sum,imbalance_sum")
        for k in (eachindex(ac.stops)...,0)
            w = ac.windows[k+1]
            @assert w.slots == w.two + w.bid_only + w.ask_only + w.empty
            row(io,k,k==0 ? last(ac.stops) : ac.stops[k],w.slots,w.two,w.bid_only,
                w.ask_only,w.empty,w.longest,w.spread,w.top_bid,w.top_ask,w.bids,w.asks,w.imbalance)
        end
    end
end
