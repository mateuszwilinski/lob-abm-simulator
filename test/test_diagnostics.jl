include("../benchmark/diagnostics.jl")
using DataStructures: dequeue!

# Use the actual removal order. A shallow PriorityQueue copy can reorder ties.
pending_head(q::PriorityQueue) = peek(q)
pending_head(q::EventCalendar) = first(q)
function drain_pending!(q)
    entries = Pair[]
    while !isempty(q)
        head = pending_head(q)
        removed = q isa PriorityQueue ? dequeue!(q) : pop!(q)
        @assert removed === first(head)
        push!(entries, head)
    end
    return entries
end

@testset "Scheduler observer ($backend)" for backend in (PriorityQueue, EventCalendar)
    # Process a real no-op update and stop on the first message past the horizon.
    function fixture()
        agent = NoiseTrader(1, 1e9, 1e9, 1e9, 1.0, 5, 1.5)
        params = Dict{Any,Any}("initial_time"=>1, "end_time"=>8, "first_id"=>1,
                               "save_events"=>true, "snapshots"=>false)
        messages = backend()
        LOBABMSimulator.add_new_msgs!(messages, Dict[
            Dict("action"=>"UPDATE_ORDER", "activation_time"=>t,
                 "activation_priority"=>0, "recipient"=>1) for t in (4, 9)])
        params["seed"] = 17
        return (; agents=Dict{Int,Agent}(1=>agent), book=Book("ABC", 0.01; id_policy=:increasing), messages, params)
    end
    plain = fixture()
    expected = Experiments.simulate(plain)
    next_draws = ambient_tail()
    counts = SchedulerCounts()
    observed = fixture()
    result = diagnose(observed, counts)
    @test counts.actions == Dict("UPDATE_ORDER" => 1)
    @test ambient_tail() == next_draws
    @test counts.processed == counts.dequeued == 1
    @test counts.enqueued == counts.max_queue == 5  # Two preloaded and three initial actions.
    @test length(observed.messages) == 4
    @test counts.cutoff_time == first(pending_head(observed.messages))["activation_time"] == 9
    @test counts.enqueued == counts.processed + length(observed.messages)
    @test isequal(drain_pending!(plain.messages), drain_pending!(observed.messages))
    @test isempty(result["events"]) && result["current_time"] == 8
    @test isequal(expected, result)
    @test isequal(final_state(plain), final_state(observed))
end

@testset "Selection counts exclude settlements" begin
    s = Experiments.setup(short_classification())
    s.params["end_time"] = 1
    counts = SchedulerCounts()
    diagnose(s, counts)
    @test counts.max_eligible == counts.decisions == 60
    @test counts.tied_decisions == 59
    @test counts.processed == counts.decisions + get(counts.actions, "UPDATE_ORDER", 0)
end
