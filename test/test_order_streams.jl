include("matching/checks.jl")

@testset "Ordered requests against a flat reference book" begin
    M = MatchingChecks
    limit(id, owner, bid, p, q) = M.Request(:limit, 1, id, owner, bid, p, q)
    market(id, owner, bid, q) = M.Request(:market, 1, id, owner, bid, 0.0, q)
    function change(s, kind, id, qty=0)
        c = only(r.order for r in s.model.live if r.order.id == id)
        M.step!(s, M.Request(kind, 1, id, c.owner, c.bid, c.price, qty))
    end
    line(side, p) = haskey(side, p) ? [(o.id, o.agent, get_size(o)) for o in side[p]] : []
    function seeded(buy; owners=(1, 2, 3))
        s = M.fixture(0, -1)
        p(x) = buy ? x : 200.0 - x
        for (id, owner, price, qty) in zip((41, 7, 50), owners, (101, 101, 102), (2, 3, 4))
            M.step!(s, limit(id, owner, !buy, p(Float64(price)), qty))
        end
        M.step!(s, limit(18, 4, buy, p(99.0), 8))
        s.params["save_events"] = s.params["snapshots"] = true
        s.params["levels"] = 5
        return s
    end

    # Expected quantities at each of the three pre-existing passive orders.
    cases = [
        (1, 100, Tuple{Int,Int}[],            (2, 3, 4), 1),
        (4, 101, [(41,2), (7,2)],             (0, 1, 4), 0),
        (5, 101, [(41,2), (7,3)],             (0, 0, 4), 0),
        (6, 101, [(41,2), (7,3)],             (0, 0, 4), 1),
        (6, 102, [(41,2), (7,3), (50,1)],     (0, 0, 3), 0),
        (10,  0, [(41,2), (7,3), (50,4)],     (0, 0, 0), 1),
    ]
    @testset "Hand calculation, buy=$buy" for buy in (true, false)
        p(x) = Float64(buy ? x : 200-x)
        for (qty, price, fills, (a,b,c), remainder) in cases
            s = seeded(buy)
            passive, own = buy ? (s.book.asks, s.book.bids) : (s.book.bids, s.book.asks)
            before = M.final_state(s)
            if price == 102
                originals = [s.agents[1].orders[41], s.agents[2].orders[7], s.agents[3].orders[50]]
                @test get_size.(originals) == [2, 3, 4]
            end
            request = price == 0 ? market(81, 5, buy, qty) : limit(81, 5, buy, p(price), qty)
            out = M.step!(s, request)
            if price == 102
                @test get_size.(originals) == [0, 0, 3]
                @test !haskey(passive, p(101))
                @test !haskey(s.agents[1].orders, 41)
                @test !haskey(s.agents[2].orders, 7)
                @test only(passive[p(102)]).size === originals[3].size
                @test s.agents[3].orders[50].size === originals[3].size
            end
            @test [(m["order_id"], m["exec_size"]) for m in out.msgs] == fills
            @test out.remainder == remainder
            @test line(passive, p(101)) == filter(x -> last(x)>0, [(41,1,a), (7,2,b)])
            @test line(passive, p(102)) == (c == 0 ? [] : [(50,3,c)])
            @test line(own, p(99)) == [(18,4,8)]
            @test isequal(buy ? s.book.best_ask : s.book.best_bid,
                          a+b > 0 ? p(101) : c > 0 ? p(102) : NaN)
            if price > 0 && remainder > 0
                @test line(own, p(price)) == [(81,5,remainder)]
            else
                @test isempty(s.agents[5].orders)
            end
            if buy && price == 102
                events = s.sim["events"]
                @test before[6][1][2] == [(41,1,"ABC",101.0,false,2), (7,2,"ABC",101.0,false,3)]
                @test [e.type for e in events] == [4,4,4,1]
                @test [m["exec_price"] for m in out.msgs] == [101,101,102]
                @test [m["order_size"] for m in out.msgs] == [0,0,3]
                @test length(s.sim["snapshots"]) == 4
                @test [snap.ask_volumes[1] for snap in s.sim["snapshots"]] == [3,4,3,3]
                lastrow = last(events)
                @test lastrow.size == 0
                @test lastrow.size + sum(e.size for e in events if e.type == 4 &&
                    (e.cross_order, e.cross_agent) == (lastrow.order_id, lastrow.agent_id)) == 6
            end
        end
    end

    @testset "One-sided, singleton, restoration and self fills" for buy in (true, false)
        s = M.fixture()
        @test M.step!(s, market(10, 2, buy, 2)).remainder == 2
        M.step!(s, limit(3, 1, !buy, 100.0, 3))
        @test M.step!(s, market(1, 2, !buy, 5)).remainder == 5
        @test M.step!(s, limit(87, 1, buy, 100.0, 3)).remainder == 0
        @test isnan(s.book.best_bid) && isnan(s.book.best_ask)
        M.step!(s, limit(8, 1, true, 99.0, 2))
        M.step!(s, limit(6, 1, false, 101.0, 2))
        @test mid_price(s.book) == 100.0
        s = seeded(buy; owners=(1, 2, 1))
        out = M.step!(s, market(12, 1, buy, 6))
        @test [m["recipient"] for m in out.msgs] == [1,2,1]
        @test [m["order_id"] for m in out.msgs] == [41,7,50]
    end

    @testset "An unrounded price one Float64 step away is a distinct level" begin
        s = M.fixture()
        M.step!(s, limit(91, 1, false, nextfloat(100.0), 2))
        M.step!(s, limit(92, 1, false, 100.0, 3))
        out = M.step!(s, limit(4, 2, true, 100.0, 5))
        @test only(out.msgs)["order_id"] == 92
        @test (s.book.best_bid, s.book.best_ask) == (100.0, nextfloat(100.0))
        @test out.remainder == 2
    end

    @testset "Reduction loses time priority, partial fill retains it" for amend in (true, false)
        s = M.fixture()
        M.step!(s, limit(41, 1, false, 101.0, 5))
        M.step!(s, limit(7, 2, false, 101.0, 5))
        if amend
            change(s, :reduce, 41, 3)
            @test line(s.book.asks, 101.0) == [(7,2,5),(41,1,3)]
        else
            M.step!(s, market(12, 3, true, 2))
            @test line(s.book.asks, 101.0) == [(41,1,3),(7,2,5)]
        end
        msg = only(M.step!(s, market(8, 3, true, 1)).msgs)
        @test (msg["order_id"], msg["recipient"], msg["order_size"]) ==
              (amend ? (7,2,4) : (41,1,2))
        @test line(s.book.asks, 101.0) == (amend ? [(7,2,4),(41,1,3)] : [(41,1,2),(7,2,5)])
        @test [(e.type,e.order_id,e.size) for e in s.sim["events"][3:end]] ==
              (amend ? [(2,41,3),(4,7,1),(0,8,0)] : [(4,41,2),(0,12,0),(4,41,1),(0,8,0)])
    end

    @testset "Cancel queue position $id" for id in (41, 7, 50)
        s = M.fixture()
        for o in (41, 7, 50)
            M.step!(s, limit(o, 1, true, 99.0, 5))
        end
        M.step!(s, limit(6, 1, true, 98.0, 1))
        M.step!(s, market(9, 2, false, 2))
        change(s, :cancel, id)
        @test last(s.sim["events"]).size == (id == 41 ? 3 : 5)
        @test line(s.book.bids, 99.0) == [(o,1,o == 41 ? 3 : 5) for o in (41,7,50) if o != id]
        for other in (41,7,50)
            other == id || change(s, :cancel, other)
        end
        @test s.book.best_bid == 98.0
        change(s, :cancel, 6)
        @test isnan(s.book.best_bid)
    end

    @testset "Invariant checks reject corruption" begin
        for corrupt in (s -> delete!(s.agents[1].orders, 41),
                        s -> s.agents[6].orders[41] = s.agents[1].orders[41],
                        s -> s.agents[1].orders[41] = deepcopy(s.agents[1].orders[41]),
                        s -> s.book.best_ask = 102.0,
                        s -> empty!(s.book.asks[102.0]),
                        s -> s.agents[1].orders[41].size[] = 0,
                        s -> push!(s.book.asks[101.0], LimitOrder(101.0, 1, false, 41, 3, "ABC")),
                        s -> s.accounts[41].passive += 1)
            s = seeded(true)
            corrupt(s)
            @test_throws ErrorException M.audit(s)
        end
    end

    @testset "Increasing IDs with gaps" begin
        s = M.fixture(0, 5; id_policy=:increasing)
        M.step!(s, limit(2, 1, false, 101.0, 5))
        M.step!(s, limit(4, 1, false, 101.0, 3))
        change(s, :reduce, 2, 2)
        out = M.step!(s, market(7, 1, true, 4))
        @test [msg["order_id"] for msg in out.msgs] == [4, 2]
        change(s, :cancel, 2)
        @test M.step!(s, market(8, 2, true, 1)).remainder == 1
        M.step!(s, limit(10, 2, true, 100.0, 3))
        @test M.step!(s, limit(17, 3, false, 99.0, 4)).remainder == 1
        @test s.book.highest_id == 17 && isnothing(s.book.accepted_ids)
    end

    @testset "Differential seed $seed" for seed in 1:10
        result = M.run_seed(seed, 200)
        @test result.limits + result.markets + result.cancels + result.reductions == 200
        @test min(result.buys, result.sells, result.cancels, result.reductions, result.fills,
                  result.same_time, result.self_fills, result.passive_partial, result.multiple_prices) > 0
    end
end
