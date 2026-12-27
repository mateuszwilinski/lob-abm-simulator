# This property belongs to a user extension, not to the exchange.
struct UnrelatedBudget <: Agent
    id::Int
    orders::Dict{Int,LimitOrder}
    budget::Budget{Int,Float64}
end

@testset "Funding follows the registered owner" begin
    L = LOBABMSimulator
    net(id, b) = NetTrader(id, 1.0, 1e9, 1e9, 1e9, 0.0, 3, 0.0, b)
    maker(id, b) = MarketMaker(id, 1e9, 0, 1.0, 2, b)
    strategies = (
        (MarketMaker, maker, "LADDER_ORDERS"),
        (MarketTaker, (i,b) -> MarketTaker(i, 1e9, 1, 0., 2, 1, 0., b), "BIG_ORDER"),
        (NoiseTrader, (i,b) -> NoiseTrader(i, 1e9, 1e9, 1e9, 0., 2, 0., b), "LIMIT_ORDER"),
        (Chartist, (i,b) -> Chartist(i, 1e9, 1e9, 0., 0., 1, 2, 0., b), "LIMIT_ORDER"),
        (Fundamentalist, (i,b) -> Fundamentalist(i, 1e9, 1e9, 0., 0., 1, 2, 0., b), "LIMIT_ORDER"),
        (NetTrader, net, "MARKET_ORDER"))

    @testset "Original field constructors" for (T, create, _) in strategies[1:5]
        a = create(1, nothing)
        fields = ntuple(i -> getfield(a, i), fieldcount(typeof(a)) - 1)
        @test T(fields...) === a
        @test typeof(a)(fields...) === a
    end

    function venue(owners...; tick=0.01, id_policy=:general)
        agents = Dict{Int,Agent}(a.id => a for a in owners)
        book = Book("ABC", tick; id_policy)
        params = Dict{String,Any}("initial_time"=>1, "end_time"=>1, "first_id"=>0,
            "seed"=>17, "save_events"=>true, "snapshots"=>true, "levels"=>2,
            "fundamental_dynamics"=>[100., 100.])
        sim = Dict{String,Any}("current_time"=>1, "last_id"=>0, "events"=>Event[],
            "snapshots"=>Snapshot[], "mid_price"=>[NaN, NaN])
        return (; agents, book, params, sim)
    end
    send(f,o) = pass_order!(f.book, o, f.agents, f.sim, f.params)
    fund(f,o) = L.fund_order!(f.book, o, f.agents, f.sim, f.params)
    cancel(f,o) = cancel_order!(o, f.book, f.agents[o.agent], f.sim, f.params)
    settle(f,m) = settle_update!(f.book, f.agents[m["recipient"]], m)
    assets(f,i) = isnothing(account_state(f.book,i)) ? nothing : Tuple(account_state(f.book,i))
    snapshot(f) = (final_state(f), f.book.highest_id, deepcopy(f.book.accepted_ids),
                   f.book.seeding, deepcopy(f.sim))

    # Expected assets in order: free cash/shares, reserved cash/shares, pending
    # cash/shares. Track both sides even before a claim becomes spendable.
    @testset "$T, tick $tick" for (T, create, action) in strategies, tick in (0.01, 0.0)
        Q = Rational{BigInt}
        start = iszero(tick) ? Q(550.0005) : 5500005//10000
        cost = 2 * (iszero(tick) ? Q(90.09) : 9009//100)
        for buyer in (true,false), seller in (true,false)
            f = venue(create(1, buyer ? Budget(3,550.0005) : nothing),
                      create(2, seller ? Budget(3,550.0005) : nothing); tick)
            (; book, agents) = f
            adopt_book!(book, agents)
            @test isnothing(book.ledger) == !(buyer || seller)
            if buyer || seller
                @test book.ledger.closed == (buyer && seller)
            end
            # The signed transfer is first two units at 90.09, then one
            # unit back at 100. In a mixed book check just the funded side.
            function check(left,right)
                @test assets(f,1) == (buyer ? left : nothing)
                @test assets(f,2) == (seller ? right : nothing)
                if buyer && seller
                    @test sum(left[i]+right[i] for i in (1,3,5)) == 2 * start
                    @test sum(left[i]+right[i] for i in (2,4,6)) == 6
                end
            end
            initial = (start,3,0,0,0,0)
            check(initial,initial)
            ask = LimitOrder(book,90.09,2,false,1,2)
            @test isempty(send(f,ask))
            check(initial,(start,1,0,2,0,0))
            bid = LimitOrder(book,100.,5,true,2,1)
            credit = only(send(f,bid))
            @test get_size(bid) == 3 && get_size(ask) == 0
            @test pending_credits(book) == Int(seller)
            check((start-cost-300,5,300,0,0,0),(start,1,0,0,cost,0))
            settle(f,credit)
            paid = (start+cost,1,0,0,0,0)
            check((start-cost-300,5,300,0,0,0),paid)
            modify_order!(bid,2,book,agents[1],f.params,f.sim)
            check((start-cost-200,5,200,0,0,0),paid)
            credit = only(send(f,MarketOrder(1,false,3,2,"ABC")))
            @test pending_credits(book) == Int(buyer)
            sold = (start+cost+100,0,0,0,0,0)
            check((start-cost-200,5,100,0,0,1),sold)
            settle(f,credit)
            check((start-cost-200,6,100,0,0,0),sold)
            cancel(f,bid)
            cash = start-cost-100
            check((cash,6,0,0,0,0),sold)
            @test_throws ArgumentError cancel(f,bid)
            # The same trader crosses its own ask with excess demand.
            send(f,LimitOrder(book,100.,1,false,4,1))
            check((cash,5,0,1,0,0),sold)
            order = MarketOrder(3,true,5,1,"ABC")
            credit = only(fund(f,order))
            @test get_size(order) == (buyer ? 0 : 2)
            check((cash-100,6,0,0,100,0),sold)
            settle(f,credit)
            check((cash,6,0,0,0,0),sold)
            @test pending_credits(book) == 0
        end

        # Identical tight books. A direct oversize must leave both offers
        # untouched. Strategy sizing spends exactly 205 on two FIFO fills.
        for direct in (true,false)
            f = venue(create(1,Budget(0,205.)),net(2,nothing); tick, id_policy=:increasing)
            for (id,p) in enumerate((100.,105.))
                seed_order!(f.book,LimitOrder(f.book,p,1,false,id,2),f.agents)
            end
            large = LimitOrder(f.book,105.,3,true,3,1)
            if direct
                before = snapshot(f)
                @test_throws ArgumentError send(f,large)
                @test get_size(large) == 3 && isequal(before,snapshot(f))
                replies = send(f,LimitOrder(f.book,105.,2,true,3,1))
            else
                replies = fund(f,large)
            end
            @test [m["order_id"] for m in replies] == [1,2]
            @test assets(f,1) == (0,2,0,0,0,0) && pending_credits(f.book) == 0
            foreach(m -> settle(f,m),replies)
            @test assets(f,1) == (0,2,0,0,0,0)
            sell = LimitOrder(f.book,110.,3,false,4,1)
            @test_throws ArgumentError send(f,sell)
            @test isempty(fund(f,sell)) && get_size(sell) == 2
            @test assets(f,1) == (0,0,0,2,0,0)
            cancel(f,sell)
            @test assets(f,1) == (0,2,0,0,0,0)
        end
        f = venue(create(1,Budget(0,0.)); tick)
        adopt_book!(f.book,f.agents)
        before = snapshot(f)
        for side in (true,false)
            o = LimitOrder(f.book,100.,1,side,1,1)
            @test_throws ArgumentError send(f,o)
            @test fund(f,o) === nothing
        end
        @test isequal(snapshot(f),before) && assets(f,1) == (0,0,0,0,0,0)
    end

    @testset "Two reservations, one genuine passive credit" begin
        f = venue(maker(1,Budget(3,250.)),net(2,nothing))
        bid, ask = LimitOrder(f.book,100.,2,true,1,1), LimitOrder(f.book,110.,3,false,2,1)
        send(f,bid)
        @test assets(f,1) == (50,3,200,0,0,0)
        send(f,ask)
        @test assets(f,1) == (50,0,200,3,0,0)
        credit = only(send(f,MarketOrder(1,true,3,2,"ABC")))
        @test assets(f,1) == (50,0,200,2,110,0)
        before = snapshot(f)
        @test_throws ArgumentError settle_update!(f.book,f.agents[2],credit)
        @test_throws ArgumentError settle(f,copy(credit))
        credit["exec_size"] = 2
        @test_throws ArgumentError settle(f,credit)
        credit["exec_size"] = 1
        @test isequal(snapshot(f),before)
        settle(f,credit)
        @test_throws ArgumentError settle(f,credit)
        @test assets(f,1) == (160,0,200,2,0,0)
        cancel(f,bid)
        @test assets(f,1) == (360,0,0,2,0,0)
        cancel(f,ask)
        @test assets(f,1) == (360,2,0,0,0,0) && pending_credits(f.book) == 0
    end

    @testset "Registration and mixed imports" begin
        b = Budget(2,200.)
        f = venue(maker(1,b),net(2,b))
        @test_throws ArgumentError adopt_book!(f.book,f.agents)
        @test b.account === nothing && f.book.registry === nothing
        f = venue(maker(1,b),net(2,Budget(2,200.)),net(3,nothing))
        ask = LimitOrder(f.book,100.,2,false,1,1)
        seed_order!(f.book,ask,f.agents)
        other = venue(net(1,b))
        @test_throws ArgumentError adopt_book!(other.book,other.agents)
        @test_throws ArgumentError b.money = 300.
        @test_throws ArgumentError b.shares = 3
        a = f.agents[1]
        accounts = f.book.ledger.accounts
        original = accounts[1]
        before = snapshot(f)
        function blocked()
            @test_throws ArgumentError account_state(f.book,1)
            @test_throws ArgumentError cancel(f,ask)
            @test_throws ArgumentError send(f,MarketOrder(1,true,2,3,"ABC"))
            @test_throws ArgumentError fund(f,LimitOrder(f.book,90.,1,true,2,1))
        end
        delete!(accounts,1)
        blocked()
        accounts[1] = accounts[2]
        blocked()
        accounts[1] = original
        setfield!(b,:account,accounts[2])
        blocked()
        setfield!(b,:account,original)
        # A replacement with the same id and order map cannot drop funding.
        f.agents[1] = MarketMaker(1,a.orders,a.rate,a.K,a.q,a.size,nothing)
        blocked()
        f.agents[1] = a
        @test isequal(snapshot(f),before) && a.orders[1] === ask

        # The second imported share would overflow. Even the first fill
        # must not execute. Both levels belong to the same constrained owner.
        f = venue(maker(1,Budget(typemax(Int)-1,200.)),net(2,nothing))
        for id in 1:2
            send(f,LimitOrder(f.book,98. + id,1,true,id,1))
        end
        before = snapshot(f)
        sell = MarketOrder(2,false,3,2,"ABC")
        @test_throws OverflowError send(f,sell)
        @test get_size(sell) == 2 && isequal(snapshot(f),before)

        custom = UnrelatedBudget(1,Dict{Int,LimitOrder}(),Budget(0,0.))
        f = venue(custom,net(2,nothing))
        @test isempty(send(f,LimitOrder(f.book,100.,1,true,1,1)))
        @test f.book.ledger === nothing && custom.budget.account === nothing
    end

    @testset "Pending handler $T refuses before side effects" for (T, create, action) in strategies[1:5]
        a = create(1,Budget(2,300.))
        f = venue(a,net(2,nothing))
        (; book, agents, params, sim) = f
        params["end_time"] = 2
        msg = Dict{String,Any}("action"=>action, "recipient"=>1, "book"=>"ABC",
                               "activation_time"=>2, "activation_priority"=>1)
        q = EventCalendar()
        push!(q,msg)
        original_msg = copy(msg)
        streams = L.agent_streams(17,a)
        draws() = map(r -> rand(copy(r),UInt64,4),streams)
        captured = Ref(false)
        function refuses(fn)
            before = snapshot(f)
            rng = draws()
            err = try
                fn()
                nothing
            catch e
                e
            end
            @test err isa ArgumentError && occursin("1.4d-II",err.msg) &&
                  occursin(string(nameof(T)),err.msg)
            @test !captured[] && !isdefined(q,:rng) && q.sequence == length(q) == 1
            @test first(first(q)) === msg && msg == original_msg
            @test isequal(snapshot(f),before) && draws() == rng
        end
        refuses(() -> run_simulation(agents,book,q,params))
        @test book.registry === nothing && a.budget.account === nothing
        ask = LimitOrder(book,100.,1,false,1,1)
        seed_order!(book,ask,agents)
        params["first_id"] = sim["last_id"] = 1
        sim["current_time"] = 2
        refuses(() -> L._run_simulation(agents,book,q,params,nothing;
                                        capture=_ -> (captured[] = true)))
        refuses(() -> L.initiate!(a,book,params,streams))
        refuses(() -> L.action!(a,book,agents,params,sim,msg,streams))
        @test book.seeding && a.orders[1] === ask && assets(f,1) == (300,1,0,1,0,0)
    end

    @testset "Empty market buy propagates only when submitted" for constrained in (false,true)
        f = venue(net(1,constrained ? Budget(0,1e9) : nothing),net(2,nothing),net(3,nothing))
        push!(f.agents[1].neighbors,(2,1.0))
        q = EventCalendar()
        # The recipient inherits a buy from 3. Its only onward contact is 2.
        push!(q,Dict{String,Any}("book"=>"ABC", "recipient"=>1, "action"=>"MARKET_ORDER",
            "activation_time"=>1, "activation_priority"=>2, "info"=>3, "is_bid"=>true))
        sim = run_simulation(f.agents,f.book,q,f.params)
        @test sim["last_id"] == 1 && pending_credits(f.book) == 0
        followers = filter(m -> get(m,"info",nothing) !== nothing,[pop!(q) for _ in 1:length(q)])
        if constrained
            @test isempty(sim["events"]) && isempty(followers) && f.book.highest_id == 0
            @test assets(f,1) == (1_000_000_000,0,0,0,0,0)
        else
            event = only(sim["events"])
            @test (event.type,event.size,event.direction,event.order_id) == (0,3,-1,1)
            @test f.book.ledger === nothing && f.book.highest_id == 1
            reply = only(followers)
            @test reply["recipient"] == 2 && reply["info"] == 1 && reply["is_bid"]
            @test reply["activation_priority"] == 2 && reply["activation_time"] > 1
        end
    end
end
