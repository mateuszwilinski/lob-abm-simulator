# Dereference sizes and sort only price levels. Preserve FIFO within each level.
order_state(o) = (o.id, o.agent, o.symbol, o.price, o.is_bid, get_size(o))
side_state(side, rev) = [(p, order_state.(collect(side[p]))) for p in sort(collect(keys(side)); rev)]

function agent_state(a)
    fields = map(fieldnames(typeof(a))) do name
        value = getfield(a, name)
        name == :orders && return Dict(id => order_state(o) for (id, o) in value)
        name == :budget && return (value.shares, value.money)
        return value
    end
    return (typeof(a), fields)
end

function recorded_run(cfg, events, depth)
    config = copy(cfg)
    config["save_events"] = events
    config["snapshots"] = depth > 0
    config["levels"] = max(1, depth)
    state = Experiments.setup(config)
    result = Experiments.simulate(state)
    book = state.book
    final = (book.symbol, book.tick_size, book.best_bid, book.best_ask,
             side_state(book.bids, true), side_state(book.asks, false),
             Dict(id => agent_state(a) for (id, a) in state.agents))
    return (; result, final)
end

@testset "Experiment reproducibility" begin
    mktempdir() do tmp
        net = joinpath(tmp, "ring.csv")
        open(net, "w") do io
            for i in 1:8
                println(io, i, ",", mod1(i + 1, 8), ",0.25")
            end
        end
        common = ["--seed", "17", "-e", "4000", "--tick_size", "0.25"]
        args = [common; "--net"; net; "--agents"; "8"; "--setting"; "active"]
        active = Experiments.resolve(:net, args).config

        @testset "Fresh Julia processes" begin
            project = normpath(@__DIR__, "..")
            driver = joinpath(project, "experiments", "run_net_abm.jl")
            files = map(("first", "second")) do name
                dir = joinpath(tmp, name)
                run(`$(Base.julia_cmd()) --startup-file=no --project=$project $driver $args -s -p --levels 3 --dir $dir`)
                Dict(f => read(joinpath(dir, f)) for f in readdir(dir))
            end
            @test length(files[1]) == 3
            @test all(!isempty, values(files[1]))
            @test files[1] == files[2]
        end

        @testset "A, B, A with one network preset" begin
            cfg = copy(active)
            cfg["save_events"] = cfg["snapshots"] = true
            budgets = Budget[]
            runs = map((17, 18, 17)) do seed
                cfg["seed"] = seed
                state = Experiments.setup(cfg)
                budget = state.agents[1].budget
                @test all(a -> a.budget === budget, values(state.agents))
                @test all(previous -> previous !== budget, budgets)
                @test (budget.shares, budget.money) == (100, 10000.0)
                push!(budgets, budget)
                Experiments.simulate(state)
            end
            @test !isequal(runs[1]["mid_price"], runs[2]["mid_price"])
            @test isequal(runs[1], runs[3])
        end

        simple = Experiments.resolve(:simple, common).config
        cases = ((:net, active), (:simple, simple), (:classification, short_classification()))
        @testset "Recording independence for $kind" for (kind, cfg) in cases
            off = recorded_run(cfg, false, 0)
            events = recorded_run(cfg, true, 0)
            shallow = recorded_run(cfg, true, 2)
            deep = recorded_run(cfg, true, 5)
            @test !haskey(off.result, "events")
            @test !haskey(events.result, "snapshots")
            @test !isempty(events.result["events"])
            if kind === :classification
                for ids in (131:230, 231:330, 331:430, 431:530)
                    @test any(e -> e.type in (0, 1) && e.order_id > 100 && e.agent_id in ids,
                              events.result["events"])
                end
            end
            for recorded in (events, shallow, deep)
                # Empty price levels and market order prices may be NaN.
                @test isequal(recorded.result["mid_price"], off.result["mid_price"])
                @test isequal(recorded.final, off.final)
            end
            @test isequal(shallow.result["events"], events.result["events"])
            @test isequal(deep.result["events"], events.result["events"])
            short, long = shallow.result["snapshots"], deep.result["snapshots"]
            @test length(short) == length(long) == length(events.result["events"])
            @test all(s -> s isa Snapshot{2}, short)
            @test all(s -> s isa Snapshot{5}, long)
            for field in (:ask_prices, :bid_prices, :ask_volumes, :bid_volumes)
                @test all(isequal(getfield(a, field), getfield(b, field)[1:2]) for (a, b) in zip(short, long))
            end
        end
    end
end
