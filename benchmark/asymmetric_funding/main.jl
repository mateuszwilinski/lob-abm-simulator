module Asymmetric
using LOBABMSimulator, Random, SHA, TOML
include("../funding_dynamics/Dynamics.jl")
const D = Dynamics
const O = D.O
const L = D.L
const X = D.X
const row = D.row
const SPEC = TOML.parsefile(joinpath(@__DIR__,"study.toml"))
function table(file,records)
    open(file,"w") do io
        for (i,r) in enumerate(records)
            i==1 && row(io,keys(r)...)
            row(io,values(r)...)
        end
    end
end
include("start.jl")
# Specialize the IIa observer on the two-coordinate diagnostic ledger.
import .Dynamics: rest!, release!, handle_fill!, credit!, check_touched!
include("accounts.jl")
include("observe.jl")
include("measure.jl")

function launch(root,stage,ids...)
    d = D.verify_design(joinpath(root,"design"))
    @assert ACCOUNT_PERIOD==SPEC["period"]
    for id in ids
        println(id); flush(stdout)
        dest=joinpath(stage,id)
        mkpath(dest)
        seed,bc,bs,T,mode=split(id,'-')
        measure(d,dest,parse.(Int,(seed,bc,bs,T))...,String(mode))
        GC.gc()
    end
end
end

abspath(PROGRAM_FILE)==(@__FILE__) && Asymmetric.launch(ARGS...)
