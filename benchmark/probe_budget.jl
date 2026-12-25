# Disposable diagnostics only. No injected overrides, production patches or model feedback.
module ProbeBudget
using LOBABMSimulator
const L = LOBABMSimulator
include(joinpath(@__DIR__, "..", "experiments", "Experiments.jl"))

function emit(io, row)
    position(io) == 0 && println(io, join(keys(row), ','))
    println(io, join(values(row), ','))
end

function fixture(; cash=1000.0, shares=10, size=2, price=100.0, tick=0.01)
    agents = Dict{Int,Agent}()
    for (id, budget, qty) in ((1, Budget(shares, cash), size), (2, Budget(10, 1000.0), 1))
        agents[id] = NetTrader(id, 1.0, 10.0, 10.0, 10.0, 0.0, qty, 0.0, budget)
    end
    params = Dict{String,Any}("save_events"=>true, "snapshots"=>false, "seed"=>17,
                              "fundamental_dynamics"=>[price])
    sim = Dict{String,Any}("current_time"=>1, "last_id"=>0, "events"=>Event[])
    streams = L.model_streams(17, agents)
    return (; agents, params, sim, streams, book=Book("ABC", tick))
end

# A follower supplies a deterministic side. Zero dispersions fix quantity and price.
function act(s, i, msg)
    L.action!(s.agents[i], s.book, s.agents, s.params, s.sim, msg, true, s.streams[i])
end
function request(s, i, name, bid=false)
    msg = Dict{String,Any}("recipient"=>i, "activation_time"=>1, "activation_priority"=>2,
                           "action"=>name, "info"=>3-i, "is_bid"=>bid)
    act(s, i, msg)
end

function identities(io)
    for setting in ("default","active","budget")
        cfg = Experiments.resolve(:net, ["--setting", setting]).config
        group = only(cfg["groups"])
        for method in ("preset","two_groups","individual")
            function build()
                method == "preset" && return Experiments.make_agents([group])
                pair = merge(group, Dict("count"=>2))
                method == "two_groups" && return Experiments.make_agents([pair, pair])
                return Dict{Int,Agent}(i=>NetTrader(i, 1.0, 10.0, 10.0, 10.0, 0.0, 1, 0.0,
                                      Budget(group["shares"], group["money"])) for i in 1:4)
            end
            agents, fresh = build(), build()
            budgets = Base.IdSet{Any}(a.budget for a in values(agents))
            overlap = count(a -> a.budget in budgets, values(fresh))
            before = agents[1].budget.money
            agents[1].budget.money -= 1.0  # Isolated alias probe, no trading.
            affected = count(a -> a.budget.money != before, values(agents))
            emit(io, (; setting, method, agents=length(agents), accounts=length(budgets),
                      money=before, shares=agents[1].budget.shares, affected, overlap))
        end
    end
end

function state(io, name, stage, s, desired; outcome="ok")
    a,b = s.agents[1].budget, s.agents[2].budget
    live = values(s.agents[1].orders)
    bids = sum((o.price*get_size(o) for o in live if o.is_bid); init=0.0)
    asks = sum((get_size(o) for o in live if !o.is_bid); init=0)
    events = s.sim["events"]
    emit(io, (; name, stage, outcome, cash1=a.money, shares1=a.shares, bids1=bids, asks1=asks,
              cash2=b.money, shares2=b.shares, intended_cash1=desired[1], intended_shares1=desired[2],
              intended_cash2=desired[3], intended_shares2=desired[4], events=length(events),
              last_type=isempty(events) ? -1 : last(events).type,
              remainder=isempty(events) ? -1 : last(events).size, highest_id=s.book.highest_id))
end

function calls(io)
    start = (1000,10,1000,10)
    for (name, bid) in (("seed_bid",true), ("seed_ask",false), ("adopt_ask",false))
        s = fixture()
        o = LimitOrder(s.book, 100.0, 2, bid, 1, 1)
        if name == "adopt_ask"
            place_order!(s.book.asks, o)
            s.agents[1].orders[1] = o
            adopt_book!(s.book, s.agents)
        else
            seed_order!(s.book, o, s.agents)
        end
        state(io, name, "opened", s, bid ? (800,10,1000,10) : (1000,8,1000,10))
        request(s, 1, "CANCEL_ORDER")
        state(io, name, "strategy_cancel", s, start)
    end

    s = fixture(; cash=0.0)
    pass_order!(s.book, LimitOrder(s.book, 100.0, 2, true, 1, 1), s.agents, s.sim, s.params)
    state(io, "direct_unfunded", "pass_bid", s, (0,10,1000,10))

    s = fixture()
    pass_order!(s.book, LimitOrder(s.book, 100.0, 2, true, 1, 1), s.agents, s.sim, s.params)
    state(io, "direct_funded", "pass_bid", s, (800,10,1000,10))

    s = fixture()
    a = s.agents[1]
    request(s, 1, "LIMIT_ORDER", true)
    o = only(values(a.orders))
    state(io, "reduction", "strategy_bid", s, (800,10,1000,10))
    modify_order!(o, 1, s.book, a, s.params, s.sim)
    state(io, "reduction", "direct_reduce", s, (900,10,1000,10))
    cancel_order!(o, s.book, a, s.sim, s.params)
    state(io, "reduction", "direct_cancel", s, start)

    for via in ("direct","strategy")
        s = fixture()
        request(s, 1, "LIMIT_ORDER", true)
        s.params["snapshots"] = true  # Missing depth. A bad recording setting must not refund a live bid.
        outcome = "ok"
        try
            if via == "strategy"
                request(s, 1, "CANCEL_ORDER")
            else
                cancel_order!(s.agents[1].orders[1], s.book, s.agents[1], s.sim, s.params)
            end
        catch err
            err isa ArgumentError || rethrow()
            outcome = string(nameof(typeof(err)))
        end
        state(io, "invalid_recording", via, s, (800,10,1000,10); outcome)
    end

    for via in ("strategy","direct_market","seed")
        s = fixture()
        if via == "seed"
            seed_order!(s.book, LimitOrder(s.book, 100.0, 2, false, 1, 1), s.agents)
            s.sim["last_id"] = 1
        else
            request(s, 1, "LIMIT_ORDER", false)
        end
        state(io, via, "opened_ask", s, (1000,8,1000,10))
        updates = via == "direct_market" ?
            pass_order!(s.book, MarketOrder(1, true, 2, 2, "ABC"), s.agents, s.sim, s.params) :
            request(s, 2, "MARKET_ORDER", true)
        credit = only(updates)
        state(io, via, "credit_pending", s, (1000,8,900,11))
        act(s, 1, credit)
        state(io, via, "settled", s, (1100,8,900,11))
        if via == "strategy"
            act(s, 1, credit)  # Deliberately replay one notification outside the scheduler.
            state(io, via, "duplicate_credit", s, (1100,8,900,11))
        end
    end
    for side in (true,false)
        s = fixture()
        request(s, 1, "MARKET_ORDER", side)
        state(io, "empty_market", side ? "buy" : "sell", s, start)
    end
end

# Exact shortest decimal and exact stored binary are different economic conventions.
function decimal(x)
    mantissa, exponent = split(string(x, "e0"), 'e')[1:2]
    whole, frac = split(mantissa, '.')
    return parse(BigInt, whole*frac) * (big(10)//1)^(parse(Int, exponent)-length(frac))
end
binary(x) = Rational{BigInt}(x)

# The price ladder is supplied by value. Compute the cost of the requested prefix
# plus any fundable resting remainder, without touching unrelated passive volume.
function capacity(exact, levels, cash, n, limit)
    balance = exact(cash)
    left = n
    for (p,q) in levels
        p > limit && break
        take = Int(min(left, q, floor(BigInt, balance / exact(p))))
        balance -= take * exact(p)
        left -= take
        (left == 0 || take < q) && break
    end
    if left > 0 && isfinite(limit)
        left -= Int(min(left, floor(BigInt, balance / exact(limit))))
    end
    return n-left
end
encode(levels) = join(("$(p)@$(q)" for (p,q) in levels), '|')

function buy(io, name, tick, cash, n, raw, asks=Tuple[]; history=0)
    market = isinf(raw)
    s = fixture(; cash, size=n, tick, price=market ? 100.0 : raw)
    limit = market ? Inf : LimitOrder(s.book, raw, n, true, 1, 1).price
    for (i,(p,q)) in enumerate(vcat([(1000.0+i,1) for i in 1:history], asks))
        seed_order!(s.book, LimitOrder(s.book, p, q, false, i, 2), s.agents)
    end
    for i in 1:history
        cancel_order!(s.agents[2].orders[i], s.book, s.agents[2], s.sim, s.params)
    end
    s.sim["last_id"] = s.book.highest_id
    empty!(s.sim["events"])
    actual = [(p,get_size(o)) for (p,orders) in s.book.asks for o in orders]
    ordered = sort(actual; by=first)
    outcome, permitted, submitted = "ok", missing, missing
    try
        permitted = L.available_budget(s.agents[1].budget, true, s.book, n, limit)
        request(s, 1, market ? "MARKET_ORDER" : "LIMIT_ORDER", true)
        submitted = sum((e.size for e in s.sim["events"]); init=0)
    catch e
        e isa InexactError || rethrow()
        outcome = string(nameof(typeof(e)))
    end
    debit = sum((e.size * binary(e.price) for e in s.sim["events"] if e.type != 0); init=0//big(1))
    free = s.agents[1].budget.money
    emit(io, (; name, tick, cash, requested=n, raw, limit, history, insertion=encode(asks),
              traversal=encode(actual), ordered=encode(ordered), permitted, submitted, outcome,
              feasible_decimal=capacity(decimal, ordered, cash, n, limit),
              feasible_binary=capacity(binary, ordered, cash, n, limit),
              traversal_decimal=capacity(decimal, actual, cash, n, limit),
              free, negative=free<0, abs_binary_residual=Float64(abs(binary(free)-binary(cash)+debit))))
end

function sizing(io)
    levels = [(100.0,1),(110.0,1)]
    for asks in (levels, reverse(levels)), h in (0,64), limit in (Inf,105.0)
        buy(io, "two_asks", 0.01, 100.0, 1, limit, asks; history=h)
    end
    buy(io, "improvement", 0.01, 205.0, 2, 105.0, levels)
    for cash in (prevfloat(450.45),450.45,nextfloat(450.45)), market in (true,false)
        buy(io, "boundary", 0.01, cash, 5, market ? Inf : 90.09, market ? [(90.09,5)] : Tuple[])
    end
    buy(io, "cash_remainder", 0.05, 100.08, 1, 100.05)
    buy(io, "rounded", 0.01, 1000.06, 10, 100.006)
    buy(io, "fine", 0.001, 450.455, 5, 90.091)
    buy(io, "continuous", 0.0, 0.30, 3, 0.10)
    for (cash,n) in ((100.0,1),(130.0,2))
        buy(io, "large_order", 0.01, cash, n, Inf, [(100.0,2^54)])
    end
    buy(io, "overflow", 0.0, 1.0e307, 1, Inf, [(1.0e307,20)])
end

function cycles(io)
    for partial in (false,true), (tick,p,cash) in ((0.01,90.09,1300.0),(0.001,90.091,1000.0))
        s = fixture(; cash, shares=0, size=5, price=p, tick)
        a,b = s.agents[1].budget, s.agents[2].budget
        max_residual, minimum_free = 0.0, cash
        for cycle in 1:100
            request(s, 1, "LIMIT_ORDER", true)
            minimum_free = min(minimum_free,a.money)
            if partial
                act(s, 1, only(request(s, 2, "MARKET_ORDER", false)))
            end
            request(s, 1, "CANCEL_ORDER")
            if partial
                request(s, 2, "LIMIT_ORDER", true)
                act(s, 2, only(request(s, 1, "MARKET_ORDER", false)))
            end
            max_residual = max(max_residual, abs(a.money-cash), abs(b.money-1000.0))
        end
        emit(io, (; tick, price=p, partial, cycles=100, cash, final_cash=a.money, shares=a.shares,
                  cash2=b.money, shares2=b.shares, max_residual, minimum_free,
                  events=length(s.sim["events"])))
    end
end

function main(args)
    length(args) == 1 || error("Usage: benchmark/probe_budget.jl NEW_DIR")
    mkdir(only(args))
    for f in (identities, calls, sizing, cycles)
        open(f, joinpath(only(args), "$(nameof(f)).csv"), "w")
    end
end
abspath(PROGRAM_FILE) == (@__FILE__) && main(ARGS)
end
