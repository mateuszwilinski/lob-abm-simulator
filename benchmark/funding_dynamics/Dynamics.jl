module Dynamics
using LOBABMSimulator, Random, SHA, TOML, Statistics
include("../opening_study/OpeningStudy.jl")
const O=OpeningStudy
const X=O.X
const L=LOBABMSimulator
row(io,args...) = println(io,join(args,','))
include("design.jl")
include("state.jl")
include("accounts.jl")
include("sizing.jl")
include("flows.jl")
include("observer.jl")
include("measure.jl")
end
