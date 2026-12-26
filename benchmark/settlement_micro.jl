"""
    julia --startup-file=no --threads=1 --project=. benchmark/settlement_micro.jl OUTDIR

Use a fresh destination. One observation times a batch of independent, real
exchange operations with recording disabled. Setup, binding, opening orders,
reset and exact validation are outside the timer. Buy calls include funding
and the resulting claims, with settlement timed separately in credit. The
partial_release operation includes a partial fill and cancellation of the
rest. The two sweeps differ only in whether sizing scratch has grown already.

The cycle operations each post two units, buy one from the same owner, settle
it and cancel the remainder. Both use 1,000 cycles per batch, on one account
or in turn across 1,000 independent accounts. They include order construction.
Memory checkpoints use a separate run, increasing IDs and no recorded history.
Reachable sizes overlap. Do not sum ledger, owner and scratch measurements.

Rep 0 warms each block. Two counterbalanced blocks give 22 measured batches.
Default GC remains enabled throughout. All checks use exact amounts. Binary
promotion is forced before timing by the opening endowment, or by the tiny
underfunded endowment on suppression and rejection.
"""
module SettlementMicro
using LOBABMSimulator
include("study.jl")
const L = LOBABMSimulator
const S = DesktopStudy
const Q = Rational{BigInt}
const KINDS = (:decimal, :binary, :promoted)
const OPS = (:best, :reserve, :sweep_fresh, :sweep_ready, :partial_release, :reduce,
             :suppress, :reject, :credit, :cycle_hot, :cycle_round)
const LEVELS = 4
const BATCH = 64
const CYCLES = 1000

function state(kind, n; poor=false)
    b = Book("ABC", kind == :decimal ? 0.01 : 0.0; id_policy=:increasing)
    cash = kind == :promoted ? 0x1p64 : 1000.0
    start = poor ? (kind == :promoted ? nextfloat(0.) : 1.) : cash
    agents = Dict{Int,Agent}()
    for id in 1:n
        budget = Budget(10, id == 1 ? start : cash)
        agents[id] = NetTrader(id, 1., 1., 1., 1., 0., 1, 0., budget)
    end
    adopt_book!(b,agents)
    @assert all(L.iswide(a.free_cash) == (kind == :promoted) for a in values(b.ledger.accounts))
    return (; b, agents, cash, start, sim=Dict{Any,Any}("current_time"=>1),
            params=Dict{Any,Any}("save_events"=>false,"snapshots"=>false))
end

function fixture(kind, ::Val{op}, i) where op
    st = state(kind, 2; poor=op in (:suppress,:reject))
    (; b, agents, sim, params) = st
    levels = op in (:sweep_fresh,:sweep_ready) ? LEVELS : 1
    n = op in (:partial_release,:reduce) ? 2 : 1
    cents = 10000 + mod(i, 7)
    for k in 1:levels
        seed_order!(b, LimitOrder((cents+k)/100,n,false,k,2,"ABC"),agents)
    end
    ask = agents[2].orders[1]
    incoming = op == :reserve ? LimitOrder(cents/100,1,true,2,1,"ABC") :
                                MarketOrder(levels,true,levels+1,1,"ABC")
    if op == :sweep_ready
        @assert L.funded_quantity(b.ledger,b,incoming) == levels
    end
    msg = op == :credit ? only(pass_order!(b,incoming,agents,sim,params)) : nothing
    return (; st..., cents, levels, ask, incoming, msg)
end

function operation!(f, ::Val{op}) where op
    (; b, agents, sim, params, incoming) = f
    if op == :credit
        settle_update!(b,agents[2],f.msg)
        return 1
    elseif op == :reduce
        modify_order!(f.ask,1,b,agents[2],params,sim)
        return get_size(f.ask)
    elseif op == :reject
        try
            pass_order!(b,incoming,agents,sim,params)
        catch err
            err isa ArgumentError || rethrow()
            return 1
        end
        return 0
    end
    replies = L.fund_order!(b,incoming,agents,sim,params)
    op == :partial_release && cancel_order!(f.ask,b,agents[2],sim,params)
    return replies === nothing ? 1 : length(replies) + get_size(incoming)
end

function batch!(fixtures, tag)
    result = 0
    for f in fixtures
        result += operation!(f,tag)
    end
    return result
end

function verify(f, ::Val{op}) where op
    (; b, agents, cents, levels) = f
    price(p) = iszero(b.tick_size) ? Q(p/100) : Q(p//100)
    a, s = account_state(b,1), account_state(b,2)
    consumed = op in (:best,:sweep_fresh,:sweep_ready,:credit,:partial_release)
    cost = consumed ? sum(price(cents+k) for k in 1:levels) : 0
    reserved = op == :reserve ? price(cents) : 0
    settled = op == :credit
    released = op in (:partial_release,:reduce)
    @assert a.free_cash == Q(f.start)-reserved-cost && a.reserved_cash == reserved
    @assert a.free_shares == 10+(consumed ? levels : 0)
    @assert iszero(a.reserved_shares) && iszero(a.pending_cash) && iszero(a.pending_shares)
    @assert s.free_cash == Q(f.cash)+(settled ? cost : 0) && iszero(s.reserved_cash)
    @assert s.pending_cash == (settled ? 0 : cost) && iszero(s.pending_shares)
    @assert s.free_shares == 10+released && s.reserved_shares == !consumed
    @assert pending_credits(b) == (consumed && !settled ? levels : 0)
    @assert length(agents[2].orders) == !consumed && length(agents[1].orders) == (op == :reserve)
    @assert b.highest_id == levels + (consumed || op == :reserve)
    @assert get_size(f.incoming) == !consumed
    @assert consumed || get_size(f.ask) == 1
    return pending_credits(b)
end

function sample(dir, id, tag::Val{op}) where op
    fixtures = [fixture(id.kind,tag,i) for i in 1:BATCH]
    scratch = first(fixtures).b.ledger.scratch
    before = Base.summarysize(scratch)
    t = @timed batch!(fixtures,tag)
    after = Base.summarysize(scratch)
    pending = sum(f -> verify(f,tag),fixtures)
    @assert t.value == BATCH*first(fixtures).levels
    S.record(dir,(;id...,batch=BATCH,checksum=t.value,pending,scratch_before=before,
                  scratch_after=after),op,t)
end

# One hot account and round robin visit the same prices in the same order.
# Every cycle returns the exact endowment and leaves no pending credits.
function cycles!(st, n, offset)
    (; b,agents,sim,params) = st
    total = 0
    for i in 1:CYCLES
        id = mod1(i,n)
        a = agents[id]
        oid = 2*(offset+i)
        ask = LimitOrder((10000+mod(i,7))/100,2,false,oid-1,id,"ABC")
        L.fund_order!(b,ask,agents,sim,params)
        buy = MarketOrder(1,true,oid,id,"ABC")
        replies = L.fund_order!(b,buy,agents,sim,params)
        settle_update!(b,a,only(replies))
        cancel_order!(ask,b,a,sim,params)
        total += get_size(ask)
    end
    return total
end

function check_cycles(st, rounds)
    b = st.b
    @assert isempty(b.asks) && isempty(b.bids) && isempty(b.live_sizes)
    @assert pending_credits(b) == 0 && b.highest_id == 2*rounds*CYCLES
    for id in keys(st.agents)
        @assert isempty(st.agents[id].orders)
        a = account_state(b,id)
        @assert a.free_cash == Q(st.cash) && a.free_shares == 10
        @assert iszero(a.reserved_cash) && iszero(a.reserved_shares)
        @assert iszero(a.pending_cash) && iszero(a.pending_shares)
    end
end

function cycle_sample(dir,id,op,n)
    st = state(id.kind,n)
    cycles!(st,n,0)
    check_cycles(st,1)
    before = Base.summarysize(st.b.ledger.scratch)
    t = @timed cycles!(st,n,CYCLES)
    check_cycles(st,2)
    @assert t.value == CYCLES
    S.record(dir,(;id...,batch=CYCLES,checksum=t.value,pending=0,scratch_before=before,
                  scratch_after=Base.summarysize(st.b.ledger.scratch)),op,t)
end

function retention(dir,kind,n)
    st = state(kind,n)
    l = st.b.ledger
    identities = Base.IdSet()
    for a in values(l.accounts)
        push!(identities,a)
    end
    distinct = length(identities)
    @assert n == distinct
    for rounds in 0:32
        rounds > 0 && cycles!(st,n,(rounds-1)*CYCLES)
        rounds in (0,1,8,16,32) || continue
        check_cycles(st,rounds)
        S.append_row(joinpath(dir,"retention.csv"),(;kind,distinct,rounds,cycles=CYCLES*rounds,
            accepted=st.b.highest_id,live=length(st.b.live_sizes),pending=pending_credits(st.b),
            ledger_bytes=Base.summarysize(l),accounts_bytes=Base.summarysize(l.accounts),
            scratch_bytes=Base.summarysize(l.scratch),pending_bytes=Base.summarysize(l.pending),
            book_bytes=Base.summarysize(st.b)))
    end
end

function inference(dir,kind)
    f = fixture(kind,Val(:credit),1)
    (; b,agents,incoming,sim,params,msg) = f
    a = agents[2]
    function inspect(label,fn,args...)
        types = Base.typesof(args...)
        ci,rt = only(Base.code_typed(fn,types; optimize=true))
        clean(t) = replace(string(t),','=>';','\n'=>' ')
        S.append_row(joinpath(dir,"inference.csv"),(;kind,call=label,args=clean(types),
            result=clean(rt),ssa=length(ci.code),any_slots=count(==(Any),ci.ssavaluetypes)))
    end
    inspect("strategy", L.fund_order!,b,incoming,agents,sim,params)
    inspect("capacity",L.funded_quantity,b.ledger,b,incoming)
    inspect("match",L.add_order!,b,incoming,sim,params)
    inspect("transfer",L.post_fill!,b.ledger,incoming,f.ask,1,msg,1)
    inspect("credit",settle_update!,b,a,msg)
    inspect("reply",L.action!,a,b,agents,params,sim,msg,true,L.agent_streams(17,a),nothing)
end

function main(dir)
    mkdir(dir)
    @assert Threads.nthreads() == 1
    for block in 1:2, rep in 0:11
        ops = iseven(rep+block) ? reverse(OPS) : OPS
        for op in ops
            order = circshift(collect(KINDS),mod(rep,3))
            iseven(block) && reverse!(order)
            for (position,kind) in enumerate(order)
                id = (;block,rep,position,kind)
                if op in (:cycle_hot,:cycle_round)
                    cycle_sample(dir,id,op,op == :cycle_hot ? 1 : CYCLES)
                else
                    sample(dir,id,Val(op))
                end
            end
        end
    end
    for kind in KINDS
        inference(dir,kind)
        for n in (1,CYCLES)
            retention(dir,kind,n)
        end
    end
    println("Validated 22 measured batches per operation and representation, plus two warm-ups.")
end

abspath(PROGRAM_FILE) == (@__FILE__) && main(ARGS...)
end
