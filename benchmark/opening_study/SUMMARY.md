# Reading the opening summaries

Use Python 3.11+ with its standard library. From the repository root, set `results` to the study output directory containing `design/` and the batch subdirectories. Run these offline checks after generating all batches.

```sh
python3 -B benchmark/opening_study/audit.py "$results" --write
python3 -B benchmark/opening_study/summary.py "$results" --write
```

Omit `--write` on both lines to verify existing tables byte for byte. Add `--pilot` to both commands for seeds 17, 24, 30 and 65. Full and pilot results go to `summary/` and `pilot_summary/` respectively. The pilot, repeat and deliberately infeasible fixtures contribute no observations to the full tables. The summary script also exercises duplicate and missing keys, rejected setups and unavailable reconstructions on isolated synthetic inputs.

## Units and denominators

Every comparison is conditional on graph D. The 1,000 seeds are the paired units. All six policies, both methods and all three volumes use the same seeds. Seed summaries weight each applicable seed once. The owner distribution from the audit instead weights each owner on each seed once, including owners with no orders. The degree table weights individual transfers.

An empty field means unavailable or undefined. Zero is observed. In particular a funded empty book has zero reserve fractions. Reassignment fractions per order, imbalance and concentration on empty sides are undefined. Unrestricted owners have no accounts. Their book commitments are implied exposures only. Monetary fields use cents, including half cents for midpoints. Ratios are fractions. For each statistic `n` counts defined observations. The median averages the two middle observations for even counts. The 95th percentile uses the smallest observed value at which the empirical cumulative fraction reaches 0.95.

## Tables

- `groups.csv` counts attempted, successful and rejected setups. An unavailable common block has keys but no reconstruction attempts. `changed_sample` counts successful books with owner changes relative to the original sample. For natural setups these are funding repairs. For common books the assigned owners come from the extreme donor, even for unrestricted traders. `changed_per_attempt` and `changed_per_success` expose the two denominators. `repaired` counts books with further price correction after rounding. `corrected` counts affected orders. `moved_and_repaired` counts books with both changes, possibly on different orders. `B_sufficient_fraction` reports the fraction of valid draws with the original-owner threshold at or below B.
- `frequency.csv` gives the distribution of orders moved relative to the original sample among successful setups, including the zero bin when observed.
- `minimum.csv` counts each draw once per volume before any reassignment. It gives the separate cash and inventory thresholds and their maximum in units of B. Cash per owner is 10,000 B cents. This threshold concerns opening feasibility only.
- `measures.csv` summarizes successful setups. Each opening order is one unit. The moved fractions by side divide by that side's count. Owner fractions divide by 1,000. Cash and share reserve fractions divide by total endowments. `free_cents` and `free_shares` are totals after reservations. `zero_either` includes owners with both free balances at zero. `low_cash` and `low_shares` count owners below 50,000 free cents and five free shares respectively. `cross_*` counts owners who fell below the threshold due to the opening. The extreme arm starts below both.
- `strata.csv` conditions on observed natural outcomes. Market and concentration statistics use the unrestricted natural book, which retains the sampled owners. Owner shortages use the corresponding endowment before assignment. Cash and inventory shortages can overlap. `short_either` counts each affected owner once. Only observed strata appear.
- `degrees.csv` uses each natural transfer once, by side. The paired difference is the new owner's degree minus the sampled owner's. Higher and lower counts omit equal degrees. The same donor transfer is never counted repeatedly for the common arms.
- `pairs.csv` compares natural with common ownership within each policy and each pair of regimes within a method. `seeds` counts eligible study keys per arm. `pairs` counts seeds where both arms succeeded, including donor availability for any common comparison. `different_books` counts paired seeds with any ownership difference. `different_orders` counts distinct IDs with a different owner. `different_owners` counts the union of affected endpoints. All other metrics are signed differences **arm b minus arm a** computed on each seed before summarizing. `changed_orders` and `changed_owners` in the input case rows refer only to the same-policy natural versus common comparison.
