# Run from the repository root. No package or experiment changes are needed.
include("../test/matching/checks.jl")

function check_matching(args)
    length(args) in (1, 3) || error("Usage: check_matching.jl NEW_DIR [SEEDS COMMANDS]")
    out = abspath(args[1])
    seeds, n = length(args) == 1 ? (100, 1000) : parse.(Int, args[2:3])
    min(seeds, n) > 0 || error("Expected positive counts")
    mkpath(dirname(out))
    mkdir(out)
    open(joinpath(out, "coverage.csv"), "w") do io
        for seed in 1:seeds
            row = MatchingChecks.run_seed(seed, n; dir=out)
            seed == 1 && println(io, join(keys(row), ','))
            println(io, join(values(row), ','))
            flush(io)
        end
    end
    println("Passed $seeds seeds × $n commands, including all recording modes on seeds 1–$(min(3,seeds))")
end

if abspath(PROGRAM_FILE) == @__FILE__
    check_matching(ARGS)
end
