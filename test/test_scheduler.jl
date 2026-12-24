# Distinct action names also make distinct dictionary keys at equal priorities.
struct ClockTrader <: Agent
    id::Int
    orders::Dict{Int,LimitOrder}
end

function LOBABMSimulator.initiate!(::ClockTrader, book, params)
    params["initiations"] += 1
    return Dict[]
end

activation(t, priority, name) = Dict{String,Any}(
    "activation_time"=>t, "activation_priority"=>priority, "recipient"=>1, "action"=>name)

function LOBABMSimulator.action!(agent::ClockTrader, book, agents, params, sim, msg)
    t, name = sim["current_time"], msg["action"]
    push!(params["trace"], (t, name, mid_price(book), sim["mid_price"][t]))
    if name in ("bid", "ask", "restore")
        id = LOBABMSimulator.next_order_id!(sim)
        price = name == "bid" ? 99.0 : name == "ask" ? 101.0 : 103.0
        order = LimitOrder(book, price, 1, name == "bid", id, agent.id)
        return pass_order!(book, order, agents, sim, params)
    elseif name == "remove"
        cancel_order!(agent.orders[2], book, agent, sim, params)
    end
    return Dict[]
end

function clock_fixture(start, stop, messages...)
    agents = Dict{Int,Agent}(1=>ClockTrader(1, Dict{Int,LimitOrder}()))
    book = Book("ABC", 0.01)
    queue = PriorityQueue()
    LOBABMSimulator.add_new_msgs!(queue, Dict[messages...])
    params = Dict{String,Any}("initial_time"=>start, "end_time"=>stop, "first_id"=>0,
                              "save_events"=>false, "initiations"=>0, "trace"=>Tuple[])
    return (; agents, book, messages=queue, params)
end

@testset "Scheduler before the horizon" begin
    s = clock_fixture(3, 10, activation(3, 2, "ask"), activation(3, 1, "bid"),
                      activation(3, 3, "read"), activation(5, 1, "remove"),
                      activation(7, 1, "restore"))
    result = Experiments.simulate(s)
    @test s.params["initiations"] == 1
    @test isequal(s.params["trace"], [(3, "bid", NaN, NaN), (3, "ask", NaN, NaN),
                  (3, "read", 100.0, NaN), (5, "remove", 100.0, NaN), (7, "restore", NaN, NaN)])
    @test isequal(result["mid_price"], [NaN, NaN, 100., 100., NaN, NaN, 101., 101., 101., 101.])
    @test isempty(s.messages)
    past = clock_fixture(3, 10, activation(2, 1, "past"))
    @test_throws "in the past" Experiments.simulate(past)
    @test isempty(past.params["trace"])
end
