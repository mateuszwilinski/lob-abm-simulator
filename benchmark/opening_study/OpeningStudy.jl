"""Initialization-only D experiment. No trading or scheduled work is run here."""
module OpeningStudy
using LOBABMSimulator, Random, SHA, TOML
include("../../experiments/Experiments.jl")
const X = Experiments
const L = LOBABMSimulator
const SPEC = TOML.parsefile(joinpath(@__DIR__, "study.toml"))
const ARMS = [(r["name"]::String, get(r,"B",nothing)) for r in SPEC["regimes"]]
const DONOR = SPEC["donor"]
const N = 1000
include("reference.jl")

function design(dir)
    cfg = TOML.parsefile(joinpath(dir, "template.toml"))
    cfg["net"] = joinpath(abspath(dir), "network_D.csv")
    @assert TOML.parsefile(joinpath(dir, "study.toml")) == SPEC
    @assert X.checksum(cfg["net"]) == cfg["network_sha256"] == SPEC["graph_sha256"]
    @assert cfg["preset"] == "net_default" && cfg["graph_seed"] == SPEC["graph_seed"] == 1
    @assert cfg["initial_time"] == cfg["experiment"] == cfg["init_size"] == 1
    @assert cfg["seed"] == 17 && cfg["init_volume"] == 100 && cfg["end_time"] == 72000
    @assert cfg["fundamental_price"] == 100.0 && isempty(cfg["quarter_prices"])
    @assert cfg["tick_size"] == 0.01 && cfg["init_book_sigma"] == 4.0
    @assert cfg["save_events"] && !cfg["snapshots"] && !haskey(cfg, "scheduler")
    g = only(cfg["groups"])
    @assert g["count"] == N && g["label"] == "NetTrader"
    @assert [g[k] for k in ("limit_rate","market_rate","cancel_rate","info_rate",
                             "sigma","size","size_sigma")] == [5000,20000,40000,1000,2,5,1.5]
    @assert g["money"] == 500000.0 && g["shares"] == 5000 && g["funding"] == "individual"
    graph = [Tuple{Int,Float64}[] for _ in 1:N]
    for line in eachline(cfg["net"])
        i, j, weight = split(line, ',')
        u, v = parse(Int, i), parse(Int, j)
        @assert weight == "0.0625"
        push!(graph[u], (v, 0.0625))
        push!(graph[v], (u, 0.0625))
    end
    @assert sum(length, graph) == 8000
    return (; cfg, graph, registry=keys(X.make_agents(cfg["groups"])))
end

function configuration(d, seed, volume, B)
    cfg = deepcopy(d.cfg)
    cfg["seed"], cfg["init_volume"] = seed, volume
    g = only(cfg["groups"])
    if B === nothing
        g["funding"] = "unrestricted"
        delete!(g, "money")
        delete!(g, "shares")
    else
        g["funding"] = "individual"
        g["shares"], g["money"] = B, SPEC["cash_per_share"] * B
    end
    return cfg
end

struct Frozen
    id::Int
    owner::Int
    price::Float64
    bid::Bool
    quantity::Int
    symbol::String
    sampled::Int
end

function restore(cfg, orders)
    volume = cfg["init_volume"]
    @assert length(orders) == volume
    blank = copy(cfg)
    blank["init_volume"] = 0
    state = X.setup(blank)
    for (i, o) in enumerate(orders)
        @assert o.id == i && o.symbol == state.book.symbol
        fresh = LimitOrder(state.book, o.price, o.quantity, o.bid, o.id, o.owner)
        @assert bits(fresh.price) == bits(o.price)
        seed_order!(state.book, fresh, state.agents)
    end
    state.params["init_volume"] = volume
    state.params["first_id"] = volume + 1
    return state
end

include("verify.jl")
include("measure.jl")
include("fixtures.jl")

"""
    common(dir, seed, volume, regime, expected)

Recreate a verified common book from the saved design directory. Pass the
common row's order digest as expected. Returns fresh state and the actual
study configuration. No agent or tie stream has been initialized.
"""
function common(dir, seed, volume, regime, expected)
    d = design(dir)
    @assert volume in SPEC["volumes"] && SPEC["first_seed"] <= seed <= SPEC["last_seed"]
    B = Dict(ARMS)[regime]
    ref = reference(d.registry, seed, volume)
    prices = grid(ref.draws)
    donor = Dict(ARMS)[DONOR]
    generated = natural(configuration(d,seed,volume,donor), ref)
    @assert generated.state !== nothing
    frozen = freeze(generated.state, ref.draws, prices)
    @assert order_hash(frozen) == expected
    plan = allocation(seed,ref.draws,prices,N,donor)
    @assert [o.owner for o in frozen] == plan.owners
    cfg = configuration(d,seed,volume,B)
    state = restore(cfg, frozen)
    checked = verify(state,d,ref,prices,plan.owners,B,seed)
    @assert checked.actual == expected
    return (; state, cfg)
end
end
