# IIc compact evidence dictionary

Use the CSV names below after decompression. Times are integer slots. Sizes are shares, cash and executed value are cents. Blank measurements are unavailable. A measured zero is 0. Hashes are SHA-256 in lowercase hexadecimal. [ANALYSIS.md](ANALYSIS.md) defines the summary tables, denominators, comparisons and uncertainty.

## Keys and coverage

- **windows.csv** and **endpoints.csv** each use the scientific key `seed,BC,BS,through`. The two files describe different intervals even at the same end. A window spans `through − 17999` through `through` inclusive. An endpoint starts at slot 1. Both use the final state after all replies at the boundary. Expect 5,900 window keys and 1,475 endpoint keys including missing records.
- Initial holdings per trader are 10,000 × BC cents and BS shares including opening commitments. Line number in `seeds.txt` gives rank. All 100 ranks enter each short arm. The first 25 continue in the first five arms of `study.toml`. A continuous long run supplies its own first endpoint. Count each seed–arm–time once.
- `status=complete` identifies usable observations. For `price-stopped`, the first invalid proposal in `stop_slot` excludes every interval ending at or after that slot. Earlier verified windows survive even without a complete first endpoint. `resource-blocked`, `unresolved` and `unattempted` describe other missing work. See `reason` for context.
- **paths.csv** identifies a physical run by `task`, formatted `seed-BC-BS-horizon-mode`. Modes `short` and `long` identify independently initialized paths. The standalone short copy of an extended path checks the early prefix. Modes `pilot`, `repeat` and `check` cover seed 17, reverse-order short controls and intermediate horizons. Controls carry no additional statistical weight. `closed` counts verified windows. A physical stop can coexist with complete earlier scientific records.
- **details.csv** gives per-task file digests for comparison with local regeneration. The path's `detail_hash` summarizes its deterministic evidence. Timing is excluded.

## Opening

**orders.csv** uses `seed,id` for the common opening, with one ABC share per order. `sampled` and `owner` are the original and final donor owners. `rank` here means reassignment search position, zero for an unchanged assignment. `raw_hex` gives the original Float64 price bits. `bid` is 1 for bids and 0 for asks. `price_cents` includes the opening lock correction. `fifo` starts at 1 within each side and tick.

The opening fields of **paths.csv** include `highest_id=100` and `first_id=101`. `raw_hash` covers sampled prices and owners. `order_hash` covers ordered ID, final owner, price in cents, bid flag and quantity. `registry_hash` covers agent enumeration, ordered neighbors with weights and cancellation key order. `price_tail`, `owner_tail`, `agent_hash` and `tie_hash` fingerprint initial stream continuations. `graph_hash`, `config_hash` and `fundamental_hash` identify the ordered graph, exact effective TOML and horizon-length fundamental series. See [opening.py](opening.py).

## Decisions, messages and trading

**cells.csv** partitions scientific windows by task, `through`, `origin` (source or follower), `kind` (limit or market) and incoming `side` (buy or sell). **degree.csv** partitions attempts, financial constraints and sends by owner degree `bucket` (4–5, 6–9, 10–19, 20+). Sum matching window counts through a completed endpoint for cumulative values. The following definitions apply to the time tables and the corresponding cell columns.

| Fields | Interpretation |
|---|---|
| attempts, sources, followers | Selected orders including suppressions. Sources S use own clocks. Followers F are neighbor requests processed in this interval. |
| Q, U, A, X, L, E | Desired, depth-eligible, admitted, immediately executed, newly resting and expired units. Only market buys cap U at displayed ask depth. X ≤ A ≤ U ≤ Q and A = X + L + E. |
| full, reduced, suppressed, submitted | Counts with A = Q, 0 < A < Q, A = 0 and A > 0 respectively. |
| depth, no_depth, depth_units | Attempts with Q > U, attempts with U = 0 and units Q − U. |
| financial, cash, inventory | U > A attempts, split into constrained buys and sells. Divide by attempts or by attempts minus no_depth for eligible incidence. |
| financial_reduced, financial_suppressed | Constrained attempts with 0 < A < U and A = 0 < U respectively. |
| cash_units, inventory_units | Buy and sell losses summing to U − A. |
| none, depth_only, cash_only, inventory_only, mixed | Exclusive causes. Mixed combines depth and cash. |
| X_free, missed | Immediate executable units on the same book without financial limits, and X_free − X. Missed units can overlap financial losses. |
| positive, zero_fill, positive_buys, positive_sells | Submissions with positive or zero X and the incoming sides of positive executions. |
| fills, value_cents, self_fills, self_units, self_aggressors | Execution count and value counted once on the aggressor side. Self fields count self-matches, their units and requests with any self-match. |
| sending, sends, zero_sending, zero_sends, suppressed_sends | Requests sending onward messages, messages sent, both restricted to zero-fill submissions, and sends from suppressed requests (always zero). |
| cancel_attempts, cancelled | Cancellation clocks including renewals without a target, and actual removals. |

`source_X + follower_X = X`. For `buy_submitted`, `buy_A` and `buy_X`, subtract the buy component from its total to recover sells. `hub_*` gives the 20+ group's counts. Per-seed primary ratios use F/S, X/S and (U − A)/Q. Zero denominators give missing values. Add pending followers at the window start to sends and subtract closing pending followers to obtain F.

## Owners and market

`ever` and `repeat` count distinct owners constrained at least once and twice, respectively. `first_bind` and `earliest_bind` give the median and minimum absolute first binding slot among affected owners in the interval. These fields require recomputing owner histories for cumulative values.

Closing `free_*` and `reserved_*` are totals over all 1,000 owners including idle traders. Pending credits have settled. Wealth equals total cash plus 10,000 cents per share. For cash, shares and wealth, `*_ss` sums squared deviations from the owner mean, `*_sd` is population SD and `*_hhi` sums squared owner fractions of the aggregate. `t_zero_*` and `t_low_*` count final owner-slot states with zero free assets or strictly below 1 or 5 units. Cash uses 10,000 cents per unit. Either includes both. Divide by 1,000 × slots.

`two_sided`, `bid_only`, `ask_only` and `empty` partition `slots`. Divide `spread_cents_sum` and `mid_halfcents_sum` by two_sided. Midpoint sums and `min_mid_halfcents` use 200 units per price unit. Missing midpoints have no fallback. `gap_count` counts missing spells. Leading, trailing and longest gaps are lengths in slots, joining spells across windows for cumulative records. Best and total depth sums use all slots with absent sides zero. Divide `imbalance_sum` by slots minus empty for the mean of (bid depth − ask depth) / total depth.

## Checkpoints, exceptions and execution evidence

**prefixes.csv** uses task and each closed `through`. `last_id` includes attempted gaps and equals 101 plus attempts. `highest_id` tracks accepted orders. `live` counts resting orders. `enqueued = processed + queued`, with 3,000 source clocks plus `pending_followers` queued. Processed messages include attempts, cancellation attempts and passive updates. `events` counts submitted orders, cancellations and fills. `peak` is maximum queue length. `contested` counts selections with multiple eligible entries. Full, touched and owner checks count complete audits, touched-account checks and total account checks.

- `book_hash`, `owners_hash`, `accounts_hash` and `queue_hash` cover ordered live orders, owner bindings, six balance components per owner and queued payloads in pop order. `event_hash` and `mid_hash` preserve ordered event fields and midpoint bits through the cutoff. `tie_hash` and `model_hash` fingerprint RNG continuations.
- `source_hash` covers cumulative starts, innovations and renewals by owner, clock and ordinal. `owner_source_hash` covers the current window's source attempts, Q and cancellation attempts by owner. `trace_hash` and `sign_hash` also cover just that window, recording the decision tape and positive aggressor signs (−1 buy, +1 sell).
- **ordinary.csv** shows independent terminal controls. `clock` is the cutoff. State fields correspond to the final prefix. Where exported, `mid_csv` and `event_csv` identify the two public CSV files with sizes in bytes.
- **stops.csv** records the rejected limit's time, attempted ID, owner, origin, sender (0 for source), side and quotes. Bid, ask, anchor and raw are in price units. An absent quote may be NaN. `size_z` and `price_z` are innovations. Raw equals anchor + 2 × price_z and ticks round raw / 0.01 to nearest. `exception` and `ordinary_match` identify the confirmed rejection. `processed`, `prefix_hash` and `book_hash` describe preceding messages, ordered event history and the book at failure.
- **timing.csv** reports per-task Julia mode and phase, elapsed, GC and compilation seconds, allocated bytes and allocation counts. **jobs.csv** summarizes launcher attempts, resource measurements and disposition. Job completion refers to verification and publication. See [RUN.md](RUN.md) for guards, retries and local receipts.

The compact evidence supports arithmetic and fingerprint comparisons. Inspect detailed tables locally to verify individual balances and counts. Julia regeneration rechecks live handles, settlements, event order and actual stream continuations.
