# Preserve the simulation and use the existing selection, source and stream hooks.
function proposal(st,m,streams)
    owner = m["recipient"]
    a = st.agents[owner]::NetTrader
    market = m["action"]=="MARKET_ORDER"
    source = m["info"]===nothing
    rng = copy(market ? (source ? streams.market_marks : streams.follower_market) :
                        (source ? streams.limit_marks : streams.follower_limit))
    size_z = randn(rng)
    demand = round(Int,max(1,size_z*a.size_sigma+a.size))
    price_z = market ? NaN : randn(rng)
    bid = source ? rand(rng,Bool) : m["is_bid"]
    marks = market ? (size_z,bid) : (size_z,price_z,bid)
    t = m["activation_time"]
    ref = mid_price(st.book)
    isnan(ref) && (ref = st.params["fundamental_dynamics"][t])
    limit = market ? nothing : L.round_to_tick(ref+price_z*a.sigma,st.book.tick_size)
    return (; owner,market,source,marks,t,demand,bid,limit)
end

function check_attempt(st,m,streams,id,ctx,scratch)
    a = proposal(st,m,streams)
    book = st.book
    pool = st.agents[a.owner].budget
    pool.money >= 0 && pool.shares >= 0 || error("Invalid historical resources at ID $id: $pool")
    r = request(book,pool.money,pool.shares,a.bid,a.demand,a.limit)
    c = cashof(ctx,r)
    actual = L.affordable_size(ctx,c,r.shares,r.buy,r.demand,book,r.limit,scratch)
    expected = oracle(r,book.tick_size>0)
    actual==expected || error("First difference at ID $id: $(a), $r, $actual vs $expected")
    result = prefix(prepare(ctx,r))
    @assert result[1]==actual
    fp = prefix(prepare(control(:float,ctx,book.tick_size),r))
    original = L.available_budget(pool,r.buy,book,r.demand,something(r.limit,Inf))
    w = work(r,result...)
    matched = result==fp
    wide = L.iswide(c) || any(lot->L.iswide(L.unit_price(ctx,lot[1])),r.lots) ||
           (r.limit!==nothing && L.iswide(L.unit_price(ctx,r.limit)))
    return (; a,id,r,original,actual,expected,matched,fp=fp[1],fp_lots=fp[2],wide,w)
end

# Reconstruct the actual sizes independently of the helper, including orders
# whose submission row is zero and attempts without any submission row.
function reconcile!(dir,attempts,events)
    fills = Dict{Int,Int}()
    sent = Dict{Int,Event}()
    for e in events
        if e.type==4
            fills[e.cross_order] = get(fills,e.cross_order,0)+e.size
        elseif e.type in (0,1)
            @assert !haskey(sent,e.order_id)
            sent[e.order_id]=e
        end
    end
    strata = Dict{String,Vector{Int}}()
    totals = Dict{NamedTuple,Int}()
    for (i,x) in enumerate(attempts)
        (;a,id,r,original,actual,expected,w) = x
        traded = pop!(fills,id,0)
        e = pop!(sent,id,nothing)
        posted = expired = submitted = 0
        if e!==nothing
            @assert (e.agent_id,e.time,e.direction)==(a.owner,a.t,r.buy ? -1 : 1)
            @assert a.market ? e.type==0 && isnan(e.price) : e.type==1 && r.limit==e.price
            submitted = e.size+traded
            @assert submitted>0
            a.market ? (expired=e.size) : (posted=e.size)
        else
            @assert traded==0
        end
        @assert submitted==original
        status = submitted==0 ? "zero" : submitted==r.demand ? "full" : "reduced"
        origin = a.source ? "source" : "follower"
        name = join((origin,r.buy ? "buy" : "sell",a.market ? "market" : "limit",status,w.path),'-')
        push!(get!(Vector{Int},strata,name),i)
        key = (; group=name,requested=r.demand,funded=actual,expected,submitted,traded,posted,expired,
               x.fp,x.fp_lots,x.matched,x.wide,w.lots,w.levels,w.scan)
        totals[key] = get(totals,key,0)+1
        if actual!=submitted || !x.matched || x.wide
            S.append_row(joinpath(dir,"exceptions.csv"),(;id,a.owner,a.t,cash=r.cash,
                price=something(r.limit,Inf),key...,prefix=join(("$(p)x$q" for (p,q) in r.lots),'|')))
        end
    end
    @assert isempty(sent) && isempty(fills)
    B.write_counts(joinpath(dir,"attempts.csv"),totals)
    return strata
end

function collect_attempts(st,ctx,dir)
    model = Ref{Any}()
    attempts = NamedTuple[]
    credits = B.Fill[]
    c = S.SchedulerCounts()
    scratch = L.FundingScratch()
    function select(e,rank,eligible,choice)
        m=e.message
        if e.key[2]==0
            push!(credits,B.fillkey(m))
        elseif m["action"] in ("LIMIT_ORDER","MARKET_ORDER")
            id=st.params["first_id"]+1+length(attempts)
            push!(attempts,check_attempt(st,m,model[][m["recipient"]],id,ctx,scratch))
        end
    end
    function inputs(stage,id,action,t,renewal,marks)
        if stage==:attempt && action!="CANCEL_ORDER"
            a=last(attempts).a
            @assert a.source && (id,t)==(a.owner,a.t) && a.marks===marks
        end
    end
    result = L._run_simulation(st.agents,st.book,st.messages,st.params,c,select;
                               inputs,capture=x->(model[]=x))
    @assert result["last_id"]==st.params["first_id"]+length(attempts)
    @assert credits==[B.fillkey(e) for e in result["events"] if e.type==4]
    @assert c.self_orders+c.propagated==length(attempts)
    @assert c.processed+length(st.messages)==c.enqueued
    strata = reconcile!(dir,attempts,result["events"])
    max_err = st.book.tick_size==0 ? 0.0 :
        maximum(x->abs(B.residual(x.r.cash,B.cents(x.r.cash))),attempts)
    X.save_toml(joinpath(dir,"counts.toml"),Dict("processed"=>c.processed,"peak"=>c.max_queue,
        "decisions"=>c.processed-length(credits),"attempts"=>length(attempts),
        "sources"=>c.self_orders,"followers"=>c.propagated,"max_projection_residual"=>max_err,
        "invalid_balances"=>0,"actions"=>c.actions))
    return result,model[],attempts,strata
end

# One reproducible uniform sample without replacement per stratum. A second
# replay copies only the relevant real side, preserving dictionary history.
function sample_books(cfg,attempts,strata,limit)
    rng = Xoshiro(1401)
    ids = Set{Int}()
    for name in sort!(collect(keys(strata)))
        group=strata[name]
        union!(ids,shuffle(rng,group)[1:min(end,limit)])
    end
    copies=Dict{Int,Book{Float64}}()
    st=X.setup(cfg)
    i=0
    function select(e,rank,eligible,choice)
        e.message["action"] in ("LIMIT_ORDER","MARKET_ORDER") || return
        i+=1
        i in ids || return
        book = st.book
        r = attempts[i].r
        @assert length(book.asks)==r.levels && st.agents[1].budget.money==r.cash
        b = Book(book.symbol,book.tick_size)
        # Dict deepcopy reinserts keys and can change historical traversal.
        # Copy the table layout first and replace only its mutable values.
        b.asks = copy(book.asks)
        for (price,level) in book.asks
            b.asks[price] = typeof(level)(LimitOrder(o.price,Ref(get_size(o)),o.is_bid,o.id,
                                                    o.agent,o.symbol) for o in level)
        end
        b.best_ask = book.best_ask
        @assert collect(keys(b.asks))==collect(keys(book.asks))
        @assert all([get_size(o) for o in level]==[get_size(o) for o in b.asks[p]]
                    for (p,level) in book.asks)
        copies[i]=b
    end
    result=L._run_simulation(st.agents,st.book,st.messages,st.params,nothing,select)
    @assert length(attempts)==i && keys(copies)==ids
    return copies,result
end

function signatures(cfg,st,result,initial)
    q=st.messages
    T=cfg["end_time"]
    @assert T==result["current_time"]
    remaining,pending=B.remaining!(q,T)
    events=result["events"]
    files=mktempdir() do tmp
        X.export_csv(cfg,result,tmp)
        Dict(f=>Dict("bytes"=>filesize(joinpath(tmp,f)),"sha256"=>X.checksum(joinpath(tmp,f))) for f in readdir(tmp))
    end
    Dict{String,Any}("initial"=>initial,"final"=>B.econ(st),"live"=>B.ownership(st),
        "last_id"=>result["last_id"],"accepted"=>st.book.highest_id,
        "pending"=>pending,"remaining"=>remaining,"tie"=>B.draws(q.rng),"clock"=>T,
        "events"=>length(events),"submissions"=>count(e->e.type in (0,1),events),
        "cancellations"=>count(e->e.type==3,events),"fills"=>count(e->e.type==4,events),
        "units"=>sum(e.size for e in events if e.type==4),
        "mid_bits"=>B.digest(reinterpret(UInt8,result["mid_price"])),"files"=>files)
end

function study(case,dir,mode)
    @assert case in ("D","FIFO","Z")
    cfg=S.workload(case=="Z" ? "Ae" : "D",dir,mode=="smoke")
    path=joinpath(dir,"config.toml")
    saved=TOML.parsefile(path)
    if case=="Z"
        cfg["tick_size"]=saved["tick_size"]=0.0
    else
        @assert X.checksum(cfg["net"])=="d9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41"
        case=="FIFO" && (cfg["scheduler"]=saved["scheduler"]=Dict("tie_break"=>"fifo"))
    end
    X.save_toml(path,saved)
    X.save_toml(joinpath(dir,"scheduler.toml"),X.scheduler_metadata(cfg))
    X.save_toml(joinpath(dir,"model.toml"),X.model_rng_metadata(cfg))
    ctx=L.money_context(cfg["tick_size"],[only(cfg["groups"])["money"]])
    rb=Ref{Any}()
    st=X.setup(cfg;capture=x->(rb[]=x))
    initial=B.econ(st)
    audit=@timed collect_attempts(st,ctx,dir)
    S.record(dir,(;case),"instrumented",audit)
    result,model,attempts,strata=audit.value
    sig=signatures(cfg,st,result,initial)
    X.save_toml(joinpath(dir,"audit.toml"),sig)
    tails=B.continuations(rb[],model,st.messages)
    X.save_toml(joinpath(dir,"tails.toml"),tails)
    println(case," ",length(attempts)," attempts, ",length(strata)," strata")
    mode=="audit" && return
    GC.gc()
    copies,replay=sample_books(cfg,attempts,strata,mode=="smoke" ? 2 : 12)
    @assert isequal(replay["events"],result["events"]) || all(isequal.(replay["events"],result["events"]))
    @assert isequal(replay["mid_price"],result["mid_price"])
    run_mix(dir,ctx,attempts,strata,copies,mode)
end
