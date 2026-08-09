--!strict
-- Player data: load, reconcile, migrate, autosave, save-on-leave, BindToClose,
-- and cross-server SESSION LOCKING.
--
-- SCOPE NOTE: one DataStore key per user, with retries and a session lock. This
-- delivers the property ProfileStore is usually adopted for — one server owns a
-- save at a time — WITHOUT adopting the library, because swapping it in would
-- restructure load/reconcile/migrate wholesale and this file's failure semantics
-- are the most carefully tuned thing in the repo (see `saveBlocked`). The public
-- API (GetProfile/IsLoaded/Push) is still shaped so that swap stays internal.
--
-- THE STORED SHAPE CHANGED (2026-08-09):
--     { data = <profile>, lock = { jobId, placeId, heartbeat } }
-- Every save written before that date is a BARE profile. `SessionLock.unwrap`
-- handles both, and must keep doing so — dropping the legacy branch erases the
-- entire existing player base on first read.
--
-- If DataStore API access is unavailable (common in Studio until you enable
-- "Studio Access to API Services" on a published place), we fall back to an
-- in-memory store so the game is still fully testable locally.

local DataStoreService = game:GetService("DataStoreService")
local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")

local Shared = ReplicatedStorage.Shared
local Types = require(Shared.Types)
local Economy = require(Shared.Config.Economy)
local Recipes = require(Shared.Config.Recipes)
local Kitchen = require(Shared.Config.Kitchen)
local Operations = require(Shared.Config.Operations)
local Mischief = require(Shared.Config.Mischief)
local Persistence = require(Shared.Config.Persistence)
local InventoryMath = require(Shared.Utilities.InventoryMath)
local SessionLock = require(Shared.Utilities.SessionLock)
local Log = require(Shared.Utilities.Log)
local Remotes = require(Shared.Network.Remotes)

-- Identifies THIS server in a lock record. `game.JobId` is empty in Studio, so a
-- generated id stands in — otherwise two Studio sessions would look like the same
-- server to each other and neither would ever wait.
local SERVER_JOB_ID: string = if game.JobId ~= ""
	then game.JobId
	else "studio-" .. HttpService:GenerateGUID(false)

local SCHEMA_VERSION = 3

-- Environment prefix keeps DEV / STAGING / PROD data strictly separate.
-- Resolved at boot instead of hardcoded, for two reasons that both bite the
-- moment this place is published:
--   • a hardcoded "DEV" would file real, live players into the DEV store;
--   • worse, once the place IS published, a Studio playtest would otherwise
--     read and OVERWRITE production saves. Studio is therefore pinned to DEV.
local function environmentPrefix(): string
	-- Explicit override wins: set a string "Environment" attribute on the place
	-- (e.g. "STAGING") to point one build at its own store.
	local override = game:GetAttribute("Environment")
	if typeof(override) == "string" and override ~= "" then
		return string.upper(override)
	end
	if RunService:IsStudio() then
		return "DEV"
	end
	-- An unpublished server has no DataStore access at all; treat it as DEV.
	if game.PlaceId == 0 then
		return "DEV"
	end
	return "PROD"
end

local ENV_PREFIX = environmentPrefix()
local STORE_NAME = ENV_PREFIX .. "_PlayerProfiles_v1"

local DataService = {}
DataService.Name = "DataService"

local store: DataStore? = nil
local profiles: { [number]: Types.PlayerData } = {}
local loaded: { [number]: boolean } = {}
local loading: { [number]: boolean } = {}
-- Users whose save could NOT be read back from the DataStore. Their in-memory
-- profile is a blank default rather than their real progress, so every write
-- path must skip them — otherwise one failed GetAsync permanently erases an
-- account at the next autosave.
local saveBlocked: { [number]: boolean } = {}
-- Users whose session lock was taken by another server while we were playing.
-- Distinct from saveBlocked (the profile here is REAL, we simply no longer own
-- the right to write it) and kept separate purely so the logs say which happened.
-- Both must stop writes: two servers writing one key is the failure this exists
-- to prevent.
local lockLost: { [number]: boolean } = {}

local function writable(userId: number): boolean
	return not saveBlocked[userId] and not lockLost[userId]
end

local function starterStaff(): { Types.StaffMember }
	-- A brand-new café opens with only Barista + Waiter; Cook + Cleaner start
	-- LOCKED (hired = false) and are hired for coins in the Staff panel (A7).
	-- Existing saves keep whatever they had — migrate defaults legacy staff to
	-- hired = true, so no one loses a crew member.
	return {
		{
			id = "staff_barista_mia",
			typeId = "barista_mia",
			level = 1,
			experience = 0,
			hired = true,
		},
		{
			id = "staff_waiter_noah",
			typeId = "waiter_noah",
			level = 1,
			experience = 0,
			hired = true,
		},
		{ id = "staff_cook_sam", typeId = "cook_sam", level = 1, experience = 0, hired = false },
		{
			id = "staff_cleaner_pia",
			typeId = "cleaner_pia",
			level = 1,
			experience = 0,
			hired = false,
		},
	}
end

-- Spend a level-1 Barista's whole hourly budget on the two starter drinks, in
-- the same 3:1 espresso-to-tea shape the old hand-written default had.
--
-- Derived rather than written down because arrivals are capped at what the
-- kitchen PLANS to make: a plan that under-uses the budget silently throttles
-- demand, so a stale literal here reads as "the café is empty" and nothing in
-- the config points at the cause.
local function defaultProductionPlan(): { [string]: { [string]: number } }
	local budget = Kitchen.workMinutesBase
	local espressoMinutes = tonumber(Recipes.espresso.productionMinutes) or 1
	local teaMinutes = tonumber(Recipes.tea.productionMinutes) or 1.5
	-- Three quarters of the hour on espresso, the rest on tea.
	local espresso = math.max(1, math.floor(budget * 0.75 / espressoMinutes))
	local tea = math.max(1, math.floor(budget * 0.25 / teaMinutes))
	return {
		Barista = { espresso = espresso, tea = tea },
		Cook = {},
	}
end

local function defaultKitchen(): Types.KitchenState
	local now = os.time()
	local kitchen: Types.KitchenState = {
		cooks = {},
		stock = { espresso = 3, tea = 3 },
		lots = {},
		reservations = {},
		jobs = {},
		menu = { espresso = true, tea = true },
		targetStock = { espresso = 6, tea = 6 },
		priorities = { espresso = 1, tea = 1 },
		stats = { produced = 0, served = 0, spoiled = 0 },
		lastActiveAt = now,
		nextLotId = 0,
		nextReservationId = 0,
		nextJobId = 0,
	}
	InventoryMath.addLot(kitchen, "espresso", 3, now, now + Recipes.espresso.spoilTime)
	InventoryMath.addLot(kitchen, "tea", 3, now, now + Recipes.tea.spoilTime)
	return kitchen
end

local function defaultOperations(): Types.OperationsState
	local now = os.time()
	return {
		satisfaction = Operations.startingSatisfaction,
		cleanliness = Operations.startingCleanliness,
		staffCapacity = {
			Barista = Operations.startingStaffCapacity,
			Cook = Operations.startingStaffCapacity,
			Waiter = Operations.startingStaffCapacity,
			Cleaner = Operations.startingStaffCapacity,
		},
		lastSeenAt = now,
		lastDirtAt = now,
		lastOffline = nil,
	}
end

local function defaultProfile(): Types.PlayerData
	return {
		schemaVersion = SCHEMA_VERSION,
		coins = Economy.startingCoins,
		level = 1,
		experience = 0,
		reputation = Economy.startingReputation,
		cafeStars = 0,
		buzz = 10,
		expansionTier = 0,
		regulars = {},
		kitchen = defaultKitchen(),
		daily = { dateKey = "", goals = {}, streak = 0 },
		trophies = {},
		inventory = { table_round = 2, chair_wood = 4, plant_small = 1 },
		-- Starter pantry: generous so the café keeps cooking the moment ingredient
		-- enforcement (Kitchen.enforceIngredients) is turned on. Existing saves
		-- inherit this same seed via reconcile (it fills missing TOP-LEVEL keys).
		pantry = {
			coffee_beans = 40,
			milk = 20,
			tea_leaves = 30,
			sugar = 40,
			flour = 20,
			eggs = 15,
			butter = 12,
			bread = 12,
			cheese = 10,
			tomato = 10,
			ham = 10,
			berries = 8,
			lemon = 8,
			chocolate = 6,
		},
		-- Monetisation state (top-level maps → reconcile heals old saves).
		grantedReceipts = {},
		boosts = {},
		smellBombs = Mischief.startingBombs, -- Phase C-4b consumable (top-level → reconcile heals)
		-- Painted floor tiles + wall panels (B3). Empty = the default oak floor
		-- and cream walls.
		surfaces = { floor = {}, wall = {} },
		-- Exterior personalisation (B4). Empty = Config/Facade.defaults, which is
		-- the classic awning front every café has had until now.
		facade = {},
		ownedPasses = {},
		-- Neighbour friendships + per-day help anti-farm (Phase C §4a). Top-level
		-- maps → reconcile heals old saves; SocialService.socialOf heals sub-tables.
		social = { friendship = {}, helpLog = {}, lastGoodNeighbourDay = 0 },
		-- Seed kitchen sits a few cells into the room, clear of the front door
		-- lane (the facade door is centred on the plot's front wall).
		placedFurniture = {
			{
				-- Wide service counter (5 cells) across the kitchen front.
				instanceId = "seed_counter",
				catalogId = "counter",
				gridX = 4,
				gridY = 3,
				floor = 0,
				rotation = 0,
			},
			{
				-- Espresso machine sits ON the counter toward the owner-facing
				-- RIGHT end (low local X), rotated to face the room. Verified in
				-- Studio: facing into the café the player's right IS low local X,
				-- so gridX = 4 (local X 18) is correct — do not "flip" it.
				-- liftY is the machine's BOTTOM height above the floor; the
				-- counter's worktop measures 2.43 studs, so 2.43 rests it flush.
				-- (At the old 3.5 it floated 1.07 studs above the surface.)
				instanceId = "seed_coffee",
				catalogId = "coffee_machine",
				gridX = 4,
				gridY = 3,
				floor = 0,
				rotation = 1,
				liftY = 2.43,
			},
		},
		unlockedRecipes = { espresso = true, tea = true },
		recipeMastery = {},
		staff = starterStaff(),
		-- Default auto-production plan (used when Kitchen.useProductionPlan is on).
		-- DERIVED from the live budget, never hard-coded: this said 10 espresso +
		-- 3 tea, sized for the old 15 work-min/hr Barista, and was left behind when
		-- the budget went to 40 on 2026-08-06. A new café was therefore planning
		-- only 13.9 of its 40 minutes — and because arrivals are capped at what the
		-- KITCHEN PLANS to make, that quietly throttled demand to one customer
		-- every three and a half minutes. The production raise did nothing until
		-- this was fixed (caught by live test, not by any gate).
		productionPlan = defaultProductionPlan(),
		operations = defaultOperations(),
		settings = { musicVolume = 0.6, sfxVolume = 0.8, reducedEffects = false },
		stats = {
			customersServed = 0,
			totalCoinsEarned = 0,
			recipesCooked = 0,
			tutorialCompleted = false,
			tutorialStep = 0,
		},
	}
end

-- Fill any keys added since the profile was saved (forward-compatible).
local function reconcile(data: any): Types.PlayerData
	local base = defaultProfile()
	if typeof(data) ~= "table" then
		return base
	end
	for key, value in base :: any do
		if data[key] == nil then
			data[key] = value
		end
	end
	return data
end

-- Bump older schemas to the current one. Add branches as the schema evolves.
local function migrate(data: Types.PlayerData): Types.PlayerData
	local oldVersion = math.max(1, tonumber(data.schemaVersion) or 1)
	local now = os.time()
	local kitchen = (data :: any).kitchen
	if typeof(kitchen) ~= "table" then
		kitchen = defaultKitchen()
		local mutableData: any = data
		mutableData.kitchen = kitchen
	end
	kitchen.cooks = if typeof(kitchen.cooks) == "table" then kitchen.cooks else {}
	kitchen.stock = if typeof(kitchen.stock) == "table" then kitchen.stock else {}
	kitchen.lots = if typeof(kitchen.lots) == "table" then kitchen.lots else {}
	kitchen.reservations = {}
	kitchen.jobs = if typeof(kitchen.jobs) == "table" then kitchen.jobs else {}
	kitchen.menu = if typeof(kitchen.menu) == "table" then kitchen.menu else {}
	kitchen.targetStock = if typeof(kitchen.targetStock) == "table" then kitchen.targetStock else {}
	kitchen.priorities = if typeof(kitchen.priorities) == "table" then kitchen.priorities else {}
	kitchen.stats = if typeof(kitchen.stats) == "table"
		then kitchen.stats
		else { produced = 0, served = 0, spoiled = 0 }
	kitchen.stats.produced = math.max(0, tonumber(kitchen.stats.produced) or 0)
	kitchen.stats.served = math.max(0, tonumber(kitchen.stats.served) or 0)
	kitchen.stats.spoiled = math.max(0, tonumber(kitchen.stats.spoiled) or 0)
	kitchen.lastActiveAt = tonumber(kitchen.lastActiveAt) or now
	kitchen.nextLotId = math.max(0, tonumber(kitchen.nextLotId) or 0)
	kitchen.nextReservationId = math.max(0, tonumber(kitchen.nextReservationId) or 0)
	kitchen.nextJobId = math.max(0, tonumber(kitchen.nextJobId) or 0)

	local operations = (data :: any).operations
	if typeof(operations) ~= "table" then
		operations = defaultOperations()
		local mutableData: any = data
		mutableData.operations = operations
	end
	operations.satisfaction = math.clamp(
		tonumber(operations.satisfaction) or Operations.startingSatisfaction,
		0,
		Operations.maxSatisfaction
	)
	operations.cleanliness =
		math.clamp(tonumber(operations.cleanliness) or Operations.startingCleanliness, 0, 100)
	operations.staffCapacity = if typeof(operations.staffCapacity) == "table"
		then operations.staffCapacity
		else {}
	for _, role in { "Barista", "Cook", "Waiter", "Cleaner" } do
		operations.staffCapacity[role] = math.clamp(
			tonumber(operations.staffCapacity[role]) or Operations.startingStaffCapacity,
			0,
			Operations.staffCapacityMax
		)
	end
	operations.lastSeenAt = tonumber(operations.lastSeenAt) or now
	operations.lastDirtAt = tonumber(operations.lastDirtAt) or now
	if typeof(operations.lastOffline) ~= "table" then
		operations.lastOffline = nil
	end

	-- Pantry (ingredient stock) is a top-level map, so reconcile already fills
	-- it for saves that predate the field; this guard is purely defensive
	-- against a corrupt value and floors/drops anything non-numeric or <= 0.
	local pantry = (data :: any).pantry
	if typeof(pantry) ~= "table" then
		pantry = {}
		local mutableData: any = data
		mutableData.pantry = pantry
	end
	for item, qty in pantry do
		local n = tonumber(qty)
		if n == nil or n <= 0 then
			pantry[item] = nil
		else
			pantry[item] = math.floor(n)
		end
	end

	-- Smell-bomb count is a top-level number (reconcile fills it for old saves);
	-- this guard just floors/clamps a corrupt value. Phase C-4b.
	local mutableBombs: any = data
	mutableBombs.smellBombs = math.max(0, math.floor(tonumber(mutableBombs.smellBombs) or 0))

	-- Painted surfaces (B3). reconcile fills the top-level key, but the two
	-- sub-tables need healing themselves — same pattern as socialOf/kitchenOf.
	local mutableSurfaces: any = data
	if typeof(mutableSurfaces.surfaces) ~= "table" then
		mutableSurfaces.surfaces = { floor = {}, wall = {} }
	end
	if typeof(mutableSurfaces.surfaces.floor) ~= "table" then
		mutableSurfaces.surfaces.floor = {}
	end
	if typeof(mutableSurfaces.surfaces.wall) ~= "table" then
		mutableSurfaces.surfaces.wall = {}
	end

	-- Exterior style (B4). A sparse or missing table is fine — Facade.resolve
	-- fills each axis from the defaults — so this only guards the type.
	local mutableFacade: any = data
	if typeof(mutableFacade.facade) ~= "table" then
		mutableFacade.facade = {}
	end

	-- Heal staff: legacy members predate the `hired` flag, so default them to
	-- hired (their NPCs were already active). reconcile can't reach array elements.
	local staffList = (data :: any).staff
	if typeof(staffList) == "table" then
		for _, member in staffList do
			if typeof(member) == "table" then
				member.level = math.max(1, math.floor(tonumber(member.level) or 1))
				member.experience = math.max(0, tonumber(member.experience) or 0)
				if typeof(member.hired) ~= "boolean" then
					member.hired = true
				end
			end
		end
	end

	-- productionPlan is a top-level map (reconcile fills it from defaultProfile);
	-- this guard just ensures it is a table before the scheduler reads it.
	if typeof((data :: any).productionPlan) ~= "table" then
		(data :: any).productionPlan = {}
	end

	-- Schema 1 stored only a number. Convert it into a fresh timestamped lot so
	-- existing players keep every serving when the perishable system arrives.
	if oldVersion < 2 then
		for recipeId, count in kitchen.stock do
			local recipe = Recipes[recipeId]
			local existing = InventoryMath.count(kitchen, recipeId, now)
			if recipe and typeof(count) == "number" and count > 0 and existing <= 0 then
				InventoryMath.addLot(kitchen, recipeId, count, now, now + recipe.spoilTime)
			end
		end
		local mutableData: any = data
		mutableData.staff = starterStaff()
	end

	local menuCount = 0
	for recipeId, enabled in kitchen.menu do
		if enabled == true and data.unlockedRecipes[recipeId] == true and Recipes[recipeId] then
			menuCount += 1
		else
			kitchen.menu[recipeId] = nil
		end
	end
	local orderedUnlocked = {}
	for recipeId, unlocked in data.unlockedRecipes do
		if unlocked == true and Recipes[recipeId] then
			table.insert(orderedUnlocked, recipeId)
		end
	end
	table.sort(orderedUnlocked, function(a, b)
		local left = Recipes[a]
		local right = Recipes[b]
		if left.requiredLevel == right.requiredLevel then
			return left.displayName < right.displayName
		end
		return left.requiredLevel < right.requiredLevel
	end)
	for _, recipeId in orderedUnlocked do
		if menuCount >= Kitchen.maxMenuSlots then
			break
		end
		if kitchen.menu[recipeId] ~= true then
			kitchen.menu[recipeId] = true
			menuCount += 1
		end
	end
	for recipeId, recipe in Recipes do
		if kitchen.targetStock[recipeId] == nil then
			kitchen.targetStock[recipeId] = math.clamp(
				recipe.productionYield * Kitchen.defaultTargetBatches,
				Kitchen.minTargetStock,
				Kitchen.maxTargetStock
			)
		end
		if kitchen.priorities[recipeId] == nil then
			kitchen.priorities[recipeId] = 1
		end
	end
	data.schemaVersion = SCHEMA_VERSION
	return data
end

local function keyFor(userId: number): string
	return "user_" .. userId
end

-- Returns the profile plus whether it is SAFE TO SAVE.
--
-- The second return is the important one. When a GetAsync never succeeds we
-- hand back a default profile so the player can still play, but that default is
-- NOT their save — it is a blank. Writing it back would destroy a real account
-- on nothing worse than a transient DataStore blip, so the caller marks the
-- user save-blocked for the rest of the session instead.
-- Read the save AND claim the session lock in one atomic UpdateAsync, so two
-- servers cannot both come away believing they own it. A plain GetAsync followed
-- by a write has a window between them, and that window is the whole bug.
--
-- Returns (profile, safeToSave). `safeToSave` false still lets the player play —
-- on a blank profile, with writing off — which is the existing contract and the
-- reason a transient DataStore blip cannot erase an account.
local function loadAsync(userId: number): (Types.PlayerData, boolean)
	local activeStore = store
	if not activeStore then
		-- No DataStore at all (unpublished place, or API access off). There is
		-- nothing on disk to clobber, so in-memory play is safe.
		return defaultProfile(), true
	end

	local hardFailures = 0
	local waited = 0
	-- Bounded by decide(): once `waited` reaches maxWaitSeconds it returns "steal"
	-- rather than "wait", so this terminates even against a lock nobody releases.
	local maxAttempts = math.ceil(Persistence.maxWaitSeconds / Persistence.retryDelaySeconds) + 3

	for _ = 1, maxAttempts do
		local claimed = false
		local stored: any = nil
		local ok, err = pcall(function()
			activeStore:UpdateAsync(keyFor(userId), function(raw)
				local existing, lock = SessionLock.unwrap(raw)
				local now = os.time()
				if Persistence.sessionLocking then
					local decision = SessionLock.decide(lock, SERVER_JOB_ID, now, waited)
					if decision == "wait" then
						-- Returning nil CANCELS the write, so a wait costs nothing
						-- and leaves the incumbent's lock exactly as it was.
						return nil
					end
					if decision == "steal" then
						Log.warn(
							"Session lock for",
							userId,
							"held by",
							lock and lock.jobId,
							"- taking it after",
							waited,
							"s. That server's next save will be refused."
						)
					end
				end
				claimed = true
				stored = existing
				-- Always written as an envelope, even with locking off, so the
				-- stored shape does not depend on a runtime flag.
				local newLock = if Persistence.sessionLocking
					then SessionLock.newLock(SERVER_JOB_ID, game.PlaceId, now)
					else nil
				return SessionLock.wrap(existing, newLock)
			end)
		end)

		if ok and claimed then
			if stored == nil then
				return defaultProfile(), true -- genuinely a first-time player
			end
			return migrate(reconcile(stored)), true
		end

		if not ok then
			hardFailures += 1
			Log.warn("Load attempt", hardFailures, "failed for", userId, err)
			if hardFailures >= 3 then
				break
			end
			task.wait(2)
		else
			-- Held by a live server. Almost always a player hopping servers, which
			-- resolves as soon as the old one runs its leave handler.
			task.wait(Persistence.retryDelaySeconds)
			waited += Persistence.retryDelaySeconds
		end
	end

	Log.warn(
		"Could not load or claim",
		userId,
		"- SAVING DISABLED for this session so the existing save is not overwritten"
	)
	return defaultProfile(), false
end

-- `release` clears the lock as part of the same write, so leaving is one
-- DataStore call rather than a save followed by a release.
local function saveAsync(userId: number, release: boolean?)
	local activeStore = store
	local data = profiles[userId]
	if not activeStore or not data then
		return
	end
	if not writable(userId) then
		-- Either we never read this user's real save (`data` is a blank default
		-- and writing it would wipe their account), or another server owns the
		-- lock now and writing would clobber a live session.
		return
	end
	local lostIt = false
	local ok, err = pcall(function()
		activeStore:UpdateAsync(keyFor(userId), function(raw)
			if not Persistence.sessionLocking then
				return SessionLock.wrap(data, nil)
			end
			local _, lock = SessionLock.unwrap(raw)
			if not SessionLock.canSave(lock, SERVER_JOB_ID) then
				-- THE rule the design rests on: the loser of a race never writes.
				lostIt = true
				return nil
			end
			-- Re-stamping the heartbeat is what keeps this lock from going stale;
			-- it rides along on the autosave rather than costing its own write.
			local newLock = if release
				then nil
				else SessionLock.newLock(SERVER_JOB_ID, game.PlaceId, os.time())
			return SessionLock.wrap(data, newLock)
		end)
	end)
	if lostIt then
		lockLost[userId] = true
		Log.warn(
			"Session lock for",
			userId,
			"was taken by another server - SAVING DISABLED for this session.",
			"Their progress is safe on the server that holds it."
		)
		return
	end
	if not ok then
		Log.warn("Save failed for", userId, err)
	end
end

function DataService.GetProfile(_self: any, player: Player): Types.PlayerData?
	return profiles[player.UserId]
end

function DataService.IsLoaded(_self: any, player: Player): boolean
	return loaded[player.UserId] == true
end

-- Push the current snapshot to the owning client (call after any mutation).
function DataService.Push(_self: any, player: Player)
	local data = profiles[player.UserId]
	if data then
		Remotes.event("ProfileUpdated"):FireClient(player, data)
	end
end

local function onPlayerAdded(player: Player)
	-- Idempotent: PlayerAdded + the GetPlayers() catch-up loop must not both load.
	if loading[player.UserId] or loaded[player.UserId] then
		return
	end
	loading[player.UserId] = true
	local data, safeToSave = loadAsync(player.UserId)
	-- loadAsync YIELDS — a GetAsync, and up to 3 attempts with 2s waits between
	-- them on failure, so this coroutine can be parked here for seconds. If the
	-- player left while we were away, onPlayerRemoving has ALREADY run and
	-- cleared its tables. Storing the profile now would leave a ghost entry that
	-- no future leave event ever cleans up, and the 60s autosave loop would keep
	-- writing that stale snapshot over their real save for the life of the
	-- server. Drop it instead.
	if player.Parent == nil then
		loading[player.UserId] = nil
		Log.info("Profile load finished after", player.Name, "already left - discarded")
		return
	end
	profiles[player.UserId] = data
	saveBlocked[player.UserId] = not safeToSave
	loaded[player.UserId] = true
	if safeToSave then
		Log.info("Profile ready for", player.Name)
	else
		Log.warn(
			"Profile UNREADABLE for",
			player.Name,
			"- playing on a blank profile, saving is OFF"
		)
	end
	Remotes.event("ProfileUpdated"):FireClient(player, data)
end

local function onPlayerRemoving(player: Player)
	local data = profiles[player.UserId]
	if data and typeof(data.kitchen) == "table" then
		data.kitchen.lastActiveAt = os.time()
	end
	if data and typeof((data :: any).operations) == "table" then
		(data :: any).operations.lastSeenAt = os.time()
	end
	-- Release the lock with the final save. Without this every server hop would
	-- wait out `maxWaitSeconds` before the player could load on the new server.
	saveAsync(player.UserId, true)
	profiles[player.UserId] = nil
	loaded[player.UserId] = nil
	loading[player.UserId] = nil
	saveBlocked[player.UserId] = nil
	lockLost[player.UserId] = nil
end

function DataService.Init(_self: any)
	local ok, result = pcall(function()
		return DataStoreService:GetDataStore(STORE_NAME)
	end)
	if ok then
		store = result
		Log.info("DataService bound to DataStore:", STORE_NAME)
	else
		store = nil
		Log.warn("DataStore unavailable - running IN-MEMORY (no persistence).", result)
	end

	Remotes.func("RequestProfile").OnServerInvoke = function(player: Player)
		return profiles[player.UserId]
	end

	-- The autosave IS the lock heartbeat, so the two intervals are coupled even
	-- though they live in different config files. If autosave is ever raised past
	-- the stale window, live servers start looking dead to each other and stealing
	-- locks from healthy sessions — silently. Shout at boot rather than let that
	-- be discovered from lost progress. (tests/SessionLock.spec pins it too.)
	if Persistence.sessionLocking then
		if Persistence.staleAfterSeconds <= Economy.autosaveIntervalSeconds then
			Log.warn(
				"PERSISTENCE MISCONFIGURED: staleAfterSeconds",
				Persistence.staleAfterSeconds,
				"<= autosaveIntervalSeconds",
				Economy.autosaveIntervalSeconds,
				"- healthy servers will look dead and steal each other's locks."
			)
		end
		Log.info(
			"DataService session locking ON (job",
			SERVER_JOB_ID,
			"stale after",
			Persistence.staleAfterSeconds .. "s)"
		)
	else
		Log.warn("DataService session locking is OFF - two servers can write one save.")
	end
end

function DataService.Start(_self: any)
	for _, player in Players:GetPlayers() do
		task.spawn(onPlayerAdded, player)
	end
	Players.PlayerAdded:Connect(onPlayerAdded)
	Players.PlayerRemoving:Connect(onPlayerRemoving)

	task.spawn(function()
		while true do
			task.wait(Economy.autosaveIntervalSeconds)
			for userId in profiles do
				saveAsync(userId)
			end
		end
	end)

	game:BindToClose(function()
		if RunService:IsStudio() then
			return
		end
		-- Release on shutdown too: a server closing cleanly must not leave locks
		-- behind for the next server to wait out.
		for userId in profiles do
			task.spawn(saveAsync, userId, true)
		end
		task.wait(3)
	end)
end

return DataService
