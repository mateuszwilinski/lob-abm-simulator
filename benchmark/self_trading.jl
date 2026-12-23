module SelfTrading

include("study.jl")
using .DesktopStudy: X, append_row

# These orders can execute without prior submission events. Copy IDs before simulation.
seeded_owners(book) = Dict{Int,Int}(o.id => o.agent for side in (book.bids, book.asks)
                                   for level in values(side) for o in level)

mutable struct OrderFills
    agent::Int
    fills::Int
    self_fills::Int
    units::Int
    self_units::Int
end

function filled_orders(events, initial, n)
    # Executions precede the aggressor's submission, so index submissions first.
    owners = copy(initial)
    for e in events
        e.type in (0, 1) || continue
        e.order_id > 0 && !haskey(owners, e.order_id) && 1 <= e.agent_id <= n ||
            error("Invalid or duplicate submission $e")
        owners[e.order_id] = e.agent_id
    end
    orders = Dict{Int,OrderFills}()
    for e in events
        e.type == 4 || continue
        e.size > 0 && e.order_id != e.cross_order && !haskey(initial, e.cross_order) ||
            error("Invalid fill $e")
        for (id, agent) in ((e.order_id, e.agent_id), (e.cross_order, e.cross_agent))
            id > 0 && 1 <= agent <= n && get(owners, id, nothing) == agent ||
                error("Unknown order or inconsistent agent in fill $e")
        end
        order = get!(orders, e.cross_order) do
            OrderFills(e.cross_agent, 0, 0, 0, 0)
        end
        order.fills += 1
        order.units += e.size
        if e.agent_id == e.cross_agent
            order.self_fills += 1
            order.self_units += e.size
        end
    end
    return collect(values(orders))
end

function totals(orders)
    any_self = count(o -> o.self_fills > 0, orders)
    only_self = count(o -> o.self_fills == o.fills, orders)
    return (; fills=sum(o -> o.fills, orders; init=0),
            self_fills=sum(o -> o.self_fills, orders; init=0),
            units=sum(o -> o.units, orders; init=0),
            self_units=sum(o -> o.self_units, orders; init=0),
            aggressive_orders=length(orders), any_self, only_self, mixed=any_self - only_self)
end

pct(x, y) = iszero(y) ? "unavailable" : 100 * x / y

function metrics(row, total, recorded)
    data = (; row..., self_fill_pct=pct(row.self_fills, row.fills),
            self_unit_pct=pct(row.self_units, row.units),
            any_self_pct=pct(row.any_self, row.aggressive_orders),
            share_self_fills_pct=pct(row.self_fills, total.self_fills),
            share_self_units_pct=pct(row.self_units, total.self_units))
    return recorded ? data : map(_ -> "unavailable", data)
end

function analyse(events, initial, groups)
    ranges = X.group_map(groups)
    families = [first(split(g["label"], '(')) for g in ranges]
    agent_family = [f for (f, g) in zip(families, ranges) for _ in 1:g["count"]]
    recorded = !isnothing(events)
    orders = recorded ? filled_orders(events, initial, length(agent_family)) : OrderFills[]
    total = totals(orders)
    # Compute each partition directly from aggressive orders, including empty groups.
    by_group = map(ranges, families) do g, family
        first_id, last_id = g["first_id"], g["last_id"]
        counts = totals(filter(o -> first_id <= o.agent <= last_id, orders))
        ((; family, group=g["label"], first_id, last_id), counts)
    end
    by_family = map(unique(families)) do family
        counts = totals(filter(o -> agent_family[o.agent] == family, orders))
        ((; family), counts)
    end
    for rows in (by_group, by_family), field in keys(total)
        sum(r -> last(r)[field], rows) == total[field] || error("Unreconciled $field")
    end
    table(rows) = [(; key..., metrics(counts, total, recorded)...) for (key, counts) in rows]
    return (; cases=[metrics(total, total, recorded)], families=table(by_family), groups=table(by_group))
end

function main(args)
    length(args) in (2, 3) && (length(args) == 2 || args[3] == "pilot") ||
        error("Usage: self_trading.jl CASE NEW_DIR [pilot]")
    Threads.nthreads() == 1 || error("Use --threads=1")
    case, dir, pilot = args[1], abspath(args[2]), length(args) == 3
    case in ("Ae", DesktopStudy.DesktopBaseline.CASES...) || error("Unknown case $case")
    mkpath(dirname(dir))
    mkdir(dir)
    cfg = DesktopStudy.workload(case, dir, pilot)
    state = X.setup(cfg)
    bid, ask = state.book.best_bid, state.book.best_ask
    initial = seeded_owners(state.book)
    result = X.simulate(state)
    append_row(joinpath(dir, "initial.csv"),
               (; case, pilot, horizon=cfg["end_time"], tick=cfg["tick_size"], bid, ask,
                locked=bid == ask, crossed=bid > ask, seeded_orders=length(initial)))
    length(initial) == cfg["init_volume"] || error("Missing or repeated seeded order ID")
    result["current_time"] == cfg["end_time"] || error("Incomplete simulation")
    X.export_csv(cfg, result, joinpath(dir, "streams"))
    tables = analyse(get(result, "events", nothing), initial, cfg["groups"])
    for (name, rows) in pairs(tables), row in rows
        append_row(joinpath(dir, "$name.csv"), (; case, row...))
    end
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    SelfTrading.main(ARGS)
end
