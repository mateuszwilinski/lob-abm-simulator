# Only the adapter below reads production objects. No generated order is
# submitted for matching. Check all published orders, including unsampled IDs.
function natural(cfg, ref)
    observed = Draw[]
    capture = Ref{NamedTuple{(:price,:owner),Tuple{Xoshiro,Xoshiro}}}()
    function observe(stage, owner, action, id, t, marks)
        @assert stage === :seed && action == "SEED" && id == length(observed)+1 && t == 0
        push!(observed, Draw(only(marks), owner))
    end
    reason, detail = "", ""
    state = try
        X.setup(cfg; inputs=observe, capture=x -> capture[]=x)
    catch e
        e isa ArgumentError || rethrow()
        detail = e.msg
        if occursin("aggregate insufficiency", detail)
            reason = "aggregate"
        elseif occursin("no feasible owner after protecting originals", detail)
            reason = "assignment"
        elseif occursin("Locked or crossed generated book", detail) || occursin("position=", detail)
            reason = "price"
        else
            rethrow()
        end
        nothing
    end
    @assert observed == ref.draws[1:length(observed)]
    if reason != "price"
        @assert length(observed) == length(ref.draws)
        @assert tail(capture[].price) == ref.price_tail && tail(capture[].owner) == ref.owner_tail
    end
    return (; state, reason, detail)
end

function cents(p)
    c = round(Int, 100p)
    @assert 0 < c && isequal(c/100, p)
    return c
end

function freeze(state, draws, prices)
    b = state.book
    orders = Vector{Frozen}(undef, length(draws))
    seen = falses(length(draws))
    for (buy, side) in ((true,b.bids),(false,b.asks)), (p, level) in side
        @assert !isempty(level)
        previous = 0
        for entry in level
            o = entry::LimitOrder{Int,Float64}
            i = o.id
            @assert i > previous && !seen[i] && o.is_bid == buy == bid(draws[i])
            @assert get_size(o) == 1 && o.price === p && cents(p) == prices[i]
            @assert o.symbol == b.symbol && o.size in b.live_sizes
            @assert state.agents[o.agent].orders[i] === o
            orders[i] = Frozen(i, o.agent, o.price, buy, get_size(o), o.symbol, draws[i].sampled)
            previous = i
            seen[i] = true
        end
    end
    @assert all(seen) && length(b.live_sizes) == length(draws)
    return orders
end
order_hash(orders) = digest(NTuple{5,Int}[(o.id,o.owner,cents(o.price),o.bid,o.quantity) for o in orders])

# All monetary fields are checked in integer cents. Compare the raw scaled
# balances to avoid allocating BigInts for a reporting conversion per owner.
function balances(ledger, agents, B, c)
    if B === nothing
        @assert ledger === nothing && all(a -> a.budget === nothing, values(agents))
        return ""
    end
    @assert ledger.closed && length(ledger.accounts) == length(ledger.owners) == N
    @assert ledger.context.scale == 100 && ledger.context.step == 1
    @assert ledger.opening_cash.units == 10000B*N && ledger.opening_shares == B*N
    records = Vector{NTuple{6,Int}}(undef,N)
    accounts = Base.IdSet{L.Account{L.DecimalCash}}()
    for i in 1:N
        a = agents[i]::NetTrader
        x = ledger.accounts[i]
        @assert ledger.owners[i] === a && a.budget.account === x
        @assert getfield(a.budget,:money) === 100.0B && getfield(a.budget,:shares) == B
        push!(accounts,x)
        @assert x.free_cash.scale == x.reserved_cash.scale == x.pending_cash.scale == 100
        records[i] = (x.free_cash.units, x.free_shares, x.reserved_cash.units,
                      x.reserved_shares, x.pending_cash.units, x.pending_shares)
        @assert records[i] == (10000B-c.cash[i], B-c.shares[i], c.cash[i], c.shares[i], 0, 0)
        @assert minimum(records[i]) >= 0
    end
    @assert length(accounts) == N
    return digest(records)
end

function verify(state, d, ref, prices, target, B, seed)
    (; agents, book, messages, params, edges) = state
    v = length(prices)
    @assert edges == 4000 && length(agents) == length(book.owners) == N
    @assert book.registry === agents && book.seeding && book.tick_size === 0.01
    @assert book.symbol == d.cfg["symbol"] && book.accepted_ids === nothing
    @assert isempty(messages) && messages.sequence == 0 && !isdefined(messages,:rng)
    @assert pending_credits(book) == 0 && book.highest_id == v
    @assert params["first_id"] == v+1 && params["init_volume"] == v && params["seed"] == seed
    @assert length(params["fundamental_dynamics"]) == 72000 && all(==(100.0),params["fundamental_dynamics"])
    for k in ("initial_time","end_time","tick_size","save_events","snapshots","levels",
              "fundamental_price","init_book_sigma")
        @assert params[k] === d.cfg[k]
    end
    frozen = freeze(state, ref.draws, prices)
    owners = [o.owner for o in frozen]
    @assert owners == target
    actual = order_hash(frozen)
    expected = digest(NTuple{5,Int}[(i,target[i],prices[i],bid(ref.draws[i]),1) for i in 1:v])
    @assert actual == expected
    c = commitments(ref.draws, prices, owners, N)
    for (id, original) in zip(keys(agents), d.registry)
        a = agents[id]::NetTrader
        @assert id === original === a.id && a.orders === book.owners[id] && length(a.orders) == c.lots[id]
        @assert a.neighbors == d.graph[id]
    end
    @assert length(book.bids) == length(unique(p for (p,r) in zip(prices,ref.draws) if bid(r)))
    @assert length(book.asks) == length(unique(p for (p,r) in zip(prices,ref.draws) if !bid(r)))
    bestbuy = maximum((o.price for o in frozen if o.bid); init=-Inf)
    bestsell = minimum((o.price for o in frozen if !o.bid); init=Inf)
    @assert isequal(book.best_bid, isfinite(bestbuy) ? bestbuy : NaN)
    @assert isequal(book.best_ask, isfinite(bestsell) ? bestsell : NaN)
    @assert bestbuy < bestsell && isequal(mid_price(book), (book.best_bid+book.best_ask)/2)
    accounts_hash = balances(book.ledger, agents, B, c)
    return (; actual, expected, frozen, owners, c, accounts_hash)
end

# Exercise future stream construction on copies only. Never enqueue, initiate
# a strategy or consume a draw on a live generator.
function future(state)
    seed = state.params["seed"]
    calendar = EventCalendar()
    settings = L._scheduler(calendar, state.agents, state.params)
    @assert isempty(settings.ranks) && settings.random
    tie = tail(calendar.rng)
    @assert tie == tail(Xoshiro(xor(seed,Int(0x5343484544554c45))))
    samples = UInt64[]
    for i in 1:N
        streams = L.agent_streams(seed, state.agents[i])
        @assert length(streams) == 11
        for (role,rng) in zip((1,2,4,5,3,6,7,8,9,10,11), streams)
            r = copy(rng)
            check = Xoshiro(UInt64[0x4c4f4241424d524e, 1, seed, i, role])
            for _ in 1:3
                x = rand(r,UInt64)
                @assert x == rand(check, UInt64)
                push!(samples,x)
            end
        end
    end
    return digest(samples), tie
end
