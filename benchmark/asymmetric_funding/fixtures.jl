# Load only inside Asymmetric for the focused fixture job.
using Test

function account_fixture(bc,bs,windows=1)
    book = Book("ABC",0.01; id_policy=:increasing)
    agents = Dict{Int,Agent}(i => NetTrader(i,1e3,5e3,2e4,4e4,2.,5,1.5,Budget(bs,100.0*bc))
                             for i in 1:2)
    params = Dict{String,Any}("initial_time"=>1,"end_time"=>windows*ACCOUNT_PERIOD,
                              "save_events"=>true,"snapshots"=>false)
    sim = Dict{String,Any}("current_time"=>1,"events"=>Event[])
    return (; book, agents, params), sim
end

@testset "Equal wealth and independent cash and inventory limits" begin
    for (bc,bs) in ((50,150),(150,50),(100,100))
        s, sim = account_fixture(bc,bs)
        seed_order!(s.book,LimitOrder(s.book,100.,2,true,1,1),s.agents)
        seed_order!(s.book,LimitOrder(s.book,101.,3,false,2,2),s.agents)
        ac = Accounts(s,bc,bs)
        @test all(r -> r[14]==2_000_000,ac.rows)
        @test s.agents[1].budget.account !== s.agents[2].budget.account
        @test free_assets(ac.owners[1],bc,bs) == (10000*(bc-2),bs)
        @test free_assets(ac.owners[2],bc,bs) == (10000*bc,bs-3)
        if bc != bs
            @test_throws AssertionError Accounts(s,bs,bc)
        end
        # Both new limits rest. Neither can use the opening commitments.
        for (i,buy,p,expected) in ((1,true,10000,min(120,bc-2)),(2,false,10100,min(120,bs-3)))
            z = capacity!(Match[],s.book,true,free(s.book,i)...,buy,120,p)
            @test values(z) == (120,120,expected,0,expected,0,0)
            @test D.classify(z,buy) == (expected == 120 ? (:full,:none) :
                                         (:reduced,buy ? :cash_only : :inventory_only))
            o = LimitOrder(s.book,p/100,120,buy,i+2,i)
            @test isempty(L.fund_order!(s.book,o,s.agents,sim,s.params))
            @test get_size(o) == expected
            rest!(ac,i,buy,p,expected)
            check_touched!(ac,s)
            if expected < 120
                suppressed = capacity!(Match[],s.book,true,free(s.book,i)...,buy,1,p)
                @test D.classify(suppressed,buy) == (:suppressed,buy ? :cash_only : :inventory_only)
            end
        end
        @test_throws AssertionError rest!(ac,1,true,0,1)
        @test_throws AssertionError rest!(ac,1,true,-1,1)
    end
end

@testset "Boundary fill, passive settlement, releases and successive idle windows" begin
    h = ACCOUNT_PERIOD
    s, sim = account_fixture(5,7,4)
    bid = LimitOrder(s.book,99.,2,true,1,1)
    ask = LimitOrder(s.book,101.,3,false,2,2)
    seed_order!(s.book,bid,s.agents)
    seed_order!(s.book,ask,s.agents)
    ac = Accounts(s,5,7)
    at(t) = (advance!(ac,s,t); sim["current_time"] = t)
    @test ac.stops == [h,2h,3h,4h]
    at(h)
    @test ac.full_checks == 1
    @test ac.windows[1].slots == h-1
    # Five desired, three displayed, two affordable. The final unit stays
    # live and the passive seller waits for the same-time credit.
    fills = Match[]
    z = capacity!(fills,s.book,true,free(s.book,1)...,true,5,0)
    @test values(z) == (5,3,2,2,0,0,3)
    @test only(fills) == Match(2,2,10100,2,1)
    @test D.classify(z,true) == (:reduced,:mixed)
    m = only(L.fund_order!(s.book,MarketOrder(5,true,3,1,"ABC"),s.agents,sim,s.params))
    @test m["exec_size"] == 2 && m["order_size"] == 1 && m["activation_time"] == h
    handle_fill!(ac,1,2,false,10100,2)
    check_touched!(ac,s)
    @test free_assets(ac.owners[1],5,7) == (10000,9)
    @test free_assets(ac.owners[2],5,7) == (50000,4)
    @test ac.owners[2].due_cash == 20200
    @test_throws AssertionError advance!(ac,s,h+1)
    @test ac.time == h && ac.full_checks == 1
    settle_update!(s.book,s.agents[2],m)
    credit!(ac,2,false,10100,2)
    check_touched!(ac,s)
    @test free_assets(ac.owners[2],5,7) == (70200,4)
    at(h+1)
    @test ac.full_checks == 2 && ac.pending == 0
    @test (ac.rows[3][14],ac.rows[4][14]) == (119800,120200)
    w = ac.windows[1]
    @test (w.two,w.spread,w.min_mid,w.mid_sum) == (h,200h,20000,20000h)
    @test (w.bids,w.asks,w.top_bid,w.top_ask) == (2h,3h-2,2h,3h-2)
    @test ac.rows[3][19] == 0 # Exactly 10000 cents still buys one at P0.
    for (o,i,b,p,q) in ((ask,2,false,10100,1),(bid,1,true,9900,2))
        cancel_order!(o,s.book,s.agents[i],sim,s.params)
        release!(ac,i,b,p,q)
        check_touched!(ac,s)
    end
    @test free_assets(ac.owners[1],5,7) == (29800,9)
    @test free_assets(ac.owners[2],5,7) == (70200,5)

    # The next action is at the final slot. A bid created then hit at that
    # slot consumes zero displayed time. The passive buyer receives shares.
    at(4h)
    @test ac.full_checks == 4
    o = LimitOrder(s.book,99.,1,true,4,1)
    @test isempty(pass_order!(s.book,o,s.agents,sim,s.params))
    rest!(ac,1,true,9900,1)
    check_touched!(ac,s)
    m = only(pass_order!(s.book,MarketOrder(1,false,5,2,"ABC"),s.agents,sim,s.params))
    handle_fill!(ac,2,1,true,9900,1)
    check_touched!(ac,s)
    @test free_assets(ac.owners[1],5,7) == (19900,9)
    @test ac.owners[1].due_shares == 1
    settle_update!(s.book,s.agents[1],m)
    credit!(ac,1,true,9900,1)
    check_touched!(ac,s)
    @test free_assets(ac.owners[1],5,7) == (19900,10)
    @test free_assets(ac.owners[2],5,7) == (80100,4)
    sim["mid_price"] = vcat(fill(100.,h),fill(NaN,3h))
    finish!(ac,s,sim)
    @test ac.full_checks == 5 && ac.owner_checks == ac.touched_checks + 10
    @test [r[24] for r in ac.rows if r[3]==2] == [0,h,0,0,1]
    @test [r[23] for r in ac.rows if r[3]==1] == [0,h,h,h,h]
    @test all(w -> (w.empty,w.gaps,w.leading,w.gap,w.longest)==(h,1,h,h,h),ac.windows[2:end])
    @test (ac.rows[9][14],ac.rows[10][14]) == (119900,120100)
    wrong = deepcopy(ac)
    wrong.owners[1].cash_flow += 1
    @test_throws "Balance mismatch" check_holder!(wrong,s,1)
    swapped = merge(s,(agents=Dict{Int,Agent}(1=>s.agents[2],2=>s.agents[1]),))
    @test_throws "Owner binding mismatch" check_holder!(ac,swapped,1)
end

@testset "Self-trades require up-front funds on either side" begin
    for (bc,bs,buy,p) in ((2,5,true,10100),(5,1,false,9900))
        s, sim = account_fixture(bc,bs)
        seed_order!(s.book,LimitOrder(s.book,p/100,2,!buy,1,1),s.agents)
        ac = Accounts(s,bc,bs)
        @test_throws ArgumentError pass_order!(s.book,MarketOrder(2,buy,2,1,"ABC"),s.agents,sim,s.params)
        @test pending_credits(s.book) == 0 && isempty(sim["events"])
        m = only(L.fund_order!(s.book,MarketOrder(2,buy,2,1,"ABC"),s.agents,sim,s.params))
        @test m["exec_size"] == m["order_size"] == 1
        handle_fill!(ac,1,1,!buy,p,1)
        check_touched!(ac,s)
        a = ac.owners[1]
        @test (a.cash_flow,a.share_flow) == (0,0)
        @test (a.due_cash,a.due_shares) == (buy ? (10100,0) : (0,1))
        @test free_assets(a,bc,bs) == (buy ? (9900,4) : (40100,0))
        settle_update!(s.book,s.agents[1],m)
        credit!(ac,1,!buy,p,1)
        check_touched!(ac,s)
        @test free_assets(a,bc,bs) == (buy ? (20000,4) : (40100,1))
        @test ac.pending == 0
    end
end

@testset "One-sided slots, an odd spread and a gap across book states" begin
    h = ACCOUNT_PERIOD
    s, sim = account_fixture(5,7)
    bid = LimitOrder(s.book,99.98,2,true,1,1)
    ask = LimitOrder(s.book,100.01,3,false,2,2)
    seed_order!(s.book,bid,s.agents)
    ac = Accounts(s,5,7)
    advance!(ac,s,2)
    sim["current_time"] = 2
    @test isempty(pass_order!(s.book,ask,s.agents,sim,s.params))
    rest!(ac,2,false,10001,3)
    check_touched!(ac,s)
    for (t,o,i,b,p,q) in ((4,bid,1,true,9998,2),(5,ask,2,false,10001,3))
        advance!(ac,s,t)
        sim["current_time"] = t
        cancel_order!(o,s.book,s.agents[i],sim,s.params)
        release!(ac,i,b,p,q)
        check_touched!(ac,s)
    end
    sim["current_time"] = h
    sim["mid_price"] = fill(NaN,h)
    sim["mid_price"][2:3] .= (100.01 + 99.98)/2
    finish!(ac,s,sim)
    w = only(ac.windows)
    @test (w.two,w.bid_only,w.ask_only,w.empty) == (2,1,1,h-4)
    @test (w.spread,w.min_mid,w.mid_sum) == (6,19999,39998)
    @test (w.bids,w.asks,w.top_bid,w.top_ask) == (6,9,6,9)
    @test w.imbalance ≈ -0.4
    @test (w.gaps,w.leading,w.gap,w.longest) == (2,1,h-3,h-3)
end

@testset "Interrupted slot never publishes an incomplete balance panel" begin
    h = ACCOUNT_PERIOD
    for (t,n) in ((1,0),(h,0),(h+1,1),(2h,1),(2h+1,2))
        s, _ = account_fixture(5,7,3)
        seed_order!(s.book,LimitOrder(s.book,100.,1,true,1,1),s.agents)
        ac = Accounts(s,5,7)
        advance!(ac,s,t)
        touch!(ac,1) # Selected but unprocessed action in slot t.
        @test ac.full_checks == n+1
        mktempdir() do dir
            write_accounts(ac,dir)
            @test countlines(joinpath(dir,"accounts.csv")) == 1+2*(n+1)
            lines = readlines(joinpath(dir,"market.csv"))
            @test length(lines) == 1+n
            @test all(x -> split(x,',')[18]=="",lines[2:end])
        end
    end
end
