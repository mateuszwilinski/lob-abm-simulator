using Test
using Random
using DataStructures: PriorityQueue
using LOBABMSimulator

@testset verbose = true "LOBABMSimulator" begin
    include("test_matching.jl")
    include("test_agents.jl")
    include("test_integration.jl")
end
