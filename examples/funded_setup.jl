# julia --project=. examples/funded_setup.jl [output.csv]
using LOBABMSimulator
include("../experiments/Experiments.jl")

function main(io)
    # Keep one maker and one unrestricted taker. Only edit this in-memory copy.
    cfg = Experiments.resolve(:simple, ["-e", "8", "--tick_size", "0.01"]).config
    cfg["init_volume"] = 0
    filter!(g -> g["label"] in ("MarketMaker(1)", "MarketTaker(1)"), cfg["groups"])
    maker, taker = cfg["groups"]
    maker["count"] = taker["count"] = 1
    maker["funding"] = "individual"
    maker["money"], maker["shares"] = 250.0, 3

    # Funded makers support setup and direct exchange operations in 1.4d-I.
    # Automatic ladder trading must wait for 1.4d-II.
    (; book, agents, params) = Experiments.setup(cfg)
    @assert account_state(book, 2) === nothing
    sim = Dict("current_time" => 1)
    println(io, "stage,free_cash,free_shares,reserved_cash,reserved_shares,pending_cash,pending_shares,claims")
    function report(stage)
        a = account_state(book, 1)
        # All cash amounts in this particular example are whole dollars.
        println(io, join((stage, Int(a.free_cash), a.free_shares, Int(a.reserved_cash),
                          a.reserved_shares, Int(a.pending_cash), a.pending_shares,
                          pending_credits(book)), ','))
    end
    report("start")
    bid = LimitOrder(book, 100.0, 2, true, 2, 1)
    ask = LimitOrder(book, 110.0, 3, false, 3, 1)
    pass_order!(book, bid, agents, sim, params)
    report("bid")
    pass_order!(book, ask, agents, sim, params)
    report("ask")

    buy = MarketOrder(1, true, 4, 2, book.symbol)
    credit = only(pass_order!(book, buy, agents, sim, params))
    @assert Tuple(account_state(book, 1)) == (50, 0, 200, 2, 110, 0)
    report("fill")
    # A direct caller delivers the original update exactly once.
    settle_update!(book, agents[credit["recipient"]], credit)
    report("settled")
    cancel_order!(bid, book, agents[1], sim, params)
    report("bid_cancelled")
    cancel_order!(ask, book, agents[1], sim, params)
    report("ask_cancelled")
    @assert Tuple(account_state(book, 1)) == (360, 2, 0, 0, 0, 0)
end

isempty(ARGS) ? main(stdout) : open(main, only(ARGS), "w")
