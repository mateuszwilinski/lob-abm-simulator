module MatchingChecks

using LOBABMSimulator
using Random: Xoshiro, shuffle!
include("reference.jl")
using .ReferenceBook: Request, Model
const RefBook = ReferenceBook
include("../final_state.jl")

# A mode is -1 (off), 0 (events), or the snapshot depth. The accounting
# ledger observes actual messages, independently of the expected book.
mutable struct Account
    original::Int
    aggressive::Int
    passive::Int
    reduced::Int
    cancelled::Int
    expired::Int
end

function fixture(scale=0, mode=5; id_policy=:general)
    tick = scale == 0 ? 0.0 : 1 / scale
    book = Book("ABC", tick; id_policy)
    agents = Dict{Int,Agent}(i => Trader(i, Dict{Int,LimitOrder}()) for i in 1:6)
    sim = Dict{String,Any}("current_time"=>1, "events"=>Event[], "snapshots"=>Snapshot[])
    params = Dict{String,Any}("save_events"=>mode >= 0, "snapshots"=>mode > 0, "levels"=>mode)
    return (; model=Model(scale), book, agents, sim, params, accounts=Dict{Int,Account}())
end

function check(field, expected, actual)
    isequal(expected, actual) || error("$field: expected $(repr(expected)), got $(repr(actual))")
end

function queues(m)
    result = Dict{Tuple{Bool,Float64},Vector{NTuple{3,Int}}}()
    for r in sort(m.live; by=r -> r.arrival)
        c = r.order
        line = get!(result, (c.bid, RefBook.price(m, c)), NTuple{3,Int}[])
        push!(line, (c.id, c.owner, r.left))
    end
    return result
end

function audit(state)
    (; book, agents, model, accounts) = state
    book.registry === agents && length(book.owners) == length(agents) ||
        error("wrong registry")
    all(book.owners[id] === a.orders for (id, a) in agents) || error("detached owner map")
    check("highest accepted ID", maximum(keys(accounts); init=0), book.highest_id)
    isnothing(book.accepted_ids) || check("all accepted IDs", keys(accounts), book.accepted_ids)
    bid = isempty(book.bids) ? NaN : maximum(keys(book.bids))
    ask = isempty(book.asks) ? NaN : minimum(keys(book.asks))
    check("best quotes", (bid, ask), (book.best_bid, book.best_ask))
    check("empty sides", (isempty(book.bids), isempty(book.asks)),
          (isnan(book.best_bid), isnan(book.best_ask)))
    check("midpoint", (bid + ask) / 2, mid_price(book))
    isempty(book.bids) || isempty(book.asks) || bid < ask || error("locked or crossed")
    live = Dict{Int,LimitOrder}()
    actual = Dict{Tuple{Bool,Float64},Vector{NTuple{3,Int}}}()
    for (isbid, side) in ((true, book.bids), (false, book.asks)), (p, level) in side
        isempty(level) && error("empty level at $p")
        line = actual[isbid,p] = NTuple{3,Int}[]
        for o in level
            check("order location", (isbid, p, book.symbol), (o.is_bid, o.price, o.symbol))
            o isa LimitOrder && o.size[] > 0 || error("invalid resting order $(o.id)")
            isfinite(p) || error("nonfinite level")
            haskey(live, o.id) && error("duplicate live ID $(o.id)")
            live[o.id] = o
            entry = get(agents[o.agent].orders, o.id, nothing)
            entry === nothing && error("missing owner entry $(o.id)")
            entry.size === o.size && entry === o || error("detached owner entry $(o.id)")
            push!(line, (o.id, o.agent, o.size[]))
        end
    end
    for (owner, agent) in agents, (id, o) in agent.orders
        owner == agent.id == o.agent && id == o.id && get(live, id, nothing) === o ||
            error("surplus or wrong owner entry $owner/$id")
    end
    check("live size references", length(live), length(book.live_sizes))
    all(o.size in book.live_sizes for o in values(live)) || error("missing live size reference")
    check("FIFO by price", queues(model), actual)
    depth = market_depth(book)
    expected = RefBook.depth(model)
    check("depth shape", (length(expected), 2), size(depth))
    check("depth", expected, Dict((v < 0, p) => abs(v) for (p, v) in eachrow(depth)))
    for (id, a) in accounts
        left = haskey(live, id) ? live[id].size[] : 0
        check("quantity ledger $id", a.original,
              a.aggressive + a.passive + a.reduced + a.cancelled + a.expired + left)
    end
end

picture(s) = (collect(zip(s.ask_prices, s.ask_volumes)), collect(zip(s.bid_prices, s.bid_volumes)))
row(e) = (e.time, e.type, e.order_id, e.size, e.price, e.direction, e.agent_id, e.cross_order, e.cross_agent)
direction(bid) = bid ? -1 : 1

function observations(state, c, expected, msgs, start, firstpic)
    (; sim, params, model) = state
    n = length(expected.fills)
    check("UPDATE_ORDER count", n, length(msgs))
    recording = params["save_events"]
    check("event count", recording ? n+1 : 0, length(sim["events"]) - start)
    check("snapshot count", length(expected.pictures), length(sim["snapshots"]) - firstpic)
    for (i, f) in enumerate(expected.fills)
        update = Dict{String,Any}("recipient"=>f.owner, "book"=>"ABC", "activation_time"=>c.time,
            "activation_priority"=>0, "action"=>"UPDATE_ORDER", "order_id"=>f.id,
            "order_size"=>f.left, "is_bid"=>f.bid, "exec_size"=>f.qty, "exec_price"=>f.price)
        check("fill $i update", update, msgs[i])
        if recording
            check("fill $i event", (c.time, 4, f.id, f.qty, f.price, direction(f.bid), f.owner,
                                    c.id, c.owner), row(sim["events"][start+i]))
        end
    end
    if recording
        kind = c.kind == :market ? 0 : c.kind == :limit ? 1 : c.kind == :reduce ? 2 : 3
        check("request event", (c.time, kind, c.id, expected.remainder, RefBook.price(model, c),
              direction(c.bid), c.owner, -1, -1), row(last(sim["events"])))
    end
    for (i, image) in enumerate(expected.pictures)
        check("post-event snapshot $i", image, picture(sim["snapshots"][firstpic+i]))
    end
end

function step!(state, c)
    (; model, book, agents, sim, params, accounts) = state
    sim["current_time"] = c.time
    start, firstpic = length(sim["events"]), length(sim["snapshots"])
    expected = RefBook.apply!(model, c; levels=params["snapshots"] ? params["levels"] : 0)
    msgs = Dict[]
    if c.kind in (:cancel, :reduce)
        agent = agents[c.owner]
        o = agent.orders[c.id]
        before = o.size[]
        if c.kind == :cancel
            cancel_order!(o, book, agent, sim, params)
            accounts[c.id].cancelled += before
        else
            modify_order!(o, c.qty, book, agent, params, sim)
            accounts[c.id].reduced += before - c.qty
        end
    else
        p = RefBook.price(model, c)
        o = c.kind == :market ? MarketOrder(c.qty, c.bid, c.id, c.owner, "ABC") :
            LimitOrder(p, c.qty, c.bid, c.id, c.owner, "ABC"; tick_size=book.tick_size)
        c.kind == :limit && check("prequantised price", p, o.price)
        initial = o.size[]
        check("original size", c.qty, initial)
        haskey(accounts, c.id) && error("submission reused ID $(c.id)")
        msgs = pass_order!(book, o, agents, sim, params)
        filled = sum((msg["exec_size"] for msg in msgs); init=0)
        check("incoming quantity", initial, filled + o.size[])
        check("incoming remainder", expected.remainder, o.size[])
        expired = c.kind == :market ? o.size[] : 0
        accounts[c.id] = Account(initial, filled, 0, 0, 0, expired)
        for msg in msgs
            accounts[msg["order_id"]].passive += msg["exec_size"]
        end
    end
    observations(state, c, expected, msgs, start, firstpic)
    audit(state)
    return (; msgs, remainder=o.size[])
end

include("differential.jl")

end
