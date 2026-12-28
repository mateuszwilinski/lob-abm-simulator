# Paired starting states and terminal comparisons

The four blocks in `pilot.toml` share the verified 1.4e-I D design. Generate D in a fresh directory with the existing study. The three input checksums, symbol ABC, levels 5, tick and full model settings are checked before using it. B=5 is confined to this pilot. The accepted seed–volume combinations are explicit.

## Opening evidence

- `manifest.csv` has 56 logical cases. Its key is seed, volume, regime and method. The `run_id` identifies the actual trajectory. Only a natural opening can reuse a common trajectory, and only at the identical seed, volume and funding with a matching complete starting fingerprint and the same vector of recipients. Count each of the 40 run IDs once. The B column and account hash are empty for unrestricted traders.
- `configs/<seed>-<volume>-<regime>.toml` contains the target settings for both methods. `network_D.csv` sits alongside these files. The scheduler uses the default activation-v1 neutral ranks, random ties and simulation seed XOR 0x5343484544554c45. The full fundamental path is constant 100.0. The Python runner separately guards jobs and receipts.
- `orders.csv` gives each order by logical key and ID. It stores the sampled owner, 16 hex digits of the raw price word, initial direction (bid=1), final cent price, symbol, size, owner, one-based FIFO position and rank in the replacement permutation. Rank zero means the sampled owner kept it. In common arms the rank belongs to the B=2 donor. The manifest reports transferred count relative to the sampled owners, bid commitments in cents, ask units and the number of owners with live orders. Unrestricted totals describe implied commitments.
- `registry.csv` gives the actual dictionary enumeration (one-based position), ID and degree. Every roster and ordered neighbour list is checked against D. Each order map is checked by handle against the book. Each funded owner starts with B shares and 10,000 B cents including reservations. All pending credits start at zero.

For a new instance call `build(design_dir, seed, volume, regime, method)` within the diagnostics module. The natural arm uses ordinary setup with opening observers. Common arms regenerate the extreme natural donor and restore its verified orders in ID order through public seeding. Both arms check the actual assignments against the independent 1.4e-I permutations, including the supplementary B=5 treatment. The highest ID is V, the initial counter V+1 and the first attempt V+2. Passing the target TOML to ordinary setup alone would discard common ownership.

## Fingerprints

Hashes use SHA-256. All numerical binary sequences use little-endian 64-bit words. Cash is in cents, commitments use the validated final price, and Float64 values retain all bits.

The manifest identity hashes UTF-8 fields separated by LF without a trailing LF. Use seed, volume, regime, B, then the 11 hash columns from order_hash through content_hash in header order. Method and provenance remain explicit in the manifest.

- Order hash uses (ID, owner, price cents, bid flag, quantity) by ID. Account hash uses (free cash, free shares, reserved cash, reserved shares, pending cash, pending shares) by owner ID. Raw hash uses (raw price bits, sampled owner) by order ID. Price and owner continuations use 12 scalar UInt64 draws on copies of the respective natural book streams. Manual restorations retain the donor's raw evidence.
- The portable TOML file bytes give config_hash. All 72,000 binary fundamental prices give fundamental_hash. Registry hash follows registry order. For each person write ID, degree, every (neighbour ID, Float64 weight) in order, live key count and live order IDs in dictionary order.
- Initial agent hash uses three draws from each copied role stream in bundle order (1, 2, 4, 5, 3, 6 through 11), by ascending owner. Initial tie hash uses 12 draws on a copy. Julia checks the future generators against independent initialization without touching any stream used for trading.
- Content hash uses LF separators with no trailing LF. Its first five lines are `julia=1.12.4`, `word=64`, `endian=little`, `threads=1` and `openblas=1`. Each subsequent line is a relative path, one space and its SHA-256, in sorted path order for Project.toml, Manifest.toml and the Julia and TOML files in src, experiments and benchmark.

After trading compare the clock, ID counters, counts and raw midpoint and event hashes. Each event contributes all nine fields in declaration order. The book hash starts with the bid, ask and tick, followed by bids then asks, each with its level count and (ID, owner, Float64 price, bid flag, size) in best-price and FIFO order. Terminal owner and account hashes use the registry and account formats above. Every final live order is reconciled with its owner and size handle. Reservations, nonnegativity, zero pending credits and aggregate conservation are checked for funded traders.

After all other checks the calendar is drained by raw removal, preserving multiplicity. Queue hash uses time, priority, recipient, action (1 limit, 2 market, 3 cancellation), sender (0 source) and side (−1 absent, 0 ask, 1 bid). Symbol ABC is checked separately. Every owner must retain one of each independent clock beyond T. Both paths expose the tie tail. Audited runs also expose a terminal model digest using 12 draws per role on copies, in the same order as the initial hash.

## First changed decision or outcome

From the repository root, `OUT` is the evidence directory containing `manifest/`, `runs/` and, during generation, `traces/`. Use Python 3.11 or later.

```sh
python3 -B benchmark/funding_dynamics/compare.py "$OUT" --write
python3 -B benchmark/funding_dynamics/compare.py "$OUT"
```

Generate the comparisons before removing temporary traces. The second command validates the compact files without traces. It checks case keys, shared paths, fingerprints, window coverage and cause labels. Re-establishing the earliest divergence, including credit recipients on later fills within a sweep, requires regenerating the traces.

- `comparison/first.csv` covers 28 ownership comparisons (common on the left, natural on the right, with 16 identical starts reused) and 24 comparisons within common openings (generous on the left, other regimes on the right). Unrestricted comparisons carry the label `policy` because market-buy admission also changes. `reused` indicates one proven common start. `equal` means equal decisions and outcomes despite a distinct start.
- A decision index counts source and follower attempts and scheduled cancellations including no-ops. It excludes passive notifications. The scanner compares these rows in actual order, ignoring the pre-action free balances and pre/post quotes on their own. `fields` records changed fields separated by pipes. A cash or inventory label requires a change in admitted quantity after comparing U. An opening owner label records a changed passive recipient. A local FIFO reconstruction consumes X on the common prefix and checks fill count, first passive ID and execution value to detect a changed recipient even beyond the first fill. All opening orders are unit lots. The first changed credit can occur without a change in admission or trade price. The labels describe the immediate observable difference. They do not assign a mechanism to all later changes.
- `balance_decision` is the first observed difference in the acting trader's free cash or shares at matching actor and time, up to and including the first changed decision. Both arms must record nonnegative cash and shares. Zero is a valid balance. Comparisons involving unrestricted trading leave all three balance fields blank. This may leave ownership effects on other accounts unseen. Consult the opening balances and checkpoint records separately.
- `comparison/windows.csv` gives the two decision rows and one adjacent row on each side, where available, around both landmarks. Ordinals and FIFO positions start at 1. `left_hash` and `right_hash` use the SHA-256 of all temporary decision rows as 27 little-endian signed 32-bit words in the column order from `time` to `post_ask`. Action kind 1 denotes limit, 2 market, 3 cancellation. Sender zero denotes a source. Buy is 1, missing quotes use zero and absent financial fields are blank in the CSV (−1 on the temporary binary tape). Prices and cash are cents. Cancellation `order_id` is the selected target or zero and `cancelled` is its live quantity. For orders, `order_id` is the attempted ID, including gaps left by suppression.
