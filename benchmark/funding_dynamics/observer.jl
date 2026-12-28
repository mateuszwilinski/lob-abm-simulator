# A source record includes the outstanding renewal, even past the horizon.
const InputRow = NTuple{7,UInt64}
const Recorded = NTuple{9,Int32}
const SizePlan = NamedTuple{(:Q,:U,:A,:X,:L,:E,:X_free),NTuple{7,Int}}
const STREAMS = typeof(L.agent_streams(0,NetTrader(1,1.,1.,1.,1.,2.,5,1.5,nothing)))

Base.@kwdef mutable struct Observer
    ac::Accounts
    funded::Bool
    flows::Flow = Flow(funded)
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
end

function observe_input!(a,stage,i,action,t,next,marks)
    j = action=="LIMIT_ORDER" ? 1 : action=="MARKET_ORDER" ? 2 : 3
    @assert j!=3 || action=="CANCEL_ORDER"
    @assert next>t && t==a.due[i,j]
    if stage===:attempt
        @assert a.sender==0 && (i,j,t)==(a.who,a.kind,a.t) && !a.renewed
        @assert isequal(marks,a.marks)
        a.renewed=true
        a.ordinal[i,j]+=1
    else
        @assert stage===:start && t==0 && isempty(marks)
    end
    a.due[i,j]=next
    raw1=isempty(marks) ? 0 : reinterpret(UInt64,marks[1])
    raw2=length(marks)==3 ? reinterpret(UInt64,marks[2]) : 0
    # Side plus kind packed into the second field. Bit 3 marks an observed buy.
    push!(a.sources,(i,j+(isempty(marks) || !last(marks) ? 0 : 8),a.ordinal[i,j],t,next,raw1,raw2))
end

function source_hash(a,T)
    @assert minimum(a.due)>T && length(a.sources)==3000+sum(a.ordinal)
    sort!(a.sources; by=x->(x[1],x[2]&0x07,x[3]))
    return O.digest(a.sources)
end

quotes(b) = (quote_cents(b.best_bid),quote_cents(b.best_ask))
function free(book,who)
    book.ledger===nothing && return (-1,-1)
    account = book.ledger.accounts[who]
    return (Int(account.free_cash.units),account.free_shares::Int)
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
    a.price=j==1 ? round(Int,((isnan(mid) ? 100.0 : mid)+2*price_z)/0.01) : 0
    a.delivered=0
    a.z=capacity!(a.fills,state.book,a.funded,a.pre[3],a.pre[4],a.buy,q,a.price)
end

function processed!(a,state,stage,m,nadded,depth)
    a.enqueued+=nadded
    a.peak=max(a.peak,depth)
    if stage===:cutoff
        @assert a.cutoff==0 && nadded==0 && m["activation_time"]>state.params["end_time"]
        a.cutoff=m["activation_time"]
        return
    elseif stage===:initial
        @assert nadded==depth==3000
        return
    end
    @assert stage===:processed
    a.processed+=1
    @assert depth==a.enqueued-a.processed
    if a.kind==4
        @assert nadded==0
        a.delivered+=1
        f=a.fills[a.delivered]
        credit!(a.ac,f.owner,!a.buy,f.price,f.qty)
    else
        i,t,buy=a.who,a.t,a.buy
        @assert a.renewed==(a.sender==0)
        if a.kind==3
            @assert nadded==1
            if a.cancel_q>0
                @assert !haskey(state.agents[i].orders,a.cancel_id)
                release!(a.ac,i,buy,a.price,a.cancel_q)
                push!(a.events,(t,3,a.cancel_id,a.cancel_q,a.price,buy ? -1 : 1,i,-1,-1))
            end
            cancellation!(a.flows,t,i,a.pre,a.cancel_id,buy,a.price,a.cancel_q,quotes(state.book))
        else
            z=a.z
            sends=nadded-Int(a.sender==0)-length(a.fills)
            @assert (state.book.highest_id==a.id)==(z.A>0)
            for f in a.fills
                handle_fill!(a.ac,i,f.owner,!buy,f.price,f.qty)
                push!(a.events,(t,4,f.id,f.qty,f.price,buy ? 1 : -1,f.owner,a.id,i))
            end
            if z.A>0
                @assert m["is_bid"]===buy
                if z.L>0
                    @assert get_size(state.agents[i].orders[a.id])==z.L
                    rest!(a.ac,i,buy,a.price,z.L)
                end
                push!(a.events,(t,2-a.kind,a.id,z.L+z.E,a.price,buy ? -1 : 1,i,-1,-1))
            end
            accumulate!(a.flows,t,i,a.sender,buy,a.id,a.pre,a.price,z,a.fills,sends,quotes(state.book))
        end
    end
    check_touched!(a.ac,state)
end

function audited!(a,st)
    selection=(args...)->select!(a,st,args...)
    observer=(args...)->processed!(a,st,args...)
    inputs=(args...)->observe_input!(a,args...)
    L._run_simulation(st.agents,st.book,st.messages,st.params,observer,selection;
                      inputs,capture=x->a.stream=x)
end

function reconcile!(a,st,sim)
    @assert a.delivered==length(a.fills) && a.ac.pending==0
    @assert a.enqueued==st.messages.sequence==a.processed+length(st.messages)
    @assert first(st.messages).second[1]==a.cutoff
    finish!(a.ac,st,sim)
    ev=sim["events"]::Vector{Event}
    @assert length(ev)==length(a.events)
    for (j,expected) in enumerate(a.events)
        e=ev[j]::Event{Int,Float64}
        @assert expected==(e.time,e.type,e.order_id,e.size,isnan(e.price) ? 0 : O.cents(e.price),
                           e.direction,e.agent_id,e.cross_order,e.cross_agent) (j,e,expected)
    end
    # Derive admissions separately from the actual event sequence. Suppressed
    # IDs have no rows. The last row contains only the incoming remainder.
    j=1
    for d in a.flows.tape
        if d[4]==3
            j+=d[23]>0
            continue
        end
        x=0
        while j<=length(ev) && ev[j].type==4 && ev[j].cross_order==d[6]
            x+=ev[j].size
            j+=1
        end
        admitted=0
        if j<=length(ev) && ev[j].type in (0,1) && ev[j].order_id==d[6]
            admitted=ev[j].size+x
            j+=1
        end
        @assert (admitted,x)==(d[14],d[15]) (j,d)
    end
    @assert j==length(ev)+1 && a.id==sim["last_id"]
end
