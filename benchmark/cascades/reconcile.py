"""Independent, streaming reconstruction for the four natural D paths.

build(raw, compact) consumes the detailed Julia records once. check(compact)
uses just the retained per-root, per-disposition and generation records. It
does not claim to reconstruct individual edges after their removal.
"""
from bisect import insort
from collections import Counter, defaultdict, namedtuple
import csv
from hashlib import sha256
from math import isfinite, isnan
from pathlib import Path
import struct

PERIOD, END, OWNERS = 18000, 72000, 1000
WINDOWS = range(1, 5)
KINDS = {"LIMIT_ORDER": "limit", "MARKET_ORDER": "market"}
GRAPH = "d9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41"
ATTEMPT = ("seq root parent generation time owner sender kind buy ordinal id Q U A X fills "
           "sent trials price raw first_child size_z price_z before")
EDGE = "seq parent root generation sent due sender recipient kind buy delivered"
EVENT = "time type order_id size price direction agent_id cross_order cross_agent"
OPEN = "id owner price buy quantity fifo"
DISPATCH = "seq time priority owner kind added eligible choice depth last_sequence"
PENDING = "seq due priority recipient kind sender root"
CLOCK = "owner kind ordinal time due size_bits price_bits buy"
WIN = " ".join(f"sent{w} received{w} at_end{w}" for w in WINDOWS)
ROOT = ("root owner kind buy ordinal time id Q U A X fills direct trials followers submitted_followers "
        "first_generation participants max_generation elapsed pending pending_first " + WIN)
DIMS = "window origin kind side depth_class funding admission execution"
METRICS = "attempts Q U A X fills submitted executing sending sent trials eligible"
GEN = "window generation attempts submitted sent pending"
EXCHANGE = ("events cancellations self_fills live event_hash processed cancel_attempts "
            "issued remaining peak identical_pending")
TEXT = set("origin kind side depth_class funding admission execution event_hash".split())
REAL = set("price raw size_z price_z".split())


def require(ok, *info):
    if not ok:
        raise ValueError(*info)


def read(path, schema):
    fields = schema.split()
    record = namedtuple("Record", fields)
    casts = [str if k in TEXT else float if k in REAL else int for k in fields]
    with path.open(newline="") as stream:
        reader = csv.reader(stream, strict=True)
        require(next(reader, None) == fields, "Schema mismatch", path, fields)
        for i, row in enumerate(reader, 2):
            try:
                yield record(*(f(x) for f,x in zip(casts, row, strict=True)))
            except (TypeError, ValueError) as err:
                raise ValueError("Malformed row", path, i) from err


def write(folder, name, data):
    with (folder/(name+".csv")).open("x", newline="") as stream:
        writer = None
        for row in data:
            if writer is None:
                writer = csv.DictWriter(stream, row.keys(), lineterminator="\n")
                writer.writeheader()
            writer.writerow(row)
        require(writer, "No records", name)


def neighbors(path):
    require(sha256(path.read_bytes()).hexdigest() == GRAPH, "Ordered D graph")
    adj = defaultdict(dict)
    with path.open(newline="") as stream:
        for i,j,w in csv.reader(stream):
            i,j = int(i),int(j)
            require(float(w)==0.0625 and i!=j and j not in adj[i], "Bad edge")
            adj[i][j],adj[j][i] = len(adj[i]),len(adj[j])
    require(len(adj)==OWNERS and sum(map(len,adj.values()))==8000, "Graph size")
    return adj


class Events:
    """Rebuild live offers from the exchange stream, including seed orders.

    No balance model here. Check demand, book-dependent proposals and priced
    depth independently, then prove admission through remainder plus fills.
    """
    def __init__(self, raw):
        self.live, self.sides = {}, [[], []]
        self.owners = Counter()
        self.updates = []
        self.depth = self.n = self.last = self.cancelled = self.self_fills = 0
        self.events = read(raw/"events.csv", EVENT)
        self.digest = sha256()
        fifo = Counter()
        for i,e in enumerate(read(raw/"opening.csv",OPEN),1):
            fifo[e.buy,e.price] += 1
            require(i==e.id and e.fifo==fifo[e.buy,e.price] and e.quantity==1 and
                    e.buy in (0,1) and 1<=e.owner<=OWNERS, "Bad opening", e)
            self.rest(i,e.buy,e.owner,e.price,1)
        require(len(self.live)==100, "Missing opening orders")

    def rest(self, i, buy, who, p, q):
        require(p>0 and i not in self.live, "Invalid placement", i)
        self.live[i] = (buy,who,p,q)
        self.owners[who] += 1
        insort(self.sides[buy], (-p if buy else p,i))
        if not buy:
            self.depth += q

    def next(self):
        e = next(self.events, None)
        require(e and self.last<=e.time<=END, "Event order", self.n+1)
        self.digest.update(struct.pack("<qqqqdqqqq",*e))
        self.n += 1
        self.last = e.time
        return e

    def remove(self, e):
        buy,who,p,q = self.live.pop(e.order_id)
        require((e.direction,e.agent_id,e.price)==(1-2*buy,who,p) and 0<e.size<=q,
                "Passive fields",e)
        if e.size == q:
            self.owners[who] -= 1
            self.sides[buy].remove((-p if buy else p,e.order_id))
        else:
            require(e.type==4, "Partial cancellation",e)
            self.live[e.order_id] = (buy,who,p,q-e.size)
        if not buy:
            self.depth -= e.size

    def cancel(self,d):
        if not self.owners[d.owner]:
            return
        e = self.next()
        require(e.type==3 and e.cross_order==e.cross_agent==-1 and
                (e.agent_id,e.time)==(d.owner,d.time),"Expected cancellation",e)
        self.remove(e)
        self.cancelled += 1

    def attempt(self, a):
        require(self.n==a.before and self.last<=a.time and not self.updates, "Pre-dispatch events",a)
        lim = a.kind=="LIMIT_ORDER"
        require(isfinite(a.size_z) and a.Q==round(max(1,5+1.5*a.size_z)), "Size mark",a)
        if lim:
            asks,bids = self.sides
            anchor = (asks[0][0]-bids[0][0])/2 if asks and bids else 100.
            require(a.raw==anchor+2*a.price_z and a.raw>0 and
                    a.price==round(a.raw/0.01)/100, "Book-dependent quote",a)
        else:
            require(all(map(isnan,(a.price,a.raw,a.price_z))), "Market price",a)
        u = min(a.Q,self.depth) if a.buy and not lim else a.Q
        require(0<=a.fills<=a.X<=a.A<=a.U==u, "Invalid units",a)
        if not a.A:
            return
        left = a.A
        while self.sides[1-a.buy] and left:
            _,oid = self.sides[1-a.buy][0]
            buy,who,p,q = self.live[oid]
            if lim and (p>a.price if a.buy else p<a.price):
                break
            e = self.next()
            require((e.time,e.type,e.order_id,e.size,e.cross_order,e.cross_agent)==
                    (a.time,4,oid,min(q,left),a.id,a.owner), "Execution linkage",a,e)
            self.self_fills += who==a.owner
            self.remove(e)
            self.updates.append(who)
            left -= e.size
        require(self.n-a.before==a.fills and left+a.X==a.A, "Fill count or remainder",a)
        e = self.next()
        require((e.time,e.type,e.order_id,e.size,e.direction,e.agent_id,e.cross_order,e.cross_agent)==
                (a.time,int(lim),a.id,left,1-2*a.buy,a.owner,-1,-1) and
                (e.price==a.price if lim else isnan(e.price)), "Submission linkage",a,e)
        if lim and left:
            self.rest(a.id,a.buy,a.owner,e.price,left)

    def finish(self):
        require(next(self.events,None) is None and not self.updates,"Unlinked events")
        return dict(events=self.n, cancellations=self.cancelled, self_fills=self.self_fills,
                    live=len(self.live), event_hash=self.digest.hexdigest())


def category(buy, q, u, a, x):
    return ("buy" if buy else "sell", "none" if not u else "partial" if u<q else "full",
            "untested" if not u else "clear" if a==u else "cash" if buy else "inventory",
            "suppressed" if not a else "reduced" if a<q else "full",
            "unsubmitted" if not a else "positive" if x else "zero")


def metrics(source, q, u, a, x, fills, sent, trials):
    return dict(attempts=1,Q=q,U=u,A=a,X=x,fills=fills,submitted=int(a>0),executing=int(x>0),
                sending=int(sent>0),sent=sent,trials=trials,eligible=trials-int(not source and a>0))


def window(t):
    return (t-1)//PERIOD+1


def bits(x):
    return struct.unpack("<Q",struct.pack("<d",x))[0]


class Cascade:
    """One bounded summary per source, with an owner bit set for each visitor."""
    __slots__ = ("source", "visits", "depth", "last", "first", "submitted", "sends", "received",
                 "pending", "pending_first", "at_end")

    def __init__(self,a):
        self.source = a
        self.visits = 1 << a.owner
        self.last = a.time
        self.depth = self.first = self.submitted = self.pending = self.pending_first = 0
        self.sends, self.received, self.at_end = [0]*4, [0]*4, [0]*4

    def visit(self,a):
        self.visits |= 1 << a.owner
        self.first += a.generation==1
        self.submitted += a.A>0
        self.received[window(a.time)-1] += 1
        self.last = a.time
        self.depth = max(self.depth,a.generation)

    def row(self):
        a = self.source
        fields = (a.seq,a.owner,KINDS[a.kind],a.buy,a.ordinal,a.time,a.id,a.Q,a.U,a.A,a.X,a.fills,
                  a.sent,a.trials,sum(self.received),self.submitted,self.first,self.visits.bit_count(),
                  self.depth,self.last-a.time,self.pending,self.pending_first,
                  *(x for pair in zip(self.sends,self.received,self.at_end) for x in pair))
        return dict(zip(ROOT.split(),fields,strict=True))


class Calendar:
    """Audit the insertion ledger and tie positions without re-running the model."""
    def __init__(self,raw):
        self.pending, self.groups = {},defaultdict(list)
        self.clocks = read(raw/"clocks.csv",CLOCK)
        self.issued = self.cancels = self.n = self.identical = 0
        self.payloads = Counter()
        initial = set()
        for _ in range(3*OWNERS):
            c = next(self.clocks)
            require(c.ordinal==c.time==0 and c.due>0 and (c.owner,c.kind) not in initial and
                    (c.size_bits,c.price_bits,c.buy)==(0,0,-1),
                    "Initial clock",c)
            initial.add((c.owner,c.kind))
            self.insert(c.due,1,c.owner,c.kind)
        require(initial=={(i,k) for i in range(1,OWNERS+1) for k in (*KINDS,"CANCEL_ORDER")},
                "Initial clock coverage")
        self.peak = self.issued

    def insert(self,time,priority,owner,kind,sender=0,root=0):
        self.issued += 1
        self.pending[self.issued] = time,priority,owner,kind,sender,root
        self.groups[time,priority].append(self.issued)

    def payload(self,e,delta):
        # The symbol and priority are constant for followers on D.
        key = e.due,e.sender,e.recipient,e.kind,e.buy
        self.identical += int(delta>0 and self.payloads[key]>0)
        self.payloads[key] += delta
        if not self.payloads[key]:
            del self.payloads[key]

    def orders(self,raw,events):
        previous = 0
        cancel_ordinals = Counter()
        attempts = read(raw/"attempts.csv",ATTEMPT)
        for d in read(raw/"dispatch.csv",DISPATCH):
            self.n += 1
            k = d.time,d.priority
            group = self.groups[k]
            require(previous<=d.time<=END and d.added>=0 and d.last_sequence==self.issued+d.added
                    and 1<=d.choice<=d.eligible==(len(group) if d.priority else 1)
                    and group and group[d.choice-1]==d.seq and
                    all((d.time,p) not in self.groups for p in range(d.priority)),
                    "Dispatch order",d)
            previous = d.time
            group.pop(d.choice-1)
            if not group:
                del self.groups[k]
            require(self.pending.pop(d.seq)[:4]==(*k,d.owner,d.kind),"Dispatch message",d)
            c = None
            if d.priority==1:
                c = next(self.clocks,None)
                require(c and (c.owner,c.kind,c.time)==(d.owner,d.kind,d.time) and c.due>=d.time,
                        "Clock renewal",d,c)
                self.insert(c.due,1,c.owner,c.kind)
            if d.kind=="CANCEL_ORDER":
                self.cancels += 1
                cancel_ordinals[d.owner] += 1
                require(c and c.ordinal==cancel_ordinals[d.owner] and
                        (c.size_bits,c.price_bits,c.buy)==(0,0,-1),"Cancellation renewal",d,c)
                events.cancel(d)
            elif d.kind in KINDS:
                a = next(attempts,None)
                require(a and (a.seq,a.time,a.owner,a.kind)==(d.seq,d.time,d.owner,d.kind) and
                        d.priority==1+bool(a.generation) and
                        a.first_child==(self.issued+1 if a.sent else 0),"Attempt dispatch",d,a)
                if c:
                    price = bits(a.price_z) if a.kind=="LIMIT_ORDER" else 0
                    require((c.ordinal,c.size_bits,c.price_bits,c.buy)==
                            (a.ordinal,bits(a.size_z),price,a.buy),"Source marks",a,c)
                yield a  # Stream its children before the handler's passive notifications.
                for who in events.updates:
                    self.insert(d.time,0,who,"UPDATE_ORDER")
                events.updates.clear()
            else:
                require(d.kind=="UPDATE_ORDER" and not d.priority,"Unknown message",d)
            require(d.last_sequence==self.issued and d.depth==len(self.pending),"Queue size",d)
            self.peak = max(d.depth,self.peak)
        require(next(self.clocks,None) is None and next(attempts,None) is None,
                "Orphan clock or attempt")

    def finish(self,raw):
        remaining = len(self.pending)
        last = (END,0,0)
        for p in read(raw/"pending.csv",PENDING):
            key = p.due,p.priority,p.seq
            require(p.due>END and last<key and self.pending.pop(p.seq,None)==p[1:],
                    "Pending occurrence",p)
            last = key
        require(not self.pending and remaining==self.issued-self.n,"Incomplete pending list")
        return dict(processed=self.n,cancel_attempts=self.cancels,issued=self.issued,
                    remaining=remaining,peak=self.peak,identical_pending=self.identical)


def histories(raw, graph, events, calendar, cells, generations):
    """Match each delivered occurrence once against insertion-order edges."""
    roots, active, ordinals = {}, {}, Counter()
    children = read(raw/"edges.csv",EDGE)
    for index,a in enumerate(calendar.orders(raw,events),102):
        require(a.id==index and a.kind in KINDS and 1<=a.owner<=OWNERS and a.buy in (0,1) and
                0<a.seq and 1<=a.time<=END, "Attempt chronology",a)
        source = a.generation==0
        if source:
            ordinals[a.owner,a.kind] += 1
            require(a.sender==a.parent==0 and a.seq==a.root and a.root not in roots and
                    a.ordinal==ordinals[a.owner,a.kind] and a.seq not in active and
                    (a.seq<=3*OWNERS)==(a.ordinal==1), "Source identity",a)
            roots[a.root] = Cascade(a)
        else:
            e = active.pop(a.seq,None)
            require(e and e.delivered==1 and a.ordinal==0 and
                    (a.root,a.parent,a.generation,a.time,a.sender,a.owner,a.kind,a.buy)==
                    (e.root,e.parent,e.generation,e.due,e.sender,e.recipient,e.kind,e.buy),
                    "Follower without exact matching message",a,e)
            calendar.payload(e,-1)
            roots[a.root].visit(a)
        events.attempt(a)
        w = window(a.time)
        r = roots[a.root]
        r.sends[w-1] += a.sent
        require(a.trials==(len(graph[a.owner]) if a.A else 0) and
                0<=a.sent<=a.trials-int(not source and a.A>0),"Broadcast size",a)
        last_pos = -1
        future = 0
        for seq in range(a.first_child,a.first_child+a.sent):
            e = next(children,None)
            require(e and e.seq==seq and a.seq<e.seq and e.due>=e.sent and
                    e.delivered==int(e.due<=END) and e.recipient!=a.sender and
                    (e.parent,e.root,e.generation,e.sent,e.sender,e.kind,e.buy)==
                    (a.seq,a.root,a.generation+1,a.time,a.owner,a.kind,a.buy),
                    "Child link",a,e)
            pos = graph[a.owner].get(e.recipient,-1)
            require(pos>last_pos, "Invalid, duplicate or reordered contact",a,e)
            last_pos = pos
            # Count messages in flight directly from their lifetime. This
            # is independent of the sent-minus-received window calculation.
            for boundary in range(w, min(window(e.due),5)):
                r.at_end[boundary-1] += 1
            active[e.seq] = e
            calendar.payload(e,1)
            calendar.insert(e.due,2,e.recipient,e.kind,e.sender,e.root)
            future += 1-e.delivered
        dims = (w,"source" if source else "follower",KINDS[a.kind],*category(a.buy,a.Q,a.U,a.A,a.X))
        cells[dims].update(metrics(source,a.Q,a.U,a.A,a.X,a.fills,a.sent,a.trials))
        generations[w,a.generation].update(attempts=1,submitted=int(a.A>0),sent=a.sent,pending=future)
    require(next(children,None) is None,"Unmatched edge")
    for e in active.values():
        require(not e.delivered and e.due>END,"Undelivered due edge",e)
        roots[e.root].pending += 1
        roots[e.root].pending_first += e.generation==1
    return roots


def build(raw: Path, compact: Path):
    """Rebuild one natural D path. All CSV destinations must be fresh."""
    graph, events = neighbors(raw/"network.csv"), Events(raw)
    cells, generations = defaultdict(Counter),defaultdict(Counter)
    calendar = Calendar(raw)
    roots = histories(raw,graph,events,calendar,cells,generations)
    compact.mkdir(exist_ok=True,parents=True)
    write(compact,"exchange",[events.finish()|calendar.finish(raw)])
    write(compact,"roots",(r.row() for r in roots.values()))
    write(compact,"disposition",(dict(zip(DIMS.split(),key,strict=True))|dict(row)
                                 for key,row in sorted(cells.items())))
    write(compact,"generations",(dict(window=w,generation=g,**row)
                                 for (w,g),row in sorted(generations.items())))
    del roots
    for name,data in tables(compact).items():
        write(compact,name,data)


def check(compact: Path):
    """Check all independent margins and recompute each published summary."""
    for name,data in tables(compact).items():
        with (compact/(name+".csv")).open(newline="") as stream:
            reader = csv.reader(stream,strict=True)
            require(next(reader,None)==list(data[0]) and
                    list(reader)==[list(map(str,row.values())) for row in data],
                    "Changed summary",name)


def ratio(num,den):
    return format(num/den,".12g") if den else ""


def root_margins(folder):
    """Disjoint window accounting for every root, including earlier starts."""
    status, by_window, source = defaultdict(Counter),defaultdict(Counter),defaultdict(Counter)
    inherited = defaultdict(Counter)
    ordinals, ids = Counter(),set()
    last, order = 0,101
    for r in read(folder/"roots.csv",ROOT):
        ordinals[r.owner,r.kind] += 1
        require(r.root>0 and r.root not in ids and last<=r.time<=END and r.time>0 and
                order<r.id and 1<=r.owner<=OWNERS and r.kind in KINDS.values() and r.buy in (0,1)
                and r.ordinal==ordinals[r.owner,r.kind],"Root identity",r)
        ids.add(r.root)
        last,order = r.time,r.id
        source[window(r.time), "source",r.kind,*category(r.buy,r.Q,r.U,r.A,r.X)].update(
            metrics(True,r.Q,r.U,r.A,r.X,r.fills,r.direct,r.trials))
        require(r.Q>0 and 0<=r.fills<=r.X<=r.A<=r.U<=r.Q and bool(r.fills)==bool(r.X) and
                0<=r.direct<=r.trials and bool(r.trials)==bool(r.A) and
                r.direct==r.first_generation+r.pending_first and 0<=r.pending_first<=r.pending and
                0<=r.submitted_followers<=r.followers and 0<=r.first_generation<=r.followers and
                1+r.first_generation<=r.participants<=min(OWNERS,r.followers+1) and
                0<=r.elapsed<=END-r.time and
                (not r.followers and not r.elapsed and not r.max_generation or
                 1<=r.max_generation<=1+r.followers-r.first_generation and r.first_generation) and
                (r.max_generation>1)==(r.followers>r.first_generation) and
                bool(r.direct)==bool(r.followers+r.pending), "Root values",r)
        pending = received = 0
        for w in WINDOWS:
            sent,n = getattr(r,f"sent{w}"),getattr(r,f"received{w}")
            size = pending+sent-n
            require(size==getattr(r,f"at_end{w}") and min(size,sent,n)>=0 and (w>=window(r.time) or not(n or sent)) and
                    (w<=window(r.time) or pending or not(n or sent)) and
                    (not sent or n or w==window(r.time)) and
                    (w!=window(r.time) or sent>=r.direct) and
                    (w<=window(r.time+r.elapsed) or not(n or sent)) and
                    (not r.followers or w!=window(r.time+r.elapsed) or n),
                    "Root-window flow",r.root,w)
            received += n
            by_window[w].update(sources=int(w==window(r.time)),followers=n,sent=sent,
                                pending_start=pending,pending_end=size,
                                open_roots=int(size>0),open_followers=received if size else 0)
            pending=size
        require((received,pending)==(r.followers,r.pending),"Root balance",r)
        inherited[r.kind,"buy" if r.buy else "sell"].update(
            attempts=1+received,submitted=int(r.A>0)+r.submitted_followers,sent=received+pending)
        group=status["open" if pending else "complete","submitted" if r.A else "suppressed"]
        group.update(roots=1,zero_child=int(not r.direct),followers=received,
                     submitted_followers=r.submitted_followers,first_generation=r.first_generation,
                     later_generations=received-r.first_generation,pending=pending,
                     pending_first=r.pending_first,participant_pairs=r.participants,
                     repeat_visits=1+received-r.participants,elapsed_total=r.elapsed)
        for k,x in (("largest",received),("max_generation",r.max_generation),("max_elapsed",r.elapsed)):
            group[k]=max(group[k],x)
    return status,by_window,source,inherited


def dispositions(folder,source,inherited):
    """Reconstruct counts by dispatch window and by direction of contact."""
    grouped, triggers = defaultdict(Counter),defaultdict(Counter)
    seen = set()
    ndims = len(DIMS.split())
    for r in read(folder/"disposition.csv",DIMS+" "+METRICS):
        key = r[:ndims]
        n = r.attempts
        is_source = r.origin=="source"
        require(key not in seen and r.window in WINDOWS and r.origin in ("source","follower")
                and r.kind in KINDS.values() and r.side in ("buy","sell") and
                key[3:]==category(r.side=="buy",r.Q,r.U,r.A,r.X),"Disposition key",r)
        seen.add(key)
        require(0<n<=r.Q and 0<=r.executing<=r.fills<=r.X<=r.A<=r.U<=r.Q and
                r.submitted==n*bool(r.A) and r.executing==n*bool(r.X) and
                (r.U==r.Q or r.side=="buy" and r.kind=="market") and
                (r.kind!="market" or r.side!="buy" or r.X==r.A) and
                0<=r.sending<=r.submitted<=r.trials and bool(r.trials)==bool(r.A) and
                r.eligible==r.trials-(0 if is_source else r.submitted) and
                r.sending<=r.sent<=r.eligible and bool(r.sending)==bool(r.sent),
                "Inconsistent disposition",r)
        row = dict(zip(METRICS.split(),r[ndims:],strict=True))
        if is_source:
            require(source.pop(key,None)==row,"Source disposition",r)
        grouped[r.window,r.origin].update(row)
        t = triggers[r.kind,r.side]
        t.update(attempts=n,submitted=r.submitted,sending=r.sending,sent=r.sent,
                 zero_submitted=r.submitted-r.executing,
                 zero_sending=r.sending if not r.X else 0,
                 zero_sends=r.sent if not r.X else 0)
    require(not source,"Missing source cells")
    require(inherited.keys()==triggers.keys() and
            all(triggers[key][k]==v for key,row in inherited.items() for k,v in row.items()),
            "Kind or side totals differ from inherited root attributes")
    rows = [dict(kind=k,side=d,**t,zero_share_of_sends=ratio(t["zero_sends"],t["sent"]),
                 zero_share_of_submissions=ratio(t["zero_submitted"],t["submitted"]))
            for (k,d),t in sorted(triggers.items())]
    return grouped,rows


def check_generations(folder,cells,total):
    """Messages still pending at T are classified by their parent's window and generation."""
    seen, groups, levels = set(),defaultdict(Counter),defaultdict(Counter)
    for r in read(folder/"generations.csv",GEN):
        key = r.window,r.generation
        require(key not in seen and r.window in WINDOWS and 0<=r.generation<=total["max_generation"]
                and 0<=r.submitted<=r.attempts and r.attempts>0 and 0<=r.pending<=r.sent and
                (r.submitted or not r.sent),"Generation cell",r)
        seen.add(key)
        groups[r.window,"source" if not r.generation else "follower"].update(
            attempts=r.attempts,submitted=r.submitted,sent=r.sent)
        levels[r.generation].update(attempts=r.attempts,sent=r.sent,pending=r.pending)
    require(groups.keys()==cells.keys(),"Generation coverage")
    for k,row in groups.items():
        require(all(cells[k][m]==v for m,v in row.items()),"Generation totals",k)
    require(len(levels)==total["max_generation"]+1 and
            levels.get(1,{}).get("attempts",0)==total["first_generation"] and
            sum(row["pending"] for row in levels.values())==total["pending"],
            "Generation coverage or pending counts")
    for g,row in levels.items():
        require(row["sent"]==row["pending"]+levels.get(g+1,{}).get("attempts",0),
                "Unbalanced generation",g)


def totals(source,follower):
    return dict(sources=source["attempts"],followers=follower["attempts"],
                submitted_sources=source["submitted"],submitted_followers=follower["submitted"],
                source_sends=source["sent"],follower_sends=follower["sent"],
                source_executing=source["executing"],follower_executing=follower["executing"],
                source_X=source["X"],follower_X=follower["X"],
                **{k:source[k]+follower[k] for k in METRICS.split()})


def tables(folder):
    status, by_window, source, inherited = root_margins(folder)
    cells, triggers = dispositions(folder,source,inherited)
    windows = []
    pending = 0
    for w in WINDOWS:
        # Use get() to avoid manufacturing a generation when there were no deliveries.
        pair = [cells.get((w,k),Counter()) for k in ("source","follower")]
        row,counts = by_window[w],totals(*pair)
        require(all(row[k]==counts[k] for k in ("sources","followers","sent")) and
                pending==row["pending_start"] and
                pending+counts["sent"]==counts["followers"]+row["pending_end"],
                "Unbalanced window",w)
        pending = row["pending_end"]
        windows.append(dict(window=w,start=1+PERIOD*(w-1),end=PERIOD*w,
                            **(counts|dict(row)),open_attempts=row["open_followers"]+row["open_roots"]))
    overall = {o:Counter() for o in ("source","follower")}
    for (_,origin),cell in cells.items():
        overall[origin].update(cell)
    total = totals(**overall)
    require(total["sources"] and total["sent"]==pending+total["followers"],"Unbalanced horizon")
    by_status = Counter()
    maxima = ("largest","max_generation","max_elapsed")
    for counts in status.values():
        by_status.update(counts)
    for k in maxima:
        total[k] = max(v[k] for v in status.values())
    open_roots, open_followers = (windows[-1][k] for k in ("open_roots","open_followers"))
    opened = status.get(("open","submitted"),Counter())
    require(opened["roots"]==open_roots and opened["followers"]==open_followers and
            opened["pending"]==pending and not status.get(("open","suppressed")) and
            by_status["roots"]==total["sources"] and by_status["followers"]==total["followers"] and
            by_status["submitted_followers"]==total["submitted_followers"] and
            by_status["first_generation"]+by_status["pending_first"]==total["source_sends"] and
            by_status["first_generation"]+by_status["later_generations"]==total["followers"] and
            by_status["participant_pairs"]+by_status["repeat_visits"]==total["attempts"],
            "Inconsistent status totals")
    total.update(pending=pending,open_roots=open_roots,open_followers=open_followers,
                 pending_fraction=ratio(pending,total["sent"]),
                 open_follower_fraction=ratio(open_followers,total["followers"]),
                 open_attempt_fraction=ratio(open_followers+open_roots,total["attempts"]))
    for k in ("first_generation","later_generations","participant_pairs","repeat_visits","zero_child"):
        total[k] = by_status[k]
    check_generations(folder,cells,total)
    (exchange,) = read(folder/"exchange.csv",EXCHANGE)
    require(exchange.events==total["submitted"]+total["fills"]+exchange.cancellations and
            0<=exchange.self_fills<=total["fills"] and 0<=exchange.cancellations<=exchange.cancel_attempts and
            exchange.processed==total["attempts"]+total["fills"]+exchange.cancel_attempts and
            exchange.remaining==3*OWNERS+pending and exchange.issued==exchange.processed+exchange.remaining and
            exchange.peak>=exchange.remaining and 0<=exchange.identical_pending<=total["sent"] and
            exchange.live>=0 and len(bytes.fromhex(exchange.event_hash))==32,"Exchange totals")
    return dict(windows=windows,triggers=triggers,summary=[total],
                status=[dict(status=s,source=a,**row) for (s,a),row in sorted(status.items())])
