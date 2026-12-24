# From the repository root, run julia --project=. examples/heterogeneous_traders.jl
using LOBABMSimulator
using DataStructures: PriorityQueue
using Random

"""Run five trading strategies and record three levels of the book per event."""
function main()
    Random.seed!(42)
    agents = Dict{Int, Agent}(
        1 => NoiseTrader(1, 2.0, 8.0, 20.0, 0.2, 2, 0.5),
        2 => MarketMaker(2, 5.0, 3, 0.25, 5),
        3 => MarketTaker(3, 10.0, 2, 0.0, 6, 2, 0.0),
        4 => Chartist(4, 5.0, 8.0, 0.5, 0.1, 5, 1, 0.0),
        5 => Fundamentalist(5, 5.0, 8.0, 0.5, 0.1, 5, 1, 0.0),
    )

    # The market maker posts the first quotes at the start of the simulation.
    book = Book("ABC", 0.01; id_policy=:increasing)
    end_time = 100
    params = Dict{String, Any}(
        "initial_time" => 1,
        "end_time" => end_time,
        "first_id" => 0,
        "fundamental_dynamics" => fill(100.0, end_time),
        "save_events" => true,
        "snapshots" => true,
        "levels" => 3,
    )
    result = run_simulation(agents, book, PriorityQueue(), params)
    events = result["events"]
    snapshots = result["snapshots"]
    println(length(events), " events and ", length(snapshots), " book snapshots")
    println("Final bid and ask prices at time ", last(events).time, " are ",
            last(snapshots).bid_prices, " and ", last(snapshots).ask_prices)
    return result
end

main()
