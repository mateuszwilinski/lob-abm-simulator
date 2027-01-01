module CascadeFixtures
using Test
include("trace.jl")

const DEST = abspath(ARGS[1])
mkdir(DEST)
function toy(name,n,links,starts;seed=17,stop=8,tie="fifo",tie_seed=42,opening=[],
             funds=Dict(),sizes=Dict(),sigmas=Dict(),spreads=Dict(),delays=Dict(),
             tick=0.01,limit=500)
    agents = Dict{Int,Agent}()
    for i in 1:n
        agents[i]=NetTrader(i,get(delays,i,1e-6),1e9,1e9,1e9,get(sigmas,i,0.),
                          get(sizes,i,1),get(spreads,i,0.),get(funds,i,nothing))
    end
    for (i,j,w) in links
        push!(agents[i].neighbors,(j,w))
        push!(agents[j].neighbors,(i,w))
    end
    book = Book("ABC",tick;id_policy=:increasing)
    adopt_book!(book,agents)
    for (id,(owner,buy,p,q)) in enumerate(opening)
        seed_order!(book,LimitOrder(book,p,q,buy,id,owner),agents)
    end
    messages = EventCalendar()
    for (t,i,k) in starts
        msg=Dict{String,Any}("action"=>k,"recipient"=>i,"book"=>"ABC",
            "activation_time"=>t,"activation_priority"=>1)
        k!=CANCEL && (msg["info"]=nothing)
        push!(messages,msg)
    end
    params = Dict{Any,Any}("initial_time"=>1,"end_time"=>stop,"first_id"=>length(opening),
        "fundamental_dynamics"=>fill(100.,stop),"save_events"=>true,"snapshots"=>false,"seed"=>seed,
        "scheduler"=>Dict("tie_break"=>tie,"tie_seed"=>tie_seed))
    st=(;agents,book,messages,params)
    with_files(joinpath(DEST,name)) do files
        CascadeFixtures.opening(files.opening,book)
        a=Trace(;st,files,small=true,cap=limit)
        sim=simulate_trace!(a)
        reconcile!(a,sim)
        (;st,sim,a.attempts,a.edges,a.dispatch,a.model,tie_rng=copy(messages.rng))
    end
end

if length(ARGS)==2 && ARGS[2]=="one"
    @testset "Two generations and a pending contact" begin
        f=toy("chain-short",3,[(1,2,1.),(2,3,1.)],[(17999,1,LIMIT)];stop=18000)
        @test [e.delivered for e in f.edges]==[true,false]
        @test last(f.edges).due==18001
        @test length(f.attempts)==2
    end
else
    @assert length(ARGS)==1
    @testset "NetTrader propagation" begin
        include("routes.jl")
        include("admission.jl")
    end
end
end
