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

        standalone = joinpath(tmp, "config.toml")
        cp(joinpath(tmp, "simple", "config.toml"), standalone)
        cfg = Experiments.resolve(:simple, ["--config", standalone, "--seed", "42"]).config
        @test cfg["seed"] == 42
        @test_throws ArgumentError Experiments.resolve(:simple, ["--replay", tmp, "--run-dir", tmp * "-copy"])
    end
end
