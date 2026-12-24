# From the repository root, run julia --project=. examples/network_traders.jl
using LOBABMSimulator
using DataStructures: PriorityQueue
using Random

"""Run four NetTraders on a ring and count the recorded executions."""
function main()
    Random.seed!(42)
    agents = Dict{Int, Agent}()
    for id in 1:4
        budget = Budget(500, 50_000.0)
        agents[id] = NetTrader(id, 2.0, 4.0, 12.0, 40.0, 1.0, 2, 0.5, budget)
    end

    # Each edge carries trading information in either direction with probability 0.25.
    for (i, j) in [(1, 2), (2, 3), (3, 4), (4, 1)]
        push!(agents[i].neighbors, (j, 0.25))
        push!(agents[j].neighbors, (i, 0.25))
    end

    # Traders use the fundamental price until there are quotes on both sides.
    book = Book("ABC", 0.01; id_policy=:increasing)
    end_time = 100
    params = Dict{String, Any}(
        "initial_time" => 1,
        "end_time" => end_time,
        "first_id" => 0,
        "fundamental_dynamics" => fill(100.0, end_time),
        "save_events" => true,
        "snapshots" => false,
    )
    result = run_simulation(agents, book, PriorityQueue(), params)
    events = result["events"]
    executions = count(event -> event.type == 4, events)
    println(length(events), " events including ", executions, " executions")
    return result
end

main()
