function short_classification()
    path = joinpath(@__DIR__, "..", "experiments", "configs", "classification_2026.toml")
    return Experiments.resolve(:simple, ["--config", path, "--seed", "17", "-e", "60000"]).config
end

@testset "Published classification and 1.1a heterogeneous presets" begin
    # Independent reference, in constructor order after the ID (Table 2).
    expected = Tuple[
        ("MarketMaker(1)", 1:20, MarketMaker, (3000.0, 5, 0.25, 5)),
        ("MarketMaker(2)", 21:40, MarketMaker, (30000.0, 10, 0.5, 5)),
        ("MarketMaker(3)", 41:60, MarketMaker, (15000.0, 15, 0.25, 5)),
        ("MarketTaker(1)", 61:70, MarketTaker, (30000.0, 2000, 200.0, 100, 5, 1.5)),
        ("MarketTaker(2)", 71:80, MarketTaker, (45000.0, 1000, 200.0, 400, 5, 1.5)),
        ("MarketTaker(3)", 81:90, MarketTaker, (15000.0, 3000, 200.0, 50, 5, 1.5)),
        ("Fundamentalist(1)", 91:100, Fundamentalist, (20000.0, 10000.0, 1.0, 0.1, 10000, 5, 1.5)),
        ("Fundamentalist(2)", 101:110, Fundamentalist, (30000.0, 20000.0, 0.5, 0.1, 20000, 5, 1.5)),
        ("Fundamentalist(3)", 111:120, Fundamentalist, (40000.0, 20000.0, 0.2, 0.1, 40000, 5, 1.5)),
        ("Fundamentalist(4)", 121:130, Fundamentalist, (20000.0, 10000.0, 0.5, 0.1, 40000, 5, 1.5)),
        ("Chartist(1)", 131:230, Chartist, (20000.0, 10000.0, 1.0, 0.1, 10000, 5, 1.5)),
        ("Chartist(2)", 231:330, Chartist, (40000.0, 20000.0, 0.5, 0.1, 40000, 5, 1.5)),
        ("Chartist(3)", 331:430, Chartist, (20000.0, 10000.0, -1.0, 0.1, 10000, 5, 1.5)),
        ("Chartist(4)", 431:530, Chartist, (40000.0, 20000.0, -0.5, 0.1, 40000, 5, 1.5)),
        ("NoiseTrader(1)", 531:1590, NoiseTrader, (20000.0, 10000.0, 60000.0, 1.0, 5, 1.5)),
    ]

    path = joinpath(@__DIR__, "..", "experiments", "configs", "classification_2026.toml")
    cfg = Experiments.resolve(:simple, ["--config", path]).config
    legacy = Experiments.resolve(:simple, String[]).config
    @test cfg["end_time"] == 720_000
    @test cfg["time_unit"] == "0.1 seconds"
    @test cfg["save_events"] && !cfg["snapshots"]
    @test legacy["end_time"] == 36_000_000
    @test !legacy["save_events"] && !legacy["snapshots"]
    for c in (cfg, legacy)
        @test c["initial_time"] == c["seed"] == c["experiment"] == 1
        @test c["tick_size"] === 0.0
        @test c["levels"] == 5
        @test c["fundamental_price"] === 100.0
        @test c["quarter_prices"] == [70.0, 100.0, 70.0]
        @test c["init_volume"] == 100 && c["init_size"] == 1 && c["init_book_sigma"] === 4.0
        @test c["init_owners"] == ["Fundamentalist", "Chartist", "NoiseTrader"]
        @test length(c["groups"]) == 15
    end

    state = Experiments.setup(cfg)
    agents = state.agents
    @test length(agents) == 1590
    @test state.book.tick_size === 0.0
    initial = [o for side in (state.book.asks, state.book.bids) for level in values(side) for o in level]
    @test length(initial) == 100
    @test all(o -> get_size(o) == 1 && 91 <= o.agent <= 1590, initial)
    prices = state.params["fundamental_dynamics"]
    @test length(prices) == 720_000 && first(prices) == 100.0
    @test prices[179_999:180_001] == [100.0, 70.0, 70.0]
    @test prices[359_999:360_001] == [70.0, 100.0, 100.0]
    @test prices[539_999:540_001] == [100.0, 70.0, 70.0]

    custom = copy(cfg)
    custom["init_owners"] = ["NoiseTrader"]
    custom["end_time"] = 4000
    book = Experiments.setup(custom).book
    @test all(o.agent >= 531 for side in (book.asks, book.bids) for level in values(side) for o in level)
    for invalid in (["MarketTaker"], ["unknown"], ["Chartist", "Chartist"], String[])
        custom["init_owners"] = invalid
        @test_throws ArgumentError Experiments.setup(custom)
    end

    time_fields = (:rate, :limit_rate, :market_rate, :cancel_rate, :exit_time, :time_sigma, :horizon)
    for (index, (label, ids, model, args)) in enumerate(expected)
        for group in (cfg["groups"][index], legacy["groups"][index])
            @test group["label"] == label
            @test group["count"] == length(ids)
        end
        @test all(i -> agents[i] isa model && agents[i].id == i, ids)
        fields = fieldnames(typeof(agents[first(ids)]))[3:end]  # Skip ID and orders.
        # Funding is a separate trailing field. All 15 published groups stay unrestricted.
        @test last(fields) === :budget
        @test all(i -> map(f -> getfield(agents[i], f), fields) === (args..., nothing), ids)
        # Compare values and types without allocating the 36-million-step price history.
        old = legacy["groups"][index]
        @test all(old[string(f)] === (f in time_fields ? 100 * v : v) for (f, v) in zip(fields[1:end-1], args))
    end

    # A shorter workload moves the quarter shocks but reaches both chartist horizons.
    result = Experiments.simulate(Experiments.setup(short_classification()))
    @test result["current_time"] == 60_000
    for (_, ids, model, _) in expected
        model === Chartist || continue
        @test any(e -> e.type in (0, 1) && e.order_id > 100 && e.agent_id in ids, result["events"])
    end
end
