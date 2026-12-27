struct Trader{T <: Integer} <: Agent
    id::T
    orders::Dict{T, LimitOrder}
end

struct NoiseTrader{T <: Integer, F <: Real} <: Agent
    id::T
    orders::Dict{T, LimitOrder}
    limit_rate::F
    market_rate::F
    cancel_rate::F
    sigma::F
    size::T
    size_sigma::F
    budget::Union{Nothing,Budget{Int,F}}
end

include("agents/noise_trader.jl")

struct MarketMaker{T <: Integer, F <: Real} <: Agent
    id::T
    orders::Dict{T, LimitOrder}
    rate::F
    K::T
    q::F
    size::T
    budget::Union{Nothing,Budget{Int,F}}
end

include("agents/market_maker.jl")

struct MarketTaker{T <: Integer, F <: Real} <: Agent
    id::T
    orders::Dict{T, LimitOrder}
    rate::F
    exit_time::T
    time_sigma::F
    size::T
    chunk::T
    chunk_sigma::F
    budget::Union{Nothing,Budget{Int,F}}
end

include("agents/market_taker.jl")

struct Chartist{T <: Integer, F <: Real} <: Agent
    id::T
    orders::Dict{T, LimitOrder}
    limit_rate::F
    market_rate::F
    coeff::F
    sigma::F
    horizon::T
    size::T
    size_sigma::F
    budget::Union{Nothing,Budget{Int,F}}
end

include("agents/chartist.jl")

struct Fundamentalist{T <: Integer, F <: Real} <: Agent
    id::T
    orders::Dict{T, LimitOrder}
    limit_rate::F
    market_rate::F
    coeff::F
    sigma::F
    horizon::T
    size::T
    size_sigma::F
    budget::Union{Nothing,Budget{Int,F}}
end

include("agents/fundamentalist.jl")

struct NetTrader{T <: Integer, F <: Real} <: Agent
    id::T
    orders::Dict{T, LimitOrder}
    neighbors::Vector{Tuple}
    info_rate::F
    limit_rate::F
    market_rate::F
    cancel_rate::F
    sigma::F
    size::T
    size_sigma::F
    budget::Union{Nothing,Budget{Int,F}}
end

include("agents/net_trader.jl")

# Retain the former field constructors for callers supplying their order map.
for (A, n) in ((NoiseTrader,6), (MarketMaker,4), (MarketTaker,6),
               (Chartist,7), (Fundamentalist,7))
    @eval begin
        (::Type{$A})(id, orders::Dict, args::Vararg{Any,$n}) = $A(id, orders, args..., nothing)
        (::Type{$A{T,F}})(id, orders::Dict, args::Vararg{Any,$n}) where {T,F} =
            $A{T,F}(id, orders, args..., nothing)
    end
end

# Only the built-in strategies opt in. A custom field named budget is unrelated.
const SimpleStrategy = Union{NoiseTrader,Chartist,Fundamentalist,MarketMaker,MarketTaker}
@inline declared_budget(a) = a isa Union{SimpleStrategy,NetTrader} ? a.budget : nothing

# Temporary until the five handlers size their requests and settle passive fills.
@inline function check_scheduled(a)
    if a isa SimpleStrategy && a.budget !== nothing
        throw(ArgumentError("Funded $(nameof(typeof(a))) requires 1.4d-II for scheduled trading. " *
                            "Use setup and direct exchange operations only."))
    end
end
