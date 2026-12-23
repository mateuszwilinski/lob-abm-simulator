module NetABM
include("Experiments.jl")
main(args=ARGS) = Experiments.main(:net, args)
end

if abspath(PROGRAM_FILE) == @__FILE__
    NetABM.main()
end
