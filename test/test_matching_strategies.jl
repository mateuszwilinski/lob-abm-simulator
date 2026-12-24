@testset "Strategy-driven order changes and tick observations" begin
    function fixture(agent; tick=0.25)
        agents = Dict{Int,Agent}(1 => agent, 2 => Trader(2, Dict{Int,LimitOrder}()))
        params = Dict{String,Any}("initial_time" => 5, "fundamental_dynamics" => fill(100.0, 10),
                                  "save_events" => true, "snapshots" => true, "levels" => 5)
        sim = Dict{String,Any}("current_time" => 5, "last_id" => 10, "mid_price" => fill(100.0, 10),
                               "events" => Event[], "snapshots" => Snapshot[])
        return (; book=Book("ABC", tick), agents, params, sim)
    end

    # Rows are (id, price, bid, units, owner) in arrival order, with quantities by value.
    function post!(f, rows)
        for (id, p, bid, n, owner) in rows
            order = LimitOrder(p, n, bid, id, owner, "ABC"; tick_size=f.book.tick_size)
            @test isempty(pass_order!(f.book, order, f.agents, f.sim, f.params))
            f.sim["last_id"] = id
        end
    end

    function check_live(f, rows)
        @test length(f.sim["events"]) == length(f.sim["snapshots"])
        snapshot = last(f.sim["snapshots"])
        for bid in (false, true)
            side = bid ? f.book.bids : f.book.asks
            prices = sort(unique([r[2] for r in rows if r[3] == bid]); rev=bid)
            @test Set(keys(side)) == Set(prices)
            @test isequal(bid ? f.book.best_bid : f.book.best_ask,
                          isempty(prices) ? NaN : first(prices))
            volumes = [sum(r[4] for r in rows if r[2] == p && r[3] == bid) for p in prices]
            padding = 5 - length(prices)
            @test isequal(bid ? snapshot.bid_prices : snapshot.ask_prices, [prices; fill(NaN, padding)])
            @test (bid ? snapshot.bid_volumes : snapshot.ask_volumes) == [volumes; zeros(Int, padding)]
            for (p, queue) in side
                @test [(o.id, o.price, o.is_bid, get_size(o), o.agent) for o in queue] ==
                      [r for r in rows if r[2] == p && r[3] == bid]
                @test all(o -> o === f.agents[o.agent].orders[o.id] && o.symbol == "ABC", queue)
            end
        end
        @test sum(length(a.orders) for a in values(f.agents)) == length(rows)
    end

    # Cancellation order across prices is not prescribed by the strategy.
    function check_cancels(events, rows, time)
        @test sort([(e.order_id, e.price, e.direction, e.size, e.agent_id) for e in events]) ==
              sort([(id, p, bid ? -1 : 1, n, owner) for (id, p, bid, n, owner) in rows])
        @test all(e -> (e.type, e.time, e.cross_order, e.cross_agent) == (3, time, -1, -1), events)
    end

    @testset "Maker replaces a partially filled ladder" begin
        Random.seed!(17)
        maker = MarketMaker(1, 2.0, 1, 0.25, 5)
        f = fixture(maker)
        first_msg = only(LOBABMSimulator.initiate!(maker, f.book, f.params))
        next_msg = only(LOBABMSimulator.action!(maker, f.book, f.agents, f.params, f.sim, first_msg))
        initial = [(11, 100.25, false, 5, 1), (12, 99.75, true, 5, 1),
                   (13, 100.50, false, 5, 1), (14, 99.50, true, 5, 1)]
        check_live(f, initial)
        others = [(15, 101.0, false, 7, 2), (16, 99.0, true, 7, 2)]
        post!(f, others)
        pass_order!(f.book, MarketOrder(2, true, 17, 2, "ABC"), f.agents, f.sim, f.params)
        f.sim["last_id"] = 17
        initial[1] = (11, 100.25, false, 3, 1)
        check_live(f, [initial; others])

        # Requote from the other agent's prices once the old ladder has gone.
        f.sim["current_time"] = next_msg["activation_time"]
        start = length(f.sim["events"]) + 1
        LOBABMSimulator.action!(maker, f.book, f.agents, f.params, f.sim, next_msg)
        events = f.sim["events"][start:end]
        check_cancels(events[1:4], initial, f.sim["current_time"])
        @test [(e.type, e.order_id) for e in events[5:end]] == [(1, id) for id in 18:21]
        replacement = [(18, 101.0, false, 5, 1), (19, 99.0, true, 5, 1),
                       (20, 101.25, false, 5, 1), (21, 98.75, true, 5, 1)]
        check_live(f, [others; replacement])
    end

    @testset "Inconsistent orders, bid=$bid, price filter=$filtered" for bid in (true, false), filtered in (true, false)
        f = fixture(Fundamentalist(1, 2.0, 2.0, 1.0, 0.0, 3, 2, 0.0))
        d = bid ? 1.0 : -1.0
        rows = [(11, 100.0 - d, bid, 2, 1), (12, 100.0, bid, 3, 1),
                (13, 100.0 + d, bid, 4, 1), (14, 100.0 + 2d, !bid, 5, 1),
                (15, 100.0 + 3d, !bid, 6, 1), (16, 100.0 + 2d, !bid, 7, 2)]
        post!(f, rows)
        args = (f.agents[1], f.book, bid, f.params, f.sim)
        if filtered
            LOBABMSimulator.cancel_inconsistent_orders!(args..., 100.0)
        else
            LOBABMSimulator.cancel_inconsistent_orders!(args...)
        end
        keep = filtered ? 2 : 3  # Equality at 100 survives the price filter.
        check_cancels(f.sim["events"][7:end], rows[keep+1:5], 5)
        check_live(f, [rows[1:keep]; rows[6:6]])
    end

    @testset "Stale expiry, $family, filled=$filled" for family in (Fundamentalist, Chartist), filled in (true, false)
        Random.seed!(23)
        agent = family(1, 2.0, 2.0, 1.0, 0.0, 3, 2, 0.0)
        f = fixture(agent)
        msg = Dict("action" => "LIMIT_ORDER", "activation_time" => 5)
        replies = LOBABMSimulator.action!(agent, f.book, f.agents, f.params, f.sim, msg)
        expiry = only(filter(m -> m["action"] == "CANCEL_ORDER", replies))
        @test (expiry["order_id"], expiry["activation_time"]) == (11, 8)
        sibling = [(12, 100.0, false, 4, 1)]
        post!(f, sibling)
        if filled
            pass_order!(f.book, MarketOrder(2, true, 13, 2, "ABC"), f.agents, f.sim, f.params)
            f.sim["last_id"] = 13
        else
            cancel_order!(agent.orders[11], f.book, agent, f.sim, f.params)
        end
        check_live(f, sibling)
        f.sim["current_time"] = 8
        before = deepcopy(f.sim)
        reuse = LimitOrder(100.0, 2, false, 11, 1, "ABC")
        @test_throws "ID" pass_order!(f.book, reuse, f.agents, f.sim, f.params)
        @test reuse.size[] == 2 && !haskey(agent.orders, 11)
        @test isempty(LOBABMSimulator.action!(agent, f.book, f.agents, f.params, f.sim, expiry))
        @test isequal(before, f.sim)
        check_live(f, sibling)
    end

    @testset "Observed Float64 rounding and unrounded midpoints" begin
        # Exact binary ties document the current behaviour. Ambiguous decimal
        # boundaries and possible changes to tie policy are separate questions.
        for (tick, tie, expected) in ((0.25, 100.125, (100.0, 100.0, 100.25)),
                                      (0.25, 100.375, (100.25, 100.5, 100.5)),
                                      (0.01, 100.125, (100.12, 100.12, 100.13)),
                                      (0.01, 100.375, (100.37, 100.38, 100.38)))
            for (p, price) in zip((prevfloat(tie), tie, nextfloat(tie)), expected)
                @test LimitOrder(p, 1, true, 1, 1, "ABC"; tick_size=tick).price == price
                @test LimitOrder(p, 1, true, 1, 1, "ABC"; tick_size=0.0).price == p
            end
        end
        for (tick, ask, midpoint) in ((0.01, 100.01, 100.005), (0.25, 100.25, 100.125))
            f = fixture(Trader(1, Dict{Int,LimitOrder}()); tick)
            post!(f, [(11, 100.0, true, 1, 1), (12, ask, false, 1, 2)])
            @test mid_price(f.book) == midpoint
        end
    end
end
