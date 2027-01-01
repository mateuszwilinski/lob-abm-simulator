"""Small independent records to exercise both full and compact verification."""
import csv
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import reconcile as rc


def records(path, schema, rows):
    with path.open("w", newline="") as stream:
        writer = csv.writer(stream)
        writer.writerow(schema.split())
        writer.writerows(rows)


def example(raw):
    # A sell travels 1 -> 2 -> 3 across windows with the last hop past T.
    # An unrelated market buy then fills against owner 1 and settles.
    market = "MARKET_ORDER"
    initial = [(i,k) for i in (1,2,3) for k in (market,"LIMIT_ORDER","CANCEL_ORDER")]
    clocks, pending = [], []
    for seq,(i,k) in enumerate(initial,1):
        due = {1:17999,4:36000}.get(seq,80000)
        clocks.append((i,k,0,0,due,0,0,-1))
        if due>rc.END:
            pending.append((seq,due,1,i,k,0,0))
    clocks.extend([(1,market,1,17999,80000,0,0,0),(2,market,1,36000,80000,0,0,1)])
    records(raw/"clocks.csv",rc.CLOCK,clocks)
    records(raw/"opening.csv",rc.OPEN,[(i,1,100,0,1,i) for i in range(1,101)])
    records(raw/"attempts.csv",rc.ATTEMPT,[
        (1,1,0,0,17999,1,0,market,0,1,102,5,5,5,0,0,1,1,"NaN","NaN",11,0,"NaN",0),
        (11,1,1,1,18001,2,1,market,0,0,103,5,5,5,0,0,1,2,"NaN","NaN",12,0,"NaN",1),
        (4,4,0,0,36000,2,0,market,1,1,104,5,5,1,1,1,0,2,"NaN","NaN",0,0,"NaN",2)])
    records(raw/"dispatch.csv",rc.DISPATCH,[
        (1,17999,1,1,market,2,1,1,10,11),
        (11,18001,2,2,market,1,1,1,10,12),
        (4,36000,1,2,market,2,1,1,11,14),
        (14,36000,0,1,"UPDATE_ORDER",0,1,1,10,14)])
    records(raw/"edges.csv",rc.EDGE,[
        (11,1,1,1,17999,18001,1,2,market,0,1),
        (12,11,1,2,18001,73000,2,3,market,0,0)])
    records(raw/"events.csv",rc.EVENT,[
        (17999,0,102,5,"NaN",1,1,-1,-1),
        (18001,0,103,5,"NaN",1,2,-1,-1),
        (36000,4,1,1,100,1,1,104,2),
        (36000,0,104,0,"NaN",-1,2,-1,-1)])
    records(raw/"pending.csv",rc.PENDING,[
        (12,73000,2,3,market,2,1),*pending,
        (10,80000,1,1,market,0,0),(13,80000,1,2,market,0,0)])


class Verification(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.raw = Path(folder.name)
        self.compact = self.raw/"compact"
        self.enterContext(patch.object(rc,"OWNERS",3))
        self.enterContext(patch.object(rc,"neighbors",return_value={1:{2:0},2:{1:0,3:1},3:{2:0}}))
        example(self.raw)

    def test_open_root(self):
        rc.build(self.raw,self.compact)
        rc.check(self.compact)
        tables = rc.tables(self.compact)
        s, = tables["summary"]
        self.assertEqual((s["pending"],s["open_roots"],s["open_followers"]),(1,1,1))
        self.assertEqual([w["pending_start"] for w in tables["windows"]],[0,1,1,1])
        self.assertEqual([w["followers"] for w in tables["windows"]],[0,1,0,0])
        self.assertEqual(s["open_attempt_fraction"],rc.ratio(2,3))
        self.assertEqual(s["pending_fraction"],"0.5")

    def test_raw_failures(self):
        for name,old,new in (("edges","12,11,1","12,1,1"),
                             ("edges","73000,2,3","73000,2,1"),
                             ("pending","12,73000","12,73001"),
                             ("events","1,1,104,2","1,1,103,2"),
                             ("dispatch","14,36000,0,1","14,36000,0,2")):
            with self.subTest(name=name,old=old):
                example(self.raw)
                path = self.raw/(name+".csv")
                path.write_text(path.read_text().replace(old,new))
                with self.assertRaises(ValueError):
                    rc.build(self.raw,self.compact)

    def test_compact_failures(self):
        rc.build(self.raw,self.compact)
        for name,field in (("roots","received2"),("disposition","attempts"),
                           ("generations","pending"),("summary","open_roots"),
                           ("windows","pending_end"),("exchange","cancellations")):
            with self.subTest(name=name,field=field):
                path = self.compact/(name+".csv")
                original = path.read_text()
                header,*rows = list(csv.reader(original.splitlines()))
                i = header.index(field)
                rows[0][i] = str(int(rows[0][i])+1)
                records(path," ".join(header),rows)
                with self.assertRaises(ValueError):
                    rc.check(self.compact)
                path.write_text(original)


if __name__=="__main__":
    unittest.main()
