@testset "Individual endowments and generated openings" begin
    L = LOBABMSimulator
    trader(id, n, cash) = NetTrader(id,1.,2.,3.,4.,0.,1,0.,Budget(n,cash))
    market(specs...) = Dict{Int,Agent}(i=>trader(i,q,m) for (i,q,m) in specs)
    batch(b, rows) = [LimitOrder(b,p,q,bid,i,a) for (i,(a,p,q,bid)) in enumerate(rows)]
    rank(ids, seed, id) = shuffle!(Xoshiro(UInt64[0x4c4f424f50454e52,1,seed,id]), sort(collect(ids)))
    function untouched(b, agents)
        @test isnothing(b.registry) && b.ledger === nothing && b.owners === nothing && b.seeding
        @test b.highest_id==0 && (b.accepted_ids===nothing || isempty(b.accepted_ids))
        @test isempty(b.bids) && isempty(b.asks) && isempty(b.live_sizes)
        @test isnan(b.best_bid) && isnan(b.best_ask)
        @test all(a -> isempty(a.orders) && (!(a isa NetTrader) || a.budget.account===nothing), values(agents))
    end

    @testset "Every preset, including zero liquidity" begin
        mktempdir() do tmp
            path = joinpath(tmp,"empty.csv")
            write(path,"")
            for (name,m,n) in (("default",500000,5000),("active",10000,100),("budget",200,2))
                cfg=Experiments.resolve(:net, ["--setting",name,"--agents","9","--net",path]).config
                cfg["init_volume"]=0
                state=Experiments.setup(cfg)
                @test length(state.book.ledger.accounts)==9
                @test all(account_state(state.book,id)==(;free_cash=m,free_shares=n,
                    reserved_cash=0,reserved_shares=0,pending_cash=0,pending_shares=0) for id in 1:9)
                @test length(IdDict(a.budget=>id for (id,a) in state.agents))==9
                @test all(a.budget.account===state.book.ledger.accounts[id] for (id,a) in state.agents)
                g=only(cfg["groups"])
                low=Experiments.make_agents([merge(g,Dict("count"=>2)),merge(g,Dict("count"=>1,"money"=>0.))])
                @test [low[i].budget.money for i=1:3]==[m,m,0]
                @test low[1].budget !== low[2].budget !== low[3].budget
            end
        end
    end

    @testset "Protect later originals before replacements" for policy in (:general,:increasing)
        b=Book("ABC",0.01;id_policy=policy)
        # 31 can only fund the cheaper bid. 19 needs all of its cash for
        # its own later bid. Giving 11 the first small bid would strand 9.
        agents=market((31,0,2.),(19,1,5.),(11,2,9.),(5,1,5.))
        rows=[(31,5.,1,true),(31,9.,1,true),(31,2.,1,true),(19,5.,1,true),
              (31,11.,1,false),(31,11.,2,false),(19,11.,1,false)]
        orders=batch(b,rows)
        L.seed_generated!(b,agents,orders,17)
        @test [o.agent for o in b.bids[5.]]==[5,19]
        @test only(b.bids[9.]).agent==11 && only(b.bids[2.]).agent==31
        @test [o.agent for o in b.asks[11.]]==[5,11,19]
        @test [o.id for o in b.asks[11.]]==[5,6,7]
        @test all(o.size===orders[o.id].size && agents[o.agent].orders[o.id]===o
            for side in (b.bids,b.asks) for level in values(side) for o in level)
        @test all(account_state(b,id).free_cash==account_state(b,id).free_shares==0 for id in keys(agents))
        @test b.best_bid==9. && b.best_ask==11. && b.highest_id==7 && pending_credits(b)==0
        @test b.accepted_ids===nothing || b.accepted_ids==Set(1:7)
    end

    @testset "Rank only constrained owners, independently per occurrence" begin
        ids=[41,7,30,85,200]
        seed=17
        first_ranked=first(rank(ids,seed,1))
        expected=Dict(i=>1 for i in ids)
        expected[first_ranked]=0
        winners=Int[]
        for i in 1:4
            id=first(k for k in rank(ids,seed,i) if expected[k]>0)
            push!(winners,id)
            expected[id]-=1
        end
        for input in (ids,reverse(ids))
            agents=market(((id,id==first_ranked ? 0 : 1,0.) for id in input)...)
            agents[55]=Trader(55,Dict{Int,LimitOrder}())
            b=Book("ABC",0.)
            orders=batch(b,[(first_ranked,3.,1,false) for _ in 1:4])
            push!(orders,LimitOrder(b,3.,100,false,5,55))
            original=copy(orders)
            rng=copy(Random.default_rng())
            L.seed_generated!(b,agents,orders,seed)
            @test rand(copy(Random.default_rng()),UInt64,12)==rand(rng,UInt64,12)
            @test [o.agent for o in b.asks[3.]]==[winners;55]
            @test orders==original && agents[55].orders[5]===original[5]
            @test account_state(b,55)===nothing
        end
    end

    @testset "Equal bid costs use original IDs across levels" for tick in (0., 0.05)
        agents = market((7,0,0.), (61,0,10.), (105,0,10.))
        ids = keys(agents)
        # Find a seed where both replacements prefer the same eligible owner.
        preferred(seed, id) = first(i for i in rank(ids, seed, id) if i != 7)
        seed = first(s for s in 0:100 if preferred(s, 4) == preferred(s, 8))
        b = Book("ABC", tick)
        orders = [LimitOrder(b, 5., 2, true, 4, 7), LimitOrder(b, 10., 1, true, 8, 7)]
        L.seed_generated!(b, agents, orders, seed)
        winner = preferred(seed, 4)
        @test only(b.bids[5.]).agent == winner
        @test only(b.bids[10.]).agent == (winner == 61 ? 105 : 61)
        @test all(account_state(b,id).reserved_cash == 10 for id in (61,105))
        @test b.accepted_ids == Set((4,8))
    end

    @testset "Unpublished failure and retry" begin
        b=Book("ABC",0.01)
        agents=market((1,0,10.),(2,0,10.))
        orders=batch(b,[(1,p,1,true) for p in (4.,4.,6.,6.)])
        original=copy(orders)
        err=try L.seed_generated!(b,agents,orders,42); nothing catch ex; ex end
        @test err isa ArgumentError
        @test all(occursin(s,sprint(showerror,err)) for s in ("seed=42","id=4","owner=1",
            "bid","price=6.0","size=1","tick=0.01","required=6","max_free=4","protecting originals"))
        untouched(b,agents)
        @test orders==original
        agents[2].budget.money=12.
        L.seed_generated!(b,agents,orders,42)
        @test all(o.agent==2 for o in b.bids[6.])
        @test account_state(b,2).reserved_cash==12
        agents=market((1,0,1.))
        b=Book("ABC",0.)
        rows=batch(b,[(1,1.,1,true),(1,3.,1,false)])
        @test_throws "aggregate insufficiency" L.seed_generated!(b,agents,rows,0)
        untouched(b,agents)
        rows[2].size[]=0
        @test_throws "positive" L.seed_generated!(b,agents,rows,0)
        untouched(b,agents)
        rows[2]=LimitOrder(3.,rows[1].size,false,2,1,"ABC")
        @test_throws "size reference" L.seed_generated!(b,agents,rows,0)
        untouched(b,agents)
    end

    @testset "Original owner stream, repaired bid, no extra draws" begin
        agents=market((9,1,99.99),(47,1,99.99))
        cfg=Dict("seed"=>17,"family"=>"net","fundamental_price"=>100.,"init_volume"=>2,
                 "init_size"=>1,"init_book_sigma"=>4.)
        b=Book("ABC",0.01)
        sampled=Int[]
        draws=[99.996,100.004]
        streams=Ref{Any}()
        Experiments.fill_book!(b,agents,cfg;draw_price=(f,s)->popfirst!(draws),
            capture=x->(streams[]=x), inputs=(stage,id,args...)->push!(sampled,id))
        independent=Xoshiro(UInt64[0x4c4f4241424d524e,1,17,0,16])
        @test sampled==[rand(independent,keys(agents)) for _ in 1:2]
        @test rand(copy(streams[].owner),UInt64,12)==rand(independent,UInt64,12)
        @test only(b.bids[99.99]).agent==sampled[1] && only(b.asks[100.01]).agent==sampled[2]
        @test account_state(b,sampled[1]).reserved_cash==9999//100
        @test account_state(b,sampled[1]).free_cash==0
    end
end
