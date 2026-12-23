using LOBABMSimulator
using ArgParse
using DataStructures: OrderedSet, PriorityQueue
using DelimitedFiles: writedlm
import Random

include("configs/agents.jl")
include("configs/net_abm_params.jl")

"""
    function parse_commandline()

Process command line arguments.
"""
function parse_commandline()
    s = ArgParseSettings()
    @add_arg_table s begin
        "--seed"
            help = "random seed"
            arg_type = Int
            default = 1
        "--experiment"
            help = "experiment"
            arg_type = Int
            default = 1
        "--tick_size"
            help = "price tick size"
            arg_type = Float64
            default = 0.0
        "--save_events", "-s"
            help = "save events?"
            action = :store_true
        "--snapshots", "-p"
            help = "save snapshots? (only with --save_events)"
            action = :store_true
        "--levels"
            help = "number of levels in the order book"
            arg_type = Int
            default = 5
        "--end_time", "-e"
            help = "simulation length"
            arg_type = Int
            default = 360000
        "--agents"
            help = "number of NetTrader agents"
            arg_type = Int
            default = 1000
        "--net"
            help = "network name in data/nets or absolute CSV path"
            arg_type = String
            default = "erdos_renyi_1000_4000_1"
        "--dir"
            help = "directory to save results"
            arg_type = String
            default = normpath(@__DIR__, "..", "results")
        "--setting"
            help = "agents parameters setting"
            arg_type = String
            default = "default"
    end
    return parse_args(s)
end

"""
    main()

Run the network trading experiment.
"""
function main()
    # Set simulation parameters
    args = parse_commandline()

    experiment = args["experiment"]
    seed = args["seed"]

    params = Dict()

    params["end_time"] = args["end_time"]
    params["snapshots"] = args["snapshots"]
    params["levels"] = args["levels"]
    params["save_events"] = args["save_events"]
    params["tick_size"] = args["tick_size"]
    if params["snapshots"] & !params["save_events"]
        throw(ArgumentError("Snapshots can be saved only with events."))
    end

    params["initial_time"] = 1  # Initial time cannot be zero or negative.
    params["fundamental_price"] = 100.0
    params["fundamental_dynamics"] = repeat([params["fundamental_price"]], params["end_time"])
    params["init_volume"] = 100
    params["init_book_sigma"] = 4.0

    # Initiate agents
    agents_counts = [args["agents"]]
    agents_names = collect(keys(agents_params[args["setting"]]))
    agents = initiate_agents(agents_params[args["setting"]], agents_counts, agents_names)
    network = args["net"]
    filename = endswith(network, ".csv") ? network : network * ".csv"
    agents_net = read_network(normpath(@__DIR__, "..", "data", "nets", filename))
    connect_agents!(agents, agents_net)

    # Initiate order book
    Random.seed!(seed)
    book = Book("ABC", params["tick_size"])
    fill_book!(book, agents, params)
    params["first_id"] = params["init_volume"] + 1

    # Run simulation
    messages = PriorityQueue()  # TODO: Add correct types
    simulation_outcome = run_simulation(agents, book, messages, params)
    
    # Save results
    directory = mkpath(args["dir"])
    mid_price = zeros(simulation_outcome["current_time"])
    for k in keys(simulation_outcome["mid_price"])
        mid_price[k] = simulation_outcome["mid_price"][k]
    end
    writedlm(joinpath(directory, "mid_net_$(seed)_$(experiment).csv"), mid_price, ";")
    if params["snapshots"]
        filename = joinpath(directory, "snapshots_net_$(seed)_$(experiment).csv")
        save_snapshots_to_csv(simulation_outcome["snapshots"], filename)
    end
    if params["save_events"]
        filename = joinpath(directory, "events_net_$(seed)_$(experiment).csv")
        save_events_to_csv(simulation_outcome["events"], filename)
    end
end

main()
