@testset "Exchange funding and settlement" begin
    L = LOBABMSimulator
    R = BudgetReference
    Q = Rational{BigInt}

    # Tuples give (shares, cash). Supply Budget objects to test identity.
    # nothing denotes an unrestricted exchange participant.
    function venue(endowments...; tick=0.01, policy=:general, depth=2)
        book = Book("ABC", tick; id_policy=policy)
        agents = Dict{Int,Agent}()
        for (i, start) in enumerate(endowments)
            agents[i] = isnothing(start) ? Trader(i, Dict{Int,LimitOrder}()) :
                NetTrader(i, 1e9, 1e9, 1e9, 1e9, 0.0, 10, 0.0,
                          start isa Budget ? start : Budget(start...))
        end
        sim = Dict{String,Any}("current_time"=>1, "last_id"=>0, "events"=>Event[], "snapshots"=>Snapshot[])
        params = Dict{String,Any}("save_events"=>depth >= 0, "snapshots"=>depth > 0, "levels"=>depth,
                                  "fundamental_dynamics"=>[100.006])
        return (; book, agents, sim, params)
    end
    request(id, owner, bid, n, p=nothing) = isnothing(p) ? MarketOrder(n, bid, id, owner, "ABC") :
        LimitOrder(p, n, bid, id, owner, "ABC")
    # Minimal direct trader. It makes no financial checks.
    send(f, o) = pass_order!(f.book, o, f.agents, f.sim, f.params)
    funded(f, o) = L.fund_order!(f.book, o, f.agents, f.sim, f.params)
    cancel(f, o, a=f.agents[o.agent]) = cancel_order!(o, f.book, a, f.sim, f.params)
    reduce_to(f, o, n, a=f.agents[o.agent]) = modify_order!(o, n, f.book, a, f.params, f.sim)
    settle(f, msg, a=f.agents[msg["recipient"]]) = L.settle_update!(f.book, a, msg)
    function balances(f, id)
        a = L.account_state(f.book, id)
        return isnothing(a) ? nothing : (a.free_cash, a.free_shares, a.reserved_cash,
                                         a.reserved_shares, a.pending_cash, a.pending_shares)
    end

    # Compare handles by identity as well as by value. A rejected request must
    # preserve the actual queues, bindings, quantity references and histories.
    function capture(f, request)
        (; book, agents, sim) = f
        refs = Any[book.registry, book.owners, book.live_sizes, book.accepted_ids,
                   book.ledger, sim["events"], sim["snapshots"]]
        function order(o)
            push!(refs, o, o.size)
            return (o.id, o.agent, o.is_bid, get_size(o))
        end
        function side(d)
            append!(refs, values(d))
            return [(p, order.(collect(q))) for (p, q) in d]
        end
        function owner(a)
            push!(refs, a, a.orders)
            a isa NetTrader && push!(refs, a.budget, a.budget.account)
            free = a isa NetTrader ? (a.budget.shares, a.budget.money) : nothing
            return (free, [(k, order(o)) for (k,o) in a.orders])
        end
        live = [(id, owner(a)) for (id,a) in agents]
        ledger = if !isnothing(book.ledger)
            # Some rejection probes deliberately replace the registered owner.
            # Inspect the underlying account even when account_state must reject.
            entries = map(collect(keys(book.ledger.accounts))) do id
                a = book.ledger.accounts[id]
                push!(refs, a)
                (id, L.money_value(a.free_cash), a.free_shares, L.money_value(a.reserved_cash),
                 a.reserved_shares, L.money_value(a.pending_cash), a.pending_shares)
            end
            (entries, L.pending_credits(book),
             [(objectid(k.message), copy(k.message), v) for (k,v) in book.ledger.pending])
        end
        state = (book.seeding, book.best_bid, book.best_ask, side(book.bids), side(book.asks),
                 collect(book.live_sizes), book.highest_id, deepcopy(book.accepted_ids), live, ledger,
                 request === nothing ? nothing : order(request), deepcopy(sim))
        return (; state, refs)
    end
    function rejects(fn, f, request=nothing, exception=ArgumentError)
        before = capture(f, request)
        @test_throws exception fn()
        after = capture(f, request)
        @test isequal(after.state, before.state)
        @test length(before.refs) == length(after.refs) &&
              all(x === y for (x,y) in zip(before.refs, after.refs))
    end

    @testset "Full or reject versus real strategy sizing, $policy" for policy in (:general, :increasing)
        f, g = (venue((0,1000.06); policy) for _ in 1:2)
        too_big = request(1,1,true,10,100.01)
        rejects(f, too_big) do
            send(f, too_big)
        end
        @test isnothing(f.book.registry) && isnothing(f.book.ledger)
        @test isempty(send(f, request(1,1,true,9,100.01)))

        # No quotes. A real follower proposes the fundamental, 100.006.
        msg = Dict{String,Any}("action"=>"LIMIT_ORDER", "activation_time"=>1, "info"=>2, "is_bid"=>true)
        a = g.agents[1]
        @test isempty(L.action!(a, g.book, g.agents, g.params, g.sim, msg, true, L.agent_streams(17,a)))
        @test isequal(final_state(f), final_state(g))
        @test balances(f,1) == balances(g,1) == (9997//100, 0, 90009//100, 0, 0, 0)
        @test isequal(f.sim["events"], g.sim["events"]) && isequal(f.sim["snapshots"], g.sim["snapshots"])
        @test only(g.sim["events"]).size == 9
        # The reserved money cannot back another order. No propagation on zero.
        push!(a.neighbors, (3,1.0))
        @test isempty(L.action!(a, g.book, g.agents, g.params, g.sim, msg, true, L.agent_streams(18,a)))
        @test g.sim["last_id"] == 2 && g.book.highest_id == 1 && length(g.sim["events"]) == 1
        cancel(g, a.orders[1])
        @test balances(g,1) == (100006//100, 0, 0, 0, 0, 0)
        @test balances(f,1)[3] == 90009//100
    end

    @testset "Rest, fill, cancel, then sell" begin
        f = venue((10,1000.0), (10,1000.0))
        bid = request(1,1,true,6,100.)
        send(f,bid)
        both() = (balances(f,1), balances(f,2))
        @test both() == ((400,10,600,0,0,0), (1000,10,0,0,0,0))
        credit = only(send(f, request(2,2,false,3)))
        @test both() == ((400,10,300,0,0,3), (1300,7,0,0,0,0))
        settle(f,credit)
        @test both() == ((400,13,300,0,0,0), (1300,7,0,0,0,0))
        cancel(f,bid)
        @test both() == ((700,13,0,0,0,0), (1300,7,0,0,0,0))
        send(f, request(3,2,true,5,110.))
        @test both() == ((700,13,0,0,0,0), (750,7,550,0,0,0))
        credit = only(send(f, request(4,1,false,5)))
        @test both() == ((1250,8,0,0,0,0), (750,7,0,0,0,5))
        settle(f,credit)
        @test both() == ((1250,8,0,0,0,0), (750,12,0,0,0,0))
    end

    @testset "Conservative bound and price improvement" begin
        for (cash, demand, n, free, reserved) in ((210.,2,2,5,105), (209.99,2,2,499//100,105),
                                                 (205.,2,2,0,105), (204.99,2,1,10499//100,0),
                                                 (100.,1,1,0,0))
            f = venue((0,cash), (2,0.0))
            send(f, request(1,2,false,1,100.))
            demand == 2 && send(f, request(2,2,false,1,110.))
            reply = only(funded(f, request(3,1,true,demand,105.)))
            @test reply["exec_price"] == 100. && last(f.sim["events"]).size == n-1
            @test balances(f,1) == (free,1,reserved,0,0,0)
            settle(f,reply)
            @test balances(f,2) == (100,2-demand,0,demand-1,0,0)
        end
        f = venue((1,100.0), (2,0.0))
        for n in (1,2)
            buy = request(1,1,true,n)
            rejects(f,buy) do
                send(f,buy)
            end
        end
        sale = request(1,1,false,1)
        @test isempty(send(f,sale)) && get_size(sale) == 1
        @test balances(f,1) == (100,1,0,0,0,0)
        send(f, request(2,2,false,1,100.))
        large = request(3,1,true,2)
        rejects(f,large) do
            send(f,large)
        end
        settle(f,only(send(f,request(3,1,true,1))))
        @test balances(f,1) == (0,2,0,0,0,0)
    end

    @testset "Actual exact reserves and mixed external flows" begin
        for (tick, cash, p, n, free) in ((0.01,400.20,80.04,5,0), (0.01,450.45,90.09,5,0),
                (0.05,100.08,100.05,1,3//100), (0.0,450.45,90.09,4,Q(450.45)-4*Q(90.09)),
                (0.0,prevfloat(100.),100.,0,Q(prevfloat(100.))),
                (0.0,nextfloat(100.),100.,1,Q(nextfloat(100.))-100))
            f = venue((0,cash),nothing; tick)
            adopt_book!(f.book,f.agents)
            initial = free + n * (tick == 0 ? Q(p) : round(Int,100p)//100)
            for id in 1:3
                r = funded(f,request(id,1,true,5,p))
                @test isnothing(r) == iszero(n)
                @test balances(f,1) == (free,0,initial-free,0,0,0)
                n == 0 || cancel(f,f.agents[1].orders[id])
                @test balances(f,1) == (initial,0,0,0,0,0)
            end
        end

        # The unrestricted seller may sell short. Only one unit is charged.
        for p in (nextfloat(0.), 100., 1e307)
            f = venue((0,p == nextfloat(0.) ? 1.0 : p), nothing; tick=0.0)
            send(f,request(1,2,false,2^54,p))
            q = Q(f.agents[1].budget.money)
            @test only(send(f,request(2,1,true,1)))["exec_size"] == 1
            @test balances(f,1) == (q-Q(p),1,0,0,0,0) && isnothing(balances(f,2))
            @test L.pending_credits(f.book) == 0
            cancel(f,f.agents[2].orders[1])
            send(f,request(3,1,false,1,p))
            reply = only(send(f,request(4,2,true,1)))
            @test balances(f,1) == (q-Q(p),0,0,0,Q(p),0)
            settle(f,reply)
            @test balances(f,1) == (q,0,0,0,0,0)
            p == nextfloat(0.) && @test L.iswide(f.agents[1].budget.account.free_cash)
        end

        # A partial passive execution leaves two units, then one, then none.
        # Repeat on the same pair of accounts so a residual error accumulates.
        for tick in (0.01,0.0)
            f = venue((0,1000.),(4,0.); tick)
            unit = iszero(tick) ? Q(90.09) : 9009//100
            for i in 1:4
                bid = request(2i-1,1,true,3,90.09)
                send(f,bid)
                reply = only(send(f,request(2i,2,false,1)))
                @test balances(f,1) == (1000-(i+2)*unit,i-1,2unit,0,0,1)
                settle(f,reply)
                reduce_to(f,bid,1)
                @test balances(f,1) == (1000-(i+1)*unit,i,unit,0,0,0)
                cancel(f,bid)
                @test balances(f,1) == (1000-i*unit,i,0,0,0,0)
                @test balances(f,2) == (i*unit,4-i,0,0,0,0)
            end
        end
    end

    @testset "A shared Budget cannot bind ($entry)" for entry in
            (:seed, :adopt, :direct, :simulation, :strategy, :generated)
        shared = Budget(4,240.)
        f = venue(shared,shared)
        bid = request(1,1,true,1,80.)
        if entry === :adopt
            place_order!(f.book.bids,bid)
            f.agents[1].orders[1] = bid
        end
        queue = EventCalendar()
        params = merge(f.params,Dict("seed"=>17,"initial_time"=>1,"end_time"=>1,"first_id"=>0))
        rejects(f,bid) do
            if entry === :seed
                seed_order!(f.book,bid,f.agents)
            elseif entry === :adopt
                adopt_book!(f.book,f.agents)
            elseif entry === :direct
                send(f,bid)
            elseif entry === :simulation
                run_simulation(f.agents,f.book,queue,params)
            elseif entry === :strategy
                funded(f,bid)
            else
                cfg = Dict{String,Any}("family"=>"net","seed"=>17,"init_book_sigma"=>0.,
                    "fundamental_price"=>100.,"init_size"=>1,"init_volume"=>1)
                Experiments.fill_book!(f.book,f.agents,cfg)
            end
        end
        @test isnothing(shared.account) && isnothing(f.book.registry) && isempty(queue)
        if entry === :adopt
            @test_throws r"\b1\b.*\b2\b|\b2\b.*\b1\b" adopt_book!(f.book,f.agents)
        end
    end

    @testset "An unfunded trader cannot borrow from a neighbor" begin
        f = venue((0,0.), (100,10_000.))
        poor, rich = f.agents[1], f.agents[2]
        push!(poor.neighbors,(2,1.0))
        for side in (true,false)
            attempt = request(1,1,side,1,100.)
            rejects(f,attempt) do
                send(f,attempt)
            end
        end
        @test f.book.registry === poor.budget.account === rich.budget.account === nothing
        seed_order!(f.book,request(1,2,false,1,100.),f.agents)
        f.sim["last_id"] = 1
        for side in (true,false), kind in ("LIMIT_ORDER","MARKET_ORDER")
            msg = Dict{String,Any}("action"=>kind,"activation_time"=>1,"info"=>2,"is_bid"=>side)
            @test isempty(L.action!(poor, f.book, f.agents, f.params, f.sim, msg, true, L.agent_streams(17,poor)))
            @test balances(f,1) == (0,0,0,0,0,0)
            @test balances(f,2) == (10_000,99,0,1,0,0)
        end
        @test f.sim["last_id"] == 5 && f.book.highest_id == 1
        @test isempty(f.sim["events"]) && isempty(f.sim["snapshots"]) && only(f.book.asks[100.]).id == 1
    end

    @testset "Unfunded manual openings are atomic" for policy in (:general,:increasing), bid in (false,true)
        # Two 2-unit lots. The first owner's endowment falls short by one
        # cent or one share. A wealthy second owner may not cover the gap.
        endowment = bid ? (0,399.99) : (3,0.)
        for raw in (false,true)
            f = venue(endowment,(100,10_000.); policy)
            first_lot, second_lot = [request(id,1,bid,2,100.) for id in 1:2]
            if raw
                for o in (first_lot, second_lot)
                    place_order!(bid ? f.book.bids : f.book.asks, o)
                    f.agents[1].orders[o.id] = o
                end
                rejects(f) do
                    adopt_book!(f.book,f.agents)
                end
                @test all(isnothing(a.budget.account) for a in values(f.agents))
                owner = f.agents[1]
                if bid
                    owner.budget.money = 400.
                else
                    owner.budget.shares = 4
                end
                adopt_book!(f.book,f.agents)
                @test balances(f,1) == (bid ? (0,0,400,0,0,0) : (0,0,0,4,0,0))
            else
                too_big = request(1,1,bid,4,100.)
                rejects(f,too_big) do
                    seed_order!(f.book,too_big,f.agents)
                end
                @test isnothing(f.book.registry) && isnothing(f.agents[1].budget.account)
                seed_order!(f.book,first_lot,f.agents)
                rejects(f,second_lot) do
                    seed_order!(f.book,second_lot,f.agents)
                end
                @test balances(f,1) == (bid ? (19999//100,0,200,0,0,0) : (0,1,0,2,0,0))
                seed_order!(f.book,request(2,1,bid,1,100.),f.agents)
            end
            @test [o.id for o in (bid ? f.book.bids : f.book.asks)[100.]] == [1,2]
            @test balances(f,2) == (10_000,100,0,0,0,0)
        end
    end

    @testset "Opening debits retain finer cash and binary precision" begin
        for (tick,cash,price,start,unit) in ((0.05,100.08,100.05,10008//100,10005//100),
                (0.001,1.0005,1.,10005//10000,1),
                (0.,450.45,90.09,Q(450.45),Q(90.09)),
                (0.,1.,nextfloat(0.),Q(1),Q(nextfloat(0.))))
            f = venue((0,cash); tick)
            n = price == 90.09 ? 4 : 1
            bid = request(1,1,true,n,price)
            seed_order!(f.book,bid,f.agents)
            @test balances(f,1) == (start-n*unit,0,n*unit,0,0,0)
            if price == 90.09
                # The exact stored binary cash cannot fund a fifth unit.
                extra = request(2,1,true,1,price)
                rejects(f,extra) do
                    seed_order!(f.book,extra,f.agents)
                end
            end
            cancel(f,bid)
            @test balances(f,1) == (start,0,0,0,0,0)
            price == nextfloat(0.) && @test L.iswide(f.agents[1].budget.account.free_cash)
        end
    end

    @testset "Opening commitments and external flows" for raw in (false,true)
        first_owner, second_owner = Budget(4,240.), Budget(4,240.)
        f = venue(first_owner,second_owner,(4,240.),nothing)
        bid, ask = request(1,1,true,3,80.), request(2,2,false,4,90.)
        for o in (bid,ask)
            if raw
                place_order!(o.is_bid ? f.book.bids : f.book.asks, o)
                f.agents[o.agent].orders[o.id] = o
            else
                seed_order!(f.book,o,f.agents)
            end
        end
        raw && adopt_book!(f.book,f.agents)
        @test f.agents[1].budget === first_owner && f.agents[2].budget === second_owner
        @test first_owner.account !== second_owner.account
        @test balances(f,1) == (0,4,240,0,0,0)
        @test balances(f,2) == (240,0,0,4,0,0)
        @test balances(f,3) == (240,4,0,0,0,0) && isnothing(balances(f,4))
        @test isempty(f.sim["events"]) && isempty(f.sim["snapshots"])
        rejects(f) do
            adopt_book!(f.book,f.agents)
        end
        # Two external fills leave partial orders. The aggressor gets price improvement.
        credit = only(send(f,request(3,4,false,1,75.)))
        @test balances(f,1) == (0,4,160,0,0,1)
        settle(f,credit)
        credit = only(send(f,request(4,4,true,1,95.)))
        @test balances(f,2) == (240,0,0,3,90,0)
        settle(f,credit)
        reduce_to(f,bid,1)
        reduce_to(f,ask,1)
        @test balances(f,1) == (80,5,80,0,0,0)
        @test balances(f,2) == (330,2,0,1,0,0)
        cancel(f,bid)
        cancel(f,ask)
        @test balances(f,1) == (160,5,0,0,0,0)
        @test balances(f,2) == (330,3,0,0,0,0)
        @test balances(f,3) == (240,4,0,0,0,0)
    end

    @testset "One authenticated credit per fill" for self in (false,true)
        function pending()
            state = venue((2,self ? 200. : 0.),(0,200.))
            send(state,request(1,1,false,2,100.))
            return state, [only(send(state,request(i,self ? 1 : 2,true,1))) for i in 2:3]
        end
        f, credits = pending()
        other, foreign = pending()
        @test f.book !== other.book && f.agents[1].budget !== other.agents[1].budget
        @test credits == foreign && all(x !== y for (x,y) in zip(credits,foreign))
        a,b = credits
        @test_throws ArgumentError settle_update!(Book("ABC",0.01),f.agents[1],a)
        @test isempty(f.agents[1].orders) && L.pending_credits(f.book) == 2
        @test balances(f,1) == (0,self ? 2 : 0,0,0,200,0)
        @test balances(f,2) == (self ? (200,0,0,0,0,0) : (0,2,0,0,0,0))
        @test [c["order_size"] for c in credits] == [1,0]
        for bad in (copy(a),deepcopy(b),first(foreign))
            rejects(f) do
                settle(f,bad)
            end
        end
        rejects(f) do
            settle(f,a,f.agents[2])
        end
        for (key,value) in (("recipient",2),("order_id",8),("exec_price",101.),("exec_size",2),
                            ("order_size",0),("is_bid",true),("activation_time",2),
                            ("activation_priority",1),("book","XYZ"),("action","OTHER"))
            old = a[key]
            a[key] = value
            rejects(f) do
                settle(f,a,f.agents[1])
            end
            a[key] = old
        end
        settles_later = request(4,1,true,1,100.)
        rejects(f,settles_later) do
            send(f,settles_later)
        end
        settle(f,a)
        @test balances(f,1) == (100,self ? 2 : 0,0,0,100,0)
        rejects(f) do
            settle(f,a)
        end
        send(f,settles_later)
        settle(f,b)
        @test balances(f,1) == (100,self ? 2 : 0,100,0,0,0)
        @test L.pending_credits(f.book) == 0 && L.pending_credits(other.book) == 2
    end

    @testset "Wide claims compare by value but settle by identity" begin
        function promoted_claim()
            state = venue((1,0.),(0,1.); tick=0.0)
            send(state,request(1,1,false,1,nextfloat(0.)))
            return state, only(send(state,request(2,2,true,1)))
        end
        left,u = promoted_claim()
        right,v = promoted_claim()
        @test isequal(final_state(left),final_state(right))
        @test_throws ArgumentError settle(left,v)
        settle(left,u)
        @test !isequal(final_state(left),final_state(right))
        settle(right,v)
        @test isequal(final_state(left),final_state(right))
    end

    @testset "Release follows validation and live size" for bid in (false,true)
        f = venue((5,500.),(5,500.))
        first = request(1,1,bid,5,100.)
        second = request(2,2,bid,1,100.)
        send(f,first)
        send(f,second)
        @test isnothing(funded(f,request(3,1,bid,1,100.)))
        settle(f,only(send(f,request(4,2,!bid,1))))
        level = (bid ? f.book.bids : f.book.asks)[100.]
        @test [o.id for o in level] == [1,2]
        @test balances(f,1) == (bid ? (0,6,400,0,0,0) : (600,0,0,4,0,0))
        alias = MarketOrder(first.size, !bid, 5, 2, "ABC")
        for bad in (alias, request(2,2,!bid,1), request(5,2,!bid,1,100.001))
            rejects(f,bad) do
                send(f,bad)
            end
        end
        for change in (cancel, (f,o,a) -> reduce_to(f,o,2,a))
            for (o,owner) in ((deepcopy(first),1),(first,2))
                rejects(f,o) do
                    change(f,o,f.agents[owner])
                end
            end
            f.params["levels"] = 0
            rejects(f,first) do
                change(f,first,f.agents[1])
            end
            f.params["levels"] = 2
        end
        reduce_to(f,first,2)
        @test [o.id for o in level] == [2,1]
        @test balances(f,1) == (bid ? (200,6,200,0,0,0) : (600,2,0,2,0,0))
        cancel(f,first)
        @test balances(f,1) == (bid ? (400,6,0,0,0,0) : (600,4,0,0,0,0))
        rejects(f,first) do
            cancel(f,first)
        end
        rejects(f,first) do
            reduce_to(f,first,1)
        end
        @test [e.size for e in f.sim["events"] if e.type in (2,3)] == [2,2]
    end

    @testset "Binding cannot be replaced or reset" begin
        f = venue((1,0.),nothing)
        a = f.agents[1]
        ask = request(1,1,false,1,100.)
        send(f,ask)
        @test_throws ArgumentError a.budget.money = 100.
        @test_throws ArgumentError a.budget.shares = 100
        fake = NetTrader(1, a.orders, a.neighbors, a.info_rate, a.limit_rate, a.market_rate,
                         a.cancel_rate, a.sigma, a.size, a.size_sigma, Budget(9,900.))
        rejects(f,ask) do
            cancel(f,ask,fake)
        end
        for substitute in (fake, Trader{Integer}(1,a.orders))
            f.agents[1] = substitute
            rejects(f,ask) do
                cancel(f,ask,a)
            end
            bad = request(2,1,true,1)
            rejects(f,bad,Union{ArgumentError,ErrorException}) do
                send(f,bad)
            end
            f.agents[1] = a
        end
        @test isnothing(fake.budget.account)
        reply = only(send(f,request(2,2,true,1)))
        rejects(f) do
            settle(f,reply,fake)
        end
        other = venue(a.budget)
        rejects(other) do
            adopt_book!(other.book,other.agents)
        end
        settle(f,reply)
        @test balances(f,1) == (100,0,0,0,0,0)
    end

    @testset "All cumulative overflow checks precede mutation" begin
        f = venue((0,1.),(1,1.),(0,1e-38))
        rejects(f,nothing,OverflowError) do
            adopt_book!(f.book,f.agents)
        end
        @test all(isnothing(a.budget.account) for a in values(f.agents))
        for raw in (true,false)
            f = venue((typemax(Int),1.), (1,0.))
            ask = request(1,1,false,1,1.)
            if raw
                place_order!(f.book.asks, ask)
                f.agents[1].orders[1] = ask
            end
            rejects(f,ask,OverflowError) do
                raw ? adopt_book!(f.book,f.agents) : seed_order!(f.book,ask,f.agents)
            end
            @test isnothing(f.book.registry) && isnothing(f.agents[1].budget.account)
        end

        # Both totals fit once. Counting commitments again would overflow
        # shares on the first order and decimal units on the second.
        f = venue((typemax(Int),1.),(0,1e-38))
        seed_order!(f.book,request(1,1,false,1,1.5),f.agents)
        seed_order!(f.book,request(2,1,true,1,1.),f.agents)
        @test balances(f,1) == (0,typemax(Int)-1,1,1,0,0)
        @test balances(f,2) == (1//big(10)^38,0,0,0,0,0)
        cancel(f,f.agents[1].orders[2])
        cancel(f,f.agents[1].orders[1])
        @test balances(f,1) == (1,typemax(Int),0,0,0,0)

        # A mixed book can import resources. Each sale alone would fit. A
        # second credit cannot be represented, even while the first is pending.
        f = venue((2,1.),(0,1e-38),nothing)
        send(f,request(1,1,false,1,0.50))
        send(f,request(2,1,false,1,0.51))
        buy = request(3,3,true,2)
        rejects(f,buy,OverflowError) do
            send(f,buy)
        end
        msg = only(send(f,request(3,3,true,1)))
        @test balances(f,1) == (1,0,0,1,1//2,0)
        buy = request(4,3,true,1)
        rejects(f,buy,OverflowError) do
            send(f,buy)
        end
        settle(f,msg)
        send(f,request(4,1,true,1,0.49))
        # Free cash plus the proceeds fits, but the bid is still refundable.
        buy = request(5,3,true,1)
        rejects(f,buy,OverflowError) do
            send(f,buy)
        end
        cancel(f,f.agents[1].orders[4])
        @test balances(f,1) == (3//2,0,0,1,0,0)

        f = venue((typemax(Int)-1,10.),nothing)
        for id in 1:2
            send(f,request(id,1,true,1,Float64(id)))
        end
        sale = request(3,2,false,2)
        rejects(f,sale,OverflowError) do
            send(f,sale)
        end
        msg = only(send(f,request(3,2,false,1)))
        sale = request(4,2,false,1)
        rejects(f,sale,OverflowError) do
            send(f,sale)
        end
        settle(f,msg)
        @test balances(f,1) == (7,typemax(Int),1,0,0,0)
    end

    @testset "Shortcut still checks share capacity and preserves the original claim" begin
        # The limit would cover both asks, but an unrestricted seller can
        # import more shares than a constrained buyer can represent.
        f = venue((typemax(Int)-1,210.),nothing)
        for id in 1:2
            send(f,request(id,2,false,1,100.))
        end
        bid = request(3,1,true,2,105.)
        rejects(f,bid,OverflowError) do
            send(f,bid)
        end
        @test only(send(f,request(3,1,true,1,105.)))["order_id"] == 1
        @test balances(f,1) == (110,typemax(Int),0,0,0,0)

        # A run can enter a previously bound book. Entry neither spends a
        # credit held by the direct caller nor fabricates new reserves.
        g = venue((2,0.),(0,100.))
        seed_order!(g.book,request(1,1,false,2,100.),g.agents)
        reply = only(send(g,request(2,2,true,1)))
        params = merge(g.params,Dict("initial_time"=>1,"end_time"=>1,"first_id"=>2))
        before = capture(g,nothing)
        run_simulation(g.agents,g.book,EventCalendar(),params)
        after = capture(g,nothing)
        @test isequal(before.state,after.state) && all(x===y for (x,y) in zip(before.refs,after.refs))
        @test balances(g,1) == (0,0,0,1,100,0)
        settle(g,reply)
        @test balances(g,1) == (100,0,0,1,0,0)
    end

    @testset "Only the executable prefix can import assets" for tick in (0.01, 0.0)
        top = typemax(Int)
        # One reserved share and one pending share must both count. Start
        # the later sweep at an unrestricted pair and revisit the same
        # funded buyer across levels, with a second FIFO lot in between.
        f = venue((top-2,20.), nothing, nothing; tick, policy=:increasing)
        send(f,request(1,1,false,1,5.))
        send(f,request(2,1,true,1,4.))
        pending = only(send(f,request(3,3,false,1)))
        for (i,who,p) in ((4,2,3.), (5,1,2.), (6,2,2.), (7,1,1.))
            send(f,request(i,who,true,1,p))
        end
        @test balances(f,1) == (13,top-3,3,1,0,1)
        sweep = request(8,3,false,4)
        rejects(f,sweep,OverflowError) do
            funded(f,sweep)
        end
        # At limit 2 the fourth unit rests. This request reuses the ID.
        replies = send(f,request(8,3,false,4,2.))
        @test [m["order_id"] for m in replies] == [4,5,6]
        @test get_size(f.agents[3].orders[8]) == 1
        @test balances(f,1) == (13,top-3,1,1,0,2)
        @test pending_credits(f.book) == 2
        settle(f,pending)
        foreach(m -> settle(f,m),replies)
        @test pending_credits(f.book) == 0
        rejects(() -> settle(f,pending),f)
        cancel(f,f.agents[1].orders[1])
        @test balances(f,1) == (13,top,1,0,0,0)

        # A self-fill conserves shares but cannot hide a later inflow.
        # With three cash the last unit is unaffordable, with six it overflows.
        for cash in (3.,6.)
            g = venue((top-1,cash), nothing; tick)
            for i in 1:3
                send(g,request(i,i==1 ? 1 : 2,false,1,Float64(i)))
            end
            buy = request(4,1,true,3)
            if cash == 6.
                rejects(g,buy,OverflowError) do
                    send(g,buy)
                end
                buy = request(4,1,true,2)
            else
                rejects(() -> send(g,buy),g,buy)
            end
            replies = funded(g,buy)
            @test [m["order_id"] for m in replies] == [1,2]
            @test balances(g,1) == (cash-3,top,0,0,1,0)
            foreach(m -> settle(g,m),replies)
            @test balances(g,1) == (cash-2,top,0,0,0,0)
            @test g.book.best_ask == 3.
        end
    end

    @testset "Mixed seller at the monetary boundary" begin
        # With scale 10^38 the largest whole-cent balance is 1.70.
        # A prior bid remains refundable while the seller exports shares.
        for passive in (true,false)
            f = venue((3,1.65),(0,1e-38),nothing)
            send(f,request(1,1,true,1,0.01))
            if passive
                send(f,request(2,1,false,1,0.02))
                send(f,request(3,1,false,2,0.03))
            else
                send(f,request(2,3,true,1,0.03))
                send(f,request(3,3,true,2,0.02))
            end
            who = passive ? 3 : 1
            o = request(4,who,passive,3)
            rejects(f,o,OverflowError) do
                send(f,o)
            end
            replies = send(f,request(4,who,passive,2))
            @test [m["order_size"] for m in replies] == [0,1]
            @test pending_credits(f.book) == (passive ? 2 : 0)
            foreach(m -> settle(f,m),replies)
            cancel(f,f.agents[1].orders[1])
            @test balances(f,1) == (17//10,passive ? 0 : 1,0,passive ? 1 : 0,0,0)
        end

        # No fixed monetary ceiling on the binary path.
        f = venue((2,0x1p64),nothing; tick=0.)
        send(f,request(1,1,false,2,0.25))
        msg = only(send(f,request(2,2,true,2)))
        @test balances(f,1) == (big(2)^64,0,0,0,1//2,0)
        settle(f,msg)
        @test balances(f,1) == (big(2)^64 + 1//2,0,0,0,0,0)
    end

    @testset "Passive sale at the terminal timestamp" begin
        # A buyer pays the seller, who can then spend the proceeds at T.
        # Distinct decision priorities remove any dependence on legacy ties.
        for mode in (:random,:fifo,:legacy,:typed), stop in (2,3), depth in (-1,0,2)
            f = venue((1,0.), (0,100.); depth,policy=:increasing)
            seed_order!(f.book,request(1,1,false,1,100.),f.agents)
            queue = mode == :legacy ? PriorityQueue() : mode == :typed ?
                PriorityQueue{Dict{String,Any},Tuple{Int,Int}}() : EventCalendar()
            params = f.params
            params["initial_time"], params["end_time"], params["first_id"] = 1,stop,1
            params["fundamental_dynamics"] = fill(100., stop)
            if queue isa EventCalendar
                params["scheduler"] = Dict("tie_break"=>string(mode), "agent_priority"=>Dict("NetTrader"=>1))
            end
            L.add_new_msgs!(queue,Dict[
                Dict{String,Any}("action"=>action, "recipient"=>owner, "activation_time"=>2,
                                 "activation_priority"=>p, "info"=>3-owner, "is_bid"=>true)
                for (p,owner,action) in ((1,2,"MARKET_ORDER"),(2,1,"LIMIT_ORDER"))])
            trace = Tuple[]
            function observe(stage,msg,added,remaining)
                stage == :processed && push!(trace,(msg["action"],balances(f,1),L.pending_credits(f.book)))
            end
            result = L._run_simulation(f.agents,f.book,queue,params,observe)
            @test trace == [("MARKET_ORDER",(0,0,0,0,100,0),1), ("UPDATE_ORDER",(100,0,0,0,0,0),0),
                            ("LIMIT_ORDER",(0,0,100,0,0,0),0)]
            @test result["current_time"] == stop && result["last_id"] == 3
            @test balances(f,2) == (0,1,0,0,0,0)
            depth >= 0 && @test [e.type for e in result["events"]] == [4,0,1]
            depth > 0 && @test length(result["snapshots"]) == 3
        end
    end

    @testset "A self-fill cannot fund a later lot of the same sweep" begin
        f = venue((2,200.), (1,0.))
        for (i,id) in enumerate((1,2,1))
            send(f,request(i,id,false,1,100.))
        end
        buy = request(4,1,true,3)
        rejects(f,buy) do
            send(f,buy)
        end
        updates = funded(f,buy)
        @test [msg["order_id"] for msg in updates] == [1,2]
        @test balances(f,1) == (0,2,0,1,100,0)
        @test balances(f,2) == (0,0,0,0,100,0)
        foreach(msg -> settle(f,msg), updates)
        @test balances(f,1) == (100,2,0,1,0,0) && balances(f,2) == (100,0,0,0,0,0)
        @test only(f.book.asks[100.]).id == 3
    end

    # Compare against 1.4a's settled-by-value market. Deduct credits still
    # in flight from its free balances. R.check rebuilds each owner's totals
    # from signed executions and verifies cash and stock conservation separately.
    function agrees(f, m, pending=(), aggressive_buy=false)
        R.check(m)
        @assert L.pending_credits(f.book) == length(pending)
        @assert f.book.highest_id == maximum(m.used; init=0)
        @assert isnothing(f.book.accepted_ids) || f.book.accepted_ids == m.used
        for id in keys(m.accounts)
            a = R.balance(m,id)
            due = filter(x -> x.owner == id, pending)
            cash = aggressive_buy ? sum((x.qty*x.price for x in due); init=0) : 0
            shares = aggressive_buy ? 0 : sum((x.qty for x in due); init=0)
            @assert a.cash >= cash && a.shares >= shares
            @assert balances(f,id) == (a.cash-cash, a.shares-shares, a.reserved_cash,
                                       a.reserved_shares, cash, shares)
            @assert Set(keys(f.agents[id].orders)) == Set(o.id for o in m.live if o.owner == id)
        end
        for (bid,side) in ((true,f.book.bids),(false,f.book.asks))
            levels = Set(Float64(o.price) for o in m.live if o.bid == bid)
            @assert Set(keys(side)) == levels
            best = isempty(levels) ? NaN : (bid ? maximum : minimum)(levels)
            @assert isequal(bid ? f.book.best_bid : f.book.best_ask, best)
            for (p,level) in side
                actual = [(o.id,o.agent,get_size(o)) for o in level]
                expected = [(o.id,o.owner,o.qty) for o in m.live if o.bid == bid && Float64(o.price) == p]
                @assert actual == expected
                @assert all(o === f.agents[o.agent].orders[o.id] for o in level)
            end
        end
        return true
    end
    @testset "Funded opening and every activation ($mode, $depth)" for mode in
            (:random,:fifo,:legacy), depth in (-1,0,2)
        # Two competing buyers first lift four units, then sell into two
        # resting bids at T. Each buyer's market sale can expire in part.
        f = venue((2,99.), (2,99.), (0,300.), (0,300.); depth, policy=:increasing)
        m = R.Market(Dict(1=>(99,2), 2=>(99,2), 3=>(300,0), 4=>(300,0)))
        for id in 1:4
            owner, bid = mod1(id,2), id > 2
            p, n = bid ? (99,1) : (100,2)
            R.submit!(m,id,owner,bid,n,p; seed=true)
            seed_order!(f.book,request(id,owner,bid,n,Float64(p)),f.agents)
        end
        @test agrees(f,m)
        params = merge(f.params,Dict("seed"=>17,"initial_time"=>1,"end_time"=>2,"first_id"=>4))
        q = mode == :legacy ? PriorityQueue() : EventCalendar()
        if q isa EventCalendar
            params["scheduler"] = Dict("tie_break"=>string(mode))
        end
        L.add_new_msgs!(q, Dict[
            Dict{String,Any}("action"=>"MARKET_ORDER","activation_time"=>t,"activation_priority"=>2,
                             "recipient"=>owner,"info"=>1,"is_bid"=>(t==1))
            for t in 1:2 for owner in 3:4])
        due = NamedTuple[]
        buyers = Int[]
        sellers = Int[]
        observe = function(stage,msg,added,remaining)
            stage === :processed || return
            bid = msg["activation_time"] == 1
            if msg["action"] == "MARKET_ORDER"
                @test isempty(due) && msg["is_bid"] == bid
                owner = msg["recipient"]
                push!(bid ? buyers : sellers, owner)
                ref = R.submit!(m,4+length(buyers)+length(sellers),owner,bid,10)
                append!(due,ref.fills)
            else
                @test msg["action"] == "UPDATE_ORDER"
                i = only(findall(x -> x.id == msg["order_id"], due))
                mode == :legacy || @test i == 1
                x = popat!(due,i)
                @test (msg["recipient"],msg["order_size"],msg["exec_price"],msg["exec_size"]) ==
                      (x.owner,x.left,x.price,x.qty)
            end
            @test agrees(f,m,due,bid)
        end
        result = L._run_simulation(f.agents,f.book,q,params,observe)
        @test isempty(due) && length(m.fills) == 5 && result["last_id"] == 8
        @test sort(buyers) == sort(sellers) == [3,4]
        @test isnan(f.book.best_bid) && isnan(f.book.best_ask)
        if depth >= 0
            @test count(e -> e.type == 4,result["events"]) == 5
            @test sum(e.size for e in result["events"] if e.type == 0) == 2
        end
        depth > 0 && @test length(result["snapshots"]) == 9
    end

    # Exhaustive unit costs on tiny books. No division or funding helpers.
    function enumerate_size(m, owner, bid, n, limit)
        a = m.accounts[owner]
        bid || return min(n,a.shares)
        units = sort!([o.price for o in m.live if !o.bid && (isnothing(limit) || o.price <= limit)
                       for _ in 1:o.qty])
        isnothing(limit) || append!(units, fill(limit,n))
        fits(q) = sum(units[1:q]; init=0) <= a.cash
        return maximum(filter(fits, 0:min(n,length(units))))
    end
    @testset "Independent decision stream $seed" for (seed,tick,policy) in
            ((1402,0.01,:increasing), (1403,0.0,:general))
        rng = Xoshiro(seed)
        f = venue((5,300.),(5,300.),(5,300.); tick, policy)
        adopt_book!(f.book,f.agents)
        m = R.Market(Dict(id=>(300,5) for id in 1:3))
        for id in 1:64
            f.sim["current_time"] = cld(id,2)
            if !isempty(m.live) && rand(rng) < 0.3
                o = rand(rng,m.live)
                handle = f.agents[o.owner].orders[o.id]
                if o.qty >= 2 && rand(rng,Bool)
                    n = rand(rng,1:o.qty-1)
                    R.reduce!(m,o.id,o.owner,n)
                    reduce_to(f,handle,n)
                else
                    R.cancel!(m,o.id,o.owner)
                    cancel(f,handle)
                end
            else
                who, bid, n = rand(rng,1:3), rand(rng,Bool), rand(rng,1:6)
                cents = rand(rng, (9999,10000,10001))
                market = rand(rng) < 0.25
                price = market ? nothing : cents/100
                limit = market ? nothing : (iszero(tick) ? Q(price) : Q(cents//100))
                order = request(id,who,bid,n,price)
                cap = enumerate_size(m,who,bid,n,limit)
                ref = R.submit!(m,id,who,bid,n,limit)
                @test cap == ref.submitted
                if cap < n && iseven(id)
                    rejects(f,order) do
                        send(f,order)
                    end
                end
                before = length(f.sim["events"])
                updates = cap == n && isodd(id) ? send(f,order) : funded(f,order)
                if iszero(cap)
                    @test updates === nothing && length(f.sim["events"]) == before
                else
                    @test length(updates) == length(ref.fills)
                    @test get_size(order) == ref.resting + ref.expired == last(f.sim["events"]).size
                    for (i,reply) in enumerate(updates)
                        x = ref.fills[i]
                        @test (reply["order_id"],reply["recipient"],reply["exec_size"],
                               reply["exec_price"],reply["order_size"],reply["is_bid"]) ==
                              (x.id,x.owner,x.qty,Float64(x.price),x.left,!bid)
                        @test agrees(f,m,ref.fills[i:end],bid)
                        settle(f,reply)
                    end
                end
            end
            @test agrees(f,m)
        end
    end
end
