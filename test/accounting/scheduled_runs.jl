# Replay the signed transfers independently from the recorded passive rows.
# The fixture has integral endowments and either a cent grid or binary prices.
@testset "Scheduled heterogeneous balances and paired inputs" begin
    preset = joinpath(@__DIR__, "..", "..", "examples", "scheduled_funding.toml")
    function run_market(cfg, recording)
        cfg = copy(cfg)
        cfg["snapshots"] = recording == :depth
        cfg["save_events"] = recording != :off
        marks = Dict{Tuple,Vector{Tuple}}()
        function observe(stage, id, action, t, due, raw)
            push!(get!(marks, (stage, id, action), Tuple[]), (t, due, raw))
        end
        before = ambient_tail()
        s = Experiments.setup(cfg; inputs=observe)
        streams = Ref{Any}()
        r = LOBABMSimulator._run_simulation(s.agents, s.book, s.messages, s.params, nothing;
            inputs=observe, capture=x -> streams[]=x)
        @test ambient_tail() == before
        @test pending_credits(s.book) == 0
        @test r["current_time"] == cfg["end_time"]
        pending = [pop!(s.messages) for _ in 1:length(s.messages)]
        @test all(m -> m["activation_time"] > cfg["end_time"], pending)
        @test !isempty(pending)
        ids = (s.book.highest_id, r["last_id"])
        return (; s, r, marks, common=(r["mid_price"], final_state(s), ids, pending,
                                        stream_tail(streams[], s.messages)))
    end

    for tick in (0.0, 0.01)
        paired = nothing
        for mode in ("mixed", "individual", "unrestricted")
            cfg = TOML.parsefile(preset)
            cfg["end_time"] = 80
            cfg["tick_size"] = tick
            for g in cfg["groups"]
                mode == "mixed" && continue
                g["funding"] = mode
                if mode == "individual"
                    g["money"], g["shares"] = 500.0, 5
                else
                    delete!(g, "money")
                    delete!(g, "shares")
                end
            end
            full = run_market(cfg, :depth)
            events = full.r["events"]
            @test !isempty(events) && length(events) == length(full.r["snapshots"])
            if paired === nothing
                paired = full.marks
            else
                @test isequal(full.marks, paired)
            end
            for recording in (:events, :off)
                other = run_market(cfg, recording)
                @test isequal(full.common, other.common)
                @test isequal(full.marks, other.marks)
                if recording == :events
                    @test isequal(events, other.r["events"])
                end
            end

            value(p) = tick == 0 ? Rational{BigInt}(p) : round(Int, p*100)//100
            fills = filter(e -> e.type == 4, events)
            @test !isempty(fills)
            @test isnothing(full.s.book.ledger) == (mode == "unrestricted")
            for (id, a) in full.s.agents
                state = account_state(full.s.book, id)
                if a.budget === nothing
                    @test state === nothing
                    continue
                end
                cash, shares = big(500)//1, 5
                for e in fills
                    # Direction describes the passive order. A self-fill nets to zero.
                    bought = e.direction * ((e.cross_agent == id) - (e.agent_id == id)) * e.size
                    shares += bought
                    cash -= bought * value(e.price)
                end
                rc = sum((value(o.price)*get_size(o) for o in values(a.orders) if o.is_bid); init=0)
                rs = sum((get_size(o) for o in values(a.orders) if !o.is_bid); init=0)
                @test cash >= rc && shares >= rs
                @test Tuple(state) == (cash-rc, shares-rs, rc, rs, 0, 0)
            end
        end
    end
end
