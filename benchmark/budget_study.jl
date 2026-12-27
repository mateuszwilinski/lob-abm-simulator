# Standalone historical trajectory audit. See BUDGET.md for definitions.
module BudgetStudy
using Random, SHA, TOML, LOBABMSimulator
include("study.jl")
const S = DesktopStudy
const X = S.X
const L = LOBABMSimulator
include("budget_sizing.jl")

const Fill = Tuple{Int,Int,Int,Float64,Int,Bool}
fillkey(m) = (m["activation_time"],m["order_id"],m["recipient"],m["exec_price"],m["exec_size"],m["is_bid"])
fillkey(e::Event) = (e.time,e.order_id,e.agent_id,e.price,e.size,e.direction == -1)
digest(s) = bytes2hex(sha256(s))
# Ordered columns, with distinct absent / nothing / Bool / string encodings.
const columns = split("activation_time activation_priority recipient action book info is_bid order_id order_size exec_price exec_size chunk")
function entry(io,m)
    n=0
    for key in columns
        if haskey(m,key)
            n+=1
            show(io,m[key])
        else
            print(io,"-")
        end
        write(io,'\t')
    end
    n==length(m) || error("Unexpected message field: $m")
end
function queued(m,p)
    @assert (m["activation_time"],m["activation_priority"]) == p
    sprint(entry,m)
end
function econ(st)
    b=st.book
    io=IOBuffer()
    println(io,repr((b.symbol,b.tick_size,b.best_bid,b.best_ask,b.seeding)))
    for (side,rev) in ((b.bids,true),(b.asks,false))
        for (price,orders) in S.side_state(side,rev)
            println(io,repr((rev,price,orders)))
        end
    end
    for id in sort!(collect(keys(st.agents)))
        a=st.agents[id]
        @assert a.orders === b.owners[id]
        print(io,id,' ',nameof(typeof(a)))
        for k in fieldnames(typeof(a))
            k === :neighbors && continue # exclude the static graph from dynamic comparisons
            v=getfield(a,k)
            k === :budget && v === nothing && continue # same state as 1.4c without a budget field
            val=k===:orders ? [(i,S.order_state(o)) for (i,o) in v] :
                k===:budget ? (v.money,v.shares) : v
            print(io,' ',k,'=',repr(val))
        end
        println(io)
    end
    digest(take!(io))
end

function ownership(st)
    b=st.book
    ids=Set{Int}()
    @assert b.registry===st.agents && length(b.owners)==length(st.agents)
    for (side,bid) in ((b.asks,false),(b.bids,true)), (p,level) in side
        @assert !isempty(level)
        for o in level
            @assert o.is_bid==bid && o.symbol==b.symbol && p==o.price && get_size(o)>0
            @assert o===b.owners[o.agent][o.id] && o.size in b.live_sizes && !(o.id in ids)
            push!(ids,o.id)
        end
    end
    @assert length(ids)==length(b.live_sizes)==sum(length,values(b.owners))
    @assert all(id==a.id && a.orders===b.owners[id] for (id,a) in st.agents)
    return length(ids)
end

function draws(rng)
    r=copy(rng)
    [string(rand(r,UInt64),base=16,pad=16) for _ in 1:12]
end
encode(x::Float64) = string("f",string(reinterpret(UInt64,x),base=16,pad=16))
encode(x::Int) = string("i",x)
encode(x::Bool) = x ? "b1" : "b0"
const endogenous = (:target,:contact,:delay,:follower_limit,:follower_market,:legacy_priority)
function continuations(book,model,queue)
    all_streams,inputs=IOBuffer(),IOBuffer()
    n=0
    function add(id,streams)
        for k in keys(streams)
            rng=streams[k]
            @assert rng isa Xoshiro
            n+=1
            row=string(id,'\t',k,'\t',join(draws(rng),'\t'),'\n')
            write(all_streams,row)
            k in endogenous || write(inputs,row)
        end
    end
    add(0,book)
    for id in sort!(collect(keys(model)))
        add(id,model[id])
    end
    return Dict{String,Any}("model_sha256"=>digest(take!(all_streams)),
        "input_sha256"=>digest(take!(inputs)),"model_streams"=>n,"tie_draws"=>draws(queue.rng))
end

function remaining!(q,T)
    io = IOBuffer()
    n = length(q)
    previous = (T,0)
    while !isempty(q)
        m,p = first(q)
        @assert p[1] > T && p >= previous && pop!(q) === m
        println(io,queued(m,p))
        previous = p
    end
    return n,digest(take!(io))
end

# Compare inputs in clock-local occurrence order, including clocks with no
# dispatch and the first renewal strictly beyond the horizon.
function check_inputs(dir,sources,T)
    path = joinpath(dir,"sources.csv")
    open(path,"w") do io
        println(io,"owner,action,attempts,first,outstanding,sha256")
        for (id,action) in sort!(collect(keys(sources)))
            rows = sources[id,action]
            @assert first(rows).t == 0 && last(rows).renewal > T
            encoded = IOBuffer()
            previous = 0
            for row in rows
                @assert previous == row.t <= T
                println(encoded,join((row.t,row.renewal,encode.(row.marks)...),'\t'))
                previous = row.renewal
            end
            println(io,join((id,action,length(rows)-1,first(rows).renewal,
                             previous,digest(take!(encoded))),','))
        end
    end
    return X.checksum(path)
end

function observe(st,model,network)
    counts = S.SchedulerCounts()
    credits = Fill[]
    decisions = NamedTuple[]
    sources = Dict{Tuple{Int,String},Vector{NamedTuple}}()
    allocated = st.params["first_id"]
    function selected(entry,rank,eligible,choice)
        m = entry.message
        if entry.key[2] == 0
            @assert m["action"] == "UPDATE_ORDER"
            push!(credits,fillkey(m))
        elseif network
            owner = m["recipient"]
            trader = st.agents[owner]::NetTrader
            funds = account(st.book,trader.budget)
            streams = model[][owner]
            target = 0
            attempt = nothing
            if m["action"] == "CANCEL_ORDER"
                isempty(trader.orders) || (target = rand(copy(streams.target),keys(trader.orders)))
            else
                @assert m["action"] in ("LIMIT_ORDER","MARKET_ORDER")
                allocated += 1
                attempt = observe_size(st,m,streams,allocated,funds)
            end
            push!(decisions,(; owner,time=entry.key[1],funds,attempt,target,credits=length(credits)))
        end
    end
    function inputs(stage,id,action,t,renewal,marks)
        if stage == :attempt
            d = last(decisions)
            @assert d.owner == id && d.time == t
            a = d.attempt
            if action == "CANCEL_ORDER"
                @assert isnothing(a) && isempty(marks)
            else
                @assert a.source && a.market == (action == "MARKET_ORDER")
                @assert marks === (a.market ? (a.size_z,a.buy) : (a.size_z,a.price_z,a.buy))
            end
        else
            @assert stage == :start
            sources[id,action] = NamedTuple[]
        end
        push!(sources[id,action],(; t,renewal,marks))
    end
    result = L._run_simulation(st.agents,st.book,st.messages,st.params,counts,selected;
                               capture=x->(model[]=x), inputs=network ? inputs : nothing)
    @assert counts.enqueued == counts.processed+length(st.messages) == st.messages.sequence
    @assert counts.dequeued == counts.processed
    if network
        @assert allocated == result["last_id"]
        @assert counts.processed == length(credits)+length(decisions)
        @assert length(sources) == 3 * length(st.agents)
    end
    return (; result, counts, credits, decisions, sources)
end

function check_trace(dir,st,obs,network)
    c = obs.counts
    events = obs.result["events"]
    @assert obs.credits == [fillkey(e) for e in events if e.type==4]
    stats = Dict{String,Any}("processed"=>c.processed,"peak"=>c.max_queue,
        "enqueued"=>c.enqueued,"actions"=>c.actions,"updates"=>length(obs.credits))
    if network
        stats["sources"] = c.self_orders
        stats["followers"] = c.propagated
        stats["inputs_sha256"] = check_inputs(dir,obs.sources,st.params["end_time"])
        pool = first(values(st.agents)).budget
        stats["pool"] = reconcile(dir,obs.decisions,account(st.book,pool),events)
    end
    X.save_toml(joinpath(dir,"activity.toml"),stats)
end

function sample(dir,cfg,pass)
    network = cfg["family"] == "net"
    book,model = Ref{Any}(),Ref{Any}()
    plain = pass in ("warm","ordinary")
    setup = @timed (plain ? X.setup(cfg) : X.setup(cfg;capture=x->(book[]=x)))
    st = setup.value
    if network
        pool = first(values(st.agents)).budget
        @assert all(a.budget===pool for a in values(st.agents))
    end
    ownership(st)
    initial = econ(st)
    sim = @timed if plain
        X.simulate(st)
    elseif pass == "capture"
        L._run_simulation(st.agents,st.book,st.messages,st.params,nothing;capture=x->(model[]=x))
    else
        observe(st,model,network)
    end
    result = pass=="observed" ? sim.value.result : sim.value
    T = cfg["end_time"]
    @assert result["current_time"] == length(result["mid_price"]) == T
    @assert result["last_id"] >= st.book.highest_id
    S.record(dir,(;pass),"setup",setup)
    S.record(dir,(;pass),"simulation",sim)
    if pass=="observed"
        checks = @timed check_trace(dir,st,sim.value,network)
        S.record(dir,(;pass),"reconcile",checks)
    end
    q = st.messages
    rng = plain ? nothing : continuations(book[],model[],q)
    plain || X.save_toml(joinpath(dir,pass*"-rng.toml"),rng)
    remaining,pending = remaining!(q,T)
    events = result["events"]
    info = Dict{String,Any}("initial"=>initial,"final"=>econ(st),"live"=>ownership(st),
        "last_id"=>result["last_id"],"accepted"=>st.book.highest_id,
        "pending"=>pending,"remaining"=>remaining,"tie"=>draws(q.rng),"clock"=>T,
        "events"=>length(events),"submissions"=>count(e->e.type in (0,1),events),
        "cancellations"=>count(e->e.type==3,events),"fills"=>count(e->e.type==4,events),
        "units"=>sum(e.size for e in events if e.type==4),
        "mid_bits"=>digest(reinterpret(UInt8,result["mid_price"])))
    mktempdir() do tmp
        emit = @timed X.export_csv(cfg,result,tmp)
        S.record(dir,(;pass),"export",emit)
        info["files"] = Dict(f=>Dict("bytes"=>filesize(joinpath(tmp,f)),
            "sha256"=>X.checksum(joinpath(tmp,f))) for f in readdir(tmp))
    end
    X.save_toml(joinpath(dir,pass*".toml"),info)
    println(pass," ",info["events"]," rows, ",info["fills"]," fills, ",info["units"]," shares")
    return info,rng
end

function main(case,policy,dir,mode="standard")
    @assert mode in ("standard","pilot")
    @assert case=="D" && policy in ("random","fifo") || case=="F" && policy=="random"
    cfg = S.workload(case,mkdir(dir),mode=="pilot")
    if case=="D"
        @assert X.checksum(cfg["net"])=="d9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41"
        @assert cfg["tick_size"]==0.01
    end
    @assert cfg["seed"]==17 && cfg["save_events"] && !cfg["snapshots"]
    if policy=="fifo"
        path = joinpath(dir,"config.toml")
        saved = TOML.parsefile(path)
        saved["scheduler"] = cfg["scheduler"] = Dict("tie_break"=>"fifo")
        X.save_toml(path,saved)
    end
    X.save_toml(joinpath(dir,"scheduler.toml"),X.scheduler_metadata(cfg))
    X.save_toml(joinpath(dir,"model.toml"),X.model_rng_metadata(cfg))
    warm,_ = sample(dir,cfg,"warm")
    for pass in ("ordinary","capture","observed")
        GC.gc()
        info,_ = sample(dir,cfg,pass)
        @assert info == warm
    end
    @assert TOML.parsefile(joinpath(dir,"activity.toml"))["updates"] == warm["fills"]
    @assert TOML.parsefile(joinpath(dir,"capture-rng.toml")) ==
            TOML.parsefile(joinpath(dir,"observed-rng.toml"))
end

abspath(PROGRAM_FILE)==(@__FILE__) && main(ARGS...)
end
