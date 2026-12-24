include("../benchmark/diagnostics.jl")

@testset "Scheduler observer" begin
    # Process a real no-op update and stop on the first message past the horizon.
    function fixture()
        agent = NoiseTrader(1, 1e9, 1e9, 1e9, 1.0, 5, 1.5)
        params = Dict{Any,Any}("initial_time"=>1, "end_time"=>8, "first_id"=>1,
                               "save_events"=>true, "snapshots"=>false)
        messages = PriorityQueue()
        LOBABMSimulator.add_new_msgs!(messages, Dict[
            Dict("action"=>"UPDATE_ORDER", "activation_time"=>t,
                 "activation_priority"=>1, "recipient"=>1) for t in (4, 9)])
        Random.seed!(17)
        return (; agents=Dict{Int,Agent}(1=>agent), book=Book("ABC", 0.01; id_policy=:increasing), messages, params)
    end
    plain = fixture()
    expected = Experiments.simulate(plain)
    counts = SchedulerCounts()
    observed = fixture()
    result = diagnose(observed, counts)
    @test counts.actions == Dict("UPDATE_ORDER" => 1)
    @test counts.processed == 1 && counts.dequeued == 2
    @test counts.enqueued == counts.max_queue == 5  # Two preloaded and three initial actions.
    @test length(observed.messages) == 3
    @test isequal(collect(plain.messages), collect(observed.messages))
    @test isempty(result["events"]) && result["current_time"] == 8
    @test isequal(expected, result)
    @test isequal(final_state(plain), final_state(observed))
end
