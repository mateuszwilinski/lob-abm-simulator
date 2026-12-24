
abstract type Order end

struct MarketOrder{T <: Integer} <: Order
    size::Base.RefValue{T}
    is_bid::Bool
    id::T
    agent::T
    symbol::String
end

function MarketOrder(
    size::T,
    is_bid::Bool,
    id::T,
    agent::T,
    symbol::String
    ) where {T <: Integer}
    if size < one(T)
        throw(ArgumentError("Order size must be at least 1"))
    end
    return MarketOrder(Ref(size), is_bid, id, agent, symbol)
end

struct LimitOrder{T <: Integer, F <: Real} <: Order
    price::F
    size::Base.RefValue{T}
    is_bid::Bool
    id::T
    agent::T
    symbol::String
end

function LimitOrder(
    price::F,
    size::T,
    is_bid::Bool,
    id::T,
    agent::T,
    symbol::String;
    tick_size::F = 0.0
    ) where {T <: Integer, F <: Real}
    if size < one(T)
        throw(ArgumentError("Order size must be at least 1"))
    end
    price = round_to_tick(price, tick_size)
    return LimitOrder(price, Ref(size), is_bid, id, agent, symbol)
end

"""
    get_size(o)

Return size of order "o".
"""
get_size(o::Order) = o.size[]

function check_tick(tick)
    isfinite(tick) && tick >= 0 || throw(ArgumentError("Tick must be finite and nonnegative, got $tick"))
end

grid_price(n, tick) = round(n * tick, sigdigits=15)

"""
    round_to_tick(price, tick)

Validate a proposed limit and return its exact Float64 book key. A zero tick
preserves the input. Otherwise round the floating quotient to nearest, ties
to even, then round the product to 15 significant digits on both sides.
"""
function round_to_tick(price::F, tick::F) where {F <: Real}
    check_tick(tick)
    isfinite(price) && price > 0 ||
        throw(ArgumentError("Limit price must be finite and positive, got $price"))
    iszero(tick) && return price
    n = round(price / tick)
    isfinite(n) || throw(ArgumentError("Nonfinite price/tick quotient for $price at tick $tick"))
    p = grid_price(n, tick)
    isfinite(p) && p > 0 ||
        throw(ArgumentError("Rounded price must be finite and positive, got $p for $price at tick $tick"))
    # Below 10^13 normal-sized ticks we have two spare significant digits.
    # At high indices and extreme scales, require distinct adjacent keys and
    # a round trip back to the same tick indices, without a price tolerance.
    if n >= 1e13 || p < floatmin(Float64) || p > floatmax(Float64) / 2
        lo, hi = grid_price(n - 1, tick), grid_price(n + 1, tick)
        lo < p < hi && isfinite(hi) && round(p / tick) == n &&
            round(lo / tick) == n - 1 && round(hi / tick) == n + 1 ||
            throw(ArgumentError("Insufficient price resolution for $price at tick $tick"))
    end
    return p
end

# Starting from a canonical positive-tick key, step in integer coordinates.
function grid_neighbor(price::Float64, tick::Float64, step::Int)
    n = round(price / tick)
    p = round_to_tick((n + step) * tick, tick)
    (step == -1 ? p < price : p > price) ||
        throw(ArgumentError("No distinct neighboring price for $price at tick $tick"))
    return p
end
