# model-rng-v1. These codes are part of the replay contract. The same role
# on different traders is separated by the actual trader ID.
const MODEL_RNG_VERSION = "model-rng-v1"
const ORDER_ROLES = (limit_clock=1, market_clock=2, limit_marks=4, market_marks=5)
const NOISE_ROLES = (; ORDER_ROLES..., cancel_clock=3, target=6)
_roles(::Agent) = NamedTuple()
_roles(::Union{Chartist,Fundamentalist}) = ORDER_ROLES
_roles(::NoiseTrader) = NOISE_ROLES
_roles(::NetTrader) = (; NOISE_ROLES..., contact=7, delay=8, follower_limit=9,
                         follower_market=10, legacy_priority=11)
_roles(::MarketMaker) = (maker_clock=12,)
_roles(::MarketTaker) = (parent_clock=13, plan=14)
const BOOK_ROLES = (price=15, owner=16)

function model_rng(seed, id, role)
    seed isa Int && seed >= 0 || throw(ArgumentError("seed must be a nonnegative Int"))
    role isa Int && 1 <= role <= 16 || throw(ArgumentError("Invalid model RNG role"))
    id isa Int && (role in BOOK_ROLES ? id == 0 : id > 0) ||
        throw(ArgumentError("Expected a positive trader ID or zero for book streams"))
    return Xoshiro(UInt64[0x4c4f4241424d524e, 1, seed, reinterpret(UInt64, id), role])
end

book_streams(seed) = map(role -> model_rng(seed, 0, role), BOOK_ROLES)
agent_streams(seed, a) = map(role -> model_rng(seed, a.id, role), _roles(a))

function model_streams(seed, agents)
    seed isa Int && seed >= 0 || throw(ArgumentError("seed must be a nonnegative Int"))
    # Heterogeneous at the dispatch boundary. Each handler receives a concrete
    # named tuple, with no role lookup or generator construction inside a draw.
    return Dict{Int,NamedTuple}(id => agent_streams(seed, a) for (id, a) in agents)
end

# Compatibility for standalone strategy helpers only. The simulation always
# supplies the run's explicit streams, including for a legacy queue.
standalone_streams(a) = map(_ -> default_rng(), _roles(a))

# Existing custom agents retain their original extension points.
initiate!(a::Agent, book, params, ::NamedTuple) = initiate!(a, book, params)
action!(a::Agent, book, agents, params, sim, msg, ::NamedTuple, inputs) =
    action!(a, book, agents, params, sim, msg)

# The private callback sees exogenous marks, even when no order is submitted.
@inline function observe_attempt(inputs, a, msg, renewal, marks)
    inputs === nothing && return
    inputs(:attempt, a.id, msg["action"], msg["activation_time"], renewal["activation_time"], marks)
end
