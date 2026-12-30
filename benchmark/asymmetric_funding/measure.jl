# The ordinary failure is independent. No audit callbacks run. A second
# ordinary run through t-1 recovers the actual event and midpoint vectors
# otherwise lost on throw. It never supplies a later scientific outcome.
function confirm(d,r,a,io,dest)
    f=a.failure
    (; seed,BC,BS,horizon)=r.meta
    st=opening(d,seed,BC,BS,horizon).st
    err=try
        X.simulate(st)
        nothing
    catch err
        price_stop(err,f,seed) || rethrow()
        err
    end
    @assert err!==nothing
    endstate=D.final_holdings(st)
    @assert endstate==D.final_holdings(r.st)
    @assert st.messages.sequence==r.st.messages.sequence && O.tail(st.messages.rng)==O.tail(r.st.messages.rng)
    # One selected limit has been removed. Compare remaining payloads directly.
    q=deepcopy(r.st.messages)
    while !isempty(q)
        @assert isequal(first(q),first(st.messages))
        pop!(q); pop!(st.messages)
    end
    @assert isempty(st.messages)
    digest=hex(extend!(deepcopy(a.evidence),a.events))
    meta=(;f...,exception=string(typeof(err)),ordinary_match=1,closed=length(a.checkpoints),
         processed=a.processed,prefix_hash=digest,book_hash=endstate.book_hash)
    table(joinpath(dest,"stop.csv"),[meta])
    write(joinpath(dest,"error.txt"),sprint(showerror,err)*"\n")
    @assert f.time>1  # D's initial waiting times are strictly positive.
    prefix=opening(d,seed,BC,BS,f.time-1)
    sim=X.simulate(prefix.st)
    if f.time-1==length(a.checkpoints)*ACCOUNT_PERIOD && !isempty(a.checkpoints)
        compare_state(merge(last(a.checkpoints),(;mid_hash=O.digest(a.ac.midpoint[1:f.time-1]))),
                      D.state_hashes(prefix.st,sim))
    end
    sim
end

function compare_state(r,v)
    for k in keys(v)
        h=k==:clock ? :through : k
        @assert r[h]==v[k] (h,r[h],v[k])
    end
end

function measure(d,dest,seed,bc,bs,T,mode)
    ambient=O.tail(Random.default_rng())
    open(joinpath(dest,"timing.csv"),"w") do io
        row(io,:mode,:phase,:seconds,:bytes,:allocations,:gc_s,:compile_s)
        r=D.measure(io,:audit,:setup) do
            opening(d,seed,bc,bs,T)
        end
        save_opening(dest,r)
        st=r.st
        a=D.measure(io,:audit,:prepare) do
            Observer(ac=Accounts(st,bc,bs),id=101)
        end
        sim=D.measure(io,:audit,:trading) do
            audited!(a,st)
        end
        stopped=isnothing(sim)
        if stopped
            sim=D.measure(io,:ordinary,:confirm) do
                confirm(d,r,a,io,dest)
            end
        end
        checkpoints=D.measure(io,:audit,:verify) do
            reconcile(a,sim)
        end
        D.measure(io,:audit,:tables) do
            table(joinpath(dest,"prefix.csv"),checkpoints)
            write_details(a,st,dest)
        end
        ranks=readlines(joinpath(@__DIR__,"seeds.txt"))
        rank=findfirst(==(string(seed)),ranks)
        csv=rank==1 && T==72000 && !stopped
        exports=csv ? D.measure(()->D.export_hashes(r.cfg,sim),io,:audit,:export) : (;)
        needs=T==72000 ? rank in SPEC["validation"]["ordinary_short"] : rank==1
        if needs && !stopped
            sim=nothing
            GC.gc()
            clean=D.measure(io,:ordinary,:setup) do
                opening(d,seed,bc,bs,T)
            end
            @assert clean.meta==r.meta
            out=D.measure(io,:ordinary,:trading) do
                X.simulate(clean.st)
            end
            v=D.measure(io,:ordinary,:verify) do
                D.state_hashes(clean.st,out)
            end
            compare_state(last(checkpoints),v)
            files=csv ? D.measure(()->D.export_hashes(clean.cfg,out),io,:ordinary,:export) : (;)
            @assert exports==files
            table(joinpath(dest,"ordinary.csv"),[(;v...,files...)])
            csv && table(joinpath(dest,"exports.csv"),[exports])
        end
    end
    @assert ambient==O.tail(Random.default_rng())
end
