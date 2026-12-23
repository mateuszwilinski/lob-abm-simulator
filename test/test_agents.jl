@testset "Market taker splits a large order" begin
    Random.seed!(7)
    agent = MarketTaker(7, 3.4, 3, 0.0, 10, 2, 0.0)
    agents = Dict{Int, Agent}(agent.id => agent)
    book = Book("ABC", 0.5)
    params = Dict("save_events" => false)
    simulation = Dict("current_time" => 1, "last_id" => 9)
    msg = Dict{String, Any}("activation_time" => 1, "action" => "BIG_ORDER")

    messages = LOBABMSimulator.action!(agent, book, agents, params, simulation, msg)
    chunks = filter(m -> m["action"] == "MARKET_ORDER", messages)
    @test [m["activation_time"] for m in chunks] == [4, 7, 10, 13, 16]
    @test [m["chunk"] for m in chunks] == [2, 2, 2, 2, 2]
    @test sum(m["chunk"] for m in chunks) == agent.size
end
