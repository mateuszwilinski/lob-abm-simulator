include("main.jl")
Base.include(Asymmetric,joinpath(@__DIR__,"fixtures.jl"))
using Test, LOBABMSimulator, Random
const C = Asymmetric

@testset "Only the matching price-domain rejection qualifies" begin
    seed=17
    book=Book("ABC",0.01)
    for t in (2,18000,18001), sender in (0,2), bid in (true,false), p in (-1.0,0.004)
        f=(;raw=p,owner=3,time=t,ticks=round(Int,p/0.01),sender,bid)
        err=try
            C.L.proposal_price(book,p,3,(Dict("current_time"=>t),Dict("seed"=>seed)))
        catch e
            e
        end
        @test C.price_stop(err,f,seed)
        @test !C.price_stop(err,merge(f,(;owner=4)),seed)
        @test !C.price_stop(ArgumentError("Unrelated error"),f,seed)
        @test !C.price_stop(AssertionError(),f,seed)
        @test !C.price_stop(err,merge(f,(;raw=-Inf)),seed)
    end
    @test !C.price_stop(ArgumentError("price"),nothing,17)
end

@testset "Predicted invalid limits never enter capacity" begin
    for sender in (0,2), bid in (true,false), raw in (-1.0,0.004)
        # Choose a stream where the source side agrees with the assigned side.
        seed=0
        a=NetTrader(1,1e3,5e3,2e4,4e4,2.,5,1.5,Budget(100,10000.))
        while true
            r=C.L.agent_streams(seed,a)
            draws=copy(sender==0 ? r.limit_marks : r.follower_limit)
            randn(draws)
            z=randn(draws)
            if z < -1 && (sender!=0 || rand(draws,Bool)==bid)
                s,sim=C.account_fixture(100,100)
                mid=raw-2*z
                cents=round(Int,mid*100)
                # The limit proposal uses the actual midpoint. Set a cent-grid
                # pair whose computed tick index is nonpositive.
                if raw>0 && cents/100+2*z <= 0
                    seed+=1
                    continue
                end
                for (i,p) in enumerate((cents-1,cents+1))
                    seed_order!(s.book,LimitOrder(s.book,p/100,1,i==1,i,i),s.agents)
                end
                obs=C.Observer(ac=C.Accounts(s,100,100),id=2)
                obs.stream[1]=r
                m=Dict{String,Any}("action"=>"LIMIT_ORDER","recipient"=>1,"book"=>"ABC",
                    "info"=>sender==0 ? nothing : sender,"activation_time"=>2,
                    "activation_priority"=>sender==0 ? 1 : 2)
                sender!=0 && (m["is_bid"]=bid)
                C.select!(obs,s,(;message=m,key=(2,m["activation_priority"])),0,1,1)
                if isnothing(obs.failure)
                    seed+=1
                    continue
                end
                @test obs.failure.sender==sender && obs.buy==bid
                @test raw>0 ? obs.price==0 : obs.price<0
                sim["last_id"]=2
                sim["current_time"]=2
                s.params["seed"]=seed
                err=try
                    C.L.action!(s.agents[1],s.book,s.agents,s.params,sim,m,true,r)
                catch e
                    e
                end
                @test C.price_stop(err,obs.failure,seed)
                @test isempty(sim["events"]) && sim["last_id"]==3
                break
            end
            seed+=1
            @assert seed<1000
        end
    end
end

@testset "Incremental digest agrees with retained event replay" begin
    actual=Event[Event(i,0,i,0,NaN,true,1) for i in 1:5000]
    append!(actual,[Event(i,4,i,3,101.05,1,1,i+5,2) for i in 5001:7200])
    expected=C.Recorded[(i,0,i,0,0,-1,1,-1,-1) for i in 1:5000]
    append!(expected,C.Recorded[(i,4,i,3,10105,1,1,i+5,2) for i in 5001:7200])
    h=C.SHA.SHA2_256_CTX()
    j=1
    for n in (0,10,5010,7200)
        C.extend!(h,view(expected,j:n))
        @test C.hex(h)==C.D.event_digest(view(actual,1:n))
        j=n+1
    end
end
