# Session handoff — Social Café City — 2026-08-09

_Authoritative pick-up doc. Read this top to bottom, then the docs it points to._

---

## 0. You are

Lead developer of **Social Café City**, a social café-management sim at
`C:\Users\barna\Desktop\roblox` (git, `main`, CI-green). Strict-Luau / Rojo /
Rokit / Wally, **server-authoritative**, **data-driven** (all tuning in
`src/shared/Config`). Published privately as DEV place `85898641225605`,
universe `10501568035`. You drive Roblox Studio through the **Studio MCP**.

**Suite: 165 passed, 0 failed.** Keep it there.

## 1. Read first, in this order

1. **`HANDOFF.md` §1** — the ethics rails. ABSOLUTE: server-authoritative, no
   loot boxes, no pay-to-win (every Robux SKU also coin-earnable), no fake
   urgency. ⚠️ The no-free-text-chat rail was **amended 2026-08-06 by owner
   decision** — Roblox chat stays ON (`Config/Comms.hideRobloxChat = false`).
2. **`docs/ECONOMY_ANALYSIS.md`** — the economy model. §8 fix list is **fully
   closed**; §9 is the occupancy study, §10 the production + neighbour study.
3. **`CHANGELOG.md` `[Unreleased]`** — every change with its verification notes.
4. `docs/GAMEPLAY_DIRECTION.md`, `docs/CORE_LOOP_SPEC.md`, `docs/MONETISATION.md`.

## 2. 📸 THE OWNER TESTS FROM THEIR PHONE — SCREENSHOTS ARE EVIDENCE

Layout and feel work is driven by photos of their phone. **Read the shot for
what IS working, not only what isn't.** The HUD-icon bug took four attempts and
was finally solved by noticing that the ROAD was rendering in the same frame as
the broken icons — which ruled out half the hypotheses instantly.

---

## 3. WHAT THE OWNER MUST DO TO GO LIVE

In order. Most are dashboard clicks; the whole list is well under an hour.

1. **Publish.** 24 PRs (2026-08-06 #87–#108, 2026-08-09 #110–#111) are NOT on
   the live place. Open
   `SocialCafe.rbxlx` → Alt+P → *Mettre à jour l'expérience existante* → Social
   Cafe DEV. **Everything below assumes this is done first** — several "still
   broken" reports this session were the live place simply being stale.
2. **Verify saves on the published place.** Profile shape changed a lot today
   (default production plan, café name, seating). Join → build → leave → rejoin.
3. **MaxPlayers → 10** on the dashboard. Pinned in the place file (PR #92) but
   the live config is authoritative.
4. **Buy one real product** end-to-end. Never done. A broken grant takes real
   money and fails silently.
5. **Content maturity questionnaire** — answers in `docs/RELEASE_ASSETS.md`.
6. **Icon + thumbnail** upload.
7. **Flip to Public.**

Then, soon after: two-player test of steal/lure, 20 minutes on a real phone, and
a **MicroProfiler pass** — peak concurrent NPCs is now ~90 on a full server.

### Owner actions that unblock code

- **Create two Developer Products** and paste the ids over `PENDING` in
  `Config/Products.timeProducts`: **Double Shift — 1 Hour** (79 R$) and
  **Instant Expansion** (199 R$). Economy #11 is built, tested and DORMANT; the
  ids are the only missing piece. Until then both SKUs are hidden and no receipt
  can match them, so shipping as-is is safe.
- **Rename** `3612636928` → "Stock Pack +12", `3612637043` → "Stock Pack +24".
- **Upload Level artwork** — the only HUD icon with no image.

---

## 4. WHAT SHIPPED 2026-08-09 (PRs #110–#111)

Launch-robustness sweep — both items were on the `KNOWN_ISSUES` blocking list.

| Area | Change |
| --- | --- |
| **Analytics** | Custom events, both funnels and economy events now forward to Roblox. Studio deliberately does NOT report, so playtests cannot pollute the live funnel (#110) |
| **Persistence** | Cross-server session locking: one server owns a save at a time, and the loser of a race refuses to write (#111) |
| **Decision** | §7 settled by the owner as **(b) rush hours**; (a) is closed |

Two findings from that sweep:

1. **Roblox's `AnalyticsService` never throws — it only warns.** A malformed call
   is accepted, warned about at most, then discarded, which looks exactly like a
   funnel nobody entered. It takes exactly THREE custom fields and only under
   `Enum.AnalyticsCustomFieldKeys` names; arbitrary keys do not warn in Studio and
   simply never appear. And `LogEconomyEvent` arg #2 wants an EnumItem while arg
   #6 wants a string. Measure that API before writing against it.
2. **A test double can lie.** The in-memory DataStore built to exercise the lock
   path shared table references with the live profile, so stored coins moved with
   no write at all and a REFUSED save looked applied. A real DataStore serialises.
   Deep-copy on both read and write, and always run a CONTROL — otherwise
   "refused" and "nothing happened" are the same observation.

## 4a. WHAT SHIPPED 2026-08-06 (PRs #87–#108)

| Area | Change |
| --- | --- |
| **Economy #11** | Double Shift + Instant Expansion, built and dormant behind `PENDING` ids (#87) |
| **Seating** | Offline settlement now respects chairs; "nobody can sit down" nudge (#89) |
| **Owner requests** | Chat stays ON via `Config/Comms`; café remembers its name; PUT AWAY returns furniture to inventory (#91) |
| **World** | MaxPlayers pinned to 10 (#92); straight road end to end (#93) |
| **Furniture** | 12 new pieces incl. table-and-chairs SETS that really seat 2 and 4 (#94); pieces can no longer be placed half-outside the walls, and the build ghost tells the truth (#95) |
| **HUD** | Pantry shrunk off the joystick; hide-tab moved off the panel close buttons (#96) |
| **Loading** | Intro card holds until the street has actually streamed in (#98) |
| **Customers** | 150s visits so the café is busy at every level; tutorial step 2 is "serve your first customer" (#99) |
| **Economy** | Starter kitchen can feed a room (#100); production times on a coins-per-work-minute curve (#101); default plan derived from the budget (#103) |
| **Social** | Steal/lure caps now scale with the victim's own trade (#104) |
| **Icons** | HUD icons fixed — the real cause was never the assets (#105–#107) |
| **Scale** | Every piece of furniture sized against a person (#108) |

### The four findings worth remembering

1. **HUD icons (four attempts).** A Roblox `ImageLabel` only fetches its texture
   **while it is rendered**. `Visible = false`, or living inside a disabled
   `ScreenGui`, means it is never requested. `IntroController` disables the whole
   `HUD` ScreenGui during the welcome card — so icons could not load, the grace
   timer drained, the fallback then set `Visible = false`, and the letters became
   **permanent by construction**. Fix: the glyph draws OVER a still-visible
   image, and the grace clock only ticks while the icon is renderable.
2. **The café was empty at every level.** Room fullness is
   `arrivals × visit-length` and only the first had ever been tuned. A 30-second
   visit meant 0.5 people at L1 and 1.2 at L10 — and one chair served the whole
   game. Now a ~150s visit: 2.2 → 6.0 people, chairs scale 2 → 6.
3. **Config can go stale silently.** The default production plan was still sized
   for a 15-minute Barista after the budget went to 40, so a new café planned 35%
   of its budget and demand was throttled to one customer every 3.5 minutes. It
   is now DERIVED from `Kitchen.workMinutesBase`. Look for this pattern.
4. **A global multiplier cannot size furniture.** `displayScale` nudged
   1.5 → 1.8 → 2.2 produced a painting 305% of a person and chairs taller than
   customers. It is now **1.0** and every height is a real dimension in studs
   (1 m ≈ 3.37 studs; a player is 5.90). **Do not reintroduce a global scale.**

---

## 5. TESTING SKILLS — read this before touching Studio

Every item cost a round to learn.

### 5.1 The relaunch cycle

`Stop-Process` the Studio holding the file, `Start-Sleep 6`, `rojo build`, launch
the exe with the absolute path, `Start-Sleep 55`, then `list_roblox_studios` +
**`set_active_studio`** (always set it explicitly — a second Studio window is
common). **Never `rojo build` a `.rbxlx` while Studio holds it open.** Studio
sometimes opens on its start page; relaunch if the window title has no filename.

**If the MCP has no studios listed:** kill every `StudioMCP.exe` (orphans from a
previous session block a clean handshake), make sure Studio has a PLACE OPEN, and
restart Claude Code. Restarting Claude Code alone does not fix it.

**Verified 2026-08-09:** with Studio not running at all, killing the orphan
`StudioMCP.exe` processes, deleting the stale `*.rbxlx.lock` files (they are
gitignored build artifacts — check `git status` says so) and launching Studio
fresh restored the bridge **without** restarting Claude Code.

**Prefer a SECOND WINDOW to a relaunch.** `CloseMainWindow()` is simply declined —
Studio stays up — so "close gracefully" in practice means `Stop-Process -Force`,
which is what makes the next launch offer its recovery page. When the next place
to open is a *different* file (e.g. `SocialCafe.tests.rbxlx` while
`SocialCafe.rbxlx` is open), just launch it alongside and `set_active_studio` to
the new id. Two windows are supported and cost nothing; a forced relaunch costs a
round when the recovery page eats it.

When you DO have to force-kill: the `.rbxlx` files are build artifacts, so losing
unsaved in-memory Source patches (§5.5) is the desired outcome, not a loss.

### 5.2 `execute_luau` runs in an ISOLATED VM

You **cannot** `require` the running game's service singletons. You **can**:

- require anything under `ReplicatedStorage.Shared`;
- drive the game through remotes (`RequestProfile:InvokeServer()`, `PlaceFurniture:FireServer{...}`);
- read the DataModel directly;
- fire server→client remotes from `datamodel_type: "Server"` to test a client
  reaction without reproducing its trigger.

You **cannot** drive the running UI by requiring its controller — `require`
builds a SECOND instance with an empty action registry, so `openAction` leaves
the real panel shut and you measure an empty panel and believe it. Use
`user_keyboard_input` on the HUD hotkeys (Build 1 … Shop 5) or
`user_mouse_input` with an `instance_path`. `VirtualInputManager` is blocked.

**Instance paths use the real player name** (`game.Players.aloulouba1...`).

### 5.3 Running the test suite

```lua
local TestEZ = require(game.ReplicatedStorage.DevPackages.TestEZ)
local r = TestEZ.TestBootstrap:run({ game.ReplicatedStorage.Tests }, TestEZ.Reporters.TextReporterQuiet)
return string.format("%d passed, %d failed", r.successCount, r.failureCount)
```

Current state: **165 passed, 0 failed.**

### 5.4 MEASURING — the part that matters

- **`Model:GetBoundingBox()` returns PIVOT-oriented extents.** It cannot see a
  model rotated inside its own pivot. Project the 8 corners of every part into
  world axes instead. The same applies to naive `Position.Y ± Size.Y/2`, which
  under-reports rotated parts.
- **An ImageLabel only loads while RENDERED.** Testing image loading with a
  hidden label, a 1×1 label, or one parented to a Folder gives a false negative.
  This produced a completely wrong conclusion ("Studio can't load any image")
  that sent two fixes down the wrong path.
- **MCP calls time out around 60s.** For longer observations, park a watcher with
  `task.spawn` that writes its result to `workspace:SetAttribute(...)`, then poll
  the attribute in short calls.
- **Clean the plot between placement tests.** Leftover furniture from an earlier
  probe produced `overlap` rejections that looked like bounds failures.
- **Check the rejection REASON, not just the outcome.** Several "FAIL"s this
  session were `not_owned` or `insufficient_coins` — the test's fault, not the
  code's.

### 5.5 Testing something the default profile cannot reach

Patch Studio's **in-memory** DataModel only — `ModuleScript.Source` in Edit mode.
Used this session to seed coins/level, seed a café name, flood the spawn rate,
and lift the mischief self-target guards to test them solo.

- **Never on disk.** Verify with `git status` afterwards.
- Revert by closing Studio **without saving** — the `.rbxlx` is a build artifact.
- Use plain `string.find(s, needle, 1, true)` + `string.sub`. `gsub` treats the
  needle as a **pattern** and has silently failed here.
- **Assert the splice took.** A silent no-op replace has shipped a broken config.

### 5.6 Testing the DataStore path at all

The local `.rbxlx` is **PlaceId 0**, so `DataService` logs "DataStore unavailable —
running IN-MEMORY" and `store` is `nil`. Every persistence code path — loading,
migration, session locking — is therefore **skipped entirely** in a normal Studio
playtest. A green playtest says nothing about any of it.

The way through is §5.5: patch the module Source **in memory** to inject a fake
store. Anchor on `return DataStoreService:GetDataStore(STORE_NAME)` and return a
table with `GetAsync` / `UpdateAsync` over a Lua table. That makes the real load,
claim, heartbeat, refuse and release paths run for real.

Two things this cost a round to learn:

- **Deep-copy on read AND write, or the double lies.** A real DataStore
  serialises; a naive mock hands the caller the same table it stores. The live
  profile and the "stored" record then become the same object, so stored values
  move with no write at all — which made a correctly REFUSED save look applied.
- **Always run a control.** With no baseline, "the write was refused" and "no
  write happened yet" produce identical output. Prove a normal write lands first
  (the lock heartbeat advancing is a cleaner signal than any game value), then
  change one thing.
- Read results **before** stopping Play: attributes used as the observation
  channel live on the Play DataModel and vanish with it. Kicking the last player
  ends the session too.

### 5.7 Traps that have bitten more than once

- **Lua locals must be defined ABOVE their callers.** Run `selene` after moving
  any function.
- **CHECK CI BEFORE MERGING.** `gh pr checks <branch>` must say **pass**.
- **`rojo build` is NOT a syntax check.** It succeeded on a Luau file with a
  parse error this session; only `stylua`/`selene` caught it.
- **A Roblox part is capped at 2048 studs per axis and clamps SILENTLY.**
- **`math.clamp` errors when max < min.** Guard any clamp fed by layout.
- **`AbsolutePosition` is offset by the GUI inset** for `DeviceSafeInsets`.
- **The Roblox UI font has no glyph** for 🪙 🫳 🏆 🥇🥈🥉 — they render as tofu.
- **Scripted edits to config tables:** a naive `s.index("}")` cut inside a type
  annotation and corrupted `Recipes.luau`. Anchor on unique text.

### 5.8 Gates (identical to CI)

`stylua --check .` + `selene .` (**unpiped**) + `rojo build` of **both**
`default.project.json` and `test.project.json`. Branch off `main`, one
deliverable per PR, co-author to `Claude <noreply@anthropic.com>`.
**Never merge unverified core-loop code.**

---

## 6. KNOWN-OPEN, in priority order

1. **Garden items (B5).** The player owns land behind the café and there are
   **zero** placeable outdoor items. Biggest content gap. `docs/ASSET_SHOPPING_LIST.md`
   lists candidates (flowers, hedges, bench, fountain, arch, lanterns).
2. **Rush hours.** Design **settled 2026-08-09** (§7) and not built. The honest
   way to make chairs matter repeatedly without raising the arrival cap.
3. **HUD shows behind the intro card.** Cosmetic. Note that the intro DISABLES
   those ScreenGuis (§4 finding 1), so any fix must not break icon loading.
4. **Offline settlement still models producers spending shift capacity** — a rule
   the online game abandoned (`ECONOMY_ANALYSIS` §2.3).
5. **M3** — the "Name your café" prompt is a world `ProximityPrompt`, so Roblox
   renders it dead-centre. Needs a custom prompt style.
6. **Versioned rollback.** Session locking (#111) closed the two-servers race;
   what remains is that a save corrupted by a BUG cannot be restored to an
   earlier version. Lower risk than the race was, and not a launch blocker.

**Closed 2026-08-09:** analytics reaching nobody (#110) and no cross-server
session locking (#111). Both were on the `KNOWN_ISSUES` blocking list. Neither is
fully proven until the place is published — see §3.

---

## 7. THE DESIGN DECISION — SETTLED 2026-08-09

**"More customers than chairs."** Chairs do not raise the arrival cap, because
arrivals are capped at what the kitchen can serve — and lifting that is exactly
what economy fix #4 removed (it cut angry walkouts 2,201 → 752 over 60h). Two
options were put to the owner:

- **(a)** chairs raise the cap — the requested loop, at the cost of customers you
  cannot feed walking out angry;
- **(b)** rush hours — repeated moments where seats bind, without permanent
  failure.

**The owner chose (b), rush hours.** ✅ So **(a) is closed — do not implement it**,
and the arrival cap stays where fix #4 put it.

Rush hours are **not built yet**; §6 item 2 is now an ordinary backlog feature
with its design settled. The shape agreed: bounded windows (~5 min, roughly every
20 min) where demand and payouts both ×2, so seats bind repeatedly without a
permanent failure state. `ECONOMY_ANALYSIS` §7 item 1 has the original sketch.

---

## 8. Exact command to continue

Open Claude Code in `C:\Users\barna\Desktop\roblox` and say `continue`, or paste
the handoff prompt the owner holds. **If the request is about layout, ask for the
screenshot first.**
