@testset "Scheduled funding and passive receipts" begin
    L = LOBABMSimulator
    taker(id,b=nothing) = MarketTaker(id,1e9,1,0.,5,2,0.,b)
    function desk(owners...; seed=17, fundamental=100., prior=98., tick=0.01)
        agents = Dict{Int,Agent}(a.id=>a for a in owners)
        book = Book("ABC",tick; id_policy=:increasing)
        adopt_book!(book,agents)
        params = Dict{String,Any}("save_events"=>true,"snapshots"=>true,"levels"=>2,
            "fundamental_dynamics"=>fill(fundamental,12),"initial_time"=>1,"end_time"=>1,
            "first_id"=>0,"seed"=>seed)
        sim = Dict{String,Any}("last_id"=>0,"current_time"=>2,"mid_price"=>fill(prior,12),
            "events"=>Event[],"snapshots"=>Snapshot[])
        return (; agents,book,params,sim,streams=L.model_streams(seed,agents),marks=Tuple[])
    end
    balances(f,i=1) = Tuple(account_state(f.book,i)) # free, reserved, pending pairs
    rows(f) = [(e.type,e.order_id,e.size) for e in f.sim["events"]]
    request(action; time=2, owner=1) = Dict{String,Any}("recipient"=>owner,"book"=>"ABC",
        "action"=>action,"activation_priority"=>1,"activation_time"=>time)
    function act(f,msg)
        id = msg["recipient"]
        f.sim["current_time"] = msg["activation_time"]
        return L.action!(f.agents[id],f.book,f.agents,f.params,f.sim,msg,f.streams[id],
                         (args...)->push!(f.marks,args))
    end
    function seed_unit!(f,owner,price,bid=false)
        id = L.next_order_id!(f.sim)
        seed_order!(f.book,LimitOrder(f.book,price,1,bid,id,owner),f.agents)
    end
    function trade(f,buy)
        order = MarketOrder(1,buy,L.next_order_id!(f.sim),2,"ABC")
        return only(pass_order!(f.book,order,f.agents,f.sim,f.params))
    end

    @testset "Noise funding, cancellation and three clocks" begin
        # Select two buy limits and a sale on the independent market stream.
        a = NoiseTrader(1,1e9,1e9,1e9,0.,5,0.,Budget(0,200.))
        seed = first(s for s in 1:1000 if begin
            r = L.agent_streams(s,a)
            all(_ -> (randn(r.limit_marks); randn(r.limit_marks); rand(r.limit_marks,Bool)),1:2) &&
                (randn(r.market_marks); !rand(r.market_marks,Bool))
        end)
        f = desk(a,taker(2);seed)
        target = copy(f.streams[1].target)
        function renew(action)
            n = length(f.marks)
            renewal = only(act(f,request(action)))
            @test renewal["action"] == action && renewal["activation_time"] > 2
            @test length(f.marks) == n+1 && last(f.marks)[3:5] == (action,2,renewal["activation_time"])
        end
        renew("CANCEL_ORDER")
        @test rand(copy(f.streams[1].target),UInt64) == rand(target,UInt64)
        renew("MARKET_ORDER") # no inventory
        @test f.sim["last_id"] == 1 && f.book.highest_id == 0 && isempty(rows(f))
        renew("LIMIT_ORDER")
        @test rows(f) == [(1,2,2)] && balances(f) == (0,0,200,0,0,0)
        claim = trade(f,false)
        @test balances(f) == (0,0,100,0,0,1)
        @test isempty(act(f,claim)) && balances(f) == (0,1,100,0,0,0)
        renew("CANCEL_ORDER")
        @test last(rows(f)) == (3,2,1) && balances(f) == (100,1,0,0,0,0)
        renew("LIMIT_ORDER")
        @test last(rows(f)) == (1,4,1) && balances(f) == (0,1,100,0,0,0)
        @test length(f.sim["snapshots"]) == length(rows(f)) == 5
    end

    @testset "$T sizes after cancellation" for T in (Chartist,Fundamentalist)
        signal(b,n=2) = T(1,1e9,1e9,1.,0.,1,n,0.,b)
        for action in ("MARKET_ORDER","LIMIT_ORDER"), money in (101.,102.)
            f = desk(signal(Budget(1,money)),taker(2); fundamental=102.)
            seed_unit!(f,2,99.,true)
            seed_unit!(f,1,101.)
            seed_unit!(f,2,102.)
            # Midpoint 100, forecast 102. The trader must remove its own
            # 101 offer before pricing either kind of purchase.
            replies = act(f,request(action))
            @test f.sim["last_id"] == 4 && length(f.marks) == 1
            @test last(replies)["action"] == action && last(replies)["activation_time"] > 2
            if money == 101.
                @test length(replies)==1 && rows(f)==[(3,2,1)] && f.book.highest_id==3
                @test balances(f)==(101,1,0,0,0,0) && f.book.best_ask==102.
            else
                limit = action == "LIMIT_ORDER"
                @test rows(f) == [(3,2,1),(4,3,1),(Int(limit),4,0)]
                @test balances(f) == (0,2,0,0,0,0) && f.book.highest_id == 4
                @test length(replies) == 2 + limit && first(replies)["exec_price"] == 102.
                @test isempty(act(f,first(replies)))
                if limit
                    @test replies[2]["action"] == "CANCEL_ORDER" && replies[2]["order_id"] == 4
                    @test isempty(act(f,replies[2])) && length(rows(f)) == 3
                end
            end
            @test length(rows(f)) == length(f.sim["snapshots"])
        end

        f = desk(signal(Budget(1,100.)),taker(2); prior=100.)
        seed_unit!(f,2,99.,true)
        seed_unit!(f,1,101.)
        marks = copy(f.streams[1].market_marks)
        @test only(act(f,request("MARKET_ORDER")))["action"] == "MARKET_ORDER"
        @test last(only(f.marks)) == (randn(marks),randn(marks))
        @test isempty(rows(f)) && f.sim["last_id"] == 2 && balances(f) == (100,0,0,1,0,0)

        # Missing bid. Both strategies sell here, including the chartist
        # comparing a fundamental-based forecast against a NaN midpoint.
        f = desk(signal(Budget(0,500.)))
        @test only(act(f,request("LIMIT_ORDER")))["action"] == "LIMIT_ORDER"
        @test f.sim["last_id"] == 1 && isempty(rows(f)) && f.book.highest_id == 0
        f = desk(signal(Budget(2,0.),3),taker(2); fundamental=100.004)
        seed_unit!(f,1,100.)
        expiry, renewal = act(f,request("LIMIT_ORDER"))
        # Raw forecast cancels the 100 ask even though its replacement rounds to 100.
        @test rows(f) == [(3,1,1),(1,2,2)] && f.book.best_ask == 100.
        @test (expiry["activation_time"],expiry["order_id"],renewal["action"]) == (3,2,"LIMIT_ORDER")
        @test isempty(act(f,trade(f,true))) && balances(f) == (100,0,0,1,0,0)
        @test isempty(act(f,expiry)) && last(rows(f)) == (3,2,1)
        @test balances(f) == (100,1,0,0,0,0)
        @test isempty(act(f,expiry)) && length(rows(f)) == 5

        # Two passive prices improve on 106. Exactly 309 buys three
        # (101 + 102 + 106), including the funded resting remainder.
        f = desk(signal(Budget(0,309.),4),taker(2,Budget(1,99.)),taker(3);
                 fundamental=106.,prior=94.)
        seed_unit!(f,2,99.,true)
        seed_unit!(f,2,101.)
        seed_unit!(f,3,102.)
        one, two, expiry, renewal = act(f,request("LIMIT_ORDER"))
        @test [one["order_id"],two["order_id"],expiry["order_id"]] == [2,3,4]
        @test renewal["action"] == "LIMIT_ORDER" && rows(f) == [(4,2,1),(4,3,1),(1,4,1)]
        @test balances(f) == (0,2,106,0,0,0) && balances(f,2) == (0,0,99,0,101,0)
        @test isempty(act(f,one)) && isempty(act(f,two)) && balances(f,2) == (101,0,99,0,0,0)
        @test isempty(act(f,expiry)) && balances(f) == (106,2,0,0,0,0)
    end

    @testset "Sequential maker renewal" begin
        ladder = request("LADDER_ORDERS")
        f = desk(MarketMaker(1,1e9,2,1.,2,Budget(3,296.)),taker(2))
        @test only(act(f,ladder))["action"] == "LADDER_ORDERS"
        @test [(e.order_id,e.price,e.size,e.direction) for e in f.sim["events"]] ==
              [(1,101.,2,1),(2,99.,2,-1),(3,102.,1,1),(4,98.,1,-1)]
        @test f.sim["last_id"] == 6 && f.book.highest_id == 4 && balances(f) == (0,0,296,3,0,0)
        for partial in (false,true)
            if partial
                @test isempty(act(f,trade(f,true))) && balances(f) == (101,0,296,2,0,0)
            end
            prior = [(3,o.id,get_size(o)) for o in values(f.agents[1].orders)]
            n = length(rows(f))
            @test only(act(f,ladder))["action"] == "LADDER_ORDERS"
            @test rows(f)[n+1:n+4] == prior
            if partial
                @test rows(f)[n+5:end] == [(1,14,2),(1,15,2),(1,17,2)]
                @test balances(f) == (3,0,394,2,0,0)
                @test f.sim["last_id"] == 19 && f.book.highest_id == 17
            else
                @test rows(f)[n+5:end] == [(1,7,2),(1,8,2),(1,9,1),(1,10,1)]
                @test balances(f) == (0,0,296,3,0,0)
            end
        end
        for money in (0.,98.)
            f = desk(MarketMaker(1,1e9,1,1.,1,Budget(0,money)))
            @test only(act(f,ladder))["action"] == "LADDER_ORDERS"
            @test f.sim["last_id"] == 4
            @test rows(f) == (money == 0 ? [] : [(1,4,1)]) # only the cheaper bid fits
        end
    end

    @testset "Maker self-fill stays pending until the entire ladder returns" begin
        f = desk(MarketMaker(1,1e9,1,0.1,1,Budget(1,100.)),taker(2,Budget(0,0.));tick=1.)
        f.params["scheduler"] = Dict("agent_priority"=>Dict("MarketMaker"=>-1))
        q = EventCalendar()
        push!(q,L.create_next_chunk_msgs(2,"ABC",true,1,1))
        trace = Tuple[]
        function observe(stage,m,added,depth)
            stage === :processed && push!(trace,(m["action"],balances(f),pending_credits(f.book)))
        end
        result = L._run_simulation(f.agents,f.book,q,f.params,observe)
        @test trace == [("LADDER_ORDERS",(0,0,0,1,100,0),1),
                        ("UPDATE_ORDER",(100,0,0,1,0,0),0),
                        ("MARKET_ORDER",(100,0,0,1,0,0),0)]
        @test [(e.type,e.order_id,e.cross_order,e.price) for e in result["events"]] ==
              [(1,1,-1,100.),(4,1,2,100.),(1,2,-1,100.),(1,3,-1,100.)]
        @test result["last_id"] == 5 && f.book.highest_id == 3
        @test only(f.book.asks[100.]).id == 3 && isempty(f.book.bids)
    end

    @testset "The taker funds children as they arrive" begin
        # The plan stream is independent of the budget and the parent clock.
        seed = first(s for s in 1:100 if rand(L.agent_streams(s,taker(1)).plan,Bool))
        plans = Tuple[]
        for b in (nothing,Budget(0,0.),Budget(0,250.))
            f = desk(taker(1,b),taker(2);seed)
            seed_unit!(f,2,100.)
            before = final_state(f)
            plan = act(f,request("BIG_ORDER"))
            push!(plans,(plan,f.marks))
            @test isequal(before,final_state(f)) && f.sim["last_id"] == 1
            @test [(m["activation_time"],m["chunk"],m["is_bid"]) for m in plan[1:3]] ==
                  [(3,2,true),(4,2,true),(5,1,true)]
            @test length(plan) == 4 && last(plan)["action"] == "BIG_ORDER" && last(plan)["activation_time"] > 5
            for i in 1:3
                if i == 3
                    ask = LimitOrder(f.book,110.,1,false,L.next_order_id!(f.sim),2)
                    @test isempty(pass_order!(f.book,ask,f.agents,f.sim,f.params))
                end
                for m in act(f,plan[i])
                    @test isempty(act(f,m))
                end
            end
            @test f.sim["last_id"] == 5 && length(f.marks) == 4
            if b === nothing
                @test rows(f) == [(4,1,1),(0,2,1),(0,3,2),(1,4,1),(4,4,1),(0,5,0)]
            elseif iszero(getfield(b,:money))
                @test rows(f) == [(1,4,1)] && balances(f) == (0,0,0,0,0,0)
            else
                @test rows(f) == [(4,1,1),(0,2,0),(1,4,1),(4,4,1),(0,5,0)]
                @test balances(f) == (40,2,0,0,0,0)
            end
        end
        @test plans[1] == plans[2] == plans[3]

        # A manually supplied taker ask generates a spendable receipt.
        f = desk(taker(1,Budget(1,0.)),taker(2))
        seed_unit!(f,1,100.)
        seed_unit!(f,2,100.)
        credit = trade(f,true)
        @test balances(f) == (0,0,0,0,100,0)
        @test isempty(act(f,credit)) && balances(f) == (100,0,0,0,0,0)
        @test_throws ArgumentError act(f,credit)
        update = only(act(f,L.create_next_chunk_msgs(1,"ABC",true,3,2)))
        @test isempty(act(f,update))
        @test balances(f) == (0,1,0,0,0,0)
        @test isempty(act(f,L.create_next_chunk_msgs(1,"ABC",false,4,2)))
        @test last(rows(f)) == (0,5,1) && balances(f) == (0,1,0,0,0,0)
    end

    @testset "Reassigned final fill on $Q" for Q in (EventCalendar,PriorityQueue,
            PriorityQueue{Dict{String,Any},Tuple{Int,Int}})
        chart(i,n) = Chartist(i,1e9,1e9,1.,0.,1,1,0.,Budget(n,0.))
        agents = Dict{Int,Agent}(1=>chart(1,0),2=>chart(2,1),3=>taker(3,Budget(0,100.)))
        book = Book("ABC",0.)
        proposed = LimitOrder(book,100.,1,false,1,1)
        L.seed_generated!(book,agents,[proposed],17;groups=["Chartist(1)"=>[1,2]])
        @test only(book.asks[100.]).agent == 2
        q = Q()
        params = Dict{String,Any}("initial_time"=>1,"end_time"=>1,"seed"=>17,
            "first_id"=>1,"save_events"=>true,"snapshots"=>false)
        L.add_new_msgs!(q,Dict[L.create_next_chunk_msgs(3,"ABC",true,1,1)])
        trace = Dict[]
        function observe(stage,m,added,depth)
            stage === :processed || return
            push!(trace,m)
            if m["action"] == "MARKET_ORDER"
                @test account_state(book,2).pending_cash == 100
                @test only(keys(book.ledger.pending)).message === first(L._head(q))
            end
        end
        result = L._run_simulation(agents,book,q,params,observe)
        @test [m["action"] for m in trace] == ["MARKET_ORDER","UPDATE_ORDER"]
        @test last(trace)["recipient"] == 2 && last(trace)["order_id"] == 1
        if Q === PriorityQueue{Dict{String,Any},Tuple{Int,Int}}
            @test last(trace) isa Dict{String,Any}
        end
        @test result["events"][1] == Event(1,4,1,1,100.,false,2,2,3)
        @test result["current_time"] == 1 && first(last(L._head(q))) > 1
        @test pending_credits(book) == 0 && book.accepted_ids == Set((1,2))
        @test Tuple(account_state(book,1)) == (0,0,0,0,0,0)
        @test Tuple(account_state(book,2)) == (100,0,0,0,0,0)
        @test Tuple(account_state(book,3)) == (0,1,0,0,0,0)
    end
end
