@testset "Calendar scheduling fields and original handles" begin
    q = EventCalendar()
    @test isempty(q) && length(q) == 0
    msg = Dict("activation_time"=>4, "activation_priority"=>typemax(Int))
    push!(q, msg)
    for field in ("activation_time", "activation_priority")
        for value in (true, false, 1.0, Int32(1), "1", nothing)
            bad = activation(2, 1, "bad")
            bad[field] = value
            @test_throws ArgumentError push!(q, bad)
        end
        @test_throws ArgumentError push!(q, delete!(activation(2, 1, "bad"), field))
    end
    @test length(q) == 1
    head = first(q)
    @test first(q) === head && first(head) === msg
    @test last(head) == (4, typemax(Int))
    later = activation(5, 0, "later")
    push!(q, later)
    @test pop!(q) === msg
    @test pop!(q) === later
    @test isempty(q)
end

@testset "Identical payloads represent independent occurrences" begin
    due = [activation(4, 1, "noop") for _ in 1:2]
    future = [activation(5, 1, "later") for _ in 1:2]
    @test_throws ArgumentError clock_fixture(PriorityQueue, 1, 4, deepcopy(due)...)
    parent = activation(4, 1, "twins")
    s = clock_fixture(EventCalendar, 1, 4, due..., parent, future...)
    processed, cutoff = Dict[], Dict[]
    function observe(stage, msg, added, depth)
        stage === :processed && push!(processed, msg)
        stage === :cutoff && push!(cutoff, msg)
    end
    diagnose(s, observe)
    children = s.params["children"]
    @test length(processed) == 5 && count(m -> m === parent, processed) == 1
    @test only(cutoff) === first(first(s.messages))
    pending = first.(drain_pending!(s.messages))
    @test length(pending) == 2
    for (pair, observed) in ((due, processed), (children, processed), (future, pending))
        @test pair[1] == pair[2] && pair[1] !== pair[2]
        @test all(m -> count(x -> x === m, observed) == 1, pair)
    end
end

@testset "Priority ties and same-time replies" begin
    function dispatch(backend, messages)
        s = clock_fixture(backend, 1, 4, deepcopy(messages)...)
        seen = Dict[]
        diagnose(s, (stage, msg, added, depth) -> stage === :processed && push!(seen, msg))
        return seen, drain_pending!(s.messages)
    end
    # Future work can affect heap ties. Compare each input with its own legacy
    # run without assigning a model-level order to tied activations.
    for later in (false, true)
        messages = [activation(4, 1, string(i)) for i in 1:4]
        later && push!(messages, activation(5, 1, "5"))
        trace, pending = dispatch(EventCalendar, messages)
        @test (trace, pending) == dispatch(PriorityQueue, messages)
        @test sort([m["action"] for m in trace]) == ["1", "2", "3", "4"]
        @test first.(pending) == messages[5:end]
    end
    parents = [activation(4, 1, name) for name in ("left", "right")]
    trace, pending = dispatch(EventCalendar, parents)
    @test (trace, pending) == dispatch(PriorityQueue, parents)
    @test [m["activation_priority"] for m in trace] == [1, 0, 1, 0]
    @test all(i -> trace[i+1]["action"] == trace[i]["action"] * "-child", (1, 3))
end

@testset "Interleaved heap operations, seed $seed" for seed in 1:4
    rng = Xoshiro(seed)
    legacy, calendar = PriorityQueue(), EventCalendar()
    live = Dict[]
    # A linear scan checks the minimum independently of both heap implementations.
    key(m) = (m["activation_time"], m["activation_priority"])
    for i in 1:116 # up to 16 residual entries after the 100 mixed operations
        if i <= 100 && (isempty(live) || (length(live) < 16 && rand(rng, Bool)))
            msg = activation(rand(rng, 1:4), rand(rng, (0, 1, 2, typemax(Int))), string(i))
            LOBABMSimulator.add_new_msgs!(legacy, Dict[copy(msg)])
            push!(calendar, msg)
            push!(live, msg)
        elseif !isempty(live)
            msg = pop!(calendar)
            @test msg == dequeue!(legacy)
            deleteat!(live, only(findall(m -> m === msg, live)))
        else
            break
        end
        @test length(calendar) == length(legacy) == length(live)
        if !isempty(live)
            @test last(first(calendar)) == last(peek(legacy)) == minimum(key, live)
        end
    end
    @test isempty(calendar) && isempty(legacy)
end

@testset "All 60 opening maker activations" begin
    function opening(backend)
        s = Experiments.setup(short_classification())
        s.params["end_time"] = 1
        queue = backend()
        makers = Int[]
        function observe(stage, m, added, depth)
            stage === :processed || return
            @test m["action"] == "LADDER_ORDERS" && m["activation_time"] == 1
            push!(makers, m["recipient"])
        end
        result = LOBABMSimulator._run_simulation(s.agents, s.book, queue, s.params, observe)
        @test sort(makers) == collect(1:60)
        return makers, result, drain_pending!(queue), rand(UInt64, 4)
    end
    @test isequal(opening(EventCalendar), opening(PriorityQueue))
end
