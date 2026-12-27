@testset "Individual endowments and generated openings" begin
    L = LOBABMSimulator
    trader(id, n, cash) = NetTrader(id,1.,2.,3.,4.,0.,1,0.,Budget(n,cash))
    market(specs...) = Dict{Int,Agent}(i=>trader(i,q,m) for (i,q,m) in specs)
    batch(b, rows) = [LimitOrder(b,p,q,bid,i,a) for (i,(a,p,q,bid)) in enumerate(rows)]
    rank(ids, seed, id) = shuffle!(Xoshiro(UInt64[0x4c4f424f50454e52,1,seed,id]), sort(collect(ids)))
    one_group(ids) = ["NetTrader"=>collect(ids)]
    function untouched(b, agents)
        @test isnothing(b.registry) && b.ledger === nothing && b.owners === nothing && b.seeding
        @test b.highest_id==0 && (b.accepted_ids===nothing || isempty(b.accepted_ids))
        @test isempty(b.bids) && isempty(b.asks) && isempty(b.live_sizes)
        @test isnan(b.best_bid) && isnan(b.best_ask)
        @test all(a -> isempty(a.orders) && (!hasproperty(a,:budget) || a.budget===nothing ||
            a.budget.account===nothing), values(agents))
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

    @testset "Opening provenance includes unsampled recipients" begin
        fund(id) = Fundamentalist(id,1.,1.,1.,0.,1,1,0.,Budget(1,0.))
        chart(id) = Chartist(id,1.,1.,1.,0.,1,1,0.,Budget(0,0.))
        agents = Dict{Int,Agent}(7=>chart(7), 8=>fund(8))
        b = Book("ABC",0.01)
        ask = LimitOrder(b,100.,1,false,1,7)
        @test_throws "membership for owner 8 in Chartist(1)" L.seed_generated!(
            b,agents,[ask],17;groups=["Chartist(1)"=>[7,8]])
        untouched(b,agents)
        @test get_size(ask) == 1
        # A spare share in the other family cannot cure a real shortage.
        groups = ["Chartist(1)"=>[7], "Fundamentalist(1)"=>[8]]
        @test_throws "aggregate insufficiency" L.seed_generated!(b,agents,[ask],17;groups)
        untouched(b,agents)
        agents[7].budget.shares = 1
        @test_throws "membership for owner 8" L.seed_generated!(
            b,agents,[ask],17;groups=["Chartist(1)"=>[7,8]])
        untouched(b,agents)
        L.seed_generated!(b,agents,[ask],17;groups)
        @test only(b.asks[100.]) === agents[7].orders[1] === ask
        @test account_state(b,8).free_shares == 1

        cfg = Experiments.resolve(:net, ["--agents","2","--seed","17"]).config
        cfg["init_volume"] = 1
        only(cfg["groups"])["shares"] = 0
        agents = Experiments.make_agents(cfg["groups"])
        sampled = rand(copy(L.book_streams(17).owner),keys(agents))
        other = 3 - sampled
        genuine = agents[other]
        b = Book("ABC",cfg["tick_size"];id_policy=:increasing)
        generate!() = Experiments.fill_book!(b,agents,cfg;draw_price=(f,s)->101.)
        agents[other] = fund(other)
        @test_throws "membership for NetTrader at owner $other" generate!()
        untouched(b,agents)
        agents[other] = trader(sampled,1,0.)
        @test_throws "membership for NetTrader at owner $other" generate!()
        untouched(b,agents)
        agents[other] = NetTrader(other,1.,2.,3.,4.,0.,1,0.,nothing)
        @test_throws "funding for NetTrader at owner $other" generate!()
        untouched(b,agents)
        agents[other] = genuine
        @test_throws "aggregate insufficiency" generate!()
        untouched(b,agents)
        genuine.budget.shares = 1
        generate!()
        @test only(b.asks[101.]) === genuine.orders[1]
        @test isempty(agents[sampled].orders) && account_state(b,other).reserved_shares == 1
    end

    @testset "Protect later originals before replacements" for policy in (:general,:increasing)
        b=Book("ABC",0.01;id_policy=policy)
        # 31 can only fund the cheaper bid. 19 needs all of its cash for
        # its own later bid. Giving 11 the first small bid would strand 9.
        agents=market((31,0,2.),(19,1,5.),(11,2,9.),(5,1,5.))
        rows=[(31,5.,1,true),(31,9.,1,true),(31,2.,1,true),(19,5.,1,true),
              (31,11.,1,false),(31,11.,2,false),(19,11.,1,false)]
        orders=batch(b,rows)
        L.seed_generated!(b,agents,orders,17;groups=one_group(keys(agents)))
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
            L.seed_generated!(b,agents,orders,seed;groups=one_group(ids))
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
        L.seed_generated!(b, agents, orders, seed;groups=one_group(ids))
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
        err=try L.seed_generated!(b,agents,orders,42;groups=one_group(keys(agents))); nothing catch ex; ex end
        @test err isa ArgumentError
        @test all(occursin(s,sprint(showerror,err)) for s in ("seed=42","id=4","owner=1",
            "bid","price=6.0","size=1","tick=0.01","required=6","max_free=4","protecting originals"))
        untouched(b,agents)
        @test orders==original
        agents[2].budget.money=12.
        L.seed_generated!(b,agents,orders,42;groups=one_group(keys(agents)))
        @test all(o.agent==2 for o in b.bids[6.])
        @test account_state(b,2).reserved_cash==12
        agents=market((1,0,1.))
        b=Book("ABC",0.)
        rows=batch(b,[(1,1.,1,true),(1,3.,1,false)])
        @test_throws "aggregate insufficiency" L.seed_generated!(b,agents,rows,0;groups=one_group(keys(agents)))
        untouched(b,agents)
        rows[2].size[]=0
        @test_throws "positive" L.seed_generated!(b,agents,rows,0;groups=one_group(keys(agents)))
        untouched(b,agents)
        rows[2]=LimitOrder(3.,rows[1].size,false,2,1,"ABC")
        @test_throws "size reference" L.seed_generated!(b,agents,rows,0;groups=one_group(keys(agents)))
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

    # Keep two numerically identical strategy rows distinct. The maker and
    # taker have ample funds but cannot receive generated simple orders.
    function chart_groups()
        defaults = Experiments.resolve(:simple,String[]).config
        rows = Dict(g["label"]=>g for g in defaults["groups"])
        account = Dict("funding"=>"individual","money"=>99.99,"shares"=>1,"count"=>2)
        chart = merge(rows["Chartist(1)"],account)
        excluded = merge(account,Dict("count"=>1,"money"=>1e6,"shares"=>100))
        defaults["groups"] = [
            merge(rows["MarketMaker(1)"],excluded),
            merge(chart,Dict("label"=>"Chartist(2)")),
            merge(rows["Chartist(3)"],Dict("count"=>0)),
            chart,
            merge(rows["NoiseTrader(1)"],Dict("count"=>1)),
            merge(rows["MarketTaker(1)"],excluded)]
        defaults["init_volume"] = 4
        defaults["tick_size"] = 0.01
        defaults
    end

    @testset "Filtered sampler, exact label and post-CLI ranges" for flip in (false,true)
        cfg = chart_groups()
        groups = cfg["groups"]
        if flip
            groups[2],groups[4] = groups[4],groups[2]
        end
        cfg = mktempdir() do dir
            path = joinpath(dir,"sample.toml")
            Experiments.save_toml(path,cfg)
            Experiments.resolve(:simple,["--config",path,"--chart1","3"]).config
        end
        # Independently derive the CLI-modified IDs. A zero-count row is
        # sandwiched between the two chartist groups in either orientation.
        chart1 = flip ? (2:4) : (4:6)
        agents = Experiments.make_agents(cfg["groups"])
        eligible = [id for id in keys(agents) if id in 2:7]
        stream(seed) = Xoshiro(UInt64[0x4c4f4241424d524e,1,seed,0,16])
        # Two bids and two asks to one owner. Only one of each fits.
        seed = first(s for s in 0:5000 if begin
            rng = stream(s)
            first_id = rand(rng,eligible)
            first_id in chart1 && all(_->rand(rng,eligible)==first_id,1:3)
        end)
        cfg["seed"] = seed
        b = Book("ABC",0.01)
        sampled, raw = Int[], [99.996,100.004,99.996,100.004]
        streams = Ref{Any}()
        Experiments.fill_book!(b,agents,cfg;draw_price=(f,s)->popfirst!(raw),
            inputs=(stage,id,args...)->push!(sampled,id),capture=x->(streams[]=x))
        independent = stream(seed)
        @test sampled == [rand(independent,eligible) for _ in 1:4]
        @test rand(copy(streams[].owner),UInt64,12)==rand(independent,UInt64,12)
        @test b.best_bid==99.99 && b.best_ask==100.01
        expected = [i<=2 ? sampled[i] : first(k for k in rank(chart1,seed,i) if k != sampled[i]) for i in 1:4]
        @test [(o.id,o.agent) for o in b.bids[99.99]] == [(i,expected[i]) for i in (1,3)]
        @test [(o.id,o.agent) for o in b.asks[100.01]] == [(i,expected[i]) for i in (2,4)]
        for id in 2:6
            cash = (id in expected[[1,3]]) ? 9999//100 : 0
            shares = Int(id in expected[[2,4]])
            @test account_state(b,id)==(;free_cash=9999//100-cash,free_shares=1-shares,
                reserved_cash=cash,reserved_shares=shares,pending_cash=0,pending_shares=0)
        end
        @test account_state(b,7)===nothing && all(isempty(agents[id].orders) for id in (1,7,8))
    end

    @testset "Infeasible exact group and atomic retry" for bid in (false,true)
        cfg = chart_groups()
        # Even ample assets in the other Chartist group cannot rescue this group.
        merge!(cfg["groups"][2],Dict("shares"=>100,"money"=>1e6))
        cfg["groups"][4]["money"] = 10.
        agents = Experiments.make_agents(cfg["groups"])
        groups = ["Chartist(2)"=>2:3,"Chartist(3)"=>4:3,"Chartist(1)"=>4:5,"NoiseTrader(1)"=>6:6]
        b = Book("ABC",0.01)
        prices = bid ? [4.,4.,6.,6.] : [101.,101.,101.]
        orders = batch(b,[(4,p,1,bid) for p in prices])
        original = copy(orders)
        for invalid in (nothing, groups[1:1], [groups; "Bad"=>4:4])
            @test_throws "group" L.seed_generated!(b,agents,orders,42;groups=invalid)
            untouched(b,agents)
        end
        err = try L.seed_generated!(b,agents,orders,42;groups); nothing catch ex; ex end
        @test err isa ArgumentError
        fields = bid ? ("protecting originals","id=4","total_required=20","total_endowment=20","max_free=4") :
                       ("aggregate insufficiency","id=3","total_required=3","total_endowment=2","max_free=0")
        @test all(occursin(s,sprint(showerror,err)) for s in ("Chartist(1)","seed=42","tick=0.01","owner=4",fields...))
        untouched(b,agents)
        @test all(o===original[i] && get_size(o)==1 for (i,o) in enumerate(orders))
        if bid
            agents[5].budget.money = 12.
        else
            agents[5].budget.shares = 2
        end
        L.seed_generated!(b,agents,orders,42;groups)
        @test sort(collect(keys(agents[5].orders)))==(bid ? [3,4] : [2,3])
        @test all(o.size===original[o.id].size for o in values(agents[5].orders))
        @test (bid ? account_state(b,5).reserved_cash==12 : account_state(b,5).reserved_shares==2)
    end

    @testset "Only the final owner gets released or credited" for bid in (true,false), execute in (true,false)
        cfg = chart_groups()
        agents = Experiments.make_agents(cfg["groups"])
        b = Book("ABC",0.01)
        orders = batch(b,[(4,45.,2,bid)])
        # Original cannot fund the entire order. Agent 5 can.
        agents[4].budget.money = 40.
        agents[5].budget.shares = 2
        @test_throws "Insufficient" seed_order!(b,only(orders),agents)
        untouched(b,agents)
        L.seed_generated!(b,agents,orders,17;groups=["Chartist(2)"=>2:3,"Chartist(1)"=>4:5,"NoiseTrader(1)"=>6:6])
        live = only(values(agents[5].orders))
        @test live.size===only(orders).size && live.agent==5
        initial = account_state(b,4)
        @test initial==(;free_cash=40,free_shares=1,reserved_cash=0,reserved_shares=0,pending_cash=0,pending_shares=0)
        @test account_state(b,5)==(;free_cash=9999//100-90*bid,free_shares=2*bid,
            reserved_cash=90*bid,reserved_shares=2*(!bid),pending_cash=0,pending_shares=0)
        sim,params = Dict("current_time"=>1),Dict("save_events"=>false)
        if execute
            update = only(pass_order!(b,MarketOrder(2,!bid,2,6,"ABC"),agents,sim,params))
            @test update["recipient"]==5 && pending_credits(b)==1
            @test_throws ArgumentError settle_update!(b,agents[4],update)
            @test account_state(b,5)==(;free_cash=9999//100-90*bid,free_shares=2*bid,
                reserved_cash=0,reserved_shares=0,pending_cash=90*(!bid),pending_shares=2*bid)
            settle_update!(b,agents[5],update)
        else
            cancel_order!(live,b,agents[5],sim,params)
        end
        direction = execute ? (bid ? 1 : -1) : 0
        @test account_state(b,5)==(;free_cash=9999//100-90*direction,free_shares=2+2*direction,
            reserved_cash=0,reserved_shares=0,pending_cash=0,pending_shares=0)
        @test account_state(b,4)==initial && pending_credits(b)==0
        @test isempty(agents[5].orders) && isempty(b.live_sizes)
    end
end
