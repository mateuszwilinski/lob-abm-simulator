module Experiments

using LOBABMSimulator
using ArgParse
using DelimitedFiles: writedlm
using Dates, Random, SHA, TOML

include("config.jl")

function make_agents(groups)
    agents = Dict{Int64, Agent}()
    for group in groups
        ctor, fields = CONSTRUCTORS[first(split(group["label"], '('))]
        args = map(k -> group[k], fields)
        funded = group_funding(group) == "individual"
        for _ in 1:group["count"]
            id = length(agents) + 1
            budget = funded ? Budget(group["shares"], group["money"]) : nothing
            agents[id] = ctor(id, args..., budget)
        end
    end
    return agents
end

function connect!(agents, cfg)
    path = cfg["net"]
    isfile(path) || throw(ArgumentError("Network file not found at $path. Use --net or scripts/generate_network.jl."))
    if haskey(cfg, "network_sha256")
        checksum(path) == cfg["network_sha256"] || throw(ArgumentError("Network checksum mismatch at $path"))
    end
    first_row = Dict{Tuple{Int,Int},Int}()
    for (row, line) in enumerate(eachline(path))
        fields = split(line, ',')
        length(fields) == 3 || throw(ArgumentError("$path:$row expected i,j,weight"))
        i, j = tryparse(Int, fields[1]), tryparse(Int, fields[2])
        w = tryparse(Float64, fields[3])
        haskey(agents, i) && haskey(agents, j) && i != j ||
            throw(ArgumentError("$path:$row invalid endpoints $i,$j for $(length(agents)) agents"))
        w !== nothing && 0 <= w <= 1 || throw(ArgumentError("$path:$row expected probability in [0,1]"))
        pair = minmax(i, j)
        if haskey(first_row, pair)
            throw(ArgumentError("$path:$row duplicate undirected edge $pair, first seen at row $(first_row[pair])"))
        end
        first_row[pair] = row
        push!(agents[i].neighbors, (j, w))
        push!(agents[j].neighbors, (i, w))
    end
    return length(first_row)
end

initial_price(rng, f, sigma) = f + randn(rng) * sigma
initial_price(f, sigma) = initial_price(Random.default_rng(), f, sigma)

function seed_error(err, cfg, book, id, owner, raw)
    seed = cfg["seed"]
    throw(ArgumentError("$(err.msg) (seed=$seed, position=$id, owner=$owner, raw=$raw, tick=$(book.tick_size))"))
end

function seed_quotes(orders)
    bid, ask = -Inf, Inf
    for o in orders
        if o.is_bid
            bid = max(bid, o.price)
        else
            ask = min(ask, o.price)
        end
    end
    return bid, ask
end

# Iterate a concrete ID range even though the resolved TOML fields are dynamic.
function check_opening_range(agents, ids, ::Type{T}, funded, label) where T
    for id in ids
        owner = get(agents, id, nothing)
        owner isa T && owner.id === id ||
            throw(ArgumentError("Inconsistent opening group membership for $label at owner $id"))
        (owner.budget !== nothing) == funded ||
            throw(ArgumentError("Inconsistent opening funding for $label at owner $id"))
    end
    nothing
end

# Check the post-override ranges against the registry, including owners that
# may receive a deferred order without having been sampled themselves.
function opening_groups(cfg, agents)
    groups = get(cfg, "groups", nothing)
    groups === nothing && return nothing
    network = cfg["family"] == "net"
    eligible = Pair{String,UnitRange{Int}}[]
    rows = group_map(groups)
    !isempty(rows) && last(rows)["last_id"] == length(agents) ||
        throw(ArgumentError("Inconsistent opening group population"))
    for (group, row) in zip(groups, rows)
        label = row["label"]
        ids = row["first_id"]:row["last_id"]
        (network ? label == "NetTrader" : any(p -> last(p) == label, SIMPLE_FLAGS)) ||
            throw(ArgumentError("Invalid opening group $label"))
        family = first(split(label, '('))
        ctor, _ = CONSTRUCTORS[family]
        funded = group_funding(group) == "individual"
        check_opening_range(agents, ids, ctor, funded, label)
        (network || family in cfg["init_owners"]) && push!(eligible, label => ids)
    end
    return eligible
end

function fill_book!(book, agents, cfg; draw_price=nothing, inputs=nothing, capture=nothing)
    book.seeding && isempty(book.bids) && isempty(book.asks) ||
        throw(ArgumentError("Generated liquidity requires an empty book during seeding"))
    groups = opening_groups(cfg, agents)
    # The two original samplers consume randomness differently. Keep both and
    # preserve the order of the dictionary keys when filtering eligible owners.
    owners = keys(agents)
    if cfg["family"] == "simple"
        families = Symbol.(cfg["init_owners"])
        owners = [id for id in owners if nameof(typeof(agents[id])) in families]
    end
    streams = LOBABMSimulator.book_streams(cfg["seed"])
    capture === nothing || capture(streams)
    f = cfg["fundamental_price"]
    raw = Vector{Float64}(undef, cfg["init_volume"])
    orders = Vector{LimitOrder{Int,Float64}}(undef, length(raw))
    for id in eachindex(orders)
        sigma = cfg["init_book_sigma"]
        raw[id] = draw_price === nothing ? initial_price(streams.price, f, sigma) : draw_price(f, sigma)
        owner = rand(streams.owner, owners)
        inputs === nothing || inputs(:seed, owner, "SEED", id, 0, (raw[id],))
        try
            orders[id] = LimitOrder(book, raw[id], cfg["init_size"], raw[id] < f, id, owner)
        catch err
            err isa ArgumentError || rethrow()
            seed_error(err, cfg, book, id, owner, raw[id])
        end
    end

    bid, ask = seed_quotes(orders)
    if bid == ask && book.tick_size > 0
        # Only the colliding level can move. A quote already strictly on
        # its own side of an off-grid fundamental stays where it is.
        for o in orders
            o.price == bid || continue
            (o.is_bid ? bid < f : ask > f) && continue
            try
                p = LOBABMSimulator.grid_neighbor(o.price, book.tick_size, o.is_bid ? -1 : 1)
                (o.is_bid ? p < f : p > f) || throw(ArgumentError("Cannot open a spread around $f"))
                orders[o.id] = LimitOrder(p, o.size, o.is_bid, o.id, o.agent, o.symbol)
            catch err
                err isa ArgumentError || rethrow()
                seed_error(err, cfg, book, o.id, o.agent, raw[o.id])
            end
        end
        bid, ask = seed_quotes(orders)
    end
    bid < ask || throw(ArgumentError("Locked or crossed generated book ($bid / $ask) for seed $(cfg["seed"])"))
    LOBABMSimulator.seed_generated!(book, agents, orders, cfg["seed"]; groups)
end

"""Build fresh state from a resolved preset. Book streams are local to this call."""
function setup(cfg; inputs=nothing, capture=nothing)
    validate(cfg, Symbol(cfg["family"]))
    prices = fill(cfg["fundamental_price"], cfg["end_time"])
    for (k, price) in enumerate(cfg["quarter_prices"])
        prices[k * (length(prices) ÷ 4):end] .= price
    end
    params = Dict{Any,Any}(k => cfg[k] for k in ("seed", "initial_time", "end_time", "tick_size", "save_events",
                                        "snapshots", "levels", "fundamental_price", "init_volume",
                                        "init_book_sigma"))
    params["fundamental_dynamics"] = prices
    params["first_id"] = cfg["init_volume"] + 1
    haskey(cfg, "scheduler") && (params["scheduler"] = deepcopy(cfg["scheduler"]))
    agents = make_agents(cfg["groups"])
    edges = cfg["family"] == "net" ? connect!(agents, cfg) : 0
    book = Book(cfg["symbol"], cfg["tick_size"]; id_policy=:increasing)
    fill_book!(book, agents, cfg; inputs, capture)
    return (; agents, book, messages=EventCalendar(), params, edges)
end

simulate(state) = run_simulation(state.agents, state.book, state.messages, state.params)

function csv_names(cfg)
    suffix = "$(cfg["family"])_$(cfg["seed"])_$(cfg["experiment"]).csv"
    names = Dict("mid" => "mid_$suffix")
    cfg["snapshots"] && (names["snapshots"] = "snapshots_$suffix")
    cfg["save_events"] && (names["events"] = "events_$suffix")
    return names
end

function write_csv(stream, result, file)
    if stream === :mid
        writedlm(file, result["mid_price"], ";")
    elseif stream === :snapshots
        # No first row from which the original writer could infer a depth.
        isempty(result["snapshots"]) ? write(file, "") : save_snapshots_to_csv(result["snapshots"], file)
    elseif stream === :events
        save_events_to_csv(result["events"], file)
    else
        throw(ArgumentError("Unknown stream $stream"))
    end
    return nothing
end

function export_csv(cfg, result, dir)
    mkpath(dir)
    names = csv_names(cfg)
    for stream in ("mid", "snapshots", "events")
        haskey(names, stream) && write_csv(Symbol(stream), result, joinpath(dir, names[stream]))
    end
    return nothing
end

function counts(result)
    events = get(result, "events", nothing)
    tally(pred) = isnothing(events) ? "unavailable" : count(pred, events)
    return Dict{String,Any}(
        "scheduler_messages" => "unavailable", "mid_prices" => length(result["mid_price"]),
        "events" => isnothing(events) ? "unavailable" : length(events),
        "snapshots" => haskey(result, "snapshots") ? length(result["snapshots"]) : "unavailable",
        "submissions" => tally(e -> e.type in (0, 1)),
        "cancellations" => tally(e -> e.type == 3), "executions" => tally(e -> e.type == 4))
end

checksum(path) = bytes2hex(open(sha256, path))
include("structured.jl")

function main(kind, argv)
    spec = resolve(kind, argv)
    if spec.structured
        return structured(spec)
    end
    isfile(joinpath(spec.dir, "metadata.toml")) &&
        throw(ArgumentError("Refusing to overwrite a structured directory with --dir"))
    result = simulate(setup(spec.config))
    export_csv(spec.config, result, spec.dir)
    return result
end

end
