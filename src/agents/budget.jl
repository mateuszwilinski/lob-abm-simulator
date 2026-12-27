# Each constrained owner has one exact account. Never project to floating
# point for a funding decision.
mutable struct Account{M}
    free_cash::M
    free_shares::Int
    reserved_cash::M
    reserved_shares::Int
    pending_cash::M
    pending_shares::Int
end

"""
    Budget(shares, money)

Starting endowment of an individually funded owner. A budget belongs to one owner on one book once bound.
The read-only properties `shares` and `money` report available inventory and
a Float64 projection of free cash. Use `account_state(book, id)` for exact
balances. Changing the endowment is supported only before binding.
"""
mutable struct Budget{T <: Integer, F <: Real}
    shares::T
    money::F
    account::Union{Nothing,Account{DecimalCash},Account{BinaryCash}}
    Budget(shares::T, money::F) where {T <: Integer,F <: Real} = new{T,F}(shares,money,nothing)
end

function Base.getproperty(b::Budget, key::Symbol)
    a = getfield(b, :account)
    if a !== nothing
        key === :money && return money_float(a.free_cash)
        key === :shares && return a.free_shares
    end
    return getfield(b, key)
end

function Base.setproperty!(b::Budget, key::Symbol, value)
    key in (:shares, :money) && b.account === nothing ||
        throw(ArgumentError("Only unbound budget endowments can be edited"))
    setfield!(b, key, convert(fieldtype(typeof(b),key), value))
end

# Store the immutable economic facts separately from the mutable notification.
# Use object identity even for identical fills, while storing credits inline
# in a typed dictionary. Never hash the notification's mutable contents.
struct ClaimKey
    message::Dict
end
Base.isequal(x::ClaimKey, y::ClaimKey) = x.message === y.message
Base.hash(k::ClaimKey, h::UInt) = hash(objectid(k.message), h)

struct PassiveCredit{M}
    recipient::Int
    order_id::Int
    remainder::Int
    time::Int
    bid::Bool
    price::Float64
    size::Int
    amount::M
end

struct FundingScratch
    prices::Vector{Float64}
    FundingScratch() = new(Float64[])
end

mutable struct Ledger{C,M}
    const context::C
    const accounts::Dict{Int,Account{M}}
    const owners::Dict{Int,Agent}
    const pending::Dict{ClaimKey,PassiveCredit{M}}
    const scratch::FundingScratch
    const closed::Bool
    const opening_cash::M
    const opening_shares::Int
end
const BookLedger = Union{Ledger{DecimalContext,DecimalCash},Ledger{BinaryContext,BinaryCash}}
