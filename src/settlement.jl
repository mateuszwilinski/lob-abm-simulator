# Build and validate an unpublished ledger. Binding to the actual Budget
# objects happens only after the entire setup or first request is valid.
function prepare_ledger(book, agents)
    any(a -> declared_budget(a) !== nothing, values(agents)) || return nothing
    budgets = IdDict{Budget{Int,Float64},Int}()
    for (id, a) in agents
        b = declared_budget(a)
        b === nothing && continue
        b isa Budget{Int,Float64} || throw(ArgumentError("Expected Int shares and Float64 cash"))
        b.account === nothing || throw(ArgumentError("Budget already bound to another book"))
        valid_quantity(b.shares)
        haskey(budgets, b) && throw(ArgumentError("Budget shared by owners $(budgets[b]) and $id"))
        budgets[b] = id
    end
    # Equal endowments share only the conversion work, never the account.
    amounts = unique(b.money for b in keys(budgets))
    ctx = money_context(book.tick_size, amounts)
    return build_ledger(ctx, cash_amount(ctx, 0.0), agents, budgets, amounts)
end

function build_ledger(ctx, zero::M, agents, budgets, amounts) where M
    closed = length(budgets) == length(agents)
    encoded = Dict(x => cash_amount(ctx, x) for x in amounts)
    accounts = Dict{Int,Account{M}}()
    sizehint!(accounts, length(budgets))
    money, shares = zero, 0
    for (b, id) in budgets
        cash = encoded[b.money]
        accounts[id] = Account(cash, b.shares, zero, 0, zero, 0)
        # In a closed market all later per-owner totals, including pending
        # credits and every possible release, are bounded by these sums.
        if closed
            money = money_add(money, cash)
            shares = Base.checked_add(shares, b.shares)
        end
    end
    return Ledger(ctx, accounts, copy(agents), Dict{ClaimKey,PassiveCredit{M}}(),
                  FundingScratch(), closed, money, shares)
end

publish_accounts!(::Nothing) = nothing
function publish_accounts!(ledger::Ledger)
    for (id,account) in ledger.accounts
        setfield!(declared_budget(ledger.owners[id]), :account, account)
    end
end

# The registry is caller-owned. Remember the original owner independently,
# so replacing it, even with an agent sharing its order map, cannot redirect funds.
@inline function check_binding(l, agent, id)
    b = declared_budget(agent)
    if l === nothing
        b === nothing || throw(ArgumentError("Unregistered constrained owner $id"))
        return
    end
    get(l.owners, id, nothing) === agent || throw(ArgumentError("Changed owner for $id"))
    a = get(l.accounts, id, nothing)
    if b === nothing
        a === nothing || throw(ArgumentError("Unexpected account for $id"))
    else
        a !== nothing && b.account === a || throw(ArgumentError("Changed budget for $id"))
    end
end

"""Return exact free, reserved and pending assets by value, or nothing for an unrestricted owner."""
function account_state(book::Book, id::Int)
    l = book.ledger
    book.registry === nothing && return nothing
    agent = get(book.registry, id, nothing)
    check_binding(l, agent, id)
    l === nothing && return nothing
    a = get(l.accounts, id, nothing)
    a === nothing && return nothing
    return (; free_cash=money_value(a.free_cash), a.free_shares,
            reserved_cash=money_value(a.reserved_cash), a.reserved_shares,
            pending_cash=money_value(a.pending_cash), a.pending_shares)
end
"""Number of outstanding exchange-issued passive credits on this book."""
pending_credits(book::Book) = book.ledger === nothing ? 0 : length(book.ledger.pending)

# Only mixed books can import assets. Check cumulative incoming assets on
# the affected accounts before the first mutation. Transfers within one
# account conserve its totals, including its non-spendable pending credits.
function preflight_mixed(l::Ledger{C,M}, book, o, qty, active) where {C,M}
    buy = o.is_bid
    price = buy ? book.best_ask : book.best_bid
    side = buy ? book.asks : book.bids
    limit = o isa LimitOrder ? o.price : (buy ? Inf : -Inf)
    eligible(p) = buy ? p <= limit : p >= limit
    eligible(price) || return
    credits = nothing
    levels = nothing
    while eligible(price)
        for entry in checked_level(side, price)
            passive = entry::LimitOrder{Int,Float64}
            check_passive(book, passive, !buy, price)
            n = min(qty, get_size(passive))
            resting = get(l.accounts, passive.agent, nothing)
            buyer, seller = buy ? (active, resting) : (resting, active)
            if buyer !== seller
                # A finishing lot needs no accumulator unless earlier receipts exist.
                if credits === nothing && n < qty
                    credits = IdDict{Account{M},Tuple{M,Int}}()
                end
                if buyer !== nothing
                    cash, shares = credits === nothing ? wealth(buyer) : get!(() -> wealth(buyer), credits, buyer)
                    updated = Base.checked_add(shares, n)
                    credits === nothing || (credits[buyer] = (cash, updated))
                end
                if seller !== nothing
                    cash, shares = credits === nothing ? wealth(seller) : get!(() -> wealth(seller), credits, seller)
                    amount = money_cost(unit_price(l.context, price), n)
                    updated_cash = money_add(cash, amount)
                    credits === nothing || (credits[seller] = (updated_cash, shares))
                end
            end
            qty -= n
            qty == 0 && return
        end
        (price == limit || length(side) == 1) && return
        if levels === nothing
            levels = sort!([p for p in keys(side) if eligible(p)]; rev=buy)
            pop!(levels) # best already checked
        end
        isempty(levels) && return
        price = pop!(levels)
    end
end

function wealth(a::Account)
    return (money_add(money_add(a.free_cash, a.reserved_cash), a.pending_cash),
            Base.checked_add(Base.checked_add(a.free_shares, a.reserved_shares), a.pending_shares))
end

function funded_quantity(l::Ledger, book, order)
    active = get(l.accounts, order.agent, nothing)
    qty = get_size(order)
    if active !== nothing
        limit = order isa LimitOrder ? order.price : nothing
        qty = affordable_size(l.context, active.free_cash, active.free_shares,
                              order.is_bid, qty, book, limit, l.scratch)
    end
    qty > 0 && !l.closed && preflight_mixed(l, book, order, qty, active)
    return qty
end

# Reserve a live bid or ask, or release exactly the removed quantity.
function change_reserve!(l::Ledger, order::LimitOrder, qty, reserve::Bool)
    a = get(l.accounts, order.agent, nothing)
    a === nothing && return
    if order.is_bid
        amount = money_cost(unit_price(l.context, order.price), qty)
        a.free_cash = reserve ? money_sub(a.free_cash, amount) : money_add(a.free_cash, amount)
        a.reserved_cash = reserve ? money_add(a.reserved_cash, amount) : money_sub(a.reserved_cash, amount)
    else
        delta = reserve ? qty : -qty
        a.free_shares = Base.checked_sub(a.free_shares, delta)
        a.reserved_shares = Base.checked_add(a.reserved_shares, delta)
    end
    return
end

function post_fill!(l::Ledger, order, passive, qty, msg, time)
    active = get(l.accounts, order.agent, nothing)
    resting = get(l.accounts, passive.agent, nothing)
    active === nothing && resting === nothing && return
    cost = money_cost(unit_price(l.context, passive.price), qty)
    if active !== nothing
        if order.is_bid
            active.free_cash = money_sub(active.free_cash, cost)
            active.free_shares = Base.checked_add(active.free_shares, qty)
        else
            active.free_shares = Base.checked_sub(active.free_shares, qty)
            active.free_cash = money_add(active.free_cash, cost)
        end
    end
    if resting !== nothing
        if passive.is_bid
            resting.reserved_cash = money_sub(resting.reserved_cash, cost)
            resting.pending_shares = Base.checked_add(resting.pending_shares, qty)
        else
            resting.reserved_shares = Base.checked_sub(resting.reserved_shares, qty)
            resting.pending_cash = money_add(resting.pending_cash, cost)
        end
        l.pending[ClaimKey(msg)] = PassiveCredit(passive.agent, passive.id, get_size(passive),
                                       time, passive.is_bid, passive.price, qty, cost)
    end
    return
end

"""
    settle_update!(book, agent, msg)

Complete one genuine passive update returned by pass_order! outside the
scheduler. Pass the original dictionary once, in emission order. Unrestricted
notifications have no financial effect. In a simulation return the messages
to the scheduler instead. Never mutate an outstanding message.
"""
function settle_update!(book::Book, agent::Agent, msg::Dict)
    l = book.ledger
    if l === nothing
        declared_budget(agent) !== nothing && throw(ArgumentError("Unbound settlement account"))
        return nothing
    end
    settle_credit!(l, book, agent, msg)
end

function settle_credit!(l::Ledger, book, agent, msg)
    id = agent.id
    id isa Int || throw(ArgumentError("Expected registered Int owner ID"))
    get(book.registry, id, nothing) === agent || throw(ArgumentError("Wrong settlement owner"))
    check_binding(l, agent, id)
    key = ClaimKey(msg)
    c = get(l.pending, key, nothing)
    if c === nothing
        declared_budget(agent) !== nothing && throw(ArgumentError("Unknown or already settled credit"))
        return nothing
    end
    length(msg) == 10 && c.recipient === id && get(msg,"recipient",nothing) === id &&
        get(msg,"book",nothing) === book.symbol && get(msg,"action",nothing) === "UPDATE_ORDER" &&
        get(msg,"activation_time",nothing) === c.time && get(msg,"activation_priority",nothing) === 0 &&
        get(msg,"order_id",nothing) === c.order_id && get(msg,"order_size",nothing) === c.remainder &&
        get(msg,"is_bid",nothing) === c.bid && get(msg,"exec_price",nothing) === c.price &&
        get(msg,"exec_size",nothing) === c.size || throw(ArgumentError("Altered or misdirected credit"))
    a = l.accounts[id]
    if c.bid
        a.pending_shares = Base.checked_sub(a.pending_shares, c.size)
        a.free_shares = Base.checked_add(a.free_shares, c.size)
    else
        a.pending_cash = money_sub(a.pending_cash, c.amount)
        a.free_cash = money_add(a.free_cash, c.amount)
    end
    delete!(l.pending, key)
    return nothing
end
