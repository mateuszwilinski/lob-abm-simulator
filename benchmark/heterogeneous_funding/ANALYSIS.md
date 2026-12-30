# Heterogeneous funding sensitivity

Run from the source root with Python 3.11 or later. Set `DATA` to the directory containing the verified `runs.csv` and `groups.csv`. The output is UTF-8 CSV with LF endings and 12 significant digits for derived values.

```sh
python3 -B benchmark/heterogeneous_funding/test_analysis.py
summary=$(mktemp -d)
python3 -B benchmark/heterogeneous_funding/analyze.py "$DATA" "$summary"
```

The analysis checks the 56-case grid, group identities against the two pinned templates, funding, admissions, execution arithmetic, aggregate passive updates, slot coverage and full-run regime sums. A price stop leaves the interrupted and later intervals unavailable. Only complete intervals contribute. Blank values mark unavailable data, inapplicable measures or zero denominators. A measured zero is 0.

## Scope and pairing

**levels.csv** gives per-run observations. `policy` describes the market and `funding` describes the owners in the row. The following scopes overlap.

- `market` includes all owners and gives time with both quotes. `strategy` combines all groups of the named family before computing rates.
- `group` keeps Chartist(1) and Chartist(2) separate in all small fixtures. `funding` pools owners under each actual funding mode in small mixed markets.

Read each 400-slot fixture s1–s4 separately. F has eight seeds. Its `full` interval covers slots 1–720,000 and `prefix` covers 1–72,000. The four disjoint regimes r1–r4 start at 1, 180,000, 360,000 and 540,000 respectively. The prefix overlaps r1. Sum only r1–r4 to reconstruct full counts, keeping owners fixed.

**changes.csv** subtracts right from left within design, seed, interval and scope. The policy and rule columns identify the left run. `experimental-existing` holds policy fixed. `individual-unrestricted` holds the rule fixed. The small fixtures also give `mixed-unrestricted` and `individual-mixed`. Comparisons of the two funding subsets within mixed markets use the same subset across direction rules. Policy changes compare the same strategies and groups. Percentages change in percentage points.

**summary.csv** covers F only. Select `kind=level` or `kind=change`, then interval, scope, family, policy, rule and measure. Every row plans eight seeds. `complete` counts available runs or pairs. `valid` counts defined values. Each valid seed has equal weight. Mean, median, minimum, maximum and positive, zero and negative counts use those values. An even sample median averages the middle two. Rates and signs use rational arithmetic before formatting. These descriptive comparisons measure sensitivity within the simulated paths. A rule change can alter subsequent signals, quotes and fills.

## Counts and denominators

Attempts count limit and market proposals including suppressed orders. Each maker ladder step on each side and each processed taker chunk counts separately. Activations also include parent plans, failed signals, passive updates and cancellations. `Q` is desired size. `U` caps funded market buys at displayed ask depth and otherwise equals Q. Admitted `A` splits into immediate execution X, resting L and expired E. X counts each executed share once on the incoming side, including self-fills. `claims` and `notifications` count passive updates separately.

Each `_pct` field multiplies its ratio by 100. Ratios pool the indicated groups within one seed and interval.

| Fields | Numerator and denominator |
|---|---|
| attempts_per_owner, X_per_owner, X_per_attempt | Named count divided by owners including idle traders, or by attempts |
| submitted, reduced, suppressed, positive (each with _pct) | Attempts with A > 0, 0 < A < Q, A = 0 or X > 0, each divided by attempts |
| financial, financial_reduced, financial_suppressed, cash, inventory (each with _pct) | Attempts with U > A, its positive and zero admission subsets, or its buy and sell subsets, each divided by attempts |
| financial_eligible_pct, covered_pct | Financial constraints divided by attempts with U > 0, or constraints affordable with reserves included divided by financial constraints |
| no_depth_pct, depth_pct | U = 0 or U < Q counts divided by attempts |
| financial_Q_pct, depth_Q_pct, X_A_pct | (U − A) / Q, (Q − U) / Q and X / A using unit totals |
| zero_fill_pct | Submissions with X = 0 divided by submissions |
| partial_fill_pct, self_fill_pct | Executions leaving a passive remainder, or self-executions, divided by fill count |
| failed_signal_pct | Failed market signals divided by attempted markets plus failed signals in the Chartist and Fundamentalist families only |
| coverage_pct | Final slot states with both quotes divided by slots |
| missing_mid_pct, both_missing_pct, missing_lag_only_pct | Current midpoint missing (including both), both missing, or only lagged midpoint missing, each divided by Chartist limit decisions |
| flips_pct, flips_trigger_pct | Direction disagreements evaluated on the same visited state divided by Chartist limit decisions or by current-missing Chartist limit decisions respectively |

A flip records what the two direction rules would do at that decision. After paths diverge, paired changes include subsequent differences in the states visited. Missing-midpoint incidence at decision times and time without both quotes have different denominators.
