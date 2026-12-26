# julia --project=. benchmark/money_arithmetic.jl NEW_DIR [smoke]
module MoneyArithmetic

using LOBABMSimulator, Random, SHA
const L = LOBABMSimulator
const Cash = Union{L.DecimalCash,L.BinaryCash}

# Plain arithmetic controls on Float64 or arbitrary-width integer units.
plus(c, p) = c + p
minus(c, p) = c - p
cost(p, n) = p * n
capacity(c::Float64, p, n) = min(n, floor(Int, c / p))
capacity(c::BigInt, p, n) = Int(min(div(c, p), n))
plus(c::Cash, p) = L.money_add(c, p)
minus(c::Cash, p) = L.money_sub(c, p)
cost(p::Cash, n) = L.money_cost(p, n)
capacity(c::Cash, p, n) = L.fundable(c, p, n)

# Identical checks and memory layout for both fixed-width alternatives.
quotient(c, p, n) = Int(min(div(c.units, p.units), Int128(n)))
function bounded(c, p, n)
    amount, overflow = Base.mul_with_overflow(p.units, Int128(n))
    return !overflow && amount <= c.units ? n : quotient(c, p, n)
end

# Store the useful fast result inline, avoiding a forced escape of a boxed
# BinaryCash. Cross-check results against independent wide arithmetic.
units(x::Cash) = x.units
units(x) = x
add(c, p, n) = units(plus(c, p))
subtract(c, p, n) = units(minus(c, p))
multiply(c, p, n) = units(cost(p, n))
function mixed(c, p, n)
    q = capacity(c, p, n)
    debit = minus(c, p)
    reserved = cost(p, q - 1)
    free = minus(debit, reserved)
    return (q, units(free), units(plus(free, reserved)))
end

function run!(out, f::F) where F
    for i in eachindex(out)
        out[i] = f(i)
    end
end

function job(variant, n, f::F) where F
    expected = Vector{typeof(f(1))}(undef, n)
    run!(expected, f)
    checksum = bytes2hex(sha256(join(expected, '\n')))
    return (; variant, f, expected, out=similar(expected), checksum)
end

function sample(io, case, block, batch, j)
    (; variant, f, expected, out, checksum) = j
    t = @timed run!(out, f)
    isequal(out, expected) || error("Unstable result for $case $variant")
    println(io, join((case, variant, block, batch, length(out), t.time, t.bytes,
                      Base.gc_alloc_count(t.gcstats), t.gctime, t.compile_time, checksum), ','))
end

function measure(bench, case, jobs...)
    for block in 1:2, batch in 0:bench.reps
        for j in (isodd(block) == isodd(batch) ? jobs : reverse(jobs))
            sample(bench.raw, case, block, batch, j)
        end
    end
    flush(bench.raw)
end

function arithmetic(bench, name, op, cash, price, qty, index, money, unit, factor)
    # The BigInt control uses the same fixed scale as decimal money, or
    # universal 2^-1074 units for the continuous case.
    bigcash = [factor * c.units for c in money]
    bigprice = [factor * p.units for p in unit]
    make(label, f, c, p) = job(label, length(qty), i -> f(c[index[i]], p[i], qty[i]))
    exact = make("exact", op, money, unit)
    wide = make("wide", op, bigcash, bigprice)
    float = make("float", op, cash, price)
    if op === capacity
        div = make("division", quotient, money, unit)
        prod = make("product", bounded, money, unit)
        @assert exact.expected == wide.expected == float.expected == div.expected == prod.expected
        if first(money) isa L.BinaryCash
            promoted = make("promoted", op, L.widen_cash.(money), L.widen_cash.(unit))
            @assert exact.expected == promoted.expected
            measure(bench, name, exact, wide, float, div, prod, promoted)
        else
            measure(bench, name, exact, wide, float, div, prod)
        end
    else
        for (x, y) in zip(exact.expected, wide.expected)
            if op === mixed
                @assert (x[1], factor * x[2], factor * x[3]) == y
            else
                @assert factor * x == y
            end
        end
        measure(bench, name, exact, wide, float)
    end
end

function inspect(io, f, args...)
    sig = Tuple{map(typeof, args)...}
    ir, ret = only(code_typed(f, sig; optimize=false))
    println(io, f, " ", sig, " -> ", ret)
    for (name, T) in zip(ir.slotnames, ir.slottypes)
        isempty(String(name)) || isconcretetype(T) || println(io, "  ", name, " :: ", T)
    end
end

function conversions(bench, name, tick, ctx, cash, price, money, unit)
    holdings = [circshift(cash, k) for k in 1:8]
    context = job("exact", length(holdings), i -> L.money_context(tick, holdings[i]))
    balance = job("exact", length(cash), i -> units(L.cash_amount(ctx, cash[i])))
    quote_units = job("exact", length(price), i -> units(L.unit_price(ctx, price[i])))
    report = job("exact", length(unit), i -> L.money_float(unit[i]))
    @assert balance.expected == units.(money) && quote_units.expected == units.(unit)
    @assert report.expected == price
    measure(bench, name * "_context1000", context)
    measure(bench, name * "_cash", balance)
    measure(bench, name * "_price", quote_units)
    measure(bench, name * "_report", report)
    io = bench.inference
    c, p = first(money), first(unit)
    inspect(io, L.money_context, tick, cash)
    inspect(io, L.cash_amount, ctx, first(cash))
    inspect(io, L.unit_price, ctx, first(price))
    inspect(io, L.money_float, p)
    inspect(io, L.money_cost, p, 5)
    inspect(io, L.money_add, c, p)
    inspect(io, L.money_sub, c, p)
    inspect(io, L.fundable, c, p, 5)
end

function suite(bench, name, tick)
    rng = Xoshiro(17)
    price = L.round_to_tick.(90 .+ 20 .* rand(rng, bench.n), tick)
    qty = rand(rng, 4:10, bench.n)
    same = ones(Int, bench.n)
    cycle = mod1.(1:bench.n, 1000)
    factor = iszero(tick) ? big(1) << 1010 : big(1)
    for (level, base) in (("full", 500000), ("binding", 250))
        cash = [base + i / 100 for i in 1:1000]
        ctx = L.money_context(tick, cash)
        money = [L.cash_amount(ctx, x) for x in cash]
        unit = [L.unit_price(ctx, x) for x in price]
        @assert !any(L.iswide, money) && !any(L.iswide, unit)
        run(label, op, index) = arithmetic(bench, name * "_" * label, op, cash, price,
                                           qty, index, money, unit, factor)
        if level == "full"
            conversions(bench, name, tick, ctx, cash, price, money, unit)
            for n in (1000, 2000)
                balances = [L.cash_amount(ctx, cash[mod1(i, 1000)]) for i in 1:n]
                wide = [factor * c.units for c in balances]
                for (variant, records) in (("float", repeat(cash, n ÷ 1000)),
                                           ("exact", balances), ("wide", wide))
                    retained = Base.summarysize(records)
                    total = Base.summarysize((ctx, records))
                    println(bench.storage, join((name, variant, n, retained, total), ','))
                end
            end
            run("add", add, cycle)
            run("subtract", subtract, cycle)
            run("multiply", multiply, cycle)
        end
        run("capacity_" * level, capacity, cycle)
        run("mixed_" * level * "_one", mixed, same)
        run("mixed_" * level * "_1000", mixed, cycle)
    end
end

const NOTES = """
Numerical batches in one Julia process. Each block starts with batch 0 (warm-up).
Measured batches alternate variant order, starting forward in block 1 and
backward in block 2. GC remains enabled. All inputs are prepared outside
timing. Every result is stored in a reusable output array and checked against the
warm result. Checksum is SHA-256 of those results joined by LF without a final LF.
Exact arithmetic is also checked against arbitrary-width integer controls.

Decimal uses a 0.01 tick, binary uses tick zero. Xoshiro(17) prices uniform
in [90,110), quantized once for decimal. Requests range from 4 to 10 shares.
Full accounts hold 500000 + i/100 and binding accounts hold 250 + i/100,
i = 1..1000. Mixed reads account 1 repeatedly or cycles through all accounts.
Each operation starts from its original balance. Mixed caps demand, buys one,
reserves the rest at the same price and releases it. Both balances are consumed.
Add/subtract use a single price. Multiply uses the requested quantity.

Exact uses production primitives with fast results stored as Int128 units.
Wide uses plain BigInt in context units (decimal) or 2^-1074 (binary).
Promoted uses production binary affordability with both inputs already wide.
Float gives arithmetic costs only. Division and product compare Int128 quotient
first versus checked multiplication with a quotient fallback on the same valid
inputs. These two kernels isolate arithmetic, excluding public validity checks.
Context1000 counts whole context builds for 1000 endowments. Cash and price
count one conversion per input. Report converts each encoded price to Float64.

Storage records Base.summarysize of a vector of balances and of (context, vector),
counting shared objects once. Compare the 2000 and 1000 rows for incremental
storage. These estimates exclude scratch, transient allocations and allocator slack.
"""

function main(args)
    length(args) in (1, 2) && (length(args) == 1 || args[2] == "smoke") ||
        error("NEW_DIR [smoke]")
    smoke = length(args) == 2
    dir = mkdir(first(args))
    write(joinpath(dir, "notes.txt"), NOTES)
    open(joinpath(dir, "raw.csv"), "w") do raw
        println(raw, "case,variant,block,batch,calls,seconds,bytes,allocations,gc_s,compile_s,checksum")
        open(joinpath(dir, "storage.csv"), "w") do storage
            println(storage, "case,variant,records,bytes,with_context_bytes")
            open(joinpath(dir, "inference.txt"), "w") do inference
                bench = (; raw, storage, inference, n=smoke ? 1000 : 4000, reps=smoke ? 1 : 11)
                suite(bench, "decimal", 0.01)
                suite(bench, "binary", 0.0)
            end
        end
    end
end

end

if abspath(PROGRAM_FILE) == @__FILE__
    MoneyArithmetic.main(ARGS)
end
