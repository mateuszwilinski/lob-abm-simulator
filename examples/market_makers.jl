using LOBABMSimulator
using DataStructures: PriorityQueue
using Random

include("setup.jl")

"""
    main()

Add market makers to a market with noise traders.
"""
function main()
    Random.seed!(1)

    # Command line parameters
    N = try parse(Int64, ARGS[1]) catch e 10 end  # agents per family
    end_time = try parse(Int64, ARGS[2]) catch e 20 end  # simulation length

    # Simulation parameters
    params = Dict()
    params["end_time"] = end_time
    params["initial_time"] = 1
    params["fundamental_price"] = 10.0
    params["snapshots"] = false
    params["save_events"] = false
    params["levels"] = 5
    params["tick_size"] = 0.0
    params["fundamental_dynamics"] = fill(params["fundamental_price"], end_time)

    # Build agents
    limit_rate = 0.6
    market_rate = 4.0
    cancel_rate = 8.0
    rate = 2.0
    sigma = 0.2
    K = 4
    q = 0.5
    agents = Dict{Int64, Agent}()
    for i in 1:N
        agents[i] = NoiseTrader(
                            i,
                            limit_rate,
                            market_rate,
                            cancel_rate,
                            sigma,
                            1,
                            0.0
                            )
    end
    for i in 1:N
        agents[N+i] = MarketMaker(
                            N+i,
                            rate,
                            K,
                            q,
                            1
                            )
    end

    book = initial_book!(agents, params["tick_size"])
    params["first_id"] = 6

    # Run simulation
    messages = PriorityQueue()
    simulation_outcome = run_simulation(agents, book, messages, params)
    println(simulation_outcome)
end

main()
