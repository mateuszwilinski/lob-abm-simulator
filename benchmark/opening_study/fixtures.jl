# Small adversarial controls kept outside scientific denominators.
function refusal(f)
    caught = try
        f()
        false
    catch err
        err isa AssertionError || rethrow()
        true
    end
    @assert caught
end

function fixtures(d, dir, dest)
    tests = String[]
    for B in (nothing,2)
        empty = X.setup(configuration(d,17,0,B))
        @assert isempty(empty.messages) && isempty(empty.book.live_sizes)
        @assert (empty.book.ledger === nothing) == (B === nothing)
        @assert B === nothing || all(i -> account_state(empty.book,i).free_shares == 2,1:N)
    end
    push!(tests, "empty")
    # Both original owners are at capacity on the second order of their side.
    draws = [Draw(100.0 - 0.1,1), Draw(101.0,2), Draw(99.9,1), Draw(101.0,2)]
    p = grid(draws)
    ids = [1,2,1,2]
    @assert thresholds(commitments(draws,p,ids,N)) == (2,2,2)
    @assert allocation(17,draws,p,N,2).owners == ids
    a = allocation(17,draws,p,N,1)
    @assert a.owners[1:2] == [1,2] && a.owners[3] != 1 && a.owners[4] != 2
    push!(tests,"threshold_and_both_sides")

    # The actual allocator sees a lock, and repaired levels merge in draw order.
    cfg = configuration(d,17,6,nothing)
    raw = [99.99,100.004,99.996,100.01,99.999,100.0]
    agents = X.make_agents(cfg["groups"])
    book = Book("ABC",0.01)
    prices = copy(raw)
    X.fill_book!(book,agents,cfg;draw_price=(f,s) -> popfirst!(prices))
    @assert isempty(prices) && (book.best_bid,book.best_ask) == (99.99,100.01)
    @assert [o.id for o in book.bids[99.99]] == [1,3,5]
    @assert [o.id for o in book.asks[100.01]] == [2,4,6]
    @assert grid(Draw.(raw,1)) == [9999,10001,9999,10001,9999,10001]
    @assert grid([Draw(99.999,1),Draw(101.0,2)]) == [10000,10100]
    push!(tests,"collision_and_fifo")

    ref = reference(d.registry,24,100)
    prices = grid(ref.draws)
    original = natural(configuration(d,24,100,2),ref).state
    frozen = freeze(original,ref.draws,prices)
    target = [o.owner for o in frozen]
    @assert target[53] == 37 && frozen[53].sampled == 603
    loaded = common(dir,24,100,"unrestricted",order_hash(frozen))
    @assert loaded.state.book.ledger === nothing
    @assert frozen == freeze(loaded.state,ref.draws,prices)
    for o in frozen
        x,y = original.agents[o.owner],loaded.state.agents[o.owner]
        @assert x.orders !== y.orders && x.orders[o.id].size !== y.orders[o.id].size
    end
    push!(tests,"common_loader_and_independent_handles")

    # Unobserved production setup, including transfers on both sides.
    r = reference(d.registry,17,1000)
    unobserved = X.setup(configuration(d,17,1000,2))
    result = natural(configuration(d,17,1000,2),r)
    p = grid(r.draws)
    plan = allocation(17,r.draws,p,N,2)
    @assert Set(bid(r.draws[i]) for i in findall(>(0),plan.ranks)) == Set([true,false])
    checked = verify(unobserved,d,r,p,plan.owners,2,17)
    @assert checked == verify(result.state,d,r,p,plan.owners,2,17)
    @assert future(unobserved) == future(result.state)
    push!(tests,"observer_neutrality")

    for (owner,q) in ((603,1),(37,2))
        bad = copy(frozen)
        o = frozen[53]
        bad[53] = Frozen(o.id,owner,o.price,o.bid,q,o.symbol,o.sampled)
        state = restore(loaded.cfg,bad)
        refusal(() -> verify(state,d,ref,prices,target,nothing,24))
    end
    push!(tests,"changed_owner_and_quantity")

    # Exercise the same rejected-natural and unavailable-common recording
    # paths, replacing only this fixture's donor endowment by zero.
    subset = [(name, name == DONOR ? 0 : B) for (name,B) in ARMS]
    output(joinpath(dest,"impossible")) do files
        block(files,d,17,reference(d.registry,17,1),subset)
    end
    rows = readlines(joinpath(dest,"impossible","cases.csv"))[2:end]
    @assert length(rows)==12 && count(contains(",rejected,aggregate,"),rows)==1
    @assert count(contains(",unavailable,aggregate,"),rows)==6
    @assert count(contains(",unchanged,"),rows)==5
    push!(tests,"aggregate_rejection_and_missing_donor")
    X.save_toml(joinpath(dest,"tests.toml"), Dict("passed"=>tests))
end
