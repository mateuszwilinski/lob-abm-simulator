# From the repository root, run julia --project=. examples/network_traders.jl
using LOBABMSimulator

"""Run four NetTraders on a ring and count the recorded executions."""
function main()
    agents = Dict{Int, Agent}()
    for id in 1:4
        # Each NetTrader owns its entire endowment. Never reuse another trader's Budget.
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
        "seed" => 42,
        "initial_time" => 1,
        "end_time" => end_time,
        "first_id" => 0,
        "fundamental_dynamics" => fill(100.0, end_time),
        "save_events" => true,
        "snapshots" => false,
    )
    result = run_simulation(agents, book, EventCalendar(), params)
    # Open orders still belong to their owners. Include their exact reserves
    # when reconciling total wealth after the final passive credits arrive.
    balances = [account_state(book, id) for id in keys(agents)]
    @assert pending_credits(book) == 0
    @assert sum(a.free_cash + a.reserved_cash for a in balances) == 4 * 50_000
    @assert sum(a.free_shares + a.reserved_shares for a in balances) == 4 * 500
    events = result["events"]
    executions = count(event -> event.type == 4, events)
    println(length(events), " events including ", executions, " executions")
    return result
end

main()
