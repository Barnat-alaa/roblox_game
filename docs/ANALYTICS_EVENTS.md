# Analytics events

`AnalyticsService` is a **sink**: services call `Track` / `TrackOnce` with a
free-form params table and know nothing else. Since 2026-08-09 that sink writes
to **Output AND Roblox's `AnalyticsService`**, so funnels and drop-off reach the
Creator Dashboard.

All translation lives in `src/shared/Config/Analytics.luau` +
`src/shared/Utilities/AnalyticsMap.luau`. To change what the dashboard sees, edit
those — not the call sites.

## ⚠️ The live API fails silently

Measured against the real API in Studio, 2026-08-09. **Nothing here throws.** A
malformed call warns to Output at most, and is then discarded — so a broken
funnel looks exactly like a funnel nobody entered, weeks later.

| Constraint | Consequence |
| --- | --- |
| `LogCustomEvent` takes exactly **3** custom fields, keyed by the names in `Enum.AnalyticsCustomFieldKeys` (`CustomField01/02/03`) | Arbitrary keys do **not** warn in Studio and simply never appear on the dashboard. Hence `Config.fieldOrder`. |
| `LogEconomyEvent` arg #2 wants an **EnumItem**, arg #6 wants a **string** | Passing the EnumItem to #6 warns `argument #6 expects a string, but EnumItem was passed` and drops the event. Asymmetric. |
| Funnel steps are **1-based** | Step 0 is rejected. |
| Analytics only runs **on the server** | In Edit mode every call warns `AnalyticsService can only be executed on the game server`. |

Because a `pcall` cannot detect accepted-then-discarded, the shapes are pinned by
`tests/Analytics.spec.luau` (24 assertions) rather than by trusting the call.

## Studio does not report

`Config.logInStudio = false`. A Studio playtest of the **published** place would
otherwise file developer noise into the live funnel — the same discipline
`DataService.environmentPrefix` applies to DataStores. Output logging is
unaffected. Flip it in memory (never on disk) to debug the wiring itself.

## Custom events

Every `Track` call becomes a `LogCustomEvent`. Names are `snake_case` and are a
**schema**: renaming one splits its metric in two on the dashboard with no
warning. Add names; do not rename.

```
session_started            session_ended              tutorial_started
tutorial_step_completed    tutorial_completed         first_furniture_placed
furniture_placed           first_recipe_started       first_recipe_completed
first_customer_served      customer_served            staff_served
first_item_purchased       item_purchased             first_cafe_visit
cafe_visit                 cafe_named                 first_batch_collected
batch_started              batch_collected            stock_consumed
production_started         recipe_unlocked            manual_cook
daily_goal_completed       session_reward             surface_painted
facade_changed             vip_incoming               smell_bomb_bought
smell_bomb_used            mischief_lure              mischief_recruit_fail
```

`Config.fieldOrder` decides which params land in which slot, so a column means
the same thing every time. `Config.valueKey` nominates the one numeric the
dashboard can sum or average. Undeclared events fall back to alphabetical order —
deterministic, but only stable while the call site passes the same keys.

## Funnels

**Onboarding** (`LogOnboardingFunnelStepEvent`) — Roblox's built-in new-player
report. Step 1 is joining; steps 2–6 are the five `Config/Tutorial` steps.
`ProgressionService` only ever accepts step `tutorialStep + 1` and freezes at
`tutorialCompleted`, which is what makes it once-per-player as the report assumes.

**Primary** (`LogFunnelStepEvent`, funnel `core_loop`) — declared in
`Config.primaryFunnel`. An event listed there advances the funnel automatically,
so **no service contains funnel code**:

| Step | Event |
| ---: | --- |
| 1 | `session_started` |
| 2 | `first_furniture_placed` |
| 3 | `first_recipe_started` |
| 4 | `first_customer_served` |
| 5 | `first_item_purchased` |
| 6 | `first_cafe_visit` |

Every step is a `TrackOnce` event, so no step can fire twice and inflate its own
conversion. The funnel session id is per **session**, not per player: a funnel
spanning days would report a rate no single session ever achieved.

## Economy events

`LogEconomyEvent` is emitted from inside `EconomyService.AddCoins` /
`TrySpendCoins` — the only two places `data.coins` changes. So the ending balance
is right by construction and no future coin path can forget to report itself.

Call sites pass an optional `sku` naming the flow (`"session_gift"`,
`"shop_furniture"`, …); `Config.economy.transactionType` maps it to a
`Enum.AnalyticsEconomyTransactionType` name. An unnamed flow still works and
reports as `unspecified`. `AddCoins` reports the **boosted** amount, because that
is what actually entered the balance.

There is deliberately **no IAP row**: no Robux product grants coins today. Add
one with the code, never ahead of it.

## Metrics to watch

Tutorial completion · first-session duration · drop-off step · first-customer
completion · furniture-placement rate · neighbour-visit rate · D1/D7 retention ·
avg session length · coin sources vs sinks · payer conversion.

## Conventions

- `snake_case`, stable once shipped.
- Params small and typed (recipe id, coins, item id) — no PII, no free text.
- `first_*` = once per session; use `TrackOnce`.
- Treat early target numbers as hypotheses; compare to Creator Dashboard benchmarks.

## References

- <https://create.roblox.com/docs/production/analytics>
- <https://create.roblox.com/docs/production/analytics/funnel-events>
