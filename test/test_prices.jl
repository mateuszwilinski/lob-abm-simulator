@testset "Limit prices and initial liquidity" begin
    LOB = LOBABMSimulator
    traders() = Dict{Int,Agent}(i => Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
    at(p, tick) = LimitOrder(p, 1, true, 1, 1, "ABC"; tick_size=tick).price

    @testset "Tick and price boundaries" begin
        for tick in (-0.01, NaN, Inf, -Inf)
            @test_throws "Tick" Book("ABC", tick)
            @test_throws "Tick" at(100.0, tick)
            cfg = Experiments.resolve(:simple, String[]).config
            cfg["tick_size"] = tick
            @test_throws "tick_size" Experiments.setup(cfg)
        end
        b = Book("XYZ", 0.01)
        @test_throws ErrorException b.tick_size = 0.25
        @test b.tick_size == 0.01
        for p in (0.0, -0.0, -1.0, Inf, -Inf, NaN)
            @test_throws "finite and positive" at(p, 0.0)
            @test_throws "finite and positive" LimitOrder(b, p, 1, false, 1, 1)
        end
        @test_throws "Rounded price" at(0.004, 0.01)
        @test_throws "quotient" at(floatmax(Float64), 0.01)
        @test_throws "resolution" at(1e15, 1.0) # 15 significant digits merge adjacent levels
        @test_throws "resolution" at(1e17, 1.0)
        @test at(nextfloat(0.0), 0.0) === nextfloat(0.0)
        @test at(floatmax(Float64), 0.0) === floatmax(Float64)
        @test LimitOrder(b, 100.006, 1, true, 1, 1).symbol == "XYZ"
    end

    @testset "Nearest ticks and exact boundaries" begin
        for (tick, tie, expected) in ((0.01, 100.005, (100.0, 100.0, 100.0)),
                                      (0.01, 100.015, (100.01, 100.02, 100.02)),
                                      (0.05, 100.025, (100.0, 100.0, 100.05)),
                                      (0.05, 100.075, (100.05, 100.10, 100.10)),
                                      (0.25, 100.125, (100.0, 100.0, 100.25)),
                                      (0.25, 100.375, (100.25, 100.5, 100.5)))
            b = Book("ABC", tick)
            for (p, key) in zip((prevfloat(tie), tie, nextfloat(tie)), expected)
                @test at(p, 0.0) === p
                @test at(p, tick) === at(key, tick) === key
                @test LimitOrder(b, p, 1, false, 1, 1).price === key
            end
        end
        for (tick, key) in ((0.01, 100.01), (0.05, 100.05), (0.25, 100.25), (0.0, nextfloat(100.0)))
            b, owners = Book("ABC", tick), traders()
            other = iszero(tick) ? key : (100.0 - tick) + 2tick
            for (id, p) in ((41, key), (7, other), (8, 100.0))
                seed_order!(b, LimitOrder(b, p, 1, false, id, 1), owners; update_quotes=false)
            end
            @test length(b.asks) == 2 && b.best_ask == 100.0
            @test [o.id for o in b.asks[key]] == [41,7]
            msgs = pass_order!(b, LimitOrder(b, 100.0, 3, true, 9, 2), owners,
                               Dict("current_time"=>1), Dict("save_events"=>false))
            @test only(msgs)["order_id"] == 8
            @test (b.best_bid, b.best_ask) == (100.0, key)
            if tick == 0.01
                @test mid_price(b) == 100.005
            end
        end
        b, owners = Book("ABC", 0.05), traders()
        @test 0.1 + 0.2 != 0.3
        for (id, p) in ((9, 0.3), (2, 0.1 + 0.2))
            seed_order!(b, LimitOrder(b, p, 1, true, id, 1), owners)
        end
        @test [o.id for o in b.bids[0.3]] == [9,2]
    end

    @testset "Midpoints preserve finite sums and avoid overflow" begin
        tiny, largest = nextfloat(0.0), floatmax(Float64)
        for (bid, ask, tick) in ((99.0, 101.0, 0.0), (100.0, 100.01, 0.01),
                                 (tiny, 2tiny, 0.0), (2tiny, 3tiny, 0.0),
                                 (1.0e308, 1.2e308, 0.0), (prevfloat(largest, 2), largest, 0.0))
            b, owners = Book("ABC", tick), traders()
            @test isnan(mid_price(b))
            seed_order!(b, LimitOrder(b, bid, 1, true, 1, 1), owners)
            @test isnan(mid_price(b))
            seed_order!(b, LimitOrder(b, ask, 1, false, 2, 2), owners)
            mid = mid_price(b)
            @test isfinite(mid) && bid <= mid <= ask
            if isfinite(ask + bid)
                @test mid === (ask + bid) / 2.0
            else
                @test bid < mid < ask
                @test mid === Float64((BigFloat(bid) + BigFloat(ask)) / 2)
            end
            cancel_order!(owners[1].orders[1], b, owners[1], Dict(), Dict("save_events"=>false))
            @test isnan(mid_price(b))
        end
    end

    @testset "NetTrader validates before sizing" begin
        Random.seed!(17)
        b = Book("ABC", 0.01)
        budget = Budget(0, 1000.06)
        a = NetTrader(1, 2.0, 3.0, 10.0, 16.0, 0.0, 10, 0.0, budget)
        agents = Dict{Int,Agent}(1=>a)
        params = Dict{String,Any}("save_events"=>false, "seed"=>17, "fundamental_dynamics"=>[100.006])
        sim = Dict("current_time"=>1, "last_id"=>0)
        msg = Dict{String,Any}("action"=>"LIMIT_ORDER", "is_bid"=>true, "info"=>2)
        @test fld(100006//100, 100006//1000) == 10 # raw proposal would fund ten
        ctx = LOB.money_context(b.tick_size, [budget.money])
        c = LOB.cash_amount(ctx, budget.money)
        @test_throws ArgumentError LOB.affordable_size(ctx, c, 0, true, 10, b, 100.006)
        @test LOB.affordable_size(ctx, c, 0, true, 10, b, 100.01) == 9
        LOB.action!(a, b, agents, params, sim, msg)
        @test a.orders[1].price == 100.01 && get_size(a.orders[1]) == 9
        @test account_state(b, 1).free_cash == 9997//100 && budget.money == 99.97
        LOB.action!(a, b, agents, params, sim, msg)
        @test sim["last_id"] == 2 && b.highest_id == 1
        params["fundamental_dynamics"][1] = 0.004
        @test_throws "seed=17, time=1, owner=1, raw=0.004, tick=0.01" LOB.action!(a,b,agents,params,sim,msg)
        @test sim["last_id"] == 3 && b.highest_id == 1 && length(a.orders) == 1
    end

    function generated!(b, owners, f, proposals)
        cfg = Dict{String,Any}("seed"=>17, "family"=>"net", "fundamental_price"=>f,
                               "init_volume"=>length(proposals), "init_size"=>1, "init_book_sigma"=>4.0)
        pending = copy(proposals)
        Experiments.fill_book!(b, owners, cfg; draw_price=(f, sigma) -> popfirst!(pending))
        @test isempty(pending) && b.highest_id == length(proposals) && b.seeding
        @test sum(length(a.orders) for a in values(owners)) == length(proposals)
    end

    @testset "Staged draws and collision repair" begin
        for (f, raw, expected) in (
                (100.0, [99.996,100.004], (99.99,100.01)),
                (100.003, [100.001,100.004], (100.0,100.01)),
                (100.007, [100.006,100.009], (100.0,100.01)),
                (100.0, [99.996,100.02], (100.0,100.02)),
                (100.0, [99.98,100.0], (99.98,100.0)),
                (100.0, [99.996,99.999], (100.0,NaN)),
                (100.0, [100.0,100.004], (NaN,100.0)),
                (100.0, Float64[], (NaN,NaN)))
            b = Book("ABC", 0.01)
            generated!(b, traders(), f, raw)
            @test isequal((b.best_bid,b.best_ask), expected)
        end
        b, owners = Book("ABC", 0.01), traders()
        generated!(b, owners, 100.0, [99.996,100.01,99.99,100.0,99.998,100.01,99.9])
        @test [o.id for o in b.bids[99.99]] == [1,3,5]
        @test [o.id for o in b.asks[100.01]] == [2,4,6]
        @test only(b.bids[99.9]).id == 7
        @test all(owners[o.agent].orders[o.id] === o for q in values(b.bids) for o in q)

        for raw in ([0.009,0.011], [0.01,0.004], [0.01,Inf])
            b, owners = Book("ABC", 0.01), traders()
            @test_throws "seed=17, position=" generated!(b, owners, 0.01, raw)
            @test b.seeding && isnothing(b.registry) && b.highest_id == 0 && isempty(b.accepted_ids)
            @test isempty(b.bids) && isempty(b.asks) && all(a->isempty(a.orders), values(owners))
        end
    end

    @testset "Seed 17 book streams, owners and FIFO" begin
        function check_initial(cfg, tick, sigma)
            settings = merge(cfg, Dict("tick_size"=>tick, "init_book_sigma"=>sigma))
            seen = Tuple{Int,Int,Float64}[]
            observe(stage, owner, action, id, time, marks) = push!(seen, (id, owner, only(marks)))
            streams = Ref{NamedTuple}()
            before = copy(Random.default_rng())
            (; book, agents) = Experiments.setup(settings; inputs=observe, capture=s -> (streams[] = s))
            @test rand(before, UInt64, 12) == rand(copy(Random.default_rng()), UInt64, 12)

            # Independent model-rng-v1 oracle. The simple experiment samples a
            # filtered vector in key order. The network samples the key set itself.
            price = Xoshiro(UInt64[0x4c4f4241424d524e, 1, 17, 0, 15])
            owner = Xoshiro(UInt64[0x4c4f4241424d524e, 1, 17, 0, 16])
            eligible = cfg["family"] == "net" ? keys(agents) :
                [i for i in keys(agents) if agents[i] isa Union{Fundamentalist,Chartist,NoiseTrader}]
            expected = [(i, rand(owner, eligible), 100.0 + sigma * randn(price)) for i in 1:100]
            @test isequal(seen, expected)
            @test rand(copy(streams[].price), UInt64, 12) == rand(price, UInt64, 12)
            @test rand(copy(streams[].owner), UInt64, 12) == rand(owner, UInt64, 12)

            # F is exactly on both grids. A collision moves only the shared
            # level, one tick outwards on each side, before merging queues.
            rounded(p) = tick == 0.0 ? p : tick == 0.01 ? round(p; digits=2) : round(4p) / 4
            bids = [rounded(p) for (_, _, p) in expected if p < 100.0]
            asks = [rounded(p) for (_, _, p) in expected if p >= 100.0]
            lock = maximum(bids) == minimum(asks)
            if sigma == 0.1
                @test lock
            end
            for (bid, side) in ((true, book.bids), (false, book.asks))
                levels = Dict{Float64,Vector{Int}}()
                for (id, _, p) in expected
                    (p < 100.0) == bid || continue
                    key = rounded(p)
                    if lock && key == 100.0
                        key += bid ? -tick : tick
                    end
                    push!(get!(levels, key, Int[]), id)
                end
                @test Dict(p => [o.id for o in q] for (p,q) in side) == levels
                @test (bid ? book.best_bid : book.best_ask) == (bid ? maximum : minimum)(keys(levels))
                @test all(o.price == p && o.is_bid == bid && get_size(o) == 1 &&
                          o.agent == expected[o.id][2] && agents[o.agent].orders[o.id] === o &&
                          book.owners[o.agent][o.id].size === o.size for (p,q) in side for o in q)
            end
            @test sum(length(a.orders) for a in values(agents)) == book.highest_id == 100
            return seen
        end
        mktempdir() do dir
            path = joinpath(dir, "empty.csv")
            write(path, "")
            for kind in (:simple, :net)
                args = ["--seed", "17", "-e", "4000"]
                kind == :net && append!(args, ["--net", path, "--agents", "13"])
                cfg = Experiments.resolve(kind, args).config
                raw, cent, quarter = [check_initial(cfg, tick, 4.0) for tick in (0.0, 0.01, 0.25)]
                @test raw == cent == quarter
                check_initial(cfg, 0.25, 0.1) # force a seeded collision
            end
        end
    end
end
