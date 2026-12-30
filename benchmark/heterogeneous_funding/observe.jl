# One pass through the simulator. The shadow ledger is read-only with respect
# to the exchange. A block ends just before a step, except for the inclusive
# 72,000-slot prefix. Each decision belongs to exactly one block.
const ACTIONS = ("LADDER_ORDERS","BIG_ORDER","LIMIT_ORDER","MARKET_ORDER","CANCEL_ORDER","UPDATE_ORDER")
const QUOTES = ("two_sided","bid_only","ask_only","empty")
const LAGS = ("present","lag_only","current_only","both")
const ZERO_DIGEST = zeros(UInt8,32)
const COUNT_FIELDS = Tuple(Symbol.(split("""
activations ladders parents chunks failed_signals attempts limits markets full reduced
suppressed submitted positive Q U A X L E fills self_fills partial_fills financial
financial_reduced financial_suppressed no_depth depth depth_only cash inventory covered
claims notifications cancelled expiries missing_mid_limits missing_lag_only both_missing flips
""")))
const ChartKey = Tuple{Int,Int,Int,Int,Bool,Bool}
const FundKey = Tuple{Int,Int,Bool,Bool,Bool,Bool}
counts() = Dict{Symbol,Int}(k=>0 for k in COUNT_FIELDS)
const GROUPS = Dict{Symbol,Int}
function windows(cfg)
    t = cfg["end_time"]
    if t == SPEC["small"]["slots"]
        return [t], [("full",1:1)]
    end
    s = SPEC["large"]
    @assert t==s["slots"]
    ends = [s["prefix"];s["steps"].-1;t]
    ends, [("full",1:5), ("prefix",1:1), ("r1",1:2), ("r2",3:3), ("r3",4:4), ("r4",5:5)]
end

Base.@kwdef mutable struct Audit
    state::NamedTuple
    cfg::Dict
    experimental::Bool
    ledger::Oracle=Oracle(state)
    ends::Vector{Int}=first(windows(cfg))
    membership::Vector{Int}=[j for (j,g) in enumerate(cfg["groups"]) for _ in 1:g["count"]]
    groups::Matrix{GROUPS}=[counts() for _ in cfg["groups"], _ in ends]
    charts::Dict{ChartKey,Vector{Int}}=Dict()
    constraints::Dict{FundKey,Int}=Dict()
    streams::Dict{Int,NamedTuple}=Dict{Int,NamedTuple}()
    records::Matrix{IOBuffer}=[IOBuffer() for _ in membership, _ in 1:5]
    clocks::Vector{String}=String[]
    next_due::Matrix{Int}=zeros(Int,size(records))
    expected::Tuple=()
    observed::Bool=false
    trace::IO
    small::Union{Nothing,IO}=nothing
    last::Int=1
    mid::Vector{Float64}=fill(NaN,ends[end])
    quotes::Vector{Int8}=zeros(Int8,ends[end])
    t::Int=0
    block::Int=1
    who::Int=0
    seq::Int=0
    action::Int=0
    counter::Int=0
    eligible::Int=0
    choice::Int=0
    disagreed::Bool=false
    first_flip::Union{Nothing,NamedTuple}=nothing
    bad::Union{Nothing,NamedTuple}=nothing
    enqueued::Int=0
    peak::Int=0
    cutoff::Int=0
end

function mark!(a,stage,i,action,t,due,marks)
    j = findfirst(==(action),ACTIONS)::Int
    @assert j<=5 && due>t
    if stage===:chunk
        @assert j==2 && t==a.t && i==a.who
    elseif stage===:attempt
        @assert a.next_due[i,j]==t==a.t && i==a.who && j==a.action
        @assert !a.observed && isequal(a.expected,marks)
        a.observed=true
        a.next_due[i,j]=due
    else
        @assert stage===:start && t==0 && isempty(marks) && a.next_due[i,j]==0
        a.next_due[i,j]=due
    end
    # Delimit clocks independently. Chunks occur in generation order within
    # each parent plan, directly before its renewal.
    io=a.records[i,j]
    write(io,Int(stage===:start ? 1 : stage===:attempt ? 2 : 3),t,due,length(marks))
    for x in marks
        write(io,x isa Float64 ? reinterpret(Int,x) : Int(x))
    end
end

function input_digest(a,stop)
    io=IOBuffer()
    for i in axes(a.records,1), j in axes(a.records,2)
        buf=take!(a.records[i,j])
        @assert a.next_due[i,j]==0 || a.next_due[i,j]>stop
        write(io,i,j,length(buf),buf)
    end
    digest(io)
end

# Capture completed slots before the next activation. Selection has not yet
# modified the book or filled the simulator's midpoint vector.
function advance!(a,t)
    while length(a.clocks)<length(a.ends) && a.ends[length(a.clocks)+1]<t
        push!(a.clocks,input_digest(a,a.ends[length(a.clocks)+1]))
    end
    if a.last<t
        b=a.state.book
        span=a.last:t-1
        fill!(view(a.mid,span),mid_price(b))
        fill!(view(a.quotes,span),1+2*isnan(b.best_bid)+isnan(b.best_ask))
        a.last=t
    end
end

function admission!(a,g,buy,q,raw=nothing; cancel_agent=nothing)
    o=a.ledger
    price=nothing
    if raw!==nothing
        tick=a.state.book.tick_size
        price=tick==0 ? raw : round(round(raw/tick)*tick,sigdigits=15)
        @assert isfinite(raw) && isfinite(price)
        if raw<=0 || price<=0
            a.bad=(;time=a.t,owner=a.who,order=o.last_id+1,action=ACTIONS[a.action],
                   bid=first(quotes(o)),ask=last(quotes(o)),
                   fundamental=a.state.params["fundamental_dynamics"][a.t],side=buy ? "buy" : "sell",
                   raw,tick,price)
            return nothing # leave rejection to the actual handler
        end
    end
    isnothing(cancel_agent) || inconsistent!(a,g,cancel_agent,buy,raw)
    r=propose!(o,a.t,a.who,o.last_id+1,buy,q,price)
    g[:attempts]+=1
    g[raw===nothing ? :markets : :limits]+=1
    for k in (:Q,:U,:A,:X,:L,:E,:fills,:self_fills,:partial_fills)
        g[k]+=r[k]
    end
    g[r.A==0 ? :suppressed : r.A<q ? :reduced : :full]+=1
    g[:submitted]+=r.A>0
    g[:positive]+=r.X>0
    g[:no_depth]+=r.U==0
    g[:depth]+=r.U<q
    g[:depth_only]+=r.U<q && r.A==r.U
    if r.A<r.U
        g[:financial]+=1
        g[buy ? :cash : :inventory]+=1
        g[r.A==0 ? :financial_suppressed : :financial_reduced]+=1
        g[:covered]+=r.covered
        k=(a.block,a.membership[a.who],buy,raw===nothing,r.A==0,r.covered)
        a.constraints[k]=get(a.constraints,k,0)+1
    end
    r
end

function inconsistent!(a,g,agent,buy,raw)
    for o in values(agent.orders)
        if o.is_bid!=buy || (raw!==nothing && (buy ? o.price>raw : o.price<raw))
            @assert cancel!(a.ledger,a.t,a.who,o.id)>0
            g[:cancelled]+=1
        end
    end
end

function signal!(a,g,agent,streams,F)
    b=a.state.book
    now=mid_price(b)
    chart=agent isa Chartist
    lag=chart ? a.mid[a.t-agent.horizon] : NaN
    limit=a.action==3
    rng=copy(limit ? streams.limit_marks : streams.market_marks)
    z,w=randn(rng),randn(rng)
    a.expected=(z,w)
    q=round(Int,max(1,w*agent.size_sigma+agent.size))
    if !limit
        signal=agent.coeff*(chart ? now-lag : F-now)+z*agent.sigma
        if b.best_ask-b.best_bid-2.0*abs(signal)<0
            buy=signal>0
            inconsistent!(a,g,agent,buy,nothing)
            admission!(a,g,buy,q)
        else
            g[:failed_signals]+=1
        end
    elseif chart
        forecast=(isnan(now)||isnan(lag)) ? F+z*agent.sigma :
                 now+(agent.coeff*(now-lag)+z*agent.sigma)
        original=forecast>now
        alternative=forecast>(isnan(now) ? F : now)
        flip=original!=alternative
        buy=a.experimental ? alternative : original
        missing=1+2*isnan(now)+isnan(lag)
        sides=1+2*isnan(b.best_bid)+isnan(b.best_ask)
        @assert !flip || (isnan(now) && !original && alternative)
        g[:missing_mid_limits]+=isnan(now)
        g[:missing_lag_only]+=!isnan(now)&&isnan(lag)
        g[:both_missing]+=isnan(now)&&isnan(lag)
        g[:flips]+=flip
        a.disagreed=flip
        before=g[:cancelled]
        r=admission!(a,g,buy,q,forecast;cancel_agent=agent)
        r===nothing && return
        k=(a.block,a.membership[a.who],sides,missing,buy,flip)
        x=get!(() -> zeros(Int,7),a.charts,k)
        x .+= (1,q,r.A,r.X,r.A>0,r.A==0,r.A>0 && r.X==0)
        if flip && a.first_flip===nothing
            a.first_flip=(;ordinal=a.counter,time=a.t,owner=a.who,order=a.ledger.last_id,
                bid=b.best_bid,ask=b.best_ask,lag,fundamental=F,z,w,forecast,q,
                buy=Int(buy),cancelled=g[:cancelled]-before,A=r.A,X=r.X)
        end
    else
        ref=isnan(now) ? F : now
        signal=agent.coeff*(F-ref)+z*agent.sigma
        raw=ref+signal
        admission!(a,g,signal>0,q,raw;cancel_agent=agent)
    end
end

function predict!(a,g,agent,streams,m)
    i,t,j=a.who,a.t,a.action
    if j==6
        g[notify!(a.ledger,m) ? :claims : :notifications]+=1
    elseif j==5
        if agent isa NoiseTrader
            id=isempty(agent.orders) ? 0 : rand(copy(streams.target),keys(agent.orders))
        else
            id=m["order_id"]
            g[:expiries]+=1
        end
        g[:cancelled]+=cancel!(a.ledger,t,i,id)>0
    elseif j==2
        g[:parents]+=1
        a.expected=(rand(copy(streams.plan),Bool),)
    elseif agent isa MarketTaker
        @assert j==4
        g[:chunks]+=1
        admission!(a,g,m["is_bid"],m["chunk"])
    else
        F=a.state.params["fundamental_dynamics"][t]
        if j==1
            g[:ladders]+=1
            for id in keys(agent.orders)
                @assert cancel!(a.ledger,t,i,id)>0
                g[:cancelled]+=1
            end
            bid,ask=quotes(a.ledger)
            if isnan(bid)||isnan(ask)
                bid,ask=F-agent.q,F+agent.q
            end
            for k in 0:agent.K
                admission!(a,g,false,agent.size,ask+k*agent.q)===nothing && return
                admission!(a,g,true,agent.size,bid-k*agent.q)===nothing && return
            end
        elseif agent isa NoiseTrader
            rng=copy(j==3 ? streams.limit_marks : streams.market_marks)
            raw=nothing
            if j==3
                p=mid_price(a.state.book)
                z=randn(rng)
                raw=(isnan(p) ? F : p)+z*agent.sigma
            end
            w,buy=randn(rng),rand(rng,Bool)
            a.expected=j==3 ? (w,z,buy) : (w,buy)
            admission!(a,g,buy,round(Int,max(1,w*agent.size_sigma+agent.size)),raw)
        else
            signal!(a,g,agent,streams,F)
        end
    end
end

function select!(a,entry,rank,eligible,choice)
    m=entry.message
    t,p=entry.key
    advance!(a,t)
    a.who=m["recipient"]
    a.counter+=1
    a.seq=entry.sequence
    a.t=t
    a.block=searchsortedfirst(a.ends,t)
    a.action=findfirst(==(m["action"]),ACTIONS)::Int
    a.eligible,a.choice=eligible,choice
    a.expected=()
    a.observed=a.disagreed=false
    @assert p==(a.action==6 ? 0 : 1)
    g=a.groups[a.membership[a.who],a.block]
    g[:activations]+=1
    predict!(a,g,a.state.agents[a.who],a.streams[a.who],m)
    nothing
end

function processed!(a,stage,m,n,depth)
    a.peak=max(a.peak,depth)
    a.enqueued+=n
    if stage===:processed
        st=a.state
        @assert a.bad===nothing
        @assert a.observed==(a.action<=5 && !(st.agents[a.who] isa MarketTaker && a.action==4) &&
                  !(a.action==5 && !(st.agents[a.who] isa NoiseTrader)))
        h=check!(a.ledger,st)
        @assert a.enqueued-a.counter==depth==length(st.messages)
        # Compare actual economic changes separately from the sign comparison:
        # identical suppressions can leave no exchange event on either path.
        values=(a.t,a.who,a.action,a.seq,a.eligible,a.choice,n,depth,a.ledger.last_id,
                st.book.highest_id,h.events,reinterpret(Int,st.book.best_bid),reinterpret(Int,st.book.best_ask))
        write(a.trace,Ref(values),isempty(h.event_hash) ? ZERO_DIGEST : hex2bytes(h.event_hash))
        if a.small!==nothing
            println(a.small,join((a.counter,values[1:11]...,st.book.best_bid,st.book.best_ask,
                                  h.event_hash,Int(a.disagreed)),','))
        end
    elseif stage===:cutoff
        @assert n==0 && m["activation_time"]>stoptime(a) && depth==length(a.state.messages)
        a.cutoff=m["activation_time"]
    else
        @assert stage===:initial && depth==n
    end
    nothing
end
stoptime(a)=a.state.params["end_time"]
