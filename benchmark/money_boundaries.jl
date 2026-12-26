# julia --project=. benchmark/money_boundaries.jl ABSOLUTE_D_GRAPH NEW_DIR
# Arithmetic diagnostics only. No account or opening order is changed in a simulation.
module MoneyBoundaries

using LOBABMSimulator
include("../experiments/Experiments.jl")
const L = LOBABMSimulator
const X = Experiments
const GRAPH = "d9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41"

row(io, fields...) = println(io, join(fields, ','))
check(key, actual, expected) = actual == expected || error("$key expected $expected, got $actual")

# The adjacent cash sample lies in [79, 1201], with no exponent in its shortest
# decimal spelling. Parse that spelling independently. Other fixtures use cents.
function adjacent_cash(x)
    a, b = split(string(x), '.')
    return parse(BigInt, a * b) // big(10)^length(b)
end

function boundaries(io, summary)
    row(io, "case,cents,demand,legacy_qty,legacy_left,qty,left")
    book = Book("ABC", 0.01)
    scratch = L.FundingScratch()
    # Stride coprime to 100 to cover fractional prices, plus the 90.09 fixture.
    sample = sort!([8000:101:12000; 9009])
    for mode in (:exact, :short, :previous, :next)
        trials = old_short = old_negative = 0
        prices = mode == :exact ? (8000:12000) : sample
        for p in prices, q in 1:10
            price = p / 100
            cents = p * q - (mode == :short)
            x = cents / 100
            cash = mode == :previous ? prevfloat(x) : mode == :next ? nextfloat(x) : x
            ref = mode in (:exact, :short) ? big(cents) // 100 : adjacent_cash(cash)
            unit = big(p) // 100
            expected = min(q, Int(fld(ref, unit)))
            key = (mode, p, q)

            budget = Budget(0, cash)
            old = L.available_budget(budget, true, book, q, price)
            if old > 0
                order = LimitOrder(book, price, old, true, 1, 1)
                L.update_budget!(budget, order, Dict[])
            end
            old_short += old < expected
            old_negative += budget.money < 0

            ctx = L.money_context(0.01, [cash])
            c, u = L.cash_amount(ctx, cash), L.unit_price(ctx, price)
            check(key, (L.money_value(c), L.money_value(u)), (ref, unit))
            actual = L.affordable_size(ctx, c, 0, true, q, book, price, scratch)
            check(key, (actual, L.fundable(c, u, q)), (expected, expected))
            left = L.money_value(L.money_sub(c, L.money_cost(u, actual)))
            check(key, left, ref - expected * unit)
            row(io, mode, p, q, old, budget.money, actual, left)
            trials += 1
        end
        row(summary, mode, trials, old_short, old_negative, "", "", "")
    end
end

# Exact binary arithmetic on a synthetic running balance. The signed quantities
# exercise both operations and do not resample or reassign the actual seed orders.
function continuous(io, summary, graph)
    cfg = X.resolve(:net, ["--net",graph,"--setting","budget"]).config
    check(:input, (cfg["tick_size"], cfg["init_volume"]), (0.0, 100))
    ctx = L.money_context(0.0, [1.0e6])
    balance, ref = L.cash_amount(ctx, 1.0e6), big(1_000_000) // 1
    row(io, "seed,id,owner,side,price,delta,encoded,cost,balance,wide_price,wide_cost,wide_balance")
    counts = zeros(Int, 3)
    for seed in 1:100
        cfg["seed"] = seed
        (; agents, book, edges) = X.setup(cfg)
        orders = sort!([o for s in (book.bids, book.asks) for level in values(s) for o in level],
                       by=o -> o.id)
        check(seed, (length(agents), edges, length(orders)), (1000, 4000, 100))
        for (i, o) in enumerate(orders)
            check((seed, i), (o.id, get_size(o), agents[o.agent].orders[i] === o), (i, 1, true))
            delta = (isodd(i) ? -1 : 1) * mod1(i + seed, 10)
            price = Rational{BigInt}(o.price)
            ref += delta * price
            u = L.unit_price(ctx, o.price)
            cost = L.money_cost(u, abs(delta))
            balance = delta > 0 ? L.money_add(balance, cost) : L.money_sub(balance, cost)
            values_now = map(L.money_value, (u, cost, balance))
            check((seed, i), values_now, (price, abs(delta) * price, ref))
            wide = map(L.iswide, (u, cost, balance))
            counts .+= wide
            row(io, seed, i, o.agent, o.is_bid ? "bid" : "ask", o.price, delta, values_now..., wide...)
        end
    end
    row(summary, "opening", 10000, "", "", counts...)
end

function exceptional(io, summary)
    row(io, "price,qty,encoded,cost,balance,wide_price,wide_cost,wide_balance")
    ctx = L.money_context(0.0, [1.0])
    one = L.cash_amount(ctx, 1.0)
    counts = zeros(Int, 3)
    cases = ((1e307, 20), (floatmax(Float64), 1), (nextfloat(0.0), 7),
             (floatmin(Float64), 2), (2.0^62, 2), (1e10, typemax(Int)))
    for (x, q) in cases
        u = L.unit_price(ctx, x)
        cost = L.money_cost(u, q)
        balance = L.money_add(one, cost)
        price = Rational{BigInt}(x)
        values_now = map(L.money_value, (u, cost, balance))
        check((x, q), values_now, (price, q * price, 1 + q * price))
        check((x, q), L.money_value(L.money_sub(balance, cost)), 1)
        check((x, q), L.fundable(cost, u, q), q)
        wide = map(L.iswide, (u, cost, balance))
        counts .+= wide
        x == 2.0^62 && check((x, q), wide, (false, true, true))
        row(io, x, q, values_now..., wide...)
    end
    row(summary, "exceptional", length(cases), "", "", counts...)
end

function main(graph, dir)
    isabspath(graph) && X.checksum(graph) == GRAPH || error("Expected the ordered D graph")
    mkdir(dir)
    open(joinpath(dir, "summary.csv"), "w") do out
        row(out, "case,trials,legacy_undersized,legacy_negative,wide_price,wide_cost,wide_balance")
        open(io -> boundaries(io, out), joinpath(dir, "cent.csv"), "w")
        open(io -> continuous(io, out, graph), joinpath(dir, "binary.csv"), "w")
        open(io -> exceptional(io, out), joinpath(dir, "exceptional.csv"), "w")
    end
    print(read(joinpath(dir, "summary.csv"), String))
end

if abspath(PROGRAM_FILE) == @__FILE__
    @time main(ARGS...)
end
end
