using LOBABMSimulator
using DataStructures: PriorityQueue
using Random

include("setup.jl")

"""
    main()

Add market takers to a market with noise traders and market makers.
"""
function main()
    Random.seed!(1)

    # Command line parameters
    N = try parse(Int64, ARGS[1]) catch e 10 end  # agents per family
    end_time = try parse(Int64, ARGS[2]) catch e 50 end  # simulation length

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
    sigma = 0.2

    mm_rate = 3.0
    K = 4
    q = 0.5

    mt_rate = 5.0
    exit_time = 1
    size = 5
    chunk = 1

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
                            mm_rate,
                            K,
                            q,
                            1
                            )
    end
    for i in 1:N
        agents[2*N+i] = MarketTaker(
                            2*N+i,
                            mt_rate,
                            exit_time,
                            0.0,
                            size,
                            chunk,
                            0.0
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
