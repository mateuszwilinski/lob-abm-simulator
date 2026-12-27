# Independent ownership audit for the bounded D, FIFO and zero-tick Z fixtures.
# Decimal keys are reconstructed from cents. Q(Float64) means the exact
# stored binary value. Use the same six assets as the public accessor.
unit(p,decimal) = decimal ? Q(B.price_ct(p)//100) : Q(p)
accounts(st) = Dict(id => L.account_state(st.book,id) for id in keys(st.agents))
function report(states)
    io=IOBuffer()
    for id in sort!(collect(keys(states)))
        println(io,join((id,values(states[id])...),','))
    end
    r=Dict{String,Any}("owners"=>length(states),"sha256"=>B.digest(take!(io)))
    for k in keys(first(values(states)))
        v=sum(s->s[k],values(states))
        r[string(k)]=v isa Int ? v : string(v)
    end
    return r
end

# Rebuild wealth from signed fills. Rebuild commitments and pending receipts
# separately, then derive the amount the owner is free to spend.
mutable struct Position
    cash::Q
    shares::Int
    bids::Q
    asks::Int
    due_cash::Q
    due_shares::Int
end
function balance(a)
    return (; free_cash=a.cash-a.bids-a.due_cash,free_shares=a.shares-a.asks-a.due_shares,
        reserved_cash=a.bids,reserved_shares=a.asks,pending_cash=a.due_cash,pending_shares=a.due_shares)
end
function reserve!(a,bid,qty,price,decimal)
    if bid
        a.bids+=qty*unit(price,decimal)
    else
        a.asks+=qty
    end
end

Base.@kwdef mutable struct Audit
    dir::String
    decimal::Bool
    cash::Q
    shares::Int
    owners::Dict{Int,Position}
    examples::Set{NamedTuple}=Set{NamedTuple}()
    touched::Vector{Int}=Int[]
    submitted::Vector{Int}=Int[]
    fills::Vector{B.Fill}=B.Fill[]
    sizes::Dict{NamedTuple,Int}=Dict{NamedTuple,Int}()
    sources::Dict{Tuple{Int,String},Vector{NamedTuple}}=Dict{Tuple{Int,String},Vector{NamedTuple}}()
    counts::S.SchedulerCounts=S.SchedulerCounts()
    marks::Tuple=()
    claims::Int=0
    peak::Int=0
    checks::Int=0
    comparisons::Int=0
    proposals::IOBuffer=IOBuffer()
end

function begin_audit(dir,cfg,st)
    g=only(cfg["groups"])
    decimal=cfg["tick_size"]==0.01
    @assert decimal || cfg["tick_size"]==0.0
    cash,shares=unit(g["money"],decimal),g["shares"]
    owners=Dict(id=>Position(cash,shares,0,0,0,0) for id in keys(st.agents))
    for (id,trader) in st.agents, o in values(trader.orders)
        reserve!(owners[id],o.is_bid,get_size(o),o.price,decimal)
    end
    a=Audit(;dir,decimal,cash,shares,owners)
    checkpoint!(a,st)
    return a
end

function check_owner!(a,st,id)
    expected=balance(a.owners[id])
    actual=L.account_state(st.book,id)
    @assert actual==expected && all(>=(0),values(actual)) (a.counts.processed,id,expected,actual)
    a.comparisons+=1
    return actual
end

# Recount every owner's resting bids and asks at settled boundaries, including
# opening and termination. Each pair of signed transfers conserves both assets
# even between these full checks and while receipts are in transit.
function checkpoint!(a,st)
    @assert L.pending_credits(st.book)==a.claims==0
    live=B.ownership(st)
    cash=zero(Q)
    shares=0
    min_free=a.cash
    min_shares=a.shares
    for (id,trader) in st.agents
        s=check_owner!(a,st,id)
        bid=zero(Q)
        ask=0
        for o in values(trader.orders)
            if o.is_bid
                bid+=unit(o.price,a.decimal)*get_size(o)
            else
                ask+=get_size(o)
            end
        end
        @assert (s.reserved_cash,s.reserved_shares)==(bid,ask)
        @assert iszero(s.pending_cash) && iszero(s.pending_shares)
        cash+=bid+s.free_cash
        shares+=ask+s.free_shares
        min_free=min(min_free,s.free_cash)
        min_shares=min(min_shares,s.free_shares)
    end
    n=length(st.agents)
    @assert cash==a.cash*n && shares==a.shares*n
    S.append_row(joinpath(a.dir,"settlement.csv"),(;decisions=length(a.submitted),
        activations=a.counts.processed,checks=a.comparisons,owners=n,live,min_free,min_shares,
        cash,shares,cash_error=cash-a.cash*n,share_error=shares-a.shares*n))
    a.checks+=1
end

# Derive expected receipts at execution. Their transfer to free assets must
# wait until the corresponding notification is actually delivered.
function execution!(a,d,price,qty,order,owner)
    buyer,seller=d.buy ? (d.owner,owner) : (owner,d.owner)
    cost=unit(price,a.decimal)*qty
    b,s=a.owners[buyer],a.owners[seller]
    b.cash-=cost
    b.shares+=qty
    s.cash+=cost
    s.shares-=qty
    if d.buy
        s.asks-=qty
        s.due_cash+=cost
    else
        b.bids-=cost
        b.due_shares+=qty
    end
    push!(a.touched,owner)
    push!(a.fills,(d.time,order,owner,price,qty,!d.buy))
    a.claims+=1
end

function progress!(a,st,stage,msg,added,depth)
    a.counts(stage,msg,added,depth)
    stage==:processed || return
    if msg["activation_priority"]==0
        fill=a.fills[length(a.fills)-a.claims+1]
        @assert B.fillkey(msg)==fill
        _,_,id,price,qty,bid=fill
        x=a.owners[id]
        if bid
            x.due_shares-=qty
        else
            x.due_cash-=unit(price,a.decimal)*qty
        end
        a.claims-=1
        check_owner!(a,st,id)
    else
        for id in a.touched
            check_owner!(a,st,id)
        end
        empty!(a.touched)
        a.peak=max(a.peak,a.claims)
    end
    @assert L.pending_credits(st.book)==a.claims
end

function observe_inputs!(a,tape,stage,id,action,t,renewal,marks)
    if stage==:start
        a.sources[id,action]=NamedTuple[]
    else
        d=last(tape)
        @assert stage==:attempt && (id,t)==(d.owner,d.time) && a.marks===marks
    end
    push!(a.sources[id,action],(;t,renewal,marks))
end

# Scan the true extrema independently and take only the required FIFO prefix.
# A larger sweep uses price-sorted keys, never dictionary traversal.
function prefix_lots(book,d,market)
    side=d.buy ? book.asks : book.bids
    lots=Tuple{Float64,Int,Int,Int}[]
    depth=0
    best=isempty(side) ? NaN : d.buy ? minimum(keys(side)) : maximum(keys(side))
    @assert isequal(best,d.buy ? book.best_ask : book.best_bid)
    eligible(p)=market || (d.buy ? p<=d.price : p>=d.price)
    if !isempty(side) && eligible(best)
        for o in side[best]
            push!(lots,(best,get_size(o),o.id,o.agent))
            depth+=get_size(o)
            depth>=d.demand && break
        end
        if depth<d.demand && length(side)>1 && (market || best!=d.price)
            for price in sort!(collect(keys(side));rev=!d.buy)
                price==best && continue
                eligible(price) || break
                for o in side[price]
                    push!(lots,(price,get_size(o),o.id,o.agent))
                    depth+=get_size(o)
                    depth>=d.demand && break
                end
                depth>=d.demand && break
            end
        end
    end
    return lots,depth,isempty(side)
end

function decision!(a,st,d,p,credits)
    @assert a.claims==0 && length(a.fills)==credits
    if !isempty(a.submitted) && length(a.submitted)%2000==0
        checkpoint!(a,st)
        # Bound transient Rational{BigInt} work in this untimed audit.
        length(a.submitted)%10000==0 && GC.gc()
    end
    push!(a.touched,d.owner)
    state=check_owner!(a,st,d.owner)
    @assert state.pending_cash==state.pending_shares==0
    x=a.owners[d.owner]
    a.marks=p===nothing ? () : p.marks
    if d.id==0
        if d.target!=0
            o=st.agents[d.owner].orders[d.target]
            reserve!(x,o.is_bid,-get_size(o),o.price,a.decimal)
        end
        push!(a.submitted,0)
        return
    end
    println(a.proposals,join((d.id,d.owner,d.time,p.source,p.market,p.bid,p.demand,d.price,p.marks...),','))
    lots,depth,absent=prefix_lots(st.book,d,p.market)
    limit=p.market ? nothing : unit(d.price,a.decimal)
    offers=((unit(price,a.decimal),n) for (price,n,_,_) in lots)
    funded=d.buy ? B.BudgetReference.buy_capacity(state.free_cash,d.demand,limit,offers) :
                   min(state.free_shares,d.demand)
    push!(a.submitted,funded)
    left=funded
    filled=self_fills=self_units=0
    for (price,n,id,owner) in lots
        left==0 && break
        q=min(left,n)
        execution!(a,d,price,q,id,owner)
        filled+=1
        if owner==d.owner
            self_fills+=1
            self_units+=q
        end
        left-=q
    end
    @assert funded-left==min(funded,depth)
    resting=p.market ? 0 : left
    resting>0 && reserve!(x,d.buy,resting,d.price,a.decimal)
    outcome=funded==0 ? "zero" : funded==d.demand ? "full" : "reduced"
    group=(;origin=p.source ? "source" : "follower",side=d.buy ? "buy" : "sell",
            kind=p.market ? "market" : "limit",outcome)
    key=(;group...,requested=d.demand,affordable=funded,submitted=funded,executed=funded-left,
        resting,expired=left-resting,absent,insufficient_depth=depth<d.demand,
        cash=d.buy && funded<(p.market ? min(d.demand,depth) : d.demand),
        inventory=!d.buy && funded<d.demand,filled,self_fills,self_units)
    a.sizes[key]=get(a.sizes,key,0)+1
    if group ∉ a.examples
        push!(a.examples,group)
        S.append_row(joinpath(a.dir,"trace.csv"),(;d.id,d.owner,t=d.time,group...,d.demand,d.price,
            state.free_cash,state.free_shares,offers=join(("$(price)x$n" for (price,n,_,_) in lots),'|'),
            expected=funded))
    end
end

# A second calculation from actual event rows checks terminal transfers and
# exports signed owner flows for independent reconciliation outside Julia.
function write_holdings(dir,a,opening,run)
    paid=Dict(id=>zero(Q) for id in keys(opening))
    received=copy(paid)
    bought=Dict(id=>0 for id in keys(opening))
    sold=copy(bought)
    for e in run.events
        e.type==4 || continue
        buyer,seller=e.direction==-1 ? (e.agent_id,e.cross_agent) : (e.cross_agent,e.agent_id)
        cost=unit(e.price,a.decimal)*e.size
        paid[buyer]+=cost
        received[seller]+=cost
        bought[buyer]+=e.size
        sold[seller]+=e.size
    end
    open(joinpath(dir,"holders.csv"),"w") do io
        println(io,"phase,owner,free_cash,free_shares,reserved_cash,reserved_shares,pending_cash,pending_shares,paid,received,bought,sold")
        for (phase,states) in (("opening",opening),("terminal",run.accounts))
            for id in sort!(collect(keys(states)))
                s=states[id]
                outflow,inflow,purchases,sales=phase=="opening" ? (0,0,0,0) :
                    (paid[id],received[id],bought[id],sold[id])
                @assert s.free_cash+s.reserved_cash==a.cash-outflow+inflow
                @assert s.free_shares+s.reserved_shares==a.shares+purchases-sales
                @assert s.pending_cash==s.pending_shares==0
                println(io,join((phase,id,values(s)...,outflow,inflow,purchases,sales),','))
            end
        end
    end
end

function reconcile!(dir,a,opening,run)
    (;tape,credits,result,st)=run
    @assert credits==a.fills
    c=a.counts
    @assert c.processed==c.dequeued==length(tape)+length(credits)
    @assert c.enqueued==c.processed+length(st.messages)==st.messages.sequence
    @assert c.self_orders+c.propagated==count(d->d.id!=0,tape)==sum(values(a.sizes))
    @assert length(a.sources)==3*length(st.agents) && a.claims==0
    @assert length(tape)==length(a.submitted)
    for (i,d) in enumerate(tape)
        @assert d.submitted==a.submitted[i] (i,d,a.submitted[i])
    end
    checkpoint!(a,st)
    B.write_counts(joinpath(dir,"sizes.csv"),a.sizes)
    write_holdings(dir,a,opening,run)
    stats=Dict{String,Any}("processed"=>c.processed,"enqueued"=>c.enqueued,"peak"=>c.max_queue,
        "decisions"=>length(tape),"updates"=>length(credits),"actions"=>c.actions,
        "attempts"=>sum(values(a.sizes)),"sources"=>c.self_orders,"followers"=>c.propagated,
        "inputs_sha256"=>B.check_inputs(dir,a.sources,result["current_time"]),
        "proposals_sha256"=>B.digest(take!(a.proposals)),
        "peak_pending"=>a.peak,"full_checks"=>a.checks,"owner_checks"=>a.comparisons)
    X.save_toml(joinpath(dir,"activity.toml"),stats)
end
