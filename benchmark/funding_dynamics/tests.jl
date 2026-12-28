# Loaded only by the standalone fixture job in the study module.
include("accounts_tests.jl")

@testset "Depth first, then finances, then immediate execution" begin
    s,_ = account_fixture(10)
    b = s.book
    f = Match[]
    plan(c,shares,buy,q,limit=0; funded=true) = capacity!(f,b,funded,c,shares,buy,q,limit)
    for c in (0,100000)
        p = plan(c,4,true,5)
        @test values(p) == (5,0,0,0,0,0,0)
        @test classify(p,true) == (:suppressed,:depth_only)
    end
    @test values(plan(-1,-1,true,5;funded=false)) == (5,5,5,0,0,5,0)
    @test values(plan(0,5,false,5)) == (5,5,5,0,0,5,0)
    p = plan(0,1,false,5)
    @test values(p) == (5,5,1,0,0,1,0)
    @test classify(p,false) == (:reduced,:inventory_only)
    @test values(plan(9999,0,true,2,10000)) == (2,2,0,0,0,0,0)
    for (i,p) in enumerate((101.,100.,100.))
        seed_order!(b,LimitOrder(b,p,1,false,i,i==2 ? 1 : 2),s.agents)
    end
    p = plan(10000,0,true,5)
    @test values(p) == (5,3,1,1,0,0,3)
    @test classify(p,true) == (:reduced,:mixed)
    @test only(f) == Match(2,1,10000,1,0)
    @test values(plan(30100,0,true,5)) == (5,3,3,3,0,0,3)
    @test values(plan(30099,0,true,3)) == (3,3,2,2,0,0,3)
    @test classify(plan(30099,0,true,3),true) == (:reduced,:cash_only)
    @test values(plan(40300,0,true,5,10200)) == (5,5,4,3,1,0,3)
    @test getfield.(f,:id) == [2,3,1]
    @test values(plan(40299,0,true,5,10200)) == (5,5,3,3,0,0,3)
    @test values(plan(9900,0,true,5,9900)) == (5,5,1,0,1,0,0)
    @test sum(get_size(o) for level in values(b.asks) for o in level)==3
end

@testset "Suppression, renewal, submission and forwarding at T" begin
    for funded in (true,false)
        b = Book("ABC",0.01; id_policy=:increasing)
        agents = Dict{Int,Agent}(i => NetTrader(i,1e3,5e3,2e4,4e4,2.,5,1.5,
                                    funded ? Budget(0,0.) : nothing) for i in 1:3)
        a = agents[1]
        push!(a.neighbors,(2,1.0),(3,1.0))
        rng = L.agent_streams(17,a)
        sim = Dict{String,Any}("current_time"=>8,"last_id"=>1,"events"=>Event[])
        params = Dict{String,Any}("initial_time"=>1,"end_time"=>8,"save_events"=>true,"snapshots"=>false)
        for (i,sender) in enumerate((nothing,2))
            m = Dict{String,Any}("recipient"=>1,"action"=>"MARKET_ORDER","activation_time"=>8,
                "activation_priority"=>i,"info"=>sender,"book"=>"ABC")
            i==2 && (m["is_bid"]=true)
            replies = L.action!(a,b,agents,params,sim,m,true,rng)
            @test all(r->r["activation_time"]>8,replies)
            @test count(r->isnothing(r["info"]),replies)==(i==1)
            @test [r["recipient"] for r in replies if r["info"]==1] ==
                (funded ? Int[] : i==1 ? [2,3] : [3])
            @test sim["last_id"] == 1+i
            @test b.highest_id == (funded ? 0 : 1+i)
            @test length(sim["events"]) == (funded ? 0 : i)
            @test all(e->e.type==0 && e.time==8 && e.size>0,sim["events"])
        end
    end
end
