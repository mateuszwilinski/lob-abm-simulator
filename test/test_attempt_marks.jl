@testset "Clocks and raw innovations by source attempt" begin
    L = LOBABMSimulator
    # Independent model-rng-v1 oracle for seed 17 and a noncontiguous trader ID.
    stream(role) = Xoshiro(UInt64[0x4c4f4241424d524e, 1, 17, 37, role])
    gap(clock, scale) = ceil(Int, scale * randexp(clock))
    function fixture(a)
        book = Book("ABC", 0.0)
        agents = Dict{Int,Agent}(37 => a, 8 => Trader(8, Dict{Int,LimitOrder}()))
        path = fill(100.0, 1000)
        params = Dict{String,Any}("initial_time"=>3, "fundamental_dynamics"=>path, "save_events"=>false)
        sim = Dict{String,Any}("last_id"=>2, "mid_price"=>copy(path))
        rng = L.agent_streams(17, a)
        firsts = Dict(m["action"] => m for m in L.initiate!(a, book, params, rng))
        records = Tuple[]
        function act(m)
            sim["current_time"] = m["activation_time"]
            return L.action!(a, book, agents, params, sim, m, rng, (x...) -> push!(records, x))
        end
        return (; a, agents, book, path, sim, firsts, records, act, rng)
    end

    @testset "Latent size survives a skipped $family signal" for family in (Chartist, Fundamentalist)
        fresh() = fixture(family(37, 4.0, 5.0, 1.0, 0.01, 2, 10, 1.5))
        start = family === Chartist ? 5 : 3
        skipped, accepted = fresh(), fresh()
        for (f, mid) in ((skipped, 100.0), (accepted, 110.0))
            for (id, bid, price) in ((1, true, mid-1), (2, false, mid+1))
                seed_order!(f.book, LimitOrder(f.book, price, 200, bid, id, 8), f.agents)
            end
            clock, marks = stream(2), stream(5)
            t = start + gap(clock, 5.0)
            msg = f.firsts["MARKET_ORDER"]
            for i in 1:2
                @test msg["activation_time"] == t
                signal, size_z = randn(marks), randn(marks)
                due = t + gap(clock, 5.0)
                replies = f.act(msg)
                @test f.records[i] == (:attempt, 37, "MARKET_ORDER", t, due, (signal, size_z))
                if mid == 100.0
                    @test length(replies) == 1 && f.sim["last_id"] == 2 && f.book.highest_id == 2
                else
                    @test length(replies) == 2 && f.sim["last_id"] == 2+i
                    @test replies[1]["exec_size"] == round(Int, max(1, 10 + 1.5 * size_z))
                    @test replies[1]["order_id"] == (family === Chartist ? 2 : 1)
                end
                msg, t = last(replies), due
            end
            @test msg["activation_time"] == t
            @test rand(copy(f.rng.market_marks), UInt64) == rand(marks, UInt64)
        end
        @test skipped.records == accepted.records

        # Missing quotes and history force the fallback at the exact shock index.
        f = fresh()
        clock, marks = stream(1), stream(4)
        t = start + gap(clock, 4.0)
        f.path[t:end] .= 70.0
        fill!(f.sim["mid_price"], NaN)
        expire, renewal = f.act(f.firsts["LIMIT_ORDER"])
        z, size_z = randn(marks), randn(marks)
        @test f.a.orders[3].price === 70.0 + 0.01 * z
        @test get_size(f.a.orders[3]) == round(Int, max(1, 10 + 1.5 * size_z))
        @test expire["activation_time"] == t+2
        @test renewal["activation_time"] == t+gap(clock, 4.0)
        @test only(f.records) == (:attempt, 37, "LIMIT_ORDER", t, renewal["activation_time"], (z, size_z))
    end

    @testset "Noise clocks and marks" begin
        limit, market = stream(4), stream(5)
        price_z, size_z = randn(limit), randn(limit)
        for (name, role, scale, marks) in (("LIMIT_ORDER", 1, 4.0, (size_z, price_z, rand(limit, Bool))),
                ("MARKET_ORDER", 2, 5.0, (randn(market), rand(market, Bool))), ("CANCEL_ORDER", 3, 6.0, ()))
            f = fixture(NoiseTrader(37, 4.0, 5.0, 6.0, 1.0, 10, 1.5))
            clock = stream(role)
            t = 3 + gap(clock, scale)
            due = t + gap(clock, scale)
            @test only(f.act(f.firsts[name]))["activation_time"] == due
            @test only(f.records) == (:attempt, 37, name, t, due, marks)
        end
    end

    @testset "Maker opening and taker parent plans" begin
        f = fixture(MarketMaker(37, 7.0, 0, 1.0, 2))
        @test only(f.act(f.firsts["LADDER_ORDERS"]))["activation_time"] == 3 + gap(stream(12), 7.0)
        @test only(f.records)[4] == 3
        f = fixture(MarketTaker(37, 7.0, 3, 1.5, 23, 5, 1.0))
        clock, plan = stream(13), stream(14)
        parent, t = f.firsts["BIG_ORDER"], 3 + gap(clock, 7.0)
        for _ in 1:2
            empty!(f.records)
            replies = f.act(parent)
            bid, due, left = rand(plan, Bool), t, 23
            for (i, chunk) in enumerate(replies[1:end-1])
                delay_z, size_z = randn(plan), randn(plan)
                due += round(Int, max(1, 3 + 1.5 * delay_z))
                size = min(left, round(Int, max(1, 5 + size_z)))
                left -= size
                @test (chunk["activation_time"], chunk["chunk"], chunk["is_bid"]) == (due, size, bid)
                @test f.records[i] == (:chunk, 37, "BIG_ORDER", t, due, (delay_z, size_z, size, bid))
            end
            @test left == 0
            due += gap(clock, 7.0)
            @test last(f.records) == (:attempt, 37, "BIG_ORDER", t, due, (bid,))
            parent, t = last(replies), due
            @test parent["activation_time"] == t
        end
    end
end
