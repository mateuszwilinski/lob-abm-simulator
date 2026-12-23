# Configuration labels may include a parameter set number, e.g. "MarketMaker(2)".
const AGENT_TYPES = Dict(
    "NetTrader" => NetTrader,
    "NoiseTrader" => NoiseTrader,
    "MarketMaker" => MarketMaker,
    "MarketTaker" => MarketTaker,
    "Chartist" => Chartist,
    "Fundamentalist" => Fundamentalist,
)

"""Construct agents in configuration order, passing the original parameter tuples through."""
function initiate_agents(agents_params::Dict, agents_counts::Vector{Int64}, agents_names::Vector{String})
    agents = Dict{Int64, Agent}()
    first_i = 1
    for (j, name) in enumerate(agents_names)
        params = agents_params[name]
        constructor = AGENT_TYPES[first(split(name, '('))]
        for i in first_i:(first_i + agents_counts[j] - 1)
            agents[i] = constructor(i, params...)
        end
        first_i += agents_counts[j]
    end
    return agents
end
