const PRESETS = joinpath(@__DIR__, "configs")
const ROOT = dirname(@__DIR__)
const SIMPLE_FLAGS = [
    "mm1" => "MarketMaker(1)", "mm2" => "MarketMaker(2)", "mm3" => "MarketMaker(3)",
    "mt1" => "MarketTaker(1)", "mt2" => "MarketTaker(2)", "mt3" => "MarketTaker(3)",
    "fund1" => "Fundamentalist(1)", "fund2" => "Fundamentalist(2)",
    "fund3" => "Fundamentalist(3)", "fund4" => "Fundamentalist(4)",
    "chart1" => "Chartist(1)", "chart2" => "Chartist(2)",
    "chart3" => "Chartist(3)", "chart4" => "Chartist(4)", "nois1" => "NoiseTrader(1)"
]

# Named TOML fields in constructor order. The *_rate fields are Exponential means.
const SIGNAL_FIELDS = ("limit_rate", "market_rate", "coeff", "sigma", "horizon", "size", "size_sigma")
const NOISE_FIELDS = ("limit_rate", "market_rate", "cancel_rate", "sigma", "size", "size_sigma")
const CONSTRUCTORS = Dict(
    "MarketMaker" => (MarketMaker, ("rate", "K", "q", "size")),
    "MarketTaker" => (MarketTaker, ("rate", "exit_time", "time_sigma", "size", "chunk", "chunk_sigma")),
    "Fundamentalist" => (Fundamentalist, SIGNAL_FIELDS),
    "Chartist" => (Chartist, SIGNAL_FIELDS),
    "NoiseTrader" => (NoiseTrader, NOISE_FIELDS),
    "NetTrader" => (NetTrader, ("info_rate", NOISE_FIELDS...)),
)

function arguments(kind, argv)
    s = ArgParseSettings(exc_handler = ArgParse.debug_handler)
    @add_arg_table! s begin
        "--config"
            help = "TOML preset or saved config.toml"
        "--replay"
            help = "verify and reproduce a complete structured run in a new --run-dir"
        "--run-dir"
            help = "new structured run directory (instead of --dir)"
        "--dir"
            help = "legacy CSV directory (default: repository results/)"
        "--seed"
            arg_type = Int
            help = "simulation seed"
        "--experiment"
            arg_type = Int
            help = "experiment number"
        "--tick_size"
            arg_type = Float64
            help = "price tick (0.0 leaves prices unrounded)"
        "--save_events", "-s"
            action = :store_true
        "--snapshots", "-p"
            action = :store_true
            help = "requires event recording"
        "--levels"
            arg_type = Int
            help = "snapshot levels per side"
        "--end_time", "-e"
            arg_type = Int
            help = "simulation horizon"
    end
    if kind == :net
        @add_arg_table! s begin
            "--agents"
                arg_type = Int
            "--net"
                help = "network name under data/nets or absolute CSV path"
            "--setting"
                help = "default, active or budget"
        end
    elseif kind == :simple
        for (flag, label) in SIMPLE_FLAGS
            add_arg_table!(s, "--$flag", Dict(:arg_type => Int, :help => "number of $label agents"))
        end
    else
        throw(ArgumentError("Unknown experiment $kind"))
    end
    # Value arguments default to nothing. Recording switches only turn flags on.
    return filter(p -> last(p) !== nothing && last(p) !== false, parse_args(argv, s))
end

function check_fields(table, required, context)
    table isa Dict || throw(ArgumentError("Expected a table for $context"))
    for name in keys(table)
        haskey(required, name) || throw(ArgumentError("Unknown $context field '$name'"))
    end
    for (name, T) in required
        value = get(table, name, nothing)
        value isa T || throw(ArgumentError("$context.$name must be $T"))
        if value isa Float64
            isfinite(value) || throw(ArgumentError("$context.$name must be finite"))
        elseif value isa String
            isempty(strip(value)) && throw(ArgumentError("$context.$name cannot be empty"))
        end
    end
end

"""Resolve the group default without inserting fields into legacy configurations."""
function group_funding(group)
    label = group["label"]
    mode = get(group, "funding", label == "NetTrader" ? "individual" : "unrestricted")
    mode isa String && mode in ("individual", "unrestricted") ||
        throw(ArgumentError("$label.funding must be \"individual\" or \"unrestricted\""))
    return mode
end

# Temporary 1.4d-I boundary. Direct setup is available for all configurations.
function check_scheduled_groups(cfg)
    for group in cfg["groups"]
        label = group["label"]
        if group["count"] > 0 && label != "NetTrader" && group_funding(group) == "individual"
            throw(ArgumentError("Scheduled trading with individual funding for $label requires " *
                                "1.4d-II. Use Experiments.setup for direct exchange operations."))
        end
    end
end

function validate(cfg, kind)
    network = kind == :net
    fields = Dict{String,Type}(
        "preset"=>String, "family"=>String, "time_unit"=>String, "symbol"=>String,
        "seed"=>Int, "experiment"=>Int, "tick_size"=>Float64, "initial_time"=>Int,
        "end_time"=>Int, "save_events"=>Bool, "snapshots"=>Bool, "levels"=>Int,
        "fundamental_price"=>Float64, "quarter_prices"=>Vector, "init_volume"=>Int,
        "init_size"=>Int, "init_book_sigma"=>Float64, "groups"=>Vector)
    haskey(cfg, "scheduler") && (fields["scheduler"] = AbstractDict)
    if network
        fields["net"] = String
        haskey(cfg, "network_sha256") && (fields["network_sha256"] = String)
        haskey(cfg, "graph_seed") && (fields["graph_seed"] = Int)
    else
        fields["init_owners"] = Vector
    end
    get(cfg, "family", nothing) == String(kind) || throw(ArgumentError("Expected a $kind preset"))
    check_fields(cfg, fields, "config")
    LOBABMSimulator.scheduler_settings(get(cfg, "scheduler", Dict()), cfg["seed"])
    cfg["initial_time"] == 1 || throw(ArgumentError("initial_time must be 1"))
    for k in ("levels", "end_time", "fundamental_price", "init_size")
        cfg[k] > 0 || throw(ArgumentError("$k must be positive"))
    end
    for k in ("tick_size", "init_volume", "init_book_sigma")
        cfg[k] >= 0 || throw(ArgumentError("$k cannot be negative"))
    end
    cfg["snapshots"] && !cfg["save_events"] && throw(ArgumentError("Snapshots require --save_events"))
    prices = cfg["quarter_prices"]
    if network
        isempty(prices) || throw(ArgumentError("Network quarter_prices must be empty"))
    else
        owners = cfg["init_owners"]
        allunique(owners) && all(x -> x in ("Fundamentalist", "Chartist", "NoiseTrader"), owners) ||
            throw(ArgumentError("init_owners must list distinct Fundamentalist, Chartist or NoiseTrader families"))
        cfg["end_time"] >= 8 && cfg["end_time"] % 4 == 0 ||
            throw(ArgumentError("Simple end_time must be >= 8 and divisible by 4"))
        length(prices) == 3 && all(p -> p isa Float64 && isfinite(p) && p > 0, prices) ||
            throw(ArgumentError("quarter_prices must contain three positive Float64 values"))
    end

    flags = network ? ["agents" => "NetTrader"] : SIMPLE_FLAGS
    labels = Set{String}()
    total = eligible = 0
    for g in cfg["groups"]
        g isa Dict || throw(ArgumentError("Expected [[groups]] tables"))
        label = get(g, "label", nothing)
        any(p -> last(p) == label, flags) || throw(ArgumentError("Unknown $kind group $label"))
        label in labels && throw(ArgumentError("Duplicate group $label"))
        push!(labels, label)
        family = first(split(label, '('))
        _, args = CONSTRUCTORS[family]
        schema = Dict{String,Type}("label" => String, "count" => Int)
        for k in args
            schema[k] = k in ("K", "size", "exit_time", "chunk", "horizon") ? Int : Float64
        end
        haskey(g, "funding") && (schema["funding"] = String)
        if group_funding(g) == "individual"
            schema["shares"] = Int
            schema["money"] = Float64
        end
        check_fields(g, schema, label)
        for k in keys(schema)
            k in ("label", "coeff", "funding") && continue
            nonnegative = k in ("count", "sigma", "time_sigma", "chunk_sigma", "size_sigma", "shares", "money", "K")
            (nonnegative ? g[k] >= 0 : g[k] > 0) || throw(ArgumentError("Invalid $label.$k = $(g[k])"))
        end
        total = Base.checked_add(total, g["count"])
        if network || family in cfg["init_owners"]
            eligible += g["count"]
        end
    end
    total > 0 || throw(ArgumentError("At least one trader is required"))
    cfg["init_volume"] > 0 && eligible == 0 && throw(ArgumentError("No eligible initial order owners"))
    return cfg
end

function network_preset(setting)
    setting in ("default", "active", "budget") || throw(ArgumentError("Unknown --setting $setting"))
    return joinpath(PRESETS, "net_$setting.toml")
end

# Julia's TOML parser returns Int128 for long decimal literals even when
# they fit Int. Normalize these only at the file boundary, before validation.
function read_settings(path)
    cfg = TOML.parsefile(path)
    function native!(table, key)
        value = get(table, key, nothing)
        if value isa Int128 && typemin(Int) <= value <= typemax(Int)
            table[key] = Int(value)
        end
    end
    native!(cfg, "seed")
    groups = get(cfg, "groups", nothing)
    policy = get(cfg, "group_funding", nothing)
    archived = policy isa Dict ? get(policy, "groups", nothing) : nothing
    for rows in (groups isa Vector ? groups : (), archived isa Dict ? values(archived) : ())
        for g in rows
            g isa Dict || continue
            native!(g, "shares")
            native!(g, "count")
        end
    end
    model_rng = get(cfg, "model_rng", nothing)
    model_rng isa Dict && native!(model_rng, "seed")
    scheduler = get(cfg, "scheduler", nothing)
    if scheduler isa Dict
        native!(scheduler, "tie_seed")
        ranks = get(scheduler, "agent_priority", nothing)
        ranks isa Dict && foreach(key -> native!(ranks, key), keys(ranks))
    end
    return cfg
end

"""Read a complete preset, then apply only options actually present on the command line."""
function resolve(kind, argv=String[])
    args = arguments(kind, argv)
    strict = haskey(args, "replay")
    if strict
        haskey(args, "run-dir") && length(args) == 2 ||
            throw(ArgumentError("Use --replay SOURCE_RUN --run-dir NEW_RUN without other options"))
        source = abspath(args["replay"], "config.toml")
    else
        haskey(args, "dir") && haskey(args, "run-dir") && throw(ArgumentError("Choose --dir or --run-dir"))
        default = kind == :net ? network_preset(get(args, "setting", "default")) : joinpath(PRESETS, "simple.toml")
        source = abspath(get(args, "config", default))
    end
    isfile(source) || throw(ArgumentError("Missing config file $source"))
    dir = abspath(get(args, "run-dir", get(args, "dir", joinpath(ROOT, "results"))))
    saved = basename(source) == "config.toml" &&
        any(name -> isfile(joinpath(dirname(source), name)), ("metadata.toml", "groups.toml"))
    metadata = strict || saved ? saved_metadata(source) : nothing
    cfg = read_settings(source)
    validate(cfg, kind)
    replay = strict ? replay_inputs(dirname(source), dir, cfg, metadata) : nothing
    if kind == :net
        if haskey(args, "config") && haskey(args, "setting")
            group = only(TOML.parsefile(default)["groups"])
            group["count"] = only(cfg["groups"])["count"]
            cfg["groups"] = [group]
        end
        if haskey(args, "net")
            path = args["net"]
            endswith(path, ".csv") || (path *= ".csv")
            cfg["net"] = normpath(ROOT, "data", "nets", path)
            delete!(cfg, "network_sha256")
            delete!(cfg, "graph_seed")
        else
            cfg["net"] = normpath(dirname(source), cfg["net"])
        end
    end
    for key in ("seed", "experiment", "tick_size", "end_time", "save_events", "snapshots", "levels")
        haskey(args, key) && (cfg[key] = args[key])
    end
    for (flag, label) in (kind == :net ? ["agents" => "NetTrader"] : SIMPLE_FLAGS)
        haskey(args, flag) || continue
        idx = findfirst(g -> g["label"] == label, cfg["groups"])
        isnothing(idx) && throw(ArgumentError("No group for --$flag"))
        cfg["groups"][idx]["count"] = args[flag]
    end
    validate(cfg, kind)
    return (; config=cfg, dir, structured=haskey(args, "run-dir"), source, overrides=args, replay)
end
