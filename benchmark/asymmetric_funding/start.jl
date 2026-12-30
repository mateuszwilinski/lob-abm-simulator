# Verified B=2 donor, then a fresh restore for each asymmetric treatment.
function opening(d, seed, bc, bs, horizon)
    cfg = O.configuration(d,seed,100,bc)
    only(cfg["groups"])["shares"] = bs
    cfg["end_time"] = horizon
    ref = O.reference(d.registry,seed,100)
    prices = O.grid(ref.draws)
    plan = O.allocation(seed,ref.draws,prices,O.N,2)
    @assert isempty(plan.reason)
    donor = O.natural(O.configuration(d,seed,100,2),ref).state
    original = O.verify(donor,d,ref,prices,plan.owners,2,seed)
    st = O.restore(cfg,original.frozen)
    (; agents,book,params,messages) = st
    ledger = book.ledger
    @assert book.seeding && book.registry === agents && book.highest_id==100
    @assert params["first_id"]==101 && params["init_volume"]==100
    @assert !haskey(params,"scheduler") && messages isa EventCalendar && isempty(messages)
    @assert params["seed"]==seed && params["end_time"]==length(params["fundamental_dynamics"])==horizon
    @assert all(==(100.0),params["fundamental_dynamics"])
    @assert ledger.opening_cash.units==10000*bc*O.N && ledger.opening_shares==bs*O.N
    @assert ledger.closed && pending_credits(book)==0 && ledger.context.scale==100
    @assert ledger.context.step==1 && length(ledger.accounts)==length(ledger.owners)==O.N
    @assert O.freeze(st,ref.draws,prices)==original.frozen
    @assert isequal((book.best_bid,book.best_ask),(donor.book.best_bid,donor.book.best_ask))
    accounts = Base.IdSet{L.Account{L.DecimalCash}}()
    for (i,key) in zip(keys(agents), d.registry)
        a = agents[i]::NetTrader
        @assert i==key==a.id && a.neighbors==d.graph[i] && a.orders===book.owners[i]
        @assert collect(keys(a.orders))==collect(keys(donor.agents[i].orders))
        @assert all(o.size !== donor.agents[i].orders[k].size for (k,o) in a.orders)
        @assert getfield(a.budget,:money)===100.0bc && getfield(a.budget,:shares)==bs
        @assert ledger.owners[i]===a && a.budget.account===ledger.accounts[i]
        push!(accounts,a.budget.account)
    end
    @assert length(accounts)==O.N
    agent_hash,tie_hash=O.future(st)
    registry_hash=D.registry_digest(agents)
    @assert registry_hash==D.registry_digest(donor.agents)
    text = sprint(io -> TOML.print(io,merge(cfg, Dict("net"=>"network_D.csv")); sorted=true))
    meta = (; seed,BC=bc,BS=bs,horizon,first_id=params["first_id"],highest_id=book.highest_id,
            order_hash=original.actual,raw_hash=O.raw_hash(ref.draws),ref.price_tail,ref.owner_tail,
            registry_hash,agent_hash,tie_hash,config_hash=bytes2hex(sha256(text)),
            fundamental_hash=O.digest(params["fundamental_dynamics"]),graph_hash=cfg["network_sha256"])
    return (; st,cfg,meta,text,ref,plan,frozen=original.frozen)
end

function save_opening(dest,r)
    write(joinpath(dest,"config.toml"),r.text)
    table(joinpath(dest,"start.csv"),[r.meta])
    open(joinpath(dest,"orders.csv"),"w") do io
        println(io,"id,sampled,raw_hex,bid,price_cents,owner,fifo,rank")
        pos=Dict{Tuple{Bool,Int},Int}()
        for o in r.frozen
            k=(o.bid,O.cents(o.price))
            pos[k]=get(pos,k,0)+1
            row(io,o.id,o.sampled,O.hexprice(r.ref.draws[o.id]),Int(o.bid),k[2],o.owner,
                pos[k],r.plan.ranks[o.id])
        end
    end
end
