using Distributions: Exponential

@testset "Model RNG domains and direct API" begin
    L = LOBABMSimulator
    oracle(seed, id, role) = Xoshiro(UInt64[0x4c4f4241424d524e, 1, seed, reinterpret(UInt64, id), role])
    @test rng_tail(L.model_rng(17, 1, 1))[1:3] ==
        (0xe3de8a8122dfe718, 0x49ba61f806593157, 0xd5a0bcd77994786b)
    for seed in (0, 17, 42, typemax(Int))
        words = [rng_tail(L.model_rng(seed, role <= 14 ? 7 : 0, role)) for role in 1:16]
        @test all(words[i] == rng_tail(oracle(seed, i <= 14 ? 7 : 0, i)) for i in 1:16)
        @test length(unique(words)) == 16 && rng_tail(Xoshiro(seed)) ∉ words
    end
    for (id, role) in ((1, false), (1, 1.0), (1, 0), (1, 17), (0, 1), (7, 16), (-1, 1))
        @test_throws ArgumentError L.model_rng(0, id, role)
    end

    # Deliberately noncontiguous. A source at t=1 is followed along a triangle
    # at t=2,3,4. Omit the edge back to the immediate sender, allow a revisit.
    function triangle(backend, seed; inert=false, explicit=true)
        ids = (7, 31, 57, 91)
        agents = Dict{Int,Agent}(i => NetTrader(i, 1e-8, 1e9, 1e9, 1e9, 0.1, 1, 0.0,
                                              Budget(50, 5000.0)) for i in ids)
        for (i, j, k) in ((7,31,57), (31,7,57), (57,31,7))
            i != 7 && push!(agents[i].neighbors, (j, 1.0))
            inert && push!(agents[i].neighbors, (91, 0.0))
            push!(agents[i].neighbors, (i == 7 ? j : k, 1.0))
        end
        params = Dict{String,Any}("initial_time"=>1, "end_time"=>4, "first_id"=>0,
            "fundamental_dynamics"=>fill(100.0,4), "save_events"=>true, "snapshots"=>true, "levels"=>2)
        explicit && (params["seed"] = seed)
        q = backend()
        L.add_new_msgs!(q, Dict[Dict{String,Any}("action"=>"LIMIT_ORDER", "recipient"=>7,
                             "activation_time"=>1, "activation_priority"=>1, "info"=>nothing)])
        return (; agents, book=Book("ABC", 0.01), messages=q, params)
    end

    for backend in (EventCalendar, PriorityQueue)
        for bad in (true, Int32(1), -1, 1.0, "0")
            s = triangle(backend, bad)
            before = ambient_tail()
            @test_throws ArgumentError run_simulation(s.agents, s.book, s.messages, s.params)
            @test s.book.seeding && length(s.messages) == 1 && ambient_tail() == before
        end
        function cascade(seed; kwargs...)
            s = triangle(backend, seed; kwargs...)
            trace, marks, model = Dict[], Any[], Ref{Any}()
            observe(stage, msg, n, depth) = stage == :processed && push!(trace, copy(msg))
            before = ambient_tail()
            result = L._run_simulation(s.agents, s.book, s.messages, s.params, observe;
                    capture=x -> model[]=x, inputs=(args...) -> push!(marks,args))
            @test ambient_tail() == before
            @test [m["recipient"] for m in trace] == [7,31,57,7]
            @test [m["info"] for m in trace] == [nothing,7,31,57]
            @test all(m -> m["is_bid"] == first(trace)["is_bid"], trace)
            @test [m["activation_time"] for m in trace] == 1:4
            @test length(result["events"]) == 4
            clock, z = oracle(seed, 7, 1), oracle(seed, 7, 4)
            first_time = ceil(Int, 1 + rand(clock, Exponential(1e9)))
            @test (:start,7,"LIMIT_ORDER",0,first_time,()) in marks
            t = 1 + ceil(Int,rand(clock, Exponential(1e9)))
            @test only(filter(m -> first(m) == :attempt, marks)) ==
                (:attempt,7,"LIMIT_ORDER",1,t,(randn(z),randn(z),rand(z,Bool)))
            @test rng_tail(model[][7].limit_clock) == rng_tail(clock)
            @test rng_tail(model[][7].limit_marks) == rng_tail(z)
            @test rng_tail(model[][31].limit_marks) == rng_tail(oracle(seed,31,4))
            # Trader 31 tries both positive links, including sender 7.
            # The optional zero link costs no draw. Only 57 gets a delay.
            contact, delay = oracle(seed,31,7), oracle(seed,31,8)
            rand(contact)
            rand(contact)
            randexp(delay)
            @test rng_tail(model[][31].contact) == rng_tail(contact)
            @test rng_tail(model[][31].delay) == rng_tail(delay)
            return trace, marks, result, stream_tail(model[],s.messages), drain_pending!(s.messages)
        end
        @test isequal(cascade(0), cascade(0; explicit=false))
        @test isequal(cascade(17), cascade(17; inert=true))
        s = triangle(backend, 42)
        before = ambient_tail()
        run_simulation(s.agents, s.book, s.messages, s.params)
        @test ambient_tail() == before
    end
end

@testset "Suppressed limits and empty cancellations renew independently" begin
    function budget_case(budget)
        a = NetTrader(11, 1.0, 1e9, 1e9, 1e9, 1.0, 2, 0.1, budget)
        q = EventCalendar()
        for (t, action) in enumerate(("LIMIT_ORDER", "CANCEL_ORDER"))
            push!(q, Dict{String,Any}("recipient"=>11, "action"=>action, "activation_time"=>t,
                                     "activation_priority"=>1, "info"=>nothing))
        end
        params = Dict{String,Any}("initial_time"=>1, "end_time"=>2, "first_id"=>0, "seed"=>17,
            "fundamental_dynamics"=>[100.0,100.0], "save_events"=>true, "snapshots"=>false)
        marks = Any[]
        model = Ref{Any}()
        r = LOBABMSimulator._run_simulation(Dict{Int,Agent}(11=>a), Book("ABC",0.0), q, params,
            nothing; inputs=(args...) -> push!(marks,args), capture=x -> model[]=x)
        @test isempty(a.orders)
        return r, marks, map(rng_tail,model[][11])
    end
    poor, skipped, blocked = budget_case(Budget(0,0.0))
    rich, accepted, funded = budget_case(Budget(100,10000.0))
    @test poor["last_id"] == rich["last_id"] == 1
    @test isempty(poor["events"]) && [e.type for e in rich["events"]] == [1,3]
    @test skipped == accepted
    @test blocked.target != funded.target && merge(blocked,(target=funded.target,)) == funded
end

@testset "Interleaved runs and inert edges" begin
    function exercise(s; noise=false)
        trace, attempts, model = Dict[], Any[], Ref{Any}()
        function observe(stage, msg, n, depth)
            noise && rand(UInt64, 3)
            stage == :processed && push!(trace, copy(msg))
        end
        before = ambient_tail()
        result = LOBABMSimulator._run_simulation(s.agents, s.book, s.messages, s.params, observe;
            inputs=(args...) -> push!(attempts, args), capture=x -> model[]=x)
        @test (ambient_tail() != before) == noise
        inventory = Dict(id => (collect(keys(a.orders)), a.budget.shares, a.budget.money)
                         for (id,a) in s.agents)
        return (; result, trace, attempts, inventory, accepted=s.book.highest_id,
            bids=side_state(s.book.bids, true), asks=side_state(s.book.asks, false),
            pending=drain_pending!(s.messages), tail=stream_tail(model[],s.messages))
    end
    mktempdir() do tmp
        function config(name, edges, mode, seed)
            path = joinpath(tmp, name * ".csv")
            write(path, edges)
            cfg = Experiments.resolve(:net, ["--seed",string(seed),"--agents","4","--setting","active",
                    "--net",path,"-e","4000","-s","-p","--levels","2"]).config
            cfg["scheduler"] = Dict("tie_break"=>mode, "tie_seed"=>seed)
            return cfg
        end
        function fresh(cfg)
            before = ambient_tail()
            s = Experiments.setup(cfg)
            @test before == ambient_tail()
            return s
        end
        for mode in ("random", "fifo")
            a = config("empty","",mode,17)
            z = config("zero","1,2,0\n2,3,0\n",mode,17)
            b = config("active","1,2,0.5\n2,3,0.5\n",mode,42)
            i = config("extra","1,4,0\n1,2,0.5\n2,4,0\n2,3,0.5\n",mode,42)
            ra, rb = exercise(fresh(a)), exercise(fresh(b))
            @test isequal(ra, exercise(fresh(z)))
            @test isequal(rb, exercise(fresh(i)))
            @test !any(m -> get(m,"info",nothing) !== nothing, ra.trace)
            @test any(m -> get(m,"info",nothing) !== nothing, rb.trace)
            for forward in (true,false)
                rand(10)
                x, y = fresh(a), fresh(b)
                rand(20)
                if forward
                    @test isequal(ra, exercise(x; noise=true))
                    @test isequal(rb, exercise(y))
                else
                    @test isequal(rb, exercise(y; noise=true))
                    @test isequal(ra, exercise(x))
                end
            end
        end
    end
end
