# julia --project=. examples/unrestricted_network.jl [output.csv]
using LOBABMSimulator

function market_buy(io, individual, depth)
    agents = Dict{Int,Agent}()
    for id in 1:3
        # No account means unrestricted. Even a very large individual cash
        # balance cannot bypass the priced depth cap on a funded market buy.
        budget = individual ? Budget(1, 1e9) : nothing
        agents[id] = NetTrader(id, 1.0, 1e9, 1e9, 1e9, 0.0, 3, 0.0, budget)
    end
    book = Book("ABC", 0.01)
    if depth > 0
        seed_order!(book, LimitOrder(book, 100.0, depth, false, 1, 2), agents)
    end

    # Trader 1 receives a buy signal from 3, with guaranteed onward contact
    # to 2 on submission. End at t=1 to inspect that signal before delivery.
    push!(agents[1].neighbors, (2, 1.0))
    messages = EventCalendar()
    push!(messages, Dict{String,Any}("book"=>"ABC", "recipient"=>1, "action"=>"MARKET_ORDER",
        "activation_time"=>1, "activation_priority"=>2, "info"=>3, "is_bid"=>true))
    params = Dict{String,Any}("seed"=>17, "initial_time"=>1, "end_time"=>1, "first_id"=>depth,
        "fundamental_dynamics"=>[100.0], "save_events"=>true, "snapshots"=>false)
    result = run_simulation(agents, book, messages, params)
    events = result["events"]
    submissions = count(e -> e.type == 0, events)
    filled = sum((e.size for e in events if e.type == 4); init=0)
    expired = sum((e.size for e in events if e.type == 0); init=0)
    followers = 0
    while !isempty(messages)
        msg = pop!(messages)
        get(msg, "info", nothing) === 1 || continue
        @assert msg["recipient"] == 2 && msg["activation_priority"] == 2 && msg["is_bid"]
        followers += 1
    end
    @assert followers == submissions == Int(!individual || depth > 0)
    @assert filled == depth && expired == (individual ? 0 : 3 - depth)
    mode = individual ? "individual" : "unrestricted"
    # Keep the nine original fields, separating successive events with |.
    rows = join((join((getfield(e, k) for k in fieldnames(typeof(e))), ' ') for e in events), '|')
    println(io, join((mode, depth, 3, submissions, filled + expired, filled, expired,
                      followers, result["last_id"], book.highest_id, rows), ','))
end

function main(io)
    println(io, "funding,depth,demand,submissions,submitted,filled,expired,followers,last_id,highest_id,events")
    for depth in (0, 1), individual in (false, true)
        market_buy(io, individual, depth)
    end
end

isempty(ARGS) ? main(stdout) : open(main, only(ARGS), "w")
