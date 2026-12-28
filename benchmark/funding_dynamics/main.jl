include("Dynamics.jl")

function launch(mode, root, staging, args...)
    if mode == "fixtures"
        Base.include(Dynamics,joinpath(@__DIR__,"tests.jl"))
        mkpath(joinpath(staging,mode))
        write(joinpath(staging,mode,"passed.txt"),"passed\n")
    elseif mode == "manifest"
        Dynamics.generate_manifest(joinpath(root,"design"),joinpath(staging,mode))
    elseif mode == "batch"
        for item in args
            path,id,identity,order = split(item,',')
            dest = joinpath(staging,path)
            @assert !ispath(dest) && order in ("ordinary","audit")
            trace = startswith(path,"runs/") ? joinpath(staging,"traces",id*".bin") : nothing
            isnothing(trace) || mkpath(dirname(trace))
            Dynamics.pair(root,id,dest,identity; reverse=order=="audit",trace)
            GC.gc()
        end
    else
        error("Use runner.py to generate a guarded job")
    end
end
launch(ARGS...)
