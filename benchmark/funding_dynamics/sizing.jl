# Independent cent-grid calculation for unit-demand prefixes. This reads the
# resting queues and stops at Q even if the applicant has no money.
struct Match
    id::Int
    owner::Int
    price::Int
    qty::Int
    left::Int
end

function capacity!(fills, book, funded, cash, shares, buy, Q, limit)
    empty!(fills)
    market = limit == 0
    side = buy ? book.asks : book.bids
    price = buy ? book.best_ask : book.best_bid
    xfree = x = 0
    while isfinite(price) && xfree < Q
        p = O.cents(price)
        if !market && (buy ? p > limit : p < limit)
            break
        end
        for live in side[price]
            o = live::LimitOrder{Int,Float64}
            lot = min(Q-xfree, get_size(o))
            @assert lot > 0 && o.is_bid != buy && o.price === price
            xfree += lot
            take = !funded ? lot : min(lot, buy ? cash ÷ p : shares)
            if take > 0
                push!(fills, Match(o.id,o.agent,p,take,get_size(o)-take))
                x += take
                if funded
                    buy ? (cash -= p*take) : (shares -= take)
                end
            end
            xfree == Q && break
        end
        (xfree == Q || (!market && p == limit)) && break
        # Find just the next strictly worse price. Never reorder the dictionary.
        next = buy ? Inf : -Inf
        for k in keys(side)
            if buy ? price < k < next : price > k > next
                next = k
            end
        end
        price = next
    end
    u = funded && buy && market ? xfree : Q
    a = if !funded
        Q
    elseif !buy
        min(Q, x + shares)
    elseif market
        x
    else
        # If a crossing unit cannot be afforded, the limit can't be cheaper.
        x + min(Q-x, cash ÷ limit)
    end
    @assert 0 <= x <= a <= u <= Q && x == min(a,xfree)
    return (; Q, U=u, A=a, X=x, L=market ? 0 : a-x, E=market ? a-x : 0, X_free=xfree)
end

function classify(z, buy)
    depth = z.Q - z.U
    finance = z.U - z.A
    cause = depth > 0 ? (finance > 0 ? :mixed : :depth_only) :
        finance == 0 ? :none : buy ? :cash_only : :inventory_only
    admission = z.A == 0 ? :suppressed : z.A == z.Q ? :full : :reduced
    @assert z.Q-z.A == depth+finance && z.A == z.X+z.L+z.E
    return admission, cause
end
