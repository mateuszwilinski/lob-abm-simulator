# IIa's independent balance reconstruction, with distinct initial cash and
# inventory, fixed windows and exact half-cent midpoint diagnostics. All
# paths here are fully funded on both sides.
const Holdings = D.Holdings
const ACCOUNT_PERIOD = 18_000

Base.@kwdef mutable struct MarketWindow
    slots::Int = 0
    two::Int = 0
    bid_only::Int = 0
    ask_only::Int = 0
    empty::Int = 0
    gap::Int = 0
    longest::Int = 0
    leading::Int = 0
    gaps::Int = 0
    min_mid::Int = typemax(Int)
    mid_sum::Int = 0
    spread::Int = 0
    top_bid::Int = 0
    top_ask::Int = 0
    bids::Int = 0
    asks::Int = 0
    imbalance::Float64 = 0.0
end

Base.@kwdef mutable struct Accounts
    bc::Int
    bs::Int
    prior_cash_flow::Int = 0
    prior_share_flow::Int = 0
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

function Accounts(state, bc::Int, bs::Int)
    T = state.params["end_time"]::Int
    @assert state.params["initial_time"] == 1 && T > 0 && T % ACCOUNT_PERIOD == 0
    @assert bc > 0 && bs > 0
    stops = collect(ACCOUNT_PERIOD:ACCOUNT_PERIOD:T)
    ac = Accounts(; bc, bs, stops, owners=[Holdings() for _ in state.agents],
                  midpoint=Vector{Float64}(undef,T),
                  windows=[MarketWindow() for _ in stops])
    sizehint!(ac.rows,(1+length(stops))*length(ac.owners))
    for side in (state.book.bids,state.book.asks), level in values(side), entry in level
        o = entry::LimitOrder{Int,Float64}
        rest!(ac,o.agent,o.is_bid,O.cents(o.price),get_size(o))
    end
    check_touched!(ac,state)
    checkpoint!(ac,state,0)
    return ac
end

function free_assets(h::Holdings, bc::Int, bs::Int)
    return (10000 * bc + h.cash_flow - h.bids - h.due_cash,
            bs + h.share_flow - h.asks - h.due_shares)
end

# End-of-timestamp exposure. The previous free balances apply to [since,t).
function accrue!(h, bc, bs, t)
    dt = t - h.since
    @assert dt >= 0
    h.since = t
    dt == 0 && return
    cash, shares = free_assets(h,bc,bs)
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
        accrue!(h,ac.bc,ac.bs,ac.time)
        ac.prior_cash_flow += h.cash_flow
        ac.prior_share_flow += h.share_flow
        h.dirty = true
        push!(ac.touched,id)
    end
    return h
end

function rest!(ac::Accounts, id::Int, bid::Bool, price::Int, qty::Int)
    @assert price > 0 && qty != 0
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
    @assert price > 0 && qty > 0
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
    ledger = book.ledger::L.Ledger{L.DecimalContext,L.DecimalCash}
    account = ledger.accounts[id]
    @assert ledger.owners[id] === a && a.budget.account === account
    @assert account.free_cash.scale == account.reserved_cash.scale == account.pending_cash.scale == 100
    expected = (free_assets(h,ac.bc,ac.bs)...,h.bids,h.asks,h.due_cash,h.due_shares)
    actual = (account.free_cash.units, account.free_shares, account.reserved_cash.units,
              account.reserved_shares, account.pending_cash.units, account.pending_shares)
    @assert actual == expected && minimum(expected) >= 0 ("Balance mismatch",ac.time,id,expected,actual)
    ac.owner_checks += 1
end

function check_touched!(ac::Accounts, state)
    # Untouched owners retain their last verified balances. Changes across
    # touched accounts (including any pending receipts) must net to zero.
    for id in ac.touched
        check_holder!(ac,state,id)
        h = ac.owners[id]
        ac.prior_cash_flow -= h.cash_flow
        ac.prior_share_flow -= h.share_flow
        h.dirty = false
    end
    @assert ac.prior_cash_flow == ac.prior_share_flow == 0
    ac.touched_checks += length(ac.touched)
    empty!(ac.touched)
    @assert pending_credits(state.book) == ac.pending
end

function checkpoint!(ac,state,window)
    @assert ac.pending == pending_credits(state.book) == 0 && isempty(ac.touched)
    book = state.book
    n = length(ac.owners)
    @assert book.registry === state.agents && length(book.owners) == n
    ledger = book.ledger::L.Ledger{L.DecimalContext,L.DecimalCash}
    @assert ledger.closed && length(ledger.accounts) == length(ledger.owners) == n
    @assert ledger.opening_cash.units == 10000 * ac.bc * n && ledger.opening_shares == ac.bs * n
    @assert length(Base.IdSet{L.Account{L.DecimalCash}}(values(ledger.accounts))) == n
    live = Set{Int}()
    handles = Base.IdSet{Base.RefValue{Int}}()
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
            push!(handles,o.size)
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
    @assert length(live) == length(handles) == length(book.live_sizes)
    @assert (ac.bids,ac.asks) == (bid_units,sum(asks))
    @assert isequal(book.best_bid,isempty(book.bids) ? NaN : maximum(keys(book.bids)))
    @assert isequal(book.best_ask,isempty(book.asks) ? NaN : minimum(keys(book.asks)))
    total_cash = total_shares = 0
    for (id,h) in enumerate(ac.owners)
        check_holder!(ac,state,id)
        @assert length(book.owners[id]) == counts[id]
        @assert (h.bids,h.asks,h.due_cash,h.due_shares) == (bids[id],asks[id],0,0)
        accrue!(h,ac.bc,ac.bs,ac.time)
        total_cash += h.cash_flow
        total_shares += h.share_flow
        free = free_assets(h,ac.bc,ac.bs)
        wealth = 10000 * (ac.bc + ac.bs) + h.cash_flow + 10000 * h.share_flow
        @assert wealth == free[1] + h.bids + 10000 * (free[2] + h.asks)
        push!(ac.rows,(window,ac.time-1,id,h.cash_flow,h.share_flow,h.bids,h.asks,free...,
                       h.bids,h.asks,h.due_cash,h.due_shares,wealth,h.elapsed...))
        fill!(h.elapsed,0)
    end
    @assert total_cash == total_shares == 0
    ac.full_checks += 1
end

function count_slots!(w, dt, bids, asks, topbid, topask, spread, mid)
    @assert dt > 0
    w.slots += dt
    if bids > 0 && asks > 0
        w.two += dt
        w.gap = 0
        @assert mid > spread > 0
        w.spread += spread*dt
        w.min_mid = min(w.min_mid,mid)
        w.mid_sum += mid*dt
    else
        w.bid_only += (bids > 0)*dt
        w.ask_only += (asks > 0)*dt
        w.empty += (asks == bids == 0)*dt
        w.gaps += iszero(w.gap)
        w.leading += iszero(w.two)*dt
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

# Verify the interruption-safe market statistics using the actual completed
# midpoint series, separately from the interval-based updates.
function check_midpoints(w, prices)
    gap = longest = leading = gaps = two = total = 0
    lowest = typemax(Int)
    for p in prices
        if isnan(p)
            gaps += iszero(gap)
            gap += 1
            leading += iszero(two)
            longest = max(longest,gap)
        else
            @assert isfinite(p) && p > 0
            half_cents = round(Int,200p)
            two += 1
            gap = 0
            total += half_cents
            lowest = min(lowest,half_cents)
        end
    end
    @assert (w.two,w.longest,w.leading,w.gap,w.gaps,w.min_mid,w.mid_sum) ==
            (two,longest,leading,gap,gaps,lowest,total)
end

# Accumulate final slot states through t-1. A single idle interval may
# close several windows. A same-time passive reply consumes no extra slot.
function advance!(ac::Accounts, state, t::Int)
    @assert ac.time <= t <= last(ac.stops)+1
    t == ac.time && return
    @assert ac.pending == 0
    b = state.book
    bid, ask = b.best_bid, b.best_ask
    left, right = D.best_units(b.bids,bid), D.best_units(b.asks,ask)
    @assert (left>0) == (ac.bids>0) && (right>0) == (ac.asks>0)
    if left>0 && right>0
        lo, hi = O.cents(bid), O.cents(ask)
        spread, mid = hi-lo, hi+lo
    else
        spread = mid = 0
    end
    fill!(view(ac.midpoint,ac.time:t-1),(ask + bid)/2)
    while ac.time < t
        k = ac.full_checks
        stop = min(ac.stops[k]+1,t)
        w = ac.windows[k]
        count_slots!(w,stop-ac.time,ac.bids,ac.asks,left,right,spread,mid)
        ac.time = stop
        if ac.time == ac.stops[k]+1
            @assert w.slots == ACCOUNT_PERIOD
            check_midpoints(w,view(ac.midpoint,stop-w.slots:stop-1))
            checkpoint!(ac,state,k)
        end
    end
    return
end

function finish!(ac::Accounts, state, sim)
    t = last(ac.stops)
    advance!(ac,state,t+1)
    @assert sim["current_time"] == t && sum(w.slots for w in ac.windows) == t
    @assert ac.full_checks == 1 + length(ac.stops)
    @assert ac.owner_checks == ac.touched_checks + ac.full_checks * length(ac.owners)
    observed = sim["mid_price"]::Vector{Float64}
    @assert length(observed) == t
    for i in eachindex(observed)
        @assert reinterpret(UInt64,ac.midpoint[i]) == reinterpret(UInt64,observed[i]) (i,ac.midpoint[i],observed[i])
    end
    @assert count(isnan,ac.midpoint) == t-sum(w.two for w in ac.windows)
    return
end

function write_accounts(ac::Accounts, dest)
    open(joinpath(dest,"accounts.csv"),"w") do io
        println(io,"window,through,owner,cash_flow,share_flow,bid_cents,ask_units,free_cash,free_shares,reserved_cash,reserved_shares,pending_cash,pending_shares,wealth,t_zero_cash,t_zero_shares,t_zero_either,t_zero_both,t_low_cash1,t_low_shares1,t_low_either1,t_low_both1,t_low_cash5,t_low_shares5,t_low_either5,t_low_both5")
        for r in ac.rows
            row(io,r...)
        end
    end
    open(joinpath(dest,"market.csv"),"w") do io
        println(io,"window,through,slots,two_sided,bid_only,ask_only,empty,longest_gap,spread_cents_sum,best_bid_depth_sum,best_ask_depth_sum,bid_depth_sum,ask_depth_sum,imbalance_sum,leading_gap,trailing_gap,gap_count,min_mid_halfcents,mid_halfcents_sum")
        for k in 1:(ac.full_checks-1)
            w = ac.windows[k]
            @assert w.slots == w.two + w.bid_only + w.ask_only + w.empty
            row(io,k,ac.stops[k],w.slots,w.two,w.bid_only,
                w.ask_only,w.empty,w.longest,w.spread,w.top_bid,w.top_ask,w.bids,w.asks,w.imbalance,
                w.leading,w.gap,w.gaps,iszero(w.two) ? "" : w.min_mid,w.mid_sum)
        end
    end
end
