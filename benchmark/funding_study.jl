# See FUNDING.md. These comparators are defined only for benchmark-owned types.
module FundingStudy

using LOBABMSimulator, Random, SHA, TOML
include("budget_study.jl")
const B = BudgetStudy
const L = LOBABMSimulator
const S = B.S
const X = S.X
const Q = Rational{BigInt}
const Lot = Tuple{Float64,Int}

# Share the real adapter's loop, dictionary lookup, scratch and stopping rules.
# Float is a cost control on canonical quotes. Checked also pays grid validation.
struct Control{Mode,C}
    ctx::C
    tick::Float64
end
control(mode,c,tick) = Control{mode,typeof(c)}(c,tick)
struct Amount{T}
    x::T
end
L.check_funds(c::Control, a::Amount, tick) = @assert c.tick == tick && a.x >= 0
function L.unit_price(::Control{:float}, p::Float64)
    @assert isfinite(p) && p > 0
    return Amount(p)
end
function L.unit_price(c::Control{:checked}, p::Float64)
    @assert L.round_to_tick(p,c.tick) == p
    return Amount(p)
end
bigunits(x::L.BinaryCash) = L.wide_units(x)
bigunits(x::L.DecimalCash) = BigInt(x.units)
L.unit_price(c::Control{:wide}, p::Float64) = Amount(bigunits(L.unit_price(c.ctx,p)))
L.money_cost(p::Amount, n) = Amount(p.x*n)
L.money_sub(c::Amount, cost::Amount) = Amount(c.x-cost.x)
function L.fundable(c::Amount{Float64}, p::Amount{Float64}, n)
    p.x*n <= c.x && return n
    return floor(Int,clamp(c.x/p.x,0,n))
end
function L.fundable(c::Amount{BigInt}, p::Amount{BigInt}, n)
    p.x*n <= c.x && return n
    return Int(min(c.x ÷ p.x,n))
end

struct Request
    cash::Float64
    shares::Int
    buy::Bool
    demand::Int
    limit::Union{Float64,Nothing}
    lots::Vector{Lot}        # only prices up to the requested quantity
    levels::Int              # all ask levels in the actual book
end
cashof(c::L.DecimalContext,r) = L.DecimalCash(Int128(B.cents(r.cash)),c.scale)
cashof(c::L.BinaryContext,r) = L.cash_amount(c,r.cash)
cashof(c::Control{:wide},r) = Amount(bigunits(cashof(c.ctx,r)))
cashof(c::Control,r) = Amount(c.tick==0 ? r.cash : B.cents(r.cash)/100)

# Prepare the same ordered lots for the arithmetic comparison. No book, input
# conversion or sorting in this kernel. Report work separately from size.
struct Prefix{T}
    cash::T
    limit::Union{Nothing,T}
    lots::Vector{Tuple{T,Int}}
    buy::Bool
    demand::Int
    shares::Int
end
function prepare(ctx,r)
    cash = cashof(ctx,r)
    lim = isnothing(r.limit) ? nothing : L.unit_price(ctx,r.limit)
    lots = Tuple{typeof(cash),Int}[(L.unit_price(ctx,p),q) for (p,q) in r.lots]
    Prefix(cash,lim,lots,r.buy,r.demand,r.shares)
end
function prefix(r::Prefix)
    r.buy || return min(r.demand,r.shares),0
    left, cash = r.demand,r.cash
    for (i,(p,qty)) in enumerate(r.lots)
        lot = min(left,qty)
        take = L.fundable(cash,p,lot)
        left -= take
        (take < lot || iszero(left)) && return r.demand-left,i
        cash = L.money_sub(cash,L.money_cost(p,take))
    end
    r.limit === nothing || (left -= L.fundable(cash,r.limit,left))
    return r.demand-left,length(r.lots)
end

# Independent pricing, with stable order at equal prices. Only D projects
# free cash to cents. Z uses the exact rational values of stored floats.
function oracle(r,decimal)
    r.buy || return min(r.demand,r.shares)
    exact(p) = decimal ? Int128(B.price_ct(p)) : Q(p)
    free = decimal ? Int128(B.cents(r.cash)) : Q(r.cash)
    limit = isnothing(r.limit) ? nothing : exact(r.limit)
    B.BudgetReference.buy_capacity(free,r.demand,limit,((exact(p),n) for (p,n) in r.lots))
end
function request(book,cash,shares,buy,demand,limit)
    lots = Lot[]
    if buy && !isnan(book.best_ask) && (limit===nothing || book.best_ask<=limit)
        left = demand
        for p in sort!(collect(keys(book.asks)))
            limit !== nothing && p>limit && break
            for order in book.asks[p]
                q = get_size(order)
                push!(lots,(p,q))
                left -= min(left,q)
                left == 0 && break
            end
            left == 0 && break
        end
    end
    Request(cash,shares,buy,demand,limit,lots,length(book.asks))
end

# Independent work counts from the ordered prefix. A sweep that has exhausted
# the first level scans all price keys once, including ineligible levels.
function work(r,qty,n)
    levels = 0
    last = NaN
    atbest = 0
    for i in 1:n
        price,size = r.lots[i]
        if price != last
            levels += 1
            last = price
        end
        levels==1 && (atbest += min(size,r.demand-atbest))
    end
    scan = n>0 && r.levels>1 && r.lots[1][1]!=r.limit && atbest<r.demand && qty>=atbest
    path = !r.buy ? "sale" : n==0 ? "rest" : scan ? "scan" : "best"
    (; path, lots=n, levels, scan, keys=scan ? r.levels : 0)
end

include("funding_capture.jl")
include("funding_trials.jl")

function main(case,dir,mode="full")
    @assert mode in ("full","smoke","audit","stress")
    mkdir(dir)
    if case=="synthetic"
        synthetic(dir,mode)
    else
        study(case,dir,mode)
    end
end
abspath(PROGRAM_FILE)==(@__FILE__) && main(ARGS...)
end
