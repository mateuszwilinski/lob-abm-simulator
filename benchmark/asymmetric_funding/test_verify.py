"""Small checks for coverage, pairing and strict evidence rejection."""
import tempfile
from pathlib import Path
import unittest

import design
import validate as v
import verify


class Validation(unittest.TestCase):
    def test_scientific_keys(self):
        cases=[v.decode(k) for k in design.TASKS if k.endswith(("-short","-long"))]
        canonical=[(s,c,b,h) for s,c,b,h,m in cases if design.extended(s,(c,b))==(m=="long")]
        self.assertEqual(len(set(x[:3] for x in canonical)),1100)
        self.assertEqual(sum(r[3]//72000 for r in canonical),1475)
        self.assertEqual(sum(r[3]//18000 for r in canonical),5900)
        self.assertEqual(len(design.TASKS),1243)

    def test_cutoff(self):
        for t in (2,18000,18001,72000,72001,144000):
            f=dict(time=str(t),attempted_id="102",owner="2",origin="source",sender="0",side="sell",
                   bid="NaN",ask="NaN",anchor="100.0",size_z="0",price_z="-51",raw="-2.0",ticks="-200",
                   exception="ArgumentError",ordinary_match="1",closed=str((t-1)//18000),processed="0",
                   prefix_hash="a"*64,book_hash="b"*64)
            v.rejection(f,5,144000)
            for k,value in (("raw","nan"),("ordinary_match","0"),("exception","AssertionError"),
                            ("closed",str(int(f["closed"])+1)),("sender","4"),("ticks","0")):
                with self.subTest(field=k),self.assertRaises(ValueError):
                    v.rejection(dict(f,**{k:value}),5,144000)
            for h in range(18000,144001,18000):
                x=verify.emit(None,dict(through=h),{"Q":0},f)
                self.assertEqual("Q" in x,h<t)
                self.assertEqual(x["status"]=="price-stopped",h>=t)

    def test_state_schema(self):
        with tempfile.TemporaryDirectory() as tmp:
            path=Path(tmp)/"ordinary.csv"
            fields=["clock",*v.STATE]
            for k in fields:
                left=[x for x in fields if x!=k]
                path.write_text(",".join(left)+"\n"+",".join(["a"*64]*len(left))+"\n")
                with self.subTest(missing=k),self.assertRaisesRegex(ValueError,"schema"):
                    v.one(path,fields)

    def test_message_carry(self):
        total=dict(attempts=6,sources=4,followers=2,cancel_attempts=1,cancelled=1,
                   fills=2,submitted=4,sends=5)
        p=dict.fromkeys(v.PREFIX,"a"*64)
        p.update(through=36000,full_checks=3,owner_checks=3012,touched_checks=12,
                 last_id=107,highest_id=105,processed=9,sources=4,cancel_attempts=1,events=7,
                 peak=3004,queued=3003,pending_followers=3,enqueued=3012,contested=2,live=98)
        v.messages(p,total,2)
        with self.assertRaises(ValueError):
            v.messages(p,dict(total,sends=2),2)
        self.assertEqual(verify.fingerprint(dict(a="x",**{"timing.csv":"caseA"})),
                         verify.fingerprint(dict(a="x",**{"timing.csv":"caseB"})))


if __name__=="__main__":
    unittest.main()
