# The generator runs to completion against a separate oracle before production
# sees its first command. Both the choice of target and its size come from here.
function commands(seed, count, scale)
    rng = Xoshiro(seed)
    m = Model(scale)
    ids = shuffle!(rng, collect(11:3:(3count+8)))
    time = 1
    stream = Request[]
    for id in ids
        time += rand(rng, 0:1)
        draw = rand(rng, 1:100)
        if draw <= 22 && !isempty(m.live)
            target = rand(rng, m.live)
            o = target.order
            reduce = draw <= 12 && target.left > 1
            q = reduce ? rand(rng, 1:(target.left-1)) : 0
            c = Request(reduce ? :reduce : :cancel, time, o.id, o.owner, o.bid, o.price, q)
        else
            bid = rand(rng, Bool)
            owner = rand(rng, 1:6)
            qty = draw >= 98 ? 100 : rand(rng, 1:9)
            # Cluster away from the spread most of the time to build queues.
            offset = rand(rng, -3:3) + (bid ? -1 : 1)
            p = scale == 0 ? 100.0 + offset * 0.013 : 100 * scale + offset
            c = Request(draw > 82 ? :market : :limit, time, id, owner, bid, p, qty)
        end
        push!(stream, c)
        RefBook.apply!(m, c)
    end
    return stream
end

function describe_failure(state, stream, i, seed, scale, mode, ex, dir)
    io = IOBuffer()
    println(io, "# seed=$seed scale=$scale mode=$mode step=$i")
    println(io, "include(joinpath(pwd(), \"test/matching/checks.jl\"))")
    println(io, "s = MatchingChecks.fixture($scale, $mode)")
    for c in @view stream[1:i]
        fields = Tuple(getfield(c, f) for f in fieldnames(Request))
        println(io, "MatchingChecks.step!(s, MatchingChecks.Request", repr(fields), ")")
    end
    if i == length(stream)
        println(io, "MatchingChecks.run_seed($seed, $i; matrix=true)")
    end
    for line in eachline(IOBuffer(sprint(showerror, ex)))
        println(io, "# ", line)
    end
    println(io, "# expected FIFO ", repr(queues(state.model)))
    println(io, "# actual book and owners ", repr(final_state(state)))
    report = String(take!(io))
    if dir !== nothing
        write(joinpath(dir, "first_failure.jl"), report)
    end
    println(stderr, report)
end

function play(state, stream, seed)
    fills = NTuple{4,Int}[]
    sweeps = partial = self = multiple_prices = 0
    for c in stream
        result = step!(state, c)
        sweeps += length(result.msgs) >= 2
        multiple_prices += length(unique(msg["exec_price"] for msg in result.msgs)) >= 2
        for msg in result.msgs
            partial += msg["order_size"] > 0
            self += msg["recipient"] == c.owner
            push!(fills, (c.id, msg["order_id"], msg["exec_size"], msg["order_size"]))
        end
    end
    a = values(state.accounts)
    units = sum(f -> f[3], fills; init=0)
    check("aggressive executed units", units, sum(x -> x.aggressive, a; init=0))
    check("passive executed units", units, sum(x -> x.passive, a; init=0))
    tally(kind) = count(c -> c.kind == kind, stream)
    coverage = (; seed, tick=state.book.tick_size, commands=length(stream),
        limits=tally(:limit), markets=tally(:market), cancels=tally(:cancel), reductions=tally(:reduce),
        buys=count(c -> c.kind in (:limit,:market) && c.bid, stream),
        sells=count(c -> c.kind in (:limit,:market) && !c.bid, stream),
        same_time=count(iszero, diff([c.time for c in stream])), fills=length(fills), units,
        self_fills=self, passive_partial=partial, multiple_fills=sweeps, multiple_prices,
        large_requests=count(c -> c.qty == 100, stream),
        reduced_units=sum(x -> x.reduced, a; init=0), cancelled_units=sum(x -> x.cancelled, a; init=0),
        market_expiries=count(x -> x.expired > 0, a))
    return (; fills, final=final_state(state), events=state.sim["events"],
            snapshots=state.sim["snapshots"], coverage)
end

function run_seed(seed, count; matrix=seed <= 3, dir=nothing)
    scale = (0, 100, 4)[mod1(seed, 3)]
    stream = commands(seed, count, scale)
    full = nothing
    for mode in (matrix ? (5, -1, 0, 2) : (5,))
        state = fixture(scale, mode)
        try
            result = play(state, stream, seed)
            if mode == 5
                full = result
                continue
            end
            check("mode $mode fills", full.fills, result.fills)
            check("mode $mode final", full.final, result.final)
            mode >= 0 && check("mode $mode events", full.events, result.events)
            if mode == 2
                check("common snapshot count", length(full.snapshots), length(result.snapshots))
                for (i, (short, long)) in enumerate(zip(result.snapshots, full.snapshots))
                    check("common levels $i", map(x -> x[1:2], picture(long)), picture(short))
                end
            end
        catch ex
            describe_failure(state, stream, state.model.sequence, seed, scale, mode, ex, dir)
            rethrow()
        end
    end
    return (; full.coverage..., matrix)
end
