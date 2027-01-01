# Real scheduled NetTrader fixtures. Only the preloaded clocks are scripted.
# Keep these independent of the contact predictor used in the audit.
@testset "Admissible routes and multiplicity" begin
    start = [(1,1,"LIMIT_ORDER")]
    route(x) = [(a.time,a.sender,a.owner,a.generation) for a in x.attempts]
    tail(r) = (rng=copy(r); ntuple(_ -> rand(rng,UInt64),12))
    role(i,k) = Xoshiro(UInt64[0x4c4f4241424d524e,1,17,i,k])

    vacant = toy("empty",3,[],start)
    zero = toy("zero",3,[(1,2,0.),(1,3,0.)],start)
    @test isempty(zero.edges) && only(zero.attempts).trials == 0
    @test isequal(vacant.dispatch,zero.dispatch)
    @test isequal(vacant.sim,zero.sim)
    @test [map(tail,vacant.model[i]) for i in 1:3] == [map(tail,zero.model[i]) for i in 1:3]
    @test tail(vacant.tie_rng) == tail(zero.tie_rng)

    single = toy("single",2,[(1,2,1.)],start)
    @test route(single) == [(1,0,1,0),(2,1,2,1)]
    @test [(a.trials,a.sent,a.A,a.X) for a in single.attempts] == [(1,1,1,0),(1,0,1,0)]
    @test only(single.edges).delivered
    @test all(e.type==1 && e.price==100 && e.size==1 for e in single.sim["events"])
    @test length(single.sim["events"]) == 2
    # The return link is excluded after its positive-weight trial. There
    # is no delay draw, source renewal or new attempt on this return link.
    r = role(2,7)
    rand(r)
    @test tail(r) == tail(single.model[2].contact)
    @test tail(role(2,8)) == tail(single.model[2].delay)
    @test tail(single.model[2].limit_clock) == tail(vacant.model[2].limit_clock)
    @test tail(single.model[2].limit_marks) == tail(vacant.model[2].limit_marks)

    branch = toy("branch",4,[(1,3,1.),(1,2,1.),(1,4,1.)],start;stop=2)
    @test route(branch) == [(1,0,1,0),(2,1,3,1),(2,1,2,1),(2,1,4,1)]
    @test all(e.delivered && e.parent==e.root==first(branch.attempts).seq for e in branch.edges)

    tri = toy("triangle",3,[(1,2,1.),(2,3,1.),(3,1,1.)],start;stop=4,limit=20)
    @test route(tri) == [(1,0,1,0),(2,1,2,1),(2,1,3,1),(3,2,3,2),(3,3,2,2),
                         (4,3,1,3),(4,2,1,3)]
    @test count(!e.delivered && e.due==5 for e in tri.edges) == 2

    diamond = toy("diamond",4,[(1,2,1.),(1,3,1.),(2,4,1.),(3,4,1.)],start;stop=3,limit=20)
    @test route(diamond) == [(1,0,1,0),(2,1,2,1),(2,1,3,1),(3,2,4,2),(3,3,4,2)]
    @test length(unique(a.parent for a in diamond.attempts if a.owner==4)) == 2

    # Relevant subgraph of Fig. 2, without unrelated vertices' edges.
    fig = toy("figure2",8,[(4,6,1.),(4,5,1.),(5,8,1.),(8,6,1.)],
              [(1,4,"LIMIT_ORDER")];stop=4,limit=20)
    @test route(fig) == [(1,0,4,0),(2,4,6,1),(2,4,5,1),(3,6,8,2),(3,5,8,2),
                         (4,8,5,3),(4,8,6,3)]
    at8 = Dict(a.sender=>a.seq for a in fig.attempts if a.owner==8)
    arriving = only(e for e in fig.edges if e.sender==8 && e.recipient==6)
    @test arriving.parent == at8[5] != at8[6] # 4 → 5 → 8 → 6, never 6 → 8 → 6

    # Pick a relay whose second contact draw succeeds and first fails at
    # the chosen weight. Skipping the first draw would lose its child.
    draws(i) = (r=role(i,7); (rand(r),rand(r),tail(r)))
    relay = first(i for i in 2:20 if draws(i)[1]>draws(i)[2])
    u,v,after = draws(relay)
    leaf = relay+1
    scale = 3.25 / randexp(role(relay,8))
    test = toy("excluded-draw",leaf,[(1,relay,1.),(relay,leaf,(u+v)/2)],start;
               stop=6,delays=Dict(relay=>scale))
    @test route(test) == [(1,0,1,0),(2,1,relay,1),(6,relay,leaf,2)]
    @test (test.attempts[2].trials,test.attempts[2].sent) == (2,1)
    @test tail(test.model[relay].contact) == after
    delay = role(relay,8)
    @test ceil(Int,scale*randexp(delay)) == 4
    @test tail(test.model[relay].delay) == tail(delay)
end

@testset "Inclusive boundary and later delivery" begin
    # Put two siblings on opposite sides of the cutoff. Their expected
    # delays straddle one time unit regardless of which draw is larger.
    clock = Xoshiro(UInt64[0x4c4f4241424d524e,1,17,1,8])
    a,b = randexp(clock),randexp(clock)
    scale = 2/(a+b)
    siblings = toy("split-delay",3,[(1,2,1.),(1,3,1.)],[(1,1,"LIMIT_ORDER")];
                stop=2,delays=Dict(1=>scale))
    expected = Dict(2=>1+ceil(Int,a*scale),3=>1+ceil(Int,b*scale))
    @test sort(collect(values(expected))) == [2,3]
    @test length(siblings.edges)==2 && length(siblings.attempts)==2
    @test all(e.due==expected[e.recipient] && e.delivered==(e.due==2) for e in siblings.edges)
    @test only(e for e in siblings.edges if !e.delivered).parent == first(siblings.attempts).seq
    @test rand(copy(siblings.model[1].delay),UInt64)==rand(clock,UInt64)

    chain = [(1,2,1.),(2,3,1.)]
    starts = [(17999,1,"LIMIT_ORDER")]
    short = toy("chain-short",3,chain,starts;stop=18000)
    long = toy("chain-long",3,chain,starts;stop=18001)
    @test [(e.sent,e.due,e.delivered) for e in short.edges] ==
          [(17999,18000,true),(18000,18001,false)]
    @test all(e.delivered for e in long.edges)
    @test short.sim["current_time"]==18000 && long.sim["current_time"]==18001
    @test isequal(short.dispatch,long.dispatch[1:2])
    @test isequal(short.sim["mid_price"],long.sim["mid_price"][1:18000])
    @test isequal(short.sim["events"],long.sim["events"][1:2])
    edge = only(e for e in short.edges if !e.delivered)
    @test edge.seq == last(long.attempts).seq
    @test edge.payload == last(long.dispatch).payload
    @test edge.parent == short.attempts[2].seq && edge.root == first(long.attempts).seq
    @test last(long.sim["events"]).time == 18001
end

@testset "Two roots, two identical followers and immediate settlement" begin
    # Select two same-side origins and an independent opposite-side market
    # trader using role-specific first innovations. The simulation seed stays 17.
    function side(i,limit)
        r = Xoshiro(UInt64[0x4c4f4241424d524e,1,17,i,limit ? 4 : 5])
        randn(r)
        limit && randn(r)
        rand(r,Bool)
    end
    buy = count(i->side(i,true),1:3) >= 2
    x,y = [i for i in 1:3 if side(i,true)==buy][1:2]
    m = first(i for i in 6:24 if side(i,false)!=buy)
    # Both origins reach hub 4 and forward to leaf 5. All messages for
    # leaf 5 agree on sender, recipient, time, priority, kind and side.
    links = [(x,4,1.),(y,4,1.),(4,5,1.)]
    starts = [(1,x,"LIMIT_ORDER"),(1,y,"LIMIT_ORDER"),(3,m,"MARKET_ORDER"),(3,m+1,"CANCEL_ORDER")]
    runpair(name,tie) = toy(name,m+1,links,starts;stop=3,tie,tie_seed=42,limit=30)
    for mode in ("fifo","random")
        t = runpair("overlap-"*mode,mode)
        if mode=="random"
            again = runpair("overlap-repeat",mode)
            @test isequal(again.dispatch,t.dispatch)
            @test isequal(again.sim,t.sim)
        end
        a,b = [e for e in t.edges if e.recipient==5]
        @test a.payload==b.payload && a.seq!=b.seq && a.root!=b.root && a.parent!=b.parent
        @test length(t.edges)==6 && all(e.delivered for e in t.edges)
        @test [(e.sender,e.due,e.generation) for e in (a,b)] == [(4,3,2),(4,3,2)]
        @test Set(z.seq for z in t.attempts if z.owner==5) == Set((a.seq,b.seq))
        @test length(t.attempts)==9 && count(z->z.sender==0,t.attempts)==3
        @test length(t.dispatch)==11
        # The two unrelated priority-one actions must precede all four
        # followers. The passive credit runs immediately after the market.
        late = [d for d in t.dispatch if d.time==3]
        @test [d.priority for d in late if d.priority>0] == [1,1,2,2,2,2]
        market = only(findall(d->d.kind=="MARKET_ORDER",late))
        @test late[market+1].kind=="UPDATE_ORDER" && late[market+1].priority==0
        @test late[market+1].owner==first(t.attempts).owner
        rng = Xoshiro(42)
        for (at,p,n) in ((1,1,2),(2,2,2),(3,1,2),(3,2,4))
            decisions = [d for d in t.dispatch if d.time==at && d.priority==p]
            pool = sort([d.seq for d in decisions])
            @test length(pool)==n
            for d in decisions
                k = mode=="random" && length(pool)>1 ? rand(rng,1:length(pool)) : 1
                @test (d.eligible,d.choice)==(length(pool),k)
                @test d.seq==popat!(pool,k)
            end
        end
        @test rand(copy(t.tie_rng),UInt64)==rand(rng,UInt64)
        ids = t.st.params["first_id"]
        ev = t.sim["events"]
        @test [e.type for e in ev] == [1,1,1,1,4,0,1,1,1,1]
        @test ev[5] == Event(3,4,ids+1,1,100.,buy,first(t.attempts).owner,ids+5,m)
        @test isequal(ev[6],Event(3,0,ids+5,0,NaN,!buy,m))
        @test all(ev[k+(k>5)] == Event(z.time,1,ids+k,1,100.,buy,z.owner)
                  for (k,z) in enumerate(t.attempts) if k!=5)
    end
end
