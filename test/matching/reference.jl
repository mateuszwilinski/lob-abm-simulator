# Test oracle. Prices are either raw Float64 or integer ticks. For the two
# positive grids one unit of currency contains exactly 100 or 4 ticks.
module ReferenceBook

struct Request
    kind::Symbol
    time::Int
    id::Int
    owner::Int
    bid::Bool
    price::Union{Int,Float64}
    qty::Int
end

mutable struct Resting
    order::Request
    left::Int
    arrival::Int
end

mutable struct Model
    scale::Int
    live::Vector{Resting}
    sequence::Int
end
Model(scale) = Model(scale, Resting[], 0)
price(m, c) = c.kind == :market ? NaN : (m.scale == 0 ? c.price : c.price / m.scale)

function best(m, c)
    chosen = nothing
    for r in m.live
        p = r.order
        p.bid == c.bid && continue
        if c.kind == :limit && (c.bid ? p.price > c.price : p.price < c.price)
            continue
        end
        if isnothing(chosen)
            chosen = r
        else
            previous = chosen.order.price
            better = c.bid ? p.price < previous : p.price > previous
            if better || (p.price == previous && r.arrival < chosen.arrival)
                chosen = r
            end
        end
    end
    return chosen
end

function depth(m)
    result = Dict{Tuple{Bool,Float64},Int}()
    for r in m.live
        key = (r.order.bid, price(m, r.order))
        result[key] = get(result, key, 0) + r.left
    end
    return result
end

# Ordered price/volume pairs, including padding. Never consult the real book.
function snapshot(m, n)
    volumes = depth(m)
    function side(bid)
        prices = sort!([p for (b, p) in keys(volumes) if b == bid]; rev=bid)
        [i <= length(prices) ? (prices[i], volumes[bid, prices[i]]) : (NaN, 0) for i in 1:n]
    end
    return (side(false), side(true))
end

function apply!(m, c; levels=0)
    m.sequence += 1
    fills = NamedTuple[]
    pictures = Tuple[]
    observe() = levels > 0 && push!(pictures, snapshot(m, levels))
    if c.kind in (:cancel, :reduce)
        i = findfirst(r -> r.order.id == c.id, m.live)
        r = m.live[i]
        @assert (r.order.owner, r.order.bid, r.order.price) == (c.owner, c.bid, c.price)
        if c.kind == :cancel
            remainder = r.left
            deleteat!(m.live, i)
        else
            @assert 0 < c.qty < r.left
            r.left = remainder = c.qty
            r.arrival = m.sequence
        end
    else
        @assert c.kind in (:limit, :market) && c.qty > 0
        @assert m.scale == 0 ? c.price isa Float64 : c.price isa Int
        remainder = c.qty
        while remainder > 0
            passive = best(m, c)
            isnothing(passive) && break
            p = passive.order
            qty = min(remainder, passive.left)
            remainder -= qty
            passive.left -= qty
            push!(fills, (; id=p.id, owner=p.owner, bid=p.bid, price=price(m, p),
                            qty, left=passive.left))
            passive.left == 0 && deleteat!(m.live, findfirst(==(passive), m.live))
            observe()
        end
        if c.kind == :limit && remainder > 0
            push!(m.live, Resting(c, remainder, m.sequence))
        end
    end
    observe()
    return (; fills, remainder, pictures)
end

end
