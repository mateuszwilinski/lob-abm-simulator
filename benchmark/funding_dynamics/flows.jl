# Counts split into all combinations, including empty strata.
const FlowKey = Tuple{Int,Symbol,Symbol,Symbol,Int,Bool,Symbol}
const ORIGINS = (:source,:follower)
const KINDS = (:limit,:market)
const SIDES = (:buy,:sell)
const STATUS = (:full,:reduced,:suppressed)
const FLOW = (:attempts,:Q,:U,:A,:X,:L,:E,:X_free,:full,:reduced,:suppressed,:submitted,
    :positive,:zero_fill,:fills,:self_fills,:self_units,:value_cents,:depth,:cash,:inventory,
    :none,:depth_only,:cash_only,:inventory_only,:mixed,:financial,:sending,:sends,:zero_sending,
    :zero_sends,:depth_units,:cash_units,:inventory_units,:missed,:positive_buys,:positive_sells,
    :suppressed_sends,:self_aggressors)
const OWNER = (:attempts,:Q,:U,:A,:X,:L,:E,:X_free,:submitted,:positive,:fills,:financial,
               :first_bind,:last_bind,:sends,:cancel_attempts,:cancelled,:no_depth)

flow_keys(funded) = [(w,o,k,d,b,n,s) for w in 1:4 for o in ORIGINS for k in KINDS
    for d in SIDES for b in (funded ? (0,1) : (-1,)) for n in (false,true) for s in STATUS]

# Temporary per-decision tape. Timestamps, IDs and all financial quantities
# in this bounded design fit Int32. Julia checks narrowing on construction.
const TRACE = (:time,:owner,:sender,:kind,:buy,:order_id,:bid,:ask,:cash,:shares,:limit,
               :Q,:U,:A,:X,:L,:E,:X_free,:fills,:first_passive,:value_cents,:sends,:cancelled,
               :first_passive_id,:self_fills,:post_bid,:post_ask)
const TraceRow = NTuple{length(TRACE),Int32}
const FlowCounts = NTuple{length(FLOW),Int}
const OwnerCounts = NTuple{length(OWNER),Int}
quote_cents(x) = isnan(x) ? 0 : O.cents(x)

mutable struct Flow
    cells::Dict{FlowKey,FlowCounts}
    owners::Array{OwnerCounts,3}
    tape::Vector{TraceRow}
    examples::Dict{Tuple{Symbol,Symbol,Symbol,Symbol,Bool,Bool},TraceRow}
end
function Flow(funded::Bool)
    cells = Dict(k => ntuple(_ -> 0,length(FLOW)) for k in flow_keys(funded))
    return Flow(cells,fill(ntuple(_ -> 0,length(OWNER)),1000,4,2),TraceRow[],Dict())
end

function accumulate!(flow,t,id,sender,buy,order,pre,limit,z,fills,sends,post)
    w = cld(t,18000)
    who = sender==0 ? 1 : 2
    k = limit==0 ? 2 : 1
    admission,cause = classify(z,buy)
    bid,ask,cash,shares = pre
    low = cash < 0 ? -1 : Int(buy ? cash<50000 : shares<5)
    key = (w, ORIGINS[who], KINDS[k], buy ? :buy : :sell, low, z.U==0, admission)
    sf = su = cost = 0
    for f in fills
        cost += f.qty*f.price
        sf += f.owner==id
        su += f.owner==id ? f.qty : 0
    end
    n = length(fills)
    loss = z.U-z.A
    zero_fill = z.A>0 && z.X==0
    @assert sends>=0 && (z.A>0 || sends==0)
    extra = (1,values(z)...,z.A==z.Q,0<z.A<z.Q,z.A==0,z.A>0,z.X>0,zero_fill,n,sf,su,cost,
        z.Q>z.U,buy && loss>0,!buy && loss>0,cause==:none,cause==:depth_only,
        cause==:cash_only,cause==:inventory_only,cause==:mixed,loss>0,sends>0,sends,
        zero_fill && sends>0,zero_fill ? sends : 0,z.Q-z.U,buy ? loss : 0,buy ? 0 : loss,
        z.X_free-z.X,buy && n>0,!buy && n>0,z.A==0 ? sends : 0,sf>0)
    flow.cells[key] = map(+,flow.cells[key],convert(FlowCounts,extra))
    a = flow.owners[id,w,who]
    flow.owners[id,w,who] = map(+,a,convert(OwnerCounts,(1,values(z)...,z.A>0,z.X>0,n,loss>0,
        loss>0 && a[13]==0 ? t : 0,loss>0 ? t-a[14] : 0,sends,0,0,z.U==0)))
    rec = convert(TraceRow,(t,id,sender,k,Int(buy),order,pre...,limit,values(z)...,n,
        n==0 ? 0 : fills[1].owner,cost,sends,0,n==0 ? 0 : fills[1].id,sf,post...))
    push!(flow.tape,rec)
    get!(flow.examples,(ORIGINS[who],KINDS[k],admission,cause,zero_fill && sends>0,buy),rec)
end

function cancellation!(flow,t,id,pre,target,buy,price,q,post)
    w = cld(t,18000)
    a = flow.owners[id,w,1]
    flow.owners[id,w,1] = ntuple(i -> a[i]+Int(i==16 || (i==17 && q>0)),length(OWNER))
    push!(flow.tape,convert(TraceRow,(t,id,0,3,Int(buy),target,pre...,price,0,0,0,0,0,0,0,
                                    0,0,0,0,q,0,0,post...)))
end

function write_flow(f,state,dest,tracefile)
    open(joinpath(dest,"flow.csv"),"w") do io
        row(io,:window,:origin,:kind,:side,:low,:no_depth,:admission,FLOW...)
        for key in sort!(collect(keys(f.cells)))
            w,o,k,s,b,n,a = key
            row(io,w,o,k,s,b<0 ? "" : b,Int(n),a,f.cells[key]...)
        end
    end
    open(joinpath(dest,"owner.csv"),"w") do io
        row(io,:owner,:degree,:window,:origin,OWNER...)
        for id in 1:1000, w in 1:4, who in 1:2
            a = f.owners[id,w,who]
            row(io,id,length(state.agents[id].neighbors),w,ORIGINS[who],
                (i in (13,14) && a[i]==0 ? "" : a[i] for i in eachindex(a))...)
        end
    end
    open(joinpath(dest,"examples.csv"),"w") do io
        row(io,:origin,:type,:admission,:cause,:zero_propagated,TRACE...)
        for k in sort!(collect(keys(f.examples)))
            r = f.examples[k]
            row(io,k[1:5]...,(i in (9,10) && r[i]<0 ? "" : r[i] for i in eachindex(r))...)
        end
    end
    if !isnothing(tracefile)
        open(io->write(io, reinterpret(UInt8,f.tape)),tracefile,"w")
    end
end
