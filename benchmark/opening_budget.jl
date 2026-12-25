# julia --project=. benchmark/opening_budget.jl ABSOLUTE_D_GRAPH NEW_DIR
# Setup only. No reservations or alternative owners are fed back into a run.
module OpeningBudget

using LOBABMSimulator
include("../experiments/Experiments.jl")
const X = Experiments
const L = LOBABMSimulator
const GRAPH = "d9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41"

# Exact stored binary units at tick zero. At a cent tick convert only verified
# cent prices. Cash always uses its exact stored value, even off the price grid.
function commitment(o, tick)
    if iszero(tick)
        return Rational{BigInt}(o.price) * get_size(o)
    end
    cents = round(Int128, o.price * 100)
    @assert tick == 0.01 && cents / 100 == o.price
    return (BigInt(cents) * get_size(o)) // 100
end

row(io, fields...) = println(io, join(fields, ','))
accounts(agents) = IdDict(a.budget => nothing for a in values(agents))
opening(book) = sort!([o for side in (book.bids, book.asks) for level in values(side)
                        for o in level], by=o -> o.id)

function measure!(files, tag, cfg)
    state = X.setup(cfg)
    (; agents, book) = state
    g, tick = only(cfg["groups"]), book.tick_size
    cash, shares = Rational{BigInt}(g["money"]), g["shares"]
    orders = opening(book)
    @assert length(orders) == 100 && length(agents) == 1000 && state.edges == 4000
    due = fill(zero(cash), length(agents))
    pledged = zeros(Int, length(agents))
    key = (tag, cfg["seed"], tick)
    for (i, o) in enumerate(orders)
        @assert o.id == i && get_size(o) == 1 && agents[o.agent].orders[i] === o
        o.is_bid ? (due[o.agent] += commitment(o, tick)) : (pledged[o.agent] += get_size(o))
        row(files.orders, key..., i, o.agent, o.is_bid ? "bid" : "ask", o.price)
    end
    failed = 0
    for id in keys(agents)
        if due[id] > cash || pledged[id] > shares
            failed += 1
            row(files.deficits, key..., id, due[id], pledged[id], cash, shares)
        end
    end
    pools = accounts(agents)
    aggregate = length(agents) * cash >= sum(due) && length(agents) * shares >= sum(pledged)
    row(files.summary, key..., length(pools), sum(b.money for b in keys(pools)),
        sum(b.shares for b in keys(pools)), sum(due), sum(pledged), maximum(due),
        maximum(pledged), failed, aggregate)
    return state
end

# Compare the actual pooled balances to a fully funded pool of the same size
# by value, only to isolate the opening effect. There is no pooled reference regime.
function transitions(io, cfg, bid, cancel)
    (; book, agents, params) = X.setup(cfg)
    pool = agents[1].budget
    sim = Dict{String,Any}("current_time"=>1, "last_id"=>params["first_id"], "events"=>Event[])
    side = bid ? book.bids : book.asks
    if cancel
        # A singleton target makes the stochastic cancellation deterministic.
        o = first(o for o in opening(book) if o.is_bid == bid && length(agents[o.agent].orders) == 1)
        msg = Dict("recipient"=>o.agent, "activation_time"=>1, "action"=>"CANCEL_ORDER",
                   "activation_priority"=>1)
    else
        o = first(side[bid ? book.best_bid : book.best_ask])
        # Isolate a one-unit execution. Direct submission alone does no accounting.
        id = mod1(o.agent + 1, length(agents))
        incoming = MarketOrder(1, !bid, L.next_order_id!(sim), id, book.symbol)
        msgs = pass_order!(book, incoming, agents, sim, params)
        L.update_budget!(pool, incoming, msgs)
        msg = only(msgs)
        @assert msg["order_id"] == o.id && msg["exec_size"] == 1
    end
    owner = agents[o.agent]
    L.action!(owner, book, agents, params, sim, msg, true, L.agent_streams(17, owner))
    @assert !haskey(owner.orders, o.id)
    live = opening(book)
    remaining = sum(commitment(x, book.tick_size) for x in live if x.is_bid)
    asks = sum(get_size(x) for x in live if !x.is_bid)
    g = only(cfg["groups"])
    row(io, cancel ? "cancel" : "execute", bid ? "bid" : "ask", o.id, o.agent, o.price,
        pool.money, pool.shares, remaining, asks, Rational{BigInt}(g["money"]) - remaining,
        g["shares"] - asks, join((e.type for e in sim["events"]), '|'))
end

function identities(io, cfg, state)
    g = only(cfg["groups"])
    next = X.setup(cfg)
    manual = Dict(id => NetTrader(id, g["info_rate"], g["limit_rate"], g["market_rate"],
                  g["cancel_rate"], g["sigma"], g["size"], g["size_sigma"],
                  Budget(g["shares"], g["money"])) for id in 1:g["count"])
    # The low-level builder can construct two groups. Validated network presets
    # currently declare just one. Keep this identity probe separate from setup.
    groups = X.make_agents([merge(g, Dict("count"=>2)) for _ in 1:2])
    for (source, agents) in (("D",state.agents), ("manual",manual), ("two_groups",groups))
        pools = accounts(agents)
        row(io, source, length(agents), length(pools), sum(b.money for b in keys(pools)),
            sum(b.shares for b in keys(pools)), agents[1].budget === agents[2].budget,
            agents[1].budget === agents[3].budget, agents[1].budget === next.agents[1].budget)
    end
end

function main(graph, dir)
    isabspath(graph) && X.checksum(graph) == GRAPH || error("Expected the ordered D graph")
    mkdir(dir)
    cp(graph, joinpath(dir, "network_D.csv"))
    args = ["--net", graph, "--seed", "17", "-e", "72000", "--tick_size", "0.01", "-s"]
    default = X.resolve(:net, args).config
    budget = X.resolve(:net, ["--net", graph, "--setting", "budget"]).config
    for cfg in (default, budget)
        cfg["network_sha256"], cfg["graph_seed"] = GRAPH, 1
        X.save_toml(joinpath(dir, cfg["preset"] * ".toml"), merge(cfg, Dict("net"=>"network_D.csv")))
    end
    open(joinpath(dir, "orders.csv"), "w") do orders
        open(joinpath(dir, "deficits.csv"), "w") do deficits
            open(joinpath(dir, "feasibility.csv"), "w") do summary
                println(orders, "case,seed,tick,id,owner,side,price")
                println(deficits, "case,seed,tick,owner,committed_cash,committed_shares,cash,shares")
                println(summary, "case,seed,tick,pools,free_cash,free_shares,bids_cash,asks,max_owner_cash,max_owner_shares,infeasible_owners,aggregate_sufficient")
                files = (; orders, deficits, summary)
                state = measure!(files, "D", default)
                open(joinpath(dir, "identity.csv"), "w") do io
                    println(io, "case,traders,pools,total_cash,total_shares,same_1_2,same_1_3,same_next_run")
                    identities(io, default, state)
                end
                for seed in 1:100, tick in (0.0, 0.01)
                    measure!(files, "budget", merge(budget, Dict{String,Any}("seed"=>seed, "tick_size"=>tick)))
                end
                # No reassignment can cover either side of this actual seeded book.
                impossible = deepcopy(budget)
                only(impossible["groups"])["money"] = 1.0
                only(impossible["groups"])["shares"] = 0
                measure!(files, "impossible", impossible)
            end
        end
    end
    open(joinpath(dir, "transitions.csv"), "w") do io
        println(io, "action,side,id,owner,price,free_cash,free_shares,bids_cash,asks,funded_free_cash,funded_free_shares,event_types")
        for bid in (true, false), cancel in (true, false)
            transitions(io, default, bid, cancel)
        end
    end
end

if abspath(PROGRAM_FILE) == @__FILE__
    @time main(ARGS...)
end
end
