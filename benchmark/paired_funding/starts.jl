# D.verify_design checks all three workload D input files. Keep the pilot's
# funding policy and identity format, without its case list or expected moves.
const START_SPEC = D.TOML.parsefile(joinpath(@__DIR__, "study.toml"))
@assert START_SPEC["donor"] == D.PILOT_SPEC["donor"]
@assert START_SPEC["methods"] == D.PILOT_SPEC["methods"] == ["common", "natural"]
@assert Dict(r => get(START_SPEC["shares"], r, nothing) for r in START_SPEC["regimes"]) == D.PILOT_B

start_toml(t) = sprint(io -> D.TOML.print(io, t; sorted=true))
start_hash(text) = bytes2hex(D.sha256(text))

function opening(d, seed, volume, regime::AbstractString, method::AbstractString;
                 content=D.content_digest())
    @assert method in START_SPEC["methods"] && volume in START_SPEC["volumes"]
    B = D.PILOT_B[regime]
    cfg = O.configuration(d, seed, volume, B)
    ref = O.reference(d.registry, seed, volume)
    prices = O.grid(ref.draws)
    sampled = [r.sampled for r in ref.draws]
    minimums = O.thresholds(O.commitments(ref.draws, prices, sampled, O.N))

    # Natural allocation uses the target budget. For common allocation only
    # scalar order records cross from the verified extreme donor into restore.
    common = method == "common"
    funding = common ? D.PILOT_B[START_SPEC["donor"]] : B
    plan = O.allocation(seed, ref.draws, prices, O.N, funding)
    @assert isempty(plan.reason)
    @assert (plan.owners == sampled) == (funding === nothing || funding >= minimums[3])
    @assert (plan.ranks .> 0) == (plan.owners .!= sampled)
    generated = O.natural(common ? O.configuration(d, seed, volume, funding) : cfg, ref)
    generated.state === nothing && error("Opening failed ($seed,$volume,$funding) $(generated.detail)")
    state = generated.state
    checked = O.verify(state, d, ref, prices, plan.owners, funding, seed)
    if common
        donor = checked
        state = O.restore(cfg, donor.frozen)
        checked = O.verify(state, d, ref, prices, plan.owners, B, seed)
        @assert donor.frozen == checked.frozen && donor.c == checked.c
        @assert D.registry_digest(generated.state.agents) == D.registry_digest(state.agents)
    end
    @assert state.messages isa D.L.EventCalendar && !haskey(state.params, "scheduler")
    scheduler = D.L.scheduler_metadata(Dict(), seed)
    @assert scheduler["tie_break"] == "random" && !scheduler["explicit"]
    @assert all(iszero, values(scheduler["agent_priority"]))
    agent_hash, tie_hash = O.future(state)
    cfg_text = start_toml(merge(cfg, Dict("net"=>"network_D.csv")))
    fields = (; order_hash=checked.actual, checked.accounts_hash, raw_hash=O.raw_hash(ref.draws),
              ref.price_tail, ref.owner_tail, config_hash=start_hash(cfg_text),
              fundamental_hash=O.digest(state.params["fundamental_dynamics"]),
              registry_hash=D.registry_digest(state.agents), agent_hash, tie_hash, content_hash=content)
    identity = start_hash(join((seed, volume, regime, O.cell(B), values(fields)...), '\n'))

    (; frozen, c) = checked
    metrics = (count(>(0), plan.ranks), sum(c.cash), sum(c.shares), count(>(0), c.lots))
    # All numeric digest inputs below are Int64 words in order ID order,
    # except commitments, which are (cents, shares) pairs in owner ID order.
    market = NTuple{4,Int}[(o.id, O.cents(o.price), o.bid, o.quantity) for o in frozen]
    extra = (; market_hash=O.digest(market), owners_hash=O.digest(checked.owners),
             rank_hash=O.digest(plan.ranks), graph_hash=cfg["network_sha256"],
             raw_prefix_0=O.raw_hash(ref.draws[1:0]),
             raw_prefix_100=volume >= 100 ? O.raw_hash(ref.draws[1:100]) : "",
             highest_id=state.book.highest_id, first_id=state.params["first_id"],
             scheduler_hash=start_hash(start_toml(scheduler)),
             commitment_hash=O.digest(collect(zip(c.cash, c.shares))))
    return (; state, cfg, identity, fields, cfg_text, ref, frozen, plan, metrics,
            extra, market, minimums, sampled, c)
end

# Exclude live order keys from cross-regime comparison for different owners.
# O.verify separately checks the actual agent and neighbour order against D.
function shared_inputs(r)
    f = r.fields
    return (r.ref, r.market, r.minimums, f.fundamental_hash, f.agent_hash, f.tie_hash,
            r.extra.graph_hash, r.extra.scheduler_hash, r.extra.highest_id, r.extra.first_id)
end

function reusable(common, natural)
    @assert common.cfg_text == natural.cfg_text && shared_inputs(common) == shared_inputs(natural)
    same = common.plan.owners == natural.plan.owners
    @assert same == (common.identity == natural.identity) == (common.frozen == natural.frozen)
    if same
        @assert common.fields == natural.fields && common.extra == natural.extra && common.c == natural.c
        for id in keys(common.state.agents)
            a, b = common.state.agents[id], natural.state.agents[id]
            @assert collect(keys(a.orders)) == collect(keys(b.orders))
        end
    end
    return same
end

# Each changed owner is counted once in the union of recipients and donors.
function ownership_changes(r, baseline)
    owners = r.plan.owners
    bids = O.bid.(r.ref.draws)
    nb, ob = O.differences(baseline[bids], owners[bids])
    na, oa = O.differences(baseline[.!bids], owners[.!bids])
    n, total = O.differences(baseline, owners)
    @assert n == nb + na
    return (nb, na, ob, oa, total)
end

function write_start(table, orders, key, r, common, reuse)
    seed, volume, regime, method = key
    physical = reuse ? "common" : method
    run_id = "$seed-$volume-$regime-$physical"
    D.row(table, key..., O.cell(D.PILOT_B[regime]), run_id, Int(reuse), r.identity,
          values(r.fields)..., r.metrics..., ownership_changes(r, common.plan.owners)...,
          ownership_changes(r, r.sampled)..., r.minimums..., values(r.extra)...)
    positions = Dict{Tuple{Bool,Int},Int}()
    for o in r.frozen
        level = (o.bid, O.cents(o.price))
        positions[level] = get(positions, level, 0) + 1
        D.row(orders, key..., o.id, o.symbol, o.sampled, O.hexprice(r.ref.draws[o.id]), Int(o.bid),
              level[2], o.quantity, o.owner, positions[level], r.plan.ranks[o.id])
    end
end

function write_manifest(dir, d, seed, volume)
    mkpath(joinpath(dir, "configs"))
    content = D.content_digest()
    ambient = O.tail(D.Random.default_rng())
    open(joinpath(dir, "registry.csv"), "w") do io
        println(io, "position,id,degree")
        for (i,id) in enumerate(d.registry)
            D.row(io, i, id, length(d.graph[id]))
        end
    end
    open(joinpath(dir, "starts.csv"), "w") do table
        open(joinpath(dir, "orders.csv"), "w") do orders
            println(table, "seed,volume,regime,method,B,run_id,reused,identity,order_hash,accounts_hash,raw_hash,price_tail,owner_tail,config_hash,fundamental_hash,registry_hash,agent_hash,tie_hash,content_hash,sampled_changes,bid_cents,ask_units,committed_owners,changed_bids,changed_asks,changed_bid_owners,changed_ask_owners,changed_owners,sampled_bid_changes,sampled_ask_changes,sampled_bid_owners,sampled_ask_owners,sampled_owners,min_cash_B,min_share_B,min_B,market_hash,owners_hash,rank_hash,graph_hash,raw_prefix_0,raw_prefix_100,highest_id,first_id,scheduler_hash,commitment_hash")
            println(orders, "seed,volume,regime,method,id,symbol,sampled,raw_hex,bid,price_cents,quantity,owner,fifo,rank")
            reference = nothing
            for regime in START_SPEC["regimes"]
                common = opening(d, seed, volume, regime, "common"; content)
                natural = opening(d, seed, volume, regime, "natural"; content)
                # Across common arms, even the cancellation keys must agree.
                proof = (shared_inputs(common), common.frozen, common.plan.ranks, common.fields.registry_hash)
                reference === nothing && (reference = proof)
                @assert reference == proof
                reuse = reusable(common, natural)
                @assert reuse || (volume > 0 && regime != START_SPEC["donor"])
                write(joinpath(dir, "configs", "$seed-$volume-$regime.toml"), common.cfg_text)
                k = (seed, volume, regime)
                write_start(table, orders, (k..., "common"), common, common, false)
                write_start(table, orders, (k..., "natural"), natural, common, reuse)
            end
        end
    end
    @assert ambient == O.tail(D.Random.default_rng())
    return nothing
end
