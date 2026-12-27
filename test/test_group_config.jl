@testset "Funding by configured group" begin
    E = Experiments
    function individual!(g; money=200.0, shares=2)
        g["funding"] = "individual"
        g["money"], g["shares"] = money, shares
        return g
    end
    function unrestricted!(g)
        g["funding"] = "unrestricted"
        delete!(g, "money")
        delete!(g, "shares")
        return g
    end
    simple = E.resolve(:simple, ["-e", "32", "-s"]).config
    filter!(g -> endswith(g["label"], "(1)"), simple["groups"])
    simple["init_volume"] = 0
    for g in simple["groups"]
        g["count"] = 2
    end

    @testset "Defaults, explicit groups and independent endowments" begin
        @test all(g -> !haskey(g, "funding"), simple["groups"])
        @test all(a -> a.budget === nothing, values(E.setup(simple).agents))
        cfg = deepcopy(simple)
        for g in cfg["groups"]
            individual!(g)
        end
        a, b = E.setup(cfg), E.setup(cfg)
        @test length(a.agents) == length(b.agents) == 10
        @test length(IdDict(agent.budget => true for state in (a, b) for agent in values(state.agents))) == 20
        for state in (a, b), (id, agent) in state.agents
            @test agent.budget.account === state.book.ledger.accounts[id]
            @test account_state(state.book, id) == (; free_cash=200, free_shares=2,
                reserved_cash=0, reserved_shares=0, pending_cash=0, pending_shares=0)
        end
        inconsistent = E.make_agents(cfg["groups"])
        inconsistent[5] = NoiseTrader(5, 1.0, 1.0, 1.0, 1.0, 1, 1.0, Budget(2, 200.0))
        book = Book("ABC", 0.01)
        @test_throws "Fundamentalist(1)" E.fill_book!(book, inconsistent, cfg)
        @test book.registry === nothing && book.ledger === nothing
        individual!(cfg["groups"][1]; money=0.0, shares=0)
        for g in cfg["groups"][2:end]
            unrestricted!(g)
        end
        mixed = E.setup(cfg)
        @test length(mixed.book.ledger.accounts) == 2
        @test all(iszero, account_state(mixed.book, 1))
        @test all(mixed.agents[i].budget === nothing && account_state(mixed.book, i) === nothing
                  for i in 3:10)
        unrestricted!(cfg["groups"][1])
        @test E.setup(cfg).book.ledger === nothing
        @test !haskey(first(simple["groups"]), "funding")
    end

    @testset "Strict group schema even on empty rows" begin
        cfg = deepcopy(simple)
        row = first(cfg["groups"])
        row["count"] = 0
        individual!(row)
        @test E.validate(cfg, :simple) === cfg
        for (field, value) in (("funding", "ISOLATED"), ("funding", true), ("funding", 1),
                ("funding", "individual "), ("money", true), ("money", -1.0), ("money", 1),
                ("money", NaN), ("money", Inf), ("money", -Inf), ("shares", 1.0),
                ("shares", true), ("shares", -1), ("shares", "2"), ("credit", 4),
                ("shares", nothing), ("money", nothing))
            bad = deepcopy(cfg)
            g = first(bad["groups"])
            value === nothing ? delete!(g, field) : (g[field] = value)
            err = try
                E.validate(bad, :simple)
                nothing
            catch e
                e
            end
            @test err isa ArgumentError
            @test occursin(g["label"], sprint(showerror, err)) && occursin(field, sprint(showerror, err))
        end
        for mode in ("unrestricted", nothing), field in ("money", "shares")
            bad = deepcopy(simple)
            g = first(bad["groups"])
            mode === nothing || (g["funding"] = mode)
            g[field] = row[field]
            @test_throws ArgumentError E.validate(bad, :simple)
        end
        push!(cfg["groups"], deepcopy(first(cfg["groups"])))
        @test_throws "Duplicate group" E.validate(cfg, :simple)
        first(cfg["groups"])["label"] = "NetTrader"
        @test_throws "Unknown simple group" E.validate(cfg, :simple)
        net = E.resolve(:net).config
        delete!(only(net["groups"]), "shares")
        @test_throws "NetTrader.shares" E.validate(net, :net)
    end

    mktempdir() do tmp
        graph = joinpath(tmp, "input.csv")
        write(graph, "1,2,0.5\n2,3,1.0\n")
        net = E.resolve(:net, ["--agents", "3", "--net", graph, "-e", "4000", "-s"]).config
        free = deepcopy(net)
        unrestricted!(only(free["groups"]))
        path = joinpath(tmp, "preset.toml")
        @testset "Count overrides and whole network group replacement" begin
            E.save_toml(path, free)
            resized = E.resolve(:net, ["--config", path, "--agents", "4"]).config
            @test only(resized["groups"]) == merge(only(free["groups"]), Dict("count" => 4))
            state = E.setup(resized)
            @test state.book.ledger === nothing && length(state.agents) == 4
            @test all(a -> a.budget === nothing, values(state.agents))
            for (extra, count) in ((String[], 3), (["--agents", "5"], 5))
                changed = E.resolve(:net, ["--config", path, "--setting", "active", extra...]).config
                @test only(changed["groups"]) ==
                    only(E.resolve(:net, ["--setting", "active", "--agents", string(count)]).config["groups"])
                @test length(E.setup(changed).book.ledger.accounts) == count
            end
            bad = deepcopy(free)
            only(bad["groups"])["shares"] = 0
            E.save_toml(path, bad)
            @test_throws "shares" E.resolve(:net, ["--config", path, "--setting", "default"])
            large = deepcopy(net)
            individual!(only(large["groups"]); shares=typemax(Int))
            E.save_toml(path, large)
            @test only(E.resolve(:net, ["--config", path]).config["groups"])["shares"] === typemax(Int)
        end

        @testset "Scheduling with each strategy individually funded" begin
            for g in simple["groups"]
                cfg = deepcopy(simple)
                individual!(only(filter(x -> x["label"] == g["label"], cfg["groups"])))
                E.save_toml(path, cfg)
                spec = E.resolve(:simple, ["--config", path])
                meta = E.run_metadata(spec)
                @test meta["status"] == "running"
                @test E.check_funding_metadata(cfg, meta) === nothing
                @test length(E.setup(spec.config).book.ledger.accounts) == 2
                legacy = joinpath(tmp, g["label"], "legacy")
                rundir = joinpath(tmp, g["label"], "run")
                result = SimpleABM.main(["--config", path, "--dir", legacy])
                scheduled = SimpleABM.main(["--config", path, "--run-dir", rundir])
                @test result["current_time"] == scheduled["current_time"] == cfg["end_time"]
                @test !isempty(result["events"]) && isequal(result["events"], scheduled["events"])
                @test output_bytes(legacy) == output_bytes(rundir)
                @test E.read_settings(joinpath(rundir, "metadata.toml"))["status"] == "complete"
            end
        end

        mixed = E.read_settings(joinpath(@__DIR__, "..", "examples", "scheduled_funding.toml"))
        funded = deepcopy(mixed)
        for g in funded["groups"]
            individual!(g; money=500.0, shares=5)
        end
        @testset "Explicit policies and strict replay" begin
            individual = deepcopy(net)
            only(individual["groups"])["funding"] = "individual"
            unbounded = deepcopy(simple)
            foreach(unrestricted!, unbounded["groups"])
            zero = deepcopy(simple)
            individual!(first(zero["groups"]); money=0.0, shares=0)
            for (name, driver, cfg, extra) in (
                  ("net-funded", NetABM.main, individual, String[]),
                  ("net-free", NetABM.main, free, String[]),
                  ("simple-free", SimpleABM.main, unbounded, String[]),
                  ("simple-funded", SimpleABM.main, funded, String[]),
                  ("simple-mixed", SimpleABM.main, mixed, String[]),
                  ("zero-count", SimpleABM.main, zero, ["--mm1", "0", "--chart1", "3"]))
                E.save_toml(path, cfg)
                src, dst = joinpath(tmp, name), joinpath(tmp, "$name-copy")
                result = driver(["--config", path, extra..., "--run-dir", src])
                saved = E.read_settings(joinpath(src, "config.toml"))
                record = joinpath(src, "metadata.toml")
                meta = E.read_settings(record)
                policy = meta["group_funding"]
                @test policy["version"] == "exact-group-openings-v1"
                rows = policy["groups"]
                @test Set(keys(rows)) == Set(g["label"] for g in cfg["groups"])
                for g in saved["groups"]
                    row = rows[g["label"]]
                    @test row["funding"] == get(g, "funding", "unrestricted")
                    @test row["count"] === g["count"]
                    for key in ("shares", "money")
                        @test get(row, key, nothing) === get(g, key, nothing)
                    end
                end
                if cfg["family"] == "net"
                    @test meta["network_funding"] == (cfg === free ?
                        "unrestricted-network-v1" : "individual-funded-openings-v1")
                else
                    @test !haskey(meta, "network_funding")
                end
                if cfg === zero
                    m = TOML.parsefile(joinpath(src, "groups.toml"))["groups"]
                    @test [(g["first_id"], g["last_id"]) for g in m] == [(1,0), (1,2), (3,4), (5,7), (8,9)]
                    @test !haskey(last(saved["groups"]), "funding")
                    @test first(saved["groups"])["funding"] == "individual"
                elseif cfg === funded || cfg === mixed
                    # Check real submissions, including both chartist groups.
                    ids = Set(e.agent_id for e in result["events"] if e.type in (0, 1))
                    for row in E.group_map(saved["groups"])
                        @test any(in(ids), row["first_id"]:row["last_id"])
                    end
                    @test any(e -> e.type == 4, result["events"])
                    @test length(result["snapshots"]) == length(result["events"])
                    legacy = joinpath(tmp, "$name-legacy")
                    driver(["--config", path, "--dir", legacy])
                    @test output_bytes(legacy) == output_bytes(src)
                end
                args = ["--replay", src, "--run-dir", dst]
                # Mutating a resolved replay must fail even if the group is
                # inactive and its policy would not affect any CSV.
                spec = E.resolve(Symbol(cfg["family"]), args)
                first(spec.config["groups"])["count"] += 1
                @test_throws "Resolved replay configuration" E.structured(spec)
                @test !ispath(dst)
                if cfg === zero
                    for edit in (g -> delete!(g, "funding"), g -> g["money"] = 1.0,
                                 g -> g["shares"] = false, g -> g["label"] = "MarketMaker(2)")
                        changed = E.resolve(:simple, args)
                        edit(first(changed.config["groups"]))
                        @test_throws "Resolved replay configuration" E.structured(changed)
                        @test !ispath(dst)
                    end
                    # The same count override is valid for --config. The now
                    # active maker has no assets and must submit nothing.
                    override = joinpath(tmp, "activated")
                    edited = driver(["--config", joinpath(src, "config.toml"), "--mm1", "1",
                                     "--run-dir", override])
                    info = E.read_settings(joinpath(override, "metadata.toml"))
                    @test info["group_funding"]["groups"]["MarketMaker(1)"]["count"] == 1
                    @test edited["last_id"] > saved["init_volume"] + 1
                    @test all(e -> e.agent_id != 1 && e.cross_agent != 1, edited["events"])
                elseif cfg === individual
                    # A different graph path with identical bytes is still an override.
                    spec = E.resolve(:net, args)
                    spec.config["net"] = graph
                    @test_throws "Resolved replay configuration" E.structured(spec)
                    @test !ispath(dst)
                end
                label = first(saved["groups"])["label"]
                function reject(edit)
                    bad = deepcopy(meta)
                    edit(bad)
                    E.save_toml(record, bad)
                    @test_throws "funding" driver(args)
                    @test !ispath(dst)
                end
                reject(x -> delete!(x, "group_funding"))
                reject(x -> x["group_funding"]["version"] = "stale")
                reject(x -> delete!(x["group_funding"]["groups"], label))
                reject(x -> x["group_funding"]["groups"]["surplus"] = rows[label])
                reject(x -> x["group_funding"]["groups"][label]["funding"] = true)
                reject(x -> x["group_funding"]["groups"][label]["count"] = Float64(rows[label]["count"]))
                reject(x -> x["group_funding"]["groups"][label]["count"] += 1)
                reject(x -> x["network_funding"] = cfg === individual ?
                    "unrestricted-network-v1" : "individual-funded-openings-v1")
                if cfg === zero
                    reject(x -> x["group_funding"]["groups"][label]["shares"] = false)
                    reject(x -> x["group_funding"]["groups"][label]["money"] = 0)
                    reject(x -> x["group_funding"]["groups"][label]["money"] = 1.0)
                end
                E.save_toml(record, meta)
                driver(args)
                @test output_bytes(src) == output_bytes(dst)
                @test read(joinpath(src, "groups.toml")) == read(joinpath(dst, "groups.toml"))
                replayed = E.read_settings(joinpath(dst, "metadata.toml"))
                @test replayed["status"] == "complete" && replayed["replay"]["outcome"] == "matched"
                for key in ("seed", "scheduler", "model_rng", "group_funding", "network_funding")
                    @test E.same_setting(get(replayed, key, nothing), get(meta, key, nothing))
                end
            end
            @test !E.same_setting(Dict("nested" => [[false]]), Dict("nested" => [[0]]))
            @test !E.same_setting([Dict("value" => 1.0)], [Dict("value" => 1)])
        end

        @testset "Infeasible individual setup leaves a failed record" begin
            impossible = deepcopy(funded)
            for g in impossible["groups"]
                individual!(g; money=0.0, shares=0)
            end
            E.save_toml(path, impossible)
            dest = joinpath(tmp, "insufficient")
            @test_throws "aggregate insufficiency" SimpleABM.main(["--config", path, "--run-dir", dest])
            failure = E.read_settings(joinpath(dest, "metadata.toml"))
            @test failure["status"] == "failed"
            @test occursin("aggregate insufficiency", failure["error"])
            @test E.check_funding_metadata(impossible, failure) === nothing
            @test isempty(output_bytes(dest))
        end
    end
end
