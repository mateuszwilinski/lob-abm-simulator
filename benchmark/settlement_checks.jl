# Only for the single-account historical network experiments. Cash is
# independently interpreted as rational cents on D or exact stored bits on Z.
unit(p,decimal) = decimal ? Q(B.price_ct(p)//100) : Q(p)
report(a) = Dict{String,Any}(string(k)=>(v isa Int ? v : string(v)) for (k,v) in pairs(a))
wealth(a) = (a.free_cash+a.reserved_cash+a.pending_cash,
             a.free_shares+a.reserved_shares+a.pending_shares)
fields(e) = (e.time,e.type,e.order_id,e.size,e.price,e.direction,e.agent_id,e.cross_order,e.cross_agent)

Base.@kwdef mutable struct Audit{T}
    decimal::Bool
    split::Int
    opening::T
    before::T
    balances::Vector{T} = T[]
    predictions::Vector{NamedTuple} = NamedTuple[]
    fills::Vector{B.Fill} = B.Fill[]
    sources::Dict{Tuple{Int,String},Vector{NamedTuple}} = Dict{Tuple{Int,String},Vector{NamedTuple}}()
    counts::S.SchedulerCounts = S.SchedulerCounts()
    prefix::IOBuffer = IOBuffer()
    all::IOBuffer = IOBuffer()
    claims::Int = 0
    peak::Int = 0
    checks::Int = 0
    scratch::Int = 0
    growth::Int = 0
    wide::Int = 0
end
Audit(case,opening) = Audit{typeof(opening)}(; decimal=case!="Z",
    split=case=="D" ? 19758 : case=="FIFO" ? 14915 : typemax(Int),opening,before=opening)

function check_book!(audit,st)
    B.ownership(st)
    bid=zero(Q)
    ask=0
    for (p,level) in st.book.bids
        bid+=unit(p,audit.decimal)*sum(get_size,level)
    end
    for level in values(st.book.asks)
        ask+=sum(get_size,level)
    end
    @assert (bid,ask)==(audit.before.reserved_cash,audit.before.reserved_shares)
    audit.checks+=1
end

# Reconcile immediately after every activation, including each individual
# settlement while other claims can still be outstanding.
function progress!(a,st,stage,msg,added,depth)
    a.counts(stage,msg,added,depth)
    stage==:processed || return
    b=st.book
    state=L.account_state(b,1)
    n=L.pending_credits(b)
    @assert all(>=(0),values(state)) && wealth(state)==wealth(a.opening)
    if msg["activation_priority"]==0
        prev=a.before
        shares=msg["is_bid"] ? msg["exec_size"] : 0
        cash=msg["is_bid"] ? zero(Q) : unit(msg["exec_price"],a.decimal)*msg["exec_size"]
        @assert prev.pending_cash-cash==state.pending_cash && prev.free_cash+cash==state.free_cash
        @assert prev.pending_shares-shares==state.pending_shares && prev.free_shares+shares==state.free_shares
        @assert (prev.reserved_cash,prev.reserved_shares)==(state.reserved_cash,state.reserved_shares)
        @assert a.claims==n+1
    else
        @assert a.claims==0
        a.peak=max(a.peak,n)
    end
    s=length(b.ledger.scratch.prices.ref.mem)
    if s>a.scratch
        a.growth+=1
        a.scratch=s
    end
    account=b.ledger.accounts[1]
    a.wide+=any(L.iswide,(account.free_cash,account.reserved_cash,account.pending_cash))
    a.before=state
    a.claims=n
end

function observe_inputs!(a,tape,stage,id,action,t,renewal,marks)
    if stage==:start
        a.sources[id,action]=NamedTuple[]
    else
        @assert stage==:attempt
        d=last(tape)
        @assert (id,t)==(d.owner,d.time)
        if action=="CANCEL_ORDER"
            @assert d.id==0 && isempty(marks)
        else
            p=last(a.predictions)
            @assert p.source && d.id>0 && p.marks===marks
        end
    end
    push!(a.sources[id,action],(;t,renewal,marks))
end

function decision!(a,st,d,p,credits)
    f=a.before
    @assert a.claims==0 && f.pending_cash==f.pending_shares==0
    @assert length(a.fills)==credits
    length(a.balances)%1000==0 && check_book!(a,st)
    push!(a.balances,f)
    if p===nothing
        push!(a.predictions,(;credits))
        return
    end
    b=st.book
    if d.id<=a.split
        println(a.prefix,join((d.id,p.owner,p.t,p.source,p.market,p.bid,p.demand,d.price,p.marks...),','))
    end
    println(a.all,join((d.id,p.owner,p.t,p.source,p.market,p.bid,p.demand,d.price,p.marks...),','))
    # Independent FIFO prefix on the actual live state, including sells.
    side=d.buy ? b.asks : b.bids
    limit=p.market ? nothing : unit(d.price,a.decimal)
    eligible(x) = d.buy ? x<=d.price : p.market ? !isnan(x) : x>=d.price
    best=d.buy ? b.best_ask : b.best_bid
    lots=Tuple{Float64,Int,Int,Int}[]
    depth=0
    if eligible(best)
        for price in sort!(collect(keys(side));rev=!d.buy)
            eligible(price) || break
            for o in side[price]
                push!(lots,(price,get_size(o),o.id,o.agent))
                depth+=get_size(o)
                depth>=d.demand && break
            end
            depth>=d.demand && break
        end
    end
    offers=((unit(price,a.decimal),n) for (price,n,_,_) in lots)
    funded=d.buy ? B.BudgetReference.buy_capacity(f.free_cash,d.demand,limit,offers) :
                    min(f.free_shares,d.demand)
    # Derive search counts independently for *both* variants on this path.
    # A failed affordability test visits the first unaffordable lot as well.
    opportunity=d.buy && !p.market && best<d.price
    early=opportunity && limit*d.demand<=f.free_cash
    @assert !early || funded==d.demand
    left=funded
    levels=visited=atbest=0
    lastprice=NaN
    for (price,n,id,owner) in lots
        if d.buy
            visited+=1
            if price!=lastprice
                levels+=price!=d.price
                lastprice=price
            end
            price==best && (atbest+=n)
        end
        q=min(left,n)
        q>0 && push!(a.fills,(d.time,id,owner,price,q,!d.buy))
        left-=q
        (q<n || funded==d.demand && left==0) && break
    end
    @assert funded-left==min(funded,depth)
    scan=d.buy && !isempty(lots) && length(side)>1 && best!=d.price &&
         atbest<d.demand && funded>=atbest
    k=a.split==typemax(Int) ? 103 : a.split
    trace=abs(d.id-k)<=1 ? (; best_bid=b.best_bid,best_ask=b.best_ask,
        offers=join(("$(price)x$n" for (price,n,_,_) in lots),'|')) : nothing
    push!(a.predictions,(;credits,p.source,p.marks,depth,absent=isempty(side),funded,
        opportunity,early,scan,keys=scan ? length(side) : 0,levels,visited,trace))
end

function write_trace(dir,d,p,f,rows)
    S.append_row(joinpath(dir,"trace.csv"),(;d.id,d.owner,t=d.time,p.source,market=isinf(d.price),
        d.buy,d.demand,d.price,p.trace.best_bid,p.trace.best_ask,f.free_cash,f.free_shares,
        p.trace.offers,expected=p.funded,d.submitted,events=join((join(fields(e),' ') for e in rows),'|')))
end

function reconcile!(dir,a,run)
    (;tape,events,credits,result,st)=run
    @assert credits==a.fills
    c=a.counts
    @assert c.processed==c.dequeued==length(tape)+length(credits)
    @assert c.enqueued==c.processed+length(st.messages)==st.messages.sequence
    @assert c.self_orders+c.propagated==count(d->d.id!=0,tape)
    @assert length(a.sources)==3*length(st.agents)
    @assert a.before.pending_cash==a.before.pending_shares==a.claims==0
    check_book!(a,st)
    push!(a.balances,a.before)
    @assert a.opening.free_cash==500000 && a.opening.free_shares==5000
    @assert !a.decimal || (a.opening.reserved_cash==465563//100 && a.opening.reserved_shares==52)
    bid,ask=a.opening.reserved_cash,a.opening.reserved_shares
    counts=Dict{NamedTuple,Int}()
    j=1
    prefix=IOBuffer()
    history=IOBuffer()
    hit=false
    posted_bids=removed_bids=passive_asks=0
    for (i,d) in enumerate(tape)
        p=a.predictions[i]
        f=a.balances[i]
        _,next=consume(events,j,d)
        rows=@view events[j:next-1]
        d.id==a.split && (hit=true)
        traded=self_fills=self_units=filled=0
        for e in rows
            hit || println(prefix,join(fields(e),','))
            if e.type==4
                filled+=1
                traded+=e.size
                passive_asks+=e.direction==1
                if e.agent_id==e.cross_agent
                    self_fills+=1
                    self_units+=e.size
                end
            end
            # Reconstruct the entire reserve state from the opening,
            # execution, cancellation and limit-remainder events alone.
            e.type==0 && continue
            sign=e.type==1 ? 1 : -1
            if e.direction==-1
                posted_bids+=sign==1 && e.size>0
                removed_bids+=e.type==3
                bid+=sign*e.size*unit(e.price,a.decimal)
            else
                ask+=sign*e.size
            end
        end
        nextcredits=i==length(tape) ? length(credits) : a.predictions[i+1].credits
        @assert nextcredits-p.credits==filled
        if d.id!=0
            @assert d.submitted==p.funded (d,p,f)
            @assert traded==min(d.submitted,p.depth)
            market=isinf(d.price)
            posted=market ? 0 : d.submitted-traded
            outcome=d.submitted==0 ? "zero" : d.submitted==d.demand ? "full" : "reduced"
            key=(;origin=p.source ? "source" : "follower",side=d.buy ? "buy" : "sell",
                kind=market ? "market" : "limit",outcome,requested=d.demand,affordable=p.funded,
                d.submitted,executed=traded,resting=posted,expired=d.submitted-traded-posted,
                p.absent,insufficient_depth=p.depth<d.demand,
                cash=d.buy && p.funded<(market ? min(d.demand,p.depth) : d.demand),
                inventory=!d.buy && p.funded<d.demand,filled,self_fills,self_units)
            counts[key]=get(counts,key,0)+1
            p.trace===nothing || write_trace(dir,d,p,f,rows)
        end
        after=a.balances[i+1]
        @assert (bid,ask)==(after.reserved_cash,after.reserved_shares)
        @assert (bid+after.free_cash,ask+after.free_shares)==wealth(a.opening)
        println(history,join((i,d.time,d.owner,d.id,d.target,d.submitted,values(after)...),','))
        j=next
    end
    @assert j==length(events)+1
    B.write_counts(joinpath(dir,"sizes.csv"),counts)
    for indices in Iterators.partition(eachindex(a.balances),1000)
        batch=@view a.balances[indices]
        S.append_row(joinpath(dir,"settlement.csv"),(;first=first(indices)-1,last=last(indices)-1,
            min_free=minimum(f->f.free_cash,batch),min_shares=minimum(f->f.free_shares,batch),
            max_cash_error=maximum(f->abs(wealth(f)[1]-wealth(a.opening)[1]),batch),
            max_share_error=maximum(f->abs(wealth(f)[2]-wealth(a.opening)[2]),batch)))
    end
    rows=[p for p in a.predictions if haskey(p,:funded)]
    stats=Dict{String,Any}("processed"=>c.processed,"enqueued"=>c.enqueued,"peak"=>c.max_queue,
        "decisions"=>length(tape),"updates"=>length(credits),"actions"=>c.actions,
        "attempts"=>length(rows),"sources"=>c.self_orders,"followers"=>c.propagated,
        "inputs_sha256"=>B.check_inputs(dir,a.sources,result["current_time"]),
        "proposals_sha256"=>B.digest(take!(a.all)),"history_sha256"=>B.digest(take!(history)),
        "proposal_prefix_sha256"=>B.digest(take!(a.prefix)),"events_prefix_sha256"=>B.digest(take!(prefix)),
        "peak_pending"=>a.peak,"full_checks"=>a.checks,"wide_states"=>a.wide,
        "scratch_growths"=>a.growth,"scratch_capacity"=>a.scratch,
        "scratch_bytes"=>Base.summarysize(st.book.ledger.scratch),
        "reserve_conversions"=>posted_bids+removed_bids,"cash_credits"=>passive_asks,"credit_conversions"=>0,
        "fill_conversions"=>length(credits),"opportunities"=>count(p->p.opportunity,rows),
        "early"=>count(p->p.early,rows))
    for skip in (true,false)
        use=skip ? filter(p->!p.early,rows) : rows
        stats[skip ? "shortcut" : "ordinary_search"]=Dict(
            "scans"=>count(p->p.scan,use),"keys"=>sum(p->p.keys,use),
            "lots"=>sum(p->p.visited,use),"conversions"=>sum(p->p.levels,use)+count(d->isfinite(d.price),tape))
    end
    X.save_toml(joinpath(dir,"activity.toml"),stats)
end
