const NETWORK_FUNDING = "individual-funded-openings-v1"
network_funding(cfg) = group_funding(only(cfg["groups"])) == "individual" ?
    NETWORK_FUNDING : "unrestricted-network-v1"
explicit_funding(cfg) = any(g -> haskey(g, "funding"), cfg["groups"])

function funding_metadata(cfg)
    groups = Dict{String,Any}()
    for g in cfg["groups"]
        mode = group_funding(g)
        row = Dict{String,Any}("funding" => mode, "count" => g["count"])
        if mode == "individual"
            row["money"] = g["money"]
            row["shares"] = g["shares"]
        end
        groups[g["label"]] = row
    end
    return Dict("version" => "exact-group-openings-v1", "groups" => groups)
end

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

function recorded_digest(meta, name)
    files = get(meta, "files", nothing)
    entry = files isa Dict ? get(files, name, nothing) : nothing
    digest = entry isa Dict ? get(entry, "sha256", nothing) : nothing
    digest isa String && occursin(r"^[0-9a-f]{64}\z", digest) ||
        throw(ArgumentError("Missing or invalid SHA-256 for $name in metadata.toml"))
    return digest
end

function check_digest(name, expected, actual)
    expected == actual ||
        throw(ArgumentError("SHA-256 mismatch for $name (expected $expected, actual $actual)"))
end

function saved_metadata(source)
    path = joinpath(dirname(source), "metadata.toml")
    isfile(path) || throw(ArgumentError("Missing run metadata at $path"))
    meta = read_settings(path)
    get(meta, "status", "") == "complete" ||
        throw(ArgumentError("Cannot use an incomplete run at $(dirname(source))"))
    check_digest(source, recorded_digest(meta, "config.toml"), checksum(source))
    return meta
end

scheduler_metadata(cfg) = LOBABMSimulator.scheduler_metadata(get(cfg, "scheduler", Dict()), cfg["seed"])

model_rng_metadata(cfg) = Dict(
    "version" => LOBABMSimulator.MODEL_RNG_VERSION, "generator" => "Random.Xoshiro",
    "seed" => cfg["seed"], "role_map" => 1,
    "derivation" => "UInt64[0x4c4f4241424d524e, 1, seed, reinterpret(UInt64, id), role]")

# Require exact scalar types. Ordinary dictionary equality equates false, 0 and 0.0.
same_setting(saved, expected) = typeof(saved) === typeof(expected) && isequal(saved, expected)
same_setting(saved, expected::AbstractDict) = saved isa AbstractDict && keys(saved) == keys(expected) &&
    all(same_setting(saved[k], v) for (k, v) in expected)
same_setting(saved, expected::AbstractVector) = saved isa AbstractVector && length(saved) == length(expected) &&
    all(same_setting(x, y) for (x, y) in zip(saved, expected))

function check_funding_metadata(cfg, meta)
    revision = get(meta, "revision", "unknown")
    if cfg["family"] == "net"
        same_setting(get(meta, "network_funding", nothing), network_funding(cfg)) ||
            throw(ArgumentError("Missing or incompatible network funding policy. Replay with the recorded revision $revision."))
    elseif haskey(meta, "network_funding")
        throw(ArgumentError("Unexpected network funding policy for a simple run."))
    end
    if explicit_funding(cfg) || haskey(meta, "group_funding")
        same_setting(get(meta, "group_funding", nothing), funding_metadata(cfg)) ||
            throw(ArgumentError("Missing or incompatible group funding metadata. Replay with the recorded revision $revision."))
    end
    return nothing
end

# Hash and parse the same bytes. Even a re-signed file must describe the
# original ordered groups, including the empty ranges and numbered labels.
function check_group_map(src, cfg, digest)
    path = joinpath(src, "groups.toml")
    isfile(path) && !islink(path) ||
        throw(ArgumentError("Strict replay requires a regular groups.toml at $src"))
    bytes = read(path)
    check_digest(path, digest, bytes2hex(sha256(bytes)))
    saved = TOML.tryparse(String(bytes))
    saved isa Dict || throw(ArgumentError("Invalid TOML in $path"))
    same_setting(saved, Dict("groups" => group_map(cfg["groups"]))) ||
        throw(ArgumentError("Archived groups.toml differs from the verified configuration"))
end

"""Verify archived inputs and any retained outputs before creating the destination."""
function replay_inputs(src, dir, cfg, meta)
    revision = get(meta, "revision", "unknown")
    if get(meta, "seed", nothing) !== cfg["seed"] ||
       !same_setting(get(meta, "scheduler", nothing), scheduler_metadata(cfg))
        throw(ArgumentError("Missing or incompatible scheduler metadata. Replay with the recorded revision $revision."))
    end
    if !same_setting(get(meta, "model_rng", nothing), model_rng_metadata(cfg))
        throw(ArgumentError("Missing or incompatible model RNG metadata. Replay with the recorded revision $revision."))
    end
    check_funding_metadata(cfg, meta)
    groups_digest = recorded_digest(meta, "groups.toml")
    check_group_map(src, cfg, groups_digest)

    # A nested destination would modify the source, even through a symlink.
    parent = dirname(dir)
    while !isdir(parent)
        parent = dirname(parent)
    end
    first(splitpath(relpath(realpath(parent), realpath(src)))) == ".." ||
        throw(ArgumentError("Choose a --run-dir outside the source run $src"))

    if cfg["family"] == "net"
        path = joinpath(src, "network.csv")
        cfg["net"] == "network.csv" && isfile(path) && !islink(path) ||
            throw(ArgumentError("Replay requires the archived network at $path"))
        expected = recorded_digest(meta, "network.csv")
        check_digest("network.csv in config.toml", expected, get(cfg, "network_sha256", nothing))
        graph = get(meta, "graph", nothing)
        check_digest("network.csv in metadata.toml", expected, graph isa Dict ? get(graph, "sha256", nothing) : nothing)
        check_digest(path, expected, checksum(path))
    end
    hashes = Dict{String,String}()
    for name in values(csv_names(cfg))
        path = joinpath(src, name)
        hashes[name] = recorded_digest(meta, name)
        if ispath(path) || islink(path)
            isfile(path) || throw(ArgumentError("Expected a CSV file at $path"))
            check_digest(path, hashes[name], checksum(path))
        end
    end
    return Dict{String,Any}("source_run" => src, "source_revision" => revision,
                            "config_sha256" => recorded_digest(meta, "config.toml"),
                            "groups_sha256" => groups_digest,
                            "expected_sha256" => hashes, "outcome" => "running")
end

function run_metadata(spec)
    revision, dirty = git_info()
    manifest = joinpath(ROOT, "Manifest.toml")
    cfg = spec.config
    meta = Dict{String,Any}(
        "run_id" => basename(spec.dir), "started_utc" => now(UTC), "status" => "running",
        "preset" => cfg["preset"], "source" => spec.source, "overrides" => spec.overrides,
        "revision" => revision, "dirty" => dirty,
        "manifest_sha256" => isfile(manifest) ? checksum(manifest) : "unknown",
        "julia" => string(VERSION), "platform" => Sys.MACHINE, "cpu" => Sys.CPU_NAME,
        "threads" => Threads.nthreads(), "seed" => cfg["seed"], "time_unit" => cfg["time_unit"],
        "scheduler" => scheduler_metadata(cfg),
        "model_rng" => model_rng_metadata(cfg),
        "switch_indices" => [k * (cfg["end_time"] ÷ 4) for k in eachindex(cfg["quarter_prices"])],
        "graph" => Dict{String,Any}("source" => get(cfg, "net", "none"),
            "seed" => get(cfg, "graph_seed", cfg["family"] == "net" ? "unknown" : "none")),
        "elapsed_seconds" => Dict{String,Float64}())
    cfg["family"] == "net" && (meta["network_funding"] = network_funding(cfg))
    explicit_funding(cfg) && (meta["group_funding"] = funding_metadata(cfg))
    return meta
end

# resolve returns editable dictionaries. Only strict replay forbids edits after
# resolution, including changes to empty groups that may leave CSVs identical.
function check_replay_config(spec)
    meta = saved_metadata(spec.source)
    check_digest(spec.source, spec.replay["config_sha256"], recorded_digest(meta, "config.toml"))
    archived = read_settings(spec.source)
    if haskey(archived, "net")
        archived["net"] = normpath(dirname(spec.source), archived["net"])
    end
    same_setting(spec.config, archived) ||
        throw(ArgumentError("Resolved replay configuration differs from the verified archive"))
    digest = recorded_digest(meta, "groups.toml")
    check_digest("groups.toml", spec.replay["groups_sha256"], digest)
    check_group_map(dirname(spec.source), archived, digest)
end

"""Create an exclusive run directory. The completion record is written last."""
function structured(spec)
    isnothing(spec.replay) || check_replay_config(spec)
    dir = spec.dir
    ispath(dir) && throw(ArgumentError("Run directory already exists: $dir"))
    meta = run_metadata(spec)
    if !isnothing(spec.replay)
        # Pin the group digest between checks without extending the replay TOML.
        meta["replay"] = delete!(copy(spec.replay), "groups_sha256")
    end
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
        if !isnothing(spec.replay)
            for (name, expected) in spec.replay["expected_sha256"]
                files = meta["files"]
                actual = haskey(files, name) ? files[name]["sha256"] : "missing"
                check_digest(name, expected, actual)
            end
            meta["replay"]["outcome"] = "matched"
        end
        meta["status"] = "complete"
        return result
    catch err
        meta["status"] = "failed"
        isnothing(spec.replay) || (meta["replay"]["outcome"] = "failed")
        meta["error"] = sprint(showerror, err)
        rethrow()
    finally
        meta["elapsed_seconds"]["total"] = (time_ns() - start) / 1e9
        meta["finished_utc"] = now(UTC)
        save_toml(record, meta)
    end
end
