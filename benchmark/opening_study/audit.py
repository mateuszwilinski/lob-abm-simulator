"""Offline cross-check of the fixed D study. Only the Python standard library is needed."""

import argparse
import csv
import hashlib
import io
import math
import struct
import tomllib
from collections import Counter, defaultdict
from itertools import groupby
from pathlib import Path

N = 1000
VOLUMES = (0, 100, 1000)
BUDGET = dict(unrestricted=None, generous=5000, mild=500, intermediate=100, strong=25, extreme=2)
PILOT = {17, 24, 30, 65}
GRAPH = 'd9d0f4de5862c2f55d88c4a7fb2ec397ebe944184cf9cbe35580ce027f3c2c41'
ORDER = struct.Struct('<5q')


def require(ok, *detail):
    if not ok:
        raise ValueError(detail)


def check(row, **expected):
    """Integer resource checks are exact. Only derived ratios allow floating summation noise."""
    for name, value in expected.items():
        cell = row[name]
        if name in ('imbalance', 'bid_hhi', 'ask_hhi', 'cash_fraction', 'shares_fraction') and value is not None:
            same = math.isclose(float(cell), value, rel_tol=1e-12)
        elif name == 'midpoint' and value is not None:
            same = float(cell) == value
        else:
            same = cell == ('' if value is None else str(value))
        require(same, name, cell, 'expected', value, row)


def rows(path):
    with path.open(newline='') as f:
        reader = csv.DictReader(f)
        require(reader.fieldnames and len(set(reader.fieldnames)) == len(reader.fieldnames), path)
        for i, row in enumerate(reader, 2):
            require(None not in row and None not in row.values(), path, i)
            yield row


def design(root):
    cfg = tomllib.loads((root/'design/template.toml').read_text())
    spec = tomllib.loads((root/'design/study.toml').read_text())
    require(spec == tomllib.loads(Path(__file__).with_name('study.toml').read_text()), 'study mismatch')
    require(spec['volumes'] == list(VOLUMES) and spec['donor'] == 'extreme' and
            spec['first_seed'] == 1 and spec['last_seed'] == N and spec['capacity_benchmark'] == 5 and
            spec['cash_per_share'] == 100 and spec['graph_seed'] == 1 and spec['graph_sha256'] == GRAPH and
            [(r['name'], r.get('B')) for r in spec['regimes']] == list(BUDGET.items()), 'study grid')
    require(cfg['net'] == 'network_D.csv' and cfg['network_sha256'] == GRAPH and cfg['graph_seed'] == 1
            and cfg['family'] == 'net' and cfg['preset'] == 'net_default' and cfg['symbol'] == 'ABC'
            and cfg['tick_size'] == 0.01 and cfg['seed'] == 17 and cfg['init_volume'] == 100
            and cfg['initial_time'] == cfg['experiment'] == cfg['init_size'] == 1
            and cfg['init_book_sigma'] == 4 and cfg['fundamental_price'] == 100
            and cfg['end_time'] == 72000 and cfg['quarter_prices'] == [] and 'scheduler' not in cfg
            and cfg['save_events'] is True and cfg['snapshots'] is False, 'D template')
    group, = cfg['groups']
    require(group == dict(count=N, label='NetTrader', funding='individual', money=500000.0, shares=5000,
                          limit_rate=5000., market_rate=20000., cancel_rate=40000., info_rate=1000.,
                          sigma=2., size=5, size_sigma=1.5), 'D group')


def degrees(root):
    path = root / 'design/network_D.csv'
    require(hashlib.sha256(path.read_bytes()).hexdigest() == GRAPH, 'graph hash')
    counts = Counter()
    for a, b, _ in csv.reader(path.read_text().splitlines()):
        counts.update((int(a), int(b)))
    require(sum(counts.values()) == 8000 and set(counts) == set(range(1, N+1)), 'graph')
    return counts


def draws(raw):
    orders = []
    for i, r in enumerate(raw, 1):
        price, = struct.unpack('>d', bytes.fromhex(r['raw_hex']))
        bid = price < 100
        p = round(price / 0.01)
        owner = int(r['sampled'])
        require(p > 0 and 1 <= owner <= N, 'price or owner', r)
        check(r, id=i, nearest_cents=p, side='bid' if bid else 'ask')
        orders.append((owner, p, bid, int(r['raw_hex'],16)))
    require(len(orders) == max(VOLUMES), 'incomplete draw sequence', len(orders))
    return orders


def market(orders, corrections):
    """Reconstruct the quotes, including any two-sided lock on the fundamental."""
    at_fundamental = {bid for _, p, bid, _ in orders if p == 10000}
    fixed = {}
    if len(at_fundamental) == 2:
        fixed = {i: 9999 if bid else 10001
                 for i, (_, p, bid, _) in enumerate(orders, 1) if p == 10000}
    require(fixed == corrections, 'quote repairs', fixed, corrections)
    bids, asks = Counter(), Counter()
    result = []
    for i, (owner, p, bid, _) in enumerate(orders, 1):
        price = fixed.get(i, p)
        (bids if bid else asks)[price] += 1
        result.append((i, owner, price, bid))
    b, a = max(bids, default=None), min(asks, default=None)
    spread = a-b if b and a else None
    require(spread is None or spread > 0, 'locked or crossed')
    fields = dict(bids=sum(bids.values()), asks=sum(asks.values()), corrected=len(fixed),
                  best_bid=b, best_ask=a, spread=spread, midpoint=(a+b)/2 if spread else None,
                  bid_levels=len(bids), ask_levels=len(asks), bid_depth=bids[b], ask_depth=asks[a],
                  imbalance=(sum(bids.values())-sum(asks.values()))/len(orders) if orders else None)
    return result, fields


class Holdings:
    """From the final owner vector and the price-corrected orders, independent of B."""

    def __init__(self, orders, changes):
        cash = [0]*N
        shares = [0]*N
        count = [0]*N
        moved = Counter()
        prior = set()
        digest = hashlib.sha256()
        for i, old, p, bid in orders:
            new = changes.get(i, old)
            if new != old:
                moved[bid] += 1
                prior.add(old)
            digest.update(ORDER.pack(i, new, p, bid, 1))
            count[new-1] += 1
            if bid:
                cash[new-1] += p
            else:
                shares[new-1] += 1
        self.cash, self.shares = cash, shares
        self.hist = Counter(count), Counter(cash), Counter(shares)
        self.total_c, self.total_s = sum(cash), sum(shares)
        self.max_c, self.max_s = max(cash), max(shares)
        self.cash_B = (self.max_c+9999)//10000
        self.B_min = max(self.cash_B, self.max_s)
        def hhi(values, total):
            return sum(x*x for x in values)/total**2 if total else None
        self.fields = dict(moved_bids=moved[True], moved_asks=moved[False], moved_from=len(prior),
                           moved_to=len(set(changes.values())), owners=N-count.count(0),
                           max_orders=max(count), bid_cents=self.total_c, ask_units=self.total_s,
                           max_bid_cents=self.max_c, max_ask_units=self.max_s,
                           bid_hhi=hhi(cash, self.total_c), ask_hhi=hhi(shares, self.total_s),
                           actual=digest.hexdigest(), expected=digest.hexdigest(), checked=1)

    def shortage(self, budget):
        c = s = both = None
        if budget is not None:
            c = s = both = 0
            if budget < self.B_min:
                for x, y in zip(self.cash, self.shares):
                    c += x > 10000*budget
                    s += y > budget
                    both += x > 10000*budget and y > budget
        return dict(min_cash_B=self.cash_B, min_shares_B=self.max_s, B_min=self.B_min,
                    short_cash=c, short_shares=s, short_both=both)

    def pressure(self, budget):
        if budget is None:
            return dict.fromkeys(('cash_fraction', 'shares_fraction', 'zero_cash', 'zero_shares',
                                  'zero_either', 'zero_both', 'low_cash', 'low_shares',
                                  'cross_cash', 'cross_shares'))
        require(budget >= self.B_min, 'infeasible final reservations', budget, self.B_min)
        cash = 10000*budget
        _, c, s = self.hist
        zc, zs = c[cash], s[budget]
        both = sum(x == cash and y == budget for x, y in zip(self.cash, self.shares)) if zc and zs else 0
        low_c = sum(n for x, n in c.items() if cash-x < 50000)
        low_s = sum(n for y, n in s.items() if budget-y < 5)
        return dict(cash_fraction=self.total_c/(N*cash), shares_fraction=self.total_s/(N*budget),
                    zero_cash=zc, zero_shares=zs, zero_either=zc+zs-both, zero_both=both,
                    low_cash=low_c, low_shares=low_s,
                    cross_cash=low_c if cash >= 50000 else 0, cross_shares=low_s if budget >= 5 else 0)


def transfers(orders, recorded, budget, degree):
    """Check each deferred ID and its saved recipient. Julia independently checks the shuffle."""
    cash, shares = [10000*budget]*(N+1), [budget]*(N+1)
    deferred = []
    for i, org, p, bid in orders:
        balances, cost = (cash, p) if bid else (shares, 1)
        if balances[org] >= cost:
            balances[org] -= cost
        else:
            deferred.append((not bid, -cost, i, org, p))
    require(recorded.keys() == {r[2] for r in deferred}, 'deferred IDs', recorded, deferred)
    result = {}
    for ask, neg, i, org, p in sorted(deferred):
        r = recorded[i]
        dst, rank = int(r['owner']), int(r['rank'])
        balances = shares if ask else cash
        require(1 <= dst <= N and dst != org and balances[dst] >= -neg, 'recipient', r)
        require(1 <= rank <= 1+sum(x < -neg for x in balances[1:]), 'recipient rank', r)
        check(r, side='ask' if ask else 'bid', price_cents=p, sampled=org,
              degree_from=degree[org], degree_to=degree[dst])
        result[i] = dst
        balances[dst] += neg
    return result


def account_hash(state, b):
    if b is None:
        return None
    pack = struct.Struct('<6q').pack
    return hashlib.sha256(b''.join(pack(10000*b-c, b-s, c, s, 0, 0)
                                   for c, s in zip(state.cash, state.shares))).hexdigest()


REPRESENTATIVE = {(17, 0), (24, 100), (30, 1000)}


def compare_order(row, i, owner, sampled, p, bid, nearest, bits, fifo):
    check(row, id=i, sampled=sampled, owner=owner, price_cents=p, quantity=1, symbol='ABC',
          nearest_cents=nearest, side='bid' if bid else 'ask', raw_hex=f'{bits:016x}', fifo=fifo)


def negative_controls():
    row = dict(id='1', sampled='7', owner='8', price_cents='9900', quantity='1',
               symbol='ABC', nearest_cents='9900', side='bid', raw_hex='4058c00000000000', fifo='1')
    args = (1, 8, 7, 9900, True, 9900, 0x4058c00000000000, 1)
    compare_order(row, *args)
    for field in ('quantity', 'owner'):
        try:
            compare_order({**row, field:'2'}, *args)
        except ValueError as err:
            require(err.args[0][0] == field, 'unexpected failure', err)
        else:
            raise ValueError(f'Undetected change to {field}')


def representative(records, key, orders, raw, assignment, budget, state, degree):
    ledgers = records.pop(key)
    by_order = unique(ledgers['orders'], lambda r: int(r['id']))
    by_owner = unique(ledgers['owners'], lambda r: int(r['owner']))
    require(len(by_order) == len(orders) and len(by_owner) == N, 'ledger length', key)
    fifo = Counter()
    lots = Counter()
    for i, old, p, bid in orders:
        owner = assignment.get(i, old)
        lots[owner] += 1
        fifo[bid, p] += 1
        _, nearest, _, bits = raw[i-1]
        compare_order(by_order[i], i, owner, old, p, bid, nearest, bits, fifo[bid, p])
    for i, (cash, shares) in enumerate(zip(state.cash, state.shares), 1):
        acct = (None,)*6 if budget is None else (10000*budget-cash, budget-shares, cash, shares, 0, 0)
        check(by_owner[i], degree=degree[i], lots=lots[i], bid_cents=cash, ask_units=shares,
              free_cash=acct[0], free_shares=acct[1], reserved_cash=acct[2], reserved_shares=acct[3],
              pending_cash=acct[4], pending_shares=acct[5])
    rng, = ledgers['rng']
    tails = rng['agent_hash'], rng['tie_hash']
    require(all(len(bytes.fromhex(t)) == 32 for t in tails), 'RNG hash', key)
    return tails


def block(seed, raw, v, cases, checks, moves, fixed, degree, pooled, records):
    orders, quotes = market(raw[:v], fixed)
    raw_hash = hashlib.sha256(b''.join(struct.pack('<QQ', bits, owner)
                                      for owner, _, _, bits in raw[:v])).hexdigest()
    original = Holdings(orders, {})
    natural = {}
    for regime, budget in BUDGET.items():
        changes = moves.get(regime, {})
        if budget is None or budget >= original.B_min:
            require(not changes, 'affordable original moved', changes)
            natural[regime] = {}
        else:
            natural[regime] = transfers(orders, changes, budget, degree)
    common = natural['extreme']
    # Memoize identical owner vectors inside one draw only. The observed hashes
    # for every arm must still agree individually with the reconstructed contents.
    holdings = {(): original}
    tails, future = set(), set()
    for regime, budget in BUDGET.items():
        arm = natural[regime]
        changed = {i for i in arm.keys() | common.keys() if arm.get(i) != common.get(i)}
        affected = {a.get(i, orders[i-1][1]) for a in (arm, common) for i in changed}
        shortage = original.shortage(budget)
        charged = {}
        for method, assignment in (('natural', arm), ('common', common)):
            status = ('reassigned' if assignment else 'unchanged') if method == 'natural' else (
                'imposed' if assignment else 'identical')
            key = (v, regime, method)
            signature = tuple(sorted(assignment.items()))
            if signature not in holdings:
                holdings[signature] = Holdings(orders, assignment)
            state = holdings[signature]
            if signature not in charged:
                charged[signature] = (state.pressure(budget), account_hash(state, budget))
            pressure, accounts = charged[signature]
            check(cases[key], B=budget, status=status, reason=None, **quotes, **shortage,
                  changed_orders=len(changed), changed_owners=len(affected), **state.fields, **pressure)
            r = checks[key]
            check(r, raw_hash=raw_hash, highest=v, first_id=v+1, accounts_hash=accounts,
                  accounts=N if budget is not None else 0, verified_owners=N)
            tail = (r['price_tail'], r['owner_tail'])
            if method == 'natural':
                require(all(len(bytes.fromhex(t)) == 32 for t in tail), 'missing RNG tails', r)
                tails.add(tail)
            else:
                require(not any(tail), 'manual RNG tails', r)
            if (seed, v) in REPRESENTATIVE:
                future.add(representative(records, (seed, *key), orders, raw, assignment,
                                          budget, state, degree))
            for total, counts in zip(pooled[key], state.hist):
                total.update(counts)
    require(len(tails) == 1, 'natural RNG continuations', tails)
    require(len(future) <= 1, 'future stream divergence', future)


def unique(records, key):
    indexed = {}
    for row in records:
        k = key(row)
        require(k not in indexed, 'duplicate', k)
        indexed[k] = row
    return indexed


def key_of(r):
    return int(r['volume']), r['regime'], r['method']


def histogram_stats(hist):
    """Nearest-rank percentiles. Use the arithmetic midpoint for an even median."""
    n = sum(hist.values())
    if not n:
        return [0]+['']*9
    ordered = sorted(hist.items())

    def at(k):
        for x, freq in ordered:
            k -= freq
            if k < 0:
                return x
        raise IndexError(k)

    def percentile(p):
        if p == 50:
            return (at((n-1)//2)+at(n//2))/2
        return at((n*p-1)//100)

    return [n, hist[0], min(hist), math.fsum(x*f for x, f in ordered)/n,
            *(percentile(p) for p in (1, 5, 50, 95, 99)), max(hist)]


def distributions(pooled, n, path, write):
    buf = io.StringIO()
    out = csv.writer(buf, lineterminator='\n')
    out.writerow('volume,regime,method,metric,n,zero,min,mean,p01,p05,p50,p95,p99,max'.split(','))
    for key, (orders, bids, asks) in sorted(pooled.items()):
        for hist in (orders, bids, asks):
            require(sum(hist.values()) == n*N, 'owner observations', key)
        b = BUDGET[key[1]]
        def record(metric, counts):
            out.writerow([*key, metric, *histogram_stats(counts)])
        record('orders', orders)
        record('bid_cents', bids)
        record('ask_units', asks)
        for label, totals, factor in [('cash', bids, 10000), ('shares', asks, 1)]:
            hist = totals if b is not None else Counter()
            units = 'cash_cents' if label == 'cash' else label
            record('reserved_'+units, hist)
            record('free_'+units, Counter({b*factor-x: f for x, f in hist.items()}))
            record('reserved_'+label+'_fraction', Counter({x/(b*factor): f for x, f in hist.items()}))
    data = buf.getvalue().encode()
    if write:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
    require(path.read_bytes() == data, 'summary differs', path)


def mirrors(root, pilot):
    """Policy reversal may reorder records. Compare multisets including multiplicities."""
    def read(directory):
        batch, = directory.glob('*/cases.csv')
        return {p.name: sorted(p.read_bytes().splitlines()) for p in batch.parent.glob('*.csv')
                if p.name != 'timing.csv'}

    forward, reverse = read(root/'pilot'), read(root/'repeat')
    require(forward.keys() == reverse.keys(), 'repeat coverage')
    prefixes = tuple(f'{seed},'.encode() for seed in PILOT)
    for table, records in forward.items():
        require(records == reverse[table], 'repeat mismatch', table)
        if not pilot:
            selected, header = [], None
            for path in (root/'full').glob('*/'+table):
                with path.open('rb') as f:
                    header = next(f).rstrip(b'\r\n')
                    selected.extend(row.rstrip(b'\r\n') for row in f if row.startswith(prefixes))
            require(header and sorted(selected + [header]) == records, 'full vs pilot', table)


def read_batch(folder, seeds, seen, degrees, pooled, refs):
    require(not any(rows(folder/'rejects.csv')), 'unexpected setup refusal', folder)
    cases = defaultdict(list)
    checks = defaultdict(list)
    fixed = defaultdict(dict)
    moves = defaultdict(lambda: defaultdict(dict))
    for table, records in [('cases', cases), ('checks', checks)]:
        for r in rows(folder/(table+'.csv')):
            records[int(r['seed'])].append(r)
    for r in rows(folder/'corrections.csv'):
        v = int(r['volume'])
        i = int(r['id'])
        group = fixed[int(r['seed']), v]
        require(v in VOLUMES and i not in group, 'duplicate or invalid correction', r)
        group[i] = int(r['price_cents'])
    for r in rows(folder/'moves.csv'):
        v, regime, i = int(r['volume']), r['regime'], int(r['id'])
        group = moves[int(r['seed']), v][regime]
        require(v in VOLUMES and regime in BUDGET and i not in group, 'duplicate or invalid move', r)
        group[i] = r
    detail = defaultdict(lambda: defaultdict(list))
    for table in ('rng', 'orders', 'owners'):
        for r in rows(folder/(table+'.csv')):
            detail[int(r['seed']), *key_of(r)][table].append(r)
    for seed, rr in groupby(rows(folder/'raw.csv'), lambda r: int(r['seed'])):
        require(seed in seeds and seed not in seen, 'unexpected or repeated seed', seed)
        seen.add(seed)
        opening = draws(rr)
        cr = unique(cases.pop(seed), key_of)
        vr = unique(checks.pop(seed), key_of)
        require(cr.keys() == pooled.keys() == vr.keys(), 'missing or unknown key', seed)
        for v in VOLUMES:
            changes = moves.pop((seed, v), {})
            corrections = fixed.pop((seed, v), {})
            if v == 100:
                refs[seed] = changes.get('extreme', {})
                if seed == 17:
                    check(cr[v, 'generous', 'natural'], bid_cents=465563, ask_units=52)
                    require(not refs[seed], 'seed 17 unexpected reassignment')
            try:
                block(seed, opening, v, cr, vr, changes, corrections, degrees, pooled, detail)
            except Exception as exc:
                raise ValueError(f'Check seed {seed}, V={v}') from exc
    require(not (cases or checks or moves or fixed or detail), 'orphaned rows', folder)


def audit(root, pilot=False, write=False):
    negative_controls()
    design(root)
    mirrors(root, pilot)
    graph = degrees(root)
    seeds = PILOT if pilot else set(range(1, N+1))
    seen = set()
    pooled = {(v, g, m): (Counter(), Counter(), Counter())
              for v in VOLUMES for g in BUDGET for m in ['natural', 'common']}
    refs = {}
    folder = root/('pilot' if pilot else 'full')
    for table in sorted(folder.glob('*/cases.csv')):
        read_batch(table.parent, seeds, seen, graph, pooled, refs)
    require(seen == seeds, 'missing seeds', seeds-seen)
    early = {(s, i, r['side'], int(r['sampled']), int(r['owner']))
             for s, moves in refs.items() if s <= 100 for i, r in moves.items()}
    require(early == {(24, 53, 'ask', 603, 37), (30, 67, 'ask', 30, 430),
                      (65, 60, 'ask', 880, 8)}, 'V100 initial anchors', early)
    if not pilot:
        require(Counter(map(len, refs.values())) == {0:961, 1:35, 2:4}, 'V100 books')
        require(Counter(r['side'] for ms in refs.values() for r in ms.values()) ==
                {'bid':23, 'ask':20}, 'V100 movement')
    dest = root/('pilot_summary' if pilot else 'summary')/'owner_distribution.csv'
    distributions(pooled, len(seeds), dest, write)
    print(f'Checked {len(seeds)*len(pooled)} keys, raw draws, corrections, moves, accounts, '
          'per-owner distributions, reversed pilot and regression anchors')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('--pilot', action='store_true')
    parser.add_argument('--write', action='store_true')
    args = parser.parse_args()
    audit(args.root, args.pilot, args.write)
