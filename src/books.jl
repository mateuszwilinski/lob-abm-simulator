# Built-in strategies use Integer keys, while Trader also uses Int.
const OwnerOrders = Union{Dict{Int,LimitOrder}, Dict{Integer,LimitOrder}}

mutable struct Book{T <: Real}
    bids::Dict{T, OrderedSet{LimitOrder}}
    asks::Dict{T, OrderedSet{LimitOrder}}
    best_bid::T
    best_ask::T
    symbol::String
    tick_size::T
    registry::Union{Nothing,Dict{Int,Agent}}
    owners::Union{Nothing,Dict{Int,OwnerOrders}}
    const accepted_ids::Union{Nothing,Set{Int}}
    highest_id::Int
    # Raw constructors can alias an unrelated live quantity. Membership
    # by Ref identity stores neither order IDs nor a second owner record.
    live_sizes::Base.IdSet{Base.RefValue{Int}}
end

"""
    Book(symbol, tick_size; id_policy=:general)

Create an empty book. A zero tick leaves prices unrounded. The default policy
remembers every accepted ID, in any arrival order. Built-in simulations use
`:increasing`, which retains only the maximum and allows gaps. Each run needs
a fresh book and fresh agent order dictionaries.
"""
function Book(symbol::String, tick_size::Float64; id_policy=:general)
    id_policy === :general || id_policy === :increasing ||
        throw(ArgumentError("Unknown ID policy: $id_policy"))
    return Book(
        Dict{Float64, OrderedSet{LimitOrder}}(),
        Dict{Float64, OrderedSet{LimitOrder}}(),
        NaN, NaN, symbol, tick_size,
        nothing, nothing, id_policy === :general ? Set{Int}() : nothing, 0,
        Base.IdSet{Base.RefValue{Int}}(),
    )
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
