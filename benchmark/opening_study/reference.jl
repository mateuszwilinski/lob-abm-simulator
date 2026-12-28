# Independent oracle for the fixed, one-cent, unit-size, single-group design.
# These objects carry no production handles. IDs follow array indices.
struct Draw
    price::Float64
    sampled::Int
end
bid(d::Draw) = d.price < 100.0
nearest(d::Draw) = round(Int, d.price / 0.01)
bits(p) = reinterpret(UInt64, p)
digest(v) = bytes2hex(sha256(reinterpret(UInt8, v)))
function tail(rng)
    r = copy(rng)
    return digest([rand(r, UInt64) for _ in 1:12])
end
raw_hash(draws) = digest(NTuple{2,UInt64}[(bits(d.price), d.sampled) for d in draws])

function reference(keys_in_use, seed, volume)
    price, owner = (Xoshiro(UInt64[0x4c4f4241424d524e, 1, seed, 0, role]) for role in (15, 16))
    draws = [Draw(100.0 + 4.0 * randn(price), rand(owner, keys_in_use)) for _ in 1:volume]
    return (; draws, price_tail=tail(price), owner_tail=tail(owner))
end

function grid(draws)
    prices = nearest.(draws)
    bids = [prices[i] for i in eachindex(draws) if bid(draws[i])]
    asks = [prices[i] for i in eachindex(draws) if !bid(draws[i])]
    lo, hi = maximum(bids; init=0), minimum(asks; init=typemax(Int))
    @assert all(>(0), prices) && lo <= 10000 <= hi
    if lo == hi
        for i in eachindex(prices)
            prices[i] == 10000 && (prices[i] = bid(draws[i]) ? 9999 : 10001)
        end
    end
    return prices
end

function commitments(draws, prices, owners, n)
    cash, shares, lots = zeros(Int,n), zeros(Int,n), zeros(Int,n)
    for i in eachindex(draws, prices, owners)
        a = owners[i]
        lots[a] += 1
        if bid(draws[i])
            cash[a] += prices[i]
        else
            shares[a] += 1
        end
    end
    return (; cash, shares, lots)
end

function thresholds(c)
    cash = cld(maximum(c.cash), 10000)
    shares = maximum(c.shares)
    return (cash, shares, max(cash, shares))
end

# Protect originals before searching for compatible recipients. A rejected
# assignment returns its cause, never a partial set of tradeable orders.
function allocation(seed, draws, prices, n, B)
    owners = [d.sampled for d in draws]
    ranks = zeros(Int, length(draws))
    B === nothing && return (; owners, ranks, reason="")
    left = (fill(B * 10000, n), fill(B, n))
    for side in (1, 2)
        balances = left[side]
        cost(i) = side == 1 ? prices[i] : 1
        deferred = Int[]
        for i in eachindex(draws)
            bid(draws[i]) == (side == 1) || continue
            id = owners[i]
            if cost(i) <= balances[id]
                balances[id] -= cost(i)
            else
                push!(deferred, i)
            end
        end
        for i in sort!(deferred; by=i -> (-cost(i), i))
            candidates = shuffle!(Xoshiro(UInt64[0x4c4f424f50454e52, 1, seed, i]), collect(1:n))
            rank = findfirst(id -> balances[id] >= cost(i), candidates)
            if isnothing(rank)
                demand = sum((cost(j) for j in deferred if ranks[j] == 0); init=0)
                reason = demand > sum(balances) ? "aggregate" : "assignment"
                return (; owners=Int[], ranks=Int[], reason)
            end
            new = candidates[rank]
            balances[new] -= cost(i)
            owners[i], ranks[i] = new, rank
        end
    end
    return (; owners, ranks, reason="")
end

function differences(a, b)
    moved = findall(a .!= b)
    return (length(moved), length(union(a[moved], b[moved])))
end
