module Focus
using Test
include("common.jl")
const RULE=ARGS[1]
environment(RULE,ARGS[2])
include("ledger.jl")
include("ledger_tests.jl")
include("direction_tests.jl")
end
