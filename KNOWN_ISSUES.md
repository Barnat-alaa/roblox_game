# Known issues

_Rewritten 2026-08-06. The previous version described the 2026-07-19 build and
had been overtaken by roughly forty merges — it claimed there were no walking
customers, which shipped long ago. Treat `CHANGELOG.md` as the running record;
this file is only the list of things that are WRONG right now._

---

## Blocking a public launch

### Persistence has never been verified on the published place
Every test runs in Studio, which prints `DataStore unavailable — running
IN-MEMORY`. The profile shape changed substantially on 2026-08-06 (default
production plan, café name, seating). **Publish → play → leave → rejoin** before
anything else. If saves are broken, nothing else matters.

### No purchase has completed end to end
`ProcessReceipt` is idempotent by construction and the coin paths are verified,
but no real Robux purchase has ever run. A broken grant path takes real money and
**fails silently** — which is why it is the top monetisation risk.

### MaxPlayers on the live place
`Players.MaxPlayers` is pinned to 10 in `default.project.json` (matching
`World.plotCount`), but the Creator Dashboard value is authoritative for a live
server and was last seen at 30. Every player above 10 joins with **no café**.

---

## Unmeasured risk

### ~90 concurrent NPCs on a full server
Visits now last ~150 seconds so the café looks busy (`ECONOMY_ANALYSIS` §9). That
raises peak concurrent customers to roughly 90 across ten cafés. **No
MicroProfiler pass has been done on a low-end phone.** This is the one real cost
of the busy-café change.

### Two-player mischief has never been exercised
Every steal/lure guardrail is verified in code and by arithmetic, and the guard
chain was reached live with the self-target block lifted. What is untested is a
genuinely different player: the Studio MCP cannot attach to the second client a
multi-client test spawns.

---

## Functional gaps

### No garden items
The player owns land behind the café and there is **not one placeable outdoor
item**. Buying an expansion gives space with nothing to put in it. Candidates are
listed in `docs/ASSET_SHOPPING_LIST.md`.

### No versioned rollback tooling
Session locking landed 2026-08-09, so two servers can no longer write one save.
What ProfileStore would still add on top is **versioned rollback**: if a save is
corrupted by a bug rather than by a race, there is no way to restore an earlier
version of it. Materially lower risk than the race was, and not a launch blocker.

---

## Cosmetic / small

- **The HUD renders behind the intro card.** The overlay sits at `DisplayOrder`
  200 so the tint dims it, but hiding those ScreenGuis outright never took
  effect. ⚠️ Any fix must not break icon loading — the intro DISABLES the `HUD`
  ScreenGui, and an unrendered `ImageLabel` never fetches its texture (that was
  the four-attempt icon bug, `SESSION_HANDOFF` §4).
- **"Name your café" renders dead-centre** because it is a world
  `ProximityPrompt`. Needs a custom prompt style.
- **Level artwork missing** — that stat pill renders from the `"L"` glyph.
  `tests/Graphics.spec` excludes it by name; put it back when art exists.
- **Offline settlement still models producers spending shift capacity**, a rule
  the online game no longer uses (`ECONOMY_ANALYSIS` §2.3).
- **Six items are non-rotatable** by config (`plant_small`, `rug_round`,
  `table_round`, `lamp_floor`, `coat_rack`, `ceiling_lamp`). Deliberate, but the
  UI gives no reason why when a rotation is refused.
- **Serve-distance check is plot-radius, not counter-point.**
- **`RequestProfile` RemoteFunction has no rate limit.**
- **Old `preparationTime` / `baseQuality` recipe fields are unused** — prune or use.

---

## Resolved on 2026-08-09 (kept so they are not re-reported)

- No cross-server session locking. One server now owns a save at a time, and the
  loser of a race **refuses to write** — verified live against an injected
  in-memory DataStore: claim, wait, bounded steal, release on leave, and a
  mid-session steal that left the write refused and the session permanently
  save-blocked. The two-server race itself stays owner-verified.
- Analytics reaching nobody. `AnalyticsService` now forwards to Roblox's
  `AnalyticsService` — custom events, both funnels, and economy events — while
  still logging to Output. Studio deliberately does not report, so playtests
  cannot pollute the live funnel. Verified live in Studio with the guard flipped
  in memory: every call accepted, **zero API warnings**.

## Resolved on 2026-08-06 (kept so they are not re-reported)

- HUD icons rendering as text letters — an `ImageLabel` only loads while
  rendered; the fallback was hiding it. Fixed in #107.
- Furniture larger than the customers using it — a global `displayScale` was
  doing the sizing. Every piece now carries its real dimension. Fixed in #108.
- The café being visibly empty at every level. Fixed in #99/#100/#103.
- Furniture placeable half-outside the café walls. Fixed in #95.
- Table-and-chairs sets seating only one diner. Fixed in #94.
- Customers sitting down and leaving without ordering. Fixed in #96.
