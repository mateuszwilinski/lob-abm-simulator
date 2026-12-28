# A guarded process handles a bounded set of fresh, independent states.
module PairedFunding
using LOBABMSimulator, Random, SHA, TOML
include("../funding_dynamics/Dynamics.jl")
const D = Dynamics
const O = D.OpeningStudy
const X = O.X
const L = LOBABMSimulator
include("starts.jl")

function fields(id)
    s, v, regime, method = String.(split(id, '-'))
    return parse(Int,s), parse(Int,v), regime, method
end

function record(path, data)
    open(path,"w") do io
        D.row(io,keys(data)...)
        D.row(io,values(data)...)
    end
end

function observe(st, B)
    D.Observer(ac=D.Accounts(st,B), funded=B!==nothing, id=st.params["first_id"])
end

# Reuse IIa reconciliation, including its order-level sizing, owner and credit
# checks. Neither the decision tape nor the standard exports are needed later.
function trajectory(d,id,identity,mode,io,dest,exported)
    seed,volume,regime,method = fields(id)
    ambient = O.tail(Random.default_rng())
    input = D.measure(io,mode,:setup) do
        opening(d,seed,volume,regime,method)
    end
    @assert input.identity == identity
    st = input.state
    a = D.measure(io,mode,:prepare) do
        mode == :ordinary ? nothing : observe(st,D.PILOT_B[regime])
    end
    sim = D.measure(io,mode,:trading) do
        isnothing(a) ? X.simulate(st) : D.audited!(a,st)
    end
    @assert ambient == O.tail(Random.default_rng())
    h,extra = D.measure(io,mode,:verify) do
        isnothing(a) || D.reconcile!(a,st,sim)
        state = D.state_hashes(st,sim,isnothing(a) ? nothing : a.due)
        state, isnothing(a) ? (;) : D.flow_checks(a,state)
    end
    if !isnothing(a)
        D.measure(io,mode,:tables) do
            D.write_accounts(a.ac,dest)
            D.write_flow(a.flows,st,dest,nothing)
            data = merge((;run_id=id,seed,volume,regime,method), h, extra)
            record(joinpath(dest,"metrics.csv"),data)
        end
    end
    files = if exported
        D.measure(io,mode,:export) do
            D.export_hashes(input.cfg,sim)
        end
    else
        (;)
    end
    return merge((;identity), h, files), extra
end

function runpath(root,d,dest,id,identity,check,pilot)
    if pilot
        # Independently execute the original harness with all original guards.
        pilotpath = joinpath(dest,"IIa")
        identity = D.build(joinpath(root,"design"),fields(id)...).identity
        D.pair(root,id,pilotpath,identity)
        GC.gc()
    end
    open(joinpath(dest,"timing.csv"),"w") do io
        D.row(io,:mode,:phase,:seconds,:bytes,:allocations,:gc_s,:compile_s)
        reference = nothing
        if check
            reference = first(trajectory(d,id,identity,:ordinary,io,dest,true))
            GC.gc()
        end
        h,extra = trajectory(d,id,identity,:audit,io,dest,check)
        if check
            @assert reference == h
            open(joinpath(dest,"comparison.csv"),"w") do results
                D.row(results,:field,:ordinary,:audit)
                for k in keys(h)
                    D.row(results,k,reference[k],h[k])
                end
            end
        end
        if pilot
            old = TOML.parsefile(joinpath(dest,"IIa","run_meta.toml"))
            @assert old == Dict(string(k)=>v for (k,v) in pairs(merge(h,extra)))
            for file in ("accounts","owner","market","flow","examples")
                name = file*".csv"
                @assert X.checksum(joinpath(dest,name)) == X.checksum(joinpath(dest,"IIa",name))
            end
            if id == "17-1000-five-natural"
                natural = opening(d,fields(id)...)
                common = opening(d,17,1000,"five","common")
                @assert count(natural.plan.owners .!= common.plan.owners)==34
                @assert natural.frozen[786].sampled==99 && natural.frozen[786].owner==664
            end
        end
    end
end

function launch(root,stage,args...)
    d = D.verify_design(joinpath(root,"design"))
    for item in args
        dir,id,identity,kind = String.(split(item,','))
        println(dir); flush(stdout)
        dest = joinpath(stage,dir)
        @assert !ispath(dest)
        mkpath(dest)
        if kind=="start"
            seed,v = parse.(Int,split(id,'-'))
            write_manifest(dest,d,seed,v)
        else
            @assert kind in ("pair","audit","pilot")
            runpath(root,d,dest,id,identity,kind!="audit",kind=="pilot")
        end
        GC.gc()
    end
end
end

if abspath(PROGRAM_FILE)==@__FILE__
    PairedFunding.launch(ARGS...)
end
