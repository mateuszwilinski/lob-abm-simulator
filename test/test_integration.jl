function integration_params(; snapshots)
    horizon = 100
    return Dict{String, Any}(
        "initial_time" => 1,
        "end_time" => horizon,
        "first_id" => 0,
        "tick_size" => 0.01,
        "fundamental_dynamics" => fill(100.0, horizon),
        "save_events" => true,
        "snapshots" => snapshots,
        "levels" => 3,
    )
end

function check_activity(result, params, agents)
    @test result["current_time"] == params["end_time"]
    @test length(result["mid_price"]) == params["end_time"]
    @test any(isfinite, result["mid_price"])
    events = result["events"]
    @test !isempty(events)
    @test issorted(events; by = e -> e.time)
    @test all(e -> params["initial_time"] <= e.time <= params["end_time"], events)
    @test all(e -> e isa Event, events)
    @test Set(e.agent_id for e in events) == keys(agents)
end

@testset "Network trading" begin
    params = integration_params(snapshots = false)
    params["seed"] = 17
    book = Book("ABC", params["tick_size"]; id_policy=:increasing)
    agents = Dict{Int, Agent}()
    for i in 1:4
        agents[i] = NetTrader(i, 2.0, 3.0, 10.0, 16.0, 0.5, 2, 0.5, Budget(1000, 100000.0))
    end
    for (i, j) in [(1, 2), (2, 3), (3, 4), (4, 1)]
        push!(agents[i].neighbors, (j, 0.25))
        push!(agents[j].neighbors, (i, 0.25))
    end

    result = run_simulation(agents, book, PriorityQueue(), params)
    check_activity(result, params, agents)
    @test !haskey(result, "snapshots")
end

@testset "Heterogeneous trading with snapshots" begin
    params = integration_params(snapshots = true)
    params["seed"] = 23
    book = Book("ABC", params["tick_size"]; id_policy=:increasing)
    agents = Dict{Int, Agent}(
        1 => NoiseTrader(1, 2.0, 6.0, 12.0, 0.2, 2, 0.5),
        2 => MarketMaker(2, 5.0, 3, 0.25, 5),
        3 => MarketTaker(3, 8.0, 2, 0.0, 6, 2, 0.0),
        4 => Chartist(4, 4.0, 6.0, 0.2, 0.1, 5, 2, 0.5),
        5 => Fundamentalist(5, 4.0, 6.0, 0.5, 0.1, 5, 2, 0.5),
    )

    result = run_simulation(agents, book, PriorityQueue(), params)
    check_activity(result, params, agents)
    @test any(e -> e.type == 4, result["events"])  # execution
    snapshots = result["snapshots"]
    levels = params["levels"]
    @test length(snapshots) == length(result["events"])
    @test all(s -> s isa Snapshot{levels}, snapshots)
    @test isequal(last(snapshots), take_snapshot(book, levels))
end
