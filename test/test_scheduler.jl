# Distinct action names also make distinct dictionary keys at equal priorities.
struct ClockTrader <: Agent
    id::Int
    orders::Dict{Int,LimitOrder}
end

function LOBABMSimulator.initiate!(::ClockTrader, book, params)
    params["initiations"] += 1
    return Dict[]
end

activation(t, priority, name) = Dict{String,Any}(
    "activation_time"=>t, "activation_priority"=>priority, "recipient"=>1, "action"=>name)

function LOBABMSimulator.action!(agent::ClockTrader, book, agents, params, sim, msg)
    t, name = sim["current_time"], msg["action"]
    push!(params["trace"], (t, name, mid_price(book), sim["mid_price"][t]))
    if name in ("bid", "ask", "restore")
        id = LOBABMSimulator.next_order_id!(sim)
        price = name == "bid" ? 99.0 : name == "ask" ? 101.0 : 103.0
        order = LimitOrder(book, price, 1, name == "bid", id, agent.id)
        return pass_order!(book, order, agents, sim, params)
    elseif name == "remove"
        cancel_order!(agent.orders[2], book, agent, sim, params)
    elseif name == "parent"
        return Dict[activation(t + 2, 1, "later"), activation(t, 0, "child"),
                    activation(t + 1, 1, "next")]
    elseif name == "twins"
        # Keep the original reply handles outside their identical payloads.
        params["children"] = Dict[activation(t, 0, "child") for _ in 1:2]
        return params["children"]
    elseif name in ("left", "right")
        return Dict[activation(t, 0, name * "-child")]
    end
    return Dict[]
end

function clock_fixture(backend, start, stop, messages...)
    agents = Dict{Int,Agent}(1=>ClockTrader(1, Dict{Int,LimitOrder}()))
    book = Book("ABC", 0.01)
    queue = backend()
    LOBABMSimulator.add_new_msgs!(queue, Dict[messages...])
    params = Dict{String,Any}("initial_time"=>start, "end_time"=>stop, "first_id"=>0,
                              "save_events"=>false, "initiations"=>0, "trace"=>Tuple[])
    return (; agents, book, messages=queue, params)
end

@testset "Scheduler before the horizon ($backend)" for backend in (PriorityQueue, EventCalendar)
    s = clock_fixture(backend, 3, 10, activation(3, 2, "ask"), activation(3, 1, "bid"),
                      activation(3, 3, "read"), activation(5, 1, "remove"),
                      activation(7, 1, "restore"))
    result = Experiments.simulate(s)
    @test s.params["initiations"] == 1
    @test isequal(s.params["trace"], [(3, "bid", NaN, NaN), (3, "ask", NaN, NaN),
                  (3, "read", 100.0, NaN), (5, "remove", 100.0, NaN), (7, "restore", NaN, NaN)])
    @test isequal(result["mid_price"], [NaN, NaN, 100., 100., NaN, NaN, 101., 101., 101., 101.])
    @test isempty(s.messages)
    @test result["current_time"] == 10
    past = clock_fixture(backend, 3, 10, activation(2, 1, "past"))
    @test_throws "in the past" Experiments.simulate(past)
    @test isempty(past.params["trace"])
end

@testset "Inclusive scheduler boundary ($backend)" for backend in (PriorityQueue, EventCalendar)
    for (start, stop) in ((0, 4), (-1, 3), (3, 2), (1, 0), (1.0, 2), (1, 2.0),
                          (Int32(1), 2), (1, Int32(2)), (true, 2), (1, false),
                          (nothing, 2), (1, nothing))
        s = clock_fixture(backend, start, stop, activation(3, 1, "untouched"))
        isnothing(start) && delete!(s.params, "initial_time")
        isnothing(stop) && delete!(s.params, "end_time")
        pending = deepcopy(pending_head(s.messages))
        Random.seed!(17)
        expected = rand(copy(Random.default_rng()), UInt64, 4)
        @test_throws ArgumentError Experiments.simulate(s)
        @test s.book.seeding && isnothing(s.book.registry)
        @test s.params["initiations"] == 0 && isempty(s.params["trace"])
        @test only(drain_pending!(s.messages)) == pending && rand(UInt64, 4) == expected
    end

    empty_run = clock_fixture(backend, 2, 4)
    counts = SchedulerCounts()
    result = diagnose(empty_run, counts)
    @test result["current_time"] == 4 && isequal(result["mid_price"], fill(NaN, 4))
    @test counts.enqueued == counts.processed == counts.dequeued == 0
    @test isnothing(counts.cutoff_time)

    # A real maker initiates at the start, even when it is also the last tick.
    maker = MarketMaker(1, 1e9, 0, 1.0, 1)
    book, queue = Book("ABC", 0.01), backend()
    params = Dict{String,Any}("seed"=>17, "initial_time"=>1, "end_time"=>1, "first_id"=>0,
                              "save_events"=>false, "fundamental_dynamics"=>[100.0])
    result = run_simulation(Dict{Int,Agent}(1=>maker), book, queue, params)
    @test result["current_time"] == 1 && result["mid_price"] == [100.0]
    @test (book.best_bid, book.best_ask) == (99.0, 101.0)
    @test length(queue) == 1 && first(pending_head(queue))["activation_time"] > 1

    future = [activation(6, 1, "first"), activation(6, 1, "second"), activation(9, 4, "last")]
    for due in ([], [activation(5, 1, "parent"), activation(5, 2, "waiting")])
        s = clock_fixture(backend, 1, 5, due..., deepcopy(future)...)
        counts = SchedulerCounts()
        result = diagnose(s, counts)
        expected = deepcopy(future)
        if isempty(due)
            @test isempty(s.params["trace"])
        else
            @test [x[2] for x in s.params["trace"]] == ["parent", "child", "waiting"]
            append!(expected, [activation(6, 1, "next"), activation(7, 1, "later")])
        end
        # Compare each payload and priority without imposing heap order among ties.
        pending = drain_pending!(s.messages)
        @test length(pending) == length(expected)
        for m in expected
            pair = m => (m["activation_time"], m["activation_priority"])
            @test count(==(pair), pending) == 1
        end
        @test result["current_time"] == 5 && all(isnan, result["mid_price"])
        @test counts.cutoff_time == 6
        @test counts.dequeued == counts.processed == sum(values(counts.actions))
        @test counts.enqueued == counts.processed + length(pending)
    end

    s = clock_fixture(backend, 1, 2, (activation(2, 1, name) for name in ("b", "c", "a"))...)
    counts = SchedulerCounts()
    result = diagnose(s, counts)
    @test sort([x[2] for x in s.params["trace"]]) == ["a", "b", "c"]
    @test counts.enqueued == counts.dequeued == counts.processed == 3
    @test result["current_time"] == 2 && isempty(s.messages) && isnothing(counts.cutoff_time)
end

# Only the buyer is scripted. Both sellers process real NetTrader notifications.
struct TerminalBuyer <: Agent
    id::Int
    orders::Dict{Int,LimitOrder}
end
LOBABMSimulator.initiate!(::TerminalBuyer, book, params) = Dict[]

function LOBABMSimulator.action!(a::TerminalBuyer, book, agents, params, sim, msg)
    if msg["action"] == "SWEEP"
        id = LOBABMSimulator.next_order_id!(sim)
        return pass_order!(book, MarketOrder(5, true, id, a.id, book.symbol), agents, sim, params)
    elseif msg["action"] == "BID"
        # This decision must see the sweep and both passive credits.
        price = mid_price(book)
        params["seen"] = (price, agents[1].budget.money, agents[2].budget.money)
        id = LOBABMSimulator.next_order_id!(sim)
        replies = pass_order!(book, LimitOrder(book, price, 1, true, id, a.id), agents, sim, params)
        params["allocated"] = sim["last_id"]
        push!(replies, Dict("action"=>"EXPIRE", "activation_time"=>sim["current_time"] + 1,
                            "activation_priority"=>1, "recipient"=>a.id, "order_id"=>id))
        return replies
    end
    @assert msg["action"] == "EXPIRE"
    cancel_order!(a.orders[msg["order_id"]], book, a, sim, params)
    return Dict[]
end

@testset "Terminal fills, passive credits and longer-run prefix" begin
    function trade(backend, horizon, depth)
        book = Book("ABC", 0.01; id_policy=:increasing)
        agents = Dict{Int,Agent}(i => NetTrader(i, 1e9, 1e9, 1e9, 1e9, 0.0, 1, 0.0,
                                               Budget(10, 1000.0)) for i in 1:2)
        agents[3] = TerminalBuyer(3, Dict{Int,LimitOrder}())
        for o in (LimitOrder(book, 101.0, 2, false, 1, 1), LimitOrder(book, 102.0, 4, false, 2, 2),
                  LimitOrder(book, 99.0, 1, true, 3, 3))
            seed_order!(book, o, agents)
        end
        params = Dict{String,Any}("seed"=>17, "initial_time"=>1, "end_time"=>horizon, "first_id"=>3,
                                  "save_events"=>depth >= 0, "snapshots"=>depth > 0, "levels"=>depth)
        messages = backend()
        LOBABMSimulator.add_new_msgs!(messages, Dict[
            Dict("action"=>action, "recipient"=>3, "activation_time"=>4, "activation_priority"=>p)
            for (p, action) in enumerate(("SWEEP", "BID"))])
        trace, boundary = Dict[], Ref{Any}()
        model = Ref{Any}()
        function capture(counter, queue)
            return (deepcopy(final_state((; book, agents))), counter, book.highest_id,
                    drain_pending!(queue), stream_tail(model[], queue), ambient_tail())
        end
        function observe(stage, msg, added, depth)
            stage == :processed || return
            push!(trace, copy(msg))
            if msg["action"] == "BID"
                # The last decision at T has enqueued its expiry. Slot T is not complete yet.
                boundary[] = capture(params["allocated"], deepcopy(messages))
            end
        end
        result = LOBABMSimulator._run_simulation(agents, book, messages, params, observe; capture=x -> model[]=x)
        @test result["current_time"] == horizon
        @test params["seen"] == (100.5, 1000.0 + 2 * 101.0, 1000.0 + 3 * 102.0)
        if horizon == 4
            @test result["last_id"] == book.highest_id == 5
            @test (book.best_bid, book.best_ask) == (100.5, 102.0)
            @test isempty(agents[1].orders) && only(keys(agents[2].orders)) == 2
            @test only(book.asks[102.0]) === agents[2].orders[2]
            @test get_size(agents[2].orders[2]) == 1
            @test sort(collect(keys(agents[3].orders))) == [3, 5]
            @test only(book.bids[100.5]) === agents[3].orders[5]
            @test (agents[1].budget.shares, agents[2].budget.shares) == (8, 6)
            @test Tuple(account_state(book, 1)) == (1202, 8, 0, 0, 0, 0)
            @test Tuple(account_state(book, 2)) == (1306, 6, 0, 1, 0, 0)
            @test length(messages) == 7 # six renewals and the new expiry
            @test last(pending_head(messages)) == (5, 1)
            # Verify the boundary copy against the actual drain, including ties.
            @test isequal(capture(result["last_id"], messages), boundary[])
        end
        return (; result, trace, boundary=boundary[])
    end

    function compare_trade(horizon, depth)
        legacy = trade(PriorityQueue, horizon, depth)
        calendar = trade(EventCalendar, horizon, depth)
        # The legacy queue has no settlement tie guarantee.
        @test isequal(calendar.result, legacy.result)
        @test sort([m["order_id"] for m in legacy.trace if m["action"] == "UPDATE_ORDER"]) == [1, 2]
        return calendar
    end
    runs = [compare_trade(4, depth) for depth in (-1, 0, 2, 5)]
    off, events, shallow, deep = runs
    @test !haskey(off.result, "events") && !haskey(events.result, "snapshots")
    for run in runs
        @test isequal(run.boundary, off.boundary)
        @test run.result["mid_price"] == [100.0, 100.0, 100.0, 101.25]
        @test [m["action"] for m in run.trace] == ["SWEEP", "UPDATE_ORDER", "UPDATE_ORDER", "BID"]
        updates = filter(m -> m["action"] == "UPDATE_ORDER", run.trace)
        @test all(m -> m["activation_priority"] == 0 && m["activation_time"] == 4 &&
                       m["book"] == "ABC", updates)
        # Passive notifications must follow execution order.
        fills = [(m["recipient"], m["order_id"], m["exec_price"], m["exec_size"],
                       m["is_bid"], m["order_size"]) for m in updates]
        @test fills == [(1, 1, 101.0, 2, false, 0), (2, 2, 102.0, 3, false, 1)]
        run === off && continue
        rows = run.result["events"]
        @test isequal(rows, Event[Event(4, 4, 1, 2, 101.0, false, 1, 4, 3),
                                   Event(4, 4, 2, 3, 102.0, false, 2, 4, 3),
                                   Event(4, 0, 4, 0, NaN, true, 3),
                                   Event(4, 1, 5, 1, 100.5, true, 3)])
        @test [(e.agent_id, e.order_id, e.price, e.size, e.direction == -1)
                    for e in rows if e.type == 4] == [x[1:5] for x in fills]
    end
    for (run, depth) in ((shallow, 2), (deep, 5))
        snaps = run.result["snapshots"]
        @test length(snaps) == 4 && all(s -> s isa Snapshot{depth}, snaps)
        @test [s.ask_volumes[1] for s in snaps] == [4, 1, 1, 1]
        @test [s.bid_prices[1] for s in snaps] == [99.0, 99.0, 99.0, 100.5]
    end

    longer = compare_trade(5, 2)
    @test last(longer.trace)["action"] == "EXPIRE"
    @test shallow.trace == [m for m in longer.trace if m["activation_time"] <= 4]
    @test isequal(shallow.boundary, longer.boundary)
    @test longer.result["mid_price"] == [100.0, 100.0, 100.0, 101.25, 100.5]
    @test isequal(shallow.result["mid_price"], longer.result["mid_price"][1:4])
    through = findall(e -> e.time <= 4, longer.result["events"])
    @test isequal(shallow.result["events"], longer.result["events"][through])
    @test isequal(shallow.result["snapshots"], longer.result["snapshots"][through])
end
