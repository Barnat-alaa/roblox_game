--!strict
-- What reaches the Roblox Creator Dashboard, and in what shape.
--
-- `AnalyticsService` in this repo is a SINK: ~30 call sites across the services
-- already call `Track` / `TrackOnce` with a free-form params table. This file is
-- the translation layer between that and Roblox's four analytics APIs, so the
-- call sites never have to know about Roblox's constraints.
--
-- The constraints are real and were MEASURED against the live API in Studio
-- (2026-08-09), because none of them throw — a malformed call warns to Output
-- and is silently dropped, which is the worst possible failure mode for
-- telemetry you only look at weeks later:
--
--   • `LogCustomEvent` accepts exactly THREE custom fields, and their keys must
--     be the names in `Enum.AnalyticsCustomFieldKeys` (CustomField01/02/03).
--     Arbitrary keys do not warn in Studio — they simply never appear on the
--     dashboard. Hence `fieldOrder` below.
--   • `LogEconomyEvent` arg #2 (flow type) wants an **EnumItem**, but arg #6
--     (transaction type) wants a **string**. Passing the EnumItem there warns
--     "argument #6 expects a string, but EnumItem was passed" and drops the
--     event. Asymmetric, and exactly the kind of thing that ships broken.
--
-- ⚠️ Event names are a schema. Once a name has shipped, changing it splits the
-- metric in two on the dashboard with no warning. Add new names; do not rename.

local Analytics = {
	-- Master switch. Output logging is unaffected by this — it is purely whether
	-- anything is forwarded to Roblox.
	enabled = true,

	-- Studio playtests must NOT pollute production funnels. This mirrors the same
	-- discipline `DataService.environmentPrefix` applies to DataStores: a Studio
	-- session on the PUBLISHED place would otherwise file dev noise into the very
	-- funnel we are trying to read. Flip to true only to debug the wiring itself.
	logInStudio = false,

	-- Longest custom-field value forwarded. Long values are truncated rather than
	-- dropped, so a stray café name can never silently void an event.
	maxFieldLength = 64,

	-- Which params land in CustomField01/02/03, in order, per event. Anything not
	-- listed falls back to alphabetical order over the params table — deterministic,
	-- but only stable while the call site passes the same keys every time.
	--
	-- Declare an event here when it matters which field is which on the dashboard,
	-- or when a call site passes more than three params.
	fieldOrder = {
		customer_served = { "recipe", "coins", "tip" },
		stock_consumed = { "recipe", "paid" },
		batch_started = { "recipe", "cost" },
		batch_collected = { "recipe", "quantity" },
		production_started = { "recipe", "quantity" },
		recipe_unlocked = { "recipe" },
		manual_cook = { "success" },
		tutorial_step_completed = { "id", "step" },
		daily_goal_completed = { "goal" },
		session_reward = { "kind", "amount", "reason" },
		furniture_placed = { "item" },
		item_purchased = { "item", "price" },
		surface_painted = { "surface", "style" },
		facade_changed = { "part", "style" },
		cafe_visit = { "plotIndex" },
		mischief_lure = { "method" },
		smell_bomb_used = { "fled" },
		vip_incoming = { "score" },
	},

	-- Events whose numeric `value` argument is worth charting on its own. The
	-- dashboard aggregates this (sum/average), which the string custom fields
	-- cannot do.
	valueKey = {
		customer_served = "coins",
		stock_consumed = "paid",
		batch_started = "cost",
		batch_collected = "quantity",
		production_started = "quantity",
		session_reward = "amount",
		item_purchased = "price",
		tutorial_step_completed = "step",
		vip_incoming = "score",
	},

	-- ————— Onboarding funnel (Roblox's built-in new-player funnel) —————
	--
	-- Step 1 is joining; steps 2..6 are the five tutorial steps in
	-- `Config/Tutorial`. `ProgressionService` already refuses any index that is
	-- not exactly `tutorialStep + 1` and freezes once `tutorialCompleted`, so
	-- each step is logged at most once per player without extra bookkeeping —
	-- which is what the onboarding funnel assumes.
	onboarding = {
		enabled = true,
		joinStepName = "join",
		-- Tutorial step N reports as onboarding step N + 1.
		tutorialStepOffset = 1,
	},

	-- ————— Primary funnel (docs/ANALYTICS_EVENTS.md) —————
	--
	-- Declarative: when an event named in `steps` is tracked, the matching funnel
	-- step fires too. That keeps the funnel out of the call sites entirely — no
	-- service needs to know it is part of a funnel, and re-ordering the funnel is
	-- a change to this table alone.
	--
	-- Every step here is a `first_*` (TrackOnce) event, so a step cannot fire
	-- twice in a session and inflate its own conversion rate.
	primaryFunnel = {
		enabled = true,
		name = "core_loop",
		steps = {
			{ event = "session_started", name = "join" },
			{ event = "first_furniture_placed", name = "place_furniture" },
			{ event = "first_recipe_started", name = "prepare_food" },
			{ event = "first_customer_served", name = "serve_customer" },
			{ event = "first_item_purchased", name = "buy_decoration" },
			{ event = "first_cafe_visit", name = "visit_neighbour" },
		},
	},

	-- ————— Economy events —————
	--
	-- `LogEconomyEvent` is the one API that needs a running balance, which is why
	-- it is emitted from inside `EconomyService.AddCoins` / `TrySpendCoins`
	-- rather than from the ~28 call sites: those two functions are the only
	-- places `data.coins` actually changes, so the ending balance is correct by
	-- construction and no future coin path can forget to report itself.
	economy = {
		enabled = true,
		currencyName = "Coins",
		-- Fallback sku when a call site has not named its flow. Deliberately ugly
		-- so it stands out on the dashboard as "someone forgot".
		unknownSku = "unspecified",
		-- Sku → transaction type. Must be a NAME from
		-- Enum.AnalyticsEconomyTransactionType (IAP, Shop, Gameplay,
		-- ContextualPurchase, TimedReward, Onboarding) — see the header note.
		--
		-- Every sku listed is one a call site actually passes. There is deliberately
		-- no `IAP` row: no Robux product grants coins today (they grant stock,
		-- boosts or staff directly), and a speculative entry here would be the same
		-- silently-stale config that sized the default production plan wrong for a
		-- month — see SESSION_HANDOFF §4 finding 3. Add the row WITH the code.
		transactionType = {
			-- Sinks the player chose to spend on.
			shop_furniture = "Shop",
			shop_ingredient = "Shop",
			shop_stock_pack = "Shop",
			shop_surface = "Shop",
			shop_facade = "Shop",
			shop_expansion = "Shop",
			staff_hire = "Shop",
			staff_upgrade = "Shop",
			smell_bomb = "Shop",
			production_plan = "Shop",
			kitchen_ingredients = "Shop",
			kitchen_batch = "Shop",
			-- Sources the game hands out on a timer or a goal.
			session_gift = "TimedReward",
			daily_goal = "TimedReward",
			daily_goal_all = "TimedReward",
			goal_trophy = "TimedReward",
			gift_box = "TimedReward",
			tutorial_reward = "Onboarding",
		},
		-- Everything else — serving customers, tips, combos, offline earnings,
		-- neighbour work, refunds — is the café simply running.
		defaultTransactionType = "Gameplay",
	},
}

return Analytics
