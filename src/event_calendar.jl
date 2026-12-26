# Raw inspection is deterministic. Trading policy is applied only at dispatch.
struct CalendarEntry
    key::Tuple{Int,Int}
    sequence::Int
    message::Dict
end
Base.isless(a::CalendarEntry, b::CalendarEntry) = isless((a.key, a.sequence), (b.key, b.sequence))

"""
    EventCalendar()

Schedule one occurrence per `push!(calendar, message)`. Use a separate dictionary
per occurrence and leave it unchanged while queued. Both scheduling fields must
be native `Int` values. Equal payloads are allowed.

`first(calendar)` returns `message => (time, priority)` in raw time, numeric
priority and insertion order. `pop!(calendar)` removes that same dictionary.
Neither operation samples a trading winner. See [`run_simulation`](@ref) for
dispatch order.
"""
mutable struct EventCalendar
    const heap::BinaryMinHeap{CalendarEntry}
    const active::Vector{CalendarEntry}
    sequence::Int
    rng::Xoshiro
    EventCalendar() = new(BinaryMinHeap{CalendarEntry}(), CalendarEntry[], 0)
end

Base.length(q::EventCalendar) = length(q.heap) + length(q.active)
Base.isempty(q::EventCalendar) = isempty(q.active) && isempty(q.heap)

function Base.push!(q::EventCalendar, msg::Dict)
    time = get(msg, "activation_time", nothing)
    priority = get(msg, "activation_priority", nothing)
    time isa Int || throw(ArgumentError("activation_time must be an Int"))
    priority isa Int || throw(ArgumentError("activation_priority must be an Int"))
    entry = CalendarEntry((time, priority), Base.checked_add(q.sequence, 1), msg)
    if !isempty(q.active) && first(q.active).key[1] == time
        insert!(q.active, searchsortedfirst(q.active, entry), entry)
    else
        push!(q.heap, entry)
    end
    q.sequence = entry.sequence
    return q
end

_active_first(q) = !isempty(q.active) && (isempty(q.heap) || isless(first(q.active), first(q.heap)))

function Base.first(q::EventCalendar)
    entry = _active_first(q) ? first(q.active) : first(q.heap)
    return Pair{Dict,Tuple{Int,Int}}(entry.message, entry.key)
end
Base.pop!(q::EventCalendar) = (_active_first(q) ? popfirst!(q.active) : pop!(q.heap)).message

_head(q::EventCalendar) = first(q)
_head(q::PriorityQueue) = peek(q)
_remove_head!(q::EventCalendar) = pop!(q)
_remove_head!(q::PriorityQueue) = dequeue!(q)

_schedule!(q::EventCalendar, msg) = push!(q, msg)
_schedule!(q::PriorityQueue, msg) =
    enqueue!(q, msg, (msg["activation_time"], msg["activation_priority"]))

function add_new_msgs!(messages, new_msgs::Vector{Dict})
    for msg in new_msgs
        _schedule!(messages, msg)
    end
end

enqueue_replies!(q, replies, ledger) = add_new_msgs!(q, replies)

# A typed legacy queue can convert a dictionary key on insertion. Transfer
# the claim exactly once to the converted dictionary that will be dequeued.
function enqueue_replies!(q::PriorityQueue{K}, replies, ledger::Ledger) where K
    for msg in replies
        stored = convert(K, msg)
        _schedule!(q, stored)
        if stored !== msg && haskey(ledger.pending, ClaimKey(msg))
            ledger.pending[ClaimKey(stored)] = pop!(ledger.pending, ClaimKey(msg))
        end
    end
end
