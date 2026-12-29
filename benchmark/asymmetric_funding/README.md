# Asymmetric individual funding and elapsed time on graph D

This opt-in experiment reuses the ordinary NetTrader simulator and the IIa
funding oracle. No simulator files or default runs change. The design is in
[study.toml](study.toml). The design digest covers its bytes, the verified
ordered IIb seed file and the seed selection and physical scheduling code
in [design.py](design.py), in that order. See [RUN.md](RUN.md) for the
environment, graph, selections, interruption handling and startup commands.

Each restored owner starts with 100 × BC money and BS shares including
opening commitments. The opening comes from the same corrected and funded
(2,2) donor for a seed. A larger coordinate is still finite. A complete
long path supplies all of its own outcomes. Independently initialized short
runs check prefixes without changing the statistical weight of that path.

The Julia observer predicts fills using pre-decision liquidity and copies
of the active streams. It compares all nine event fields using an ordered
SHA-256 stream of little-endian 64-bit words with exact price bits. It
keeps one window of predictions, serializes 4,096 rows at a time, and
checks the cumulative digest against actual events through every boundary.
The original event vector remains in the simulator. The observer tests
touched accounts after each handler, including in-flight passive credits,
and all accounts at opening and after settlement at every window close.
It reads the minimum after initialization and replies. A gap can close
several windows before any subsequent selection or tie draw. Queue hashes
drain deep copies. Source records include initial renewals and subsequent
attempts by trader, clock and ordinal with innovation bits and next times.

Only a matching production rejection of a finite nonpositive or zero-rounded
proposal qualifies as a price stop. The observer records the innovation
before sizing. Follower sides come from the message. For an invalid source
limit the prospective side comes from a copied generator since validation
can precede that draw. A fresh ordinary run must fail identically with the
same economic state and pending work. Another replay through the preceding
slot checks recorded history. No outcome includes any part of the failing
slot. The surviving full windows must end strictly before it.

## Verification

Run the focused tests independently of the package suite.

```sh
study=benchmark/asymmetric_funding
julia --startup-file=no --project=. "$study/tests.jl"
python3 -B -m unittest discover -s "$study" -v
```

With a fresh external design directory as in RUN.md, the following commands
launch all tasks and verify the resulting local store. Omit `--write` to
compare against an existing compact directory. Batch size is a ceiling.
Cold-start estimates from rank one further limit grouping of long paths.
The guard still enforces the actual elapsed time and resident memory.

```sh
python3 -B "$study/run.py" --root "$out" --resume --batch 22
python3 -B "$study/verify.py" full "$out" --write
python3 -B "$study/verify.py" compact "$out/compact"
```

The full checker verifies receipts, measurement hashes, detailed holder
and decision aggregates, source, queue, event and accounting checks from
the worker, prefix equivalence and ordinary controls. Review the
[table definitions](TABLES.md) and [analysis conventions](ANALYSIS.md).
The portable checker rebuilds scientific coverage, opening allocations,
cross-arm checks, normalized totals, paired estimates and intervals from
compact records. It cannot inspect omitted owner panels or replay every
event independently of the Julia checks. Local regeneration closes that
gap for selected tasks. Given a regenerated evidence directory and a
reference compact directory, run for example

```sh
python3 -B "$study/verify.py" compare "$out" --reference "$reference" --select \
  20813-50-150-72000-short 20813-150-50-72000-short \
  20813-100-100-288000-long 5946-5000-5000-72000-short
```

For the review archive, run `python3 -B review.py --extract NEW_DIR` in
its review folder. This checks file integrity and invokes the delivered
source on the decompressed evidence. It leaves source and compact
subdirectories in NEW_DIR. The SHA-256 inventory detects accidental
changes and does not authenticate the publisher.
