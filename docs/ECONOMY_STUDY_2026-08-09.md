# Economy + stat-bar study — Social Cafe — 2026-08-09

_Full simulation of the live loop, including every stat bar. Supersedes the
tables in `ECONOMY_ANALYSIS.md` §2–§4 and §9–§10, which were computed on
2026-08-03 against a model that no longer matches the game._

**Reproduce:** `cd tools && python run_study.py`. Config comes from
`tools/config.json`, which `tools/dump_config.luau` emits from the **live**
`Config` modules — see §0.

---

## 0. Why the old numbers could not be trusted

`tools/economy_sim.py` had two faults that made every table it produced
unreliable, and both are now fixed:

1. **Its input was a hand-maintained copy with no generator.** `tools/rec.json`
   was last touched **Aug 3**; `Recipes.luau` was last touched **Aug 9**. It still
   said espresso spoiled in 240s when the live value was 420s. That is the same
   silent-drift failure `SESSION_HANDOFF` §4 finding 3 describes.
2. **Its model was out of date.** Its own header says it simulates *"customers
   spawn on the demand rate with **no stock check**"* — the exact behaviour
   replaced on 2026-08-09, when ordering became stock-weighted.

`tools/dump_config.luau` now emits the config by **requiring the real modules**,
so there is no parser to drift and a renamed field appears as a missing key
rather than a plausible wrong number.

### How much to trust this study

It is a **model**, calibrated against one live Studio measurement (level 1, two
chairs: 50% of production sold, which the model reproduces at 72% for the same
stage with the same seats — the residual is the model assuming a player who
cleans and plans well). It assumes an **active player** throughout.

It does **not** model: mischief and neighbour interference, manual cooking,
mastery bonuses, VIP arrivals as discrete events, or multiplayer contention.
Treat single percentages as ±10, and read the **shapes**, not the decimals.

---

## 1. The supply ceiling

`work-minutes/hour = 40 + (level − 1) × 3`, and one appliance can do 60
work-minutes an hour.

| staff lvl | work-min/hr | 1 machine | 2 machines | binding |
| ---: | ---: | ---: | ---: | --- |
| 1 | 40 | 40 | 40 | staff budget |
| 3 | 46 | 46 | 46 | staff budget |
| 5 | 52 | 52 | 52 | staff budget |
| 7 | 58 | 58 | 58 | staff budget |
| 10 | 67 | **60** | 67 | **appliances** |

A second appliance only ever matters at level 10, and then by 7 work-minutes an
hour. **Buying a second machine is very nearly a dead purchase** — the same
finding as the old §3.3, and it has not changed.

## 2. The recipe ladder — healthy

Coins per work-minute is the only figure that matters, because work-minutes are
the scarce resource.

| recipe | lvl | prod-min | payout | ingredients | **net/work-min** | spoils |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| espresso | 1 | 1.0 | 4 | 3 | **1.00** | 7m |
| tea | 1 | 1.3 | 5 | 3 | 1.54 | 7m |
| sandwich | 2 | 1.9 | 12 | 8 | 2.11 | 8m |
| cappuccino | 2 | 1.4 | 8 | 5 | 2.14 | 5m |
| croissant | 3 | 1.9 | 12 | 7 | 2.63 | 12m |
| latte | 4 | 1.8 | 12 | 7 | 2.78 | 5m |
| fruit_salad | 5 | 1.4 | 12 | 8 | 2.86 | 7m |
| muffin | 4 | 2.2 | 14 | 7 | 3.18 | 15m |
| iced_tea | 5 | 1.4 | 10 | 5 | 3.57 | 8m |
| mocha | 6 | 1.9 | 16 | 9 | 3.68 | 6m |
| cinnamon_roll | 6 | 2.8 | 22 | 10 | 4.29 | 12m |
| club_sandwich | 7 | 2.9 | 26 | 12 | 4.83 | 8m |
| **slow_roast** | **8** | — | — | 30 | **CANNOT BE PLANNED** | 20m |
| quiche | 9 | 4.2 | 38 | 10 | **6.67** | 10m |

**A 6.7× rise, and every unlock is a genuine step up.** The old §3.2 complaint
("levelling up is usually a downgrade", 2.3× spread, level-1 espresso beating six
later recipes) is **fixed** — the 2026-08-03 re-tier worked.

🔴 **`slow_roast` (level 8) has no `productionMinutes`.** Every other recipe has
one. Without it `handleSetPlan` rejects it and `GetPlannedProductionPerMinute`
skips it, so it can never enter a production plan — a whole level-8 unlock that
does nothing. It also has by far the worst ingredient cost (30 against a 50
price), so even manually it is a losing dish.

## 3. The room, and how many chairs each stage needs

A diner holds a seat for ~147s (12s walk-in + 45s dining + 90s lingering).

| lvl | production/min | arrivals/min | people in room | seats needed |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 0.52 | 0.67 | 1.6 | 2 |
| 3 | 0.58 | 0.76 | 1.9 | 2 |
| 5 | 0.67 | 0.87 | 2.1 | 3 |
| 7 | 0.73 | 0.95 | 2.3 | 3 |
| 10 | 0.77 | 1.00 | 2.4 | 3 |

⚠️ **This contradicts `ECONOMY_ANALYSIS` §9**, which predicted 2.2 → **6.0**
people and chairs scaling 2 → 6. The room actually holds **1.6 → 2.4**, because
arrivals are capped at production × 1.3 and production per *serving* is lower
than §9 assumed — a coin-optimal plan makes few expensive dishes, not many cheap
ones. **The café is fuller than it was before the 150s visit landed, but only
about 40% as full as §9 claimed.**

## 4. Seats are the real constraint

Percentage of arrivals turned away with `😡 NO EMPTY CHAIR!`:

| lvl | 2 seats | 4 seats | 6 seats | 8 seats |
| ---: | ---: | ---: | ---: | ---: |
| 1 | **31%** | 4% | 0% | 0% |
| 3 | **37%** | 6% | 0% | 0% |
| 5 | **40%** | 11% | 1% | 0% |
| 7 | **43%** | 13% | 1% | 0% |
| 10 | **46%** | 12% | 1% | 0% |

**The four free starter chairs are close to correct**, and six is comfortable for
the whole game. Two chairs — which is what the tutorial asks for ("place a table
and two chairs") — throws away a third to a half of all custom. That matches the
live measurement exactly: a two-chair café produced constant `NO EMPTY CHAIR`
walkouts.

## 5. The whole café, stage by stage

Seats sized to the room; cook hired from level 4, cleaner from level 6.

| lvl | seats | prod/h | served/h | spoiled/h | sold% | net/h | gifts/h | Buzz | Sat | Stars |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 2 | 40 | 29 | 10.7 | 72% | 10 | 110 | 5.1 | 1 | 2 |
| 2 | 2 | 33 | 28 | 4.8 | 84% | 59 | 110 | 1.0 | 1 | 2 |
| 3 | 2 | 35 | 29 | 5.5 | 83% | 61 | 110 | 0.0 | 0 | 2 |
| 4 | 2 | 38 | 32 | 5.3 | 84% | 71 | 110 | 1.0 | 1 | 2 |
| 5 | 3 | 52 | 42 | 8.8 | 81% | 35 | 110 | 32.9 | 3 | 2 |
| 6 | 3 | 42 | 42 | 0.5 | **98%** | 113 | 110 | 26.4 | 1 | 2 |
| 7 | 3 | 44 | 42 | 1.3 | 96% | 110 | 110 | 20.9 | 2 | 2 |
| 8 | 3 | 46 | 44 | 1.3 | 95% | 114 | 110 | 20.3 | 6 | 2 |
| 10 | 3 | 46 | 44 | 1.3 | 95% | 114 | 110 | 20.3 | 6 | 2 |

**Spoilage is now a level-1 problem only** — 27% of production at level 1, under
3% from level 6. The 2026-08-09 ordering fix plus the espresso shelf-life change
did their job; what remains at level 1 is a two-chair café that cannot seat the
customers its kitchen is cooking for.

---

## 6. THE STAT BARS

| bar | range | L1 | L10 | what moves it |
| --- | --- | ---: | ---: | --- |
| **Buzz** | 0–105 | 5 | **20** | +1 served, −2 walkout, −0.9%/min decay |
| **Satisfaction** | 0–100 | **1** | **6** | +0.8 served, −6 walkout, −9 dirty, −8 no-seat |
| **Cleanliness** | 0–100 | 66 | 100 | −11 per dirt every 55s, +13 per clean |
| **Reputation** | 0–4000 | 406 | 588 | +2 served, plus session gifts |
| **Stars** | 0–5 | 2 | **2** | 50 / 200 / 600 / 1500 / 4000 |

### 🔴 Satisfaction is pinned at zero — worse than "meaningless"

`ECONOMY_ANALYSIS` §2.4 concluded satisfaction "gates nothing" and the owner chose
to keep it for a future consequence. The simulation shows something worse: it is
not merely inert, it is **visually always empty**.

A serve grants **+0.8**. A walkout costs **−6**, a no-seat **−8**, a dirty room
**−9**. With ~23% of arrivals unfeedable by design (`demandHeadroom = 1.3`), the
losses outrun the gains by roughly 2:1 at every stage. It settles at **1–6 out of
100** and never recovers. A player looking at that bar sees a café failing
completely, at every level, forever — which is exactly the feeling economy fix #4
was meant to remove.

### 🔴 Buzz still cannot approach its ceiling

Buzz settles at **20–33 out of 105** — a bar, a sign and a plaza leaderboard all
permanently below a third full. §2.5 predicted a structural ceiling near 31 and
that is confirmed; the decay term added since keeps it honest as a *throughput*
readout, but the **top two-thirds of the range remain unreachable**.

### Stars stall at 2 of 5

Reputation reaches ~600 in six hours of play — third star at 600, fourth at 1500,
fifth at **4000**. At +2 per serve and ~44 serves/hour, the fifth star is roughly
**35 hours of continuous play** away. Not broken, but the top of the scale is far
outside what a session shows.

### Cleanliness is fine

It only collapses if nobody cleans. With Pia hired (level 6+) it pins at 100. Its
one sharp edge: below **30** every customer is rejected outright, and the bar
falls 11 per dirt every 55s — so an idle café with no cleaner can reach total
rejection in about **five minutes** of neglect.

---

## 7. Income mix — the café still barely beats idling

| lvl | café net/h | session gifts/h | goals/h | VIP/h | **café share of income** |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 10 | 110 | 6 | 4 | **8%** |
| 4 | 71 | 110 | 6 | 4 | 37% |
| 6 | 113 | 110 | 6 | 4 | 49% |
| 10 | 114 | 110 | 6 | 4 | **49%** |

**Session gifts are still ~half the economy at every stage**, exactly as §4 found
on 2026-08-03. Its recommendation (fix #8: cut gifts to ~30% of café income) was
never implemented. A player who idles on the plaza earns **110 coins/hour**; a
level-1 player running their café well earns **10**. The café does not overtake
the gift timer until **level 6**.

The whole-game income arc is **10 → 114 coins/hour**. Excluding the level-1
outlier it is 59 → 114, under **2×** across nine levels.

## 8. Coin sinks — the game no longer ends

| sink | coins |
| --- | ---: |
| all seating | 950 |
| all appliances | 675 |
| hire cook + cleaner | 1,000 |
| staff upgrades (both roles to 10) | 9,000 |
| **expansion tiers** | **33,000** |
| **TOTAL** | **44,625** |

At a maxed ~234 coins/hour that is **~190 hours to buy everything**. The old §3
finding — "about 11,000 coins of sinks; the game ENDS around hour 20 with coins
piling up" — is **fixed**, entirely by economy fix #7's expansion tiers. That one
change is 74% of all the money in the game.

## 9. The coin-optimal plan is not the Buzz-optimal plan

Both at level 10, six seats:

| strategy | menu | served/h | net/h | Buzz |
| --- | --- | ---: | ---: | ---: |
| richest minutes | tea, espresso | 46 | **125** | 29.1 |
| most servings | espresso, tea | **60** | 91 | 22.7 |

Buzz counts **customers**, not coins, so the two goals genuinely pull apart —
37% more customers for 27% less money. Worth knowing before Buzz is ever wired to
a reward.

---

## 10. Verdict, and what to do about it

**Balanced?** The *production* economy is in good shape: the recipe ladder rises
6.7×, every unlock is a promotion, spoilage is solved above level 1, and there
are finally 190 hours of things to buy.

**Three things are not balanced**, in priority order:

1. 🔴 **Satisfaction reads as total failure at every level.** It sits at 1–6 out
   of 100 because walkout penalties outrun serve gains ~2:1. Cheapest honest fix:
   raise `satisfactionPerServe` from 0.8 to ~3, or cut the walkout losses by half.
   It gates nothing, so this is a pure presentation fix with no economic risk.
2. 🔴 **Session gifts are still half the economy** — 110/h passive against 10/h
   at level 1. Fix #8 was recommended on 2026-08-03 and never done. Playing well
   should beat idling from the first hour, and today it does not until level 6.
3. 🟠 **`slow_roast` cannot be produced at all** — no `productionMinutes`. A dead
   level-8 unlock.

**Two smaller ones:** a second appliance is worth 7 work-minutes an hour and
nothing else; and the tutorial asks for two chairs when four is the number that
stops a third of your customers walking out.

**No code was changed by this study.** These are findings, not edits.
