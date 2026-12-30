# Include the same fixture after common.jl in each source extraction. The
# rule changes only the test expectations. It never enters the handler.
using Test

function direction_opening(shape)
    rows = Tuple{Int,Bool,Float64}[]
    shape in (:bid_only,:two_sided) && push!(rows,(2,true,98.))
    shape in (:ask_only,:two_sided) && push!(rows,(2,false,102.))
    return rows
end

function direction_case(opening,innovation; tick=0.01,lag=100.,fundamental=100.,
                        market=false,budget=nothing)
    @assert RULE in ("existing","experimental")
    # Use genuine, independently replayable model-rng-v1 marks. Choose the
    # sign in the fixture, then scale the first normal to a known increment.
    stream(s,role) = Xoshiro(UInt64[0x4c4f4241424d524e,1,s,1,role])
    role = market ? 5 : 4
    seed = iszero(innovation) ? 17 : first(s for s in 1:1000
                                         if 0.25 < sign(innovation)*randn(stream(s,role)) < 2)
    marks = stream(seed,role)
    z,w = randn(marks),randn(marks)
    sigma = abs(innovation/z)
    chart = Chartist(1,1000.,1000.,1.,sigma,2,1,0.,budget)
    other = MarketMaker(2,1000.,1,1.,1)
    agents = Dict{Int,Agent}(1=>chart,2=>other)
    book = Book("ABC",tick;id_policy=:increasing)
    adopt_book!(book,agents)
    for (id,(owner,bid,p)) in enumerate(opening)
        seed_order!(book,LimitOrder(book,p,1,bid,id,owner),agents)
    end
    t = 4
    path = fill(100.,8)
    path[t:end] .= fundamental
    history = fill(NaN,8)
    history[t-chart.horizon] = lag
    params = Dict{String,Any}("save_events"=>true,"snapshots"=>false,"seed"=>seed,
                              "fundamental_dynamics"=>path)
    sim = Dict{String,Any}("last_id"=>length(opening),"current_time"=>t,
                           "mid_price"=>history,"events"=>Event[])
    action = market ? "MARKET_ORDER" : "LIMIT_ORDER"
    msg = Dict{String,Any}("recipient"=>1,"book"=>"ABC","action"=>action,
                           "activation_time"=>t,"activation_priority"=>1)
    rng = L.agent_streams(seed,chart)
    clock = stream(seed,market ? 2 : 1)
    due = t + ceil(Int,1000*randexp(clock))
    observed = Tuple[]
    before = account_state(book,1)
    mid = mid_price(book)
    replies = L.action!(chart,book,agents,params,sim,msg,rng,(args...)->push!(observed,args))
    @test only(observed) == (:attempt,1,action,t,due,(z,w))
    @test last(replies) == merge(msg,Dict("activation_time"=>due))
    @test rand(copy(rng.limit_marks),UInt64) == rand(market ? stream(seed,4) : marks,UInt64)
    @test rand(copy(rng.market_marks),UInt64) == rand(market ? marks : stream(seed,5),UInt64)
    @test rand(copy(rng.limit_clock),UInt64) == rand(market ? stream(seed,1) : clock,UInt64)
    @test rand(copy(rng.market_clock),UInt64) == rand(market ? clock : stream(seed,2),UInt64)
    events = sim["events"]
    proposed = sim["last_id"]-length(opening)
    submitted = count(e -> e.type in (0,1),events)
    fills = count(e -> e.type==4,events)
    @test 0 <= fills <= submitted <= proposed <= 1
    @test book.highest_id == length(opening)+submitted
    return (;book,chart,agents,params,sim,rng,before,mid,replies,events,proposed,submitted,fills)
end

@testset "Chartist direction before tick rounding ($RULE)" begin
    for tick in (0.,0.01), shape in (:bid_only,:ask_only,:empty,:two_sided),
        lag in (100.,NaN), gap in (-1.,0.,1.,0.004)
        f = direction_case(direction_opening(shape),gap;tick,lag)
        @test isnan(f.mid) == (shape != :two_sided)
        @test (f.proposed,f.submitted,f.fills) == (1,1,0)
        e = only(f.events)
        @test e.type == 1 && e.agent_id == 1 && e.size == 1
        # The current and lagged prices, when present, are both 100. At
        # +0.004 the cent-grid order is stored at 100 on either side.
        expected_bid = gap > 0 && (shape == :two_sided || RULE == "experimental")
        @test e.direction == (expected_bid ? -1 : 1)
        @test e.price === (tick == 0.01 && gap == 0.004 ? 100.0 : 100.0 + gap)
        @test f.chart.orders[e.order_id].is_bid == expected_bid
        expiry,renewal = f.replies
        @test expiry["action"] == "CANCEL_ORDER" && expiry["order_id"] == e.order_id
        @test expiry["activation_time"] == 6
        @test renewal["action"] == "LIMIT_ORDER"
    end
end

@testset "Fundamental step and the lag-only comparison ($RULE)" begin
    # At t=4 the fundamental drops from 100 to 70. Its current value enters
    # the forecast. A present midpoint remains the comparison reference.
    for lag in (100.,NaN)
        f = direction_case(direction_opening(:empty),1.;lag,fundamental=70.)
        e = only(f.events)
        @test (f.params["fundamental_dynamics"][3],e.price) == (100.,71.)
        @test e.direction == (RULE == "experimental" ? -1 : 1)
    end
    f = direction_case(direction_opening(:two_sided),1.;lag=NaN,fundamental=70.)
    @test f.mid == 100.
    @test (last(f.events).price,last(f.events).direction) == (71.,1)
    @test f.fills == 1 && first(f.events).price == 98.
    f = direction_case(direction_opening(:two_sided),1.;lag=100.,fundamental=70.)
    @test (only(f.events).price,only(f.events).direction) == (101.,-1)
end

@testset "Cancellations release assets before a replacement ($RULE)" begin
    # The current midpoint is missing. Selling at raw 100.004 removes the
    # 100 ask even though both prices round to 100. Buying also removes it
    # as inconsistent. The owner has only the released share and no cash.
    f = direction_case([(1,false,100.)],0.004;budget=Budget(1,0.))
    @test Tuple(f.before) == (0,0,0,1,0,0)
    @test first(f.events) == Event(4,3,1,1,100.,false,1)
    @test f.proposed == 1 && f.sim["last_id"] == 2 && f.fills == 0
    if RULE == "existing"
        @test last(f.events) == Event(4,1,2,1,100.,false,1)
        @test f.submitted == 1 && Tuple(account_state(f.book,1)) == (0,0,0,1,0,0)
        expiry,renewal = f.replies
        f.sim["current_time"] = expiry["activation_time"]
        @test isempty(L.action!(f.chart,f.book,f.agents,f.params,f.sim,expiry,f.rng))
        @test Tuple(account_state(f.book,1)) == (0,1,0,0,0,0)
        @test last(f.events) == Event(6,3,2,1,100.,false,1)
    else
        @test f.submitted == 0 && length(f.events) == 1 && isempty(f.chart.orders)
        @test only(f.replies)["action"] == "LIMIT_ORDER"
        @test Tuple(account_state(f.book,1)) == (0,1,0,0,0,0)
    end
    # Mirror the funding constraint. Releasing the old 102 bid makes a
    # replacement at 101 feasible. It cannot provide any shares for a sale.
    f = direction_case([(1,true,102.)],1.;budget=Budget(0,102.))
    @test Tuple(f.before) == (0,0,102,0,0,0)
    @test first(f.events) == Event(4,3,1,1,102.,true,1)
    @test f.proposed == 1 && f.sim["last_id"] == 2 && f.fills == 0
    if RULE == "experimental"
        @test last(f.events) == Event(4,1,2,1,101.,true,1)
        @test f.submitted == 1 && Tuple(account_state(f.book,1)) == (1,0,101,0,0,0)
        @test first(f.replies)["action"] == "CANCEL_ORDER"
    else
        @test f.submitted == 0 && length(f.events) == 1 && isempty(f.chart.orders)
        @test only(f.replies)["action"] == "LIMIT_ORDER"
        @test Tuple(account_state(f.book,1)) == (102,0,0,0,0,0)
    end
end

@testset "Missing data do not trigger a Chartist market order ($RULE)" begin
    for shape in (:bid_only,:ask_only,:empty,:two_sided), lag in (100.,NaN), gap in (-5.,5.)
        # Each valid signal clears the four-unit spread. Missing current
        # or lagged quotes fail the same gate despite the large innovation.
        f = direction_case(direction_opening(shape),gap;lag,market=true)
        valid = shape == :two_sided && !isnan(lag)
        @test (f.proposed,f.submitted,f.fills) == (valid ? (1,1,1) : (0,0,0))
        if valid
            e = last(f.events)
            @test (e.type,e.size,e.direction) == (0,0,gap>0 ? -1 : 1)
            @test first(f.events).price == (gap>0 ? 102. : 98.)
        else
            @test isempty(f.events) && only(f.replies)["action"] == "MARKET_ORDER"
        end
    end
    f = direction_case(direction_opening(:two_sided),0.;market=true)
    @test (f.proposed,f.submitted,f.fills) == (0,0,0)
    f = direction_case(direction_opening(:two_sided),5.;market=true,budget=Budget(0,0.))
    @test (f.proposed,f.submitted,f.fills) == (1,0,0)
    @test isempty(f.events) && only(f.replies)["action"] == "MARKET_ORDER"
end
