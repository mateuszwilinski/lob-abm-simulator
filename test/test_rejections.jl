struct UnsupportedOrder <: Order end

@testset "Atomic rejection on a consistent book" begin
    function fixture(policy; seed=true, record=true)
        book = Book("ABC", 0.01; id_policy=policy)
        agents = Dict{Int,Agent}(i => Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
        ask = LimitOrder(101.0, 5, false, 41, 1, "ABC")
        seed && seed_order!(book, ask, agents)
        sim = Dict{String,Any}("current_time"=>1)
        params = Dict{String,Any}("save_events"=>record)
        if record
            sim["events"], sim["snapshots"] = Event[], Snapshot[]
            params["snapshots"], params["levels"] = true, 2
        end
        return (; book, agents, sim, params, ask)
    end
    submit(f, o) = pass_order!(f.book, o, f.agents, f.sim, f.params)
    market(id, n=5, owner=2) = MarketOrder(n, true, id, owner, "ABC")
    bid(id, n=5, owner=2, p=101.0) = LimitOrder(p, n, true, id, owner, "ABC")

    # Save the original handles to detect replacements, and quantities by value
    # to detect mutations. Preserve iteration order in queues and dictionaries.
    function capture(f, request, holder)
        (; book, agents, sim, params) = f
        refs = Any[book.registry, book.owners, book.accepted_ids, book.live_sizes]
        append!(refs, book.live_sizes)
        function qty(o)
            push!(refs, o, o.size)
            return get_size(o)
        end
        function side(d)
            push!(refs, d)
            append!(refs, values(d))
            return [(price, [qty(o) for o in q]) for (price, q) in d]
        end
        function active(a)
            push!(refs, a, a.orders)
            return [(k, qty(o)) for (k, o) in a.orders]
        end
        bindings = map((book.registry, book.owners)) do d
            isnothing(d) && return nothing
            append!(refs, values(d))
            return collect(keys(d))
        end
        saved = copy(sim)
        for key in ("events", "snapshots")
            buffer = get(sim, key, nothing)
            push!(refs, buffer)
            # Compare assignment as well as value without reading undefined slots.
            if buffer isa Vector
                saved[key] = [isassigned(buffer, i) ? Some(deepcopy(buffer[i])) : nothing
                              for i in eachindex(buffer)]
            end
        end
        state = (book.tick_size, book.seeding, book.best_bid, book.best_ask, side(book.bids), side(book.asks),
                 [(id, active(a)) for (id, a) in agents], active(holder), bindings,
                 book.highest_id, deepcopy(book.accepted_ids),
                 request isa UnsupportedOrder ? nothing : qty(request), saved, copy(params))
        return (; refs, state)
    end

    function rejected(f, o, reason, op=:submit; holder=f.agents[1], n=3)
        before = capture(f, o, holder)
        err = try
            if op == :submit
                submit(f, o)
            elseif op == :seed
                seed_order!(f.book, o, f.agents)
            elseif op == :adopt
                adopt_book!(f.book, f.agents)
            elseif op == :cancel
                cancel_order!(o, f.book, holder, f.sim, f.params)
            else
                modify_order!(o, n, f.book, holder, f.params, f.sim)
            end
        catch e
            e
        end
        @test err isa ArgumentError
        @test err isa ArgumentError && occursin(lowercase(reason), lowercase(err.msg))
        after = capture(f, o, holder)
        @test isequal(before.state, after.state)
        @test length(before.refs) == length(after.refs) &&
              all(a === b for (a, b) in zip(before.refs, after.refs))
    end

    @testset "Submission checks, $policy" for policy in (:general, :increasing)
        f = fixture(policy; seed=false)
        rejected(f, bid(41, 5, 99), "owner")
        @test isnothing(f.book.registry) && isnothing(f.book.owners)
        @test isempty(submit(f, f.ask))
        for make in (market, bid), n in (5, 6)
            rejected(f, make(52, n, 99), "owner")
        end
        rejected(f, bid(52, 5, 99, 99.0), "owner")
        rejected(f, market(52, 5, 0), "owner")
        rejected(f, MarketOrder(5, true, 52, 2, "XYZ"), "symbol")
        rejected(f, LimitOrder(101.0, 5, true, 52, 2, "XYZ"), "symbol")
        rejected(f, UnsupportedOrder(), "order")
        rejected(f, MarketOrder(Int32(5), true, Int32(52), Int32(2), "ABC"), "Int")
        rejected(f, LimitOrder(101f0, Ref(5), true, 52, 2, "ABC"), "Float64")
        for p in (NaN, Inf, -Inf, 0.0, -0.0, -1.0)
            rejected(f, LimitOrder(p, Ref(5), true, 52, 2, "ABC"), "finite")
        end
        for make in (market, bid), n in (0, -1)
            rejected(f, make(n), "ID")
            o = make(52)
            o.size[] = n
            rejected(f, o, "size")
        end
        rejected(merge(f, (; agents=copy(f.agents))), market(52), "registry")
        @test only(submit(f, market(52)))["exec_size"] == 5
    end

    @testset "Book prices, $policy, recording=$record" for policy in (:general, :increasing), record in (false,true)
        # Test both sides, a resting order and crosses with or without a remainder.
        for buy in (true,false), n in (3, 5, 7)
            f = fixture(policy; seed=false, record)
            p, raw = buy ? (100.01, 100.006) : (100.00, 100.004)
            seed_order!(f.book, LimitOrder(p, 5, !buy, 1, 1, "ABC"), f.agents)
            rejected(f, LimitOrder(raw, n, buy, 2, 2, "ABC"), "grid")
            crossing = buy ? 100.011 : 99.999
            rejected(f, LimitOrder(crossing, n, buy, 2, 2, "ABC"), "grid")
            corrected = LimitOrder(f.book, raw, n, buy, 2, 2)
            @test corrected.price == p
            fill = only(submit(f, corrected))
            @test (fill["exec_price"], fill["exec_size"]) == (p, min(n,5))
            @test get_size(corrected) == max(0, n-5)
        end

        for p in (100.004, 0.004, -0.0, Inf, NaN, 1e17)
            f = fixture(policy; seed=false, record)
            bad = LimitOrder(p, Ref(2), true, 1, 1, "ABC")
            rejected(f, bad, "price")
            rejected(f, bad, "price", :seed)
            @test isnothing(f.book.registry) && f.book.seeding
            place_order!(f.book.bids, bad)
            f.agents[1].orders[1] = bad
            rejected(f, bad, "price", :adopt)
            empty!(f.book.bids)
            empty!(f.agents[1].orders)
            @test isempty(submit(f, bid(1)))
        end
        for buy in (true,false), gap in (0.0, -1.0)
            f = fixture(policy; seed=false, record)
            first = LimitOrder(100.0, 1, buy, 1, 1, "ABC")
            second = LimitOrder(100.0 + (buy ? gap : -gap), 1, !buy, 2, 2, "ABC")
            seed_order!(f.book, first, f.agents; update_quotes=false)
            @test (buy ? f.book.best_bid : f.book.best_ask) == 100.0
            rejected(f, second, "locked or crossed", :seed)
            seed_order!(f.book, LimitOrder(buy ? 101.0 : 99.0, 1, !buy, 2, 2, "ABC"), f.agents)
            @test f.book.best_bid < f.book.best_ask

            f = fixture(policy; seed=false, record)
            for o in (deepcopy(first), second)
                place_order!(o.is_bid ? f.book.bids : f.book.asks, o)
                f.agents[o.agent].orders[o.id] = o
            end
            f.book.best_bid, f.book.best_ask = 90.0, 110.0
            rejected(f, second, "locked or crossed", :adopt)
            empty!(buy ? f.book.asks : f.book.bids)
            fixed = LimitOrder(buy ? 101.0 : 99.0, 1, !buy, 2, 2, "ABC")
            place_order!(buy ? f.book.asks : f.book.bids, fixed)
            f.agents[2].orders[2] = fixed
            f.book.best_bid, f.book.best_ask = 110.0, 90.0
            adopt_book!(f.book, f.agents)
            @test (f.book.best_bid, f.book.best_ask) == (buy ? (100.0,101.0) : (99.0,100.0))
        end
    end

    @testset "Seeding closes permanently, $policy, recording=$record" for policy in (:general, :increasing), record in (false,true)
        for op in (:market, :limit, :cancel, :modify, :simulation)
            f = fixture(policy; seed=op in (:cancel,:modify), record)
            (; book, agents, params, sim, ask) = f
            @test book.seeding
            if op == :market
                @test isempty(submit(f, market(42)))
            elseif op == :limit
                @test isempty(submit(f, bid(42)))
            elseif op == :cancel
                rejected(f, deepcopy(ask), "live", :cancel)
                cancel_order!(ask, book, agents[1], sim, params)
            elseif op == :modify
                rejected(f, ask, "size", :modify; n=0)
                modify_order!(ask, 3, book, agents[1], params, sim)
            else
                # The horizon ends before any action. Entry itself closes seeding.
                Random.seed!(19)
                for id in keys(agents)
                    agents[id] = NoiseTrader(id, 1e6, 1e6, 1e6, 1.0, 1, 0.0)
                end
                merge!(params, Dict("initial_time"=>1, "end_time"=>1, "first_id"=>-1))
                @test_throws "first_id" run_simulation(agents, book, PriorityQueue(), params)
                @test book.seeding && isnothing(book.registry)
                params["first_id"] = 0
                run_simulation(agents, book, PriorityQueue(), params)
                @test book.highest_id == 0
            end
            @test !book.seeding
            rejected(f, bid(50, 1, 2, 98.0), "seeding", :seed)
            if op == :modify
                @test only(submit(f, market(51, 3, 1)))["order_id"] == 41
                @test isempty(book.asks)
                rejected(f, bid(52), "seeding", :seed)
            end
        end
    end

    @testset "Lifetime of accepted IDs, $policy" for policy in (:general, :increasing)
        f = fixture(policy; record=false)
        live = LimitOrder(102.0, 3, false, 44, 1, "ABC")
        submit(f, live)
        for id in (41, 44), owner in (1, 2)
            rejected(f, market(id, 5, owner), "ID")
            rejected(f, bid(id, 5, owner), "ID")
            rejected(f, bid(id, 5, owner, 99.0), "ID")
        end
        cancel_order!(live, f.book, f.agents[1], f.sim, f.params)
        rejected(f, bid(44), "ID")
        @test only(submit(f, bid(50)))["exec_size"] == 5
        rejected(f, bid(41), "ID")  # depleted passive
        rejected(f, market(50), "ID")  # fully filled aggressor
        @test isempty(submit(f, market(51)))
        rejected(f, bid(51), "ID")
        submit(f, LimitOrder(103.0, 1, false, 60, 2, "ABC"))
        sweep = market(62)
        @test only(submit(f, sweep))["exec_size"] == 1 && get_size(sweep) == 4
        rejected(f, bid(62), "ID")
        if policy == :general
            @test isempty(submit(f, bid(59)))
        else
            rejected(f, bid(59), "ID")
        end
    end

    @testset "Canonical handles and reductions, $policy" for policy in (:general, :increasing)
        f = fixture(policy)
        a = f.ask
        submit(f, market(42, 2))
        @test get_size(a) == 3
        owner = f.agents[1]
        clone = Trader(1, copy(owner.orders))
        for op in (:cancel, :modify)
            rejected(f, market(41, 3, 1), "limit", op; n=2)
            for other in (clone, f.agents[2])
                rejected(f, a, "owner", op; holder=other, n=2)
            end
            for fake in (deepcopy(a), LimitOrder(101.0, 3, false, 41, 1, "ABC"),
                         LimitOrder(102.0, a.size, false, 41, 1, "ABC"),
                         LimitOrder(101.0, a.size, true, 41, 1, "ABC"))
                rejected(f, fake, "live", op; n=2)
            end
        end
        for n in (-1, 0, 3, 4, 2.0)
            rejected(f, a, "size", :modify; n)
        end
        alias = owner.orders[a.id]
        modify_order!(alias, 2, f.book, owner, f.params, f.sim)
        @test get_size(a) == 2 && last(f.sim["events"]).size == 2
        b = LimitOrder(101.0, 4, false, 43, 1, "ABC")
        submit(f, b)
        cancel_order!(a, f.book, owner, f.sim, f.params)
        @test last(f.sim["events"]).size == 2
        rejected(f, a, "live", :cancel)
        rejected(f, a, "live", :modify; n=1)
        fill = only(submit(f, market(44, 6)))
        @test (fill["order_id"], fill["exec_size"]) == (43, 4)
        @test isempty(owner.orders) && isempty(f.book.asks)
    end

    @testset "Seed and adopt, $policy" for policy in (:general, :increasing)
        f = fixture(policy; seed=false)
        a = f.agents[1]
        rejected(f, bid(41, 5, 99), "owner", :seed)
        rejected(f, market(41), "limit", :seed)
        seed_order!(f.book, f.ask, f.agents)
        @test f.book.best_ask == 101.0 && only(f.book.asks[101.0]) === a.orders[41] === f.ask
        @test isempty(f.sim["events"]) && isempty(f.sim["snapshots"])
        rejected(f, bid(41), "ID", :seed)
        cancel_order!(f.ask, f.book, a, f.sim, f.params)
        @test only(f.sim["events"]).type == 3 && length(f.sim["snapshots"]) == 1
        rejected(f, f.ask, "registry", :adopt)
        rejected(f, f.ask, "ID", :seed)

        f = fixture(policy; seed=false)
        a, b = f.agents[1], f.agents[2]
        place_order!(f.book.asks, f.ask)
        rejected(f, f.ask, "owner", :adopt)
        a.orders[41] = deepcopy(f.ask)
        rejected(f, f.ask, "owner", :adopt)
        a.orders[41] = f.ask
        b.orders[41] = bid(41, 1, 2, 99.0)
        rejected(f, f.ask, "surplus", :adopt)
        place_order!(f.book.bids, b.orders[41])
        rejected(f, f.ask, "ID", :adopt)
        empty!(b.orders)
        empty!(f.book.bids)
        b.orders[7] = LimitOrder(99.0, f.ask.size, true, 7, 2, "ABC")
        place_order!(f.book.bids, b.orders[7])
        rejected(f, f.ask, "size", :adopt)
        empty!(f.book.bids)
        b.orders[7] = bid(7, 1, 2, 99.0)
        place_order!(f.book.bids, b.orders[7])
        rejected(f, market(45), "adopt", :submit)
        adopt_book!(f.book, f.agents)
        @test f.book.highest_id == 41 && (f.book.best_bid, f.book.best_ask) == (99.0, 101.0)
        @test f.book.owners[1] === a.orders && f.book.owners[2] === b.orders
        rejected(f, market(7), "ID")
        @test only(submit(f, market(45)))["order_id"] == 41
        @test [e.type for e in f.sim["events"]] == [4, 0]
        if policy == :general
            @test f.book.accepted_ids == Set((7, 41, 45))
        end
    end

    @testset "Shared quantity across distinct IDs, $policy" for policy in (:general, :increasing)
        f = fixture(policy)
        later = LimitOrder(102.0, 5, false, 44, 1, "ABC")
        seed_order!(f.book, later, f.agents)
        # Raw field constructors can borrow a later passive's quantity. Even
        # the first fill would change the later order via the incoming Ref.
        rejected(f, MarketOrder(later.size, true, 50, 2, "ABC"), "size")
        rejected(f, LimitOrder(99.0, later.size, true, 50, 2, "ABC"), "size")
        rejected(f, LimitOrder(102.0, f.ask.size, false, 50, 1, "ABC"), "size", :seed)
        @test [m["exec_size"] for m in submit(f, market(50, 6))] == [5, 1]
        @test only(f.book.live_sizes) === later.size
        cancel_order!(later, f.book, f.agents[1], f.sim, f.params)
        @test isempty(f.book.live_sizes)
    end

    @testset "Registry validation" begin
        f = fixture(:general; seed=false)
        a = f.agents[1]
        f.agents[2] = Trader(3, Dict{Int,LimitOrder}())
        rejected(f, f.ask, "owner")
        f.agents[2] = Trader(2, a.orders)
        rejected(f, f.ask, "distinct")
        @test isnothing(f.book.registry) && isempty(f.book.accepted_ids)
        f.agents[2] = Trader(2, Dict{Int,LimitOrder}())
        @test isempty(submit(f, f.ask))
    end

    @testset "One depth per snapshot buffer, $depth → $other" for (depth, other) in ((1, 2), (2, 1))
        f = fixture(:increasing)
        f.params["levels"] = depth
        submit(f, market(42, 1))
        saved = f.sim["snapshots"]
        @test length(saved) == 2 && all(s -> s isa Snapshot{depth}, saved)
        f.params["levels"] = other
        request = market(43, 1)
        rejected(f, request, "depth")
        rejected(f, f.ask, "depth", :cancel)
        rejected(f, f.ask, "depth", :modify)
        f.params["levels"] = depth
        @test only(submit(f, request))["exec_size"] == 1
        @test length(saved) == 4 && all(s -> s isa Snapshot{depth}, saved)
        f.params["levels"] = other
        f.sim["snapshots"] = Snapshot[]
        f.sim["events"] = Event[]
        @test only(submit(f, market(44, 1)))["exec_size"] == 1
        @test length(saved) == 4 && length(f.sim["snapshots"]) == 2
        @test all(s -> s isa Snapshot{other}, f.sim["snapshots"])
    end

    @testset "Recording buffers and observations, $policy" for policy in (:general, :increasing)
        for (events, snaps) in ((Event[], Snapshot[]), (Event{Int,Float64}[], Snapshot{2}[]),
                                (Any[], Any[]))
            f = fixture(policy)
            f.sim["events"], f.sim["snapshots"] = events, snaps
            submit(f, bid(42, 1))
            f.sim["current_time"] = 2
            modify_order!(f.ask, 3, f.book, f.agents[1], f.params, f.sim)
            cancel_order!(f.ask, f.book, f.agents[1], f.sim, f.params)
            @test events == [Event(1, 4, 41, 1, 101.0, false, 1, 42, 2),
                             Event(1, 1, 42, 0, 101.0, true, 2),
                             Event(2, 2, 41, 3, 101.0, false, 1),
                             Event(2, 3, 41, 3, 101.0, false, 1)]
            @test all(s -> s isa Snapshot{2}, snaps)
            @test [s.ask_volumes[1] for s in snaps] == [4, 4, 3, 0]
            @test isequal([s.ask_prices[1] for s in snaps], [101.0, 101.0, 101.0, NaN])
        end
    end

    @testset "Recheck recording after a fill, $policy" for policy in (:general, :increasing)
        for (target, key, bad, reason) in (
                (:sim, "current_time", 0, "current_time"),
                (:params, "save_events", false, "require save_events"),
                (:params, "snapshots", 1, "Bool"),
                (:params, "levels", 1, "depth"),
                (:sim, "events", Event{Int,Float32}[], "events"),
                (:sim, "snapshots", Snapshot{1}[], "separate vector"),
                (:sim, "snapshots", :alias, "separate vector"),
                (:sim, "snapshots", Any[1], "depth"),
                (:sim, "snapshots", Vector{Snapshot}(undef, 1), "depth"))
            f = fixture(policy)
            bad === :alias && (f.sim["events"] = Any[])
            submit(f, bid(42, 1))
            dict = target == :sim ? f.sim : f.params
            original = dict[key]
            dict[key] = bad === :alias ? f.sim["events"] : bad
            request = bid(43, 1)
            rejected(f, request, reason)
            rejected(f, f.ask, reason, :cancel)
            rejected(f, f.ask, reason, :modify)
            dict[key] = original
            @test only(submit(f, request))["exec_size"] == 1
            @test length(f.sim["events"]) == length(f.sim["snapshots"]) == 4
        end
    end

    @testset "Recording preflight" begin
        for (target, key, bad) in ((:sim, "current_time", nothing), (:sim, "current_time", 1.5),
                (:sim, "current_time", 0), (:params, "save_events", 1),
                (:sim, "events", nothing), (:sim, "events", Int[]),
                (:params, "snapshots", nothing), (:params, "snapshots", 1),
                (:params, "levels", 0), (:params, "levels", 2.0), (:params, "levels", typemax(Int)),
                (:sim, "snapshots", nothing), (:sim, "snapshots", Snapshot{1}[]))
            f = fixture(:general)
            d = target == :sim ? f.sim : f.params
            isnothing(bad) ? delete!(d, key) : (d[key] = bad)
            rejected(f, market(50), key)
            rejected(f, f.ask, key, :cancel)
            rejected(f, f.ask, key, :modify)
        end
        f = fixture(:general)
        f.params["save_events"] = false
        rejected(f, market(50), "snapshots")
        f.params["save_events"] = true
        f.sim["events"] = f.sim["snapshots"] = Any[]
        rejected(f, market(50), "snapshots")
        f.params["snapshots"] = false
        rejected(f, market(50, 5, 99), "owner")
        @test only(submit(f, market(50)))["exec_size"] == 5
        @test length(f.sim["events"]) == 2

        f = fixture(:increasing; record=false)
        delete!(f.sim, "current_time")
        rejected(f, market(50), "current_time")
        f.sim["current_time"] = 1
        f.params["save_events"], f.params["snapshots"], f.params["levels"] = true, true, 2
        f.sim["events"], f.sim["snapshots"] = Any[], Snapshot{2}[]
        @test only(submit(f, market(50)))["exec_size"] == 5
        @test length(f.sim["events"]) == length(f.sim["snapshots"]) == 2
    end
end
