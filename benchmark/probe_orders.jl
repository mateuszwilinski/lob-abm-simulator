module ProbeOrders

using LOBABMSimulator, Random, TOML

include(joinpath(@__DIR__, "..", "experiments", "Experiments.jl"))

# Copy live quantities before every call. Include the queue position and whether
# the owner's active entry shares the very same mutable quantity.
function order_record(o)
    row = Dict{String,Any}("id"=>o.id, "agent"=>o.agent, "symbol"=>o.symbol,
                           "is_bid"=>o.is_bid, "size"=>get_size(o))
    o isa LimitOrder && (row["price"] = o.price)
    return row
end

function state(book, agents, sim, request)
    live = Dict[]
    for side in (book.bids, book.asks), price in sort(collect(keys(side)))
        for (i, o) in enumerate(side[price])
            owner = get(agents, o.agent, nothing)
            shared = owner !== nothing && haskey(owner.orders, o.id) &&
                     owner.orders[o.id].size === o.size
            entry = order_record(o)
            entry["side"] = side === book.bids ? "bid" : "ask"
            entry["position"], entry["level"], entry["shared_quantity"] = i, price, shared
            push!(live, entry)
        end
    end
    active = [merge(order_record(o), Dict("owner"=>id, "key"=>key))
              for (id, a) in sort(collect(agents); by=first)
              for (key, o) in sort(collect(a.orders); by=first)]
    return Dict{String,Any}(
        "book"=>Dict("symbol"=>book.symbol, "tick"=>book.tick_size, "orders"=>live,
                     "bid"=>book.best_bid, "ask"=>book.best_ask),
        "seeding"=>book.seeding, "bound"=>book.registry === agents,
        "accepted_ids"=>sort(collect(book.accepted_ids)), "highest_id"=>book.highest_id,
        "live_sizes"=>length(book.live_sizes),
        "active"=>active, "request"=>isnothing(request) ? Dict() : order_record(request),
        "events"=>[Dict{String,Any}(string(k)=>getfield(e, k) for k in fieldnames(Event))
                   for e in sim["events"]],
        "snapshots"=>[Dict{String,Any}(string(k)=>collect(getfield(s, k)) for k in fieldnames(Snapshot))
                      for s in sim["snapshots"]])
end

# One public call per disposable fixture. Never match against a malformed level.
function probe!(results, name, make, intent; action=:submit, holder=1, quantity=3,
                seed=true, stale=false, tick=0.01)
    agents = Dict{Int,Agent}(i=>Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
    sim = Dict{String,Any}("current_time"=>1, "events"=>Event[], "snapshots"=>Snapshot[])
    params = Dict{String,Any}("save_events"=>true, "snapshots"=>true, "levels"=>2)
    book = request = nothing
    before = deepcopy(sim)  # Only the empty history exists if book construction fails.
    row = Dict{String,Any}("name"=>name, "intent"=>intent, "action"=>string(action),
                           "book_tick"=>tick, "exception"=>"", "message"=>"")
    action != :submit && (row["agent_argument"] = holder)
    action == :modify && (row["new_size"] = quantity)
    try
        row["stage"] = "book_constructor"
        book = Book("ABC", tick)
        row["stage"] = "fixture"
        a = LimitOrder(101.0, 5, false, 41, 1, "ABC")
        seed && pass_order!(book, a, agents, sim, params)
        if stale
            b = LimitOrder(101.0, 4, false, 7, 2, "ABC")
            pass_order!(book, b, agents, sim, params)
            cancel_order!(a, book, agents[1], sim, params)
        end
        sim["current_time"] = 2
        before = state(book, agents, sim, request)
        row["stage"] = "constructor"
        request = make(a)
        before["request"] = order_record(request)
        row["stage"] = string(action)
        if action == :submit
            row["updates"] = pass_order!(book, request, agents, sim, params)
        elseif action == :cancel
            cancel_order!(request, book, agents[holder], sim, params)
        else
            modify_order!(request, quantity, book, agents[holder], params, sim)
        end
    catch err
        (err isa InterruptException || row["stage"] == "fixture") && rethrow()
        row["exception"] = string(typeof(err))
        row["message"] = sprint(showerror, err)
    end
    after = isnothing(book) ? sim : state(book, agents, sim, request)
    row["changed"] = sort([k for k in keys(before) if !isequal(before[k], after[k])])
    row["before"], row["after"] = before, after
    push!(results, row)
end

function probes()
    rows = Dict[]
    for n in (5, 6)
        probe!(rows, "unknown_limit_$n", _->LimitOrder(101.0, n, true, 8, 99, "ABC"),
               "Require a known owner before any execution")
        probe!(rows, "unknown_market_$n", _->MarketOrder(n, true, 8, 99, "ABC"),
               "Require a known owner before any execution")
    end
    for p in (100.0, 101.0)
        probe!(rows, "wrong_symbol_$p", _->LimitOrder(p, 5, true, 8, 2, "XYZ"),
               "Reject a different asset before resting or trading")
    end
    probe!(rows, "wrong_symbol_market", _->MarketOrder(5, true, 8, 2, "XYZ"),
           "Reject a different asset before trading")
    for owner in (1, 2)
        probe!(rows, "duplicate_owner_$owner", _->LimitOrder(102.0, 2, false, 41, owner, "ABC"),
               "Require a unique live order ID")
    end
    probe!(rows, "duplicate_crossing", _->LimitOrder(101.0, 5, true, 41, 1, "ABC"),
           "Require distinct order IDs even for self-trades")
    probe!(rows, "cancel_substitute", _->LimitOrder(99.0, 2, true, 41, 2, "ABC"),
           "Reject a substituted cancellation handle", action=:cancel)
    probe!(rows, "modify_wrong_owner", identity, "Require the live owner before reduction",
           action=:modify, holder=2)
    probe!(rows, "modify_cancelled", identity, "Never restore a cancelled order",
           action=:modify, stale=true)
    for n in (-1, 0)
        probe!(rows, "limit_size_$n", _->LimitOrder(100.0, n, true, 8, 2, "ABC"),
               "Require a positive initial size")
        probe!(rows, "market_size_$n", _->MarketOrder(n, true, 8, 2, "ABC"),
               "Require a positive initial size")
        # Distinguish constructor validation from checks on the mutable request.
        for (kind, order) in (("limit", LimitOrder(101.0, 1, true, 8, 2, "ABC")),
                              ("market", MarketOrder(1, true, 8, 2, "ABC")))
            order.size[] = n
            probe!(rows, "mutated_$(kind)_$n", _->order,
                   "Require a positive incoming size before submission")
        end
    end
    for n in (-1, 0, 5, 6)
        probe!(rows, "modify_size_$n", identity, "Require a positive size below five",
               action=:modify, quantity=n)
    end
    for price in (-Inf, Inf, NaN, -1.0, 0.0)
        probe!(rows, "price_$price", _->LimitOrder(price, 2, true, 8, 2, "ABC"; tick_size=0.01),
               "Require a finite positive price at construction", seed=false)
        probe!(rows, "raw_price_$price", _->LimitOrder(price, Ref(2), true, 8, 2, "ABC"),
               "Recheck the raw fields at submission", seed=false)
    end
    for tick in (-0.01, Inf, -Inf, NaN)
        probe!(rows, "tick_$tick", _->LimitOrder(100.005, 2, true, 8, 2, "ABC"; tick_size=tick),
               "Require a finite nonnegative book tick", seed=false, tick=tick)
        probe!(rows, "order_tick_$tick", _->LimitOrder(100.005, 2, true, 8, 2, "ABC"; tick_size=tick),
               "Require a finite nonnegative constructor tick", seed=false)
    end
    probe!(rows, "off_grid", _->LimitOrder(100.004, 2, true, 8, 2, "ABC"),
           "Reject an off-grid order without repricing it")
    return rows
end

# Deliberately bypass checked setup to demonstrate how a raw level can lock.
function raw_locked_book()
    book = Book("ABC", 0.01)
    agents = Dict{Int,Agent}(i=>Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
    raw = [99.996, 100.004]
    for (id, price) in enumerate(raw)
        o = LimitOrder(price, 1, price < 100.0, id, id, book.symbol; tick_size=book.tick_size)
        place_order!(o.is_bid ? book.bids : book.asks, o)
        agents[id].orders[id] = o
    end
    update_best_bid!(book)
    update_best_ask!(book)
    return Dict("raw"=>raw, "fundamental"=>100.0, "bid"=>book.best_bid, "ask"=>book.best_ask,
                "locked"=>book.best_bid == book.best_ask, "crossed"=>book.best_bid > book.best_ask,
                "orders"=>[order_record(agents[id].orders[id]) for id in 1:2])
end

# Run the same proposals through the production initializer. Only the two
# raw price draws are controlled. Owners come from the usual network sampler.
function initialized_book()
    book = Book("ABC", 0.01; id_policy=:increasing)
    agents = Dict{Int,Agent}(i=>Trader(i, Dict{Int,LimitOrder}()) for i in 1:2)
    raw = [99.996, 100.004]
    pending = copy(raw)
    cfg = Dict{String,Any}("family"=>"net", "seed"=>17, "init_size"=>1, "init_volume"=>2,
                           "init_book_sigma"=>4.0, "fundamental_price"=>100.0)
    Random.seed!(cfg["seed"])
    Experiments.fill_book!(book, agents, cfg; draw_price=(f, sigma) -> popfirst!(pending))
    orders = sort([o for a in values(agents) for o in values(a.orders)]; by=o->o.id)
    return Dict("raw"=>raw, "seed"=>cfg["seed"], "fundamental"=>cfg["fundamental_price"],
                "bid"=>book.best_bid, "ask"=>book.best_ask,
                "locked"=>book.best_bid == book.best_ask, "crossed"=>book.best_bid > book.best_ask,
                "orders"=>order_record.(orders))
end

function depth(io)
    book = Book("ABC", 0.0)
    prices = [98.0, 97.0, 99.0, 96.0, 102.0, 104.0, 101.0, 103.0, 98.0]
    for (id, price) in enumerate(prices)
        o = LimitOrder(price, id, price < 100.0, id, 1, book.symbol)
        place_order!(o.is_bid ? book.bids : book.asks, o)
    end
    update_best_bid!(book)
    update_best_ask!(book)
    println(io, "row,price,signed_depth,first_arrival")
    for (i, (p, q)) in enumerate(eachrow(market_depth(book)))
        println(io, join((i, p, q, findfirst(==(p), prices)), ','))
    end
end

function rounding(io)
    println(io, "tick,centre,ulp_step,price,divided_by_tick,limit_price")
    for tick in (0.0, 0.01, 0.25), centre in (100.005, 100.015, 100.125, 100.375)
        for (step, p) in zip(-1:1, (prevfloat(centre), centre, nextfloat(centre)))
            o = LimitOrder(p, 1, true, 1, 1, "ABC"; tick_size=tick)
            println(io, join((tick, centre, step, p, tick == 0 ? "" : p / tick, o.price), ','))
        end
    end
end

function main(dir)
    mkdir(dir)
    rows = probes()
    open(joinpath(dir, "probes.toml"), "w") do io
        TOML.print(io, Dict("probes"=>rows); sorted=true)
    end
    open(joinpath(dir, "summary.csv"), "w") do io
        println(io, "probe,intent,stage,outcome,exception,changed,events_added,snapshots_added")
        for row in rows
            added(k) = length(row["after"][k]) - length(row["before"][k])
            outcome = isempty(row["exception"]) ? "returned" : "threw"
            println(io, join((row["name"], row["intent"], row["stage"], outcome, row["exception"],
                              join(row["changed"], " "), added("events"), added("snapshots")), ','))
        end
    end
    open(joinpath(dir, "lock.toml"), "w") do io
        TOML.print(io, raw_locked_book(); sorted=true)
    end
    open(joinpath(dir, "initialized.toml"), "w") do io
        TOML.print(io, initialized_book(); sorted=true)
    end
    open(depth, joinpath(dir, "depth.csv"), "w")
    open(rounding, joinpath(dir, "rounding.csv"), "w")
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 1 || error("Usage: probe_orders.jl NEW_DIR")
    main(only(ARGS))
end

end
