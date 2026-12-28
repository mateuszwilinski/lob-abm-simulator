# Owner and market measurements

All monetary fields use cents. Share fields count units. These checks use the pilot’s one-cent grid and all-funded or all-unrestricted population. The reference derives signed flows from both sides of each fill. It subtracts open commitments and undelivered receipts from each funded owner's total to obtain free balances. The active side receives assets immediately. The passive side gains spendable assets at its matching update. Both legs apply to a self-fill. The observer reconciles touched owners against actual balances after complete handlers and checks all owners, live orders and quantities on both sides at each checkpoint. The order-ID check on FIFO assumes this model's increasing IDs and absence of amendments.

## accounts.csv

There are five rows per owner, including owners with no attempts. Window 0 is the opening before trading. Windows 1 to 4 end at 18,000, 36,000, 54,000 and 72,000. The `through` column gives the inclusive endpoint after settlement.

- `cash_flow` and `share_flow` are cumulative signed changes since opening. Both sum to zero. `bid_cents` and `ask_units` are live commitments implied by resting orders, including for unrestricted agents.
- `free_*`, `reserved_*` and `pending_*` are funded balances at the checkpoint. Each asset's three parts sum to its initial endowment plus its signed flow. `wealth` is total cash plus 10,000 cents per share including reserved and pending assets. Unrestricted rows leave all financial and exposure fields after `ask_units` blank.
- Each `t_*` is a count of **slots in just that window** meeting a free-balance test, with zero elapsed slots at opening. The zero tests mean exactly zero free assets. For low1 the thresholds are strictly less than 10,000 cents or one share. Low5 uses 50,000 cents or five shares. Either includes both. A person's state first updates the elapsed count through the previous slot when touched. All owners are flushed through each checkpoint. Multiple actions at one timestamp contribute a single final observation.

## market.csv

Rows 1–4 cover separate windows. Row 0 covers the whole run, preserving missing-midpoint spells that straddle windows. The four occupancy counts partition `slots`. A midpoint exists exactly in `two_sided` slots. `longest_gap` counts consecutive slots without one. Divide `spread_cents_sum` by `two_sided`. Best-price and total depth sums include zero on an absent side and use all slots. Imbalance uses (total bid units minus total ask units) divided by their sum at each nonempty slot. Divide `imbalance_sum` by `slots - empty`. Undefined ratios are missing. Observations hold through the next idle interval, even across a window boundary. No fallback price is inserted.
