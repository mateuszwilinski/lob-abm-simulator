# Fingerprints are built after the timed run. No object addresses, heap layout,
# display strings, implicit ordering of map fields or struct padding are hashed.
function model_hash(streams)
    tail = UInt64[]
    for i in 1:O.N, rng in streams[i]
        r = copy(rng)
        for _ in 1:12
            push!(tail, rand(r,UInt64))
        end
    end
    @assert length(tail) == 12 * 11 * O.N
    return O.digest(tail)
end

function event_digest(events)
    # Stream all nine fields in fixed-size chunks even on the deepest paths.
    ctx = SHA.SHA2_256_CTX()
    buf = Vector{NTuple{9,Int}}(undef,4096)
    for start in 1:length(buf):length(events)
        n = min(length(buf),length(events)-start+1)
        for k in 1:n
            e = events[start+k-1]::Event{Int,Float64}
            buf[k] = (e.time,e.type,e.order_id,e.size,reinterpret(Int,e.price),e.direction,
                      e.agent_id,e.cross_order,e.cross_agent)
        end
        SHA.update!(ctx, reinterpret(UInt8,buf), 9*8*n)
    end
    return bytes2hex(SHA.digest!(ctx))
end

function final_holdings(state)
    (; book, agents) = state
    @assert book.registry === agents && book.symbol == "ABC" && !book.seeding
    @assert length(agents) == length(book.owners) == O.N && pending_credits(book)==0
    @assert isequal(book.best_bid, isempty(book.bids) ? NaN : maximum(keys(book.bids)))
    @assert isequal(book.best_ask, isempty(book.asks) ? NaN : minimum(keys(book.asks)))
    @assert isnan(mid_price(book)) || book.best_bid < book.best_ask
    buf = IOBuffer()
    write(buf, book.best_bid, book.best_ask, book.tick_size)
    lots, cash, shares = zeros(Int,O.N), zeros(Int,O.N), zeros(Int,O.N)
    seen = Set{Int}()
    handles = Base.IdSet{Base.RefValue{Int}}()
    for (bid,side) in ((true,book.bids),(false,book.asks))
        write(buf,length(side))
        for p in sort!(collect(keys(side)); rev=bid)
            @assert !isempty(side[p])
            previous = 0
            for entry in side[p]
                o = entry::LimitOrder{Int,Float64}
                i, q = o.agent, get_size(o)
                @assert o.id > previous && o.id <= book.highest_id && q > 0
                @assert o.price === p && o.is_bid == bid && o.symbol == book.symbol
                @assert o.size in book.live_sizes && agents[i].orders[o.id] === o
                push!(seen,o.id)
                push!(handles,o.size)
                previous = o.id
                lots[i] += 1
                if bid
                    cash[i] += O.cents(p)*q
                else
                    shares[i] += q
                end
                write(buf,o.id,i,p,Int(bid),q)
            end
        end
    end
    @assert sum(lots)==length(seen)==length(handles)==length(book.live_sizes)
    ledger = book.ledger
    if ledger !== nothing
        @assert ledger.closed && length(ledger.accounts) == O.N
    end
    accounts = NTuple{6,Int}[]
    for i in 1:O.N
        a = agents[i]::NetTrader
        @assert a.id == i && a.orders === book.owners[i] && length(a.orders) == lots[i]
        if ledger === nothing
            @assert isnothing(a.budget)
            continue
        end
        x = ledger.accounts[i]
        @assert ledger.owners[i] === a && a.budget.account === x
        @assert x.free_cash.scale == x.reserved_cash.scale == x.pending_cash.scale == 100
        @assert x.reserved_cash.units==cash[i] && x.reserved_shares==shares[i]
        @assert x.pending_cash.units==x.pending_shares==0
        @assert min(x.free_cash.units,x.free_shares)>=0
        push!(accounts,(x.free_cash.units,x.free_shares,cash[i],shares[i],0,0))
    end
    if ledger !== nothing
        @assert sum(t -> t[1]+t[3],accounts)==ledger.opening_cash.units
        @assert sum(t -> t[2]+t[4],accounts)==ledger.opening_shares
    end
    return (; live=length(seen), book_hash=bytes2hex(sha256(take!(buf))),
            owners_hash=registry_digest(agents), accounts_hash=isempty(accounts) ? "" : O.digest(accounts))
end

# Drain in actual raw pop order only after all dispatch checks are finished.
function queue_digest!(q, stop, due)
    queued = length(q)
    processed = q.sequence - queued
    pending_followers = 0
    clocks = zeros(Int,O.N,3)
    buf = IOBuffer()
    actions = ("LIMIT_ORDER","MARKET_ORDER","CANCEL_ORDER")
    while !isempty(q)
        msg, key = first(q)
        @assert pop!(q) === msg && key == (msg["activation_time"], msg["activation_priority"])
        @assert key[1] > stop && msg["book"] == "ABC"
        id = msg["recipient"]::Int
        action = findfirst(==(msg["action"]), actions)::Int
        sender = action == 3 ? nothing : msg["info"]
        if isnothing(sender)
            @assert key[2] == 1 && length(msg)==(action==3 ? 5 : 6)
            clocks[id,action] += 1
            @assert due === nothing || due[id,action] == key[1]
        else
            @assert key[2]==2 && length(msg)==7 && msg["is_bid"] isa Bool
            @assert 1 <= sender <= O.N && sender != id
            pending_followers += 1
        end
        write(buf,key...,id,action,something(sender,0),Int(get(msg,"is_bid",-1)))
    end
    @assert all(==(1),clocks) && queued==pending_followers+3*O.N
    return (; queued,pending_followers,processed,queue_hash=bytes2hex(sha256(take!(buf))))
end

function state_hashes(state,sim,due=nothing)
    clock = sim["current_time"]
    @assert clock == state.params["end_time"] == length(sim["mid_price"])
    @assert isequal(last(sim["mid_price"]),mid_price(state.book))
    holdings = final_holdings(state)
    tie_hash = O.tail(state.messages.rng)
    pending = queue_digest!(state.messages,clock,due)
    return (; clock,last_id=sim["last_id"],highest_id=state.book.highest_id,
            holdings...,pending...,events=length(sim["events"]),
            mid_hash=O.digest(sim["mid_price"]),event_hash=event_digest(sim["events"]),tie_hash)
end
