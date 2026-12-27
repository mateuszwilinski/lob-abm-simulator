# Dereference sizes and sort only price levels. Preserve FIFO within each level.
order_state(o) = (o.id, o.agent, o.symbol, o.price, o.is_bid, get_size(o))
side_state(side, rev) = [(p, order_state.(collect(side[p]))) for p in sort(collect(keys(side)); rev)]

function agent_state(a)
    fields = map(fieldnames(typeof(a))) do name
        value = getfield(a, name)
        name == :orders && return Dict(id => order_state(o) for (id, o) in value)
        name == :budget && value !== nothing && return (value.shares, value.money)
        return value
    end
    return (typeof(a), fields)
end

function final_state(state)
    book = state.book
    accounts = book.ledger === nothing ? nothing :
        Dict(id => account_state(book, id) for id in keys(book.ledger.accounts))
    credits = book.ledger === nothing ? nothing :
        sort!([(c.time, c.recipient, c.order_id, c.remainder, c.bid, c.price, c.size,
                LOBABMSimulator.money_value(c.amount)) for c in values(book.ledger.pending)])
    return (book.symbol, book.tick_size, book.best_bid, book.best_ask,
             side_state(book.bids, true), side_state(book.asks, false),
             Dict(id => agent_state(a) for (id, a) in state.agents), accounts, credits)
end
