"""Offline cross-checks on the small witnesses written by tests.jl."""
from pathlib import Path
import reconcile as rc
from reconcile import require

NAMES = """branch cash-path cash-veto chain-long chain-short diamond empty
empty-market-funded-buy empty-market-funded-sell empty-market-unrestricted-buy
empty-market-unrestricted-sell excluded-draw figure2 inventory-path inventory-veto
last-ask overlap-fifo overlap-random overlap-repeat passive-and-cancel self-and-sweep
single split-delay triangle waiting-cash waiting-quote zero""".split()
SCHEMAS = dict(attempts=rc.ATTEMPT, dispatch=rc.DISPATCH, edges=rc.EDGE, events=rc.EVENT,
               opening=rc.OPEN, pending=rc.PENDING, clocks=rc.CLOCK)


def check_fixtures(folder: Path):
    require({d.name for d in folder.iterdir()} == set(NAMES), "Fixture coverage")
    attempts, edges = {}, {}
    for name in NAMES:
        t = {k: list(rc.read(folder/name/(k+".csv"), schema)) for k, schema in SCHEMAS.items()}
        a = attempts[name] = t["attempts"]
        e = edges[name] = t["edges"]
        by_seq = {x.seq:x for x in a}
        require(a and len(by_seq)==len(a) and [x.seq for x in a]==
                [d.seq for d in t["dispatch"] if d.kind in rc.KINDS], name, "Order dispatches")
        require([(v.order_id,v.size) for v in t["events"] if v.type in (0,1)] ==
                [(x.id,x.A-x.X) for x in a if x.A], name, "Submitted remainders")
        require([(v.time,v.agent_id) for v in t["events"] if v.type==4] ==
                [(d.time,d.owner) for d in t["dispatch"] if d.priority==0], name, "Credits")
        require(len({x.seq for x in e})==len(e) and sorted((x.seq,x.parent) for x in e)==
                sorted((i,p.seq) for p in a for i in range(p.first_child,p.first_child+p.sent)),
                name, "Child sequences")
        require(sorted((x.seq,x.due,x.recipient,x.sender,x.root) for x in e if not x.delivered)==
                sorted((p.seq,p.due,p.recipient,p.sender,p.root) for p in t["pending"] if p.sender),
                name, "Pending followers")
        require(sorted(x.seq for x in e if x.delivered)==sorted(x.seq for x in a if x.sender),
                name, "Delivered followers")
        for x in e:
            p = by_seq[x.parent]
            require(p.A>0 and p.sender!=x.recipient and x.sent<=x.due and x.delivered in (0,1) and
                    (p.time,p.owner,p.root,p.generation+1,p.kind,p.buy)==
                    (x.sent,x.sender,x.root,x.generation,x.kind,x.buy), name, "Parent", x)
            if x.delivered:
                c = by_seq[x.seq]
                require((c.parent,c.owner,c.time,c.sender,c.root,c.generation,c.kind,c.buy)==
                        (p.seq,x.recipient,x.due,x.sender,x.root,x.generation,x.kind,x.buy),
                        name, "Delivery", x)

    for x,y in (("empty","zero"),("overlap-random","overlap-repeat")):
        for k in SCHEMAS:
            require((folder/x/(k+".csv")).read_bytes()==(folder/y/(k+".csv")).read_bytes(), x,y,k)
    for mode in ("fifo","random"):
        u,v = [x for x in edges["overlap-"+mode] if x.recipient==5]
        require(u.root!=v.root and u.seq!=v.seq and u[4:]==v[4:], "Overlapping roots",mode)
    require([(x.sender,x.owner,x.generation) for x in attempts["figure2"] if x.owner==6] ==
            [(4,6,1),(8,6,3)], "Two routes to 6")
    u,v = edges["chain-short"]
    require(u.delivered and not v.delivered and v.due==18001 and
            [u,v._replace(delivered=1)]==edges["chain-long"], "Cutoff delivery")
    for case in ("cash-path","inventory-path","waiting-cash"):
        require([x.A for x in attempts[case]]==([1,2,0] if case=="waiting-cash" else [2,1,0]),
                case, "Funding")
    for case in (n for n in NAMES if n.startswith("empty-market-")):
        require([(x.A,x.X,x.sent) for x in attempts[case]]==
                ([(0,0,0)] if case=="empty-market-funded-buy" else [(2,0,1),(2,0,0)]),
                case, "Zero-fill contacts")
    require([(x.fills,x.sent) for x in attempts["self-and-sweep"]]==[(2,1),(2,1),(0,0)],
            "One round per order")
    return len(NAMES)
