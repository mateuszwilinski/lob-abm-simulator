@testset "NetTraders share admitted decisions" begin
    limit, market = "LIMIT_ORDER", "MARKET_ORDER"

    # Select source sides using only the first marks of the requested family.
    # No injected side, forced admission or sampling from live streams.
    function first_side(seed, owner, kind)
        r = LOBABMSimulator.model_rng(seed, owner, kind == limit ? 4 : 5)
        randn(r)  # size
        kind == limit && randn(r)  # price
        rand(r, Bool)
    end
    buy_seed = first(s for s in 1:100 if first_side(s, 1, market))
    sell_seed = first(s for s in 1:100 if !first_side(s, 1, market))
    bid_seed = first(s for s in 1:100 if first_side(s, 1, limit) && !first_side(s, 4, market))

    function source(t, i, kind)
        m = activation(t, 1, kind)
        m["book"], m["recipient"], m["info"] = "ABC", i, nothing
        m
    end
    function setup(seed, kind, budget; stop=1)
        # Fixed demand 3, price 100 and a one-slot contact delay. Trader 2
        # cannot finance a bid but has an eligible positive link to trader 3.
        funds = isnothing(budget) ? (nothing, nothing, nothing, nothing) :
                                   (budget, Budget(0, 0.), Budget(3, 300.), Budget(3, 0.))
        agents = Dict{Int,Agent}(i => NetTrader(i, 1e-8, 1e9, 1e9, 1e9, 0., 3, 0., b)
                                 for (i,b) in enumerate(funds))
        for (i,j) in ((1,2), (2,3))
            push!(agents[i].neighbors, (j, 1.))
            push!(agents[j].neighbors, (i, 1.))
        end
        s = trading_fixture(agents, "fifo", stop, Dict())
        s.params["seed"] = seed
        push!(s.messages, source(1, 1, kind))
        s
    end

    # Check delivered and still scheduled responses together, including all
    # payload fields. A renewal has info=nothing and an update has no info.
    function run_case(s, kind, buy, admitted)
        sim, trace = trading_trace(s)
        pending = first.(drain_pending!(s.messages))
        followers = [m for m in Iterators.flatten((trace, pending)) if get(m,"info",nothing) !== nothing]
        expected = Dict{String,Any}("action"=>kind, "activation_priority"=>2, "activation_time"=>2,
                                    "book"=>"ABC", "recipient"=>2, "info"=>1, "is_bid"=>buy)
        @test followers == (admitted ? [expected] : Dict[])
        @test pending_credits(s.book) == 0
        if !admitted
            # One initiated clock and one renewal of our preloaded source.
            clocks = [m for m in pending if m["recipient"]==1 && m["action"]==kind]
            @test length(clocks)==2 && all(m -> m["info"]===nothing && m["activation_priority"]==1, clocks)
        end
        sim, trace
    end

    @testset "A resting bid spreads before its later $outcome" for outcome in (:fill, :cancel)
        s = setup(bid_seed, limit, Budget(0, 300.); stop=2)
        # Priority one removes the bid before its priority-two child arrives.
        if outcome == :fill
            push!(s.messages, source(2, 4, market))
        else
            push!(s.messages, activation(2, 1, "CANCEL_ORDER"))
        end
        sim, trace = run_case(s, limit, true, true)
        expected = Event[Event(1, 1, 1, 3, 100., true, 1)]
        if outcome == :fill
            push!(expected, Event(2, 4, 1, 3, 100., true, 1, 2, 4), Event(2, 0, 2, 0, NaN, false, 4))
            @test [m["action"] for m in trace] == [limit, market, "UPDATE_ORDER", limit]
        else
            push!(expected, Event(2, 3, 1, 3, 100., true, 1))
            @test [m["action"] for m in trace] == [limit, "CANCEL_ORDER", limit]
        end
        @test isequal(sim["events"], expected)
        @test last(trace)["recipient"]==2 && last(trace)["info"]==1
        @test sim["last_id"] == s.book.highest_id + 1  # vetoed follower
        @test isempty(s.book.bids) && isempty(s.book.asks)
    end

    @testset "Two affordable units or none" for cash in (200., 99.)
        s = setup(bid_seed, limit, Budget(0, cash))
        admitted = cash == 200.
        sim, _ = run_case(s, limit, true, admitted)
        @test sim["events"] == (admitted ? [Event(1, 1, 1, 2, 100., true, 1)] : Event[])
        @test sim["last_id"]==1 && s.book.highest_id==Int(admitted)
    end

    @testset "Empty market, funded=$funded buy=$buy" for funded in (true,false), buy in (true,false)
        s = setup(buy ? buy_seed : sell_seed, market, funded ? Budget(3, 300.) : nothing)
        admitted = !(funded && buy)
        sim, _ = run_case(s, market, buy, admitted)
        expected = admitted ? [Event(1, 0, 1, 3, NaN, buy, 1)] : Event[]
        @test isequal(sim["events"], expected)
        @test sim["last_id"]==1 && s.book.highest_id==Int(admitted)
        @test isempty(s.agents[1].orders)
    end

    @testset "Self-only fill or partial market sale (self=$self)" for self in (true,false)
        s = setup(sell_seed, market, Budget(3, 300.))
        owner, depth = self ? (1, 3) : (3, 1)
        seed_order!(s.book, LimitOrder(s.book, 100., depth, true, 1, owner), s.agents)
        s.params["first_id"] = 1
        @test account_state(s.book, 1).free_shares == 3
        sim, trace = run_case(s, market, false, true)
        @test [m["action"] for m in trace] == [market, "UPDATE_ORDER"]
        @test last(trace)["recipient"] == owner
        # Fill plus expired remainder equals the full three-share submission.
        @test isequal(sim["events"], [Event(1, 4, 1, depth, 100., true, owner, 2, 1),
                                     Event(1, 0, 2, 3-depth, NaN, false, 1)])
        @test isempty(s.book.bids) && isempty(s.book.asks) && all(a -> isempty(a.orders), values(s.agents))
        @test Tuple(account_state(s.book, 1)) == (self ? (300,3,0,0,0,0) : (400,2,0,0,0,0))
    end
end
