# Built-in strategies use Integer keys, while Trader also uses Int.
const OwnerOrders = Union{Dict{Int,LimitOrder}, Dict{Integer,LimitOrder}}

"""
    Book(symbol, tick_size; id_policy=:general)

Create an empty book with a fixed, finite, nonnegative tick. A zero tick
leaves prices unrounded. The default policy remembers every accepted ID in
any arrival order. Built-in simulations use `:increasing`, which retains
only the maximum and allows gaps. Each run needs
a fresh book and fresh agent order dictionaries.
"""
mutable struct Book{T <: Real}
    bids::Dict{T, OrderedSet{LimitOrder}}
    asks::Dict{T, OrderedSet{LimitOrder}}
    best_bid::T
    best_ask::T
    symbol::String
    const tick_size::T
    seeding::Bool
    registry::Union{Nothing,Dict{Int,Agent}}
    owners::Union{Nothing,Dict{Int,OwnerOrders}}
    const accepted_ids::Union{Nothing,Set{Int}}
    highest_id::Int
    # Raw constructors can alias an unrelated live quantity. Membership
    # by Ref identity stores neither order IDs nor a second owner record.
    live_sizes::Base.IdSet{Base.RefValue{Int}}
    ledger::Union{Nothing,BookLedger}

    function Book(symbol::String, tick_size::Float64; id_policy=:general)
        check_tick(tick_size)
        id_policy === :general || id_policy === :increasing ||
            throw(ArgumentError("Unknown ID policy: $id_policy"))
        return new{Float64}(
            Dict{Float64, OrderedSet{LimitOrder}}(),
            Dict{Float64, OrderedSet{LimitOrder}}(),
            NaN, NaN, symbol, tick_size, true,
            nothing, nothing, id_policy === :general ? Set{Int}() : nothing, 0,
            Base.IdSet{Base.RefValue{Int}}(), nothing,
        )
    end
end

function proposal_price(book, raw, owner, context)
    try
        return round_to_tick(raw, book.tick_size)
    catch err
        err isa ArgumentError && context !== nothing || rethrow()
        sim, params = context
        seed = get(params, "seed", "unknown")
        time = sim["current_time"]
        throw(ArgumentError("$(err.msg) (seed=$seed, time=$time, owner=$owner, raw=$raw, tick=$(book.tick_size))"))
    end
end

"""
    LimitOrder(book, raw_price, size, is_bid, id, owner)

Use the book symbol and tick to construct a limit order from a proposal.
Submission validates the stored price exactly and never reprices the order.
"""
function LimitOrder(book::Book, raw::Float64, size::Int, bid::Bool, id::Int, owner::Int;
                    context=nothing)
    price = proposal_price(book, raw, owner, context)
    return LimitOrder(price, size, bid, id, owner, book.symbol)
end

"""
    update_best_ask!(book)

Updates the "best_ask" field in the book according
to the current state.
"""
function update_best_ask!(book::Book)
    if isempty(keys(book.asks))
        book.best_ask = NaN
    else
        book.best_ask = minimum(keys(book.asks))
    end
end

"""
    update_best_bid!(book)

Updates the "best_bid" field in the book according
to the current state.
"""
function update_best_bid!(book::Book)
    if isempty(keys(book.bids))
        book.best_bid = NaN
    else
        book.best_bid = maximum(keys(book.bids))
    end
end
