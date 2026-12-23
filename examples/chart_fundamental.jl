using LOBABMSimulator
using DataStructures: PriorityQueue
using Random

include("setup.jl")

"""
    main()

Add chartists and two fundamentalists to a market with noise traders, makers and takers.
"""
function main()
    Random.seed!(1)

    # Command line parameters
    N = try parse(Int64, ARGS[1]) catch e 10 end  # agents per family, except fundamentalists
    end_time = try parse(Int64, ARGS[2]) catch e 50 end  # simulation length

    # Simulation parameters
    params = Dict()
    params["end_time"] = end_time
    params["initial_time"] = 1
    params["fundamental_price"] = 10.5
    params["snapshots"] = true
    params["save_events"] = true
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
    mt_size = 5
    chunk = 1

    ch_rate = 3.0
    coeff = 0.2
    horizon = 5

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
                            mt_size,
                            chunk,
                            0.0
                            )
    end
    for i in 1:N
        agents[3*N+i] = Chartist(
                            3*N+i,
                            ch_rate,
                            ch_rate,
                            coeff,
                            sigma,
                            horizon,
                            1,
                            0.0
                            )
    end
    for i in 1:2
        agents[4*N+i] = Fundamentalist(
                            4*N+i,
                            ch_rate,
                            ch_rate,
                            coeff,
                            sigma,
                            horizon,
                            1,
                            0.0
                            )
    end

    book = initial_book!(agents, params["tick_size"])
    params["first_id"] = 6

    # Run simulation
    messages = PriorityQueue()
    simulation_outcome = run_simulation(agents, book, messages, params)
    println(length(simulation_outcome["events"]), " events and ",
            length(simulation_outcome["snapshots"]), " book snapshots")
    println(simulation_outcome["mid_price"])
end

main()
