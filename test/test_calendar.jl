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

@testset "Interleaved heap operations, seed $seed" for seed in 1:4
    rng = Xoshiro(seed)
    legacy, calendar = PriorityQueue(), EventCalendar()
    live, old = Dict[], Dict[]
    # A linear scan checks the minimum independently of both heap implementations.
    key(m) = (m["activation_time"], m["activation_priority"])
    for i in 1:116 # up to 16 residual entries after the 100 mixed operations
        if i <= 100 && (isempty(live) || (length(live) < 16 && rand(rng, Bool)))
            msg = activation(rand(rng, 1:4), rand(rng, (0, 1, 2, typemax(Int))), string(i))
            LOBABMSimulator.add_new_msgs!(legacy, Dict[copy(msg)])
            push!(calendar, msg)
            push!(live, msg)
            push!(old, msg)
        elseif !isempty(live)
            msg = pop!(calendar)
            @test msg === argmin(key, live)
            removed = dequeue!(legacy)
            @test key(removed) == minimum(key, old)
            deleteat!(old, only(findall(==(removed), old)))
            deleteat!(live, only(findall(m -> m === msg, live)))
        else
            break
        end
        @test length(calendar) == length(legacy) == length(live) == length(old)
        if !isempty(live)
            @test last(first(calendar)) == last(peek(legacy)) == minimum(key, live)
        end
    end
    @test isempty(calendar) && isempty(legacy)
end

@testset "Scheduling controls and overflow" begin
    L = LOBABMSimulator
    for seed in (0, typemax(Int))
        @test L.scheduler_settings(Dict(), seed).tie_seed == xor(seed, Int(0x5343484544554c45))
        @test L.scheduler_settings(Dict("tie_seed"=>seed), 7).tie_seed === seed
    end
    for bad in (nothing, true, -1, 1.0, "0", Int32(1), Int128(1), UInt(1))
        @test_throws ArgumentError L.scheduler_settings(Dict(), bad)
        @test_throws ArgumentError L.scheduler_settings(Dict("tie_seed"=>bad), 0)
    end
    for (backend, invalid) in ((PriorityQueue, Dict("tie_break"=>"fifo")),
                               (EventCalendar, Dict("agent_priority"=>Dict(1=>0))),
                               (EventCalendar, Dict("tie_seed"=>-1)),
                               (EventCalendar, Dict("tie_break"=>"RANDOM")))
        msg = activation(1, 1, "read")
        s = clock_fixture(backend, 1, 2, msg)
        s.params["scheduler"] = invalid
        before = copy(Random.default_rng())
        @test_throws ArgumentError Experiments.simulate(s)
        @test s.book.seeding && isnothing(s.book.registry) && s.params["initiations"] == 0
        @test length(s.messages) == 1 && first(pending_head(s.messages)) === msg
        @test rand(before, UInt64) == rand(copy(Random.default_rng()), UInt64)
    end
    q = EventCalendar()
    q.sequence = typemax(Int) - 1
    msg = activation(1, 1, "keep")
    push!(q, msg)
    @test_throws OverflowError push!(q, activation(1, 0, "overflow"))
    @test q.sequence == typemax(Int) && length(q) == 1 && pop!(q) === msg
end

@testset "Tie choices, future independence and RNG isolation" begin
    function dispatch(mode, messages, seed; extra=0)
        s = clock_fixture(EventCalendar, 1, 4, deepcopy(messages)...)
        s.params["scheduler"] = Dict("tie_break"=>mode, "tie_seed"=>seed)
        rand(UInt64, extra)
        before = copy(Random.default_rng())
        seen = Dict[]
        function observe(stage, msg, added, depth)
            @assert length(s.messages) == depth
            isempty(s.messages) || @assert first(s.messages) === first(s.messages)
            stage === :processed && push!(seen, msg)
        end
        diagnose(s, observe)
        @test rand(copy(Random.default_rng()), UInt64, 12) == rand(before, UInt64, 12)
        pending = first.(drain_pending!(s.messages))
        return seen, pending, rand(copy(s.messages.rng), UInt64, 12)
    end
    four = [activation(4, 1, string(i)) for i in 1:4]
    future = activation(5, 1, "later")
    for mode in ("random", "fifo")
        expected = copy(four)
        rng = Xoshiro(17)
        order = [popat!(expected, mode == "random" && i > 1 ? rand(rng, 1:i) : 1) for i in 4:-1:1]
        after = rand(rng, UInt64, 12)
        for i in 1:5
            msgs = insert!(copy(four), i, future)
            @test dispatch(mode, msgs, 17; extra=i) == (order, [future], after)
        end
        @test dispatch(mode, four, 17) == (order, Dict[], after)
        parents = [activation(4, 1, name) for name in ("left", "right")]
        trace, pending, _ = dispatch(mode, parents, 0)
        @test isempty(pending)
        @test [m["activation_priority"] for m in trace] == [1, 0, 1, 0]
        @test all(i -> trace[i+1]["action"] == trace[i]["action"] * "-child", (1, 3))
        singleton = [activation(3, 1, "twins"), future, copy(future)]
        @test last(dispatch(mode, singleton, 0)) == rand(Xoshiro(0), UInt64, 12)
    end
    @test length(unique(first(dispatch("random", four, seed)) for seed in 0:7)) > 1
    # Without either seed, the direct API derives the tie seed from zero.
    s = clock_fixture(EventCalendar, 1, 4, four...)
    Experiments.simulate(s)
    @test [v[2] for v in s.params["trace"]] ==
          [m["action"] for m in first(dispatch("random", four, Int(0x5343484544554c45)))]
end

@testset "Linear scheduler reference" begin
    for seed in 1:10
        @test SchedulerReference.trial(seed, 200).processed == 200
    end
end
