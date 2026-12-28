"""Offline scientific checks and paired tables for the fixed 1.4e-IIa pilot."""
import argparse
import csv
import hashlib
import io
import itertools
import json
import math
import statistics
import struct
import sys
import tomllib
from collections import Counter, defaultdict
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from opening_study import audit as opening

BLOCKS = [(17, 100), (24, 100), (17, 0), (17, 1000)]
BUDGET = dict(unrestricted=None, generous=5000, mild=500, intermediate=100, strong=25, five=5, extreme=2)
METHODS = ("common", "natural")
ORIGINS = ("source", "follower")
SIDES = ("buy", "sell")
WINDOWS = range(1, 5)
OWNERS = range(1, 1001)
PERIOD = 18000
D_GRAPH = opening.GRAPH
REFERENCE = {
    (17, 0): hashlib.sha256().hexdigest(),
    (17, 100): "dd6bba6cf812385f89bb25a9ea3344ae0b5880f6f21e9dc3a05e478c3b4cc32d",
    (24, 100): "f7c2f3eb95afe0910a492f6d4df1c164e933951cc1ee1cc897cf9b2f26dcf964",
    (17, 1000): "0ec296c5217165268e2157480ab551e7cbd455da23c3578f1f7e54ddc0ecaba4",
}
FIVE_1000 = "4c18d7b1af5b05308aeb8679d1abde0cf1f7aae0264462820ed44417597f3562"


def require(test, *detail):
    if not test:
        raise ValueError(*detail)


def rejects(f, reason):
    try:
        f()
    except ValueError as exc:
        if reason in str(exc):
            return
        raise
    raise AssertionError(f"Undetected negative control: {reason}")


def hashed(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def joined(lines):
    return hashlib.sha256("\n".join(lines).encode()).hexdigest()


def ratio(x, n):
    return x/n if n else None


def keyed(data, key, expected, label):
    result = {}
    for r in data:
        k = key(r)
        require(k not in result, "duplicate key", label, k)
        result[k] = r
    require(result.keys() == set(expected), "missing or unexpected keys", label)
    return result


def config(cfg, template, seed, v, regime):
    b = BUDGET[regime]
    require(cfg["seed"] == seed and cfg["init_volume"] == v, "wrong seed or volume")
    for field in ("symbol", "levels"):
        require(cfg[field] == template[field], f"wrong {field}")
    g = template["groups"][0].copy()
    if b is None:
        del g["money"], g["shares"]
        g["funding"] = "unrestricted"
    else:
        g.update(shares=b, money=100.0*b)
    expected = dict(template, seed=seed, init_volume=v, groups=[g])
    # Canonical JSON also distinguishes integer and floating-point TOML fields.
    require(json.dumps(cfg, sort_keys=True) == json.dumps(expected, sort_keys=True), "configuration")


def key(r):
    return int(r["seed"]), int(r["volume"]), r["regime"], r["method"]


def identities(records):
    expected = [(s, v, g, m) for s, v in BLOCKS for g in BUDGET for m in METHODS]
    index = keyed(records, key, expected, "manifest")
    for (s, v, g, m), r in index.items():
        common = index[s, v, g, "common"]
        require(common["order_hash"] == REFERENCE[s, v], "wrong donor", s, v, g)
        reuse = m == "natural" and (g == "extreme" or (s, v) in ((17, 0), (17, 100)))
        require(r["run_id"] == f"{s}-{v}-{g}-{'common' if reuse else m}" and
                int(r["reused"]) == reuse and (r["identity"] == common["identity"]) == (reuse or m == "common"),
                "invalid reuse", key(r))
        require(r["B"] == ("" if BUDGET[g] is None else str(BUDGET[g])), "wrong B", key(r))
    require(len({r["identity"] for r in records}) == 40, "distinct path count")
    return index


def opening_state(rows, v, b, donor, degrees):
    require(len(rows) == v, "opening count", v)
    raw = []
    raw_bytes = hashlib.sha256()
    for r in rows:
        word, owner = int(r["raw_hex"], 16), int(r["sampled"])
        raw_bytes.update(struct.pack("<QQ", word, owner))
        p, = struct.unpack("<d", struct.pack("<Q", word))
        require(owner in OWNERS and math.isfinite(p) and p > 0, "sampled owner or price", r)
        raw.append((owner, round(p/0.01), p < 100, word))
    lock = len({bid for _, p, bid, _ in raw if p == 10000}) == 2
    orders, changes, fifo = [], {}, Counter()
    for i, (r, (old, p, bid, _)) in enumerate(zip(rows, raw), 1):
        if lock and p == 10000:
            p += -1 if bid else 1
        orders.append((i, old, p, bid))
        fifo[p, bid] += 1
        opening.check(r, id=i, symbol="ABC", quantity=1, price_cents=p, bid=int(bid), fifo=fifo[p, bid])
        owner, rank = int(r["owner"]), int(r["rank"])
        require(owner in OWNERS and rank >= 0 and (rank > 0) == (old != owner), "invalid owner or rank")
        if old != owner:
            changes[i] = dict(r, side="bid" if bid else "ask",
                              degree_from=str(degrees[old]), degree_to=str(degrees[owner]))
    if donor is None:
        require(not changes, "unexpected unrestricted transfer")
    else:
        opening.transfers(orders, changes, donor, degrees)
    state = opening.Holdings(orders, {i:int(r["owner"]) for i,r in changes.items()})
    require(b is None or state.B_min <= b, "opening infeasible")
    return state, raw_bytes.hexdigest()


def load_design(root):
    design = root/"design"
    for filename, sha in (
        ("network_D.csv", D_GRAPH),
        ("template.toml", "fc309bea468e914070b69896ad7c3a5c25b19071159fedbb43f9fb62f51c711c"),
        ("study.toml", "e9295c016539a938f9683847bf862e7de4c5594046947d51cd29c38fc8fe3cb2"),
    ):
        require(hashed(design/filename) == sha, "design digest", filename)
    opening.design(root)
    degrees = opening.degrees(root)
    folder = root/"manifest"
    template = tomllib.loads((design/"template.toml").read_text())
    require(hashed(folder/"pilot.toml") == hashed(HERE/"pilot.toml"), "pilot design")
    def graph(p):
        require(hashed(p) == D_GRAPH, "graph hash")
    graph(folder/"configs/network_D.csv")
    rejects(lambda: graph(folder/"registry.csv"), "graph hash")
    registry = list(opening.rows(folder/"registry.csv"))
    require(len(registry) == 1000 and {int(r["id"]) for r in registry} == set(OWNERS), "agent registry")
    for pos, r in enumerate(registry, 1):
        opening.check(r, position=pos, degree=degrees[int(r["id"])])
    records = list(opening.rows(folder/"manifest.csv"))
    index = identities(records)
    orders = defaultdict(list)
    for r in opening.rows(folder/"orders.csv"):
        orders[key(r)].append(r)
    damaged = orders[17,100,"generous","common"].copy()
    damaged[0] = dict(damaged[0], owner="0")
    rejects(lambda: opening_state(damaged,100,5000,2,degrees), "invalid owner or rank")
    # Compare complete recipient vectors before any deduplication.
    for (s,v,g,m),r in index.items():
        common = orders[s,v,g,"common"]
        rows = orders[s,v,g,m]
        changed = sum(a["owner"] != b["owner"] for a,b in zip(common,rows))
        require((changed == 0) == (m=="common" or r["reused"]=="1"), "opening reuse")
        if (s,v,g,m)==(17,1000,"five","natural"):
            require(changed == 34, "ownership contrast")
            for arm in (rows,common):
                opening.check(arm[785], sampled=99, owner=664, bid=0, price_cents=10469)
        if (s,v,g,m)==(24,100,"extreme","natural"):
            opening.check(rows[52],sampled=603,owner=37,bid=0)
    states, samples, streams = {}, {}, {}
    root_src = HERE.parents[1]
    paths = [root_src/"Project.toml", root_src/"Manifest.toml"]
    for part in ("src", "experiments", "benchmark"):
        paths.extend(p for p in (root_src/part).rglob("*") if p.suffix in (".jl",".toml"))
    code = joined(["julia=1.12.4","word=64","endian=little","threads=1","openblas=1"] +
                  sorted(f"{p.relative_to(root_src)} {hashed(p)}" for p in paths))
    path_hash = hashlib.sha256(struct.pack("<d",100.0)*72000).hexdigest()
    for (s,v,g,m), r in index.items():
        cfg = folder/"configs"/f"{s}-{v}-{g}.toml"
        config(tomllib.loads(cfg.read_text()), template, s, v, g)
        b = BUDGET[g]
        state, raw = opening_state(orders.pop(key(r), []), v, b, 2 if m=="common" else b, degrees)
        opening.check(r, accounts_hash=opening.account_hash(state,b), raw_hash=raw,
                      order_hash=state.fields["actual"], config_hash=hashed(cfg),
                      content_hash=code, fundamental_hash=path_hash, bid_cents=state.total_c,
                      ask_units=state.total_s, committed_owners=state.fields["owners"],
                      sampled_changes=state.fields["moved_bids"]+state.fields["moved_asks"])
        if (s, v, g, m) == (17, 1000, "five", "natural"):
            require(r["order_hash"] == FIVE_1000, "natural five hash")
        if (s,v)==(17,100):
            opening.check(r,bid_cents=465563,ask_units=52,sampled_changes=0)
        if (s,v,g)==(17,1000,"five"):
            opening.check(r,bid_cents=4833597,ask_units=501,
                          committed_owners=624 if m=="common" else 613,
                          sampled_changes=35 if m=="common" else 1)
        fields = ("seed volume regime B order_hash accounts_hash raw_hash price_tail owner_tail "
                  "config_hash fundamental_hash registry_hash agent_hash tie_hash content_hash")
        require(r["identity"] == joined([r[f] for f in fields.split()]), "identity", key(r))
        draw = (raw, r["price_tail"], r["owner_tail"])
        tails = (r["agent_hash"], r["tie_hash"])
        require(samples.setdefault((s,v),draw)==draw and streams.setdefault(s,tails)==tails,
                "changed initial streams", key(r))
        states[r["run_id"]] = state
    require(not orders, "unregistered starting orders")
    rejects(lambda: identities(records[1:]), "missing or unexpected")
    rejects(lambda: identities(records+[records[0]]), "duplicate key")
    altered = [dict(r) for r in records]
    alt = next(r for r in altered if r["reused"]=="1")
    alt["reused"] = "0"
    rejects(lambda: identities(altered), "invalid reuse")
    commons = [dict(r,order_hash="wrong") if r["method"]=="common" else r for r in records]
    rejects(lambda: identities(commons), "wrong donor")
    for field, value in (("seed",0),("symbol","XYZ"),("levels",3)):
        rejects(lambda: config(dict(template, **{field:value}),template,17,100,"generous"),f"wrong {field}")
    return index, states, degrees


COMMON = "attempts Q U A X L E X_free submitted positive fills financial sends".split()
FLOW = COMMON + ("full reduced suppressed zero_fill self_fills self_units value_cents depth cash "
                 "inventory none depth_only cash_only inventory_only mixed sending zero_sending "
                 "zero_sends depth_units cash_units inventory_units missed positive_buys positive_sells "
                 "suppressed_sends self_aggressors").split()
ADMISSION = ("full", "reduced", "suppressed")


def numbers(r, fields):
    values = {k:int(r[k]) for k in fields}
    require(min(values.values()) >= 0, "negative counts", r)
    return values


def check_flow(r, b):
    c = numbers(r, FLOW)
    n = c["attempts"]
    q,u,a,x = (c[k] for k in ("Q","U","A","X"))
    require(x <= a <= u <= q and q >= n and a == x+c["L"]+c["E"] and
            x <= c["X_free"] <= u and c["missed"] == c["X_free"]-x <= u-a, "quantity identity", r)
    require(q-u == c["depth_units"] >= c["depth"] and
            all(bool(c[k]) == bool(c[k+"_units"]) for k in ("depth","cash","inventory")) and
            u-a == c["cash_units"]+c["inventory_units"] >= c["financial"], "loss units", r)
    require(sum(c[k] for k in ADMISSION)==n==c[r["admission"]] and
            c["submitted"]==n-c["suppressed"]==c["positive"]+c["zero_fill"] and
            (c["full"]==n)==(q==a) and a >= c["submitted"] and
            bool(c["submitted"])==bool(a) and q-a>=n-c["full"], "admission", r)
    require(c["none"]==c["full"] and c["depth"]==c["depth_only"]+c["mixed"] and
            c["cash"]==c["cash_only"]+c["mixed"] and c["inventory"]==c["inventory_only"] and
            c["financial"]==c["cash"]+c["inventory"] and
            n==c["none"]+c["depth_only"]+c["financial"], "cause totals", r)
    buy = r["side"]=="buy"
    if b is None:
        require(a==q, "unrestricted loss", r)
    if r["kind"]=="limit":
        require(not c["E"], "expired limit", r)
    else:
        require(not c["L"], "rested market", r)
    require(not (c["inventory"]+c["inventory_units"] if buy else c["cash"]+c["cash_units"]),
            "wrong asset", r)
    if b and buy and r["kind"]=="market":
        require(c["X_free"]==u and a==x, "funded market buy", r)
    else:
        require(q==u, "depth ineligible", r)
    require(not n or (int(r["no_depth"])==int(u==0) and (not u or u>=n)), "U flag", r)
    require(c["positive"]<=c["fills"]<=x and c["self_fills"]<=c["fills"] and
            c["self_fills"]<=c["self_units"]<=x and bool(x)==bool(c["positive"])==bool(c["value_cents"]),
            "fill counts", r)
    require(c["zero_sending"]<=c["zero_fill"] and
            c["zero_sending"]<=c["sending"]<=c["submitted"] and
            c["sending"]-c["zero_sending"]<=c["positive"] and
            c["zero_sending"]<=c["zero_sends"]<=c["sends"] and
            c["sending"]<=c["sends"] and bool(c["sends"])==bool(c["sending"]), "sends", r)
    require(n or not any(c.values()), "empty stratum", r)
    require(c["positive_buys"] == (c["positive"] if buy else 0) and
            c["positive_sells"] == (0 if buy else c["positive"]) and
            c["self_aggressors"] <= min(c["positive"],c["self_fills"]) and
            not c["suppressed_sends"], "signs or suppressed sends", r)
    c.update(no_depth=n*int(r["no_depth"]))
    return c


def check_examples(folder, flow, b):
    causes = ("none","depth_only","cash_only","inventory_only","mixed")
    wanted = {(r["origin"],r["kind"],r["side"],r["admission"],k) for r in flow.values()
              for k in causes if int(r[k])}
    seen = set()
    for r in opening.rows(folder/"examples.csv"):
        q,u,a,x,l,e,free = (int(r[k]) for k in ("Q","U","A","X","L","E","X_free"))
        buy, market = r["buy"]=="1", int(r["limit"])==0
        depth, finance = q>u, u>a
        status = "suppressed" if a==0 else "full" if q==a else "reduced"
        cause = ("mixed" if depth and finance else "depth_only" if depth else
                 "cash_only" if finance and buy else "inventory_only" if finance else "none")
        kind = "market" if market else "limit"
        origin = "source" if int(r["sender"])==0 else "follower"
        sends = int(r["sends"])
        zero = a>0 and x==0 and sends>0
        opening.check(r, origin=origin, type=kind, kind=2 if market else 1,
                      admission=status,cause=cause,zero_propagated=str(zero).lower())
        require(q>0 and 0<=x<=a<=u<=q and u==(free if b and buy and market else q)
                and x==min(free,a) and 0<=free<=u and a==x+l+e and (l if market else e)==0
                and (a or sends==0), "trace quantities", r)
        require(0<=int(r["self_fills"])<=int(r["fills"])<=x and
                bool(x)==bool(int(r["fills"]))==bool(int(r["value_cents"])) and
                bool(x)==bool(int(r["first_passive_id"]))==bool(int(r["first_passive"])),
                "trace execution", r)
        if b:
            if buy:
                require(int(r["cash"])>=int(r["value_cents"])+l*int(r["limit"]), "trace cash",r)
            else:
                require(a==min(q,int(r["shares"])), "trace shares",r)
        else:
            require(not (r["cash"] or r["shares"]), "unrestricted example balance",r)
        cell = (origin,kind,"buy" if buy else "sell",status,cause,zero)
        require(cell not in seen, "duplicate trace",cell)
        seen.add(cell)
    require({k[:5] for k in seen}==wanted,"trace coverage")


def aggregate_flow(folder, b, summary, context):
    dims = ("window","origin","kind","side","admission","low","no_depth")
    flags = ("",) if b is None else ("0","1")
    expected = itertools.product(map(str,WINDOWS), ORIGINS, ("limit","market"), SIDES, ADMISSION, flags, ("0","1"))
    flow = keyed(opening.rows(folder/"flow.csv"),lambda r: tuple(r[k] for k in dims),expected,"flow")
    totals, five = defaultdict(Counter), defaultdict(Counter)
    for r in flow.values():
        c = check_flow(r,b)
        w = int(r["window"])
        for t in (w, 0):
            totals[t,r["origin"]].update(c)
            totals[t,"all"].update(c)
            if b==5:
                five[t,r["side"],int(r["low"])].update(c)
    rejects(lambda: check_flow(dict(r, mixed=int(r["mixed"])+1),b), "cause totals")
    check_examples(folder,flow,b)
    for (w,side,low),c in sorted(five.items()):
        n = c["attempts"]-c["no_depth"]
        summary["five"].append(dict(context, window=w,side=side,low=low,
            attempts=c["attempts"],U_zero=c["no_depth"],eligible=n,financial=c["financial"],
            no_financial_loss=n-c["financial"],rate=ratio(c["financial"],n),
            financial_units=c["cash_units"]+c["inventory_units"],Q=c["Q"]))
    return totals


def activities(folder, degrees, flow, b):
    cells = defaultdict(Counter)
    fields = COMMON + ["cancel_attempts", "cancelled", "no_depth"]
    owners = keyed(opening.rows(folder/"owner.csv"),
        lambda r: (int(r["window"]),r["origin"],int(r["owner"])),
        itertools.product(WINDOWS,ORIGINS,OWNERS), "owner")
    for (w,o,i),r in owners.items():
        c = numbers(r,fields)
        require(int(r["degree"])==degrees[i] and
                c["cancel_attempts"]>=c["cancelled"] and (o=="source" or c["cancel_attempts"]==0),
                "owner activity", r)
        require(c["X"]<=c["A"]<=c["U"]<=c["Q"] and c["A"]==c["X"]+c["L"]+c["E"] and
                c["positive"]<=c["submitted"]<=c["attempts"]<=c["Q"] and
                c["financial"]+c["no_depth"]<=c["attempts"] and
                bool(c["financial"])==(c["U"]>c["A"]), "owner admission", r)
        if c["financial"]:
            require(b and (w-1)*PERIOD < int(r["first_bind"]) <= int(r["last_bind"]) <= w*PERIOD,
                    "binding time", r)
        else:
            require(not (r["first_bind"] or r["last_bind"]), "spurious binding", r)
        for t in (w,0):
            for who in (o,"all"):
                cells[t,who,i].update(c)
                if c["financial"]:
                    acc = cells[t,who,i]
                    acc["first_bind"] = min(acc.get("first_bind",72001),int(r["first_bind"]))
                    acc["last_bind"] = max(acc["last_bind"],int(r["last_bind"]))
    for (w,o),totals in flow.items():
        for k in COMMON+["no_depth"]:
            require(sum(cells[w,o,i][k] for i in OWNERS)==totals[k],"owner-flow mismatch",w,o,k)
        for k in ("cancel_attempts","cancelled"):
            totals[k] = sum(cells[w,o,i][k] for i in OWNERS)
    return cells


def market(folder):
    data = keyed(opening.rows(folder/"market.csv"), lambda r:int(r["window"]),range(5),"market")
    additive = ("slots two_sided bid_only ask_only empty spread_cents_sum best_bid_depth_sum "
                "best_ask_depth_sum bid_depth_sum ask_depth_sum").split()
    for k in additive:
        require(int(data[0][k])==sum(int(data[w][k]) for w in WINDOWS),"market windows",k)
    result = {}
    for w,r in data.items():
        raw = numbers(r,additive+["longest_gap"])
        t = raw["slots"]
        covered = raw["two_sided"]
        missing = t-covered
        require(int(r["through"])==(w or 4)*PERIOD,"market checkpoint")
        require(t==(PERIOD if w else 72000) and missing==raw["bid_only"]+raw["ask_only"]+raw["empty"]
                and int(missing>0)<=raw["longest_gap"]<=missing, "market slots", r)
        require(raw["spread_cents_sum"]>=covered and
                raw["bid_depth_sum"]>=raw["best_bid_depth_sum"]>=covered+raw["bid_only"] and
                raw["ask_depth_sum"]>=raw["best_ask_depth_sum"]>=covered+raw["ask_only"] and
                abs(float(r["imbalance_sum"]))<=t-raw["empty"], "market levels",r)
        result[w] = dict(missing=missing,longest_gap=raw["longest_gap"],coverage=covered/t,
            bid_only_fraction=raw["bid_only"]/t,ask_only_fraction=raw["ask_only"]/t,
            empty_fraction=raw["empty"]/t,spread_cents=ratio(raw["spread_cents_sum"],covered),
            best_bid_depth=raw["best_bid_depth_sum"]/t,best_ask_depth=raw["best_ask_depth_sum"]/t,
            bid_depth=raw["bid_depth_sum"]/t,ask_depth=raw["ask_depth_sum"]/t,
            imbalance=ratio(float(r["imbalance_sum"]),t-raw["empty"]))
    require(max(result[w]["longest_gap"] for w in WINDOWS)<=result[0]["longest_gap"],"gap length")
    require(math.isclose(float(data[0]["imbalance_sum"]),
                         sum(float(data[w]["imbalance_sum"]) for w in WINDOWS),
                         abs_tol=1e-7), "imbalance windows")
    return result


BALANCES = ("free_cash","free_shares","reserved_cash","reserved_shares","pending_cash","pending_shares")
SCREENS = ("zero","low1","low5")


def flag_names(screen):
    prefix, size = ("zero","") if screen=="zero" else ("low",screen[-1])
    return [prefix+"_"+name+size for name in ("cash","shares","either","both")]


def conditions(cash,shares):
    for bound in (0,1,5):
        x,y = (cash<bound*10000,shares<bound) if bound else (cash==0,shares==0)
        yield from (x,y,x or y,x and y)


FLAGS = [name for s in SCREENS for name in flag_names(s)]


def check_account(r,b):
    require(min(int(r["bid_cents"]), int(r["ask_units"]))>=0, "negative implied reservations",r)
    if b is None:
        require(all(not r[k] for k in (*BALANCES,"wealth",*("t_"+k for k in FLAGS))),
                "unrestricted ledger", r)
        return
    c,s,rc,rs,pc,ps = (int(r[k]) for k in BALANCES)
    require(min(c,s,rc,rs)>=0 and pc==ps==0 and
            rc==int(r["bid_cents"]) and rs==int(r["ask_units"]) and
            c+rc==b*10000+int(r["cash_flow"]) and s+rs==b+int(r["share_flow"]) and
            int(r["wealth"])==c+rc+10000*(s+rs), "owner balance",r)
    slots = PERIOD if int(r["window"]) else 0
    for screen in SCREENS:
        x,y,either,both = (int(r["t_"+k]) for k in flag_names(screen))
        require(0<=both<=min(x,y)<=max(x,y)<=either<=slots and x+y==either+both, "elapsed",r)


def accounts(folder, b, opening_state, summary, context):
    records = keyed(opening.rows(folder/"accounts.csv"),lambda r:(int(r["window"]),int(r["owner"])),
                    itertools.product(range(5),OWNERS),"accounts")
    if b:
        rejects(lambda:check_account(dict(records[0,1],free_cash="-1"),b),"owner balance")
    opening_flags, final = {}, {}
    for w in range(5):
        holdings = []
        values = Counter()
        for i in OWNERS:
            r = records[w,i]
            check_account(r,b)
            require(int(r["through"])==w*PERIOD, "checkpoint time", r)
            if w==0:
                opening.check(r, bid_cents=opening_state.cash[i-1], ask_units=opening_state.shares[i-1],
                              cash_flow=0, share_flow=0)
            for k in ("cash_flow","share_flow","bid_cents","ask_units"):
                values[k] += int(r[k])
            for k in ("cash_flow","share_flow"):
                values["net_gains_"+k] += max(0, int(r[k]))
            if not b:
                continue
            for k in BALANCES:
                values[k] += int(r[k])
            c,s = int(r["free_cash"]),int(r["free_shares"])
            holdings.append(int(r["wealth"]))
            free = tuple(conditions(c,s))
            total = conditions(c+int(r["reserved_cash"]),s+int(r["reserved_shares"]))
            if w==0:
                opening_flags[i]=free
            for k,is_low,low_total,was_low in zip(FLAGS, free,total,opening_flags[i]):
                values[k]+=is_low
                values["t_"+k]+=int(r["t_"+k])
                values["new_"+k]+=is_low and not was_low
                values["reserved_only_"+k]+=is_low and not low_total
                values["low_total_"+k]+=low_total
        require(values["cash_flow"]==values["share_flow"]==0 and sum(holdings)==20000*(b or 0)*1000,
                "resource conservation",context,w)
        summary["resources"].append(dict(context, window=w,
            **{k: values[k] for k in ("cash_flow","share_flow","net_gains_cash_flow",
               "net_gains_share_flow","bid_cents","ask_units")},
            **{k:values[k] if b else None for k in BALANCES}))
        if b:
            for k,before in zip(FLAGS,conditions(10000*b,b)):
                summary["capacity"].append(dict(context,window=w,screen=k,owners=1000,
                    initially_low=1000*int(before),opening_low=values[k] if not w else sum(
                        x[FLAGS.index(k)] for x in opening_flags.values()),
                    low=values[k],fraction=values[k]/1000,new_since_open=values["new_"+k],
                    reserved_only=values["reserved_only_"+k],low_total=values["low_total_"+k],
                    low_slots=values["t_"+k],owner_slots=18000000 if w else 0,
                    fraction_time=ratio(values["t_"+k],18000000 if w else 0)))
            totals=sum(holdings)
            hhi=sum(x*x for x in holdings)/(totals*totals)
            for unit, vals in (("wealth",holdings),("change",[x-20000*b for x in holdings])):
                xs=sorted(vals)
                summary["wealth"].append(dict(context,window=w,metric=unit,n=len(xs),
                    total=sum(xs),mean=statistics.mean(xs),sd=statistics.pstdev(xs),
                    minimum=xs[0],p05=xs[49],p25=xs[249],median=(xs[499]+xs[500])/2,
                    p75=xs[749],p95=xs[949],maximum=xs[-1],hhi=hhi if unit=="wealth" else None))
        if w==4:
            final = {k:values[k] if b else None for k in FLAGS}
    return records, final


def participation(rows):
    n = len(rows)
    active = sum(c["attempts"]>0 for c in rows)
    hit = [c for c in rows if c["financial"]]
    return dict(owners=n,active=active,eligible_owners=sum(c["attempts"]>c["no_depth"] for c in rows),
                bound=len(hit),repeat_bound=sum(c["financial"]>1 for c in hit),
                share_owners=len(hit)/n,share_active=ratio(len(hit),active),
                first_bind=min((c["first_bind"] for c in hit),default=None),
                median_first_bind=statistics.median(c["first_bind"] for c in hit) if hit else None,
                last_bind=max((c["last_bind"] for c in hit),default=None))


def by_degree(activity, records, degrees, b, summary, context):
    # Equal degrees always remain together. Keep the four fixed strata even when inactive.
    for lo,hi in ((4,5),(6,9),(10,19),(20,999)):
        ids = [i for i in OWNERS if lo<=degrees[i]<=hi]
        for w in range(5):
            span = [w] if w else WINDOWS
            exposures = {flag:sum(int(records[t,i]["t_"+flag]) for t in span for i in ids)/
                         (len(ids)*len(span)*PERIOD) if b else None for flag in FLAGS}
            for o in (*ORIGINS,"all"):
                cells = [activity[w,o,i] for i in ids]
                flow = {k:sum(c[k] for c in cells) for k in (*COMMON,"no_depth")}
                n,hit = flow["attempts"],flow["financial"]
                summary["degree"].append(dict(context,window=w,degree_min=lo,degree_max=hi,
                    origin=o,**participation(cells),**flow,per_owner=n/len(ids),
                    per_active=ratio(n,sum(c["attempts"]>0 for c in cells)),
                    per_attempt=ratio(hit,n),per_eligible=ratio(hit,n-flow["no_depth"]),**exposures))


def trajectory(folder, r, state, degrees, summary):
    b = BUDGET[r["regime"]]
    context = {k:r[k] for k in ("seed","volume","regime","method","B","run_id")}
    meta = tomllib.loads((folder/"run_meta.toml").read_text())
    require(meta["identity"]==r["identity"], "run identity", context)
    observed = ("identity clock last_id highest_id live book_hash owners_hash accounts_hash queued "
                "pending_followers processed queue_hash events mid_hash event_hash tie_hash mid_csv "
                "event_csv mid_bytes event_bytes").split()
    comparison = keyed(opening.rows(folder/"comparison.csv"),lambda x:x["field"],observed,"comparison")
    for k,row in comparison.items():
        require(row["ordinary"] == row["audit"] == str(meta[k]), "ordinary run differs",k)
    require(meta["full_checks"]==5 and meta["owner_checks"]==meta["touched_checks"]+5000 and
            meta["cutoff"]>72000 and meta["peak"]>=meta["queued"] and
            meta["last_id"]>=meta["highest_id"]>=int(r["volume"]), "run checks")
    flows = aggregate_flow(folder,b,summary,context)
    activity = activities(folder,degrees,flows,b)
    holdings, final = accounts(folder,b,state,summary,context)
    digest = hashlib.sha256()
    if b:
        for i in OWNERS:
            digest.update(struct.pack("<6q", *(int(holdings[4,i][k]) for k in BALANCES)))
    require(meta["accounts_hash"] == (digest.hexdigest() if b else ""), "closing accounts hash")
    by_degree(activity,holdings,degrees,b,summary,context)
    stats = market(folder)
    for w in range(5):
        c = flows[w,"all"]
        totals = dict(context, **c, **stats[w], **participation([activity[w,"all",i] for i in OWNERS]),
            source=flows[w,"source"]["attempts"], follower=flows[w,"follower"]["attempts"],
            eligible=c["attempts"]-c["no_depth"], financial_units=c["U"]-c["A"],
            financial_per_desired=ratio(c["U"]-c["A"],c["Q"]),
            financial_per_attempt=ratio(c["financial"],c["attempts"]),
            financial_per_eligible=ratio(c["financial"],c["attempts"]-c["no_depth"]),
            admitted_per_desired=ratio(c["A"],c["Q"]),
            missed_per_executable=ratio(c["missed"],c["X_free"]))
        if w:
            summary["windows"].append(dict(totals,window=w))
        else:
            run = dict(totals, **final, **{k:meta[k] for k in ("processed","events","last_id","live",
                "queued","pending_followers","peak")})
    require(meta["clock"]==72000 and
            meta["last_id"]==int(r["volume"])+1+run["attempts"] and
            meta["events"]==run["submitted"]+run["fills"]+run["cancelled"] and
            meta["processed"]==run["attempts"]+run["cancel_attempts"]+run["fills"] and
            meta["enqueued"]==meta["processed"]+meta["queued"] and
            meta["queued"]==3000+meta["pending_followers"] and
            run["sends"]==run["follower"]+meta["pending_followers"], "event or message identity",context)
    for k in ("attempts","fills","financial","sends","submitted","source","follower"):
        require(run[k]==meta[k+"s" if k in ORIGINS else k], "run total",k)
    if key(r)[:3]==(17,100,"generous"):
        anchor = dict(processed=422751, attempts=231589, source=17873, follower=213716, full=230790,
                      reduced=6, suppressed=793, financial=0, depth=799, submitted=230796,
                      cancelled=1360, fills=189406, self_fills=362, X=531960, events=421562,
                      last_id=231690,live=16474,queued=7098,missing=8880,longest_gap=3971)
        for k,expected in anchor.items():
            require(run[k]==expected, "1.4d-III regression",k,expected,run[k])
        require(meta["mid_hash"]=="a9de262a04c6ed907f5795d51db01f2eddead61a97db8ec5f1ceef78cefe07de" and
                meta["event_csv"]=="4be8fe8838e42ffe53be4c9340823e11870bf2420e34505a5b019227ad1872c4" and
                meta["mid_csv"]=="3a601df2772a6db045fd12b8e127c4f92b4fa0554da55f38c69ded9bdc908d24",
                "1.4d-III output hashes")
    summary["runs"].append(run)
    source_counts = [(activity[w,"source",i]["attempts"],activity[w,"source",i]["Q"],
                     activity[w,"source",i]["cancel_attempts"]) for w in WINDOWS for i in OWNERS]
    return run, (meta["source_hash"], source_counts)


def paired(index, runs, root):
    meta = {run:tomllib.loads((root/"runs"/run/"run_meta.toml").read_text()) for run in runs}

    def contrasts():
        for g in BUDGET:
            yield "ownership", (g,"common"), (g,"natural")
        for g in BUDGET:
            if g!="generous":
                yield "funding" if g!="unrestricted" else "policy", ("generous","common"), (g,"common")

    for s,v in BLOCKS:
        for comparison,a,b in contrasts():
            x,y = (runs[index[s,v,*arm]["run_id"]] for arm in (a,b))
            deltas = {k:y[k]-x[k] if x[k] is not None and y[k] is not None else None
                      for k in x if k not in ("run_id","regime","B","method","seed","volume")}
            one,two = meta[x["run_id"]],meta[y["run_id"]]
            equal = {"same_"+name: int(one[name+"_hash"]==two[name+"_hash"])
                     for name in ("event","mid","book","queue","owners","tie","model","sign")}
            if one["accounts_hash"] and two["accounts_hash"]:
                equal["same_accounts"] = int(one["accounts_hash"]==two["accounts_hash"])
            else:
                equal["same_accounts"] = None
            yield dict(contrast=comparison,seed=s,volume=v,regime=b[0],
                       left=x["run_id"],right=y["run_id"],shared=int(x is y), **equal, **deltas)


def audit(root,write):
    index,states,degrees = load_design(root)
    summary = defaultdict(list)
    require(set(p.name for p in (root/"runs").iterdir())==states.keys(), "wrong physical run coverage")
    runs, sources = {}, {}
    for r in index.values():
        if r["reused"]=="1":
            continue
        uid,seed = r["run_id"],int(r["seed"])
        try:
            runs[uid], src = trajectory(root/"runs"/uid,r,states[uid],degrees,summary)
            require(sources.setdefault(seed,src)==src, "exogenous trajectories differ", seed)
        except Exception as exc:
            raise ValueError(f"Check {uid}") from exc
    summary["pairs"] = list(paired(index,runs,root))
    require(len(summary["pairs"])==52 and sum(r["shared"] for r in summary["pairs"])==16, "pair count")
    for name,rows in summary.items():
        dest = root/"summary"/(name+".csv")
        data = io.StringIO()
        out = csv.DictWriter(data,fieldnames=rows[0],lineterminator="\n")
        out.writeheader()
        out.writerows(rows)
        expected = data.getvalue().encode()
        if write:
            dest.parent.mkdir(exist_ok=True)
            dest.write_bytes(expected)
        require(dest.read_bytes()==expected, "summary mismatch", name)
        print(dest.name,len(rows))
    print("Verified 56 logical keys, 40 trajectories, 16 shared controls, 52 comparisons and negative controls.")


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root",type=Path)
    parser.add_argument("--write",action="store_true")
    args=parser.parse_args()
    audit(args.root,args.write)
