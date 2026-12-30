# Preserve the IIa decision oracle, including checks before each passive credit.
using .Dynamics: InputRow, Recorded, Match, SizePlan, STREAMS, quotes, free, capacity!

function flow(n)
    f = D.Flow(true)
    f.owners = fill(ntuple(_ -> 0,length(D.OWNER)),O.N,n,2)
    for k in collect(keys(f.cells))
        if k[1]==1
            for w in 5:n
                f.cells[(w,Base.tail(k)...)]=f.cells[k]
            end
        elseif k[1]>n
            delete!(f.cells,k)
        end
    end
    f
end

Base.@kwdef mutable struct Observer
    ac::Accounts
    funded::Bool=true
    flows::D.Flow = flow(length(ac.stops))
    stream::Dict{Int,NamedTuple}=Dict{Int,NamedTuple}()
    sources::Vector{InputRow}=InputRow[]
    due::Matrix{Int}=zeros(Int,1000,3)
    ordinal::Matrix{Int}=zeros(Int,1000,3)
    events::Vector{Recorded}=Recorded[]
    fills::Vector{Match}=Match[]
    delivered::Int=0
    peak::Int=0
    enqueued::Int=0
    processed::Int=0
    contested::Int=0
    cutoff::Int=0
    id::Int=0
    who::Int=0
    t::Int=0
    kind::Int=0
    sender::Int=0
    buy::Bool=false
    price::Int=0
    pre::NTuple{4,Int}=(0,0,0,0)
    z::SizePlan=SizePlan(ntuple(_->0,7))
    marks::Tuple=()
    renewed::Bool=false
    cancel_id::Int=0
    cancel_q::Int=0
    checkpoints::Vector{NamedTuple}=NamedTuple[]
    failure::Union{Nothing,NamedTuple}=nothing
    reconciled::Int=0
    executions::Int=0
    evidence::SHA.SHA2_256_CTX=SHA.SHA2_256_CTX()
end

function select!(a,state,entry,rank,eligible,chosen)
    m = entry.message
    t,p = entry.key
    i = m["recipient"]::Int
    @assert m["activation_time"]==t && m["activation_priority"]==p && rank==0
    @assert 1<=chosen<=eligible
    a.contested+=eligible>1
    advance!(a.ac,state,t)
    touch!(a.ac,i)
    j = m["action"]=="LIMIT_ORDER" ? 1 : m["action"]=="MARKET_ORDER" ? 2 :
        m["action"]=="CANCEL_ORDER" ? 3 : 4
    if j==4
        @assert m["action"]=="UPDATE_ORDER" && t==a.t && p==0
        f = a.fills[a.delivered+1]
        @assert (i,m["order_id"],m["order_size"],m["is_bid"],m["exec_size"],O.cents(m["exec_price"])) ==
            (f.owner,f.id,f.left,!a.buy,f.qty,f.price)
        a.kind=4
        return
    end
    @assert a.delivered==length(a.fills)
    a.t=t; a.kind=j; a.who=i; a.renewed=false
    a.sender = j==3 || isnothing(m["info"]) ? 0 : m["info"]::Int
    @assert p==(a.sender==0 ? 1 : 2)
    a.pre=(quotes(state.book)...,free(state.book,i)...)
    streams = a.stream[i]::STREAMS
    if j==3
        a.marks=()
        orders=state.agents[i].orders
        a.cancel_id=a.cancel_q=a.price=0
        a.buy=false
        if !isempty(orders)
            o=orders[rand(copy(streams.target),keys(orders))]::LimitOrder{Int,Float64}
            a.cancel_id=o.id; a.cancel_q=get_size(o); a.buy=o.is_bid; a.price=O.cents(o.price)
        end
        return
    end
    a.id+=1
    source=a.sender==0
    marks=copy(j==1 ? (source ? streams.limit_marks : streams.follower_limit) :
                      (source ? streams.market_marks : streams.follower_market))
    size_z=randn(marks)
    q=round(Int,max(1,5+1.5*size_z))
    price_z = j==1 ? randn(marks) : 0.0
    a.buy=source ? rand(marks,Bool) : m["is_bid"]::Bool
    a.marks=j==1 ? (size_z,price_z,a.buy) : (size_z,a.buy)
    mid=mid_price(state.book)
    anchor=isnan(mid) ? 100.0 : mid
    raw=anchor+2*price_z
    @assert isfinite(raw)
    a.price=j==1 ? round(Int,raw/0.01) : 0
    if j==1 && (raw<=0 || a.price<=0)
        # Production still handles this message and throws its own error.
        @assert a.failure===nothing
        a.failure=(; time=t,attempted_id=a.id,owner=i,origin=source ? "source" : "follower",
                   sender=a.sender,side=a.buy ? "buy" : "sell",bid=state.book.best_bid,
                   ask=state.book.best_ask,anchor,size_z,price_z,raw,ticks=a.price)
        return
    end
    a.delivered=0
    a.z=capacity!(a.fills,state.book,a.funded,a.pre[3],a.pre[4],a.buy,q,a.price)
end

# Reconstruct submitted size by adding executions before the submission row.
# Check the tape against expected rows now and these rows against all actual
# event fields when the simulator returns. Release each decision tape at H.
function verify_tape!(a)
    j=1
    ev=a.events
    for d in a.flows.tape
        if d[4]==3
            j+=d[23]>0
            continue
        end
        x=0
        while j<=length(ev) && ev[j][2]==4 && ev[j][8]==d[6]
            x+=ev[j][4]
            j+=1
        end
        admitted=0
        if j<=length(ev) && ev[j][2] in (0,1) && ev[j][3]==d[6]
            admitted=ev[j][4]+x
            j+=1
        end
        @assert (admitted,x)==(d[14],d[15])
    end
    @assert j==length(ev)+1
    a.reconciled+=j-1
    a.executions+=count(x->x[2]==4,ev)
    extend!(a.evidence,ev)
    empty!(ev)
end

function close_boundary!(a,st,h)
    advance!(a.ac,st,h+1)
    @assert a.delivered==length(a.fills) && minimum(a.due)>h
    @assert a.enqueued==st.messages.sequence==a.processed+length(st.messages)
    verify_tape!(a)
    holdings=D.final_holdings(st)
    # Queue entries (including each message) and all RNGs must remain live.
    pending=D.queue_digest!(deepcopy(st.messages),h,a.due)
    sources=sort(a.sources; by=x->(x[1],x[2]&0x07,x[3]))
    @assert length(sources)==3000+sum(a.ordinal)
    @assert pending.processed==a.processed==a.id-101+sum(a.ordinal[:,3])+a.executions
    meta=(; through=h,last_id=a.id,highest_id=st.book.highest_id,holdings...,pending...,
          events=a.reconciled,event_hash=hex(a.evidence),tie_hash=O.tail(st.messages.rng),model_hash=D.model_hash(a.stream),
          source_hash=O.digest(sources),sources=sum(a.ordinal[:,1:2]),cancel_attempts=sum(a.ordinal[:,3]),
          trace_hash=O.digest(a.flows.tape),sign_hash=O.digest(Int8[r[5]==1 ? -1 : 1 for r in a.flows.tape if r[15]>0]),
          a.peak,a.enqueued,a.contested,a.ac.full_checks,a.ac.owner_checks,a.ac.touched_checks)
    push!(a.checkpoints,meta)
    empty!(a.flows.tape)
end

function after!(a,st,stage,m,n,depth)
    D.processed!(a,st,stage,m,n,depth)
    stage===:cutoff && return
    # Runs before a future choice or tie draw, including when a gap spans H.
    next=first(st.messages).second[1]
    while a.ac.full_checks<=length(a.ac.stops) && a.ac.stops[a.ac.full_checks]<next
        close_boundary!(a,st,a.ac.stops[a.ac.full_checks])
    end
end

function price_stop(err,fail,seed)
    fail===nothing && return false
    (; raw,owner,time,ticks)=fail
    isfinite(raw) && ticks==round(Int,raw/0.01) && (raw<=0 || ticks==0) || return false
    msg=raw<=0 ? "Limit price must be finite and positive, got $raw" :
        "Rounded price must be finite and positive, got 0.0 for $raw at tick 0.01"
    err isa ArgumentError && err.msg=="$msg (seed=$seed, time=$time, owner=$owner, raw=$raw, tick=0.01)"
end

function audited!(a,st)
    try
        sim=L._run_simulation(st.agents,st.book,st.messages,st.params,
            (args...)->after!(a,st,args...), (args...)->select!(a,st,args...);
            inputs=(args...)->D.observe_input!(a,args...),capture=x->a.stream=x)
        @assert a.failure===nothing && a.cutoff==first(st.messages).second[1]
        @assert length(a.checkpoints)==length(a.ac.stops) && a.id==sim["last_id"]
        finish!(a.ac,st,sim)
        return sim
    catch err
        price_stop(err,a.failure,st.params["seed"]) || rethrow()
        @assert length(a.checkpoints)==(a.failure.time-1)÷ACCOUNT_PERIOD
        return nothing
    end
end

# Match IIa's ordered nine-word event serialization. Keep only a window
# of independent predictions. The actual Vector{Event} remains untouched.
words(e::Event{Int,Float64})=(e.time,e.type,e.order_id,e.size,reinterpret(Int,e.price),
                              e.direction,e.agent_id,e.cross_order,e.cross_agent)
function words(e::Recorded)
    p=e[5]==0 ? NaN : e[5]/100
    ntuple(i->i==5 ? reinterpret(Int,p) : Int(e[i]),9)
end

function extend!(ctx,events)
    buf=Vector{NTuple{9,Int}}(undef,4096)
    for start in 1:4096:length(events)
        n=min(4096,length(events)-start+1)
        for i in 1:n
            buf[i]=words(events[start+i-1])
        end
        SHA.update!(ctx,reinterpret(UInt8,buf),72*n)
    end
    ctx
end
hex(ctx)=bytes2hex(SHA.digest!(deepcopy(ctx)))

function reconcile(a,sim)
    ev=sim["events"]::Vector{Event}
    mid=sim["mid_price"]::Vector{Float64}
    t=sim["current_time"]
    @assert length(mid)==t && all(i->mid[i]===a.ac.midpoint[i],1:t)
    out=NamedTuple[]
    j=1
    actual=SHA.SHA2_256_CTX()
    for r in a.checkpoints
        extend!(actual,view(ev,j:r.events))
        @assert hex(actual)==r.event_hash
        @assert r.events==0 || ev[r.events].time<=r.through
        j=r.events+1
        @assert j>length(ev) || ev[j].time>r.through
        push!(out,merge(r,(;mid_hash=O.digest(view(mid,1:r.through)))))
    end
    if isnothing(a.failure)
        @assert j==length(ev)+1 && isempty(a.events)
    else
        # A fresh ordinary replay has the same events up to t-1, even
        # in an interrupted window. Same-slot partials have no outcomes.
        @assert a.failure.time==t+1
        before=filter(e->e[1]<=t,a.events)
        @assert length(before)==length(ev)-j+1
        @assert all(words(e)==words(ev[j+k-1]) for (k,e) in enumerate(before))
    end
    return out
end

function write_details(a,st,dest)
    n=length(a.checkpoints)
    write_accounts(a.ac,dest)
    f=a.flows
    open(joinpath(dest,"flow.csv"),"w") do io
        row(io,:window,:origin,:kind,:side,:low,:no_depth,:admission,D.FLOW...)
        for k in sort!(collect(keys(f.cells)))
            w,o,t,s,b,z,status=k
            w<=n && row(io,w,o,t,s,b,Int(z),status,f.cells[k]...)
        end
    end
    open(joinpath(dest,"owner.csv"),"w") do io
        row(io,:owner,:degree,:window,:origin,D.OWNER...)
        for w in 1:n, id in 1:O.N, j in 1:2
            r=f.owners[id,w,j]
            row(io,id,length(st.agents[id].neighbors),w,D.ORIGINS[j],
                (i in (13,14) && r[i]==0 ? "" : r[i] for i in eachindex(r))...)
        end
    end
    open(joinpath(dest,"examples.csv"),"w") do io
        row(io,:origin,:type,:admission,:cause,:zero_propagated,D.TRACE...)
        for k in sort!(collect(keys(f.examples)))
            r=f.examples[k]
            r[1]<=n*ACCOUNT_PERIOD && row(io,k[1:5]...,r...)
        end
    end
end
