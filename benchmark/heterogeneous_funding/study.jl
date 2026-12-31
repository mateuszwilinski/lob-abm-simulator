module Study
include("common.jl")
include("ledger.jl")
include("observe.jl")

function result!(dest, file, fields)
    row(joinpath(dest,file*".csv"), fields)
end

function save_timing(dest,run,mode,phase,measurement,repeat)
    m=measurement
    result!(dest,"timing",(;run,mode,phase,repeat,seconds=m.time,bytes=m.bytes,
        allocations=Base.gc_alloc_count(m.gcstats),gc_s=m.gctime,compile_s=m.compile_time))
    m.value
end

function opening(dest,run,cfg,seed,proposals,st)
    h=holdings(st)
    orders=sort!([o for a in values(st.agents) for o in values(a.orders)];by=o->o.id)
    @assert length(proposals)==length(orders)==h.live==cfg["init_volume"]
    repairs=reassigned=0
    for (j,o) in enumerate(orders)
        owner,raw=proposals[j]
        @assert j==o.id && o.is_bid==(raw<cfg["fundamental_price"])
        repairs+=o.price!=L.round_to_tick(raw,st.book.tick_size)
        reassigned+=owner!=o.agent
        result!(dest,"opening",(;run,id=j,sampled=owner,raw,owner=o.agent,price=o.price,
                               buy=Int(o.is_bid),quantity=get_size(o)))
    end
    s=L.scheduler_settings(get(cfg,"scheduler",Dict()),seed)
    io=IOBuffer()
    for (id,a) in st.agents
        println(io,id,' ',nameof(typeof(a)))
    end
    paths=st.params["fundamental_dynamics"]
    @assert findall(!iszero,diff(paths)).+1 == [length(paths)÷4*i for i in 1:3]
    result!(dest,"start",(;run,h...,repairs,reassigned,traders=digest(io),fundamental=bits(paths),
        tie=s.tie_break,tie_seed=s.tie_seed,ranks=join((s.agent_priority[k] for k in sort!(collect(keys(s.agent_priority)))),'|')))
    h
end

function intervals(dest,id,cfg,a,stop)
    ends,regions=windows(cfg)
    for (interval,blocks) in regions
        lo=first(blocks)==1 ? 1 : ends[first(blocks)-1]+1
        hi=ends[last(blocks)]
        complete=hi<=stop
        status=complete ? "complete" : "price-stopped"
        data=complete ? ntuple(i->count(==(i),view(a.quotes,lo:hi)),4) : ("","","","")
        result!(dest,"runs",(;id...,interval,status,stop_slot=stop,slots=complete ? hi-lo+1 : "",
            NamedTuple{Tuple(Symbol.(QUOTES))}(data)...))
        complete || continue
        for (i,g) in enumerate(cfg["groups"])
            group=g["label"]
            v=map(k->sum(a.groups[i,j][k] for j in blocks),COUNT_FIELDS)
            result!(dest,"groups",(;id.run,interval,group,family=first(split(group,'(')),
                funding=get(g,"funding","unrestricted"),owners=g["count"],NamedTuple{COUNT_FIELDS}(v)...))
        end
    end
    for ((block,i,s,l,b,f),v) in sort!(collect(a.charts);by=first)
        ends[block]<=stop || continue
        n,Q,A,executed,submitted,suppressed,zero_fill=v
        result!(dest,"chart",(;id.run,block,group=cfg["groups"][i]["label"],sides=QUOTES[s],
            missing=LAGS[l],buy=Int(b),flip=Int(f),n,Q,A,X=executed,submitted,suppressed,zero_fill))
    end
    for ((block,i,b,m,z,c),n) in sort!(collect(a.constraints);by=first)
        ends[block]<=stop || continue
        result!(dest,"constraints",(;id.run,block,group=cfg["groups"][i]["label"],
            buy=Int(b),market=Int(m),suppressed=Int(z),covered=Int(c),n))
    end
end

function ordinary(cfg,capture)
    st=X.setup(cfg)
    s=Ref{Any}()
    r=capture ? L._run_simulation(st.agents,st.book,st.messages,st.params,nothing;
        capture=x->s[]=x) : X.simulate(st)
    fingerprint(st,r),capture ? continuation(s[]) : ""
end

function audit(a)
    st=a.state
    L._run_simulation(st.agents,st.book,st.messages,st.params,
        (x...)->processed!(a,x...),(x...)->select!(a,x...);
        capture=x->a.streams=x,inputs=(x...)->mark!(a,x...))
end

function price_stop(err,bad,seed)
    bad===nothing && return false
    (;time,owner,raw,tick,price)=bad
    reason=raw<=0 ? "Limit price must be finite and positive, got $raw" :
           "Rounded price must be finite and positive, got $price for $raw at tick $tick"
    err isa ArgumentError && err.msg=="$reason (seed=$seed, time=$time, owner=$owner, raw=$raw, tick=$tick)"
end

function measure(dest,id,cfg,repeat;stop=cfg["end_time"])
    run=id.run
    mkpath(dest)
    tm(mode,phase,m)=save_timing(dest,run,mode,phase,m,repeat)
    proposals=Tuple{Int,Float64}[]
    st=tm("audit","setup",@timed X.setup(cfg; inputs=(_,owner,_,j,_,marks)->
        push!(proposals,(owner,only(marks)))))
    st.params["end_time"]=stop
    start=opening(dest,run,cfg,id.seed,proposals,st)
    trace=joinpath(dest,"trace.bin")
    small=id.design=="F" ? nothing : open(joinpath(dest,"actions.csv"),"w")
    small===nothing || println(small,"ordinal,time,owner,action,sequence,eligible,choice,added,depth,last_id,highest_id,events,bid,ask,event_hash,flip")
    a=Audit(state=st,cfg=cfg,experimental=id.rule=="experimental",trace=open(trace,"w"),small=small)
    sim=try
        tm("audit","simulation",@timed audit(a))
    catch err
        if price_stop(err,a.bad,id.seed)
            return (;bad=a.bad,err)
        end
        rethrow()
    finally
        close(a.trace)
        small===nothing || close(small)
    end
    advance!(a,stop+1)
    @assert isequal(view(a.mid,1:stop),sim["mid_price"])
    ledger=tm("audit","final",@timed finish!(a.ledger,st,sim))
    fp=fingerprint(st,sim)
    @assert fp.processed==a.counter && a.enqueued==fp.processed+fp.pending
    @assert a.cutoff>stop || fp.pending==a.cutoff==0
    @assert ledger.opening_hash==start.account_hash
    for k in (:events,:event_hash,:book_hash,:account_hash)
        @assert fp[k]==ledger[k]
    end
    @assert filesize(trace)==136*fp.processed
    model=continuation(a.streams)
    for (block,input) in enumerate(a.clocks)
        result!(dest,"clocks",(;run,block,through=a.ends[block],input))
    end
    inputs=copy(a.clocks)
    stop in a.ends || push!(inputs,input_digest(a,stop))
    result!(dest,"fingerprints",(;run,fp...,model,input=bytes2hex(sha256(join(inputs))),trace=X.checksum(trace),
        a.peak,a.cutoff,a.enqueued,ledger.funded_claims,ledger.unrestricted_updates,ledger.cross_cash,
        ledger.cross_shares,ledger.cross_fills,ledger.owner_checks))
    intervals(dest,id,cfg,a,stop)
    isnothing(a.first_flip) || result!(dest,"flips",(;run,a.first_flip...))
    if id.seed==17
        run=="F-17-unrestricted-existing" && anchor(fp)
        a=sim=st=nothing
        GC.gc()
        for mode in ("ordinary","capture")
            other=tm(mode,"setup",@timed X.setup(cfg))
            @assert holdings(other)==start
            other.params["end_time"]=stop
            s=Ref{Any}()
            r=tm(mode,"simulation",@timed (mode=="ordinary" ? X.simulate(other) :
                L._run_simulation(other.agents,other.book,other.messages,other.params,nothing;
                    capture=x->s[]=x)))
            copyfp=fingerprint(other,r)
            @assert fp==copyfp
            tail=mode=="ordinary" ? "" : continuation(s[])
            @assert mode=="ordinary" || model==tail
            result!(dest,"validation",(;run,mode,copyfp...,model=tail))
            r=other=nothing
            GC.gc()
        end
    end
    println(run," ",repeat," stop=",stop," ",(fp.processed,fp.submissions,fp.fills,fp.X))
    nothing
end

function main(args)
    rule,hash,root=args[1:3]
    environment(rule,hash)
    for name in args[4:end]
        design,s,policy=String.(split(name,'-'))
        run=name*"-"*rule
        seed=parse(Int,s)
        id=(;run,design,seed,policy,rule)
        dest=joinpath(root,run)
        mkdir(dest)
        cfg=configuration(design,seed,policy)
        open(io->TOML.print(io,cfg;sorted=true),joinpath(dest,"config.toml"),"w")
        if design=="F" && seed==17
            mktempdir(root) do tmp
                warm=measure(tmp,id,cfg,"warm")
                warm===nothing || println("Warm-up stopped: ",warm.err)
                cp(joinpath(tmp,"timing.csv"),joinpath(dest,"warm.csv"))
            end
        end
        res=measure(dest,id,cfg,"planned")
        if res!==nothing
            @assert res.bad.time>1
            err=try
                ordinary(cfg,false)
                error("Ordinary path did not fail")
            catch x
                x
            end
            @assert err isa ArgumentError && err.msg==res.err.msg
            println("Confirmed ",err)
            mktempdir(root) do tmp
                mv(dest,joinpath(tmp,"partial"))
                mkdir(dest)
                cp(joinpath(tmp,"partial","config.toml"),joinpath(dest,"config.toml"))
                result!(dest,"failure",(;run,res.bad...,reason=replace(err.msg,','=>'|')))
                @assert isnothing(measure(dest,id,cfg,"planned";stop=res.bad.time-1))
            end
        end
        flush(stdout)
        GC.gc()
    end
end
end
if abspath(PROGRAM_FILE)==@__FILE__
    Study.main(ARGS)
end
