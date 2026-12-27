# julia --project=. examples/direct_settlement.jl
using LOBABMSimulator

function main()
    book = Book("ABC", 0.01)
    agents = Dict{Int,Agent}()
    for (id, budget) in enumerate((Budget(1, 0.0), Budget(0, 205.0)))
        agents[id] = NetTrader(id, 2.0, 4.0, 12.0, 40.0, 1.0, 2, 0.5, budget)
    end
    sim = Dict("current_time" => 1)
    params = Dict("save_events" => false)
    ask = LimitOrder(book, 100.0, 1, false, 1, 1)
    bid = LimitOrder(book, 105.0, 2, true, 2, 2)
    # The opening ask reserves the seller's only share.
    seed_order!(book, ask, agents)
    seller = account_state(book, 1)
    @assert seller.free_shares == 0 && seller.reserved_shares == 1
    @assert account_state(book, 2).free_cash == 205
    @assert pending_credits(book) == 0
    replies = pass_order!(book, bid, agents, sim, params)

    # One unit executes at 100. The other rests with 105 reserved.
    @assert pending_credits(book) == 1
    @assert account_state(book, 1).reserved_shares == 0
    @assert account_state(book, 1).pending_cash == 100
    @assert account_state(book, 2).free_cash == 0
    @assert account_state(book, 2).reserved_cash == 105
    for msg in replies
        settle_update!(book, agents[msg["recipient"]], msg)
    end
    cancel_order!(bid, book, agents[2], sim, params)
    @assert pending_credits(book) == 0
    @assert account_state(book, 1).free_cash == 100
    @assert account_state(book, 2).free_cash == 105
    @assert account_state(book, 2).free_shares == 1
    println("Seller ", account_state(book, 1))
    println("Buyer  ", account_state(book, 2))
end

main()
