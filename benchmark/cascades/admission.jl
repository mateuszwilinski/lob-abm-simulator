# Preload a source without injecting a side. Select a deterministic fixture
# seed from the first source marks, independently of any exchange outcomes.
admission_rng(seed,i,role) = Xoshiro(UInt64[0x4c4f4241424d524e,1,seed,i,role])
function admission_side(seed,i,kind)
    limit = kind=="LIMIT_ORDER"
    rng = admission_rng(seed,i,limit ? 4 : 5)
    randn(rng)
    limit && randn(rng)
    rand(rng,Bool)
end
admission_seed(conditions...) = first(s for s in 1:256 if
    all(admission_side(s,i,k)==buy for (i,k,buy) in conditions))

# Check entire follower payloads, and RNG progress even where the exchange
# recorded nothing. All links below have unit weight and one-slot delays.
function check_admission(f, seed, contacts, followers, events)
    @test isequal(f.sim["events"],events)
    @test pending_credits(f.st.book)==0
    @test [(e.sent,e.sender,e.recipient,e.kind,e.buy) for e in f.edges]==followers
    for e in f.edges
        @test e.due==e.sent+1
        @test e.payload==Dict{String,Any}("action"=>e.kind, "book"=>"ABC",
            "recipient"=>e.recipient, "activation_time"=>e.due, "activation_priority"=>2,
            "info"=>e.sender, "is_bid"=>e.buy)
    end
    tail(r) = ntuple(_->rand(r,UInt64),4)
    for (i,n) in enumerate(contacts)
        streams=f.model[i]
        trial, delay=admission_rng(seed,i,7),admission_rng(seed,i,8)
        for _ in 1:n
            rand(trial)
        end
        for (_,sender,_,_,_) in followers
            sender==i && randexp(delay)
        end
        @test tail(copy(streams.contact))==tail(trial)
        @test tail(copy(streams.delay))==tail(delay)
        for (role,k) in enumerate(("LIMIT_ORDER","MARKET_ORDER","CANCEL_ORDER"))
            clock=admission_rng(seed,i,role)
            randexp(clock) # initiation
            for d in f.dispatch
                if d.owner==i && d.kind==k && isnothing(get(d.payload,"info",nothing))
                    randexp(clock) # renewal, even on a suppressed attempt
                end
            end
            @test tail(copy(streams[(:limit_clock,:market_clock,:cancel_clock)[role]]))==tail(clock)
        end
    end
end

@testset "Admission, delivery and settlement" begin
    limit, market = "LIMIT_ORDER","MARKET_ORDER"
    link = [(1,2,1.0)]
    chain = [link; [(2,3,1.0)]]
    amounts(f) = [(a.Q,a.U,a.A,a.X) for a in f.attempts]

    @testset "Empty market and asymmetric depth" begin
        for funded in (true,false), buy in (true,false)
            seed=admission_seed((1,market,buy))
            funds=funded ? Dict(i=>Budget(2,200.) for i in 1:2) : Dict()
            label=(funded ? "funded" : "unrestricted")*(buy ? "-buy" : "-sell")
            f=toy("empty-market-"*label,2,link,[(1,1,market)];seed,stop=2,funds,
                  sizes=Dict(1=>2,2=>2))
            if funded && buy
                @test amounts(f)==[(2,0,0,0)]
                @test only(f.dispatch).added==1 # the renewal survives
                check_admission(f,seed,[0,0],[],Event[])
            else
                @test amounts(f)==fill((2,2,2,0),2)
                @test [d.added for d in f.dispatch]==[2,0]
                check_admission(f,seed,[1,1],[(1,1,2,market,buy)],
                    [Event(t,0,t,2,NaN,buy,t) for t in 1:2])
                @test all(isempty(a.orders) for a in values(f.st.agents))
            end
            if funded
                @test all(Tuple(account_state(f.st.book,i))==(200,2,0,0,0,0) for i in 1:2)
            end
        end

        # The source can afford all three, but only one ask exists. The
        # recipient has the proceeds yet sees no remaining ask on delivery.
        seed=admission_seed((1,market,true))
        f=toy("last-ask",3,chain,[(1,1,market)];seed,stop=2,opening=[(2,false,100.,1)],
              funds=Dict(1=>Budget(0,300.),2=>Budget(1,0.)),sizes=Dict(1=>3))
        @test amounts(f)==[(3,1,1,1),(1,0,0,0)]
        @test account_state(f.st.book,2).free_cash==100
        check_admission(f,seed,[1,0,0],[(1,1,2,market,true)],
            [Event(1,4,1,1,100.,false,2,2,1),Event(1,0,2,0,NaN,true,1)])
    end

    @testset "Financial shortfalls with and without a submission" begin
        seed=admission_seed((1,market,true))
        f=toy("cash-veto",2,link,[(1,1,market)];seed,stop=2,opening=[(2,false,100.,1)],
              funds=Dict(1=>Budget(1,99.)))
        @test amounts(f)==[(1,1,0,0)]
        check_admission(f,seed,[0,0],[],Event[])

        # Cash alone binds at every generation. The third trader cannot
        # initiate a contact despite a positive link to the passive seller.
        f=toy("cash-path",4,[(1,2,1.),(2,3,1.),(3,4,1.)],[(1,1,market)];
              seed,stop=3,opening=[(4,false,100.,7)],sizes=Dict(i=>3 for i in 1:3),
              funds=Dict(1=>Budget(0,200.),2=>Budget(0,100.),3=>Budget(0,0.),4=>Budget(7,0.)))
        @test amounts(f)==[(3,3,2,2),(3,3,1,1),(3,3,0,0)]
        @test f.sim["last_id"]==4 && f.st.book.highest_id==3
        @test Tuple(account_state(f.st.book,4))==(300,0,0,4,0,0)
        check_admission(f,seed,[1,2,0,0],[(1,1,2,market,true),(2,2,3,market,true)],
            [Event(1,4,1,2,100.,false,4,2,1),Event(1,0,2,0,NaN,true,1),
             Event(2,4,1,1,100.,false,4,3,2),Event(2,0,3,0,NaN,true,2)])

        seed=admission_seed((1,limit,false))
        f=toy("inventory-veto",2,link,[(1,1,limit)];seed,stop=2,funds=Dict(1=>Budget(0,500.)))
        @test amounts(f)==[(1,1,0,0)]
        check_admission(f,seed,[0,0],[],Event[])
        f=toy("inventory-path",3,chain,[(1,1,limit)];seed,stop=3,
              sizes=Dict(i=>3 for i in 1:3),funds=Dict(i=>Budget(3-i,500.) for i in 1:3))
        @test amounts(f)==[(3,3,2,0),(3,3,1,0),(3,3,0,0)]
        check_admission(f,seed,[1,2,0],[(1,1,2,limit,false),(2,2,3,limit,false)],
            [Event(1,1,1,2,100.,false,1),Event(2,1,2,1,100.,false,2)])
    end

    @testset "One contact round per submission including self and multiple fills" begin
        seed=admission_seed((1,limit,true))
        f=toy("self-and-sweep",3,chain,[(1,1,limit)];seed,stop=3,sizes=Dict(1=>2,2=>3),
              funds=Dict(1=>Budget(1,500.),2=>Budget(1,201.),3=>Budget(2,0.)),
              opening=[(1,false,98.,1),(2,false,99.,1),(3,false,99.,1),(3,false,100.,1)])
        @test amounts(f)==[(2,2,2,2),(3,3,3,2),(1,1,1,0)]
        @test [d.priority for d in f.dispatch]==[1,0,0,2,0,0,2]
        @test [d.added for d in f.dispatch]==[4,0,0,3,0,0,0]
        @test [d.payload["order_id"] for d in f.dispatch if d.priority==0]==[1,2,3,4]
        @test [Tuple(account_state(f.st.book,i)) for i in 1:3]==
              [(401,2,0,0,0,0),(1,2,100,0,0,0),(99,0,100,0,0,0)]
        check_admission(f,seed,[1,2,1],[(1,1,2,limit,true),(2,2,3,limit,true)],
            [Event(1,4,1,1,98.,false,1,5,1),Event(1,4,2,1,99.,false,2,5,1),
             Event(1,1,5,0,100.,true,1),Event(2,4,3,1,99.,false,3,6,2),
             Event(2,4,4,1,100.,false,3,6,2),Event(2,1,6,1,100.,true,2),
             Event(3,1,7,1,100.,true,3)])
    end

    @testset "Intervening trade, passive credit and cancellation" begin
        seed=admission_seed((1,limit,false),(3,market,true))
        f=toy("passive-and-cancel",3,link,[(1,1,limit),(2,3,market),(3,1,"CANCEL_ORDER")];
              seed,stop=3,sizes=Dict(1=>3,3=>2),funds=Dict(1=>Budget(3,0.),3=>Budget(0,200.)))
        @test [d.priority for d in f.dispatch]==[1,1,0,2,1]
        @test [d.added for d in f.dispatch]==[2,2,0,0,1]
        @test Tuple(account_state(f.st.book,1))==(200,1,0,0,0,0)
        check_admission(f,seed,[1,1,0],[(1,1,2,limit,false)],
            [Event(1,1,1,3,100.,false,1),Event(2,4,1,2,100.,false,1,2,3),
             Event(2,0,2,0,NaN,true,3),Event(2,1,3,1,100.,false,2),
             Event(3,3,1,1,100.,false,1)])
    end

    @testset "Delivery uses current resources and quotes" begin
        seed=admission_seed((1,limit,true),(2,limit,true))
        # Owner 2 encumbers all cash at priority one while the follower waits.
        f=toy("waiting-cash",2,link,[(1,1,limit),(2,2,limit)];seed,stop=2,
              sizes=Dict(2=>2),funds=Dict(1=>Budget(0,100.),2=>Budget(0,200.)))
        @test [d.priority for d in f.dispatch]==[1,1,2]
        @test amounts(f)==[(1,1,1,0),(2,2,2,0),(2,2,0,0)]
        @test Tuple(account_state(f.st.book,2))==(0,0,200,0,0,0)
        check_admission(f,seed,[1,1],[(1,1,2,limit,true),(2,2,1,limit,true)],
            [Event(1,1,1,1,100.,true,1),Event(2,1,2,2,100.,true,2)])

        # Initial midpoint 102 becomes 104. Use a fresh follower innovation
        # for both size and price, with no price or quantity in the payload.
        f=toy("waiting-quote",3,link,[(1,1,limit)];seed,stop=2,sizes=Dict(2=>4),
              sigmas=Dict(2=>0.1),spreads=Dict(2=>0.5),opening=[(3,true,98.,1),(3,false,106.,1)])
        marks=admission_rng(seed,2,9)
        q=round(Int,max(1,4+0.5*randn(marks)))
        price=round(round((104+0.1*randn(marks))/0.01)*0.01,sigdigits=15)
        @test 102<price<106 && q>1
        check_admission(f,seed,[1,1,0],[(1,1,2,limit,true)],
            [Event(1,1,3,1,102.,true,1),Event(2,1,4,q,price,true,2)])
    end
end
