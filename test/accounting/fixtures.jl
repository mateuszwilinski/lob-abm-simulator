@testset "Independent accounting after each settled decision" begin
    R = BudgetReference
    fresh() = R.Market(Dict(7 => (1000, 10), 9 => (1000, 10)))
    balances(m) = (Tuple(R.balance(m, 7)), Tuple(R.balance(m, 9)))
    # Tuples give free cash, free shares, reserved cash, reserved shares.
    start = (1000, 10, 0, 0)
    @testset "Individual endowments, settlement and expiry" begin
        m, independent = fresh(), fresh()
        R.submit!(m, 41, 7, true, 6, 100; seed=true)
        @test balances(m) == ((400, 10, 600, 0), start)
        R.submit!(m, 7, 9, false, 2, 115)
        @test balances(m) == ((400, 10, 600, 0), (1000, 8, 0, 2))
        R.submit!(m, 50, 9, false, 3)
        @test balances(m) == ((400, 13, 300, 0), (1300, 5, 0, 2))
        @test R.cancel!(m, 41, 7) == 3
        @test balances(m) == ((700, 13, 0, 0), (1300, 5, 0, 2))
        @test R.cancel!(m, 7, 9) == 2  # expiry of an active ask
        @test balances(m) == ((700, 13, 0, 0), (1300, 7, 0, 0))
        R.submit!(m, 6, 9, true, 5, 110)
        @test balances(m) == ((700, 13, 0, 0), (750, 7, 550, 0))
        R.submit!(m, 81, 7, false, 5, 110)
        @test balances(m) == ((1250, 8, 0, 0), (750, 12, 0, 0))
        @test balances(independent) == (start, start)
        @test isempty(m.live) && isempty(independent.live)
    end

    @testset "Best offers, partial depth and price improvement" begin
        for prices in ((110, 100), (100, 110)), limit in (nothing, 105)
            m = R.Market(Dict(7 => (100, 0), 9 => (0, 2)))
            for p in prices
                R.submit!(m, p, 9, false, 1, p)
            end
            buy = R.submit!(m, 1, 7, true, 1, limit)
            @test buy.executed == 1 && only(buy.fills).price == 100
            @test balances(m) == ((0, 1, 0, 0), (100, 0, 0, 1))
        end
        m = R.Market(Dict(7 => (205, 0), 9 => (0, 2)))
        R.submit!(m, 1, 9, false, 1, 100)
        R.submit!(m, 2, 9, false, 1, 110)
        buy = R.submit!(m, 3, 7, true, 2, 105)
        @test (buy.requested, buy.affordable, buy.submitted, buy.executed, buy.resting) == (2,2,2,1,1)
        @test balances(m) == ((0, 1, 105, 0), (100, 0, 0, 1))
        @test R.submit!(m, 4, 7, true, 1, 110).submitted == 0
        @test R.submit!(m, 5, 9, false, 1).submitted == 0
        @test m.used == Set([1, 2, 3])
        @test R.cancel!(m, 2, 9) == 1
        sell = R.submit!(m, 5, 9, false, 4)
        @test sell.requested == 4 && sell.executed == sell.affordable == 1
        @test balances(m) == ((0, 2, 0, 0), (205, 0, 0, 0))
        buy = R.submit!(m, 6, 9, true, 1)
        sell = R.submit!(m, 7, 7, false, 2)
        @test buy.depth == sell.depth == buy.submitted == sell.executed == 0
        @test sell.affordable == sell.expired == 2 && sell.resting == 0
    end

    @testset "Price-improved sale, residual pledge and reduction" begin
        m = fresh()
        R.submit!(m, 1, 7, true, 2, 110)
        sell = R.submit!(m, 4, 9, false, 6, 105)
        @test (sell.executed, sell.resting, only(sell.fills).price) == (2, 4, 110)
        @test balances(m) == ((780, 12, 0, 0), (1220, 4, 0, 4))
        R.submit!(m, 3, 7, false, 3, 105)
        @test R.reduce!(m, 4, 9, 2) == 2
        @test [(o.id, o.qty) for o in m.live] == [(3, 3), (4, 2)]
        @test balances(m) == ((780, 9, 0, 3), (1220, 6, 0, 2))
        @test R.cancel!(m, 4, 9) == 2
        @test balances(m) == ((780, 9, 0, 3), (1220, 8, 0, 0))
    end

    @testset "Same owner, same price and multi-level fills" begin
        m = R.Market(Dict(7 => (100, 2), 9 => (0, 0)))
        R.submit!(m, 1, 7, false, 2, 100)
        buy = R.submit!(m, 2, 7, true, 2)
        @test buy.executed == buy.affordable == 1  # no anticipatory self-credit
        @test Tuple(R.balance(m, 7)) == (100, 1, 0, 1)
        R.cancel!(m, 1, 7)
        R.submit!(m, 3, 7, true, 1, 100)
        R.submit!(m, 4, 7, false, 1)
        @test Tuple(R.balance(m, 7)) == (100, 2, 0, 0)

        m = fresh()
        R.submit!(m, 41, 7, false, 2, 100)
        R.submit!(m, 7, 9, false, 3, 100)
        R.submit!(m, 50, 7, false, 4, 102)
        sweep = R.submit!(m, 6, 7, true, 6, 102)
        @test [(f.id, f.qty) for f in sweep.fills] == [(41, 2), (7, 3), (50, 1)]
        @test balances(m) == ((700, 10, 0, 3), (1300, 7, 0, 0))
        @test R.reduce!(m, 50, 7, 1) == 2
        @test Tuple(R.balance(m, 7)) == (700, 12, 0, 1)
    end

    @testset "No spurious releases, partial priority and amendment priority" begin
        m = fresh()
        R.submit!(m, 10, 7, true, 5, 100)
        R.submit!(m, 1, 9, true, 5, 100)
        @test only(R.submit!(m, 2, 9, false, 1).fills).id == 10
        @test R.reduce!(m, 10, 7, 3) == 1
        @test balances(m) == ((600, 11, 300, 0), (600, 9, 500, 0))
        @test only(R.submit!(m, 3, 9, false, 1).fills).id == 1
        state() = (balances(m), [(o.id, o.qty) for o in m.live], copy(m.used), copy(m.fills))
        before = state()
        @test_throws ArgumentError R.cancel!(m, 10, 9)
        @test_throws ArgumentError R.reduce!(m, 10, 9, 2)
        for qty in (-1, 0, 3, 4)
            @test_throws ArgumentError R.reduce!(m, 10, 7, qty)
        end
        @test_throws ArgumentError R.submit!(m, 10, 9, false, 1)
        @test_throws ArgumentError R.submit!(m, 4, 7, true, 7, 100; seed=true)
        @test_throws ArgumentError R.submit!(m, 4, 7, false, 1, 100; seed=true)
        @test_throws ArgumentError R.submit!(m, 4, 99, false, 1, 100)
        @test state() == before && R.check(m)
        R.cancel!(m, 10, 7)
        before = state()
        @test_throws ArgumentError R.cancel!(m, 10, 7)
        @test_throws ArgumentError R.reduce!(m, 10, 7, 1)
        @test state() == before
    end

    @testset "Constrained and unrestricted" begin
        # Both traders together have only two shares for a three-share seed.
        endowments = Dict(7 => (0, 1), 9 => (0, 1))
        m = R.Market(endowments)
        @test_throws ArgumentError R.submit!(m, 1, 7, false, 3, 110; seed=true)
        @test isempty(m.live) && isempty(m.used) && R.check(m)
        m = R.Market(endowments; constrained=false)
        R.submit!(m, 1, 7, false, 3, 110; seed=true)
        @test R.submit!(m, 2, 9, true, 3).executed == 3
        @test balances(m) == ((330, -2, 0, 0), (-330, 4, 0, 0))
    end
end

@testset "Exact arithmetic and independently enumerated affordable prefixes" begin
    R = BudgetReference
    @test R.buy_capacity(10_000, 1, 10_000, []) == 1
    @test R.buy_capacity(9_999, 1, 10_000, []) == 0
    @test R.buy_capacity(100, 1, nothing, [(100, typemax(Int))]) == 1
    @test R.buy_capacity(Int128(10)^22, 10^18+1, 10_000, [(10_000, 10^18)]) == 10^18
    # Validated limits on nickel and mill grids. The cash is never quantized.
    for (cash, price, left) in ((10008//100, 10005//100, 3//100), (1000035//10000, 100003//1000, 5//10000))
        m = R.Market(Dict(1 => (cash, 0)))
        @test R.submit!(m, 1, 1, true, 2, price).resting == 1
        @test R.balance(m, 1).cash == left
    end
    @test R.buy_capacity(45_045, 5, 9_009, []) == 5
    @test R.buy_capacity(100_006, 10, 10_001, []) == 9 # 100.006 rounded to 100.01
    for (cash, qty) in zip((prevfloat(450.45), 450.45, nextfloat(450.45)), (4, 4, 5))
        m = R.Market(Dict(1 => (cash, 0)))
        @test R.submit!(m, 1, 1, true, 5, 90.09).resting == qty
        @test R.balance(m, 1).cash == Rational{BigInt}(cash) - qty * Rational{BigInt}(90.09)
    end

    rng = Xoshiro(914)
    for _ in 1:64
        asks = sort([(rand(rng, 90:110), rand(rng, 1:4)) for _ in 1:rand(rng, 0:6)])
        demand, cash = rand(rng, 1:12), rand(rng, 0:1000)
        for limit in (nothing, rand(rng, 90:110))
            # Expand small levels into unit costs and enumerate every whole quantity.
            units = [p for (p, qty) in asks for _ in 1:qty if limit === nothing || p <= limit]
            limit === nothing || append!(units, fill(limit, demand))
            feasible = [q for q in 0:min(length(units), demand) if sum(units[1:q]) <= cash]
            @test R.buy_capacity(cash, demand, limit, asks) == maximum(feasible)
        end
    end
end
