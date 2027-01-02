using Test
using Random
using DataStructures: PriorityQueue
using LOBABMSimulator
using TOML, SHA

# Both drivers can coexist without parsing ARGS or launching a simulation.
include("../experiments/run_simple_abm.jl")
include("../experiments/run_net_abm.jl")
using .SimpleABM: Experiments

@testset verbose = true "LOBABMSimulator" begin
    include("test_matching.jl")
    include("test_rejections.jl")
    include("test_identity.jl")
    include("test_prices.jl")
    include("test_agents.jl")
    include("test_integration.jl")
    include("test_experiments.jl")
    include("test_replay.jl")
    include("test_group_config.jl")
    include("test_classification.jl")
    include("test_reproducibility.jl")
    include("test_diagnostics.jl")
    include("test_model_rng.jl")
    include("test_attempt_marks.jl")
    include("test_scheduler.jl")
    include("scheduler_reference.jl")
    include("test_calendar.jl")
    include("test_scheduler_trading.jl")
    include("test_propagation.jl")
    include("test_order_streams.jl")
    include("test_matching_strategies.jl")
    include("test_self_trading.jl")
    include("accounting/reference.jl")
    include("accounting/fixtures.jl")
    include("accounting/production.jl")
    include("accounting/exact_funding.jl")
    include("accounting/settlement.jl")
    include("accounting/opening.jl")
    include("accounting/group_exchange.jl")
    include("accounting/scheduled.jl")
    include("accounting/scheduled_runs.jl")
end
