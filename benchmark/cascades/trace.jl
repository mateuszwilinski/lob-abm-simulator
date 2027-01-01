# The existing mirror checks price-time matching, funding (including pending
# credits), passive notification identity, owner balances and every event.
include("../heterogeneous_funding/common.jl")
include("../heterogeneous_funding/ledger.jl")

const DESIGN = TOML.parsefile(joinpath(@__DIR__,"design.toml"))
const LIMIT = "LIMIT_ORDER"
const MARKET = "MARKET_ORDER"
const CANCEL = "CANCEL_ORDER"
const UPDATE = "UPDATE_ORDER"
const HEADERS = (
    attempts="seq,root,parent,generation,time,owner,sender,kind,buy,ordinal,id,Q,U,A,X,fills,sent,trials,price,raw,first_child,size_z,price_z,before",
    edges="seq,parent,root,generation,sent,due,sender,recipient,kind,buy,delivered",
    dispatch="seq,time,priority,owner,kind,added,eligible,choice,depth,last_sequence",
    clocks="owner,kind,ordinal,time,due,size_bits,price_bits,buy",
    pending="seq,due,priority,recipient,kind,sender,root",
    opening="id,owner,price,buy,quantity,fifo",
    events="time,type,order_id,size,price,direction,agent_id,cross_order,cross_agent")

function with_files(f,dir)
    mkdir(dir)
    files = map(keys(HEADERS)) do k
        io = open(joinpath(dir,string(k)*".csv"),"w")
        println(io,getproperty(HEADERS,k))
        io
    end
    try
        f(NamedTuple{keys(HEADERS)}(files))
    finally
        foreach(close,files)
    end
end

function line(io,args...)
    print(io,first(args))
    for arg in Base.tail(args)
        print(io,',',arg isa Bool ? Int(arg) : arg)
    end
    println(io)
end

function opening(io,b)
    orders = [(r.id,r.agent,r.price,r.is_bid,get_size(r),pos)
              for side in (b.bids,b.asks) for level in values(side)
              for (pos,r) in enumerate(level)]
    for values in sort!(orders)
        line(io,values...)
    end
end

# Inspect both stores on copies. Only fixtures do this on every dispatch.
function stored(q)
    h = deepcopy(q.heap)
    entries = copy(q.active)
    while !isempty(h)
        push!(entries,pop!(h))
    end
    sort!(entries)
    @assert length(entries)==length(q)
    if !isempty(q)
        e = first(entries)
        @assert isequal(first(q),e.message=>e.key)
    end
    entries
end

# The producer sequence is retained even for non-edges. Root/generation
# here describe the producer. Only actual follower payloads inherit them.
struct Ticket
    producer::Int
    root::Int
    generation::Int
    at::Int
    due::Int
    recipient::Int
    sender::Int
    kind::String
    buy::Bool
end
function verify(e,link::Ticket)
    m = e.message
    t,p = e.key
    @assert (t,p)==(m["activation_time"],m["activation_priority"])
    @assert (t,m["recipient"],m["action"])==(link.due,link.recipient,link.kind)
    if link.kind == UPDATE
        @assert p==0 && !haskey(m,"info")
    elseif link.kind == CANCEL
        @assert p==1 && !haskey(m,"info")
    elseif m["info"] === nothing
        @assert p==1 && link.sender==0 && !haskey(m,"is_bid")
    else
        @assert p==2 && link.sender==m["info"]>0 && link.buy===m["is_bid"]
        @assert link.root>0 && link.producer>0 && t>=link.at
        @assert length(m)==7
        return true
    end
    @assert link.sender==link.root==0
    return false
end

Base.@kwdef mutable struct Trace{S,F}
    st::S
    files::F
    oracle::Oracle = Oracle(st)
    small::Bool = false
    cap::Int = typemax(Int)
    model::Dict{Int,NamedTuple} = Dict{Int,NamedTuple}()
    live::Dict{Int,Ticket} = Dict{Int,Ticket}()
    counts::Dict{Tuple{Int,String},Int} = Dict{Tuple{Int,String},Int}()
    current::NamedTuple = (;)
    renewal::Int = 0
    peak::Int = 0
    total::Int = 0
    cutoff::Union{Dict,Nothing} = nothing
    attempts::Vector{NamedTuple} = NamedTuple[]
    edges::Vector{NamedTuple} = NamedTuple[]
    dispatch::Vector{NamedTuple} = NamedTuple[]
end

function input!(a,stage,i,k,t,due,marks)
    ordinal = get(a.counts,(i,k),-1)+1
    if stage == :start
        @assert ordinal==0 && t==0 && isempty(marks)
    else
        c = a.current
        @assert stage==:attempt && ordinal>0 && a.renewal==0
        @assert (i,k,t)==(c.owner,c.kind,c.time) && c.sender==0
        @assert marks === c.marks && due==c.next
        a.renewal = due
    end
    a.counts[i,k] = ordinal
    size = isempty(marks) ? 0 : reinterpret(UInt64,first(marks))
    price = length(marks)==3 ? reinterpret(UInt64,marks[2]) : 0
    line(a.files.clocks,i,k,ordinal,t,due,size,price,isempty(marks) ? -1 : Int(last(marks)))
end

# Reproduce each innovation from snapshots taken *before* dispatch. In
# particular followers do not appear in the model's source-input callback.
function predict!(a,c,agent::NetTrader,r)
    o, k, i = a.oracle,c.kind,c.owner
    if k==UPDATE
        notify!(o,c.payload)
        return (;c...,sender=0,next=0)
    end
    source = k==CANCEL || isnothing(c.payload["info"])
    next = 0
    if source
        clock,scale = k==LIMIT ? (r.limit_clock,agent.limit_rate) :
                      k==MARKET ? (r.market_clock,agent.market_rate) : (r.cancel_clock,agent.cancel_rate)
        next = c.time + ceil(Int,randexp(copy(clock))*scale)
    end
    if k==CANCEL
        id = isempty(agent.orders) ? 0 : rand(copy(r.target),keys(agent.orders))
        cancel!(o,c.time,i,id)
        return (;c...,sender=0,next,marks=())
    end
    @assert k in (MARKET,LIMIT)
    sender = source ? 0 : c.payload["info"]
    rng = copy(k==LIMIT ? (source ? r.limit_marks : r.follower_limit) :
                           (source ? r.market_marks : r.follower_market))
    size_z = randn(rng)
    Q = round(Int,max(1,size_z*agent.size_sigma+agent.size))
    price_z = raw = price = NaN
    if k==LIMIT
        b = a.st.book
        mid = (b.best_bid+b.best_ask)/2
        ref = isnan(mid) ? a.st.params["fundamental_dynamics"][c.time] : mid
        price_z = randn(rng)
        raw = ref+price_z*agent.sigma
        price = iszero(b.tick_size) ? raw : round(round(raw/b.tick_size)*b.tick_size,sigdigits=15)
        isfinite(price) && price>0 || error("Invalid limit proposal at $(c.time), owner $i, raw $raw")
    end
    buy = source ? rand(rng,Bool) : c.payload["is_bid"]
    marks = k==LIMIT ? (size_z,price_z,buy) : (size_z,buy)
    before = o.event_count
    id = o.last_id+1
    result = propose!(o,c.time,i,id,buy,Q,k==LIMIT ? price : nothing)
    contacts,delay = copy(r.contact),copy(r.delay)
    targets = Tuple{Int,Int}[]
    trials = 0
    if result.A>0
        for (j,w) in agent.neighbors
            iszero(w) && continue
            trials += 1
            u = rand(contacts)
            if j != sender && u < w
                push!(targets,(j,c.time+ceil(Int,randexp(delay)*agent.info_rate)))
            end
        end
    end
    (;c...,sender,next,marks,price,raw,buy,size_z,price_z,before,id,result,contacts,delay,
      trials,targets,rng)
end

function select!(a,e,rank,eligible,choice)
    a.total += 1
    a.total <= a.cap || error("fixture exceeded dispatch bound")
    q = a.st.messages
    @assert length(a.live)==length(q)+1 && rank==0
    link = pop!(a.live,e.sequence)
    follower = verify(e,link)
    m = e.message
    owner = m["recipient"]
    @assert m["book"]==a.st.book.symbol
    time,priority = e.key
    c = (;seq=e.sequence,time,priority,owner,kind=m["action"],eligible,choice,
          parent=follower ? link.producer : 0,root=follower ? link.root : e.sequence,
          generation=follower ? link.generation+1 : 0,previous=q.sequence,
          payload=a.small && priority!=0 ? copy(m) : m)
    a.renewal = 0
    a.current = predict!(a,c,a.st.agents[owner],a.model[owner])
end

function attempt!(a,c,first_seq,msg)
    r = a.model[c.owner]
    @assert r.contact == c.contacts && r.delay == c.delay
    source = c.sender==0
    marks = c.kind==LIMIT ? (source ? r.limit_marks : r.follower_limit) :
                              (source ? r.market_marks : r.follower_market)
    @assert marks == c.rng
    z = c.result
    @assert z.A==0 || msg["is_bid"]===c.buy
    ordinal = source ? a.counts[c.owner,c.kind] : 0
    sent = length(c.targets)
    first_child = sent==0 ? 0 : first_seq
    rec = (;c.seq,c.root,c.parent,c.generation,c.time,c.owner,c.sender,c.kind,c.buy,ordinal,
            c.id,z.Q,z.U,z.A,z.X,z.fills,sent,c.trials,c.price,c.raw,first_child,c.size_z,
            c.price_z,c.before)
    line(a.files.attempts,values(rec)...)
    a.small && push!(a.attempts,rec)
    for (j,due) in c.targets
        a.live[first_seq] = Ticket(c.seq,c.root,c.generation,c.time,due,j,c.owner,c.kind,c.buy)
        # Write in insertion order. Every provisional edge must match an
        # actual selected or residual occurrence before the run can pass.
        line(a.files.edges,first_seq,c.seq,c.root,c.generation+1,c.time,due,c.owner,j,
             c.kind,c.buy,due<=a.st.params["end_time"])
        first_seq += 1
    end
    for p in a.oracle.pending
        a.live[first_seq] = Ticket(c.seq,0,0,c.time,c.time,p.owner,0,UPDATE,false)
        first_seq += 1
    end
    first_seq
end

function inserted!(a,q,c,added)
    # Independent structural check on small runs, even if a just-enqueued
    # zero-priority message landed in the scheduler's active buffer.
    entries = stored(q)
    @assert Set(keys(a.live))==Set(e.sequence for e in entries)
    fresh = sort!([e for e in entries if e.sequence>c.previous];by=e->e.sequence)
    @assert [e.sequence for e in fresh]==collect(c.previous+1:q.sequence)
    @assert length(fresh)==added
    for e in fresh
        link = a.live[e.sequence]
        @assert link.producer==c.seq
        if verify(e,link)
            push!(a.edges,(;seq=e.sequence,parent=c.seq,c.root,generation=c.generation+1,
                  sent=c.time,link.due,sender=c.owner,recipient=link.recipient,c.kind,c.buy,
                  delivered=link.due<=a.st.params["end_time"],payload=copy(e.message)))
        end
    end
end

function observe!(a,stage,msg,added,depth)
    q = a.st.messages
    @assert length(q)==depth
    a.peak = max(a.peak,depth)
    if stage==:initial
        @assert added==q.sequence==depth
        for e in stored(q)
            m=e.message
            ticket=Ticket(0,0,0,0,e.key[1],m["recipient"],0,m["action"],false)
            @assert !verify(e,ticket)
            a.live[e.sequence]=ticket
        end
        return
    elseif stage==:cutoff
        @assert added==0 && isnothing(a.cutoff) && msg===first(first(q))
        a.cutoff=msg
        return
    end
    c = a.current
    @assert stage==:processed && c.previous+added==q.sequence
    k = q.sequence-added+1
    @assert a.renewal==c.next
    if a.renewal>0
        a.live[k]=Ticket(c.seq,0,0,c.time,a.renewal,c.owner,0,c.kind,false)
        k+=1
    end
    if c.kind in (LIMIT,MARKET)
        k=attempt!(a,c,k,msg)
    end
    @assert k==q.sequence+1 && length(a.live)==depth
    check!(a.oracle,a.st)
    line(a.files.dispatch,c.seq,c.time,c.priority,c.owner,c.kind,added,c.eligible,c.choice,depth,q.sequence)
    if a.small
        inserted!(a,q,c,added)
        push!(a.dispatch,(;c.seq,c.time,c.priority,c.owner,c.kind,added,c.eligible,c.choice,c.payload))
    end
end

function simulate_trace!(a)
    st = a.st
    L._run_simulation(st.agents,st.book,st.messages,st.params,
        (s,m,n,d)->observe!(a,s,m,n,d), (e,r,n,k)->select!(a,e,r,n,k);
        inputs=(args...)->input!(a,args...),capture=x->a.model=x)
end

function reconcile!(a,sim)
    q = a.st.messages
    stop = a.st.params["end_time"]
    @assert (isempty(q) ? isnothing(a.cutoff) : a.cutoff===first(first(q)))
    @assert a.total+length(q)==q.sequence
    for e in stored(q)
        link = pop!(a.live,e.sequence)
        follower = verify(e,link)
        @assert e.key[1]>stop && (follower || e.key[2]==1)
        line(a.files.pending,e.sequence,e.key...,link.recipient,link.kind,link.sender,link.root)
    end
    @assert isempty(a.live)
    for e in sim["events"]
        line(a.files.events,e.time,e.type,e.order_id,e.size,e.price,e.direction,
             e.agent_id,e.cross_order,e.cross_agent)
    end
    finish!(a.oracle,a.st,sim)
end
