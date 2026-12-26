# Internal monetary values for read-only quotes. Live Budget still uses Float64.
struct DecimalContext
    tick::Float64
    step::Int128
    scale::Int128
end
struct BinaryContext end

struct DecimalCash
    units::Int128
    scale::Int128
    function DecimalCash(units::Int128, scale::Int128)
        units >= 0 && scale > 0 || throw(ArgumentError("Invalid cash or scale"))
        new(units, scale)
    end
end

# The ordinary path stores multiples of 2^-64. A promoted balance always
# stays in multiples of 2^-1074, even after cancellation to a small value.
struct BinaryCash
    units::Int128
    wide::Union{Nothing,BigInt}
    function BinaryCash(units::Int128)
        units >= 0 || throw(ArgumentError("Negative cash"))
        new(units, nothing)
    end
    function BinaryCash(wide::BigInt)
        wide >= 0 || throw(ArgumentError("Negative cash"))
        new(0, wide)
    end
end
iswide(::DecimalCash) = false
iswide(x::BinaryCash) = x.wide !== nothing
wide_units(x::BinaryCash) = iswide(x) ? x.wide::BigInt : BigInt(x.units) << 1010
widen_cash(x::BinaryCash) = iswide(x) ? x : BinaryCash(wide_units(x))

function check_cash(x)
    x isa Float64 && isfinite(x) && x >= 0 ||
        throw(ArgumentError("Cash must be a nonnegative finite Float64"))
end

# Configuration only. string(Float64) gives the shortest round-trip decimal,
# not the (unavailable) original spelling from a configuration file.
function decimal_parts(x)
    check_cash(x)
    iszero(x) && return (Int128(0), 0)
    parts = split(string(x), 'e')
    exponent = length(parts) == 1 ? 0 : parse(Int, parts[2])
    whole, fraction = split(parts[1], '.')
    coefficient = parse(Int128, whole * fraction)
    places = length(fraction) - exponent
    while coefficient % 10 == 0
        coefficient ÷= 10
        places -= 1
    end
    return coefficient, places
end

function decimal_factor(places)
    0 <= places <= 38 || throw(OverflowError("Unsupported decimal exponent $places"))
    return Int128(10)^places
end

function decimal_units((coefficient, places), scale)
    if places <= 0
        return Base.checked_mul(Base.checked_mul(coefficient, decimal_factor(-places)), scale)
    end
    factor = decimal_factor(places)
    scale >= factor || throw(ArgumentError("Cash precision exceeds monetary scale"))
    return Base.checked_mul(coefficient, scale ÷ factor)
end

"""
    money_context(tick, endowments)

Establish the run's accounting units from the Float64 tick and all starting
cash balances. Positive ticks require decimal units and all scaled values to
fit in Int128. Zero tick preserves exact stored binary values. No rounding
of endowments or implicit rescaling of existing accounts is permitted.
"""
function money_context(tick::Float64, endowments)
    check_tick(tick)
    if iszero(tick)
        foreach(check_cash, endowments)
        return BinaryContext()
    end
    step = decimal_parts(tick)
    amounts = map(decimal_parts, endowments)
    scale = decimal_factor(max(0, maximum(last, amounts; init=last(step))))
    foreach(x -> decimal_units(x, scale), amounts)
    return DecimalContext(tick, decimal_units(step, scale), scale)
end

cash_amount(c::DecimalContext, x) = DecimalCash(decimal_units(decimal_parts(x), c.scale), c.scale)

# A normal Float64 has a 53-bit significand. In units of 2^-64 its
# exponent is biased_exponent - 1011. Shift only when all bits fit.
function cash_amount(::BinaryContext, x)
    check_cash(x)
    iszero(x) && return BinaryCash(Int128(0))
    bits = reinterpret(UInt64, x)
    e = Int(bits >> 52)
    sig = (bits & 0x000fffffffffffff) | (e == 0 ? UInt64(0) : UInt64(1) << 52)
    shift = max(e, 1) - 1011
    if 0 <= shift <= 74
        return BinaryCash(Int128(sig) << shift)
    elseif shift < 0 && -shift <= trailing_zeros(sig)
        return BinaryCash(Int128(sig) >> -shift)
    end
    return BinaryCash(BigInt(sig) << (max(e, 1) - 1))
end

"""Encode an already canonical, positive book key. Never reprice a proposal."""
function unit_price(c::DecimalContext, price::Float64)
    round_to_tick(price, c.tick) == price || throw(ArgumentError("Off-grid price $price"))
    n = round(price / c.tick)
    1 <= n < 2.0^53 || throw(ArgumentError("Ambiguous tick coordinate"))
    return DecimalCash(Base.checked_mul(Int128(Int(n)), c.step), c.scale)
end
function unit_price(c::BinaryContext, price::Float64)
    price > 0 || throw(ArgumentError("Expected positive price"))
    return cash_amount(c, price)
end

function same_scale(x::DecimalCash, y::DecimalCash)
    x.scale == y.scale || throw(ArgumentError("Incompatible monetary scales"))
end
Base.:(==)(x::DecimalCash, y::DecimalCash) = x.scale == y.scale && x.units == y.units
Base.isless(x::DecimalCash, y::DecimalCash) = (same_scale(x, y); x.units < y.units)
Base.:(==)(x::BinaryCash, y::BinaryCash) = iswide(x) || iswide(y) ?
    wide_units(x) == wide_units(y) : x.units == y.units
Base.isless(x::BinaryCash, y::BinaryCash) = iswide(x) || iswide(y) ?
    wide_units(x) < wide_units(y) : x.units < y.units
Base.hash(x::BinaryCash, h::UInt) = hash(wide_units(x), h)

# These conversions are for verification and reporting only.
money_value(x::DecimalCash) = BigInt(x.units) // BigInt(x.scale)
money_value(x::BinaryCash) = wide_units(x) // (big(1) << 1074)
money_float(x::DecimalCash) = Float64(x.units // x.scale)
money_float(x::BinaryCash) = iswide(x) ? Float64(money_value(x)) : Float64(x.units) * 0x1p-64

function money_add(x::DecimalCash, y::DecimalCash)
    same_scale(x,y)
    return DecimalCash(Base.checked_add(x.units, y.units), x.scale)
end
function money_sub(x::DecimalCash, y::DecimalCash)
    same_scale(x,y)
    return DecimalCash(Base.checked_sub(x.units, y.units), x.scale)
end
function money_add(x::BinaryCash, y::BinaryCash)
    if !iswide(x) && !iswide(y)
        total, overflow = Base.add_with_overflow(x.units, y.units)
        overflow || return BinaryCash(total)
    end
    return BinaryCash(wide_units(x) + wide_units(y))
end
function money_sub(x::BinaryCash, y::BinaryCash)
    if !iswide(x) && !iswide(y)
        return BinaryCash(Base.checked_sub(x.units,y.units))
    end
    return BinaryCash(wide_units(x) - wide_units(y))
end

valid_quantity(q) = q isa Int && q >= 0 || throw(ArgumentError("Expected nonnegative Int quantity"))
function money_cost(p::DecimalCash, q)
    valid_quantity(q)
    p.units > 0 || throw(ArgumentError("Expected positive price"))
    return DecimalCash(Base.checked_mul(p.units, Int128(q)), p.scale)
end
function money_cost(p::BinaryCash, q)
    valid_quantity(q)
    (iswide(p) ? wide_units(p) > 0 : p.units > 0) || throw(ArgumentError("Expected positive price"))
    if !iswide(p)
        cost, overflow = Base.mul_with_overflow(p.units, Int128(q))
        overflow || return BinaryCash(cost)
    end
    return BinaryCash(wide_units(p) * q)
end

# Only divide at a binding constraint. An overflowing bounded cost exceeds
# every narrow balance. Cap the quotient in its original width before conversion.
function narrow_capacity(cash::Int128, price::Int128, cap::Int)
    price > 0 || throw(ArgumentError("Expected positive price"))
    cost, overflow = Base.mul_with_overflow(price, Int128(cap))
    !overflow && cost <= cash && return cap
    return Int(min(cash ÷ price, Int128(cap)))
end
function fundable(c::DecimalCash, p::DecimalCash, cap)
    same_scale(c,p)
    valid_quantity(cap)
    return narrow_capacity(c.units, p.units, cap)
end
function fundable(c::BinaryCash, p::BinaryCash, cap)
    valid_quantity(cap)
    if !iswide(c) && !iswide(p)
        return narrow_capacity(c.units,p.units,cap)
    end
    price = wide_units(p)
    price > 0 || throw(ArgumentError("Expected positive price"))
    return Int(min(wide_units(c) ÷ price, cap))
end
