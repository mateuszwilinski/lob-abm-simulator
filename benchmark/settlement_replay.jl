# julia --startup-file=no --threads=1 --project=. benchmark/settlement_replay.jl D NEW_DIR [profile]
module SettlementReplay

using LOBABMSimulator, Profile
include("settlement_study.jl")
const R = SettlementStudy
const B = R.B
const S = R.S
const X = R.X
const L = LOBABMSimulator

# These are exchange passes, not simulations. Both rebuild the same opening
# in draw order. The unrestricted owners use the same dictionary type as
# NetTrader. No agents initiate and no graph or strategy is run in the timer.
function fixture(cfg, live, integrated)
    agents = X.make_agents(cfg["groups"])
    if !integrated
        for id in keys(agents)
            a = agents[id]::NetTrader
            agents[id] = NoiseTrader(id,a.limit_rate,a.market_rate,a.cancel_rate,a.sigma,a.size,a.size_sigma)
            @assert typeof(a.orders) === typeof(agents[id].orders)
        end
    end
    book = Book(cfg["symbol"],cfg["tick_size"]; id_policy=:increasing)
    # Replay finalized ownership, including any previously deferred seed.
    # A fresh unrestricted draw cannot reconstruct a constrained repair.
    for (id,owner,symbol,price,bid,qty) in live.seeds
        seed_order!(book,LimitOrder(price,qty,bid,id,owner,symbol),agents)
    end
    @assert (book.ledger !== nothing) == integrated
    sim = Dict{Any,Any}("current_time"=>cfg["initial_time"],"events"=>Event[])
    return (; book,agents,sim,params=copy(live.st.params))
end

# NetTrader issues at most one exchange request per activation and never
# amends. The calendar settles all resulting replies in emission order before
# another decision. The replay omits scheduling in both arms. Only an untimed
# validation pass captures the reply stream.
function replay!(st,tape,::Val{integrated},trace=nothing) where integrated
    (; book,agents,sim,params) = st
    count = 0
    for d in tape
        sim["current_time"] = d.time
        if d.id == 0
            d.target == 0 && continue
            a = agents[d.owner]
            cancel_order!(a.orders[d.target],book,a,sim,params)
            continue
        end
        qty = integrated ? d.demand : d.submitted
        qty == 0 && continue
        o = isinf(d.price) ? MarketOrder(qty,d.buy,d.id,d.owner,book.symbol) :
            LimitOrder(d.price,qty,d.buy,d.id,d.owner,book.symbol)
        updates = integrated ? L.fund_order!(book,o,agents,sim,params) :
                               pass_order!(book,o,agents,sim,params)
        updates === nothing && continue
        for msg in updates
            trace === nothing || push!(trace,B.fillkey(msg))
            L.settle_update!(book,agents[msg["recipient"]],msg)
            count += 1
        end
    end
    return count
end

# Write scalar fields, not Julia objects or struct padding. Native Int and
# Float64 on the study host. Preserve FIFO and dictionary key iteration.
function fingerprint(st)
    b = st.book
    io = IOBuffer()
    write(io,b.tick_size,b.best_bid,b.best_ask,b.highest_id,B.ownership(st))
    for (side,rev) in ((b.bids,true),(b.asks,false))
        write(io,length(side))
        for price in sort!(collect(keys(side)); rev)
            write(io,price,length(side[price]))
            for o in side[price]
                write(io,o.id,o.agent,o.is_bid,get_size(o))
            end
        end
    end
    for id in sort!(collect(keys(st.agents)))
        orders = st.agents[id].orders
        write(io,id,length(orders))
        for key in keys(orders)
            write(io,key)
        end
    end
    return B.digest(take!(io))
end

function sequence(tape,events)
    io = IOBuffer()
    j = 1
    for d in tape
        actual,j = R.consume(events,j,d)
        @assert actual === d
        write(io,d.time,d.id,d.owner,d.buy,d.price,d.demand,actual.submitted,d.target)
    end
    @assert j == length(events)+1
    return B.digest(take!(io))
end

function reference(dir,cfg,live)
    events_sha256 = mktempdir() do tmp
        file = joinpath(tmp,"events.csv")
        save_events_to_csv(live.events,file)
        X.checksum(file)
    end
    io = IOBuffer()
    for fields in live.credits
        write(io,fields...)
    end
    meta = Dict{String,Any}(
        "attempts"=>count(d->d.id!=0,live.tape), "decisions"=>length(live.tape),
        "submissions"=>count(d->d.submitted>0,live.tape), "fills"=>length(live.credits),
        "cancellations"=>count(d->d.target!=0,live.tape), "events"=>length(live.events),
        "live"=>B.ownership(live.st), "highest_id"=>live.st.book.highest_id,
        "last_id"=>live.last_id, "opening_sha256"=>fingerprint(fixture(cfg,live,true)),
        "accepted_sha256"=>sequence(live.tape,live.events), "events_sha256"=>events_sha256,
        "credits_sha256"=>B.digest(take!(io)), "final_sha256"=>fingerprint(live.st),
        "terminal"=>R.report(live.accounts))
    X.save_toml(joinpath(dir,"metadata.toml"),meta)
    return meta
end

function validate(st,live,meta,n,integrated)
    events = st.sim["events"]
    @assert isequal(events,live.events) && n == length(live.credits)
    @assert L.pending_credits(st.book) == 0
    if integrated
        @assert R.accounts(st)==live.accounts
    else
        @assert st.book.ledger===nothing
    end
    accepted = sequence(live.tape,events)
    final = fingerprint(st)
    @assert accepted == meta["accepted_sha256"] && final == meta["final_sha256"]
    return (; attempts=meta["attempts"],decisions=length(live.tape),submissions=meta["submissions"],
        fills=n,cancellations=meta["cancellations"],events=length(events),live=length(st.book.live_sizes),
        highest_id=st.book.highest_id,accepted_sha256=accepted,events_sha256=meta["events_sha256"],
        final_sha256=final,settled=integrated ? n : 0)
end

function sample(dir,cfg,live,meta,block,pair,position,mode::Val{integrated}) where integrated
    id = (; block,pair,position,arm=integrated ? "integrated" : "control")
    st = fixture(cfg,live,integrated)
    @assert fingerprint(st) == meta["opening_sha256"]
    GC.gc()
    timed = @timed replay!(st,live.tape,mode)
    check = validate(st,live,meta,timed.value,integrated)
    S.record(dir,id,"exchange",timed)
    S.append_row(joinpath(dir,"checks.csv"),(;id...,check...))
    return nothing
end

function profile(dir,cfg,live,meta)
    # Keep compilation, fixture setup and verification outside each capture.
    Profile.init(n=3_000_000,delay=0.0005)
    Profile.clear()
    for _ in 1:4
        st = fixture(cfg,live,true)
        GC.gc()
        n = Profile.@profile replay!(st,live.tape,Val(true))
        validate(st,live,meta,n,true)
    end
    data,loc = Profile.retrieve()
    # Same leaf-first Julia 1.12 format as benchmark/profile.jl.
    frames = Dict{Tuple{String,String},Vector{Int}}()
    first_ip = 1
    samples = 0
    for i in eachindex(data)
        Profile.is_block_end(data,i) || continue
        if data[i-Profile.META_OFFSET_SLEEPSTATE] == 1
            samples += 1
            seen = Set{Tuple{String,String}}()
            for j in first_ip:(i-Profile.nmeta-2), f in loc[data[j]]
                f.from_c && continue
                key = (basename(String(f.file)),replace(String(f.func),','=>'_', '"'=>'_'))
                key in seen && continue
                row = get!(frames,key,zeros(Int,2))
                row[1] += isempty(seen)
                row[2] += 1
                push!(seen,key)
            end
        end
        first_ip = i+1
    end
    @assert samples > 0 && first_ip == length(data)+1
    S.append_row(joinpath(dir,"profile.csv"),(;passes=4,samples,delay_s=Profile.init()[2],
        buffer_full=Profile.is_buffer_full()))
    for ((file,func), (self,inclusive)) in sort!(collect(frames);by=p->-last(p)[2])
        S.append_row(joinpath(dir,"frames.csv"),(;file,func,self,inclusive))
    end
end

function main(case,dir,mode="timing")
    @assert case in ("D","Z") && mode in ("timing","profile")
    cfg = R.workload(case,mkdir(dir))
    live = R.capture(cfg)
    meta = reference(dir,cfg,live)
    for arm in (false,true)
        st = fixture(cfg,live,arm)
        trace = B.Fill[]
        n = replay!(st,live.tape,Val(arm),trace)
        @assert trace == live.credits
        validate(st,live,meta,n,arm)
    end
    if mode == "profile"
        sample(dir,cfg,live,meta,1,0,1,Val(true))
        profile(dir,cfg,live,meta)
    else
        for block in 1:2, pair in 0:6
            arms = iseven(block+pair) ? (true,false) : (false,true)
            for (position,arm) in enumerate(arms)
                sample(dir,cfg,live,meta,block,pair,position,Val(arm))
            end
        end
    end
    println(case," verified fixed-flow ",mode," for ",meta["attempts"]," attempts")
end

abspath(PROGRAM_FILE)==(@__FILE__) && main(ARGS...)
end
