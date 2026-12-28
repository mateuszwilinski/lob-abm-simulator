using Test

function account_fixture(B)
    book = Book("ABC",0.01; id_policy=:increasing)
    agents = Dict{Int,Agent}(i => NetTrader(i,1e3,5e3,2e4,4e4,2.,5,1.5,Budget(B,100.0B))
                             for i in 1:2)
    params = Dict{String,Any}("initial_time"=>1,"end_time"=>8,"save_events"=>true,"snapshots"=>false)
    sim = Dict{String,Any}("current_time"=>1,"events"=>Event[])
    return (; book, agents, params), sim
end

@testset "Settlement, reservations and end-of-slot exposure" begin
    s, sim = account_fixture(5)
    b = LimitOrder(s.book,100.,2,true,1,1)
    a = LimitOrder(s.book,101.,2,false,2,2)
    seed_order!(s.book,b,s.agents)
    seed_order!(s.book,a,s.agents)
    ac = Accounts(s,5)
    @test free_assets(ac.owners[1],5) == (30000,5)
    @test free_assets(ac.owners[2],5) == (50000,3)
    at(t) = (advance!(ac,s,t); sim["current_time"] = t)
    send(o) = pass_order!(s.book,o,s.agents,sim,s.params)

    # t=1,2 two-sided, t=3,4 ask only. Releasing the bid returns 200 cash.
    at(3)
    cancel_order!(b,s.book,s.agents[1],sim,s.params)
    release!(ac,1,true,10000,2)
    check_touched!(ac,s)
    @test free_assets(ac.owners[1],5) == (50000,5)

    # A passive ask trades once. Cancellation returns exactly its remainder.
    at(5)
    m = only(send(MarketOrder(1,true,3,1,"ABC")))
    handle_fill!(ac,1,2,false,10100,1)
    check_touched!(ac,s)
    @test account_state(s.book,2).pending_cash == 101
    @test free_assets(ac.owners[2],5) == (50000,3)
    settle_update!(s.book,s.agents[2],m)
    credit!(ac,2,false,10100,1)
    check_touched!(ac,s)
    @test free_assets(ac.owners[2],5) == (60100,3)
    cancel_order!(a,s.book,s.agents[2],sim,s.params)
    release!(ac,2,false,10100,1)
    check_touched!(ac,s)
    @test free_assets(ac.owners[2],5) == (60100,4)

    # An intratimestamp bid lives zero slots, including at the horizon.
    at(8)
    @test isempty(send(LimitOrder(s.book,99.,1,true,4,1)))
    rest!(ac,1,true,9900,1)
    check_touched!(ac,s)
    m = only(send(MarketOrder(1,false,5,2,"ABC")))
    handle_fill!(ac,2,1,true,9900,1)
    check_touched!(ac,s)
    @test account_state(s.book,1).pending_shares == 1
    @test free_assets(ac.owners[1],5) == (30000,6)
    settle_update!(s.book,s.agents[1],m)
    credit!(ac,1,true,9900,1)
    check_touched!(ac,s)
    @test free_assets(ac.owners[1],5) == (30000,7)

    sim["mid_price"] = [100.5,100.5,NaN,NaN,NaN,NaN,NaN,NaN]
    finish!(ac,s,sim)
    overall = ac.windows[1]
    @test (overall.two,overall.ask_only,overall.bid_only,overall.empty) == (2,2,0,4)
    @test (overall.longest,overall.spread,overall.bids,overall.asks) == (6,200,4,8)
    @test [r[23] for r in ac.rows if r[3]==1] == [0,2,0,2,2]
    @test [r[24] for r in ac.rows if r[3]==2] == [0,2,2,2,2]
    @test ac.full_checks == 5 && ac.pending == 0

    # Corrupt copies of the expected flow and the supplied actor map only.
    wrong = deepcopy(ac)
    wrong.owners[1].cash_flow += 1
    @test_throws "Balance mismatch" check_holder!(wrong,s,1)
    swapped = merge(s,(agents=Dict{Int,Agent}(1=>s.agents[2],2=>s.agents[1]),))
    @test_throws "Owner binding mismatch" check_holder!(ac,swapped,1)
end

@testset "Self-fill requires up-front funds" begin
    s, sim = account_fixture(2)
    seed_order!(s.book,LimitOrder(s.book,101.,2,false,1,1),s.agents)
    ac = Accounts(s,2)
    @test_throws ArgumentError pass_order!(s.book,MarketOrder(2,true,2,1,"ABC"),s.agents,sim,s.params)
    @test pending_credits(s.book) == 0 && isempty(sim["events"])
    m = only(pass_order!(s.book,MarketOrder(1,true,2,1,"ABC"),s.agents,sim,s.params))
    handle_fill!(ac,1,1,false,10100,1)
    check_touched!(ac,s)
    @test free_assets(ac.owners[1],2) == (9900,1)
    @test (ac.owners[1].cash_flow,ac.owners[1].share_flow) == (0,0)
    @test account_state(s.book,1).pending_cash == 101
    settle_update!(s.book,s.agents[1],m)
    credit!(ac,1,false,10100,1)
    check_touched!(ac,s)
    @test free_assets(ac.owners[1],2) == (20000,1)
end
