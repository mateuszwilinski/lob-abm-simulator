@testset "Strict replay" begin
    mktempdir() do tmp
        graph = joinpath(tmp, "input.csv")
        write(graph, "3,2,0.2\n1,2,0.25\n")
        for (kind, driver, other, extra) in (
            ("simple", SimpleABM.main, NetABM.main, ["--nois1", "20", "--mm1", "1"]),
            ("net", NetABM.main, SimpleABM.main, ["--setting", "active", "--agents", "4", "--net", graph]))

            src = joinpath(tmp, kind)
            dest = joinpath(tmp, "$kind-replay")
            args = ["--replay", src, "--run-dir", dest]
            driver(["-e", "4000", "--seed", "17", "--experiment", "2", "-s", "-p",
                    "--levels", "3", extra..., "--run-dir", src])
            snapshot = dir -> Dict(name => read(joinpath(dir, name)) for name in readdir(dir))
            original = snapshot(src)
            files = output_bytes(src)
            cfgfile = joinpath(src, "config.toml")
            record = joinpath(src, "metadata.toml")
            meta = TOML.parsefile(record)
            save = data -> open(io -> TOML.print(io, data), record, "w")

            if kind == "net"
                @test meta["network_funding"] == "individual-funded-openings-v1"
                for value in (nothing, true, 1, "pooled", ["individual-funded-openings-v1"])
                    old = delete!(copy(meta), "network_funding")
                    value === nothing || (old["network_funding"] = value)
                    save(old)
                    @test_throws "recorded revision" driver(args)
                    @test !ispath(dest)
                    @test Experiments.resolve(:net, ["--config", cfgfile]).config["seed"] == 17
                end
                write(record, original["metadata.toml"])
            else
                @test !haskey(meta, "network_funding")
            end

            @test_throws ArgumentError other(args)
            @test_throws ArgumentError driver(["--replay", src])
            @test_throws ArgumentError driver(["--replay", src, "--run-dir", joinpath(src, "nested")])
            for override in (["--config", cfgfile], ["--dir", tmp], ["--seed", "17"],
                             ["-s"], ["-p"], ["-e", "4000"], ["--levels", "3"], extra)
                @test_throws ArgumentError driver([args; override])
            end

            rm(record)
            @test_throws ArgumentError driver(args)
            @test_throws ArgumentError driver(["--config", cfgfile, "--run-dir", dest])
            for status in ("running", "failed")
                save(merge(meta, Dict("status" => status)))
                @test_throws ArgumentError driver(args)
            end
            historical = copy(meta)
            delete!(historical, "scheduler")
            save(historical)
            @test_throws "recorded revision" driver(args)
            # A historical configuration is still a valid starting point for a new run.
            @test Experiments.resolve(Symbol(kind), ["--config", cfgfile]).config["seed"] == 17
            for (field, value) in (("version", "obsolete"), ("generator", "other"),
                                   ("derivation", "other"), ("tie_break", "fifo"),
                                   ("tie_seed", meta["scheduler"]["tie_seed"] ⊻ 1),
                                   ("explicit", 0), ("unexpected", true))
                bad = deepcopy(meta)
                bad["scheduler"][field] = value
                save(bad)
                @test_throws "scheduler metadata" driver(args)
            end
            bad = deepcopy(meta)
            bad["scheduler"]["agent_priority"]["Chartist"] = 0.0
            save(bad)
            @test_throws "scheduler metadata" driver(args)
            @test !ispath(dest)

            # A 1.3c run has scheduler metadata but no isolated model streams.
            historical = delete!(copy(meta), "model_rng")
            save(historical)
            @test_throws "recorded revision $(meta["revision"])" driver(args)
            @test !ispath(dest)
            @test Experiments.resolve(Symbol(kind), ["--config", cfgfile]).config["seed"] == 17

            policy = meta["model_rng"]
            reject_rng = function (replacement)
                save(merge(meta, Dict("model_rng" => replacement)))
                @test_throws "model RNG metadata" driver(args)
                @test !ispath(dest)
            end
            reject_rng("model-rng-v1")
            reject_rng(delete!(copy(policy), "seed"))
            for (field, value) in (("version", "obsolete"), ("generator", "other"),
                                   ("derivation", "other"), ("role_map", 2),
                                   ("role_map", true), ("role_map", 1.0), ("seed", 18),
                                   ("seed", 17.0), ("seed", "17"), ("unexpected", true))
                reject_rng(merge(policy, Dict(field => value)))
            end

            for name in ["config.toml"; collect(keys(files))]
                bad = deepcopy(meta)
                delete!(bad["files"][name], "sha256")
                save(bad)
                @test_throws ArgumentError driver(args)
            end
            write(record, original["metadata.toml"])
            for name in ["config.toml"; collect(keys(files))]
                path = joinpath(src, name)
                write(path, "tampered")
                @test_throws ArgumentError driver(args)
                write(path, original[name])
            end

            if kind == "net"
                network = joinpath(src, "network.csv")
                rm(network)
                @test_throws ArgumentError driver(args)
                write(network, "1,2,0.25\n3,2,0.2\n")  # Same edges in another order.
                @test_throws ArgumentError driver(args)
                write(network, original["network.csv"])
                for key in ("files", "graph")
                    bad = deepcopy(meta)
                    entry = key == "files" ? bad[key]["network.csv"] : bad[key]
                    delete!(entry, "sha256")
                    save(bad)
                    @test_throws ArgumentError driver(args)
                end
                cfg = TOML.parsefile(cfgfile)
                delete!(cfg, "network_sha256")
                open(io -> TOML.print(io, cfg), cfgfile, "w")
                bad = deepcopy(meta)
                bad["files"]["config.toml"]["sha256"] = bytes2hex(open(sha256, cfgfile))
                save(bad)
                @test_throws ArgumentError driver(args)
                write(cfgfile, original["config.toml"])
                write(record, original["metadata.toml"])
                rm(graph)  # Only the archived bytes are available for replay.
            end

            @test !ispath(dest)
            driver(args)
            @test output_bytes(dest) == files
            run = TOML.parsefile(joinpath(dest, "metadata.toml"))
            @test run["status"] == "complete" && run["replay"]["outcome"] == "matched"
            @test run["replay"]["source_run"] == src
            @test run["model_rng"] == policy
            @test Set(keys(run["replay"])) == Set(["source_run", "source_revision",
                "config_sha256", "expected_sha256", "outcome"])
            @test keys(run["replay"]["expected_sha256"]) == keys(files)
            @test_throws ArgumentError driver(args)  # Destination exists.
            @test snapshot(src) == original

            # Remove only simulation CSVs, leaving the archived graph and digests.
            for name in keys(files)
                rm(joinpath(src, name))
            end
            archived = joinpath(tmp, "$kind-archived")
            driver(["--replay", src, "--run-dir", archived])
            @test output_bytes(archived) == files
            @test isempty(output_bytes(src))

            name = "snapshots_$(kind)_17_2.csv"
            bad = deepcopy(meta)
            expected = repeat("0", 64)
            actual = meta["files"][name]["sha256"]
            bad["files"][name]["sha256"] = expected
            save(bad)
            failed = joinpath(tmp, "$kind-failed")
            @test_throws ArgumentError driver(["--replay", src, "--run-dir", failed])
            run = TOML.parsefile(joinpath(failed, "metadata.toml"))
            @test run["status"] == run["replay"]["outcome"] == "failed"
            @test all(s -> occursin(s, run["error"]), (name, expected, actual))
            @test run["files"][name]["sha256"] == actual
        end

        # No feasible owner. Preserve the structured failure record.
        cfg = Experiments.resolve(:net, ["--agents","1","--setting","budget"]).config
        cfg["net"] = joinpath(tmp,"empty.csv")
        write(cfg["net"], "")
        only(cfg["groups"])["shares"] = 0
        only(cfg["groups"])["money"] = 0.0
        preset, failed = joinpath(tmp,"poor.toml"), joinpath(tmp,"no-funding")
        Experiments.save_toml(preset,cfg)
        @test_throws "aggregate insufficiency" NetABM.main(["--config",preset,"--run-dir",failed])
        receipt = TOML.parsefile(joinpath(failed,"metadata.toml"))
        @test receipt["status"]=="failed" && occursin("required",receipt["error"])
        @test receipt["network_funding"]=="individual-funded-openings-v1"

        standalone = joinpath(tmp, "config.toml")
        cp(joinpath(tmp, "simple", "config.toml"), standalone)
        cfg = Experiments.resolve(:simple, ["--config", standalone, "--seed", "42"]).config
        @test cfg["seed"] == 42
        @test_throws ArgumentError Experiments.resolve(:simple, ["--replay", tmp, "--run-dir", tmp * "-copy"])
    end
end

@testset "Strict replay authenticates the ordered group map" begin
    mktempdir() do tmp
        graph = joinpath(tmp, "empty.csv")
        write(graph, "")
        for (kind, driver, flags) in (
            (:simple, SimpleABM.main, ["--mm1","1","--mm2","0"]),
            (:net, NetABM.main, ["--agents","1","--net",graph]))
            src = joinpath(tmp, string(kind))
            dst = src * "-verified"
            args = ["--replay",src,"--run-dir",dst]
            driver([flags; "--seed"; "17"; "-e"; "16"; "--run-dir"; src])
            path = joinpath(src, "groups.toml")
            record = joinpath(src, "metadata.toml")
            original, metadata = read(path), read(record)
            data = TOML.parsefile(path)
            @test first(data["groups"])["count"] === 1
            @test !haskey(TOML.parsefile(record), "group_funding")
            spec = Experiments.resolve(kind, args)
            function restamp(digest)
                meta = TOML.parse(String(copy(metadata)))
                file = meta["files"]["groups.toml"]
                isnothing(digest) ? delete!(file, "sha256") : (file["sha256"] = digest)
                Experiments.save_toml(record, meta)
            end
            function reject(; resolved=false)
                before = Dict(f => read(joinpath(src,f)) for f in readdir(src))
                @test_throws "groups.toml" (resolved ? Experiments.structured(spec) : driver(args))
                @test !ispath(dst)
                @test before == Dict(f => read(joinpath(src,f)) for f in readdir(src))
                write(record, metadata)
                islink(path) || write(path, original)
            end
            function changed(edit)
                copy_map = deepcopy(data)
                edit(copy_map["groups"])
                Experiments.save_toml(path, copy_map)
                restamp(Experiments.checksum(path))
                reject()
            end
            changed(rows -> (rows[1]["count"] = true))
            changed(rows -> (rows[1]["first_id"] = 1.0))
            changed(rows -> (rows[1]["last_id"] += 1))
            changed(rows -> (rows[1]["surplus"] = 1))
            changed(rows -> push!(rows, copy(first(rows))))
            if kind == :simple
                @test data["groups"][2]["count"] == 0
                changed(rows -> deleteat!(rows, 2))
                changed(rows -> push!(rows, copy(rows[2])))
                changed(reverse!)
                changed(rows -> (rows[2] = copy(first(rows))))
                changed(rows -> (rows[2]["label"] = "MarketMaker(9)"))
            end
            for digest in (nothing, 0, "bogus", "f"^64)
                restamp(digest)
                reject()
            end
            write(path, "[[broken")
            restamp(Experiments.checksum(path))
            reject()
            rm(path)
            reject()
            mv(path, src * "-saved")
            symlink(src * "-saved", path)
            reject()
            @test islink(path)
            rm(path)
            mv(src * "-saved", path)
            for update in (false,true)
                # Even a semantically equivalent map must keep its resolved digest.
                write(path, original, "\n")
                update && restamp(Experiments.checksum(path))
                reject(resolved=true)
            end
            restamp("0"^64)
            reject(resolved=true)
            Experiments.structured(spec)
            @test read(joinpath(dst, "groups.toml")) == original
            @test_throws "already exists" driver(args)
            @test read(joinpath(dst, "groups.toml")) == original
        end
    end
end

@testset "Explicit scheduler settings through both drivers" begin
    mktempdir() do tmp
        graph = joinpath(tmp, "input.csv")
        write(graph, "1,2,0.25\n")
        for (kind, driver, mode, extra) in (
            (:simple, SimpleABM.main, "random", String[]),
            (:net, NetABM.main, "fifo", ["--agents", "2", "--net", graph, "--setting", "active"]))
            cfg = Experiments.resolve(kind, ["-e", "4000", "-s", extra...]).config
            cfg["scheduler"] = Dict("tie_break" => mode, "tie_seed" => 0,
                                    "agent_priority" => Dict("MarketMaker" => -1, "MarketTaker" => 1))
            preset = joinpath(tmp, "$kind.toml")
            Experiments.save_toml(preset, cfg)
            src, dst = joinpath(tmp, "$kind"), joinpath(tmp, "$kind-replay")
            driver(["--config", preset, "--seed", "0", "--run-dir", src])
            saved = joinpath(src, "config.toml")
            @test TOML.parsefile(saved)["scheduler"] == cfg["scheduler"]
            meta = TOML.parsefile(joinpath(src, "metadata.toml"))
            policy = meta["scheduler"]
            @test policy["explicit"] === true && policy["tie_seed"] === 0 && meta["seed"] === 0
            @test meta["model_rng"]["seed"] === 0
            @test policy["tie_break"] == mode
            @test policy["agent_priority"]["MarketMaker"] == -1
            @test policy["agent_priority"]["MarketTaker"] == 1
            @test policy["agent_priority"]["NetTrader"] == 0
            changed = Experiments.resolve(kind, ["--config", saved, "--seed", "17"]).config
            @test changed["seed"] == 17 && Experiments.scheduler_metadata(changed) == policy
            @test Experiments.model_rng_metadata(changed)["seed"] === 17
            state = Experiments.setup(changed)
            @test state.params["scheduler"] == changed["scheduler"]
            state.params["scheduler"]["agent_priority"]["MarketMaker"] = 9
            @test changed["scheduler"]["agent_priority"]["MarketMaker"] == -1
            delete!(changed["scheduler"], "tie_seed")
            derived = Experiments.scheduler_metadata(changed)
            @test derived["explicit"] === false
            @test derived["tie_seed"] == LOBABMSimulator.scheduler_settings(Dict(), 17).tie_seed
            @test derived["agent_priority"] == policy["agent_priority"]
            @test !haskey(changed["scheduler"], "tie_seed")

            args = ["--replay", src, "--run-dir", dst]
            # Reconstruct the model and scheduler streams in a fresh process.
            project = normpath(@__DIR__, "..")
            script = joinpath(project, "experiments", "run_$(kind)_abm.jl")
            run(`$(Base.julia_cmd()) --startup-file=no --project=$project $script $args`)
            @test output_bytes(src) == output_bytes(dst)
            replayed = TOML.parsefile(joinpath(dst, "metadata.toml"))
            @test replayed["scheduler"] == policy
            @test replayed["model_rng"] == meta["model_rng"]

            # Long decimal TOML literals can be returned as Int128 on Julia 1.12.
            cfg["seed"] = cfg["scheduler"]["tie_seed"] = typemax(Int)
            cfg["scheduler"]["agent_priority"]["MarketMaker"] = typemin(Int)
            Experiments.save_toml(preset, cfg)
            high = joinpath(tmp, "$kind-high")
            driver(["--config", preset, "--run-dir", high])
            @test Experiments.read_settings(joinpath(high, "metadata.toml"))["model_rng"]["seed"] === typemax(Int)
            driver(["--replay", high, "--run-dir", high * "-copy"])
            @test output_bytes(high) == output_bytes(high * "-copy")
            cfg["scheduler"]["tie_seed"] = Int128(typemax(Int)) + 1
            Experiments.save_toml(preset, cfg)
            @test_throws ArgumentError Experiments.resolve(kind, ["--config", preset])
        end
    end
end
