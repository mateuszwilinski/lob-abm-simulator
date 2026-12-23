module Experiments

using LOBABMSimulator
using ArgParse
using DataStructures: PriorityQueue
using DelimitedFiles: writedlm
using Dates, Random, SHA, TOML

include("config.jl")

function make_agents(groups)
    agents = Dict{Int64, Agent}()
    for group in groups
        ctor, fields = CONSTRUCTORS[first(split(group["label"], '('))]
        args = map(k -> group[k], fields)
        if ctor === NetTrader
            # Deliberately shared within this run, never stored in the preset.
            args = (args..., Budget(group["shares"], group["money"]))
        end
        for _ in 1:group["count"]
            id = length(agents) + 1
            agents[id] = ctor(id, args...)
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
    edges = 0
    for (row, line) in enumerate(eachline(path))
        fields = split(line, ',')
        length(fields) == 3 || throw(ArgumentError("$path:$row expected i,j,weight"))
        i, j = tryparse(Int, fields[1]), tryparse(Int, fields[2])
        w = tryparse(Float64, fields[3])
        haskey(agents, i) && haskey(agents, j) && i != j ||
            throw(ArgumentError("$path:$row invalid endpoints $i,$j for $(length(agents)) agents"))
        w !== nothing && 0 <= w <= 1 || throw(ArgumentError("$path:$row expected probability in [0,1]"))
        push!(agents[i].neighbors, (j, w))
        push!(agents[j].neighbors, (i, w))
        edges += 1
    end
    return edges
end

function fill_book!(book, agents, cfg)
    # The two original samplers consume randomness differently. Keep both and
    # preserve the order of the dictionary keys when filtering eligible owners.
    owners = keys(agents)
    if cfg["family"] == "simple"
        families = Symbol.(cfg["init_owners"])
        owners = [id for id in owners if nameof(typeof(agents[id])) in families]
    end
    for id in 1:cfg["init_volume"]
        price = cfg["fundamental_price"] + randn() * cfg["init_book_sigma"]
        owner = rand(owners)
        order = LimitOrder(price, cfg["init_size"], price < cfg["fundamental_price"],
                           id, owner, book.symbol; tick_size=book.tick_size)
        place_order!(order.is_bid ? book.bids : book.asks, order)
        agents[owner].orders[id] = order
    end
    update_best_bid!(book)
    update_best_ask!(book)
end

"""Build fresh state from a resolved preset. Call simulate immediately after setup."""
function setup(cfg)
    validate(cfg, Symbol(cfg["family"]))
    prices = fill(cfg["fundamental_price"], cfg["end_time"])
    for (k, price) in enumerate(cfg["quarter_prices"])
        prices[k * (length(prices) ÷ 4):end] .= price
    end
    params = Dict{Any,Any}(k => cfg[k] for k in ("initial_time", "end_time", "tick_size", "save_events",
                                        "snapshots", "levels", "fundamental_price", "init_volume",
                                        "init_book_sigma"))
    params["fundamental_dynamics"] = prices
    params["first_id"] = cfg["init_volume"] + 1
    agents = make_agents(cfg["groups"])
    edges = cfg["family"] == "net" ? connect!(agents, cfg) : 0
    Random.seed!(cfg["seed"])
    book = Book(cfg["symbol"], cfg["tick_size"])
    fill_book!(book, agents, cfg)
    return (; agents, book, messages=PriorityQueue(), params, edges)
end

simulate(state) = run_simulation(state.agents, state.book, state.messages, state.params)

function export_csv(cfg, result, dir)
    mkpath(dir)
    suffix = "$(cfg["family"])_$(cfg["seed"])_$(cfg["experiment"]).csv"
    writedlm(joinpath(dir, "mid_$suffix"), result["mid_price"], ";")
    if cfg["snapshots"]
        file = joinpath(dir, "snapshots_$suffix")
        # No first row from which the original writer could infer a depth.
        isempty(result["snapshots"]) ? write(file, "") : save_snapshots_to_csv(result["snapshots"], file)
    end
    if cfg["save_events"]
        save_events_to_csv(result["events"], joinpath(dir, "events_$suffix"))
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
    kind == :simple && println(result["mid_price"][end-5:end])
    return result
end

end
