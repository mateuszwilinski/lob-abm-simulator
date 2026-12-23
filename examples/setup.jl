using LOBABMSimulator

# Common starting state for the four examples that build on noise traders.
# Agent 1 owns all six resting orders, in the same order as on the book.
function initial_book!(agents, tick_size)
    book = Book("ABC", tick_size)
    for (id, volume) in enumerate((1, 2, 1, 1, 1, 2))
        is_bid = id > 3
        price = is_bid ? 10.0 : 11.0
        order = LimitOrder(price, volume, is_bid, id, 1, book.symbol; tick_size=tick_size)
        place_order!(is_bid ? book.bids : book.asks, order)
        agents[1].orders[id] = order
    end
    update_best_bid!(book)
    update_best_ask!(book)
    return book
end
