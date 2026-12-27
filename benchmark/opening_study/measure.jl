# Compact records, one immutable sample per seed, sparse corrections per
# volume and sparse moves per natural policy. Currency columns use cents.
const HEADERS = (
    raw="seed,id,raw_hex,sampled,side,nearest_cents",
    corrections="seed,volume,id,price_cents",
    moves="seed,volume,regime,id,side,price_cents,sampled,owner,rank,degree_from,degree_to",
    cases="seed,volume,regime,method,B,status,reason,corrected,bids,asks,best_bid,best_ask,spread,midpoint,bid_levels,ask_levels,bid_depth,ask_depth,imbalance,min_cash_B,min_shares_B,B_min,short_cash,short_shares,short_both,moved_bids,moved_asks,moved_from,moved_to,owners,max_orders,bid_hhi,ask_hhi,bid_cents,ask_units,max_bid_cents,max_ask_units,cash_fraction,shares_fraction,zero_cash,zero_shares,zero_either,zero_both,low_cash,low_shares,cross_cash,cross_shares,changed_orders,changed_owners,actual,expected,checked",
    checks="seed,volume,regime,method,raw_hash,price_tail,owner_tail,accounts_hash,highest,first_id,accounts,verified_owners",
    orders="seed,volume,regime,method,id,sampled,owner,raw_hex,side,nearest_cents,price_cents,quantity,symbol,fifo",
    owners="seed,volume,regime,method,owner,degree,lots,bid_cents,ask_units,free_cash,free_shares,reserved_cash,reserved_shares,pending_cash,pending_shares",
    rng="seed,volume,regime,method,agent_hash,tie_hash",
    rejects="seed,volume,regime,method,reason,detail",
    timing="seed,volume,regime,method,phase,seconds,bytes,allocations,gc_s,compile_s")

function output(f, dir)
    mkpath(dir)
    streams = map(keys(HEADERS)) do k
        io = open(joinpath(dir, "$k.csv"), "w")
        println(io, HEADERS[k])
        io
    end
    try
        f(NamedTuple{keys(HEADERS)}(streams))
    finally
        foreach(close, streams)
    end
end

row(io, xs...) = (join(io, xs, ','); println(io))
side(d::Draw) = bid(d) ? "bid" : "ask"
hexprice(d) = string(bits(d.price); base=16, pad=16)
cell(b) = isnothing(b) ? "" : b
ratio(n, d) = iszero(d) ? "" : n/d
function timed(f, files, key, phase)
    t = @timed f()
    row(files.timing, key..., phase, t.time, t.bytes, Base.gc_alloc_count(t.gcstats), t.gctime, t.compile_time)
    return t.value
end

function market(draws, prices)
    b = [prices[i] for i in eachindex(draws) if bid(draws[i])]
    a = [prices[i] for i in eachindex(draws) if !bid(draws[i])]
    lo = isempty(b) ? nothing : maximum(b)
    hi = isempty(a) ? nothing : minimum(a)
    both = !isempty(b) && !isempty(a)
    return (count(i -> prices[i] != nearest(draws[i]), eachindex(draws)), length(b), length(a),
            cell(lo), cell(hi), both ? hi-lo : "", both ? (lo+hi)/2 : "",
            length(unique(b)), length(unique(a)), count(==(lo), b), count(==(hi), a),
            ratio(length(b)-length(a), length(draws)))
end

function funds(c, B)
    B === nothing && return ntuple(_ -> "", 10)
    cap, benchmark = B*10000, SPEC["capacity_benchmark"]::Int
    cash, stock = cap .- c.cash, B .- c.shares
    short = count(<(benchmark*10000), cash)
    low = count(<(benchmark), stock)
    return (ratio(sum(c.cash),N*cap), ratio(sum(c.shares),N*B),
            count(iszero,cash), count(iszero,stock),
            count(i -> cash[i]==0 || stock[i]==0, 1:N),
            count(i -> cash[i]==0 && stock[i]==0, 1:N),
            short, low, B >= benchmark ? short : 0, B >= benchmark ? low : 0)
end

function deficits(c, B)
    B === nothing && return ("","","")
    cash = c.cash .> B*10000
    inventory = c.shares .> B
    return (count(cash), count(inventory), count(cash .& inventory))
end

function ownership(r, draws, B, moved)
    c = r.c
    nb = count(i -> bid(draws[i]), moved)
    return (nb, length(moved)-nb, length(Set(draws[i].sampled for i in moved)),
            length(unique(r.owners[moved])), count(>(0), c.lots), maximum(c.lots),
            ratio(sum(abs2,c.cash),sum(c.cash)^2), ratio(sum(abs2,c.shares),sum(c.shares)^2),
            sum(c.cash),sum(c.shares),maximum(c.cash),maximum(c.shares),funds(c,B)...)
end

function records(files, key, state, r, B, ref, natural_arm)
    seed, v, regime, method = key
    row(files.checks, key..., raw_hash(ref.draws), natural_arm ? ref.price_tail : "",
        natural_arm ? ref.owner_tail : "", r.accounts_hash, state.book.highest_id,
        state.params["first_id"], B === nothing ? 0 : N, N)
    (seed,v) in ((17,0),(24,100),(30,1000)) || return
    row(files.rng, key..., future(state)...)
    pos = Dict{Tuple{Bool,Int},Int}()
    for o in r.frozen
        d = ref.draws[o.id]
        k = (o.bid, cents(o.price))
        pos[k] = get(pos,k,0)+1
        row(files.orders,key...,o.id,o.sampled,o.owner,hexprice(d),side(d),nearest(d),
            k[2],o.quantity,o.symbol,pos[k])
    end
    for i in 1:N
        a = account_state(state.book,i)
        vals = isnothing(a) ? ntuple(_ -> "",6) :
            (Int(a.free_cash*100), a.free_shares, Int(a.reserved_cash*100),
             a.reserved_shares, Int(a.pending_cash*100), a.pending_shares)
        row(files.owners,key...,i,length(state.agents[i].neighbors),r.c.lots[i],
            r.c.cash[i], r.c.shares[i], vals...)
    end
end

function block(files, d, seed, ref, arms)
    draws = ref.draws
    v = length(draws)
    prices = grid(draws)
    sampled = [r.sampled for r in draws]
    original = commitments(draws,prices,sampled,N)
    minimums = thresholds(original)
    pre = (market(draws,prices)..., minimums...)
    for i in eachindex(prices)
        prices[i] == nearest(draws[i]) || row(files.corrections,seed,v,i,prices[i])
    end
    # Hold scalar observations for only this block, never any live book.
    outcomes = Dict{String,Any}()
    restored = Dict{String,Any}()
    for method in ("natural", "common"), (name, B) in arms
        generated = method == "natural"
        key = (seed,v,name,method)
        cfg = configuration(d,seed,v,B)
        if generated
            prediction = allocation(seed,draws,prices,N,B)
            run = timed(files,key,"setup") do
                natural(cfg,ref)
            end
            if run.state === nothing
                @assert run.reason == prediction.reason || run.reason == "price"
                row(files.rejects,key...,run.reason,'"' * replace(run.detail,"\""=>"\"\"") * '"')
                outcomes[name] = (; reason=run.reason, result=nothing)
                continue
            end
            @assert isempty(prediction.reason)
            state = run.state
            target = prediction.owners
        else
            donor = outcomes[DONOR].result
            if donor === nothing
                restored[name] = outcomes[DONOR]
                continue
            end
            target = donor.owners
            state = timed(files,key,"restore") do
                restore(cfg,donor.frozen)
            end
        end
        r = timed(files,key,"verify") do
            verify(state,d,ref,prices,target,B,seed)
        end
        if generated
            @assert (sampled == r.owners) == (B === nothing || B >= minimums[3])
            outcomes[name] = (; reason="",result=r)
            for i in findall(sampled .!= r.owners)
                src, dst = sampled[i], r.owners[i]
                row(files.moves,seed,v,name,i,side(draws[i]),prices[i],src,dst,
                    prediction.ranks[i],length(d.graph[src]),length(d.graph[dst]))
            end
        else
            @assert r.frozen == donor.frozen && r.c == donor.c
            restored[name] = (; reason="",result=r)
            own = outcomes[name].result
            if own !== nothing && own.owners == target
                @assert own.frozen == r.frozen && own.accounts_hash == r.accounts_hash
            end
        end
        timed(files,key,"details") do
            records(files,key,state,r,B,ref,generated)
        end
    end
    donor = outcomes[DONOR]
    for (name,B) in arms
        own = outcomes[name]
        diff = isnothing(own.result) || isnothing(donor.result) ? ("","") :
               differences(own.result.owners, donor.result.owners)
        for (method,outcome) in (("natural",own),("common",restored[name]))
            r = outcome.result
            natural_arm = method == "natural"
            if r === nothing
                status = natural_arm ? "rejected" : "unavailable"
                metrics = ntuple(_ -> "",22)
                hashes = ("","",0)
            else
                moved = findall(sampled .!= r.owners)
                status = natural_arm ? (isempty(moved) ? "unchanged" : "reassigned") :
                                       (isempty(moved) ? "identical" : "imposed")
                metrics = ownership(r,draws,B,moved)
                hashes = (r.actual,r.expected,1)
            end
            row(files.cases,seed,v,name,method,cell(B),status,outcome.reason,pre...,
                deficits(original,B)...,metrics...,diff...,hashes...)
        end
    end
end

function collect_seed(files,d,seed,arms)
    ambient = copy(Random.default_rng())
    large = reference(d.registry,seed,1000)
    timed(files,(seed,"","",""),"raw_write") do
        for (i,r) in enumerate(large.draws)
            row(files.raw,seed,i,hexprice(r),r.sampled,side(r),nearest(r))
        end
    end
    for v in SPEC["volumes"]
        ref = v == 1000 ? large : reference(d.registry,seed,v)
        @assert ref.draws == large.draws[1:v]
        block(files,d,seed,ref,arms)
    end
    @assert tail(ambient) == tail(Random.default_rng())
end

function batch(mode, dir, dest, seeds)
    d = design(dir)
    mkdir(dest)
    mode == "fixtures" && return fixtures(d,dir,dest)
    @assert mode in ("full","pilot","repeat") && allunique(seeds)
    arms = mode == "repeat" ? reverse(ARMS) : ARMS
    # Warm complete setup and reconstruction paths in an excluded temporary directory.
    warm = @timed mktempdir() do tmp
        output(tmp) do files
            collect_seed(files,d,17,arms)
        end
    end
    GC.gc()
    output(dest) do files
        row(files.timing,17,"","","","warmup",warm.time,warm.bytes,
            Base.gc_alloc_count(warm.gcstats),warm.gctime,warm.compile_time)
        for seed in seeds
            println("seed ",seed)
            flush(stdout)
            timed(files,(seed,"","",""),"total") do
                collect_seed(files,d,seed,arms)
            end
        end
    end
end
