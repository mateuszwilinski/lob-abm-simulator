# The scheduler's random index refers to insertion order among the current
# eligible occurrences. No draw is needed for the last occurrence in a group.
function expected_decisions(mode, rng, scheduled)
    pending = copy(scheduled)
    order = empty(pending)
    while !isempty(pending)
        i = mode == "fifo" || length(pending) == 1 ? 1 : rand(rng, 1:length(pending))
        push!(order, popat!(pending, i))
    end
    return order
end

function trading_fixture(agents, mode, stop, ranks)
    params = Dict{String,Any}("seed"=>17, "initial_time"=>1, "end_time"=>stop, "first_id"=>0,
        "fundamental_dynamics"=>fill(100.0, stop), "save_events"=>true, "snapshots"=>false,
        "scheduler"=>Dict("tie_break"=>mode, "tie_seed"=>17, "agent_priority"=>ranks))
    return (; agents, book=Book("ABC", 0.01; id_policy=:increasing), messages=EventCalendar(), params)
end

function trading_trace(s)
    trace = Dict[]
    result = diagnose(s, (stage, msg, added, depth) -> stage === :processed && push!(trace, copy(msg)))
    return result, trace
end

struct SettlementProbe <: Agent
    id::Int
    orders::Dict{Int,LimitOrder}
end
LOBABMSimulator.initiate!(::SettlementProbe, book, params) = Dict[]
probe_request(t, p, name) = merge(activation(t, p, name), Dict("recipient"=>3))

function LOBABMSimulator.action!(a::SettlementProbe, book, agents, params, sim, msg)
    msg["action"] == "future" && return Dict[]
    if msg["action"] == "sweep"
        replies = Dict[]
        for (size, bid) in ((3, true), (2, false))
            order = MarketOrder(size, bid, LOBABMSimulator.next_order_id!(sim), a.id, book.symbol)
            append!(replies, pass_order!(book, order, agents, sim, params))
        end
        # A newly eligible, higher-ranked decision must still wait for every credit.
        push!(replies, merge(activation(1, 1, "BIG_ORDER"), Dict("recipient"=>4)))
        params["inject"] && push!(replies, probe_request(2, 1, "future"))
        return replies
    end
    push!(params["seen"], (book.best_bid, book.best_ask,
                           Tuple(account_state(book, 1)), Tuple(account_state(book, 2))))
    return Dict[]
end

@testset "Settlement across requests and future independence ($mode)" for mode in ("fifo", "random")
    function sweep(inject)
        agents = Dict{Int,Agent}(i => NetTrader(i, 1e9, 1e9, 1e9, 1e9, 0.0, 1, 0.0,
                                               Budget(10, 1000.0))
                                 for i in 1:2)
        agents[3] = SettlementProbe(3, Dict{Int,LimitOrder}())
        agents[4] = MarketTaker(4, 1e9, 1, 0.0, 1, 1, 0.0)
        s = trading_fixture(agents, mode, 1, Dict("NetTrader"=>1, "MarketTaker"=>-1))
        s.params["inject"], s.params["seen"] = inject, Tuple[]
        s.params["first_id"] = 4
        for (id, price, owner, size) in ((1, 101., 1, 1), (2, 102., 2, 3),
                                         (3, 99., 2, 1), (4, 97., 1, 3))
            seed_order!(s.book, LimitOrder(s.book, price, size, price < 100, id, owner), agents)
        end
        # A follower at rank +1 is scheduled first. Its buy will hit its own
        # residual ask after the rank-zero readers, despite their larger priority.
        push!(s.messages, merge(activation(1, 2, "MARKET_ORDER"),
                                Dict{String,Any}("recipient"=>2, "info"=>1, "is_bid"=>true)))
        readers = ["d", "b", "c", "a"]
        for name in readers
            inject && push!(s.messages, probe_request(2, 1, "future"))
            push!(s.messages, probe_request(1, 3, name))
        end
        push!(s.messages, probe_request(1, 1, "sweep"))
        result, trace = trading_trace(s)
        rng = Xoshiro(17)
        @test [m["action"] for m in trace] == vcat("sweep", fill("UPDATE_ORDER", 4), "BIG_ORDER",
            expected_decisions(mode, rng, readers), "MARKET_ORDER", "UPDATE_ORDER")
        # Trader 1 reserved 3 × 97 and sold one unit at 101. Trader 2
        # reserved 99 and sold two units at 102. Both bought one unit.
        first_owner = (1000 - 3*97 + 101, 10, 2*97, 0, 0, 0)
        second_owner = (1000 - 99 + 2*102, 8, 0, 1, 0, 0)
        @test s.params["seen"] == fill((97., 102., first_owner, second_owner), 4)
        @test Tuple(account_state(s.book, 1)) == first_owner
        # The follower's self-fill converts its last reserved share to a free share.
        @test Tuple(account_state(s.book, 2)) == (1105, 9, 0, 0, 0, 0)
        @test result["last_id"] == s.book.highest_id == 7
        fills = [e for e in result["events"] if e.type == 4]
        @test [e.cross_order for e in fills] == [5, 5, 6, 6, 7]
        @test last(fills).agent_id == last(fills).cross_agent == 2
        updates = [m for m in trace if m["activation_priority"] == 0]
        delivered = [(m["recipient"], m["order_id"], m["exec_price"], m["exec_size"], m["is_bid"])
                     for m in updates]
        @test delivered == [(e.agent_id, e.order_id, e.price, e.size, e.direction == -1) for e in fills]
        @test [m["order_id"] for m in updates] == [1, 2, 3, 4, 2]
        @test [m["order_size"] for m in updates] == [0, 1, 0, 2, 0]
        pending = first.(drain_pending!(s.messages))
        @test count(m -> m["action"] == "future", pending) == (inject ? 5 : 0)
        draws = rand(copy(s.messages.rng), UInt64, 12)
        @test draws == rand(rng, UInt64, 12)
        return (result, trace, final_state(s), filter(m -> m["action"] != "future", pending),
                draws, rand(copy(Random.default_rng()), UInt64, 12))
    end
    @test isequal(sweep(false), sweep(true))
end

@testset "Competing expiry and scheduled chunks ($mode, rank $rank)" for mode in ("fifo", "random"), rank in (-1, 1)
    agents = Dict{Int,Agent}(1=>Chartist(1, 1e9, 1e9, 1.0, 0.0, 1, 2, 0.0),
                            2=>MarketTaker(2, 1e9, 1, 0.0, 3, 2, 0.0))
    s = trading_fixture(agents, mode, 3, Dict("Chartist"=>rank))
    s.params["first_id"] = 2
    # Cover either direction sampled by the taker. Both orders expire at t=2.
    for id in 1:2
        seed_order!(s.book, LimitOrder(s.book, 97.0 + 2 * id, 2, id == 1, id, 1), agents)
        push!(s.messages, merge(activation(2, 1, "CANCEL_ORDER"), Dict("order_id"=>id)))
    end
    push!(s.messages, merge(activation(1, 1, "BIG_ORDER"), Dict("recipient"=>2)))
    result, trace = trading_trace(s)
    chunks = [m for m in trace if m["action"] == "MARKET_ORDER"]
    @test [(m["activation_time"], m["chunk"], m["activation_priority"]) for m in chunks] ==
          [(2, 2, 1), (3, 1, 1)]
    @test count(m -> m["action"] == "CANCEL_ORDER", trace) == 2
    types = [e.type for e in result["events"]]
    if rank == -1
        @test types == [3, 3, 0, 0]
    else
        # The filled order's expiry is delivered but has nothing left to cancel.
        @test types == [4, 0, 3, 0]
        @test [m["action"] for m in trace[2:3]] == ["MARKET_ORDER", "UPDATE_ORDER"]
    end
    @test isempty(agents[1].orders)
end

@testset "Sources, equal-ranked types and propagated decisions ($mode)" for mode in ("fifo", "random")
    agents = Dict{Int,Agent}(id=>NetTrader(id, 1e-8, 1e9, 1e9, 1e9, 0.0, 1, 0.0,
                                         Budget(10, 1000.0)) for id in 1:5)
    append!(agents[1].neighbors, [(3, 1.0), (2, 1.0)])
    agents[6] = Fundamentalist(6, 1e9, 1e9, 1.0, 0.0, 1, 1, 0.0)
    agents[7] = Chartist(7, 1e9, 1e9, 1.0, 0.0, 1, 1, 0.0)
    s = trading_fixture(agents, mode, 2, Dict("Chartist"=>1))
    for id in (1, 5, 6, 4, 7)
        msg = activation(id == 1 ? 1 : 2, 1, id <= 5 ? "LIMIT_ORDER" : "CANCEL_ORDER")
        msg["recipient"] = id
        id <= 5 ? (msg["info"] = nothing) : (msg["order_id"] = 9999)
        push!(s.messages, msg)
    end
    _, trace = trading_trace(s)
    due = [m for m in trace if m["activation_time"] == 2 && m["activation_priority"] != 0]
    rng = Xoshiro(17)
    @test [m["recipient"] for m in due] == vcat(expected_decisions(mode, rng, [5, 6, 4]),
                                               expected_decisions(mode, rng, [3, 2]), 7)
    @test [m["activation_priority"] for m in due] == [1, 1, 1, 2, 2, 1]
    @test all(m -> m["info"] == 1 && m["is_bid"] == first(trace)["is_bid"], due[4:5])
end

@testset "Opening schedule and complete ladder renewal ($mode)" for mode in ("fifo", "random", "legacy")
    s = Experiments.setup(short_classification())
    s.params["end_time"] = 1
    scheduled = [id for (id, agent) in s.agents if agent isa MarketMaker]
    if mode == "legacy"
        s = merge(s, (; messages=PriorityQueue()))
    else
        s.params["scheduler"] = Dict("tie_break"=>mode, "tie_seed"=>17)
    end
    # The first maker must cancel its prior quote and post its entire ladder in one turn.
    seed_order!(s.book, LimitOrder(s.book, 125.0, 1, false, 101, 1), s.agents)
    result, trace = trading_trace(s)
    @test all(m -> m["action"] == "LADDER_ORDERS" && m["activation_time"] == 1, trace)
    makers = [m["recipient"] for m in trace]
    @test sort(makers) == collect(1:60)
    if mode != "legacy"
        @test makers == expected_decisions(mode, Xoshiro(17), scheduled)
    end
    rows = result["events"]
    @test [e.agent_id for e in rows] ==
          [id for id in makers for _ in 1:(2 * (1 + s.agents[id].K) + (id == 1))]
    @test only(e for e in rows if e.type != 1) == Event(1, 3, 101, 1, 125.0, false, 1)
    @test rows[findfirst(e -> e.agent_id == 1, rows)].type == 3
end

@testset "Legacy propagation uses its original subpriority" begin
    function contact(backend)
        agents = Dict{Int,Agent}(i=>NetTrader(i, 1e-8, 1e9, 1e9, 1e9, 0.0, 1, 0.0,
                                              Budget(10, 1000.0)) for i in 1:2)
        push!(agents[1].neighbors, (2, 1.0))
        s = trading_fixture(agents, "fifo", 1, Dict())
        delete!(s.params, "scheduler")
        q = backend()
        m = activation(1, 1, "LIMIT_ORDER")
        m["info"] = nothing
        LOBABMSimulator.add_new_msgs!(q, Dict[m])
        run_simulation(agents, s.book, q, s.params)
        return only(msg for (msg, _) in drain_pending!(q) if get(msg, "info", nothing) == 1)
    end
    legacy, calendar = contact(PriorityQueue), contact(EventCalendar)
    priority = Xoshiro(UInt64[0x4c4f4241424d524e, 1, 17, 1, 11])
    @test legacy["activation_priority"] == rand(priority, 2:2_000_000_000_000)
    @test merge(legacy, Dict("activation_priority"=>2)) == calendar
end

@testset "Fixed heterogeneous path through the first shock ($mode)" for mode in ("random", "fifo")
    function prefix_run(stop)
        cfg = short_classification()
        cfg["scheduler"] = Dict("tie_break"=>mode)
        cfg["snapshots"] = true
        cfg["levels"] = 2
        # Both setups build the same 60,000-step fundamental path.
        s = Experiments.setup(cfg)
        s.params["end_time"] = stop
        @test s.params["fundamental_dynamics"][14999:15000] == [100.0, 70.0]
        return trading_trace(s)
    end
    short, early = prefix_run(15010)
    long, full = prefix_run(15020)
    through = findall(e -> e.time <= 15010, long["events"])
    @test isequal(early, [m for m in full if m["activation_time"] <= 15010])
    @test isequal(short["mid_price"], long["mid_price"][1:15010])
    @test isequal(short["events"], long["events"][through])
    @test isequal(short["snapshots"], long["snapshots"][through])
end
