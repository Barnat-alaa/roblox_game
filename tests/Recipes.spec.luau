--!strict
-- Config invariants for the café menu, with a guard on the LIVE per-serving
-- economics so a future edit can never quietly ship a break-even recipe again.
-- (The production-balance pass fixed exactly that: ingredient tables authored
-- per-batch but consumed per-serving by the auto-production plan, which left the
-- cheapest recipes at a 0-coin margin.) See docs/CORE_LOOP_SPEC.md §1.

return function()
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local Recipes = require(ReplicatedStorage.Shared.Config.Recipes)
	local Ingredients = require(ReplicatedStorage.Shared.Config.Ingredients)
	local Kitchen = require(ReplicatedStorage.Shared.Config.Kitchen)
	local Economy = require(ReplicatedStorage.Shared.Config.Economy)

	-- What one served serving earns: floor(basePrice * servingPayoutFraction).
	-- This is the live payout in KitchenService.servingPayout / settlePlanOffline.
	local function servingRevenue(recipe: any): number
		return math.max(1, math.floor(recipe.basePrice * Kitchen.servingPayoutFraction))
	end

	-- Market value of the per-serving ingredient table at BASE unit price — the
	-- worst case, since bulk buying (MarketMath) only makes it cheaper.
	local function ingredientCostOf(recipe: any): number
		local total = 0
		if recipe.ingredients then
			for id, qty in recipe.ingredients do
				local def = Ingredients[id]
				if def then
					total += def.unitPrice * qty
				end
			end
		end
		return total
	end

	-- Regression thresholds for auto-plan recipes — a floor, NOT the design
	-- target (the pass lands them all at ~42–58% margin).
	local MIN_MARGIN_ABS = 2
	local MIN_MARGIN_FRACTION = 0.35

	-- What one serving earns when STAFF carry it, which is the default path: the
	-- waiter serves unless the player sprints the plate over themselves.
	--
	-- ⚠️ THIS IS THE CASE THE MARGIN TEST ABOVE COULD NOT SEE, and espresso shipped
	-- broken through the gap. `servingRevenue` uses the MANUAL payout, so espresso
	-- measured 6 − 3 = 3 (a healthy 50%) while the game actually paid
	-- floor(6 × 0.8) = 4 − 3 = **1 coin**. The double floor() punishes cheap dishes
	-- hardest — espresso lost 33% of its payout to it, quiche only 21%.
	local function staffRevenue(recipe: any): number
		return math.max(1, math.floor(servingRevenue(recipe) * Economy.staffPayoutMultiplier))
	end

	-- Lower than the manual floor on purpose: the staff cut is meant to make
	-- hand-serving worth doing. This only asserts the DEFAULT path still pays.
	local MIN_STAFF_MARGIN_ABS = 2
	local MIN_STAFF_MARGIN_FRACTION = 0.25

	describe("declared cost matches the ingredient table", function()
		it("every recipe's ingredientCost equals its ingredients at market price", function()
			-- slow_roast declared 30 while its table (8 beans + 2 sugar) is worth
			-- 18 — a 67% overstatement that no test could see, because the margin
			-- test below skips anything without `productionMinutes` and slow_roast
			-- is an overnight MANUAL batch that deliberately has none.
			for id, recipe in Recipes do
				if recipe.ingredients then
					local real = ingredientCostOf(recipe)
					if recipe.ingredientCost ~= real then
						error(
							("recipe '%s': ingredientCost %d disagrees with its own ingredients table (%d at market price)"):format(
								id,
								recipe.ingredientCost,
								real
							)
						)
					end
				end
			end
		end)
	end)

	describe("the DEFAULT serve path pays", function()
		it("every plan recipe still nets a margin when STAFF serve it", function()
			for id, recipe in Recipes do
				if recipe.productionMinutes ~= nil then
					local revenue = staffRevenue(recipe)
					local cost = ingredientCostOf(recipe)
					local net = revenue - cost
					if net < MIN_STAFF_MARGIN_ABS or net < MIN_STAFF_MARGIN_FRACTION * revenue then
						error(
							("recipe '%s': STAFF-served net %d (rev %d − cost %d) is too thin — need >= %d and >= %d%% of revenue"):format(
								id,
								net,
								revenue,
								cost,
								MIN_STAFF_MARGIN_ABS,
								math.floor(MIN_STAFF_MARGIN_FRACTION * 100)
							)
						)
					end
				end
			end
		end)
	end)

	describe("recipe cost invariants", function()
		it("every recipe's ingredientCost is positive and below basePrice", function()
			for id, recipe in Recipes do
				if not (recipe.ingredientCost > 0 and recipe.ingredientCost < recipe.basePrice) then
					error(
						("recipe '%s': ingredientCost %d must be > 0 and < basePrice %d"):format(
							id,
							recipe.ingredientCost,
							recipe.basePrice
						)
					)
				end
			end
		end)
	end)

	describe("auto-production per-serving margins", function()
		-- A recipe with productionMinutes is made by the plan, one ingredient
		-- table per single serving. slow_roast (the 8h appointment) has none and
		-- is deliberately excluded — it is cooked as one per-batch job.
		it("every plan recipe declares an ingredient table", function()
			for id, recipe in Recipes do
				if recipe.productionMinutes ~= nil then
					if recipe.ingredients == nil or next(recipe.ingredients) == nil then
						error(
							("plan recipe '%s' has productionMinutes but no ingredients — it would produce free stock"):format(
								id
							)
						)
					end
				end
			end
		end)

		it("every plan recipe nets a healthy per-serving margin", function()
			for id, recipe in Recipes do
				if recipe.productionMinutes ~= nil then
					local revenue = servingRevenue(recipe)
					local cost = ingredientCostOf(recipe)
					local net = revenue - cost
					if net < MIN_MARGIN_ABS or net < MIN_MARGIN_FRACTION * revenue then
						error(
							("recipe '%s': per-serving net %d (rev %d − cost %d) is too thin — need >= %d and >= %d%% of revenue"):format(
								id,
								net,
								revenue,
								cost,
								MIN_MARGIN_ABS,
								math.floor(MIN_MARGIN_FRACTION * 100)
							)
						)
					end
				end
			end
		end)
	end)
end
