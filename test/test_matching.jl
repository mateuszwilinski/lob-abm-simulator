function matching_fixture()
    params = Dict{String, Any}("tick_size" => 0.5, "save_events" => false)
    simulation = Dict("current_time" => 1, "last_id" => 9)
    book = Book("ABC", params["tick_size"])
    agents = Dict{Int, Agent}(i => Trader(i, Dict{Int, LimitOrder}()) for i in 1:6)

    for order in (
        LimitOrder(11.0, 20, false, 1, 1, "ABC"),
        LimitOrder(11.0, 210, false, 2, 2, "ABC"),
        LimitOrder(11.0, 20, false, 3, 1, "ABC"),
        LimitOrder(10.0, 20, true, 4, 3, "ABC"),
        LimitOrder(10.0, 200, true, 5, 4, "ABC"),
        LimitOrder(10.0, 100, true, 6, 5, "ABC"),
    )
        place_order!(order.is_bid ? book.bids : book.asks, order)
        agents[order.agent].orders[order.id] = order
    end
    update_best_bid!(book)
    update_best_ask!(book)
    return book, agents, simulation, params
end

@testset "Limit order" begin
    book, agents, simulation, params = matching_fixture()
    pass_order!(book, LimitOrder(9.0, 400, false, 7, 2, "ABC"), agents, simulation, params)

    @test isnan(book.best_bid)
    @test book.best_ask == 9.0
    @test isempty(book.bids)
    @test length(book.asks) == 2
    @test [get_size(o) for o in book.asks[9.0]] == [80]
    @test [get_size(o) for o in book.asks[11.0]] == [20, 210, 20]
    @test length(agents[1].orders) == 2
    @test length(agents[2].orders) == 2
    for i in 3:6
        @test isempty(agents[i].orders)
    end
    for order in book.asks[11.0]
        @test order === agents[order.agent].orders[order.id]
    end
end

@testset "Market order" begin
    book, agents, simulation, params = matching_fixture()
    # Recreate the resting remainder independently of the limit order test.
    pass_order!(book, LimitOrder(9.0, 400, false, 7, 2, "ABC"), agents, simulation, params)
    order = MarketOrder(200, true, 8, 6, "ABC")
    matches = LOBABMSimulator.add_order!(book, order, simulation, params)
    LOBABMSimulator.remove_matched_orders!(matches, agents)

    @test isnan(book.best_bid)
    @test book.best_ask == 11.0
    @test isempty(book.bids)
    @test length(book.asks) == 1
    @test [get_size(o) for o in book.asks[11.0]] == [110, 20]
    @test length(agents[1].orders) == 1
    @test length(agents[2].orders) == 1
    for i in 3:6
        @test isempty(agents[i].orders)
    end
    for order in book.asks[11.0]
        @test order === agents[order.agent].orders[order.id]
    end
end
