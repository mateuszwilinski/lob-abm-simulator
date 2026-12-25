function output_bytes(dir)
    Dict(name => read(joinpath(dir, name)) for name in readdir(dir)
         if endswith(name, ".csv") && name != "network.csv")
end

@testset "Preset validation and precedence" begin
    for (setting, limit, market, shares, money) in (
        ("default", 5000.0, 20000.0, 5000, 500000.0),
        ("active", 500.0, 2000.0, 100, 10000.0),
        ("budget", 5000.0, 20000.0, 2, 200.0))
        cfg = Experiments.resolve(:net, ["--setting", setting]).config
        setting == "default" && @test Experiments.resolve(:net).config == cfg
        @test cfg["end_time"] == 360000 && cfg["seed"] == cfg["experiment"] == 1
        @test cfg["tick_size"] === 0.0 && !cfg["save_events"] && !cfg["snapshots"]
        @test cfg["levels"] == 5 && endswith(cfg["net"], "erdos_renyi_1000_4000_1.csv")
        g = only(cfg["groups"])
        @test g["count"] == 1000 && g["label"] == "NetTrader"
        @test (g["info_rate"], g["limit_rate"], g["market_rate"], g["cancel_rate"],
               g["sigma"], g["size"], g["size_sigma"], g["shares"], g["money"]) ===
              (1000.0, limit, market, 40000.0, 2.0, 5, 1.5, shares, money)
    end
    for args in (["-e","7"], ["-e","4"], ["-e","10"], ["-p"], ["--mm1","-1"], ["--seed","-1"],
                 ["--levels","0"], ["--tick_size","NaN"], ["--tick_size","-0.1"])
        @test_throws ArgumentError Experiments.resolve(:simple, args)
    end
    @test_throws ArgumentError Experiments.resolve(:net, ["--agents", "0"])
    @test_throws ArgumentError Experiments.resolve(:net, ["--setting", "missing"])
    @test_throws ArgumentError Experiments.resolve(:net, ["--dir", ".", "--run-dir", "."])

    mktempdir() do dir
        src = joinpath(dir, "custom.toml")
        network = joinpath(dir, "edges.csv")
        cfg = Experiments.resolve(:net).config
        merge!(cfg, Dict{String,Any}("net" => "edges.csv", "seed" => 3, "save_events" => true,
                                     "levels" => 7, "end_time" => 200, "tick_size" => 0.05))
        cfg["groups"][1]["count"] = 4
        save(c) = open(io -> TOML.print(io, c), src, "w")
        save(cfg)
        args = ["--config", src, "--setting", "active", "--seed", "0", "-p"]
        resolved = Experiments.resolve(:net, args).config
        @test resolved["seed"] == 0 && resolved["end_time"] == 200
        @test resolved["snapshots"] && resolved["save_events"] && resolved["levels"] == 7
        @test resolved["tick_size"] === 0.05 && resolved["net"] == network
        @test only(resolved["groups"])["count"] == 4 && only(resolved["groups"])["limit_rate"] == 500.0
        @test_throws ArgumentError Experiments.resolve(:simple, ["--config", src])
        @test_throws ArgumentError Experiments.setup(resolved)
        for line in ("0,1,1", "1,5,0.2", "1,1,0.1", "1,2,-0.1", "1,2,1.1", "1,2,NaN", "1,2")
            write(network, line)
            @test_throws ArgumentError Experiments.setup(resolved)
        end
        for (field, value) in (("bad", 1), ("count", true), ("money", 10), ("size", 1.0),
                               ("limit_rate", 0.0), ("info_rate", -1.0), ("sigma", -0.5))
            bad = deepcopy(cfg)
            only(bad["groups"])[field] = value
            save(bad)
            @test_throws ArgumentError Experiments.resolve(:net, args)
        end
        for (field, value) in (("bad", 1), ("save_events", 1), ("end_time", 0),
                               ("seed", 3.0), ("seed", true), ("seed", Int128(typemax(Int)) + 1))
            save(merge(cfg, Dict(field => value)))
            @test_throws ArgumentError Experiments.resolve(:net, args)
        end
        function reject_policy(policy)
            save(merge(cfg, Dict("scheduler" => policy)))
            @test_throws ArgumentError Experiments.resolve(:net, args)
        end
        reject_policy("fifo")
        reject_policy(Dict("unknown" => true))
        reject_policy(Dict("tie_break" => "FIFO"))
        reject_policy(Dict("tie_break" => 1))
        reject_policy(Dict("agent_priority" => -1))
        for seed in (-1, true, 1.0, "0")
            reject_policy(Dict("tie_seed" => seed))
        end
        for name in ("Maker", "MarketMaker(1)", "1")
            reject_policy(Dict("agent_priority" => Dict(name => -1)))
        end
        for rank in (false, 0.0, "-1")
            reject_policy(Dict("agent_priority" => Dict("NetTrader" => rank)))
        end
    end
end

@testset "Simple undirected network in file order" begin
    mktempdir() do dir
        path = joinpath(dir, "edges.csv")
        cfg = Experiments.resolve(:net, ["--net", path, "--agents", "4", "-e", "4000"]).config
        for duplicate in ("3,2,0.2", "2,3,0.2", "3,2,0.3", "2,3,0.3")
            write(path, "4,1,1.0\n3,2,0.2\n1,2,0.25\n$duplicate\n")
            @test_throws ArgumentError("$path:4 duplicate undirected edge (2, 3), first seen at row 2") Experiments.setup(cfg)
        end
        write(path, "3,2,0.2\n2,1,0.25\n4,2,0.5\n1,3,0.75\n")
        state = Experiments.setup(cfg)
        @test state.messages isa EventCalendar && isempty(state.messages)
        @test state.edges == 4
        @test state.agents[2].neighbors == [(3,0.2), (1,0.25), (4,0.5)]
        @test state.agents[3].neighbors == [(2,0.2), (1,0.75)]
        write(path, "")
        state = Experiments.setup(cfg)
        @test state.edges == 0 && all(a -> isempty(a.neighbors), values(state.agents))
    end
end

@testset "Legacy output and structured replay" begin
    mktempdir() do tmp
        graph = joinpath(tmp, "input.csv")
        write(graph, "3,2,0.2\n1,2,0.25\n")
        for (kind, driver, extra) in (
            ("simple", SimpleABM.main, ["--nois1", "20", "--mm1", "1"]),
            ("net", NetABM.main, ["--setting", "active", "--agents", "4", "--net", graph]))
            args = ["-e", "4000", "--seed", "17", "--experiment", "2", "-s", "-p", "--levels", "3", extra...]
            legacy, dir, replay = [joinpath(tmp, kind * suffix) for suffix in ("-legacy", "-run", "-replay")]
            driver([args; "--dir"; legacy])
            driver([args; "--run-dir"; dir])
            saved = joinpath(dir, "config.toml")
            @test_throws ArgumentError driver([args; "--run-dir"; dir])
            @test_throws ArgumentError driver([args; "--dir"; dir])
            driver(["--config", saved, "--run-dir", replay])
            files = output_bytes(legacy)
            @test keys(files) == Set("$(p)_$(kind)_17_2.csv" for p in ("events", "snapshots", "mid"))
            @test files == output_bytes(dir) == output_bytes(replay)
            @test length(readlines(joinpath(dir, "mid_$(kind)_17_2.csv"))) == 4000
            meta = TOML.parsefile(joinpath(dir, "metadata.toml"))
            @test meta["status"] == "complete" && meta["overrides"]["seed"] == 17
            @test meta["model_rng"] == Dict(
                "version" => "model-rng-v1", "generator" => "Random.Xoshiro",
                "seed" => 17, "role_map" => 1,
                "derivation" => "UInt64[0x4c4f4241424d524e, 1, seed, reinterpret(UInt64, id), role]")
            @test !haskey(TOML.parsefile(saved), "scheduler")
            policy = meta["scheduler"]
            @test policy["tie_break"] == "random" && policy["explicit"] === false
            @test keys(policy["agent_priority"]) == keys(Experiments.CONSTRUCTORS)
            @test all(iszero, values(policy["agent_priority"]))
            @test policy["tie_seed"] == LOBABMSimulator.scheduler_settings(Dict(), 17).tie_seed
            @test meta["counts"]["events"] == meta["counts"]["snapshots"] > 0
            @test meta["counts"]["submissions"] > 0
            for (file, info) in meta["files"]
                @test info["bytes"] == filesize(joinpath(dir, file))
                @test info["sha256"] == bytes2hex(open(sha256, joinpath(dir, file)))
            end
            groups = TOML.parsefile(joinpath(dir, "groups.toml"))["groups"]
            @test first(groups)["first_id"] == 1 && last(groups)["last_id"] == meta["agents"]
            if kind == "net"
                @test meta["graph"]["nodes"] == 4 && meta["graph"]["edges"] == 2
                @test read(joinpath(dir, "network.csv")) == read(graph)
                write(joinpath(dir, "network.csv"), "1,2,0.7\n")
                broken = joinpath(tmp, "broken")
                @test_throws ArgumentError driver(["--config", saved, "--run-dir", broken])
                @test TOML.parsefile(joinpath(broken, "metadata.toml"))["status"] == "failed"
            end
        end
        # A valid short network run may have no events to export.
        write(graph, "")
        empty_dir = joinpath(tmp, "empty")
        NetABM.main(["--net",graph,"--agents","1","-e","1","-s","-p","--run-dir",empty_dir])
        @test filesize(joinpath(empty_dir, "snapshots_net_1_1.csv")) == 0
        write(joinpath(empty_dir, "metadata.toml"), "status = \"running\"\n")
        @test_throws ArgumentError NetABM.main(["--config", joinpath(empty_dir, "config.toml")])
    end
end
