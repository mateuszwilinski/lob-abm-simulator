@testset "Terminal passive credit funds the next decision" begin
    # A owns only the cash, B owns the only share. At T, B sells into A's
    # resting bid. A cannot post the next ask until its passive credit arrives.
    R = BudgetReference
    m = R.Market(Dict(1 => (100, 0), 2 => (0, 1)))
    balances() = (Tuple(R.balance(m, 1)), Tuple(R.balance(m, 2)))
    R.submit!(m, 1, 1, true, 1, 100)
    bid = balances()
    execution = only(R.submit!(m, 2, 2, false, 1).fills)
    settled = balances()
    R.submit!(m, 3, 1, false, 1, 110)
    ask = balances()

    trader(id, b) = NetTrader(id, 1e9, 1e9, 1e9, 1e9, 0.0, 1, 0.0, b)
    agents = Dict{Int,Agent}(1 => trader(1, Budget(0, 100.0)), 2 => trader(2, Budget(1, 0.0)))
    book, queue = Book("ABC", 0.01; id_policy=:increasing), EventCalendar()
    params = Dict{String,Any}("seed"=>17, "initial_time"=>1, "end_time"=>2, "first_id"=>0,
        "fundamental_dynamics"=>[100.0, 110.0], "save_events"=>true, "snapshots"=>false,
        "scheduler"=>Dict("tie_break"=>"fifo"))
    # Preload followers to prescribe the side. All three are real NetTrader actions.
    for (t, id, action, buy) in ((1,1,"LIMIT_ORDER",true), (2,2,"MARKET_ORDER",false),
                                 (2,1,"LIMIT_ORDER",false))
        push!(queue, Dict{String,Any}("recipient"=>id, "activation_time"=>t, "activation_priority"=>2,
            "book"=>"ABC", "action"=>action, "info"=>3-id, "is_bid"=>buy))
    end

    function observed(a)
        orders = values(a.orders)
        bids = sum((o.price * get_size(o) for o in orders if o.is_bid); init=0.0)
        asks = sum((get_size(o) for o in orders if !o.is_bid); init=0)
        return (a.budget.money, a.budget.shares, bids, asks)
    end
    trace, boundaries = Dict[], Tuple[]
    function observer(stage, msg, added, depth)
        stage === :processed || return
        push!(trace, copy(msg))
        msg["action"] == "MARKET_ORDER" && return  # one share is in transit
        push!(boundaries, (observed(agents[1]), observed(agents[2])))
    end
    result = LOBABMSimulator._run_simulation(agents, book, queue, params, observer)
    @test boundaries == [bid, settled, ask]
    @test [x["action"] for x in trace] == ["LIMIT_ORDER", "MARKET_ORDER", "UPDATE_ORDER", "LIMIT_ORDER"]
    credit = trace[3]
    @test (credit["activation_time"], credit["activation_priority"], credit["recipient"],
           credit["order_id"], credit["is_bid"], credit["exec_price"], credit["exec_size"],
           credit["order_size"]) == (2, 0, execution.owner, execution.id, true, execution.price, execution.qty, execution.left)
    @test result["current_time"] == 2 && result["last_id"] == book.highest_id == 3
    @test isempty(book.bids) && isempty(agents[2].orders)
    live = only(values(agents[1].orders))
    @test live.id == 3 && get_size(live) == 1 && live === only(book.asks[110.0])
    rows = [(e.time, e.type, e.order_id, e.size, e.price, e.direction, e.agent_id,
             e.cross_order, e.cross_agent) for e in result["events"]]
    @test isequal(rows, [(1,1,1,1,100.0,-1,1,-1,-1), (2,4,1,1,100.0,-1,1,2,2),
                         (2,0,2,0,NaN,1,2,-1,-1), (2,1,3,1,110.0,1,1,-1,-1)])
end
