@testset "Order ID allocation and internal damage" begin
    LOB = LOBABMSimulator
    @testset "Allocation and acceptance are separate" begin
        @test_throws ArgumentError Book("ABC", 0.0; id_policy=:automatic)
        sim = Dict("last_id"=>0, "current_time"=>1)
        @test LOB.next_order_id!(sim) == 1
        sim["last_id"] = typemax(Int) - 1
        @test LOB.next_order_id!(sim) == typemax(Int)
        @test_throws OverflowError LOB.next_order_id!(sim)
        @test sim["last_id"] == typemax(Int)

        # The first allocation after experiment setup deliberately skips N+1.
        cfg = Experiments.resolve(:simple, ["-e", "4000", "--seed", "17", "-s"]).config
        state = Experiments.setup(cfg)
        (; book, agents, params) = state
        @test isnothing(book.accepted_ids)
        @test book.highest_id == cfg["init_volume"] == 100
        @test params["first_id"] == 101
        @test all(book.owners[i] === a.orders for (i, a) in agents)
        params["first_id"] = 99
        @test_throws "first_id" Experiments.simulate(state)
        @test isempty(state.messages) && book.highest_id == 100
        params["first_id"] = 101
        result = Experiments.simulate(state)
        submissions = [e.order_id for e in result["events"] if e.type in (0, 1)]
        @test first(submissions) == 102
        @test last(submissions) == book.highest_id == result["last_id"]
        @test all(>(0), diff(submissions))

        # A failed NetTrader budget check still consumes an allocation.
        Random.seed!(17)
        agent = NetTrader(1, 2.0, 3.0, 10.0, 16.0, 0.5, 2, 0.0, Budget(0, 0.0))
        registry = Dict{Int,Agent}(1=>agent)
        b = Book("ABC", 0.0; id_policy=:increasing)
        sim["last_id"] = 0
        msg = Dict{String,Any}("action"=>"MARKET_ORDER", "is_bid"=>false, "info"=>2)
        off = Dict("save_events"=>false)
        @test isempty(LOB.action!(agent, b, registry, off, sim, msg))
        @test sim["last_id"] == 1 && b.highest_id == 0
        agent.budget.shares = 2
        LOB.action!(agent, b, registry, off, sim, msg)
        @test b.highest_id == sim["last_id"] == 2
    end

    @testset "Corrupt passive state" begin
        function fixture()
            b = Book("ABC", 0.01)
            owners = Dict{Int,Agent}(i=>Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
            a = LimitOrder(101.0, 5, false, 1, 1, "ABC")
            seed_order!(b, a, owners)
            sim = Dict{String,Any}("current_time"=>1, "events"=>Event[], "snapshots"=>Snapshot[])
            params = Dict{String,Any}("save_events"=>true, "snapshots"=>true, "levels"=>2)
            return b, owners, a, sim, params
        end
        b, owners, a, sim, params = fixture()
        empty!(b.asks[101.0])
        # Exercise the guard directly so even a regression cannot spin in CI.
        @test_throws "empty best level" LOB.checked_level(b.asks, b.best_ask)
        @test_throws "Corrupt live order" cancel_order!(a, b, owners[1], sim, params)
        @test isempty(sim["events"]) && owners[1].orders[1] === a

        for damage in (:missing, :nan, :price, :side, :symbol, :zero, :owner, :detached, :registry)
            b, owners, a, sim, params = fixture()
            if damage == :missing
                b.best_ask = 99.0
            elseif damage == :nan
                b.best_ask = NaN
            elseif damage == :price
                b.asks[99.0] = pop!(b.asks, 101.0)
                b.best_ask = 99.0
            elseif damage in (:side, :symbol)
                empty!(b.asks[101.0])
                a = LimitOrder(101.0, a.size, damage == :side, 1, 1, damage == :symbol ? "BAD" : "ABC")
                push!(b.asks[101.0], a)
                owners[1].orders[1] = a
                @test a.size === only(b.live_sizes) && get_size(a) == 5
                @test b.owners[1][1] === only(b.asks[b.best_ask]) === a
                @test a.price == b.best_ask && a.is_bid == (damage == :side)
                @test (a.symbol != b.symbol) == (damage == :symbol)
            elseif damage == :zero
                a.size[] = 0
            elseif damage == :owner
                empty!(owners[1].orders)
            elseif damage == :detached
                owners[1].orders[1] = deepcopy(a)
            else
                owners[1] = Trader(1, copy(owners[1].orders))
            end
            qty = get_size(a)
            incoming = MarketOrder(6, true, 2, 2, "ABC")
            err = try
                pass_order!(b, incoming, owners, sim, params)
            catch e
                e
            end
            @test err isa ErrorException && occursin(r"best|passive", err.msg)
            @test get_size(a) == qty && get_size(incoming) == 6
            @test isempty(sim["events"]) && isempty(sim["snapshots"])
            @test b.accepted_ids == Set([1])
        end

        # A bad second price stops the simulation. The first execution stands.
        b, owners, a, sim, params = fixture()
        second = LimitOrder(102.0, 5, false, 2, 1, "ABC")
        seed_order!(b, second, owners)
        delete!(owners[1].orders, 2)
        incoming = MarketOrder(7, true, 3, 2, "ABC")
        @test_throws "passive owner" pass_order!(b, incoming, owners, sim, params)
        @test get_size.((a, second, incoming)) == (0, 5, 2)
        @test only(sim["events"]).order_id == 1 && length(sim["snapshots"]) == 1
    end
end
