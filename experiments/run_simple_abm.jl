module SimpleABM
include("Experiments.jl")
main(args=ARGS) = Experiments.main(:simple, args)
end

if abspath(PROGRAM_FILE) == @__FILE__
    SimpleABM.main()
end
