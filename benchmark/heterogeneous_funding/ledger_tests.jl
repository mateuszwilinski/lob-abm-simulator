# Load after ledger.jl in the benchmark module.
using Test

function mirror_fixture(tick,budgets,opening)
    agents = Dict{Int,Agent}(i => MarketMaker(i,1e9,1,1.0,1,b) for (i,b) in enumerate(budgets))
    book = Book("ABC",tick;id_policy=:increasing)
    adopt_book!(book,agents)
    for (id,(owner,buy,p,q)) in enumerate(opening)
        seed_order!(book,LimitOrder(book,p,q,buy,id,owner),agents)
    end
    params = Dict{String,Any}("first_id"=>length(opening),"save_events"=>true,"snapshots"=>false)
    sim = Dict{String,Any}("last_id"=>length(opening),"current_time"=>2,"events"=>Event[])
    st = (;book,agents,params)
    return (;st,sim,o=Oracle(st))
end

function observe_handler(f)
    (;st,sim,o) = f
    n = length(o.events)
    result = check!(o,st)
    @test result.events == n
    @test o.event_count == length(sim["events"])
    @test result.event_hash == (iszero(n) ? "" : event_hash(view(sim["events"],o.event_count-n+1:o.event_count)))
end

function issue!(f,i,buy,q,p=nothing; check=true)
    (;st,sim,o) = f
    id = LOBABMSimulator.next_order_id!(sim)
    plan = propose!(o,2,i,id,buy,q,p)
    x = isnothing(p) ? MarketOrder(q,buy,id,i,"ABC") : LimitOrder(st.book,p,q,buy,id,i)
    replies = LOBABMSimulator.fund_order!(st.book,x,st.agents,sim,st.params)
    @test isnothing(replies) == (plan.A == 0)
    check && observe_handler(f)
    return plan,replies
end

function deliver!(f,m,funded=true)
    (;st,o) = f
    @test notify!(o,m) == funded
    settle_update!(st.book,st.agents[m["recipient"]],m)
    observe_handler(f)
end

function withdraw!(f,owner,id)
    (;st,sim,o) = f
    x = st.agents[owner].orders[id]
    @test cancel!(o,2,owner,id) == get_size(x)
    cancel_order!(x,st.book,st.agents[owner],sim,st.params)
    observe_handler(f)
end

@testset "Independent post-cancellation sizing on tick $tick" for tick in (0.,0.01)
    f = mirror_fixture(tick,[Budget(2,300.),Budget(3,0.),nothing],
                       [(1,true,75.,2),(2,false,100.,1),(3,false,101.,1)])
    # Two available, one affordable. Free plus reserved covers both.
    z,replies = issue!(f,1,true,4)
    @test (z.Q,z.U,z.A,z.X,z.covered) == (4,2,1,1,true)
    @test length(replies) == 1 && pending_credits(f.st.book) == 1
    @test_throws AssertionError notify!(f.o,copy(only(replies)))
    deliver!(f,only(replies))
    z,_ = issue!(f,1,true,1)
    @test (z.U,z.A,z.covered) == (1,0,true)
    withdraw!(f,1,1)
    z,replies = issue!(f,1,true,1)
    @test (z.A,z.X,z.covered) == (1,1,false)
    @test pending_credits(f.st.book) == 0
    deliver!(f,only(replies),false)
    z,_ = issue!(f,1,true,1)
    @test (z.U,z.A,z.covered) == (0,0,false)
    @test cancel!(f.o,2,2,2) == 0 # already filled
    observe_handler(f)
    totals = finish!(f.o,f.st,f.sim)
    @test (totals.funded_claims,totals.unrestricted_updates) == (1,1)
    @test (totals.cross_cash,totals.cross_shares,totals.cross_fills) == (-101,1,1)

    # Removing a signal trader's own offer exposes a higher-priced ask.
    g = mirror_fixture(tick,[Budget(1,101.),nothing],[(1,false,101.,1),(2,false,102.,1)])
    withdraw!(g,1,1)
    z,_ = issue!(g,1,true,1)
    @test (z.U,z.A,z.covered) == (1,0,false)
    finish!(g.o,g.st,g.sim)
end

@testset "Improvement, limit remainder and inventory coverage" begin
    for (bid,admit,rest) in ((false,3,1),(true,2,0))
        initial = [(2,false,101.,1),(3,false,102.,1)]
        bid && push!(initial,(1,true,99.,1))
        f = mirror_fixture(0.01,[Budget(0,309.),nothing,nothing],initial)
        # 101 + 102 + 106 = 309. A prior 99 bid locks part of these funds.
        z,updates = issue!(f,1,true,3,106.)
        @test (z.A,z.X,z.L,z.covered) == (admit,2,rest,bid)
        for m in updates
            deliver!(f,m,false)
        end
        finish!(f.o,f.st,f.sim)
    end
    f = mirror_fixture(0.,[Budget(5,0.),Budget(0,400.)],[(1,false,101.,3),(2,true,99.,4)])
    z,updates = issue!(f,1,false,4)
    @test (z.U,z.A,z.X,z.partial_fills,z.covered) == (4,2,2,1,true)
    @test f.o.accounts[2].pending_shares == 2
    deliver!(f,only(updates))
    finish!(f.o,f.st,f.sim)
end

@testset "A maker cannot spend pending self-trade proceeds" begin
    f = mirror_fixture(0.01,[Budget(1,100.)],[])
    issue!(f,1,false,1,100.;check=false)
    z,updates = issue!(f,1,true,1,100.;check=false)
    @test z.self_fills == 1
    z,_ = issue!(f,1,true,1,99.;check=false)
    @test z.A == 0 && !z.covered
    z,_ = issue!(f,1,false,1,101.;check=false)
    @test z.L == 1
    z,_ = issue!(f,1,false,1,102.;check=false)
    @test z.A == 0 && z.covered
    observe_handler(f)
    deliver!(f,only(updates))
    totals = finish!(f.o,f.st,f.sim)
    @test totals.funded_claims == 1 && totals.cross_fills == 0
    @test f.o.highest_id == 4 && f.o.last_id == 5
end

@testset "FIFO, unrestricted market remainder and altered event" begin
    f = mirror_fixture(0.,[nothing,nothing,nothing],[(2,false,100.,1),(3,false,100.,3)])
    z,updates = issue!(f,1,true,6)
    @test (z.U,z.A,z.X,z.E,z.covered) == (6,6,4,2,false)
    @test_throws AssertionError notify!(f.o,last(updates))
    for m in updates
        deliver!(f,m,false)
    end
    @test finish!(f.o,f.st,f.sim).unrestricted_updates == 2
    f.sim["events"][1] = f.sim["events"][2]
    @test_throws AssertionError finish!(f.o,f.st,f.sim)
end

@testset "Stored binary prices have no cent approximation" begin
    for x in (prevfloat(100.),nextfloat(100.),nextfloat(0.))
        f = mirror_fixture(0.,[Budget(0,100.),nothing],[(2,false,x,1)])
        @test exact_units(f.o.scale,x)//f.o.scale == Rational{BigInt}(x)
        z,m = issue!(f,1,true,1)
        @test z.A == Int(x <= 100.)
        z.A == 1 && deliver!(f,only(m),false)
        v = finish!(f.o,f.st,f.sim)
        @test v.cross_cash == -z.A*Rational{BigInt}(x)
    end
end
