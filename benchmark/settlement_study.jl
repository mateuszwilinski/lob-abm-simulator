# Untimed trajectory and exact-balance audit. See SETTLEMENT.md.
module SettlementStudy
using Random, TOML, LOBABMSimulator
include("funding_study.jl")
const H = FundingStudy
const B = H.B
const S = H.S
const X = H.X
const L = LOBABMSimulator
const Q = Rational{BigInt}

function workload(case,dir,pilot=false)
    @assert case in ("D","FIFO","Z","F")
    cfg = S.workload(case=="Z" ? "Ae" : case=="FIFO" ? "D" : case,dir,pilot)
    path = joinpath(dir,"config.toml")
    saved = TOML.parsefile(path)
    if case=="Z"
        cfg["tick_size"] = saved["tick_size"] = 0.0
        @assert filesize(cfg["net"])==0
    elseif case!="F"
        @assert X.checksum(cfg["net"])=="d9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41"
        case=="FIFO" && (cfg["scheduler"]=saved["scheduler"]=Dict("tie_break"=>"fifo"))
    end
    @assert cfg["seed"]==17 && cfg["save_events"] && !cfg["snapshots"]
    X.save_toml(path,saved)
    X.save_toml(joinpath(dir,"scheduler.toml"),X.scheduler_metadata(cfg))
    X.save_toml(joinpath(dir,"model.toml"),X.model_rng_metadata(cfg))
    return cfg
end

# One non-settlement activation. Zero id denotes a cancel attempt, with
# target zero if the owner has no orders. NetTrader never schedules reductions.
struct Step
    time::Int
    id::Int
    owner::Int
    buy::Bool
    price::Float64
    demand::Int
    submitted::Int
    target::Int
end

# Walk the actual event sequence. An absent row means zero submitted.
# Filled limits and markets may have a zero remainder in their submission row.
function consume(events,j,d::Step)
    if d.id==0
        if d.target!=0
            e=events[j]
            @assert (e.type,e.agent_id,e.time,e.order_id)==(3,d.owner,d.time,d.target)
            j+=1
        end
        return d,j
    end
    filled=0
    while j<=length(events) && events[j].type==4 && events[j].cross_order==d.id
        e=events[j]
        @assert e.cross_agent==d.owner && e.time==d.time && e.direction==(d.buy ? 1 : -1)
        filled+=e.size
        j+=1
    end
    n=0
    if j<=length(events) && events[j].type in (0,1) && events[j].order_id==d.id
        e=events[j]
        @assert e.agent_id==d.owner && e.time==d.time && e.direction==(d.buy ? -1 : 1)
        @assert isinf(d.price) ? e.type==0 && isnan(e.price) : e.type==1 && e.price==d.price
        n=filled+e.size
        @assert 0<n<=d.demand
        j+=1
    else
        @assert filled==0
    end
    return Step(d.time,d.id,d.owner,d.buy,d.price,d.demand,n,0),j
end

# Shared real-trajectory capture for the audit and the fixed-flow benchmark.
# Neither attempt reconstruction nor diagnostics ever advance a model stream.
function record!(st,model,audit=nothing)
    tape=Step[]
    credits=B.Fill[]
    seeds=sort!([S.order_state(o) for a in values(st.agents) for o in values(a.orders)];by=first)
    nextid=st.params["first_id"]
    @assert first.(seeds)==1:length(seeds) && st.book.highest_id==nextid-1==length(seeds)
    function selected(e,rank,eligible,choice)
        m=e.message
        if e.key[2]==0
            @assert m["action"]=="UPDATE_ORDER"
            push!(credits,B.fillkey(m))
            return
        end
        owner=m["recipient"]
        streams=model[][owner]
        if m["action"]=="CANCEL_ORDER"
            orders=st.agents[owner].orders
            target=isempty(orders) ? 0 : rand(copy(streams.target),keys(orders))
            d=Step(e.key[1],0,owner,false,Inf,0,0,target)
            a=nothing
        else
            @assert m["action"] in ("LIMIT_ORDER","MARKET_ORDER")
            a=H.proposal(st,m,streams)
            nextid+=1
            d=Step(a.t,nextid,owner,a.bid,something(a.limit,Inf),a.demand,0,0)
        end
        push!(tape,d)
        audit===nothing || decision!(audit,st,d,a,length(credits))
    end
    observe=audit===nothing ? nothing : (args...)->progress!(audit,st,args...)
    inputs=audit===nothing ? nothing : (args...)->observe_inputs!(audit,tape,args...)
    result=L._run_simulation(st.agents,st.book,st.messages,st.params,observe,selected;
                             inputs,capture=x->(model[]=x))
    @assert nextid==result["last_id"]
    events=result["events"]
    @assert credits==[B.fillkey(e) for e in events if e.type==4]
    j=1
    for i in eachindex(tape)
        tape[i],j=consume(events,j,tape[i])
    end
    @assert j==length(events)+1 && L.pending_credits(st.book)==0
    return (; tape,events,credits,seeds,accounts=accounts(st),st,last_id=nextid,result)
end

capture(cfg)=record!(X.setup(cfg),Ref{Any}())

include("settlement_checks.jl")

function network_pass(dir,cfg,case,pass)
    rs,model=Ref{Any}(),Ref{Any}()
    st=X.setup(cfg;capture=x->(rs[]=x))
    budgets=Base.IdSet()
    bound=Base.IdSet()
    for (id,trader) in st.agents
        account=st.book.ledger.accounts[id]
        @assert account===trader.budget.account
        push!(budgets,trader.budget)
        push!(bound,account)
    end
    @assert length(budgets)==length(bound)==length(st.agents)
    initial=B.econ(st)
    B.ownership(st)
    opening=accounts(st)
    if pass=="observed"
        audit=begin_audit(dir,cfg,st)
        run=@timed record!(st,model,audit)
        GC.gc()
        check=@timed reconcile!(dir,audit,opening,run.value)
        S.record(dir,(;pass),"reconcile",check)
        GC.gc()
        result=run.value.result
    else
        run=@timed if pass=="capture"
            L._run_simulation(st.agents,st.book,st.messages,st.params,nothing;capture=x->(model[]=x))
        else
            X.simulate(st)
        end
        result=run.value
    end
    S.record(dir,(;pass),"simulation",run)
    @assert L.pending_credits(st.book)==0
    sig=H.signatures(cfg,st,result,initial)
    X.save_toml(joinpath(dir,pass=="observed" ? "audit.toml" : pass*".toml"),sig)
    balances=Dict("opening"=>report(opening),"terminal"=>report(accounts(st)))
    X.save_toml(joinpath(dir,pass*"-accounts.toml"),balances)
    if pass in ("capture","observed")
        tails=B.continuations(rs[],model[],st.messages)
        X.save_toml(joinpath(dir,pass=="observed" ? "tails.toml" : "capture-rng.toml"),tails)
    end
    return sig,balances
end

function main(case,dir,mode="standard")
    @assert mode in ("standard","pilot")
    cfg=workload(case,mkdir(dir),mode=="pilot")
    # Keep the original F audit, including unrestricted ownership and RNG checks.
    if case=="F"
        @assert X.setup(cfg).book.ledger===nothing
        warm,_=B.sample(dir,cfg,"warm")
        for pass in ("ordinary","capture","observed")
            GC.gc()
            info,_=B.sample(dir,cfg,pass)
            @assert info==warm
        end
        @assert TOML.parsefile(joinpath(dir,"capture-rng.toml"))==
                TOML.parsefile(joinpath(dir,"observed-rng.toml"))
    else
        warm=network_pass(dir,cfg,case,"warm")
        for pass in ("ordinary","capture","observed")
            GC.gc()
            info=network_pass(dir,cfg,case,pass)
            @assert info==warm
        end
        @assert TOML.parsefile(joinpath(dir,"capture-rng.toml"))==TOML.parsefile(joinpath(dir,"tails.toml"))
    end
    println(case," deterministic signatures, exact checks and RNG continuations passed")
end

abspath(PROGRAM_FILE)==(@__FILE__) && main(ARGS...)
end
