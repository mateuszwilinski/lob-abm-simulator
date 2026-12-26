using DataStructures: heapify!, heappop!, heappush!

function check_funds(ctx::DecimalContext, cash::DecimalCash, tick)
    ctx.tick == tick && ctx.scale == cash.scale ||
        throw(ArgumentError("Book tick or cash scale differs from context"))
end
check_funds(::BinaryContext, ::BinaryCash, tick) =
    iszero(tick) || throw(ArgumentError("Binary accounting requires tick zero"))
check_funds(ctx, cash, tick) = throw(ArgumentError("Incompatible cash or monetary context"))

# Read the cached best first. Only if the request exhausts that level
# build a scratch heap from the remaining eligible prices. Rebuild on every
# such sweep, even after a failure or when the caller switches books.
function deeper_prices(book, best, limit, left, scratch)
    prices = scratch === nothing ? Float64[] : empty!(scratch.prices)
    for p in keys(book.asks)
        p > best && (limit === nothing || p <= limit) || continue
        # Each live level contains at least one unit. No fill can reach
        # beyond the cheapest `left` levels. Evict the most expensive one.
        if length(prices) == left
            p < first(prices) || continue
            heappop!(prices, Base.Order.Reverse)
        end
        heappush!(prices, p, Base.Order.Reverse)
    end
    return heapify!(prices)
end

"""
    affordable_size(ctx, cash, shares, buy, demand, book, limit=nothing, scratch=nothing)

Quote the maximum funded quantity on a valid live book, without submitting.
Use exact free cash, native Int quantities, and either a canonical limit key
or nothing for a market order. Market buys need quoted depth. Sales require
inventory even for self-fills and may expire without bids. All offers are
priced before any prospective passive credit. This internal calculation
is shared by direct submissions and constrained strategies.
"""
function affordable_size(ctx, cash, shares, buy::Bool, demand, book::Book{Float64},
                         limit::Union{Nothing,Float64}=nothing,
                         scratch::Union{Nothing,FundingScratch}=nothing)
    check_funds(ctx,cash,book.tick_size)
    valid_quantity(shares)
    demand isa Int && demand > 0 || throw(ArgumentError("Expected positive Int demand"))
    quoted = limit === nothing ? nothing : unit_price(ctx,limit)
    buy || return min(shares,demand)
    left = demand
    price = book.best_ask
    # A fully funded limit covers every cheaper execution and any remainder.
    # Otherwise price improvement may still finance more than cash ÷ limit.
    if quoted !== nothing && price < limit && fundable(cash, quoted, demand) == demand
        return demand
    end
    prices = nothing
    while !isnan(price) && (limit === nothing || price <= limit)
        p = price == limit ? quoted : unit_price(ctx,price)
        for order in book.asks[price]
            lot = min(left,get_size(order::LimitOrder{Int,Float64}))
            take = fundable(cash,p,lot)
            left -= take
            (take < lot || left == 0) && return demand - left
            cash = money_sub(cash,money_cost(p,take))
        end
        (price == limit || length(book.asks) == 1) && break
        if prices === nothing
            prices = deeper_prices(book,price,limit,left,scratch)
        end
        isempty(prices) && break
        price = heappop!(prices)
    end
    if quoted !== nothing
        left -= fundable(cash,quoted,left)
    end
    return demand - left
end
