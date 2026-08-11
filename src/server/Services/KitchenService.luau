--!strict
-- Cook-ahead kitchens + Buzz (Phase 1 loop pivot). Players start batches on
-- their own appliances (StartCook), timers run on os.time() WALL CLOCK so an
-- overnight roast finishes while you sleep, then COLLECT fills counter stock
-- that streaming customers eat from (CustomerService:TryConsume). Fed
-- customers raise Buzz; walkouts drop it; Buzz drives customer flow.
-- Everything is server-authoritative; the client only asks.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")

local Shared = ReplicatedStorage.Shared
local Recipes = require(Shared.Config.Recipes)
local Furniture = require(Shared.Config.Furniture)
local Kitchen = require(Shared.Config.Kitchen)
local Operations = require(Shared.Config.Operations)
local EconomyConfig = require(Shared.Config.Economy)
local RateLimiter = require(Shared.Utilities.RateLimiter)
local Mastery = require(Shared.Utilities.Mastery)
local InventoryMath = require(Shared.Utilities.InventoryMath)
local IngredientMath = require(Shared.Utilities.IngredientMath)
local Grid = require(Shared.Utilities.Grid)
local World = require(Shared.Config.World)
local Remotes = require(Shared.Network.Remotes)
local Log = require(Shared.Utilities.Log)
local Types = require(Shared.Types)

local ServiceRegistry = require(script.Parent.Parent.ServiceRegistry)
local Fx = require(script.Parent.Parent.Fx)

local KitchenService = {}
KitchenService.Name = "KitchenService"

local DataService: any
local EconomyService: any
local CafeService: any
local AnalyticsService: any
local GoalService: any
local AssetLibraryService: any
local StaffService: any
local CafeOperationsService: any

local nextAutomaticServeAt: { [number]: number } = {}
local setCookVisuals: (Player, string, string, string?) -> ()
local refreshCounterDisplay: (Player) -> ()
local refreshFoodShelves: (Player) -> ()

local cookLimiter =
	RateLimiter.new(EconomyConfig.maxRequestsPerWindow, EconomyConfig.rateWindowSeconds)

-- ————— helpers —————

local function kitchenOf(data: Types.PlayerData): Types.KitchenState
	-- Reconcile only fills top-level keys; heal older saves' nested shape.
	if typeof(data.kitchen) ~= "table" then
		(data :: any).kitchen = {}
	end
	if typeof(data.kitchen.cooks) ~= "table" then
		data.kitchen.cooks = {}
	end
	if typeof(data.kitchen.stock) ~= "table" then
		data.kitchen.stock = {}
	end
	if typeof(data.kitchen.lots) ~= "table" then
		data.kitchen.lots = {}
	end
	if typeof(data.kitchen.reservations) ~= "table" then
		data.kitchen.reservations = {}
	end
	if typeof(data.kitchen.jobs) ~= "table" then
		data.kitchen.jobs = {}
	end
	if typeof(data.kitchen.menu) ~= "table" then
		data.kitchen.menu = {}
	end
	if typeof(data.kitchen.targetStock) ~= "table" then
		data.kitchen.targetStock = {}
	end
	if typeof(data.kitchen.priorities) ~= "table" then
		data.kitchen.priorities = {}
	end
	if typeof(data.kitchen.stats) ~= "table" then
		data.kitchen.stats = { produced = 0, served = 0, spoiled = 0 }
	end
	data.kitchen.stats.produced = math.max(0, tonumber(data.kitchen.stats.produced) or 0)
	data.kitchen.stats.served = math.max(0, tonumber(data.kitchen.stats.served) or 0)
	data.kitchen.stats.spoiled = math.max(0, tonumber(data.kitchen.stats.spoiled) or 0)
	data.kitchen.lastActiveAt = tonumber(data.kitchen.lastActiveAt) or os.time()
	data.kitchen.nextLotId = math.max(0, tonumber(data.kitchen.nextLotId) or 0)
	data.kitchen.nextReservationId = math.max(0, tonumber(data.kitchen.nextReservationId) or 0)
	data.kitchen.nextJobId = math.max(0, tonumber(data.kitchen.nextJobId) or 0)
	return data.kitchen
end

local function syncStock(kitchen: Types.KitchenState, now: number)
	for recipeId in kitchen.stock do
		kitchen.stock[recipeId] = nil
	end
	for recipeId in Recipes do
		local _, available = InventoryMath.count(kitchen, recipeId, now)
		kitchen.stock[recipeId] = available
	end
end

function KitchenService.GetKitchen(_self: any, data: Types.PlayerData): Types.KitchenState
	return kitchenOf(data)
end

function KitchenService.SyncStock(_self: any, data: Types.PlayerData, now: number?)
	syncStock(kitchenOf(data), now or os.time())
end

-- Rebuild the visible stock display (the wall food shelves, or the legacy counter
-- pile). Safe to call before the plot exists — it no-ops until geometry is ready.
function KitchenService.RefreshDisplay(_self: any, player: Player)
	refreshCounterDisplay(player)
end

local function findPlacedAppliance(
	data: Types.PlayerData,
	instanceId: string
): Types.FurnitureDefinition?
	for _, placed in data.placedFurniture do
		if placed.instanceId == instanceId then
			local def = Furniture[placed.catalogId]
			if def and def.cookable == true then
				return def
			end
			return nil
		end
	end
	return nil
end

local function applianceModel(player: Player, instanceId: string): Model?
	local folder = CafeService:GetFurnitureFolder(player)
	if not folder then
		return nil
	end
	for _, child in folder:GetChildren() do
		if child:IsA("Model") and child:GetAttribute("instanceId") == instanceId then
			return child
		end
	end
	return nil
end

-- Mastery entry for a recipe, healing older saves' missing shape.
local function masteryOf(data: Types.PlayerData, recipeId: string): Types.RecipeMasteryEntry
	if typeof(data.recipeMastery) ~= "table" then
		(data :: any).recipeMastery = {}
	end
	local entry = data.recipeMastery[recipeId]
	if typeof(entry) ~= "table" then
		entry = { timesCooked = 0, masteryLevel = 0 }
		data.recipeMastery[recipeId] = entry
	end
	return entry
end

function KitchenService.MasteryLevel(_self: any, data: Types.PlayerData, recipeId: string): number
	return masteryOf(data, recipeId).masteryLevel
end

function KitchenService.batchCost(_self: any, recipe: Types.RecipeDefinition): number
	return recipe.ingredientCost * Kitchen.batchCostMultiplier
end

-- Effective (mastery-adjusted) numbers for a player's recipe.
function KitchenService.effectiveFor(
	_self: any,
	data: Types.PlayerData,
	recipe: Types.RecipeDefinition
): (number, number, number) -- cookTime, batchCost, servings
	local level = masteryOf(data, recipe.id).masteryLevel
	return Mastery.cookTime(recipe.cookTime, level, Kitchen.masteryTimeReductionPerStar),
		Mastery.batchCost(
			recipe.ingredientCost * Kitchen.batchCostMultiplier,
			level,
			Kitchen.masteryCostReductionPerStar
		),
		Mastery.servings(recipe.servings, level, Kitchen.masteryBonusServingAt)
end

function KitchenService.servingPayout(_self: any, recipe: Types.RecipeDefinition): number
	return math.max(1, math.floor(recipe.basePrice * Kitchen.servingPayoutFraction))
end

-- The wall-shelf part (its Ledge) for a recipe, so the serve/pickup flow can send
-- the owner + waiter to the shelf instead of the counter. nil if no shelf exists
-- yet (recipe not unlocked, or the plot hasn't built its shelves).
function KitchenService.GetShelfPart(_self: any, player: Player, recipeId: string): BasePart?
	local folder = CafeService:GetFurnitureFolder(player)
	if not folder then
		return nil
	end
	local rack = folder:FindFirstChild("FoodShelfRack")
	if not rack then
		return nil
	end
	local shelf = rack:FindFirstChild("Shelf_" .. recipeId)
	local ledge = shelf and shelf:FindFirstChild("Ledge")
	if ledge and ledge:IsA("BasePart") then
		return ledge
	end
	return nil
end

function KitchenService.IsOnMenu(_self: any, data: Types.PlayerData, recipeId: string): boolean
	return kitchenOf(data).menu[recipeId] == true and data.unlockedRecipes[recipeId] == true
end

function KitchenService.UpdateApplianceVisual(
	_self: any,
	player: Player,
	instanceId: string,
	state: string,
	text: string?
)
	setCookVisuals(player, instanceId, state, text)
end

function KitchenService.GetStockCounts(
	_self: any,
	data: Types.PlayerData,
	recipeId: string,
	now: number?
): (number, number, number)
	return InventoryMath.count(kitchenOf(data), recipeId, now or os.time())
end

function KitchenService.CompleteProduction(
	_self: any,
	player: Player,
	recipeId: string,
	quantity: number,
	producedAt: number?
): number
	local data = DataService:GetProfile(player)
	local recipe = Recipes[recipeId]
	if not data or not recipe then
		return 0
	end
	local now = producedAt or os.time()
	local kitchen = kitchenOf(data)
	local total = InventoryMath.count(kitchen, recipeId, now)

	local added = math.clamp(math.floor(quantity), 0, Kitchen.maxStockPerRecipe - total)
	if added <= 0 then
		return 0
	end
	InventoryMath.addLot(kitchen, recipeId, added, now, now + recipe.spoilTime)
	kitchen.stats.produced += added
	syncStock(kitchen, now)

	local entry = masteryOf(data, recipeId)
	entry.timesCooked += 1
	local previousLevel = entry.masteryLevel
	entry.masteryLevel = Mastery.levelFor(recipe.masteryThresholds, entry.timesCooked)
	if entry.masteryLevel > previousLevel then
		Remotes.event("Notify"):FireClient(player, {
			kind = "mastery_up",
			recipe = recipe.displayName,
			stars = entry.masteryLevel,
		})
	end
	data.stats.recipesCooked += 1
	EconomyService:AddExperience(player, Kitchen.xpPerCollect)
	DataService:Push(player)
	refreshCounterDisplay(player)
	if GoalService then
		GoalService:Bump(player, "collect_batches", 1)
	end
	if AnalyticsService then
		AnalyticsService:Track(
			player,
			"production_completed",
			{ recipe = recipeId, quantity = added }
		)
	end
	return added
end

function KitchenService.AddEmergencyServing(_self: any, player: Player, recipeId: string): boolean
	local data = DataService:GetProfile(player)
	local recipe = Recipes[recipeId]
	if not data or not recipe or data.unlockedRecipes[recipeId] ~= true then
		return false
	end
	local hasAppliance = false
	for _, placed in data.placedFurniture do
		if placed.catalogId == recipe.applianceId then
			hasAppliance = true
			break
		end
	end
	if
		not hasAppliance
		or not EconomyService:TrySpendCoins(player, recipe.ingredientCost, "kitchen_ingredients")
	then
		return false
	end
	local now = os.time()
	local kitchen = kitchenOf(data)
	InventoryMath.addLot(
		kitchen,
		recipeId,
		1,
		now,
		now + math.min(recipe.spoilTime, Kitchen.manualServingShelfLife)
	)
	kitchen.stats.produced += 1
	syncStock(kitchen, now)
	DataService:Push(player)
	refreshCounterDisplay(player)
	return true
end

-- Receive ONE stolen serving (P2a). Deliberately NOT CompleteProduction: the
-- thief did not cook it, so there is no XP, no mastery progress, no goal credit
-- and no produced-stat — the item simply changes hands. Refuses when the thief
-- has not unlocked the recipe (they would have no shelf to show it on and no
-- menu slot to sell it from, so it would be dead stock) or is already at the
-- per-recipe cap. MischiefService checks this BEFORE taking from the victim, so
-- a refusal here can never destroy the item.
function KitchenService.AddStolenServing(_self: any, player: Player, recipeId: string): boolean
	local data = DataService:GetProfile(player)
	local recipe = Recipes[recipeId]
	if not data or not recipe or data.unlockedRecipes[recipeId] ~= true then
		return false
	end
	local now = os.time()
	local kitchen = kitchenOf(data)
	local total = InventoryMath.count(kitchen, recipeId, now)
	if total >= Kitchen.maxStockPerRecipe then
		return false
	end
	InventoryMath.addLot(
		kitchen,
		recipeId,
		1,
		now,
		now + math.min(recipe.spoilTime, Kitchen.manualServingShelfLife)
	)
	syncStock(kitchen, now)
	DataService:Push(player)
	refreshCounterDisplay(player)
	return true
end

-- A STOCK PACK: top every UNLOCKED dish up by `amount`, once (owner spec — "+5
-- adds +5 in every item, one time only"). Returns how many units actually
-- landed, so the caller can refuse to charge for a pack that did nothing to an
-- already-full café.
--
-- Per-recipe it is clamped by maxStockPerRecipe, so a nearly-full café gets the
-- remainder rather than overflowing. Deliberately NOT CompleteProduction: none of
-- this was cooked, so it grants no XP, mastery, goal credit or produced-stat.
function KitchenService.GrantStockPack(_self: any, player: Player, amount: number): number
	local data = DataService:GetProfile(player)
	if not data then
		return 0
	end
	local units = math.max(0, math.floor(amount))
	if units <= 0 then
		return 0
	end
	local now = os.time()
	local kitchen = kitchenOf(data)
	local granted = 0
	for recipeId, unlocked in data.unlockedRecipes do
		local recipe = Recipes[recipeId]
		if unlocked == true and recipe then
			local total = InventoryMath.count(kitchen, recipeId, now)
			local room = math.max(0, Kitchen.maxStockPerRecipe - total)
			local add = math.min(units, room)
			if add > 0 then
				InventoryMath.addLot(kitchen, recipeId, add, now, now + recipe.spoilTime)
				granted += add
			end
		end
	end
	if granted <= 0 then
		return 0
	end
	syncStock(kitchen, now)
	DataService:Push(player)
	refreshCounterDisplay(player)
	return granted
end

-- Can this player still receive one of `recipeId`? Asked BEFORE the victim's
-- stock is touched so a steal is all-or-nothing.
function KitchenService.CanReceiveServing(_self: any, player: Player, recipeId: string): boolean
	local data = DataService:GetProfile(player)
	if not data or not Recipes[recipeId] or data.unlockedRecipes[recipeId] ~= true then
		return false
	end
	local total = InventoryMath.count(kitchenOf(data), recipeId, os.time())
	return total < Kitchen.maxStockPerRecipe
end

function KitchenService.ExpireStock(_self: any, player: Player, now: number): number
	local data = DataService:GetProfile(player)
	if not data then
		return 0
	end
	local kitchen = kitchenOf(data)
	local spoiledByRecipe = InventoryMath.expire(kitchen, now)
	local spoiled = 0
	for recipeId, quantity in spoiledByRecipe do
		spoiled += quantity
		if AnalyticsService and quantity > 0 then
			AnalyticsService:Track(
				player,
				"stock_spoiled",
				{ recipe = recipeId, quantity = quantity }
			)
		end
	end
	if spoiled > 0 then
		kitchen.stats.spoiled += spoiled
		syncStock(kitchen, now)
		DataService:Push(player)
		refreshCounterDisplay(player)
	end
	return spoiled
end

function KitchenService.ResumeAfterOffline(_self: any, data: Types.PlayerData, now: number)
	local kitchen = kitchenOf(data)
	local offlineSeconds = math.max(0, now - (tonumber(kitchen.lastActiveAt) or now))
	if offlineSeconds > 2 then
		InventoryMath.shiftExpiry(kitchen, offlineSeconds)
	end
	kitchen.lastActiveAt = now
	syncStock(kitchen, now)
end

function KitchenService.TouchActive(_self: any, data: Types.PlayerData, now: number)
	kitchenOf(data).lastActiveAt = now
end

-- ————— stove visuals (server-side; replicate to everyone) —————

setCookVisuals = function(player: Player, instanceId: string, state: string, text: string?)
	local model = applianceModel(player, instanceId)
	if not model then
		return
	end
	model:SetAttribute("cookState", state)

	local anchor = model:FindFirstChildWhichIsA("BasePart")
	if not anchor then
		return
	end

	local gui = model:FindFirstChild("CookTimer", true) :: BillboardGui?
	if state == "idle" then
		if gui then
			gui:Destroy()
		end
		local steam = model:FindFirstChild("CookSteam", true)
		if steam then
			steam:Destroy()
		end
		return
	end

	if not gui then
		gui = Instance.new("BillboardGui")
		gui.Name = "CookTimer"
		gui.Size = UDim2.fromScale(5, 1.3)
		gui.StudsOffset = Vector3.new(0, 3.4, 0)
		gui.AlwaysOnTop = true
		gui.MaxDistance = 90
		gui.Parent = anchor
		local label = Instance.new("TextLabel")
		label.Name = "TimerLabel"
		label.Size = UDim2.fromScale(1, 1)
		label.BackgroundColor3 = Color3.fromRGB(55, 42, 38)
		label.BackgroundTransparency = 0.25
		label.TextScaled = true
		label.Font = Enum.Font.GothamBold
		label.TextColor3 = Color3.fromRGB(255, 248, 235)
		local corner = Instance.new("UICorner")
		corner.CornerRadius = UDim.new(0, 10)
		corner.Parent = label
		label.Parent = gui

		local steam = Instance.new("ParticleEmitter")
		steam.Name = "CookSteam"
		steam.Texture = "rbxasset://textures/particles/smoke_main.dds"
		steam.Color = ColorSequence.new(Color3.fromRGB(240, 238, 235))
		steam.Size = NumberSequence.new(0.6, 1.8)
		steam.Transparency = NumberSequence.new(0.4, 1)
		steam.Lifetime = NumberRange.new(0.8, 1.4)
		steam.Rate = 6
		steam.Speed = NumberRange.new(1.5, 2.5)
		steam.SpreadAngle = Vector2.new(12, 12)
		steam.Parent = anchor
	end
	local label = gui:FindFirstChild("TimerLabel") :: TextLabel?
	if label and text then
		label.Text = text
		label.TextColor3 = if state == "ready"
			then Color3.fromRGB(150, 235, 140)
			else Color3.fromRGB(255, 248, 235)
	end
end

-- ————— counter food display: stock made visible —————

local FOOD_COLORS: { [string]: Color3 } = {
	Coffee = Color3.fromRGB(120, 82, 55),
	Tea = Color3.fromRGB(140, 180, 110),
	Pastry = Color3.fromRGB(230, 180, 100),
	Sandwich = Color3.fromRGB(215, 160, 90),
}

-- Place every food model by its real bounds rather than its imported pivot.
-- This works for cups, teapots, pastries, plates, and fallback cylinders.
local function placeFoodMarker(
	display: Instance,
	slotCf: CFrame,
	recipe: Types.RecipeDefinition,
	scale: number?
)
	local prop: Model? = if AssetLibraryService
		then AssetLibraryService:GetProp(recipe.category, recipe.id)
		else nil
	if prop then
		prop.Name = "Food_" .. recipe.id
		for _, descendant in prop:GetDescendants() do
			if descendant:IsA("BasePart") then
				descendant.Anchored = true
				descendant.CanCollide = false
				descendant.CanQuery = false
				descendant.CanTouch = false
			end
		end
		if scale and scale ~= 1 then
			pcall(function()
				prop:ScaleTo(prop:GetScale() * scale)
			end)
		end
		prop:PivotTo(slotCf)
		local boundsCf, boundsSize = prop:GetBoundingBox()
		local bottomY = boundsCf.Position.Y - boundsSize.Y / 2
		prop:PivotTo(prop:GetPivot() + Vector3.new(0, slotCf.Position.Y - bottomY, 0))
		prop.Parent = display
		return
	end

	local food = Instance.new("Part")
	food.Name = "Food_" .. recipe.id
	food.Shape = Enum.PartType.Cylinder
	food.Size = Vector3.new(0.55, 1.1, 1.1) * (scale or 1)
	food.Color = FOOD_COLORS[recipe.category] or Color3.fromRGB(200, 160, 110)
	food.Material = Enum.Material.SmoothPlastic
	food.Anchored = true
	food.CanCollide = false
	food.CanQuery = false
	food.CanTouch = false
	food.CFrame = slotCf * CFrame.new(0, food.Size.X / 2, 0) * CFrame.Angles(0, 0, math.rad(90))
	food.Parent = display
end

-- Rebuild the visible stock after removing the previous display. Destroying it
-- before measuring prevents old markers from increasing the measured height on
-- every refresh. Imported counters use their body rather than the cash register.
refreshCounterDisplay = function(player: Player)
	local data = DataService:GetProfile(player)
	local folder = CafeService:GetFurnitureFolder(player)
	if not data or not folder then
		return
	end
	if Kitchen.useFoodShelves then
		-- Shelves are the stock display now; keep the service counter clear of the
		-- old pile (destroy any stale one left from before the flag flipped).
		refreshFoodShelves(player)
		for _, child in folder:GetChildren() do
			if child:IsA("Model") and child.Name == "counter" then
				local stale = child:FindFirstChild("StockDisplay")
				if stale then
					stale:Destroy()
				end
			end
		end
		return
	end
	local counter: Model? = nil
	for _, child in folder:GetChildren() do
		if child:IsA("Model") and child.Name == "counter" then
			counter = child
			break
		end
	end
	if not counter then
		return
	end

	local existing = counter:FindFirstChild("StockDisplay")
	if existing then
		existing:Destroy()
	end

	local topCf: CFrame
	local topPart = counter:FindFirstChild("Top") :: BasePart?
	if topPart then
		topCf = topPart.CFrame * CFrame.new(0, topPart.Size.Y / 2, 0)
	else
		-- Imported counter: its bounding box includes the tall cash register,
		-- so the mugs floated. Place them on a fixed WORKTOP height above the
		-- floor instead, keeping the counter's yaw.
		local pivot, size = counter:GetBoundingBox()
		local floorY = pivot.Position.Y - size.Y / 2
		topCf = pivot * CFrame.new(0, (floorY + 3.3) - pivot.Position.Y, 0)
	end

	local display = Instance.new("Folder")
	display.Name = "StockDisplay"
	display.Parent = counter

	local kitchen = kitchenOf(data)
	local slot = 0
	for recipeId, count in kitchen.stock do
		local recipe = Recipes[recipeId]
		if recipe and count > 0 then
			local stacks = math.clamp(math.ceil(count / 6), 1, 3)
			for _ = 1, stacks do
				slot += 1
				if slot > 6 then
					break
				end
				local x = -4.2 + ((slot - 1) % 6) * 1.7
				local slotCf = topCf * CFrame.new(x, 0, 0.4)
				placeFoodMarker(display, slotCf, recipe)
			end
		end
	end
end

-- ————— wall food shelves: one per unlocked recipe (owner request 2026-07-26) —————
-- Instead of piling every dish on the service counter, each unlocked recipe gets a
-- small shelf on the far wall opposite the front kitchen: a permanent food prop +
-- a live "xN" count. The prop is cloned ONCE per shelf and reused; a refresh only
-- re-labels the counts. Shelves live in the furniture folder so they persist across
-- stock changes and rebuild for the next owner on claim.

local SHELF_START_Z = 22 -- first shelf sits just behind the front kitchen
local SHELF_STEP = 10 -- stud gap between shelf centres along a wall
local SHELF_WIDTH = 4.4 -- a shelf's footprint ALONG the wall (the ledge's long axis)
local SHELF_CORNER = 6 -- keep this much clear of each corner
local SHELF_ROW_Y = { 3.4, 7.6 } -- lower + upper row heights (ceiling is 12)
local SHELF_DEPTH = 3.0 -- how far the ledge reaches out from the wall
local SHELF_PROP_SCALE = 1.8 -- enlarge the dish prop so the food reads clearly

-- A place a shelf may stand: a CFrame ON the wall surface whose +X points INTO
-- the room, plus the row height. Building every shelf relative to this is what
-- lets the same code hang one on a wall running along Z and one running along X.
type ShelfSlot = { cf: CFrame, y: number }

-- Every legal shelf position, in fill order.
--
-- This used to be a flat `slot % 7` down one wall, which walked straight through
-- the back wall and out into the garden once a café had six or more dishes
-- (owner screenshot, 2026-08-02: "when I have a lot of items the shelves are
-- shown outside the cafe"). Seven columns at a 10-stud step reach z=82, and the
-- starting interior is only 72 deep — the count was a guess that never consulted
-- the room. Now the room decides: shelves are laid out until the wall runs out,
-- then continue on the next wall ("if the first wall isn't enough use other wall,
-- the back door").
--
-- Fill order is the whole LOWER row across both walls before anything goes up
-- high, so a café with a handful of dishes reads at eye height.
local function shelfSlots(origin: CFrame, width: number, depth: number): { ShelfSlot }
	local walls: { CFrame } = {}

	-- Wall 1 — the right-hand interior wall, from just behind the front kitchen
	-- to the back corner. Rotated 180° so +X faces back across the room.
	local z = SHELF_START_Z
	while z <= depth - SHELF_CORNER do
		table.insert(walls, origin * CFrame.new(width, 0, z) * CFrame.Angles(0, math.pi, 0))
		z += SHELF_STEP
	end

	-- Wall 2 — the back wall, the one with the garden gate. Its gate gap and its
	-- two windows are skipped rather than buried: a shelf over a window would
	-- look like a bug even though it is inside the café.
	local blocked = {
		{ width / 2 - World.gateWidth / 2, width / 2 + World.gateWidth / 2 },
		{ width * 0.22 - 2.5, width * 0.22 + 2.5 },
		{ width * 0.78 - 2.5, width * 0.78 + 2.5 },
	}
	local x = SHELF_CORNER
	while x <= width - SHELF_CORNER do
		local clear = true
		for _, span in blocked do
			if x + SHELF_WIDTH / 2 > span[1] and x - SHELF_WIDTH / 2 < span[2] then
				clear = false
				break
			end
		end
		if clear then
			table.insert(walls, origin * CFrame.new(x, 0, depth) * CFrame.Angles(0, math.pi / 2, 0))
		end
		x += SHELF_STEP
	end

	local slots: { ShelfSlot } = {}
	for _, rowY in SHELF_ROW_Y do
		for _, cf in walls do
			table.insert(slots, { cf = cf, y = rowY })
		end
	end
	return slots
end

-- Identifies WHERE a shelf currently stands, so a refresh can tell that the
-- layout moved (an expansion, or a café still holding the old off-the-wall
-- positions) and rebuild it there instead of leaving it outside.
local function shelfKey(slot: ShelfSlot): string
	local p = (slot.cf * CFrame.new(0, slot.y, 0)).Position
	local _, ry = slot.cf:ToOrientation()
	return string.format("%.1f|%.1f|%.1f|%.2f", p.X, p.Y, p.Z, ry)
end

local function buildShelf(recipe: Types.RecipeDefinition, slot: ShelfSlot): Model
	-- Everything below is expressed in the SLOT's frame (+X into the room, +Z
	-- along the wall), so one body of code serves both walls; the anchor's
	-- rotation turns the parts to face the room.
	local base = slot.cf
	local y = slot.y
	local ledgeOut = SHELF_DEPTH / 2 + 0.5

	local shelf = Instance.new("Model")
	shelf.Name = "Shelf_" .. recipe.id
	shelf:SetAttribute("recipeId", recipe.id)

	local back = Instance.new("Part")
	back.Name = "Back"
	back.Size = Vector3.new(0.5, 4.2, 4.8)
	back.Anchored = true
	back.CanCollide = false
	back.CanQuery = false
	back.CanTouch = false
	back.Color = Color3.fromRGB(224, 206, 176)
	back.Material = Enum.Material.SmoothPlastic
	back.CFrame = base * CFrame.new(0.25, y + 1.4, 0)
	back.Parent = shelf

	local ledge = Instance.new("Part")
	ledge.Name = "Ledge"
	ledge.Size = Vector3.new(SHELF_DEPTH, 0.4, 4.4)
	ledge.Anchored = true
	ledge.CanCollide = false
	ledge.CanQuery = false
	ledge.CanTouch = false
	ledge.Color = Color3.fromRGB(212, 151, 76)
	ledge.Material = Enum.Material.Wood
	ledge.CFrame = base * CFrame.new(ledgeOut, y, 0)
	ledge.Parent = shelf

	-- Permanent food "photo": the dish prop (enlarged), bottom-aligned on the ledge.
	placeFoodMarker(shelf, base * CFrame.new(ledgeOut, y + 0.2, 0), recipe, SHELF_PROP_SCALE)

	-- Big, always-on-top label so the dish + quantity read clearly across the room.
	local billboard = Instance.new("BillboardGui")
	billboard.Name = "Label"
	billboard.Size = UDim2.fromScale(6, 3)
	billboard.StudsOffsetWorldSpace = Vector3.new(0, 3.2, 0)
	billboard.AlwaysOnTop = true
	billboard.MaxDistance = 140
	billboard.Adornee = ledge
	billboard.Parent = ledge

	local nameLabel = Instance.new("TextLabel")
	nameLabel.Name = "Name"
	nameLabel.Size = UDim2.fromScale(1, 0.4)
	nameLabel.BackgroundTransparency = 1
	nameLabel.Font = Enum.Font.GothamBold
	nameLabel.TextScaled = true
	nameLabel.TextColor3 = Color3.fromRGB(255, 244, 216)
	nameLabel.TextStrokeTransparency = 0.3
	nameLabel.Text = recipe.displayName
	nameLabel.Parent = billboard

	-- Quantity in a bold pill under the name — the "much more visible" count.
	local countLabel = Instance.new("TextLabel")
	countLabel.Name = "Count"
	countLabel.AnchorPoint = Vector2.new(0.5, 0)
	countLabel.Position = UDim2.fromScale(0.5, 0.46)
	countLabel.Size = UDim2.fromScale(0.7, 0.5)
	countLabel.BackgroundColor3 = Color3.fromRGB(40, 32, 30)
	countLabel.BackgroundTransparency = 0.15
	countLabel.Font = Enum.Font.GothamBlack
	countLabel.TextScaled = true
	countLabel.TextColor3 = Color3.fromRGB(255, 255, 255)
	countLabel.TextStrokeTransparency = 0.4
	countLabel.Text = "x0"
	countLabel.Parent = billboard
	local countCorner = Instance.new("UICorner")
	countCorner.CornerRadius = UDim.new(0.35, 0)
	countCorner.Parent = countLabel

	return shelf
end

refreshFoodShelves = function(player: Player)
	local data = DataService:GetProfile(player)
	local origin = CafeService:GetPlotOrigin(player)
	local folder = CafeService:GetFurnitureFolder(player)
	if not data or not origin or not folder then
		return
	end
	local kitchen = kitchenOf(data)

	local rack = folder:FindFirstChild("FoodShelfRack")
	if not rack then
		local newRack = Instance.new("Folder")
		newRack.Name = "FoodShelfRack"
		newRack.Parent = folder
		rack = newRack
	end

	-- Stable order: earliest-unlocked first, so shelves read front→back by level
	-- and a later unlock only ever appends.
	local unlocked: { Types.RecipeDefinition } = {}
	for recipeId, recipe in Recipes do
		if data.unlockedRecipes[recipeId] == true then
			table.insert(unlocked, recipe)
		end
	end
	table.sort(unlocked, function(a, b)
		if a.requiredLevel ~= b.requiredLevel then
			return a.requiredLevel < b.requiredLevel
		end
		return a.id < b.id
	end)

	-- The room the shelves have to fit inside, at this café's CURRENT expansion.
	local tier = tonumber(data.expansionTier) or 0
	local depthCells = World.interiorDepthTiers[math.clamp(tier + 1, 1, #World.interiorDepthTiers)]
	local slots = shelfSlots(origin, Grid.PLOT_WIDTH * Grid.CELL_SIZE, depthCells * Grid.CELL_SIZE)
	if #unlocked > #slots then
		-- Never silently place one outside: two dishes share the last slot and
		-- this says so, rather than the wall quietly growing into the garden.
		Log.warn(
			string.format(
				"[Kitchen] %d unlocked recipes but only %d shelf slots - add a wall or shrink the step",
				#unlocked,
				#slots
			)
		)
	end

	for index, recipe in unlocked do
		local slot = slots[math.min(index, #slots)]
		local key = shelfKey(slot)
		local shelf = rack:FindFirstChild("Shelf_" .. recipe.id)
		-- Rebuild if the layout moved under it. That is what heals a café still
		-- holding shelves from the old fixed grid, and what re-flows them when
		-- buying land pushes the back wall further out.
		if shelf and shelf:GetAttribute("anchor") ~= key then
			shelf:Destroy()
			shelf = nil
		end
		if not shelf then
			shelf = buildShelf(recipe, slot)
			shelf:SetAttribute("anchor", key)
			shelf.Parent = rack
		end
		local count = math.floor(tonumber(kitchen.stock[recipe.id]) or 0)
		local ledge = shelf:FindFirstChild("Ledge")
		local label = ledge and ledge:FindFirstChild("Label")
		local countLabel = label and label:FindFirstChild("Count")
		if countLabel and countLabel:IsA("TextLabel") then
			countLabel.Text = "x" .. tostring(count)
			countLabel.TextColor3 = if count <= 0
				then Color3.fromRGB(232, 120, 120)
				elseif count <= EconomyConfig.lowIngredientThreshold then Color3.fromRGB(
					240,
					200,
					110
				)
				else Color3.fromRGB(235, 245, 235)
		end
	end
end

-- ————— Buzz —————

function KitchenService.AddBuzz(_self: any, player: Player, delta: number)
	local data = DataService:GetProfile(player)
	if not data then
		return
	end
	local before = tonumber(data.buzz) or Kitchen.buzzStart
	data.buzz = math.clamp(before + delta, 0, Kitchen.buzzMax)
	if data.buzz ~= before then
		DataService:Push(player)
		CafeService:SetSignBuzz(player, data.buzz)
	end
end

function KitchenService.GetBuzz(_self: any, player: Player): number
	local data = DataService:GetProfile(player)
	return if data then (tonumber(data.buzz) or Kitchen.buzzStart) else Kitchen.buzzStart
end

-- Servings per minute this café can ACTUALLY deliver, from the production plan:
-- each role's hourly work-minute budget spent on the recipes the player queued,
-- and only those it can really make (unlocked, on the menu, with an appliance for
-- them). This is the number demand is capped against — see Config/Kitchen.
function KitchenService.GetPlannedProductionPerMinute(_self: any, data: Types.PlayerData): number
	local plan = data.productionPlan
	if typeof(plan) ~= "table" or not StaffService then
		return 0
	end
	local kitchen = kitchenOf(data)
	local appliances: { [string]: boolean } = {}
	for _, placed in data.placedFurniture do
		appliances[placed.catalogId] = true
	end

	local servingsPerHour = 0
	for role, byRecipe in plan do
		if typeof(byRecipe) == "table" and StaffService:HasRole(data, role) then
			local budget = StaffService:GetWorkMinutesPerHour(data, role)
			local used = 0
			for recipeId, target in byRecipe do
				local recipe = Recipes[recipeId]
				local minutes = recipe and tonumber(recipe.productionMinutes)
				if
					minutes
					and minutes > 0
					and data.unlockedRecipes[recipeId] == true
					and kitchen.menu[recipeId] == true
					and appliances[recipe.applianceId] == true
				then
					-- The plan is already validated against the budget, but a stale
					-- plan (a staffer demoted, an appliance sold) can outrun it —
					-- so clamp to what the remaining budget can really deliver.
					local wanted = math.max(0, math.floor(tonumber(target) or 0))
					local affordable =
						math.max(0, math.min(wanted, math.floor((budget - used) / minutes)))
					used += affordable * minutes
					servingsPerHour += affordable
				end
			end
		end
	end
	return servingsPerHour / 60
end

function KitchenService.GetDemandRate(_self: any, player: Player): number
	local data = DataService:GetProfile(player)
	if not data then
		return Kitchen.spawnRateBasePerMinute
	end
	local seats = 0
	for _, placed in data.placedFurniture do
		local definition = Furniture[placed.catalogId]
		if definition then
			seats += definition.seatCount
		end
	end
	local buzz = math.clamp(tonumber(data.buzz) or Kitchen.buzzStart, 0, Kitchen.buzzMax)
	local rate = Kitchen.spawnRateBasePerMinute
		+ (Kitchen.spawnRateBestPerMinute - Kitchen.spawnRateBasePerMinute) * (buzz / Kitchen.buzzMax)
		+ math.max(0, seats - 4) * Kitchen.spawnRatePerExtraSeat
	local waiterCount = if StaffService then StaffService:CountRole(data, "Waiter") else 0
	local capacity = if waiterCount > 0
		then waiterCount * Kitchen.spawnRatePerWaiterCap
		else Kitchen.spawnRateNoWaiterCap
	-- Never invite more custom than the kitchen can serve, plus a little headroom.
	-- Without this the café is in permanent angry-walkout failure at every stage
	-- of the game (docs/ECONOMY_ANALYSIS.md §2.6).
	if Kitchen.useDemandCap then
		local canServe = KitchenService:GetPlannedProductionPerMinute(data)
		capacity = math.min(capacity, canServe * Kitchen.demandHeadroom)
	end
	-- THE FLOOR MAY NEVER EXCEED WHAT THE KITCHEN CAN SERVE.
	--
	-- `math.max(floorRate, capacity)` used to let it, and raising the floor to 0.9
	-- on 2026-08-06 turned that into a real regression: a level-1 café serves 15
	-- customers an hour and was being sent 54, so 36 an hour arrived that could
	-- never be fed and stormed out angry. That is the failure mode economy fix #4
	-- existed to remove, reintroduced through the back door — and it is why the
	-- room looked half-empty AND furious at the same time (owner, 2026-08-06:
	-- "if im in lvl1 and have 4 chairs the cafe will look empty no?").
	--
	-- A café with no production plan at all still gets a trickle to serve by hand;
	-- that is what ABSOLUTE_FLOOR is for, and it is small enough to be servable.
	local ABSOLUTE_FLOOR = 0.2
	local configured = if Kitchen.useDemandCap then Kitchen.spawnRateMinPerMinute else 0.2
	local floorRate = math.max(ABSOLUTE_FLOOR, math.min(configured, capacity))
	return math.clamp(rate, floorRate, math.max(floorRate, capacity))
end

-- ————— consumption (CustomerService calls this at the window) —————

-- Shared grant path for one consumed serving (both consume flavours).
local function grantConsumption(
	player: Player,
	data: Types.PlayerData,
	kitchen: Types.KitchenState,
	recipeId: string,
	manual: boolean
): number
	local recipe = Recipes[recipeId]
	local payout = KitchenService:servingPayout(recipe)
	EconomyService:AddCoins(player, payout, "customer_payment")
	EconomyService:AddReputation(player, EconomyConfig.reputationPerServe)
	data.stats.customersServed += 1
	kitchen.stats.served += 1
	KitchenService:AddBuzz(player, Kitchen.buzzPerFedCustomer)
	DataService:Push(player)
	if AnalyticsService then
		AnalyticsService:Track(player, "stock_consumed", { recipe = recipeId, paid = payout })
	end
	if GoalService then
		GoalService:Bump(player, "serve_customers", 1)
	end
	refreshCounterDisplay(player)
	if CafeOperationsService then
		CafeOperationsService:OnServed(player, manual)
	end
	return payout
end

local function claimAutomaticServe(
	player: Player,
	data: Types.PlayerData,
	recipe: Types.RecipeDefinition
): boolean
	if not StaffService or not StaffService:HasRole(data, "Waiter") then
		return false
	end
	local userId = player.UserId
	if os.clock() < (nextAutomaticServeAt[userId] or 0) then
		return false
	end
	local speed = StaffService:GetRoleSpeed(data, "Waiter")
	local effectiveTime = recipe.serveTime / math.max(0.1, speed)
	local capacityCost = effectiveTime / 60 * Operations.serviceCapacityPerWorkMinute
	if not CafeOperationsService:TryUseCapacity(player, "Waiter", capacityCost) then
		return false
	end
	nextAutomaticServeAt[userId] = os.clock() + effectiveTime
	return true
end

local function consumeRecipe(
	player: Player,
	data: Types.PlayerData,
	kitchen: Types.KitchenState,
	recipeId: string,
	manualServe: boolean
): number?
	local recipe = Recipes[recipeId]
	local now = os.time()
	local _, available = InventoryMath.count(kitchen, recipeId, now)
	if not recipe or available <= 0 then
		return nil
	end
	if not manualServe and not claimAutomaticServe(player, data, recipe) then
		return nil
	end
	local reservationId =
		InventoryMath.reserve(kitchen, recipeId, 1, now, Kitchen.reservationSeconds)
	if not reservationId or InventoryMath.commit(kitchen, reservationId, now) ~= recipeId then
		return nil
	end
	syncStock(kitchen, now)
	return grantConsumption(player, data, kitchen, recipeId, manualServe)
end

-- Physical owner delivery is a two-step transaction. Pickup removes one
-- serving from FIFO stock but grants nothing; only the correct table completes
-- the sale. The carried order is server-owned by OrderService.
function KitchenService.TakeServing(_self: any, player: Player, recipeId: string): boolean
	local data = DataService:GetProfile(player)
	local recipe = Recipes[recipeId]
	if not data or not recipe then
		return false
	end
	local kitchen = kitchenOf(data)
	local now = os.time()
	local _, available = InventoryMath.count(kitchen, recipeId, now)
	if available <= 0 then
		return false
	end
	local reservationId =
		InventoryMath.reserve(kitchen, recipeId, 1, now, Kitchen.reservationSeconds)
	if not reservationId or InventoryMath.commit(kitchen, reservationId, now) ~= recipeId then
		return false
	end
	syncStock(kitchen, now)
	DataService:Push(player)
	refreshCounterDisplay(player)
	return true
end

function KitchenService.CompleteTakenServing(_self: any, player: Player, recipeId: string): number?
	local data = DataService:GetProfile(player)
	if not data or not Recipes[recipeId] then
		return nil
	end
	return grantConsumption(player, data, kitchenOf(data), recipeId, true)
end

-- Try to feed one customer from counter stock. Returns recipeId + payout,
-- or nil when nothing is stocked (caller falls back to a manual order).
function KitchenService.TryConsume(_self: any, player: Player): (string?, number?)
	local data = DataService:GetProfile(player)
	if not data then
		return nil, nil
	end
	local kitchen = kitchenOf(data)
	syncStock(kitchen, os.time())

	local bestId: string? = nil
	local bestCount = 0
	for recipeId, count in kitchen.stock do
		if count > 0 and Recipes[recipeId] and count > bestCount then
			bestId = recipeId
			bestCount = count
		end
	end
	if bestId == nil then
		return nil, nil
	end
	local payout = consumeRecipe(player, data, kitchen, bestId, false)
	if payout == nil then
		return nil, nil
	end
	return bestId, payout
end

-- Feed a specific dish (a waiting customer's order) if it's in stock.
function KitchenService.ConsumeSpecific(
	_self: any,
	player: Player,
	recipeId: string,
	manualServe: boolean?
): (boolean, number?)
	local data = DataService:GetProfile(player)
	if not data or not Recipes[recipeId] then
		return false, nil
	end
	local kitchen = kitchenOf(data)
	local payout = consumeRecipe(player, data, kitchen, recipeId, manualServe == true)
	if payout == nil then
		return false, nil
	end
	return true, payout
end

-- Buy the shortfall so a forgotten shopping trip cannot brick a save
-- (Kitchen.autoRestockIngredients). Returns true if the pantry can now cook it.
--
-- Order matters: coins are spent BEFORE the pantry is credited, so a failed debit
-- can never hand out free ingredients. The player pays full single-unit market
-- price, so this changes no balance — buying in bulk by hand is still cheaper.
function KitchenService.TryAutoRestock(
	_self: any,
	player: Player,
	data: Types.PlayerData,
	recipe: Types.RecipeDefinition
): boolean
	if not Kitchen.autoRestockIngredients or not Kitchen.enforceIngredients then
		return false
	end
	if typeof(data.pantry) ~= "table" then
		(data :: any).pantry = {}
	end
	local cost, missing = IngredientMath.restockCost(recipe, data.pantry)
	if next(missing) == nil then
		return true -- nothing was actually missing
	end
	if cost <= 0 or not EconomyService then
		return false
	end
	if not EconomyService:TrySpendCoins(player, cost, "auto_restock") then
		return false -- genuinely broke; session gifts will refill within minutes
	end
	for item, qty in missing do
		data.pantry[item] = (tonumber(data.pantry[item]) or 0) + qty
	end
	Remotes.event("Notify"):FireClient(player, {
		kind = "restocked",
		text = string.format("Bought %d coins of ingredients for %s", cost, recipe.displayName),
	})
	return true
end

function KitchenService.IsCooking(_self: any, player: Player, instanceId: string): boolean
	local data = DataService:GetProfile(player)
	if not data then
		return false
	end
	local kitchen = kitchenOf(data)
	return kitchen.cooks[instanceId] ~= nil or kitchen.jobs[instanceId] ~= nil
end

-- ————— remote handlers —————

local function handleStartCook(player: Player, instanceId: unknown, recipeId: unknown)
	if typeof(instanceId) ~= "string" or typeof(recipeId) ~= "string" then
		return
	end
	if not cookLimiter:check(player.UserId, os.clock()) then
		return
	end
	local data = DataService:GetProfile(player)
	if not data then
		return
	end
	local recipe = Recipes[recipeId]
	if not recipe or data.unlockedRecipes[recipeId] ~= true then
		return
	end
	local applianceDef = findPlacedAppliance(data, instanceId :: string)
	if not applianceDef or applianceDef.id ~= recipe.applianceId then
		Remotes.event("Notify"):FireClient(player, { kind = "error", reason = "wrong_appliance" })
		return
	end
	local kitchen = kitchenOf(data)
	if kitchen.cooks[instanceId] ~= nil or kitchen.jobs[instanceId] ~= nil then
		Remotes.event("Notify"):FireClient(player, { kind = "error", reason = "stove_busy" })
		return
	end
	if not CafeService:IsNearOwnPlot(player, 60) then
		Remotes.event("Notify"):FireClient(player, { kind = "error", reason = "too_far" })
		return
	end
	-- Pantry gate. Checked BEFORE the coin spend so a shortfall stops the cook
	-- cleanly; the actual decrement happens AFTER the spend succeeds (below) so a
	-- failed debit never eats ingredients. Dormant until Kitchen.enforceIngredients.
	if
		Kitchen.enforceIngredients
		and not IngredientMath.has(recipe, data.pantry)
		and not KitchenService:TryAutoRestock(player, data, recipe)
	then
		Remotes.event("Notify")
			:FireClient(player, { kind = "error", reason = "out_of_ingredients" })
		return
	end
	local effTime, effCost, _ = KitchenService:effectiveFor(data, recipe)
	-- When ingredients are enforced they ARE the cost (already paid at the market),
	-- so a manual cook draws the pantry only — charging effCost too would double-bill.
	if not Kitchen.enforceIngredients then
		if not EconomyService:TrySpendCoins(player, effCost, "kitchen_batch") then
			Remotes.event("Notify"):FireClient(player, {
				kind = "error",
				reason = "cant_afford_ingredients",
			})
			return
		end
	else
		IngredientMath.consume(recipe, data.pantry)
	end

	kitchen.cooks[instanceId] = {
		recipeId = recipeId :: string,
		startedAt = os.time(),
		duration = effTime,
	}
	DataService:Push(player)
	setCookVisuals(player, instanceId :: string, "cooking", recipe.displayName .. " …")
	Remotes.event("Notify"):FireClient(player, {
		kind = "cook_started",
		recipe = recipe.displayName,
		cookTime = recipe.cookTime,
	})
	if AnalyticsService then
		AnalyticsService:Track(player, "batch_started", { recipe = recipeId, cost = effCost })
	end
end

-- The grant path shared by a manual Collect and the auto-collect tick: adds the
-- finished batch to stock, pays the fresh bonus, advances mastery, and juices the
-- moment. Callers guarantee the cook exists and its timer has already finished.
local function finishCook(
	player: Player,
	data: Types.PlayerData,
	kitchen: Types.KitchenState,
	instanceId: string,
	cook: any,
	recipe: Types.RecipeDefinition,
	now: number,
	elapsed: number,
	duration: number
)
	-- Grant BEFORE clearing so nothing else pays this batch.
	kitchen.cooks[instanceId] = nil
	local entry = masteryOf(data, cook.recipeId)
	local servings =
		Mastery.servings(recipe.servings, entry.masteryLevel, Kitchen.masteryBonusServingAt)
	local total = InventoryMath.count(kitchen, cook.recipeId, now)
	local added = math.clamp(servings, 0, Kitchen.maxStockPerRecipe - total)
	InventoryMath.addLot(kitchen, cook.recipeId, added, now, now + recipe.spoilTime)
	kitchen.stats.produced += added
	syncStock(kitchen, now)

	local fresh = elapsed <= duration * Kitchen.freshWindowMultiplier
	local bonus = 0
	if fresh then
		local batchValue = servings * KitchenService:servingPayout(recipe)
		bonus = math.floor(
			batchValue
				* Kitchen.freshBonusFraction
				* Mastery.freshMult(
					entry.masteryLevel,
					Kitchen.masteryFreshBoostAt,
					Kitchen.masteryFreshMult
				)
		)
		if bonus > 0 then
			EconomyService:AddCoins(player, bonus, "mastery_bonus")
		end
	end

	-- Mastery: every collected batch teaches the recipe.
	entry.timesCooked += 1
	local newLevel = Mastery.levelFor(recipe.masteryThresholds, entry.timesCooked)
	if newLevel > entry.masteryLevel then
		entry.masteryLevel = newLevel
		Remotes.event("Notify"):FireClient(player, {
			kind = "mastery_up",
			recipe = recipe.displayName,
			stars = newLevel,
		})
		local starModel = applianceModel(player, instanceId :: string)
		if starModel then
			Fx.floatText(
				starModel:GetPivot().Position + Vector3.new(0, 5.5, 0),
				"⭐ " .. recipe.displayName .. " " .. string.rep("★", newLevel),
				Color3.fromRGB(255, 215, 120)
			)
		end
		if AnalyticsService then
			AnalyticsService:Track(
				player,
				"mastery_up",
				{ recipe = cook.recipeId, stars = newLevel }
			)
		end
	end
	EconomyService:AddExperience(player, Kitchen.xpPerCollect)
	CafeOperationsService:RestoreFromManual(player, recipe.staffRole)
	data.stats.recipesCooked += 1
	DataService:Push(player)
	setCookVisuals(player, instanceId :: string, "idle", nil)
	refreshCounterDisplay(player)
	if GoalService then
		GoalService:Bump(player, "collect_batches", 1)
	end

	-- Juice: the collect moment should feel like a small payday.
	local model = applianceModel(player, instanceId :: string)
	if model then
		local pivot = model:GetPivot()
		Fx.coinBurst(pivot.Position + Vector3.new(0, 3, 0), if bonus > 0 then 8 else 5)
		Fx.floatText(
			pivot.Position + Vector3.new(0, 4, 0),
			"+"
				.. tostring(recipe.servings)
				.. " 🍽️"
				.. (if bonus > 0 then "  ✨+" .. tostring(bonus) else ""),
			Color3.fromRGB(170, 235, 150)
		)
	end
	Remotes.event("Notify"):FireClient(player, {
		kind = "cook_collected",
		recipe = recipe.displayName,
		servings = recipe.servings,
		fresh = fresh,
		bonus = bonus,
	})
	if AnalyticsService then
		AnalyticsService:Track(player, "batch_collected", {
			recipe = cook.recipeId,
			fresh = fresh,
			bonus = bonus,
		})
		AnalyticsService:TrackOnce(player, "first_batch_collected", {})
	end
end

-- Manual Collect remote: validate, then hand the batch to finishCook. With
-- Kitchen.autoCollectCooks on, the 1s tick usually beats the player to it — this
-- stays for the flag-off ritual and is a harmless no-op if already collected.
local function handleCollectCook(player: Player, instanceId: unknown)
	if typeof(instanceId) ~= "string" then
		return
	end
	if not cookLimiter:check(player.UserId, os.clock()) then
		return
	end
	local data = DataService:GetProfile(player)
	if not data then
		return
	end
	local kitchen = kitchenOf(data)
	local cook = kitchen.cooks[instanceId]
	if not cook then
		return
	end
	local recipe = Recipes[cook.recipeId]
	if not recipe then -- config drift: refund nothing, just clear
		kitchen.cooks[instanceId] = nil
		DataService:Push(player)
		return
	end
	local duration = tonumber(cook.duration) or recipe.cookTime
	local now = os.time()
	local elapsed = now - cook.startedAt
	if elapsed < duration then
		Remotes.event("Notify"):FireClient(player, { kind = "error", reason = "not_ready" })
		return
	end
	finishCook(player, data, kitchen, instanceId :: string, cook, recipe, now, elapsed, duration)
end

-- ————— timers loop: keep stove billboards fresh, restore after rejoin —————

-- Buzz bleeds away at a fixed FRACTION per minute, so it settles where the
-- café's serving rate balances the decay instead of ratcheting to the cap and
-- staying there. See the long note in Config/Kitchen: without this Buzz is not a
-- measure of anything. Applied on the 1s tick, hence /60.
local function decayBuzz(player: Player, data: Types.PlayerData)
	if Kitchen.buzzDecayPerMinute <= 0 then
		return
	end
	local buzz = tonumber(data.buzz) or Kitchen.buzzStart
	if buzz <= 0 then
		return
	end
	local after = math.max(0, buzz - buzz * (Kitchen.buzzDecayPerMinute / 60))
	data.buzz = after
	-- Only repaint the sign when the DISPLAYED integer moves; this runs every
	-- second for every player and the sign is a world part.
	if math.floor(after) ~= math.floor(buzz) then
		CafeService:SetSignBuzz(player, after)
	end
end

local function tickTimers()
	for _, player in Players:GetPlayers() do
		local data = DataService:GetProfile(player)
		if data then
			decayBuzz(player, data)
			local kitchen = kitchenOf(data)
			for instanceId, cook in kitchen.cooks do
				local recipe = Recipes[cook.recipeId]
				if recipe then
					local duration = tonumber(cook.duration) or recipe.cookTime
					local remaining = duration - (os.time() - cook.startedAt)
					if remaining > 0 then
						local mins = math.floor(remaining / 60)
						local secs = remaining % 60
						local text = if mins > 0
							then string.format("%s %d:%02d", recipe.displayName, mins, secs)
							else string.format("%s %ds", recipe.displayName, secs)
						setCookVisuals(player, instanceId, "cooking", text)
					elseif Kitchen.autoCollectCooks then
						local now = os.time()
						finishCook(
							player,
							data,
							kitchen,
							instanceId,
							cook,
							recipe,
							now,
							now - cook.startedAt,
							duration
						)
					else
						setCookVisuals(player, instanceId, "ready", recipe.displayName .. " READY!")
					end
				end
			end
		end
	end
end

function KitchenService.Init(_self: any)
	DataService = ServiceRegistry.get("DataService")
	EconomyService = ServiceRegistry.get("EconomyService")
	CafeService = ServiceRegistry.get("CafeService")
	AnalyticsService = ServiceRegistry.get("AnalyticsService")
	GoalService = ServiceRegistry.get("GoalService")
	AssetLibraryService = ServiceRegistry.get("AssetLibraryService")
	StaffService = ServiceRegistry.get("StaffService")
	CafeOperationsService = ServiceRegistry.get("CafeOperationsService")
end

function KitchenService.Start(_self: any)
	Remotes.event("StartCook").OnServerEvent:Connect(handleStartCook)
	Remotes.event("CollectCook").OnServerEvent:Connect(handleCollectCook)

	task.spawn(function()
		while true do
			task.wait(1)
			local ok, err = pcall(tickTimers)
			if not ok then
				Log.warn("Kitchen timer tick failed:", err)
			end
		end
	end)

	-- On join: paint the sign with the persisted Buzz (stove billboards
	-- self-restore via the 1s timer loop).
	local function onJoin(player: Player)
		task.spawn(function()
			for _ = 1, 100 do
				if DataService:IsLoaded(player) then
					local data = DataService:GetProfile(player)
					if data then
						CafeService:SetSignBuzz(player, tonumber(data.buzz) or Kitchen.buzzStart)
					end
					break
				end
				task.wait(0.2)
			end
			-- Build the food shelves once the plot geometry exists: a fresh café
			-- shows every unlocked dish at x0 as a permanent wall display.
			for _ = 1, 50 do
				if CafeService:GetPlotOrigin(player) then
					refreshCounterDisplay(player)
					break
				end
				task.wait(0.2)
			end
		end)
	end
	for _, player in Players:GetPlayers() do
		onJoin(player)
	end
	Players.PlayerAdded:Connect(onJoin)

	Players.PlayerRemoving:Connect(function(player)
		cookLimiter:clear(player.UserId)
		nextAutomaticServeAt[player.UserId] = nil
	end)

	Log.info("KitchenService ready (cook-ahead loop)")
end

return KitchenService
