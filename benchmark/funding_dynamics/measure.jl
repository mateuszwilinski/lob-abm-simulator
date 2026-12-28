function measure(f,io,mode,phase)
    m=@timed f()
    row(io,mode,phase,m.time,m.bytes,Base.gc_alloc_count(m.gcstats),m.gctime,m.compile_time)
    flush(io)
    m.value
end

function export_hashes(cfg,sim)
    mktempdir() do dir
        X.export_csv(cfg,sim,dir)
        names=X.csv_names(cfg)
        files=map(k->joinpath(dir,names[k]),("mid","events"))
        (;mid_csv=X.checksum(files[1]),event_csv=X.checksum(files[2]),
          mid_bytes=filesize(files[1]),event_bytes=filesize(files[2]))
    end
end

function flow_checks(a,h)
    f = a.flows
    counts=NamedTuple{FLOW}(reduce((x,y)->map(+,x,y),values(f.cells)))
    sources=sum(a.ordinal[:,1:2])
    followers=counts.attempts-sources
    @assert counts.sends==followers+h.pending_followers
    @assert counts.attempts+sum(a.ordinal[:,3])+counts.fills==h.processed==a.processed
    @assert a.enqueued==h.queued+h.processed
    (;a.peak,a.processed,a.enqueued,a.contested,a.cutoff,sources,followers,
      counts.attempts,counts.fills,counts.financial,counts.sends,counts.submitted,
      a.ac.full_checks,a.ac.touched_checks,a.ac.owner_checks,
      source_hash=source_hash(a,h.clock),model_hash=model_hash(a.stream),
      sign_hash=O.digest(Int8[r[5]==1 ? -1 : 1 for r in f.tape if r[15]>0]),
      trace_hash=O.digest(f.tape))
end

function one(root,runid,mode,io,dest,identity,trace)
    seed,v,regime,method=split(runid,'-')
    B=PILOT_B[regime]
    ambient=O.tail(Random.default_rng())
    input=measure(io,mode,:setup) do
        build(joinpath(root,"design"),parse(Int,seed),parse(Int,v),regime,method)
    end
    @assert identity==input.identity
    st=input.state
    a = measure(io,mode,:prepare) do
        mode==:ordinary ? nothing : Observer(ac=Accounts(st,B),funded=B!==nothing,id=st.params["first_id"])
    end
    sim=measure(io,mode,:trading) do
        isnothing(a) ? X.simulate(st) : audited!(a,st)
    end
    @assert O.tail(Random.default_rng())==ambient
    h,extra=measure(io,mode,:verify) do
        isnothing(a) || reconcile!(a,st,sim)
        state=state_hashes(st,sim,isnothing(a) ? nothing : a.due)
        state, isnothing(a) ? (;) : flow_checks(a,state)
    end
    files=measure(io,mode,:export) do
        export_hashes(input.cfg,sim)
    end
    if !isnothing(a)
        measure(io,mode,:tables) do
            write_accounts(a.ac,dest)
            write_flow(a.flows,st,dest,trace)
        end
    end
    (;identity=input.identity,h...,files...),extra
end

function pair(root,id,dest,identity; reverse=false,trace=nothing)
    mkpath(dest)
    snapshots=Dict{Symbol,NamedTuple}()
    extra=(;)
    open(joinpath(dest,"timing.csv"),"w") do io
        row(io,:mode,:phase,:seconds,:bytes,:allocations,:gc_s,:compile_s)
        for mode in (reverse ? (:audit,:ordinary) : (:ordinary,:audit))
            GC.gc()
            println(id," ",mode); flush(stdout)
            h,info=one(root,id,mode,io,dest,identity,trace)
            snapshots[mode]=h
            if mode==:audit
                extra=info
            end
        end
    end
    h=snapshots[:ordinary]
    open(joinpath(dest,"comparison.csv"),"w") do io
        row(io,:field,:ordinary,:audit)
        for key in keys(h)
            row(io,key,h[key],snapshots[:audit][key])
        end
    end
    @assert snapshots[:audit]==h
    X.save_toml(joinpath(dest,"run_meta.toml"),Dict(string(k)=>v for (k,v) in pairs(merge(h,extra))))
    return nothing
end
