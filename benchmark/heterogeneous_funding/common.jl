using LOBABMSimulator, Random, SHA, TOML
const L = LOBABMSimulator
const ROOT = realpath(dirname(Base.active_project()))
const SPEC = TOML.parsefile(joinpath(@__DIR__, "design.toml"))
const CHART = joinpath(ROOT, "src/agents/chartist.jl")
include(joinpath(ROOT, "benchmark/run.jl"))
const X = DesktopBaseline.Experiments
const row = DesktopBaseline.append_row

function environment(rule, digest)
    @assert VERSION == v"1.12.4" && Sys.WORD_SIZE == 64 && ENDIAN_BOM == 0x04030201
    @assert Threads.nthreads() == 1 && ENV["OPENBLAS_NUM_THREADS"] == "1"
    @assert realpath(pathof(L)) == joinpath(ROOT,"src/LOBABMSimulator.jl")
    @assert rule in SPEC["rules"] && X.checksum(CHART) == digest
    @assert (digest == SPEC["chartist_sha256"]) == (rule == "existing")
    for mode in ("small", "large")
        @assert X.checksum(joinpath(ROOT,SPEC[mode*"_template"])) == SPEC[mode*"_sha256"]
    end
end

function configuration(design, seed, policy)
    large = design == "F"
    spec = SPEC[large ? "large" : "small"]
    @assert seed in spec["seeds"] && policy in spec["policies"]
    if large
        cfg = DesktopBaseline.workload("F", "standard", "default", nothing)
        cfg["seed"] = seed
        @assert cfg["tick_size"] == 0 && !cfg["snapshots"] && !haskey(cfg,"scheduler")
    else
        cfg = TOML.parsefile(joinpath(ROOT,SPEC["small_template"]))
        d = only(x for x in spec["designs"] if x["id"] == design)
        cfg["tick_size"] = d["tick"]
        cfg["init_volume"] = d["volume"]
        cfg["scheduler"]["tie_break"] = d["tie"]
    end
    for g in cfg["groups"]
        policy == "mixed" && continue
        if policy == "individual"
            g["funding"] = policy
            g["money"],g["shares"] = spec["money"],spec["shares"]
        elseif !large
            g["funding"] = policy
            delete!(g,"money")
            delete!(g,"shares")
        end
    end
    @assert cfg["end_time"] == spec["slots"] && cfg["save_events"]
    @assert sum(g["count"] for g in cfg["groups"]) == (large ? 1590 : 20)
    cfg
end

digest(io::IOBuffer) = bytes2hex(sha256(take!(io)))
bits(v) = bytes2hex(sha256(reinterpret(UInt8,v)))
function tail!(io,rng)
    r = copy(rng)
    for _ in 1:12
        write(io,rand(r,UInt64))
    end
end
function continuation(streams)
    io = IOBuffer()
    for i in sort!(collect(keys(streams)))
        write(io,i)
        for rng in streams[i]
            tail!(io,rng)
        end
    end
    digest(io)
end

function holdings(st)
    b = st.book
    book, owners, accounts = IOBuffer(), IOBuffer(), IOBuffer()
    write(book,b.best_bid,b.best_ask,b.tick_size)
    live = 0
    for (bid,side) in ((true,b.bids),(false,b.asks))
        for p in sort!(collect(keys(side)); rev=bid), o in side[p]
            @assert o.is_bid==bid && p===o.price && get_size(o)>0
            @assert st.agents[o.agent].orders[o.id] === o
            write(book, Int(bid),p,o.id,o.agent,get_size(o))
            live+=1
        end
    end
    for (i,a) in st.agents
        write(owners,i,length(a.orders))
        for id in keys(a.orders)
            write(owners,id)
        end
        x=account_state(b,i)
        @assert isnothing(x) == isnothing(a.budget)
        println(accounts,i,' ',isnothing(x) ? "unrestricted" : join(Tuple(x)," "))
    end
    @assert pending_credits(b)==0 && live==length(b.live_sizes)
    (;live, book_hash=digest(book),owner_hash=digest(owners),account_hash=digest(accounts))
end

function scheduler(q,stop)
    io=IOBuffer()
    tail!(io,q.rng)
    tie_hash=digest(io)
    pending=length(q)
    while !isempty(q)
        m,key=first(q)
        @assert key[1]>stop && pop!(q)===m
        for k in sort!(collect(keys(m)))
            print(io,k,'=',repr(m[k]),'|')
        end
        println(io)
    end
    (; pending,processed=q.sequence-pending,tie_hash,queue_hash=digest(io))
end

function fingerprint(st,sim)
    stop=sim["current_time"]
    @assert stop==st.params["end_time"]==length(sim["mid_price"])
    ev=sim["events"]
    snapshots=IOBuffer()
    for snap in get(sim,"snapshots",())
        for part in (snap.ask_prices,snap.ask_volumes,snap.bid_prices,snap.bid_volumes), x in part
            write(snapshots,x)
        end
    end
    # The event struct is nine native 64-bit words, with the original Float64 price bits.
    @assert sizeof(Event{Int,Float64})==72
    ehash=bits(Vector{Event{Int,Float64}}(ev))
    (;stop,holdings(st)...,scheduler(st.messages,stop)...,
      last_id=sim["last_id"], highest=st.book.highest_id, events=length(ev),
      submissions=count(e->e.type in (0,1),ev),fills=count(e->e.type==4,ev),
      X=sum((e.size for e in ev if e.type==4);init=0),event_hash=ehash,
      mid_hash=bits(sim["mid_price"]),snapshot_hash=digest(snapshots))
end

function anchor(fp)
    @assert (fp.processed,fp.submissions,fp.fills,fp.X,fp.live,fp.last_id,fp.pending) ==
            (395807,253797,207643,582868,98,253898,4824)
    @assert fp.mid_hash=="f8f02889cf2648b9c40eb8d32d39faaabfd2841af33de4288cc1f40cfae46d54"
end
