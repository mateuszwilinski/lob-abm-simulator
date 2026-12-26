struct Historical end
struct FreshScratch{C}
    ctx::C
end
cashof(::Historical,r) = Budget(r.shares,r.cash)

struct Trial{M}
    cash::M
    shares::Int
    buy::Bool
    demand::Int
    book::Book{Float64}
    limit::Union{Nothing,Float64}
end
trial(ctx,r,b) = Trial(cashof(ctx,r),r.shares,r.buy,r.demand,b,r.limit)
evaluate(c::FreshScratch,x::Trial,scratch) = evaluate(c.ctx,x,L.FundingScratch())
evaluate(::Historical,x::Trial,scratch) =
    L.available_budget(x.cash,x.buy,x.book,x.demand,something(x.limit,Inf))
evaluate(ctx,x::Trial,scratch) =
    L.affordable_size(ctx,x.cash,x.shares,x.buy,x.demand,x.book,x.limit,scratch)
evaluate(::Nothing,x::Prefix,scratch) = first(prefix(x))

# Prepared inputs and output storage are kept outside the timer. Verify every
# quantity after each batch, including distinct results of old/float controls.
function run_batch!(out,ctx,tests,scratch)
    for i in eachindex(out)
        t = @inbounds tests[mod1(i,length(tests))]
        @inbounds out[i]=evaluate(ctx,t,scratch)
    end
end

function prepare_job(label,ctx,tests,expected,reps)
    scratch = L.FundingScratch()
    baseline = repeat(expected,reps)
    out = similar(baseline)
    return (; label,ctx,tests,scratch,baseline,out,sha=B.digest(reinterpret(UInt8,expected)))
end

function timed!(io,name,job,block,batch)
    (;label,ctx,tests,scratch,baseline,out,sha)=job
    t=@timed run_batch!(out,ctx,tests,scratch)
    @assert out==baseline (name,label,findfirst(out.!=baseline))
    println(io,join((name,label,block,batch,length(out),t.time,t.bytes,
        Base.gc_alloc_count(t.gcstats),t.gctime,t.compile_time,sha),','))
end

function batches(dir,name,jobs,mode)
    file=joinpath(dir,"raw.csv")
    open(file,"a") do io
        filesize(file)==0 && println(io,"case,variant,block,batch,calls,seconds,bytes,allocations,gc_s,compile_s,checksum")
        for block in 1:2, batch in 0:(mode=="smoke" ? 1 : 11)
            for job in (iseven(block+batch) ? jobs : reverse(jobs))
                timed!(io,name,job,block,batch)
            end
        end
    end
end

function variants(ctx,tick)
    return (("exact",ctx),("float",control(:float,ctx,tick)),
            ("checked",control(:checked,ctx,tick)),("wide",control(:wide,ctx,tick)),
            ("legacy",Historical()))
end

function prefix_job(label,ctx,attempts)
    prepared=[prepare(ctx,x.r) for x in attempts]
    expected=Int[label=="float" ? x.fp : x.actual for x in attempts]
    @assert all(first(prefix(t))==n for (t,n) in zip(prepared,expected))
    prepare_job(label,nothing,prepared,expected,1)
end

function book_job(label,ctx,requests,books,expected,reps)
    data=[trial(ctx,r,b) for (r,b) in zip(requests,books)]
    checks=Int[evaluate(ctx,t,nothing) for t in data]
    expected===nothing || (@assert checks==expected (label,checks,expected))
    return prepare_job(label,ctx,data,checks,reps)
end

function run_mix(dir,ctx,attempts,strata,copies,mode)
    tick=first(values(copies)).tick_size
    # Matched and full replay are identical if both results and visits agree.
    for (subset,rows) in (("full",attempts),("matched",filter(x->x.matched,attempts)))
        subset=="matched" && length(rows)==length(attempts) && continue
        jobs=[prefix_job(label,c,rows) for (label,c) in variants(ctx,tick) if label in ("exact","float","wide")]
        batches(dir,"prefix-"*subset,jobs,mode)
    end
    for name in sort!(collect(keys(strata)))
        ids=filter(i->haskey(copies,i),strata[name])
        for i in ids
            x=attempts[i]
            S.append_row(joinpath(dir,"sample.csv"),(; group=name,weight=length(strata[name]),
                i,x.id,x.r.cash,x.r.shares,x.r.demand,x.r.levels,x.w.lots,visited=x.w.levels,
                x.w.scan,x.w.keys,x.actual,x.original,x.fp,x.matched,x.wide))
        end
        for (subset,group) in (("full",ids),("matched",filter(i->attempts[i].matched,ids)))
            subset=="matched" && length(ids)==length(group) && continue
            isempty(group) && continue
            requests=Request[attempts[i].r for i in group]
            books=[copies[i] for i in group]
            n=endswith(name,"scan") ? 100 : 4000
            reps=cld(mode=="smoke" ? 24 : n,length(group))
            jobs=map(variants(ctx,tick)) do (label,c)
                expected=Int[label=="legacy" ? attempts[i].original :
                    label in ("float","checked") ? attempts[i].fp : attempts[i].actual for i in group]
                book_job(label,c,requests,books,expected,reps)
            end
            batches(dir,subset*"-"*name,jobs,mode)
        end
    end
end

function fixture(tick,levels,lotcount,firstprice=100.0)
    b=Book("ABC",tick)
    agents=Dict{Int,Agent}(i=>Trader(i,Dict{Int,LimitOrder}()) for i in 1:2)
    id=0
    for i in reverse(1:levels), j in 1:lotcount
        id+=1
        price=i==1 ? firstprice : firstprice+i-1
        seed_order!(b,LimitOrder(b,price,3,false,id,mod1(j,2)),agents)
    end
    return b
end

function synthetic_trial(dir,mode,name,ctx,book,r)
    expected=oracle(r,book.tick_size>0)
    qty,n=prefix(prepare(ctx,r))
    @assert qty==expected
    w=work(r,qty,n)
    # Include the first scratch growth separately from warmed reuse.
    trialdata=trial(ctx,r,book)
    scratch=L.FundingScratch()
    @assert evaluate(ctx,trialdata,scratch)==expected
    growth=@timed evaluate(ctx,trialdata,L.FundingScratch())
    @assert growth.value==expected
    io=joinpath(dir,"inference.txt")
    if name in ("best16","binary16","deep16","exceptional")
        open(io,"a") do f
            args=(ctx,trialdata.cash,r.shares,r.buy,r.demand,book,r.limit,scratch)
            sig=Tuple{map(typeof,args)...}
            code,ret=only(code_typed(L.affordable_size,sig;optimize=false))
            println(f,name," ",sig," -> ",ret)
            for (slot,T) in zip(code.slotnames,code.slottypes)
                isconcretetype(T) || println(f,"  ",slot," :: ",T)
            end
            @assert ret==Int
        end
    end
    reps=mode=="smoke" ? 48 : name=="exceptional" ? 300 : w.scan ? max(40,div(4000,r.levels)) : 8000
    jobs=map(variants(ctx,book.tick_size)) do (label,c)
        # Repeated input lives in an array read by the same batch kernel.
        book_job(label,c,[r],[book],label=="legacy" ? nothing : [expected],reps)
    end
    S.append_row(joinpath(dir,"fixtures.csv"),(;name,tick=book.tick_size,nprices=r.levels,
        demand=r.demand,expected,historical=jobs[end].baseline[1],w...,wide=any(l->L.iswide(L.unit_price(ctx,l[1])),r.lots),
        scratch_length=length(scratch.prices),growth_bytes=growth.bytes,
        empty_scratch_bytes=Base.summarysize(L.FundingScratch()),used_scratch_bytes=Base.summarysize(scratch)))
    # Charge both scratch creation and growth on a second series of deep calls.
    if w.scan
        fresh = book_job("fresh",ctx,[r],[book],[expected],reps)
        jobs = (jobs...,merge(fresh,(ctx=FreshScratch(ctx),)))
    end
    batches(dir,name,jobs,mode)
end

function synthetic(dir,mode)
    for tick in (0.01,0.0)
        ctx=L.money_context(tick,[500000.0])
        function test(name,b,cash,demand,limit=nothing;buy=true)
            r=request(b,cash,3,buy,demand,limit)
            synthetic_trial(dir,mode,name,ctx,b,r)
        end
        if tick==0.0
            test("binary16",fixture(tick,16,1),500.,2,102.)
            test("exceptional",fixture(tick,1,1,0x1p-90),0x1p-89,3)
            continue
        end
        test("empty",fixture(tick,0,1),500.,5,99.)
        test("nocross",fixture(tick,16,1),500.,5,99.)
        test("sale",fixture(tick,16,1),500.,7,99.;buy=false)
        test("binding",fixture(tick,16,1),99.,5)
        test("fifo",fixture(tick,16,4),5000.,10)
        test("thin",fixture(tick,16,1),500000.,100)
        for depth in (1,16,64,256)
            b=fixture(tick,depth,1)
            test("best$depth",b,500.,2,102.)
            test("deep$depth",b,5000.,10)
        end
    end
end
