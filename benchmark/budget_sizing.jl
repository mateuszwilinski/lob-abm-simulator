# Read-only network observations. Money fields ending in _ct are integer cents.
# Only this diagnostic projects free pooled cash onto cents for the comparison.
include("../test/accounting/reference.jl")

const Lot = Tuple{Int,Int}
cents(x) = round(Int, 100x)
function price_ct(p)
    n = cents(p)
    @assert n / 100 == p && n > 0
    return n
end
residual(cash, ct) = fma(cash, 100.0, -Float64(ct)) / 100

# Sample settled boundaries before each decision, not between passive replies.
# Rescan actual live quantities (including partially filled seed orders).
function account(book, pool)
    cash, shares = Int128(0), 0
    for (p, level) in book.bids
        n = price_ct(p)
        for o in level
            cash += Int128(n) * get_size(o::LimitOrder{Int,Float64})
        end
    end
    for level in values(book.asks), o in level
        shares += get_size(o::LimitOrder{Int,Float64})
    end
    return (; free=pool.money, inventory=pool.shares, bid_ct=Int(cash), asks=shares)
end

# Keep only the relevant price/quantity prefix for manual inspection. Include
# the first ineligible level if the historical traversal stops there.
function ladder(lots, demand, limit)
    io = IOBuffer()
    for (p,q) in lots
        position(io) > 0 && print(io, '|')
        print(io, p, 'x', q)
        demand -= q
        (demand <= 0 || (limit !== nothing && p > limit)) && break
    end
    return String(take!(io))
end

function observe_size(st, m, streams, id, funds)
    owner, t = Int(m["recipient"]), Int(m["activation_time"])
    a = st.agents[owner]::NetTrader
    b = st.book
    source = isnothing(m["info"])
    market = m["action"] == "MARKET_ORDER"
    r = copy(if market
        source ? streams.market_marks : streams.follower_market
    else
        source ? streams.limit_marks : streams.follower_limit
    end)
    size_z = randn(r)
    demand = round(Int, max(1, size_z * a.size_sigma + a.size))
    price_z = market ? NaN : randn(r)
    buy = source ? rand(r, Bool) : m["is_bid"]
    ref = mid_price(b)
    isnan(ref) && (ref = st.params["fundamental_dynamics"][t])
    # Mirror the final cent quote, then verify it against the actual submission.
    price = market ? Inf : round(round((ref + price_z * a.sigma) / 0.01) * 0.01, sigdigits=15)
    limit = market ? nothing : price_ct(price)
    # This is the prediction of the historical implementation only. Submitted
    # quantity is independently recovered from executions and the final row.
    predicted = L.available_budget(a.budget, buy, b, demand, price)
    ct = cents(funds.free)
    @assert ct >= 0
    depth, quotes = 0, ""
    side = buy ? b.asks : b.bids
    if buy
        asks = Lot[]
        for (p, level) in side
            n = price_ct(p)
            for o in level
                q = get_size(o::LimitOrder{Int,Float64})
                push!(asks,(n,q))
                (market || p <= price) && (depth += q)
            end
        end
        # A counterfactual changes only arithmetic, retaining the early break
        # in dictionary order. The oracle then sorts stably by resting price.
        walk = BudgetReference.buy_capacity(Int128(ct), demand, limit, asks)
        ordered = sort(asks; by=first, alg=Base.Sort.MergeSort)
        feasible = BudgetReference.buy_capacity(Int128(ct), demand, limit, ordered)
        if predicted != feasible || walk != feasible
            quotes = (ladder(asks,demand,limit), ladder(ordered,demand,limit))
        end
    else
        for (p, level) in side
            (market || p >= price) || continue
            for o in level
                depth += get_size(o::LimitOrder{Int,Float64})
            end
        end
        walk = feasible = min(funds.inventory, demand)
    end
    return (; id, owner, t, source, market, buy, size_z, price_z, price, demand, depth,
            absent=isempty(side), predicted, walk, feasible, quotes,
            best_bid=b.best_bid, best_ask=b.best_ask)
end

# Reconcile one actual attempt, including suppression, using contiguous events
# for its aggressive ID. A zero remainder can mean a complete fill.
function size_row(a, submitted, executed, resting)
    @assert submitted == a.predicted
    @assert executed == min(submitted, a.depth)
    @assert resting == (a.market ? 0 : submitted-executed)
    outcome = submitted == 0 ? "zero" : submitted == a.demand ? "full" : "reduced"
    difference = submitted < a.feasible ? "under" : submitted > a.feasible ? "over" : "equal"
    reason = a.walk == a.feasible ? (a.walk == submitted ? "none" : "arithmetic") :
             (a.walk == submitted ? "traversal" : "both")
    cash = a.buy && a.feasible < (a.market ? min(a.depth,a.demand) : a.demand)
    inventory = !a.buy && a.feasible < a.demand
    return (; origin=a.source ? "source" : "follower", side=a.buy ? "buy" : "sell",
            kind=a.market ? "market" : "limit", requested=a.demand, affordable=a.feasible,
            traversal=a.walk, submitted, executed, resting, expired=submitted-executed-resting,
            absent=a.absent, insufficient_depth=a.depth<a.demand, cash, inventory,
            outcome, difference, reason)
end

function write_counts(path, counts)
    open(path,"w") do io
        println(io, join(keys(first(keys(counts))),','),",count")
        for (key,n) in sort!(collect(counts); by=x -> Tuple(first(x)))
            println(io, join(values(key),','),',',n)
        end
    end
end

function reconcile(dir, decisions, terminal, events)
    # Every execution has already been checked against the delivered credit.
    # Roll commitments independently from the event stream and require exact
    # agreement with the live book scan after every fully settled decision.
    counts = Dict{NamedTuple,Int}()
    first_state = first(decisions).funds
    bid, ask = first_state.bid_ct, first_state.asks
    cash0 = cents(first_state.free) + bid
    shares0 = first_state.inventory + ask
    credits = 0
    index = 1
    io = IOBuffer()
    for (i,d) in enumerate(decisions)
        @assert credits == d.credits
        a = d.attempt
        executed = submitted = resting = 0
        if a === nothing
            if d.target != 0
                e = events[index]
                @assert (e.type,e.agent_id,e.time,e.order_id) == (3,d.owner,d.time,d.target)
                e.direction == -1 ? (bid -= price_ct(e.price)*e.size) : (ask -= e.size)
                index += 1
            end
        else
            while index <= length(events) && events[index].type == 4 && events[index].cross_order == a.id
                e = events[index]
                @assert e.cross_agent == a.owner && e.time == a.t && e.direction == (a.buy ? 1 : -1)
                e.direction == -1 ? (bid -= price_ct(e.price)*e.size) : (ask -= e.size)
                credits += 1
                executed += e.size
                index += 1
            end
            if index <= length(events) && events[index].order_id == a.id && events[index].type in (0,1)
                e = events[index]
                @assert e.agent_id == a.owner && e.time == a.t && e.direction == (a.buy ? -1 : 1)
                @assert a.market ? e.type == 0 && isnan(e.price) : e.type == 1 && e.price == a.price
                submitted = executed + e.size
                @assert submitted > 0
                if !a.market
                    resting = e.size
                    a.buy ? (bid += price_ct(e.price)*resting) : (ask += resting)
                end
                index += 1
            end
            key = size_row(a,submitted,executed,resting)
            counts[key] = get(counts,key,0)+1
            println(io,join((a.id,a.t,a.owner,a.size_z,a.price_z,a.price,values(d.funds)...,values(key)...), '\t'))
            if key.reason != "none"
                S.append_row(joinpath(dir,"differences.csv"),
                    (; decision=i, time=d.time, id=a.id, owner=d.owner, cash_free=d.funds.free,
                       cash_ct=cents(d.funds.free), a.best_bid, a.best_ask, a.price, a.depth, key...,
                       native=a.quotes[1], ordered=a.quotes[2]))
            end
        end
        after = i == length(decisions) ? terminal : decisions[i+1].funds
        @assert (bid,ask) == (after.bid_ct,after.asks)
        @assert cents(after.free)+bid == cash0 && after.inventory+ask == shares0
    end
    @assert index == length(events)+1
    write_counts(joinpath(dir,"sizes.csv"),counts)
    # Block summaries keep independent extrema and the worst observation.
    balances = [d.funds for d in decisions]
    push!(balances,terminal)
    for indices in Iterators.partition(eachindex(balances), 1000)
        batch = balances[indices]
        errors = [abs(residual(x.free,cash0-x.bid_ct)) for x in batch]
        err, j = findmax(errors)
        S.append_row(joinpath(dir,"settlement.csv"),(; first=first(indices)-1, last=last(indices)-1,
            min_free=minimum(x.free for x in batch), min_shares=minimum(x.inventory for x in batch),
            negative=count(x -> x.free<0 || x.inventory<0,batch),
            max_share_error=maximum(abs(x.inventory+x.asks-shares0) for x in batch),
            max_cash_error=err, worst=indices[j]-1, batch[j]...))
    end
    return Dict("decisions"=>length(decisions),"attempt_sha256"=>digest(take!(io)),
                "initial"=>Dict(string(k)=>v for (k,v) in pairs(first_state)), "terminal"=>Dict(string(k)=>v for (k,v) in pairs(terminal)))
end
