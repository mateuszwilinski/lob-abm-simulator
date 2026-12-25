# Compare just the cached scheduling fields. Equal keys have no tie-breaker.
struct CalendarEntry
    key::Tuple{Int,Int}
    message::Dict
end
Base.isless(a::CalendarEntry, b::CalendarEntry) = isless(a.key, b.key)

"""
    EventCalendar()

Minimum heap of pending activations. Each `push!(calendar, message)` adds one
occurrence, ordered by the native `Int` fields `"activation_time"` and
`"activation_priority"`. Use a separate dictionary per occurrence and leave
it unchanged while queued. Equal payloads are allowed.

On a nonempty calendar, `first(calendar)` returns `message => (time, priority)`
without removing it. `pop!(calendar)` removes and returns the original dictionary.
"""
mutable struct EventCalendar
    const heap::BinaryMinHeap{CalendarEntry}
    EventCalendar() = new(BinaryMinHeap{CalendarEntry}())
end

Base.length(q::EventCalendar) = length(q.heap)
Base.isempty(q::EventCalendar) = isempty(q.heap)

function Base.push!(q::EventCalendar, msg::Dict)
    time = get(msg, "activation_time", nothing)
    priority = get(msg, "activation_priority", nothing)
    time isa Int || throw(ArgumentError("activation_time must be an Int"))
    priority isa Int || throw(ArgumentError("activation_priority must be an Int"))
    push!(q.heap, CalendarEntry((time, priority), msg))
    return q
end

function Base.first(q::EventCalendar)
    entry = first(q.heap)
    return Pair{Dict,Tuple{Int,Int}}(entry.message, entry.key)
end
Base.pop!(q::EventCalendar) = pop!(q.heap).message

_head(q::EventCalendar) = first(q)
_head(q::PriorityQueue) = peek(q)
_remove_head!(q::EventCalendar) = pop!(q)
_remove_head!(q::PriorityQueue) = dequeue!(q)

_schedule!(q::EventCalendar, msg) = push!(q, msg)
_schedule!(q::PriorityQueue, msg) =
    enqueue!(q, msg, (msg["activation_time"], msg["activation_priority"]))

# Individual insertions preserve the legacy sift order, including future work.
function add_new_msgs!(messages, new_msgs::Vector{Dict})
    for msg in new_msgs
        _schedule!(messages, msg)
    end
end
