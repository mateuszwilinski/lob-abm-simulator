# Resolve the supplementary arm without changing OpeningStudy's six-regime contract.
const PILOT_SPEC = TOML.parsefile(joinpath(@__DIR__, "pilot.toml"))
const PILOT_B = Dict(g["name"] => get(g, "B", nothing) for g in PILOT_SPEC["regimes"])

function verify_design(dir)
    @assert VERSION == v"1.12.4" && Sys.WORD_SIZE == 64 && ENDIAN_BOM == 0x04030201
    @assert Threads.nthreads() == 1 && get(ENV, "OPENBLAS_NUM_THREADS", "") == "1"
    @assert PILOT_SPEC["donor"] == "extreme" && PILOT_B == merge(Dict(O.ARMS), Dict("five"=>5))
    for (file, expected) in PILOT_SPEC["inputs"]
        X.checksum(joinpath(dir,file)) == expected || error("D design mismatch in $file")
    end
    d = O.design(dir)
    @assert d.cfg["symbol"] == "ABC" && d.cfg["levels"] === 5
    return d
end

function content_digest()
    root = normpath(@__DIR__, "../..")
    names = ["Project.toml", "Manifest.toml"]
    for folder in ("src", "experiments", "benchmark")
        for (dir, _, files) in walkdir(joinpath(root,folder)), name in files
            endswith(name, ".jl") || endswith(name, ".toml") || continue
            push!(names, relpath(joinpath(dir,name), root))
        end
    end
    text = ["julia=$VERSION", "word=64", "endian=little", "threads=1", "openblas=1"]
    for f in sort!(names)
        push!(text, string(f, ' ', X.checksum(joinpath(root,f))))
    end
    return bytes2hex(sha256(join(text, '\n')))
end

# Cancellation can sample the live key set. Preserve key order in the digest.
function registry_digest(agents)
    buf = IOBuffer()
    for (id, actor) in agents
        a = actor::NetTrader
        write(buf,id,length(a.neighbors))
        for (n,w) in a.neighbors
            write(buf,n,w)
        end
        write(buf,length(a.orders))
        for k in keys(a.orders)
            write(buf,k)
        end
    end
    return bytes2hex(sha256(take!(buf)))
end

function pilot_opening(d, seed, v, regime, method, content)
    @assert any(k -> (seed,v) == (k["seed"],k["volume"]), PILOT_SPEC["blocks"])
    @assert method in PILOT_SPEC["methods"]
    B = PILOT_B[regime]
    cfg = O.configuration(d, seed, v, B)
    ref = O.reference(d.registry, seed, v)
    prices = O.grid(ref.draws)
    common = method == "common"
    funding = common ? 2 : B
    plan = O.allocation(seed, ref.draws, prices, O.N, funding)
    @assert isempty(plan.reason)
    # Every target gets fresh handles. Only verified scalar orders cross factories.
    donor = O.natural(O.configuration(d, seed, v, funding), ref).state
    original = O.verify(donor,d,ref,prices,plan.owners,funding,seed)
    if common
        state = O.restore(cfg, original.frozen)
        checked = O.verify(state,d,ref,prices,plan.owners,B,seed)
        @assert original.frozen == checked.frozen
        @assert original.actual == PILOT_SPEC["common_sha256"]["$seed-$v"]
    else
        state, checked = donor, original
    end
    @assert state.messages isa EventCalendar && !haskey(state.params,"scheduler")
    active = count(>(0), checked.c.lots)
    moved = findall(>(0), plan.ranks)
    cash, shares = sum(checked.c.cash), sum(checked.c.shares)
    if (seed,v) == (17,100)
        @assert (cash,shares) == (465563,52) && isempty(moved)
    elseif (seed,v) == (24,100)
        @assert shares == 62 && moved == (funding == 2 ? [53] : Int[])
        o = checked.frozen[53]
        @assert !o.bid && o.sampled == 603 && o.owner == (funding == 2 ? 37 : 603)
    elseif (seed,v) == (17,1000)
        @assert (cash,shares) == (4833597,501)
        @assert O.thresholds(O.commitments(ref.draws,prices,[r.sampled for r in ref.draws],O.N))[3] == 6
        if funding in (2,5)
            @assert (funding == 2 ? (length(moved)==35 && active==624) : (moved==[786] && active==613))
            o = checked.frozen[786]
            @assert !o.bid && (o.price,o.sampled,o.owner) == (104.69,99,664)
        else
            @assert isempty(moved)
        end
    end
    if !common && haskey(PILOT_SPEC["natural_sha256"], "$seed-$v-$regime")
        @assert checked.actual == PILOT_SPEC["natural_sha256"]["$seed-$v-$regime"]
    end
    # Canonical portable configuration. Include the realized path as well.
    portable = merge(cfg, Dict("net"=>"network_D.csv"))
    cfg_text = sprint(io -> TOML.print(io,portable; sorted=true))
    future = O.future(state)
    fields = (; order_hash=checked.actual, checked.accounts_hash, raw_hash=O.raw_hash(ref.draws),
        ref.price_tail, ref.owner_tail, config_hash=bytes2hex(sha256(cfg_text)),
        fundamental_hash=O.digest(state.params["fundamental_dynamics"]),
        registry_hash=registry_digest(state.agents), agent_hash=future[1], tie_hash=future[2],
        content_hash=content)
    identity = bytes2hex(sha256(join((seed,v,regime,O.cell(B),values(fields)...),'\n')))
    return (; state,cfg,identity,fields,cfg_text,ref,frozen=checked.frozen,plan,
            metrics=(length(moved),cash,shares,active))
end

function build(dir, seed::Int, v::Int, regime::AbstractString, method::AbstractString)
    r = pilot_opening(verify_design(dir),seed,v,regime,method,content_digest())
    return (; r.state, r.cfg, r.identity)
end

function manifest_rows(d, dest, table, orders)
    content = content_digest()
    rows = Set{String}()
    for block in PILOT_SPEC["blocks"], group in PILOT_SPEC["regimes"]
        seed, v, regime = block["seed"], block["volume"], group["name"]
        prefix = "$seed-$v-$regime"
        donor_identity, donor_owners = "", Int[]
        for method in PILOT_SPEC["methods"]
            r = pilot_opening(d,seed,v,regime,method,content)
            if method == "common"
                donor_identity = r.identity
                donor_owners = r.plan.owners
                write(joinpath(dest,"configs","$prefix.toml"), r.cfg_text)
            else
                @assert (donor_owners == r.plan.owners) == (donor_identity == r.identity)
                if seed == 17 && v == 1000 && regime == "five"
                    @assert count(donor_owners .!= r.plan.owners) == 34
                end
            end
            reuse = method == "natural" && donor_identity == r.identity
            id = reuse ? "$prefix-common" : "$prefix-$method"
            @assert (id in rows) == reuse
            push!(rows,id)
            key = (seed,v,regime,method)
            row(table,key...,O.cell(PILOT_B[regime]),id,Int(reuse),r.identity,
                values(r.fields)...,r.metrics...)
            pos = Dict{Tuple{Bool,Int},Int}()
            for o in r.frozen
                k = (o.bid,O.cents(o.price))
                pos[k] = get(pos,k,0)+1
                row(orders,key...,o.id,o.symbol,o.sampled,O.hexprice(r.ref.draws[o.id]),Int(o.bid),
                    k[2],o.quantity,o.owner,pos[k],r.plan.ranks[o.id])
            end
        end
    end
    @assert length(rows)==40
end

function generate_manifest(dir,dest)
    d = verify_design(dir)
    mkpath(joinpath(dest,"configs"))
    cp(joinpath(dir,"network_D.csv"),joinpath(dest,"configs","network_D.csv"))
    cp(joinpath(@__DIR__,"pilot.toml"),joinpath(dest,"pilot.toml"))
    open(joinpath(dest,"registry.csv"),"w") do io
        println(io,"position,id,degree")
        for (i,id) in enumerate(d.registry)
            row(io,i,id,length(d.graph[id]))
        end
    end
    open(joinpath(dest,"manifest.csv"),"w") do table
        open(joinpath(dest,"orders.csv"),"w") do orders
            println(table,"seed,volume,regime,method,B,run_id,reused,identity,order_hash,accounts_hash,raw_hash,price_tail,owner_tail,config_hash,fundamental_hash,registry_hash,agent_hash,tie_hash,content_hash,sampled_changes,bid_cents,ask_units,committed_owners")
            println(orders,"seed,volume,regime,method,id,symbol,sampled,raw_hex,bid,price_cents,quantity,owner,fifo,rank")
            manifest_rows(d,dest,table,orders)
        end
    end
end
