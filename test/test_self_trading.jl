include("../benchmark/self_trading.jl")

@testset "Self-trading by aggressive order" begin
    # X and Y share a group. Keep two additional groups to check zero-activity rows.
    groups = [Dict("label" => "NoiseTrader(1)", "count" => 2),
              Dict("label" => "NoiseTrader(2)", "count" => 1),
              Dict("label" => "Chartist(1)", "count" => 1)]
    function sweep(sellers; price=102.0, followups=())
        agents = Dict{Int,Agent}(i => NoiseTrader(i, 2.0, 3.0, 4.0, 1.0, 2, 0.1) for i in 1:3)
        agents[4] = Chartist(4, 2.0, 3.0, 1.0, 0.1, 5, 2, 0.1)
        book = Book("ABC", 0.0)
        sim = Dict{String,Any}("current_time" => 1, "events" => Event[])
        params = Dict("save_events" => false, "snapshots" => false)
        for (id, p, q, owner) in zip((41, 7, 50), (101.0, 101.0, 102.0), (2, 3, 4), sellers)
            pass_order!(book, LimitOrder(p, q, false, id, owner, "ABC"), agents, sim, params)
        end
        pass_order!(book, LimitOrder(99.0, 1, true, 6, 2, "ABC"), agents, sim, params)
        initial = SelfTrading.seeded_owners(book)
        params["save_events"] = true
        pass_order!(book, LimitOrder(price, 6, true, 81, 1, "ABC"), agents, sim, params)
        for order in followups
            pass_order!(book, order, agents, sim, params)
        end
        return sim["events"], initial
    end

    events, initial = sweep((1, 2, 1))
    @test [e.type for e in events] == [4, 4, 4, 1]
    rows = SelfTrading.analyse(events, initial, groups)
    mixed = only(rows.cases)
    @test (mixed.fills, mixed.self_fills, mixed.units, mixed.self_units) == (3, 2, 6, 3)
    @test (mixed.self_fill_pct, mixed.self_unit_pct) == (200 / 3, 50)
    @test (mixed.aggressive_orders, mixed.any_self, mixed.only_self, mixed.mixed) == (1, 1, 0, 1)
    @test mixed.any_self_pct == 100
    @test [r.fills for r in rows.families] == [3, 0]
    @test [r.fills for r in rows.groups] == [3, 0, 0]
    @test [r.share_self_fills_pct for r in rows.groups] == [100, 0, 0]
    @test rows.groups[2].self_unit_pct == "unavailable"
    @test rows.families[1].share_self_units_pct == 100

    external = only(SelfTrading.analyse(sweep((2, 2, 2))..., groups).cases)
    @test (external.fills, external.any_self, external.self_unit_pct) == (3, 0, 0)
    @test external.share_self_fills_pct == "unavailable"
    own = only(SelfTrading.analyse(sweep((1, 1, 1))..., groups).cases)
    @test (own.only_self, own.mixed, own.self_unit_pct) == (1, 0, 100)
    empty = only(SelfTrading.analyse(sweep((1, 2, 1); price=100.0)..., groups).cases)
    @test empty.fills == empty.units == empty.aggressive_orders == 0
    @test empty.self_fill_pct == empty.self_unit_pct == empty.any_self_pct == "unavailable"
    @test only(SelfTrading.analyse(nothing, initial, groups).cases).fills == "unavailable"

    # Two more aggressors share the remaining three at 102. The last has a remainder.
    more = (MarketOrder(1, true, 54, 4, "ABC"), MarketOrder(3, true, 22, 3, "ABC"))
    breakdown = SelfTrading.analyse(sweep((1, 2, 4); followups=more)..., groups)
    total = only(breakdown.cases)
    @test (total.fills, total.self_fills, total.units, total.self_units) == (5, 2, 9, 3)
    @test (total.aggressive_orders, total.only_self, total.mixed, total.any_self_pct) == (3, 1, 1, 200 / 3)
    @test [r.fills for r in breakdown.groups] == [3, 1, 1]
    @test [r.share_self_fills_pct for r in breakdown.groups] == [50, 0, 50]
    @test [r.share_self_units_pct for r in breakdown.families] == [200 / 3, 100 / 3]

    # Missing seeded owner, identical order IDs, unknown agent and wrong owner.
    @test_throws ErrorException SelfTrading.analyse(events, Dict{Int,Int}(), groups)
    for (passive, owner) in ((81, 1), (41, 5), (41, 2))
        invalid = copy(events)
        invalid[1] = Event(1, 4, passive, 2, 101.0, false, owner, 81, 1)
        @test_throws ErrorException SelfTrading.analyse(invalid, initial, groups)
    end
end
