# Start from the package root. The Python launcher guards individual batches.
using TOML, SHA
VERSION == v"1.12.4" && Sys.WORD_SIZE == 64 && ENDIAN_BOM == 0x04030201 ||
    error("Use Julia 1.12.4 on a little-endian 64-bit platform")
Threads.nthreads() == 1 || error("Use one Julia thread")
if first(ARGS) == "design"
    include("../run.jl")
    dir = ARGS[2]
    mkdir(dir)
    spec = joinpath(@__DIR__, "study.toml")
    cp(spec, joinpath(dir, "study.toml"))
    # A previous pilot may already have frozen the ordered network.
    graph = if length(ARGS) == 3
        path = cp(ARGS[3],joinpath(dir,"network_D.csv"))
        (; path, hash=bytes2hex(open(sha256,path)))
    else
        DesktopBaseline.graph_input("D", dir)
    end
    @assert graph.hash == TOML.parsefile(spec)["graph_sha256"]
    cfg = DesktopBaseline.workload("D", "standard", "default", graph)
    cfg["net"] = basename(graph.path)
    cfg["network_sha256"] = graph.hash
    cfg["graph_seed"] = DesktopBaseline.GRAPH_SEED
    only(cfg["groups"])["funding"] = "individual"
    DesktopBaseline.Experiments.save_toml(joinpath(dir, "template.toml"), cfg)
    println("D graph verified ", graph.hash)
else
    include("OpeningStudy.jl")
    mode, dir, dest, seeds = ARGS
    OpeningStudy.batch(mode, dir, dest, parse.(Int, split(seeds, ',')))
end
