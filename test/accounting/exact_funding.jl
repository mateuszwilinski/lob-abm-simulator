@testset "Read-only exact funding" begin
    L = LOBABMSimulator
    Q = Rational{BigInt}
    value = L.money_value
    function fixture(tick, offers=(); policy=:general)
        book = Book("ABC", tick; id_policy=policy)
        agents = Dict{Int,Agent}(i => Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
        for (i, (p, n)) in enumerate(offers)
            seed_order!(book, LimitOrder(book, p, n, false, i, 1 + i % 2), agents)
        end
        return (; book, agents)
    end
    function buy(book, cash, n, limit=nothing, scratch=L.FundingScratch())
        ctx = L.money_context(book.tick_size, [cash])
        return L.affordable_size(ctx, L.cash_amount(ctx, cash), 0, true, n, book, limit, scratch)
    end

    @testset "Decimal units and exact stored binary values" begin
        # Decimal expectations use the literal input units. At zero tick Q(x)
        # represents the *stored* Float64, including subnormals, exactly.
        for (tick, cash, price, n, rest) in (
                (0.01, 400.20, 80.04, 5, 0), (0.01, 450.45, 90.09, 5, 0),
                (0.01, 0.30, 0.10, 3, 0), (0.05, 0.33, 0.10, 3, 3//100),
                (0.001, 0.0035, 0.001, 3, 1//2000),
                (0.05, 100.08, 100.05, 1, 3//100),
                (0.001, 100.0035, 100.003, 1, 1//2000),
                (0.0, 0.30, 0.10, 2, Q(0.30) - 2 * Q(0.10)),
                (0.0, 450.45, 90.09, 4, Q(450.45) - 4 * Q(90.09)))
            ctx = L.money_context(tick, [cash])
            c, p = L.cash_amount(ctx, cash), L.unit_price(ctx, price)
            @test L.fundable(c, p, 10) == n
            @test value(L.money_sub(c, L.money_cost(p, n))) == rest
            @test buy(Book("ABC", tick), cash, 10, price) == n
            @test buy(fixture(tick, [(price, 10)]).book, cash, 10) == n
        end
        for tick in (0.0, 0.01)
            book = Book("ABC", tick)
            @test buy(book, prevfloat(450.45), 5, 90.09) == 4
            @test buy(book, nextfloat(450.45), 5, 90.09) == 5
            @test buy(book, prevfloat(100.0), 1, 100.0) == 0
            @test buy(book, 100.0, 1, 100.0) == 1
            @test buy(book, nextfloat(100.0), 1, 100.0) == 1
        end
        book = Book("ABC", 0.01)
        bid = LimitOrder(book, 100.006, 10, true, 1, 1)
        @test bid.price == 100.01 && buy(book, 1000.06, 10, bid.price) == 9

        # Alternate reserving, releasing, debiting and crediting. Check every
        # intermediate amount, including repeated mixed-width operations.
        tiny = nextfloat(0.0)
        for (tick, x, unit) in ((0.01, 0.09, Q(9//100)), (0.0, 0.09, Q(0.09)), (0.0, tiny, Q(tiny)))
            ctx = L.money_context(tick, [1.0])
            c, p = L.cash_amount(ctx, 1.0), L.unit_price(ctx, x)
            expected = Q(1)
            for _ in 1:8, n in (-5, 2, 3, 1, -1)
                cost = L.money_cost(p, abs(n))
                c = n < 0 ? L.money_sub(c, cost) : L.money_add(c, cost)
                expected += n * unit
                @test value(c) == expected
            end
        end
        ctx = L.money_context(0.0, [1.0])
        one, sub = L.cash_amount(ctx, 1.0), L.unit_price(ctx, tiny)
        less = L.money_sub(one, sub)
        @test L.iswide(less) && less < one && L.money_add(less, sub) == one
        @test L.fundable(one, sub, typemax(Int)) == typemax(Int)
        @test L.fundable(less, one, 1) == 0
        @test_throws ArgumentError L.money_sub(sub, one)
        edge = L.money_cost(one, typemax(Int))
        @test !L.iswide(edge) && L.iswide(L.money_add(edge, one))
        @test value(L.money_add(edge, one)) == big(2)^63
        @test value(L.money_cost(L.unit_price(ctx, 2.0), typemax(Int))) == big(2) * typemax(Int)
        @test buy(fixture(0.0, [(1.0, 1), (tiny, 1)]).book, 1.0, 2) == 1
        @test buy(fixture(0.0, [(1e307, 20)]).book, 1e307, 1) == 1
        large = L.money_cost(L.unit_price(ctx, floatmax(Float64)), typemax(Int))
        @test value(large) == Q(floatmax(Float64)) * typemax(Int)
    end

    @testset "Checked decimal arithmetic and invalid inputs" begin
        ctx = L.money_context(1e-38, [1.0])
        full = L.cash_amount(ctx, 1.0)
        @test value(full) == 1
        @test_throws OverflowError L.money_add(full, full)
        @test_throws OverflowError L.money_context(1e-39, [1.0])
        @test_throws OverflowError L.money_context(0.01, [1e38])
        shared = L.money_context(0.05, [0.03, 1.0005])
        thirds = L.money_context(1/3, [1.0])
        @test value(L.unit_price(thirds, 1.0)) == 9999999999999999//10000000000000000
        @test value(L.money_add(L.cash_amount(shared, 0.03), L.cash_amount(shared, 1.0005))) == 10305//10000
        @test_throws ArgumentError L.cash_amount(shared, 0.00001)
        huge = L.money_context(1e20, [1e38])
        c, p = L.cash_amount(huge, 1e38), L.unit_price(huge, 1e20)
        @test_throws OverflowError L.money_cost(p, typemax(Int))
        @test L.fundable(c, p, typemax(Int)) == 10^18
        @test buy(fixture(1e20, [(1e20, typemax(Int))]).book, 1e38, typemax(Int)) == 10^18
        @test_throws ArgumentError L.money_add(full, p)
        @test_throws ArgumentError L.money_sub(p, c)
        @test_throws ArgumentError L.money_cost(p, -1)
        @test_throws ArgumentError L.fundable(c, p, -1)
        @test value(L.money_cost(p, 0)) == L.fundable(c, p, 0) == 0
        for tick in (0.0, 0.01)
            ctx = L.money_context(tick, [1.0])
            @test_throws ArgumentError L.money_cost(L.cash_amount(ctx, 0.0), 1)
            for x in (-1.0, NaN, Inf, -Inf)
                @test_throws ArgumentError L.money_context(x, [1.0])
                @test_throws ArgumentError L.money_context(tick, [x])
                @test_throws ArgumentError L.cash_amount(ctx, x)
                @test_throws ArgumentError L.unit_price(ctx, x)
            end
            book, c = Book("ABC", tick), L.cash_amount(ctx, 1.0)
            for x in (0.0, -0.0, -1.0, Inf, NaN)
                @test_throws ArgumentError L.affordable_size(ctx, c, 0, true, 1, book, x)
            end
            for side in (true, false)
                for n in (-1, true, Int32(1), 1.0)
                    @test_throws ArgumentError L.affordable_size(ctx, c, n, side, 1, book)
                end
                for n in (0, -1, true, Int32(1), 1.0)
                    @test_throws ArgumentError L.affordable_size(ctx, c, 0, side, n, book)
                end
            end
            @test_throws ArgumentError L.affordable_size(ctx, c, 0, true, 1, Book("ABC", 0.05))
        end
    end

    @testset "Price order, executable depth and free inventory" begin
        for asks in ([(100.0, 1), (110.0, 1)], [(110.0, 1), (100.0, 1)])
            b = fixture(0.01, asks).book
            @test buy(b, 100.0, 1) == buy(b, 100.0, 1, 105.0) == 1
            @test buy(b, 205.0, 2) == 1
            @test buy(b, 205.0, 2, 105.0) == 2  # 100 executed, 105 reserved
            @test buy(b, 1000.0, 4) == 2
            @test buy(b, 198.0, 4, 99.0) == 2
        end
        b = fixture(0.01, [(100.0, 2^54)]).book
        for cash in (100.0, 130.0), n in (1, 2)
            @test buy(b, cash, n) == 1
        end
        f = fixture(0.01)
        ctx = L.money_context(0.01, [0.0])
        c = L.cash_amount(ctx, 0.0)
        for bid in (false, true)
            bid && seed_order!(f.book, LimitOrder(f.book, 99.0, 2, true, 1, 1), f.agents)
            @test buy(f.book, 1000.0, 4) == 0
            @test buy(f.book, 100.0, 4, 100.0) == 1
            @test buy(f.book, 0.0, 4, 100.0) == 0
            for limit in (nothing, 99.0, 110.0), shares in (0, 1, 5)
                @test L.affordable_size(ctx, c, shares, false, 4, f.book, limit) == min(shares, 4)
            end
        end
    end

    @testset "Read-only queries, scratch reuse and subsequent FIFO" begin
        scratch = L.FundingScratch()
        function trade(policy, query)
            f = fixture(0.01, [(110.0, 3), (100.0, 2), (100.0, 1)]; policy)
            (; book, agents) = f
            seed_order!(book, LimitOrder(book, 90.0, 2, true, 4, 1), agents)
            sim = Dict{String,Any}("current_time"=>1, "events"=>Event[], "snapshots"=>Snapshot[])
            params = Dict{String,Any}("save_events"=>true, "snapshots"=>true, "levels"=>2)
            function check_read(expected, depth)
                query || return
                # Save FIFO and quantities by value, live handles by identity.
                snapshot() = (final_state(f), book.seeding, book.highest_id, deepcopy(book.accepted_ids),
                    collect(keys(book.asks)), collect(keys(book.bids)),
                    [collect(keys(a.orders)) for a in values(agents)], deepcopy(sim))
                before = snapshot()
                live = [o for a in values(agents) for o in values(a.orders)]
                @test buy(book, 410.0, 5, nothing, scratch) == buy(book, 410.0, 5, nothing, nothing) == expected
                @test buy(book, 1000.0, 10, nothing, scratch) == depth
                @test_throws ArgumentError buy(book, 410.0, 5, 100.006, scratch)
                @test buy(Book("XYZ", 0.0), 0.0, 1, nothing, scratch) == 0
                @test buy(book, 410.0, 5, nothing, scratch) == expected
                @test isequal(snapshot(), before)
                @test book.registry === agents && length(book.live_sizes) == length(live)
                for o in live
                    @test book.owners[o.agent] === agents[o.agent].orders
                    @test agents[o.agent].orders[o.id] === o && o.size in book.live_sizes
                    @test any(x -> x === o, (o.is_bid ? book.bids : book.asks)[o.price])
                end
            end
            # Owner 1 already has commitments on both sides. Use only its
            # free cash, without adding proceeds from its own resting ask.
            check_read(4, 6)
            query && @test buy(book, 299.99, 5) == 2
            submit(n, id) = pass_order!(book, MarketOrder(n, true, id, 1, "ABC"), agents, sim, params)
            @test only(submit(1, 5))["order_id"] == 2
            check_read(3, 5)  # two at 100 plus one at 110
            cancel_order!(agents[1].orders[2], book, agents[1], sim, params)
            check_read(3, 4)
            @test only(submit(1, 6))["order_id"] == 3 && book.best_ask == 110.0
            check_read(3, 3)
            @test only(submit(3, 7))["order_id"] == 1
            check_read(0, 0)
            return final_state(f), sim
        end
        for policy in (:general, :increasing)
            @test isequal(trade(policy, true), trade(policy, false))
        end
    end

    @testset "Independent oracle and exhaustive small quantities" begin
        rng = Xoshiro(1704)
        scratch = L.FundingScratch()
        for tick in (0.0, 0.01), _ in 1:60
            # Only the decimal case interprets the generated integers as cents.
            exact(i) = iszero(tick) ? Q(i / 100) : Q(i // 100)
            offers = [(rand(rng, 1:15), rand(rng, 1:4)) for _ in 1:rand(rng, 0:7)]
            book = fixture(tick, [(i / 100, qty) for (i, qty) in offers]).book
            asks = sort([(exact(i), qty) for (i, qty) in offers]; by=first)
            cents, n = rand(rng, 0:120), rand(rng, 1:12)
            cash = exact(cents)
            for cap in (nothing, rand(rng, 1:16))
                limit = isnothing(cap) ? nothing : exact(cap)
                actual = buy(book, cents / 100, n, isnothing(cap) ? nothing : cap / 100, scratch)
                @test actual === BudgetReference.buy_capacity(cash, n, limit, asks)
                # Enumerate costs without division or level-sized debits.
                units = Q[p for (p, qty) in asks for _ in 1:qty if isnothing(limit) || p <= limit]
                isnothing(limit) || append!(units, fill(limit, n))
                feasible(k) = k <= length(units) && sum(units[1:k]; init=Q(0)) <= cash
                @test actual == maximum(filter(feasible, 0:n))
                @test feasible(actual) && (actual == n || !feasible(actual + 1))
            end
        end
    end
end
