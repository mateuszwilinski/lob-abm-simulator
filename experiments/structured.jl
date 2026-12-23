function git_info()
    try
        revision = readchomp(pipeline(`git -C $ROOT rev-parse HEAD`, stderr=devnull))
        status = readchomp(pipeline(`git --no-optional-locks -C $ROOT status --porcelain`, stderr=devnull))
        return revision, !isempty(status)
    catch
        return "unknown", "unknown"
    end
end

function save_toml(path, data)
    open(path * ".tmp", "w") do io
        TOML.print(io, data; sorted=true)
    end
    Base.Filesystem.rename(path * ".tmp", path)
end

function group_map(groups)
    first_id = 1
    return map(groups) do g
        last_id = first_id + g["count"] - 1
        row = Dict("label"=>g["label"], "count"=>g["count"], "first_id"=>first_id, "last_id"=>last_id)
        first_id = last_id + 1
        row
    end
end

function run_metadata(spec)
    revision, dirty = git_info()
    manifest = joinpath(ROOT, "Manifest.toml")
    cfg = spec.config
    return Dict{String,Any}(
        "run_id" => basename(spec.dir), "started_utc" => now(UTC), "status" => "running",
        "preset" => cfg["preset"], "source" => spec.source, "overrides" => spec.overrides,
        "revision" => revision, "dirty" => dirty,
        "manifest_sha256" => isfile(manifest) ? checksum(manifest) : "unknown",
        "julia" => string(VERSION), "platform" => Sys.MACHINE, "cpu" => Sys.CPU_NAME,
        "threads" => Threads.nthreads(), "seed" => cfg["seed"], "time_unit" => cfg["time_unit"],
        "switch_indices" => [k * (cfg["end_time"] ÷ 4) for k in eachindex(cfg["quarter_prices"])],
        "graph" => Dict{String,Any}("source" => get(cfg, "net", "none"),
            "seed" => get(cfg, "graph_seed", cfg["family"] == "net" ? "unknown" : "none")),
        "elapsed_seconds" => Dict{String,Float64}())
end

"""Create an exclusive run directory. The completion record is written last."""
function structured(spec)
    dir = spec.dir
    ispath(dir) && throw(ArgumentError("Run directory already exists: $dir"))
    meta = run_metadata(spec)
    mkpath(dirname(dir))
    mkdir(dir)
    record = joinpath(dir, "metadata.toml")
    save_toml(record, meta)
    start = time_ns()
    try
        cfg = copy(spec.config)
        if cfg["family"] == "net"
            # Simulate the archived input itself, preserving even the original row order.
            isfile(cfg["net"]) || throw(ArgumentError("Network file not found at $(cfg["net"])"))
            cp(cfg["net"], joinpath(dir, "network.csv"); follow_symlinks=true)
            cfg["net"] = "network.csv"
            digest = checksum(joinpath(dir, cfg["net"]))
            get(cfg, "network_sha256", digest) == digest || throw(ArgumentError("Network checksum mismatch"))
            cfg["network_sha256"] = digest
            meta["graph"]["sha256"] = digest
        end
        save_toml(joinpath(dir, "config.toml"), cfg)
        save_toml(joinpath(dir, "groups.toml"), Dict("groups" => group_map(cfg["groups"])))
        if haskey(cfg, "net")
            cfg["net"] = joinpath(dir, cfg["net"])
            delete!(cfg, "network_sha256")  # Already checked above, outside the setup timer.
        end

        times = meta["elapsed_seconds"]
        times["setup"] = @elapsed state = setup(cfg)
        times["simulation"] = @elapsed result = simulate(state)
        result["current_time"] == cfg["end_time"] || error("Simulation stopped before end_time")
        times["export"] = @elapsed export_csv(cfg, result, dir)

        meta["agents"] = length(state.agents)
        meta["graph"]["nodes"] = haskey(cfg, "net") ? length(state.agents) : 0
        meta["graph"]["edges"] = state.edges
        meta["counts"] = counts(result)
        meta["files"] = Dict(basename(p) => Dict("bytes"=>filesize(p), "sha256"=>checksum(p))
                             for p in readdir(dir; join=true) if p != record)
        meta["status"] = "complete"
        cfg["family"] == "simple" && println(result["mid_price"][end-5:end])
        return result
    catch err
        meta["status"] = "failed"
        meta["error"] = sprint(showerror, err)
        rethrow()
    finally
        meta["elapsed_seconds"]["total"] = (time_ns() - start) / 1e9
        meta["finished_utc"] = now(UTC)
        save_toml(record, meta)
    end
end
