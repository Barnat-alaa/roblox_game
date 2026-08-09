--!strict
local Types = require(script.Parent.Parent.Types)

-- The café menu. Expand toward ~20 during month one (see ROADMAP.md).
-- ingredientCost must stay below basePrice so every serve is profitable.
--
-- `ingredients` (ingredient id → units) is the real pantry draw for the
-- ingredient system (docs/GAMEPLAY_DIRECTION.md §2), data-driven off
-- Config/Ingredients. AMOUNTS ARE PER SERVING: the auto-production plan
-- (ProductionService.startPlanJob) draws one table per single serving it makes,
-- and each serving sells for floor(basePrice * Kitchen.servingPayoutFraction).
-- So the real per-serving margin is that revenue minus the market value of this
-- table — kept healthy by the balance pass (docs/CORE_LOOP_SPEC.md §1) and
-- guarded by tests/Recipes.spec. `ingredientCost` mirrors that per-serving
-- market value (used by the emergency serve + forecasts).
-- EXCEPTION: slow_roast is an 8h appointment cooked as ONE batch (no
-- productionMinutes, never in the plan), so its table is per-batch.
local Recipes: { [string]: Types.RecipeDefinition } = {
	espresso = {
		id = "espresso",
		displayName = "Espresso",
		category = "Coffee",
		ingredientCost = 3,
		ingredients = { coffee_beans = 1, sugar = 1 },
		-- 12 → 14 on 2026-08-09. Espresso netted **1 coin a serving** in the case
		-- that actually happens: the waiter serves it, so the payout is
		-- floor(floor(12 × 0.5) × 0.8) = 4 against 3 coins of ingredients. A
		-- level-1 café produced 40/hour and, after spoilage, LOST money on coffee —
		-- which is why its whole income was 10 coins/hour and session gifts
		-- dwarfed it (docs/ECONOMY_STUDY_2026-08-09.md §7).
		--
		-- The double floor() punishes cheap dishes hardest: espresso lost 33% of
		-- its payout to the staff multiplier and rounding, where quiche loses 21%.
		-- At 14 the payout becomes 5, so the margin doubles to 2 and net rises from
		-- 1.00 to 2.00 coins per work-minute — still the LOWEST in the game, so the
		-- ladder is intact (cappuccino at level 2 is 2.14).
		basePrice = 14,
		preparationTime = 3,
		applianceId = "coffee_machine",
		requiredLevel = 1,
		requiredReputation = 0,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 60,
		servings = 3,
		productionTime = 60,
		productionYield = 3,
		-- 240 → 420 (2026-08-09), matching tea, the other level-1 recipe.
		--
		-- MEASURED, twice: espresso was the ONLY dish that ever spoiled, and at 240s
		-- it had the shortest shelf life in the whole catalogue — while being the
		-- recipe a level-1 café produces ~30/hour of. The newest player, with the
		-- fewest seats and the slowest service, was handed the fastest-rotting item.
		-- ECONOMY_ANALYSIS §10.1 assumed "spoilage never binds while the café is
		-- selling"; a live café with two chairs disproved that — half of production
		-- rotted. 420s is still joint-shortest in the game, so coffee still goes
		-- stale; it just survives a normal lull.
		spoilTime = 420,
		serveTime = 24,
		staffRole = "Barista",
	},
	cappuccino = {
		id = "cappuccino",
		displayName = "Cappuccino",
		category = "Coffee",
		ingredientCost = 5,
		ingredients = { coffee_beans = 1, milk = 1, sugar = 1 },
		basePrice = 20,
		preparationTime = 5,
		applianceId = "coffee_machine",
		requiredLevel = 2,
		requiredReputation = 30,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 90,
		servings = 4,
		productionTime = 90,
		productionYield = 4,
		spoilTime = 300,
		serveTime = 25,
		staffRole = "Barista",
	},
	tea = {
		id = "tea",
		displayName = "House Tea",
		category = "Tea",
		ingredientCost = 3,
		ingredients = { tea_leaves = 1, sugar = 1 },
		basePrice = 15,
		preparationTime = 4,
		applianceId = "coffee_machine",
		requiredLevel = 1,
		requiredReputation = 0,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 70,
		servings = 3,
		productionTime = 70,
		productionYield = 3,
		spoilTime = 420,
		serveTime = 24,
		staffRole = "Barista",
	},
	croissant = {
		id = "croissant",
		displayName = "Croissant",
		category = "Pastry",
		ingredientCost = 7,
		ingredients = { flour = 1, butter = 1, eggs = 1 },
		basePrice = 30,
		preparationTime = 8,
		applianceId = "oven",
		requiredLevel = 3,
		requiredReputation = 80,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 120,
		servings = 5,
		productionTime = 120,
		productionYield = 5,
		spoilTime = 720,
		serveTime = 24,
		staffRole = "Cook",
	},
	sandwich = {
		id = "sandwich",
		displayName = "Café Sandwich",
		category = "Sandwich",
		ingredientCost = 8,
		ingredients = { bread = 1, cheese = 1, tomato = 1, ham = 1 },
		basePrice = 30,
		preparationTime = 7,
		applianceId = "prep_station",
		requiredLevel = 2,
		requiredReputation = 40,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 100,
		servings = 4,
		productionTime = 100,
		productionYield = 4,
		spoilTime = 480,
		serveTime = 26,
		staffRole = "Cook",
	},

	-- ————— Phase 3 expansion: the unlock ladder to Lv 9 —————
	latte = {
		id = "latte",
		displayName = "Silky Latte",
		category = "Coffee",
		ingredientCost = 7,
		ingredients = { coffee_beans = 1, milk = 2, sugar = 1 },
		basePrice = 32,
		preparationTime = 5,
		applianceId = "coffee_machine",
		requiredLevel = 4,
		requiredReputation = 120,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 100,
		servings = 4,
		productionTime = 100,
		productionYield = 4,
		spoilTime = 300,
		serveTime = 25,
		staffRole = "Barista",
	},
	muffin = {
		id = "muffin",
		displayName = "Berry Muffin",
		category = "Pastry",
		ingredientCost = 7,
		ingredients = { flour = 1, eggs = 1, berries = 1 },
		basePrice = 37,
		preparationTime = 6,
		applianceId = "oven",
		requiredLevel = 4,
		requiredReputation = 140,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 150,
		servings = 6,
		productionTime = 150,
		productionYield = 6,
		spoilTime = 900,
		serveTime = 24,
		staffRole = "Cook",
	},
	iced_tea = {
		id = "iced_tea",
		displayName = "Garden Iced Tea",
		category = "Tea",
		ingredientCost = 5,
		ingredients = { tea_leaves = 1, lemon = 1 },
		basePrice = 26,
		preparationTime = 4,
		applianceId = "coffee_machine",
		requiredLevel = 5,
		requiredReputation = 180,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 90,
		servings = 4,
		productionTime = 90,
		productionYield = 4,
		spoilTime = 480,
		serveTime = 24,
		staffRole = "Barista",
	},
	fruit_salad = {
		id = "fruit_salad",
		displayName = "Sunrise Fruit Bowl",
		category = "Sandwich",
		ingredientCost = 8,
		ingredients = { berries = 1, lemon = 1, tomato = 1 },
		basePrice = 32,
		preparationTime = 6,
		applianceId = "prep_station",
		requiredLevel = 5,
		requiredReputation = 220,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 90,
		servings = 4,
		productionTime = 90,
		productionYield = 4,
		spoilTime = 420,
		serveTime = 25,
		staffRole = "Cook",
	},
	mocha = {
		id = "mocha",
		displayName = "Velvet Mocha",
		category = "Coffee",
		ingredientCost = 9,
		ingredients = { coffee_beans = 1, milk = 1, chocolate = 1, sugar = 1 },
		basePrice = 43,
		preparationTime = 6,
		applianceId = "coffee_machine",
		requiredLevel = 6,
		requiredReputation = 280,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 120,
		servings = 4,
		productionTime = 120,
		productionYield = 4,
		spoilTime = 360,
		serveTime = 26,
		staffRole = "Barista",
	},
	cinnamon_roll = {
		id = "cinnamon_roll",
		displayName = "Cinnamon Swirl",
		category = "Pastry",
		ingredientCost = 10,
		ingredients = { flour = 1, butter = 1, chocolate = 1, sugar = 1 },
		basePrice = 57,
		preparationTime = 8,
		applianceId = "oven",
		requiredLevel = 6,
		requiredReputation = 320,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 180,
		servings = 7,
		productionTime = 180,
		productionYield = 7,
		spoilTime = 720,
		serveTime = 25,
		staffRole = "Cook",
	},
	club_sandwich = {
		id = "club_sandwich",
		displayName = "Terrace Club",
		category = "Sandwich",
		ingredientCost = 12,
		ingredients = { bread = 2, cheese = 1, tomato = 1, ham = 2 },
		basePrice = 67,
		preparationTime = 8,
		applianceId = "prep_station",
		requiredLevel = 7,
		requiredReputation = 400,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 180,
		servings = 6,
		productionTime = 180,
		productionYield = 6,
		spoilTime = 480,
		serveTime = 28,
		staffRole = "Cook",
	},
	slow_roast = {
		id = "slow_roast",
		displayName = "Overnight Roast Blend",
		category = "Coffee",
		-- 30 → 18 on 2026-08-09. This was the ONLY recipe whose declared
		-- `ingredientCost` disagreed with its own `ingredients` table: 8 beans at 2
		-- plus 2 sugar at 1 is **18**, not 30. The other thirteen match exactly.
		--
		-- It survived because the margin spec skips any recipe without
		-- `productionMinutes`, and slow_roast deliberately has none — it is not an
		-- auto-plan dish at all but an 8-hour overnight MANUAL batch (`cookTime`
		-- 28800, 40 servings, "start it before bed"). `handleStartCook` needs only
		-- `cookTime` and the appliance, so it works; it is simply invisible to the
		-- plan, and therefore was invisible to the test that would have caught this.
		--
		-- Under `enforceIngredients` the pantry IS the cost, so this number never
		-- reached a player's coins — it only made the forecast lie by 67%.
		ingredientCost = 18,
		ingredients = { coffee_beans = 8, sugar = 2 },
		basePrice = 50,
		preparationTime = 10,
		applianceId = "coffee_machine",
		requiredLevel = 8,
		requiredReputation = 520,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 28800, -- 8 hours: start it before bed, collect with coffee
		servings = 40,
		productionTime = 28800,
		productionYield = 40,
		spoilTime = 1200,
		serveTime = 26,
		staffRole = "Barista",
	},
	quiche = {
		id = "quiche",
		displayName = "Morning Quiche",
		category = "Pastry",
		ingredientCost = 10,
		ingredients = { flour = 1, eggs = 2, cheese = 1, ham = 1 },
		basePrice = 96,
		preparationTime = 9,
		applianceId = "oven",
		requiredLevel = 9,
		requiredReputation = 650,
		baseQuality = 1,
		masteryThresholds = { 5, 15, 40, 100 },
		cookTime = 240,
		servings = 8,
		productionTime = 240,
		productionYield = 8,
		spoilTime = 600,
		serveTime = 28,
		staffRole = "Cook",
	},
}

-- Bubble icons: what a customer wants, what the kitchen finished preparing.
local ICONS: { [string]: string } = {
	espresso = "☕",
	cappuccino = "☕",
	latte = "☕",
	mocha = "☕",
	slow_roast = "☕",
	tea = "🍵",
	iced_tea = "🧋",
	croissant = "🥐",
	muffin = "🧁",
	cinnamon_roll = "🍩",
	sandwich = "🥪",
	club_sandwich = "🥪",
	fruit_salad = "🍉",
	quiche = "🥧",
}
for id, recipe in Recipes do
	recipe.icon = ICONS[id] or "🍽️"
end

-- Work-minutes one batch costs a staffer in the plan model (CORE_LOOP_SPEC §4b).
-- A recipe omitted here (slow_roast) is an appointment cook, run outside the
-- per-hour minute budget.
local PRODUCTION_MINUTES: { [string]: number } = {
	-- Retuned 2026-08-06 so COINS PER WORK-MINUTE rises smoothly with level:
	-- 3.0 at level 1 through to 9.0 at level 9. Work-minutes are the only truly
	-- scarce resource in the kitchen (CORE_LOOP_SPEC §4a), so this ratio — not
	-- the sticker price — is what decides whether unlocking a recipe was worth
	-- it. Before this pass Tea earned 2.67 against Espresso's 3.00 at the SAME
	-- level, so the first thing a player unlocked was a downgrade.
	--
	-- Higher recipes stay slower per serving on purpose: the ladder is a trade of
	-- VOLUME for VALUE, and a café that plans only Quiche should serve far fewer
	-- people for far more coins than one pouring Espresso.
	espresso = 1,
	tea = 1.3,
	cappuccino = 1.4,
	latte = 1.8,
	iced_tea = 1.4,
	mocha = 1.9,
	croissant = 1.9,
	muffin = 2.2,
	cinnamon_roll = 2.8,
	quiche = 4.2,
	sandwich = 1.9,
	fruit_salad = 1.4,
	club_sandwich = 2.9,
}
for id, minutes in PRODUCTION_MINUTES do
	if Recipes[id] then
		Recipes[id].productionMinutes = minutes
	end
end

return Recipes
