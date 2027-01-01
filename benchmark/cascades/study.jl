module CascadeStudy
include("trace.jl")

function inputs(dest,seed,B)
    @assert (VERSION,Sys.WORD_SIZE,ENDIAN_BOM)==(v"1.12.4",64,0x04030201)
    @assert Threads.nthreads()==1 && ENV["OPENBLAS_NUM_THREADS"]=="1"
    @assert realpath(pathof(L))==joinpath(ROOT,"src","LOBABMSimulator.jl")
    @assert seed in DESIGN["seeds"] && B in DESIGN["shares"]
    @assert DesktopBaseline.GRAPH_SEED==DESIGN["graph_seed"]
    graph = DesktopBaseline.graph_input(DESIGN["workload"],dest)
    @assert graph.edges==4000 && graph.hash==DESIGN["graph_sha256"]
    cfg = DesktopBaseline.workload("D","standard","default",graph)
    cfg["seed"] = seed
    g = only(cfg["groups"])
    g["money"],g["shares"] = Float64(DESIGN["cash_per_share"]*B),B
    @assert g["count"]==1000 && X.group_funding(g)=="individual"
    @assert cfg["tick_size"]==0.01 && cfg["end_time"]==DESIGN["slots"]
    @assert cfg["init_volume"]==100 && cfg["fundamental_price"]==100
    @assert cfg["save_events"] && !cfg["snapshots"] && !haskey(cfg,"scheduler")
    @assert isempty(cfg["quarter_prices"]) && cfg["initial_time"]==1
    open(joinpath(dest,"config.toml"),"w") do io
        TOML.print(io,merge(cfg,Dict("net"=>"network.csv"));sorted=true)
    end
    cfg
end

function metric(dest,mode,phase,m)
    row(joinpath(dest,"timing.csv"),(;mode,phase,seconds=m.time,bytes=m.bytes,
        allocations=Base.gc_alloc_count(m.gcstats),gc_s=m.gctime,compile_s=m.compile_time))
    m.value
end

function printstate(st,sim)
    # The earlier control serializer drains its argument. Only give it a copy.
    q=st.messages
    stop=sim["current_time"]
    io=IOBuffer()
    for e in stored(q)
        write(io,e.sequence,e.key...)
    end
    first_pending=isempty(q) ? 0 : first(q).second[1]
    fp=fingerprint(merge(st,(messages=deepcopy(q),)),sim)
    @assert length(q)==fp.pending && (first_pending==0 || first_pending>stop)
    (;fp...,occurrence_hash=digest(io),first_pending)
end

function measure(dest,cfg,mode)
    st=metric(dest,mode,"setup",@timed X.setup(cfg))
    @assert st.edges==4000 && isempty(st.messages)
    start=holdings(st)
    raw=joinpath(dest,"raw")
    if mode=="trace"
        return with_files(raw) do files
            opening(files.opening,st.book)
            a=Trace(;st,files)
            sim=metric(dest,mode,"simulation",@timed simulate_trace!(a))
            ledger=metric(dest,mode,"reconcile",@timed reconcile!(a,sim))
            fp=printstate(st,sim)
            @assert ledger.event_hash==fp.event_hash && ledger.book_hash==fp.book_hash
            @assert ledger.account_hash==fp.account_hash && ledger.opening_hash==start.account_hash
            @assert ledger.funded_claims==fp.fills && ledger.unrestricted_updates==0
            row(joinpath(dest,"ledger.csv"),(;a.peak,ledger...))
            save(dest,mode,start,fp,continuation(a.model))
        end
    end
    model=Ref{Dict{Int,NamedTuple}}()
    sim = if mode=="ordinary"
        metric(dest,mode,"simulation",@timed X.simulate(st))
    else
        metric(dest,mode,"simulation",@timed L._run_simulation(st.agents,st.book,st.messages,
              st.params,nothing;capture=x->model[]=x))
    end
    fp=printstate(st,sim)
    save(dest,mode,start,fp,mode=="ordinary" ? "unobserved" : continuation(model[]))
end

function save(dest,mode,start,fp,model_hash)
    row(joinpath(dest,"fingerprints.csv"),(;mode,initial_book=start.book_hash,
        initial_accounts=start.account_hash,initial_owners=start.owner_hash,fp...,model_hash))
    println(mode," ",fp.processed," activations, ",fp.pending," pending, ",fp.mid_hash)
    flush(stdout)
end

function main(dest,seed,B,mode)
    @assert mode in ("ordinary","trace")
    mkdir(dest)
    cfg=inputs(dest,seed,B)
    modes=mode=="ordinary" ? ("ordinary","capture") : ("trace",)
    mktempdir() do tmp
        for m in modes
            measure(tmp,merge(cfg,Dict("end_time"=>2400)),m)
        end
        cp(joinpath(tmp,"timing.csv"),joinpath(dest,"warm.csv"))
    end
    for m in modes
        GC.gc()
        measure(dest,cfg,m)
    end
    if mode=="trace"
        cp(cfg["net"],joinpath(dest,"raw","network.csv"))
    end
end
main(abspath(ARGS[1]),parse(Int,ARGS[2]),parse(Int,ARGS[3]),ARGS[4])
end
