--!strict
-- Builds the neighbourhood street of café BUILDINGS, assigns one plot per
-- player, renders their saved furniture, and teleports them in. Each plot
-- exposes a local origin CFrame that the grid system uses for placement.
--
-- S2 architecture (2026-07-16): a café is a real building —
--   • FRONT FACADE with windows and an auto-door that swings open when any
--     player/customer/staff approaches and closes behind them (the door is
--     the only way in and out; walls are too tall to jump).
--   • TIERED INTERIOR: floor area starts at 3x the original and deepens with
--     PlayerData.expansionTier (buy-land flow lands in S4; the geometry,
--     data field and rebuild path already work — see RefreshTier).
--   • PRIVATE GARDEN behind the café: fenced grass with a gate off the back
--     wall. Buying land converts garden depth into interior depth.
-- Static parts (facade, sign, awning) build once; the tier-dependent "Shell"
-- (floors, side/back walls, garden) rebuilds on claim/expand/release.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local Lighting = game:GetService("Lighting")
local TweenService = game:GetService("TweenService")
local TextService = game:GetService("TextService")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage.Shared
local Grid = require(Shared.Utilities.Grid)
local Scenery = require(Shared.Config.Scenery)
local Graphics = require(Shared.Config.Graphics)
local World = require(Shared.Config.World)
local Products = require(Shared.Config.Products)
local EconomyConfig = require(Shared.Config.Economy)
local RateLimiter = require(Shared.Utilities.RateLimiter)
local Log = require(Shared.Utilities.Log)
local Remotes = require(Shared.Network.Remotes)

local ServiceRegistry = require(script.Parent.Parent.ServiceRegistry)
local NpcNav = require(script.Parent.Parent.NpcNav)

local CafeService = {}
CafeService.Name = "CafeService"

local DataService: any
local BuildService: any
local AssetLibraryService: any
local KitchenService: any
local AnalyticsService: any

local NUM_PLOTS = World.plotCount
local PLOTS_PER_ROW = World.plotsPerRow
local PLOT_SPACING = Grid.PLOT_WIDTH * Grid.CELL_SIZE + World.plotGap

-- The street is two facing rows and plotOriginFor wraps its column modulo
-- plotsPerRow, so a plotCount above plotsPerRow * 2 would silently place a
-- second café on top of an existing one and hand two players the same building.
-- Fail loudly at boot instead.
assert(
	NUM_PLOTS == PLOTS_PER_ROW * 2,
	string.format(
		"World.plotCount (%d) must equal plotsPerRow * 2 (%d) — see Config/World.luau",
		NUM_PLOTS,
		PLOTS_PER_ROW * 2
	)
)

local WALL_H = World.wallHeight
local DOOR_W = World.doorWidth
local DOOR_H = World.doorHeight
local GATE_W = World.gateWidth
local KITCHEN_W = World.kitchenWidthCells * Grid.CELL_SIZE
local KITCHEN_D = World.kitchenDepthCells * Grid.CELL_SIZE
local KITCHEN_DIVIDER_H = World.kitchenDividerHeight
local KITCHEN_PASS_W = 3 * Grid.CELL_SIZE

-- Saturated, sunny cafe palette shared by the shell and facade.
local CORAL = Color3.fromRGB(232, 82, 67)
-- Warm plaster for every wall (interior + facade) — replaces the harsh orange
-- the owner disliked (2026-07-19). CORAL stays for the red awning accent only.
local WALL = Color3.fromRGB(224, 206, 176)
local HONEY_OAK = Color3.fromRGB(212, 151, 76)
local CREAM = Color3.fromRGB(255, 244, 216)
local TEAL = Color3.fromRGB(48, 151, 143)
local GOLD = Color3.fromRGB(243, 174, 55)

-- Total plot depth in studs: max interior + the garden strip that always remains.
local TOTAL_DEPTH = Grid.PLOT_DEPTH * Grid.CELL_SIZE + World.gardenMinDepth

local function tierDepthCells(tier: number): number
	return World.interiorDepthTiers[math.clamp(tier + 1, 1, #World.interiorDepthTiers)]
end

-- Two rows of cafés face each other across a boulevard. Row 0 fronts -Z;
-- row 1 is rotated 180° so its fronts face +Z toward the same street. All
-- plot internals are origin-relative, so rotation Just Works everywhere.
local function plotOriginFor(index: number): CFrame
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local row = if index <= PLOTS_PER_ROW then 0 else 1
	local col = (index - 1) % PLOTS_PER_ROW
	if row == 0 then
		return CFrame.new(col * PLOT_SPACING, 0, 0)
	end
	return CFrame.new(col * PLOT_SPACING + width, 0, -World.boulevardWidth)
		* CFrame.Angles(0, math.rad(180), 0)
end

type Plot = {
	index: number,
	origin: CFrame,
	model: Model,
	furnitureFolder: Folder,
	ownerLabel: TextLabel,
	ownerUserId: number?,
	shutter: Model?,
	shell: Model?,
	tier: number,
}

local plots: { Plot } = {}
local plotByUser: { [number]: Plot } = {}

-- ————— auto-doors —————

type Door = {
	leaf: BasePart,
	closedCf: CFrame,
	openCf: CFrame,
	isOpen: boolean,
}

local doors: { [string]: Door } = {}

-- A swinging door leaf. NEVER collidable — a door must never trap anyone —
-- and the wall gap it fills is what the pathfinding navmesh routes through.
local function makeDoor(
	key: string,
	parent: Instance,
	cf: CFrame,
	w: number,
	h: number,
	color: Color3,
	openDeg: number
): BasePart
	local leaf = Instance.new("Part")
	leaf.Name = "DoorLeaf"
	leaf.Anchored = true
	leaf.CanCollide = false
	leaf.CanQuery = false
	leaf.Size = Vector3.new(w, h, 0.35)
	leaf.CFrame = cf
	leaf.Color = color
	leaf.Material = Enum.Material.Wood
	leaf.Parent = parent

	-- Handle detail so the leaf reads as a door, not a plank.
	local handle = Instance.new("Part")
	handle.Name = "DoorHandle"
	handle.Anchored = true
	handle.CanCollide = false
	handle.CanQuery = false
	handle.Shape = Enum.PartType.Ball
	handle.Size = Vector3.new(0.4, 0.4, 0.4)
	handle.Color = Color3.fromRGB(220, 190, 120)
	handle.Material = Enum.Material.Metal
	handle.CFrame = cf * CFrame.new(w / 2 - 0.5, -0.2, -0.3)
	handle.Parent = leaf
	local weld = Instance.new("WeldConstraint")
	weld.Part0 = leaf
	weld.Part1 = handle
	weld.Parent = leaf
	handle.Anchored = false

	local hinge = cf * CFrame.new(-w / 2, 0, 0)
	doors[key] = {
		leaf = leaf,
		closedCf = cf,
		openCf = hinge * CFrame.Angles(0, math.rad(openDeg), 0) * CFrame.new(w / 2, 0, 0),
		isOpen = false,
	}
	return leaf
end

local function setDoorOpen(door: Door, open: boolean)
	if door.isOpen == open or door.leaf.Parent == nil then
		return
	end
	door.isOpen = open
	TweenService:Create(
		door.leaf,
		TweenInfo.new(0.45, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ CFrame = if open then door.openCf else door.closedCf }
	):Play()
end

-- Anyone near a door opens it: players, customers, staff, and the ambient
-- street pedestrians (otherwise a passer-by walks into a shut door).
local function collectCharacterPositions(): { Vector3 }
	local positions: { Vector3 } = {}
	for _, player in Players:GetPlayers() do
		local hrp = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
		if hrp and hrp:IsA("BasePart") then
			table.insert(positions, hrp.Position)
		end
	end
	for _, folderName in { "Customers", "Staff", "Pedestrians" } do
		local folder = workspace:FindFirstChild(folderName)
		if folder then
			for _, npc in folder:GetChildren() do
				if npc:IsA("Model") then
					local root = npc:FindFirstChild("HumanoidRootPart")
					if root and root:IsA("BasePart") then
						table.insert(positions, root.Position)
					end
				end
			end
		end
	end
	return positions
end

local function tickDoors()
	local positions = collectCharacterPositions()
	for key, door in doors do
		if door.leaf.Parent == nil then
			doors[key] = nil
		else
			local centre = door.closedCf.Position
			local near = false
			for _, pos in positions do
				local flat = (pos - centre) * Vector3.new(1, 0, 1)
				if flat.Magnitude < 9 then
					near = true
					break
				end
			end
			setDoorOpen(door, near)
		end
	end
end

-- ————— indoor movement —————

type JumpState = {
	humanoid: Humanoid,
	jumpHeight: number,
	jumpPower: number,
	limited: boolean,
}

local jumpStates: { [Player]: JumpState } = {}
local worldSafetyCenter: Vector3? = nil
local worldSafetySize: Vector3? = nil

local function isInsideRestaurant(position: Vector3): boolean
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	for _, plot in plots do
		local localPosition = plot.origin:PointToObjectSpace(position)
		local depth = tierDepthCells(math.max(plot.tier, 0)) * Grid.CELL_SIZE
		if
			localPosition.X > 0.5
			and localPosition.X < width - 0.5
			and localPosition.Z > 0.5
			and localPosition.Z < depth - 0.5
			and localPosition.Y > -2
			and localPosition.Y < WALL_H + 8
		then
			return true
		end
	end
	return false
end

-- Keep normal street movement, but use a gentler jump while a player is in
-- any restaurant. This lets the walls stay at a welcoming human scale while
-- preventing counter/shelf-assisted vaults over them.
local function tickIndoorJumpLimits()
	for _, player in Players:GetPlayers() do
		local character = player.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if humanoid and root and root:IsA("BasePart") then
			local state = jumpStates[player]
			if not state or state.humanoid ~= humanoid then
				state = {
					humanoid = humanoid,
					jumpHeight = humanoid.JumpHeight,
					jumpPower = humanoid.JumpPower,
					limited = false,
				}
				jumpStates[player] = state
			end

			local inside = isInsideRestaurant(root.Position)
			if inside and not state.limited then
				humanoid.JumpHeight = World.indoorJumpHeight
				humanoid.JumpPower = World.indoorJumpPower
				humanoid:SetAttribute("CafeIndoorJumpLimited", true)
				state.limited = true
			elseif not inside and state.limited then
				humanoid.JumpHeight = state.jumpHeight
				humanoid.JumpPower = state.jumpPower
				humanoid:SetAttribute("CafeIndoorJumpLimited", nil)
				state.limited = false
			end
		end
	end
end

-- Invisible city walls plus a recovery watchdog keep players in the playable
-- neighbourhood. Falling or somehow crossing a wall returns them safely to
-- their own front door instead of killing or resetting their character.
local function tickWorldSafety()
	local centre = worldSafetyCenter
	local size = worldSafetySize
	if not centre or not size then
		return
	end
	for _, player in Players:GetPlayers() do
		local plot = plotByUser[player.UserId]
		local character = player.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if plot and root and root:IsA("BasePart") then
			local outside = math.abs(root.Position.X - centre.X)
					> size.X / 2 + World.mapSafetyMargin
				or math.abs(root.Position.Z - centre.Z) > size.Z / 2 + World.mapSafetyMargin
				or root.Position.Y < -18
			if outside then
				local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
				local standAt = (plot.origin * CFrame.new(width * World.doorCenterFrac, 4, -8)).Position
				local lookAt = (plot.origin * CFrame.new(width / 2, 4, 10)).Position
				root.AssemblyLinearVelocity = Vector3.zero
				root.CFrame = CFrame.lookAt(standAt, lookAt)
			end
		end
	end
end

-- ————— part helper —————

local function makePart(
	name: string,
	size: Vector3,
	cframe: CFrame,
	color: Color3,
	parent: Instance,
	material: Enum.Material?
): Part
	local part = Instance.new("Part")
	part.Name = name
	part.Anchored = true
	part.Size = size
	part.CFrame = cframe
	part.Color = color
	part.Material = material or Enum.Material.SmoothPlastic
	part.Parent = parent
	return part
end

local function applyTopTexture(part: BasePart, content: string, tileU: number, tileV: number)
	local texture = Instance.new("Texture")
	texture.Name = "ApprovedSurface"
	texture.Face = Enum.NormalId.Top
	texture.Texture = content
	texture.StudsPerTileU = tileU
	texture.StudsPerTileV = tileV
	texture.Parent = part
end

local function makeWindow(parent: Instance, cf: CFrame)
	makePart("WindowFrame", Vector3.new(5, 3.6, 0.4), cf, CREAM, parent)
	local glass = makePart(
		"WindowGlass",
		Vector3.new(4.2, 2.8, 0.3),
		cf * CFrame.new(0, 0, -0.07),
		Color3.fromRGB(170, 210, 230),
		parent,
		Enum.Material.Glass
	)
	glass.Transparency = 0.15
	glass.CanCollide = false
end

-- ————— tier-dependent shell: floors, side/back walls, garden —————

local function rebuildShell(plot: Plot, tier: number)
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local depthCells = tierDepthCells(tier)
	local depth = depthCells * Grid.CELL_SIZE
	local origin = plot.origin

	-- Where the INTERIOR actually ends, published for clients. Anything asking
	-- "is this position inside the café?" needs this and not Grid.PLOT_DEPTH:
	-- that constant is the MAXIMUM expansion (32 cells / 128 studs) and so
	-- swallows the whole garden. The wall-fade rule read it and concluded a
	-- player standing in their garden was indoors, then faded the back wall away
	-- from under them (owner screenshot, 2026-08-03).
	plot.model:SetAttribute("interiorDepthCells", depthCells)

	doors["G" .. plot.index] = nil
	if plot.shell then
		plot.shell:Destroy()
	end
	local shell = Instance.new("Model")
	shell.Name = "Shell"

	-- Warm oak interior floor (tier-sized), grass garden behind it.
	local floor = makePart(
		"Floor",
		Vector3.new(width, 1, depth),
		origin * CFrame.new(width / 2, -0.5, depth / 2),
		HONEY_OAK,
		shell,
		Enum.Material.WoodPlanks
	)
	applyTopTexture(floor, Graphics.Surfaces.WoodFloor, 16, 16)
	makePart(
		"GardenFloor",
		Vector3.new(width, 1, TOTAL_DEPTH - depth),
		origin * CFrame.new(width / 2, -0.5, (depth + TOTAL_DEPTH) / 2),
		Color3.fromRGB(112, 152, 88),
		shell,
		Enum.Material.Grass
	)

	-- Front-right open kitchen: an L-shaped waist-high counter closes the
	-- former empty shortcut off from dining traffic. The final 3-cell section
	-- is the dish pass used by the cook/barista and waiter choreography.
	local dividerColor = CREAM
	local counterColor = GOLD
	local function divider(name: string, size: Vector3, cf: CFrame)
		makePart(name, size, cf, dividerColor, shell)
		makePart(
			name .. "Top",
			Vector3.new(size.X + 0.35, 0.35, size.Z + 0.35),
			cf * CFrame.new(0, size.Y / 2 + 0.175, 0),
			counterColor,
			shell,
			Enum.Material.Wood
		)
	end
	divider(
		"KitchenDivider",
		Vector3.new(0.8, KITCHEN_DIVIDER_H, KITCHEN_D),
		origin * CFrame.new(KITCHEN_W, KITCHEN_DIVIDER_H / 2, KITCHEN_D / 2)
	)
	local backDividerW = KITCHEN_W - KITCHEN_PASS_W
	divider(
		"KitchenDivider",
		Vector3.new(backDividerW, KITCHEN_DIVIDER_H, 0.8),
		origin * CFrame.new(backDividerW / 2, KITCHEN_DIVIDER_H / 2, KITCHEN_D)
	)
	divider(
		"KitchenPass",
		Vector3.new(KITCHEN_PASS_W, KITCHEN_DIVIDER_H, 0.8),
		origin * CFrame.new(KITCHEN_W - KITCHEN_PASS_W / 2, KITCHEN_DIVIDER_H / 2, KITCHEN_D)
	)
	for _, plateX in { KITCHEN_W - KITCHEN_PASS_W + 2, KITCHEN_W - 2 } do
		local plate = makePart(
			"PassPlate",
			Vector3.new(0.18, 1.5, 1.5),
			origin
				* CFrame.new(plateX, KITCHEN_DIVIDER_H + 0.35, KITCHEN_D)
				* CFrame.Angles(0, 0, math.rad(90)),
			Color3.fromRGB(250, 248, 240),
			shell,
			Enum.Material.SmoothPlastic
		)
		plate.Shape = Enum.PartType.Cylinder
		plate.CanCollide = false
	end

	-- Side walls run the interior only; the garden gets picket fences.
	makePart(
		"WallLeft",
		Vector3.new(1, WALL_H, depth),
		origin * CFrame.new(0, WALL_H / 2, depth / 2),
		WALL,
		shell
	)
	makePart(
		"WallRight",
		Vector3.new(1, WALL_H, depth),
		origin * CFrame.new(width, WALL_H / 2, depth / 2),
		WALL,
		shell
	)

	-- Back wall with a garden gate gap in the middle + interior windows.
	local gateL = width / 2 - GATE_W / 2
	local gateR = width / 2 + GATE_W / 2
	makePart(
		"WallBack",
		Vector3.new(gateL, WALL_H, 1),
		origin * CFrame.new(gateL / 2, WALL_H / 2, depth),
		WALL,
		shell
	)
	makePart(
		"WallBack",
		Vector3.new(width - gateR, WALL_H, 1),
		origin * CFrame.new(gateR + (width - gateR) / 2, WALL_H / 2, depth),
		WALL,
		shell
	)
	makePart(
		"WallBack",
		Vector3.new(GATE_W, WALL_H - 6.5, 1),
		origin * CFrame.new(width / 2, 6.5 + (WALL_H - 6.5) / 2, depth),
		WALL,
		shell
	)
	for _, fx in { 0.22, 0.78 } do
		makeWindow(shell, origin * CFrame.new(width * fx, 4.6, depth - 0.55))
	end

	-- Garden gate (auto-door, swings into the garden).
	makeDoor(
		"G" .. plot.index,
		shell,
		origin * CFrame.new(width / 2, 3.2, depth),
		GATE_W - 0.3,
		6.3,
		Color3.fromRGB(112, 78, 55),
		100
	)

	-- Picket fence around the garden (low — players can hop it, NPCs won't path over).
	local fenceColor = CREAM
	local gardenDepth = TOTAL_DEPTH - depth
	local function fenceRun(centerCf: CFrame, length: number, alongX: boolean)
		for _, y in { 0.9, 2 } do
			makePart(
				"FenceRail",
				if alongX then Vector3.new(length, 0.3, 0.25) else Vector3.new(0.25, 0.3, length),
				centerCf * CFrame.new(0, y, 0),
				fenceColor,
				shell,
				Enum.Material.Wood
			)
		end
		local posts = math.max(2, math.floor(length / 8))
		for i = 0, posts do
			local along = -length / 2 + (length / posts) * i
			makePart(
				"FencePost",
				Vector3.new(0.45, 2.6, 0.45),
				centerCf * CFrame.new(if alongX then along else 0, 1.3, if alongX then 0 else along),
				fenceColor,
				shell,
				Enum.Material.Wood
			)
		end
		local boundary = makePart(
			"GardenBoundary",
			if alongX
				then Vector3.new(length, World.gardenBoundaryHeight, 0.35)
				else Vector3.new(0.35, World.gardenBoundaryHeight, length),
			centerCf * CFrame.new(0, World.gardenBoundaryHeight / 2, 0),
			fenceColor,
			shell
		)
		boundary.Transparency = 1
		boundary.CanQuery = false
		boundary.CanTouch = false
	end
	fenceRun(origin * CFrame.new(0, 0, depth + gardenDepth / 2), gardenDepth, false)
	fenceRun(origin * CFrame.new(width, 0, depth + gardenDepth / 2), gardenDepth, false)
	fenceRun(origin * CFrame.new(width / 2, 0, TOTAL_DEPTH), width, true)

	-- Garden charm: stone path from the gate, then the owner's Creator Store
	-- dressing (trees/flowers/hedges/bench/lantern) when loaded — procedural
	-- tree + flower beds as the fallback.
	for i = 1, 3 do
		makePart(
			"GardenPath",
			Vector3.new(2.6, 0.2, 2),
			origin * CFrame.new(width / 2, 0.1, depth + i * 3 - 1),
			Color3.fromRGB(190, 180, 165),
			shell,
			Enum.Material.Slate
		)
	end

	-- Drop a world-decor clone with its bounding box resting on the floor.
	local function placeWorld(key: string, localX: number, localZ: number, yaw: number?): boolean
		local m: Model? = if AssetLibraryService then AssetLibraryService:GetWorld(key) else nil
		if not m then
			return false
		end
		m.Name = "Garden_" .. key
		local _, size = m:GetBoundingBox()
		local worldCf = origin * CFrame.new(localX, size.Y / 2, localZ)
		m:PivotTo(
			CFrame.new(worldCf.Position)
				* CFrame.Angles(0, math.rad(yaw or 0), 0)
				* (origin - origin.Position)
		)
		m.Parent = shell
		return true
	end

	local g = gardenDepth
	if not placeWorld("tree", 10, depth + g * 0.55) then
		makePart(
			"GardenTrunk",
			Vector3.new(1.2, 5, 1.2),
			origin * CFrame.new(10, 2.5, depth + g * 0.55),
			Color3.fromRGB(110, 82, 60),
			shell,
			Enum.Material.Wood
		)
		local canopy = makePart(
			"GardenCanopy",
			Vector3.new(6.5, 6.5, 6.5),
			origin * CFrame.new(10, 6.6, depth + g * 0.55),
			Color3.fromRGB(105, 150, 88),
			shell,
			Enum.Material.Grass
		)
		canopy.Shape = Enum.PartType.Ball
		canopy.CanCollide = false
	end
	placeWorld("tree", width - 10, depth + g * 0.8)
	-- A leafier back garden (owner request 2026-07-26) — two more trees toward the
	-- back corners. Asset-only like the tree above; skipped cleanly if not loaded.
	placeWorld("tree", width - 18, depth + g * 0.4)
	placeWorld("tree", 20, depth + g * 0.88)

	for bi, bx in { width - 12, 16 } do
		local bedZ = depth + g * (if bi == 1 then 0.35 else 0.75)
		if not placeWorld("flowers", bx, bedZ) then
			makePart(
				"FlowerBed",
				Vector3.new(2.6, 0.8, 2.6),
				origin * CFrame.new(bx, 0.4, bedZ),
				Color3.fromRGB(185, 115, 90),
				shell,
				Enum.Material.Concrete
			)
			for fi, fc in { Color3.fromRGB(220, 90, 90), Color3.fromRGB(240, 200, 90) } do
				local bloom = makePart(
					"Flower",
					Vector3.new(0.9, 0.9, 0.9),
					origin * CFrame.new(bx + (fi - 1.5) * 1.1, 1.2, bedZ),
					fc,
					shell,
					Enum.Material.Grass
				)
				bloom.Shape = Enum.PartType.Ball
				bloom.CanCollide = false
			end
		end
	end

	-- Store-only extras (no procedural equivalent): hedges along the fences,
	-- a garden bench and a lantern.
	for _, hz in { 0.25, 0.55, 0.85 } do
		placeWorld("hedge", 4, depth + g * hz)
		placeWorld("hedge", width - 4, depth + g * hz)
	end
	placeWorld("garden_bench", width / 2 + 12, depth + 9, 180)
	placeWorld("lantern", width / 2 - 14, depth + 7)

	shell.Parent = plot.model
	plot.shell = shell
	plot.tier = tier
end

-- ————— per-plot static build: facade, door, sign, awning —————

local function buildPlot(index: number, parent: Instance): Plot
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local origin = plotOriginFor(index)

	local model = Instance.new("Model")
	model.Name = "Plot_" .. index
	model:SetAttribute("plotIndex", index)
	-- Clients read this to know whether their character is INSIDE this plot
	-- (the camera only x-rays the café you are actually in).
	model:SetAttribute("origin", origin)

	-- FRONT FACADE: two wall segments + lintel around the door gap. The door
	-- centre sits left of middle (owner request) via World.doorCenterFrac.
	local doorCx = width * World.doorCenterFrac
	local gapL = doorCx - DOOR_W / 2
	local gapR = doorCx + DOOR_W / 2
	makePart(
		"WallFront",
		Vector3.new(gapL, WALL_H, 1),
		origin * CFrame.new(gapL / 2, WALL_H / 2, 0),
		WALL,
		model
	)
	makePart(
		"WallFront",
		Vector3.new(width - gapR, WALL_H, 1),
		origin * CFrame.new(gapR + (width - gapR) / 2, WALL_H / 2, 0),
		WALL,
		model
	)
	makePart(
		"WallFront",
		Vector3.new(DOOR_W, WALL_H - DOOR_H, 1),
		origin * CFrame.new(doorCx, DOOR_H + (WALL_H - DOOR_H) / 2, 0),
		WALL,
		model
	)
	for _, wx in { doorCx + 14, width - 12 } do
		makeWindow(model, origin * CFrame.new(wx, 4.6, -0.55))
	end

	-- The FRONT DOOR: swings inward for anyone approaching, closes behind them.
	makeDoor(
		"F" .. index,
		model,
		origin * CFrame.new(doorCx, DOOR_H / 2 - 0.05, 0),
		DOOR_W - 0.4,
		DOOR_H - 0.25,
		Color3.fromRGB(112, 78, 55),
		-100
	)

	-- Sign above the door: the café's name + Buzz, readable from the street.
	local sign = makePart(
		"Sign",
		Vector3.new(width, 2, 0.5),
		origin * CFrame.new(width / 2, WALL_H + 1, 0),
		TEAL,
		model
	)
	local gui = Instance.new("BillboardGui")
	gui.Name = "SignGui"
	gui.Size = UDim2.fromScale(12, 2.4)
	gui.StudsOffset = Vector3.new(0, 2, 0)
	gui.AlwaysOnTop = true
	gui.MaxDistance = 200
	gui.Parent = sign

	local label = Instance.new("TextLabel")
	label.Name = "OwnerLabel"
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.TextScaled = true
	label.Font = Enum.Font.GothamBold
	label.TextColor3 = Color3.fromRGB(255, 248, 235)
	label.TextStrokeTransparency = 0.4
	label.Text = "Empty Café"
	label.Parent = gui

	-- Striped awning over the door line (fixed height — walls are much taller
	-- now, so it hangs at human scale instead of tracking the wall top).
	for i = 0, 7 do
		local slat = makePart(
			"AwningSlat",
			Vector3.new(width / 8, 0.25, 3.4),
			origin
				* CFrame.new(width / 16 + i * (width / 8), DOOR_H + 1.5, -0.9)
				* CFrame.Angles(math.rad(-12), 0, 0),
			if i % 2 == 0 then CORAL else CREAM,
			model,
			Enum.Material.Fabric
		)
		slat.CanCollide = false
	end

	-- Warm interior glow so open cafés shine at golden hour.
	local glowAnchor = makePart(
		"InteriorGlow",
		Vector3.new(0.4, 0.4, 0.4),
		origin * CFrame.new(width / 2, WALL_H - 1.6, 14),
		Color3.fromRGB(255, 220, 170),
		model
	)
	glowAnchor.Transparency = 1
	glowAnchor.CanCollide = false
	local interiorLight = Instance.new("PointLight")
	interiorLight.Color = Color3.fromRGB(255, 214, 160)
	interiorLight.Range = 24
	interiorLight.Brightness = 0.65
	interiorLight.Parent = glowAnchor

	-- Doormat pad at the café front; the client attaches a "Visit Café" prompt.
	local pad = makePart(
		"VisitPad",
		Vector3.new(6, 0.3, 3),
		origin * CFrame.new(doorCx, 0.15, -2.5),
		TEAL,
		model,
		Enum.Material.Fabric
	)
	pad:SetAttribute("plotIndex", index)

	local furnitureFolder = Instance.new("Folder")
	furnitureFolder.Name = "Furniture"
	furnitureFolder.Parent = model

	model.Parent = parent

	local plot: Plot = {
		index = index,
		origin = origin,
		model = model,
		furnitureFolder = furnitureFolder,
		ownerLabel = label,
		ownerUserId = nil,
		shell = nil,
		tier = -1,
	}
	rebuildShell(plot, 0)
	return plot
end

-- Bright, natural afternoon sky with a real sun (owner request 2026-07-26). Warm
-- but no longer a heavy golden wash — the sky reads as clear blue with clouds and
-- a visible sun disc, and the horizon stays crisp so the sea at the edges shows.
local function applyLighting()
	Lighting.ClockTime = 14.2 -- sun high and warm, not late-evening low
	Lighting.GeographicLatitude = 18
	Lighting.Brightness = 2.6
	Lighting.Ambient = Color3.fromRGB(150, 140, 128)
	Lighting.OutdoorAmbient = Color3.fromRGB(165, 158, 145)
	Lighting.ColorShift_Top = Color3.fromRGB(255, 226, 190)
	Lighting.ColorShift_Bottom = Color3.fromRGB(215, 205, 190)
	Lighting.EnvironmentDiffuseScale = 0.75
	-- Full specular: this is half of "sun with reflections". It is what lets the
	-- water, glass and polished props pick the sun up instead of staying matte.
	Lighting.EnvironmentSpecularScale = 1

	-- A real natural sky with a prominent sun. Instance.new("Sky") carries Roblox's
	-- default cloud cubemap (no external asset id needed); we just keep the
	-- celestial bodies on and enlarge the sun disc so it reads clearly.
	local sky = Lighting:FindFirstChildOfClass("Sky")
	if not sky then
		sky = Instance.new("Sky")
	end
	sky.CelestialBodiesShown = true
	sky.SunAngularSize = Scenery.sunAngularSize
	sky.MoonAngularSize = 11
	sky.Parent = Lighting

	local brokenSky = Lighting:FindFirstChild("ApprovedCafeSky")
	if brokenSky then
		brokenSky:Destroy()
	end

	-- Volumetric moving clouds (owner request 2026-07-27): the modern engine
	-- technique that replaces the old flat cloud-TEXTURE backdrop walls
	-- (buildSkyBackdrop, removed). Parented to Terrain, which always exists; drifts
	-- and lights realistically with the sun.
	local terrain = workspace.Terrain
	local clouds = terrain:FindFirstChildOfClass("Clouds") or Instance.new("Clouds")
	clouds.Cover = 0.55 -- fraction of sky covered
	clouds.Density = 0.6
	clouds.Color = Color3.fromRGB(255, 251, 244)
	clouds.Parent = terrain

	-- Haze IS the horizon. Without enough of it the sea ends in a hard straight
	-- line wherever the water part stops; with it, the far water dissolves into
	-- the sky and the eye reads open ocean.
	local atmo = Lighting:FindFirstChildOfClass("Atmosphere") or Instance.new("Atmosphere")
	atmo.Density = Scenery.atmosphereDensity
	atmo.Offset = 0.1
	atmo.Color = Scenery.atmosphereColor
	atmo.Decay = Scenery.atmosphereDecay
	atmo.Glare = Scenery.atmosphereGlare
	atmo.Haze = Scenery.atmosphereHaze
	atmo.Parent = Lighting

	local bloom = Lighting:FindFirstChildOfClass("BloomEffect") or Instance.new("BloomEffect")
	bloom.Intensity = Scenery.bloomIntensity
	bloom.Size = Scenery.bloomSize
	-- A lower threshold lets the highlight ON THE WATER bloom, not just the sun
	-- disc itself — that glow is what sells the reflection.
	bloom.Threshold = Scenery.bloomThreshold
	bloom.Parent = Lighting

	local rays = Lighting:FindFirstChildOfClass("SunRaysEffect") or Instance.new("SunRaysEffect")
	rays.Intensity = Scenery.sunRaysIntensity
	rays.Spread = Scenery.sunRaysSpread
	rays.Parent = Lighting

	-- A light grade for overall vibrancy. Deliberately gentle: heavy saturation
	-- makes skin and the café's warm woods look radioactive, and the HUD sits on
	-- top of all of it.
	local grade = Lighting:FindFirstChildOfClass("ColorCorrectionEffect")
		or Instance.new("ColorCorrectionEffect")
	grade.Saturation = Scenery.saturation
	grade.Contrast = Scenery.contrast
	grade.Brightness = 0
	grade.TintColor = Scenery.tint
	grade.Parent = Lighting
end

-- ————— outdoor surface heights —————
--
-- The street is a stack of thin slabs and the ORDER of their TOP faces is what
-- you actually see. The grass island spans the WHOLE neighbourhood, including
-- the ground beneath the road, so its top face must sit clearly below the road's
-- or the green wins the depth test and bleeds up through the tarmac. That is
-- exactly the bug the owner reported (2026-07-28): grass topped out at −0.20
-- against a road top of −0.22, i.e. 0.02 studs ABOVE it, so the near half of the
-- boulevard rendered as a green field.
--
--     café / garden floor top    0.00
--     sidewalk top              −0.13
--     road top                  −0.22
--     grass island top          −0.70   ← reads as a kerb, well under the road
--
-- The paving slabs are correspondingly DEEP so their undersides reach past the
-- grass top (road −1.12, sidewalk −1.03 vs grass −0.70): the kerb is a solid
-- step down, never a floating slab with daylight under its edge.
local GRASS_TOP = -0.7
local ROAD_TOP = -0.22
local SIDEWALK_TOP = -0.13
local PAVING_THICKNESS = 0.9

-- A grass island under the whole neighbourhood — fills the bare ground between
-- plots and around the boulevard — with the sea stretching to the horizon beyond
-- it (owner request 2026-07-26). Land sits a kerb-height below the paving; the
-- sea lower still, so the street reads as a sunny coastal island under the open
-- sky.
-- Lay a flat plane across `Scenery.seaHalfExtent` out of tiles.
--
-- A Roblox part is capped at 2048 studs per axis and the engine clamps SILENTLY,
-- so the sea that was declared 8000 wide had really been a 2048 square with a
-- hard edge sitting just past the island. Tiles abut exactly — no overlap, which
-- would double-blend the transparent water, and no gap, which would show a
-- hairline of sky through it.
local function tilePlane(
	folder: Instance,
	name: string,
	centreX: number,
	centreZ: number,
	y: number,
	thickness: number,
	colour: Color3,
	material: Enum.Material,
	decorate: (BasePart) -> ()
)
	local span = Scenery.seaTileSpan
	local perAxis = math.ceil((2 * Scenery.seaHalfExtent) / span)
	-- ODD, always. With an even count the tiles straddle the middle and a seam
	-- lands exactly on the island — which then runs away from the camera and
	-- draws a hairline straight to the horizon across the whole sea. It is the
	-- most visible artifact in the scene and it is purely an off-by-one in the
	-- tiling. An odd count centres a tile on the island instead, so the nearest
	-- seam is half a span out, past the shelf and well into the haze.
	if perAxis % 2 == 0 then
		perAxis += 1
	end
	local first = -((perAxis - 1) / 2) * span
	for ix = 0, perAxis - 1 do
		for iz = 0, perAxis - 1 do
			local part = makePart(
				name,
				Vector3.new(span, thickness, span),
				CFrame.new(centreX + first + ix * span, y, centreZ + first + iz * span),
				colour,
				folder,
				material
			)
			part.CanCollide = false
			part.CanQuery = false
			decorate(part)
		end
	end
end

local function buildGroundAndSea(parent: Instance)
	local old = parent:FindFirstChild("Landscape")
	if old then
		old:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "Landscape"
	folder.Parent = parent

	local plotWidth = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local streetLength = (PLOTS_PER_ROW - 1) * PLOT_SPACING + plotWidth
	local centreX = streetLength / 2
	local centreZ = -World.boulevardWidth / 2

	local landThickness = 1
	local land = makePart(
		"NeighbourhoodGround",
		Vector3.new(streetLength + 340, landThickness, World.boulevardWidth + 2 * TOTAL_DEPTH + 340),
		CFrame.new(centreX, GRASS_TOP - landThickness / 2, centreZ),
		Color3.fromRGB(122, 168, 96),
		folder,
		Enum.Material.Grass
	)
	land.CanCollide = true
	land.CanQuery = false

	-- ————— shoreline —————
	-- The island's own edge, turned to sand. Inside the boundary walls, so this
	-- band is the last thing you can actually walk on before the water. It sits
	-- 0.06 ABOVE the grass: coplanar would z-fight, and the P1 grass-through-road
	-- bug is the standing reminder that the ORDER of top faces is what renders.
	local halfW = land.Size.X / 2
	local halfD = land.Size.Z / 2
	if Scenery.beachEnabled then
		local apron = Scenery.apronWidth
		local apronTop = GRASS_TOP + 0.06
		for _, band in
			{
				{ Vector3.new(land.Size.X, 1, apron), Vector3.new(0, 0, -halfD + apron / 2) },
				{ Vector3.new(land.Size.X, 1, apron), Vector3.new(0, 0, halfD - apron / 2) },
				{
					Vector3.new(apron, 1, land.Size.Z - 2 * apron),
					Vector3.new(-halfW + apron / 2, 0, 0),
				},
				{
					Vector3.new(apron, 1, land.Size.Z - 2 * apron),
					Vector3.new(halfW - apron / 2, 0, 0),
				},
			}
		do
			local strip = makePart(
				"BeachApron",
				band[1],
				CFrame.new(centreX + band[2].X, apronTop - 0.5, centreZ + band[2].Z),
				Scenery.sandDry,
				folder,
				Enum.Material.Sand
			)
			-- The grass underneath carries collision; a 0.06 lip would only make
			-- the character hitch as it stepped on and off.
			strip.CanCollide = false
			strip.CanQuery = false
		end

		-- Rings stepping down and outward. Both the width and the drop grow, which
		-- is what gives fine steps in the shallows and a shelf that falls away
		-- fast further out — see Config/Scenery for the shape.
		local ringHalfW, ringHalfD = halfW, halfD
		local top = GRASS_TOP
		local width, drop = Scenery.firstRingWidth, Scenery.firstRingDrop
		for _ = 1, Scenery.ringCount do
			top -= drop
			local colour = if top > Scenery.seaLevel then Scenery.sandDry else Scenery.sandWet
			local oW, oD = ringHalfW + width, ringHalfD + width
			local y = top - Scenery.ringThickness / 2
			-- North and south span the FULL outer width so each corner is covered
			-- exactly once; east and west fill only the span between them.
			for _, piece in
				{
					{
						Vector3.new(2 * oW, Scenery.ringThickness, width),
						Vector3.new(0, 0, -ringHalfD - width / 2),
					},
					{
						Vector3.new(2 * oW, Scenery.ringThickness, width),
						Vector3.new(0, 0, ringHalfD + width / 2),
					},
					{
						Vector3.new(width, Scenery.ringThickness, 2 * ringHalfD),
						Vector3.new(-ringHalfW - width / 2, 0, 0),
					},
					{
						Vector3.new(width, Scenery.ringThickness, 2 * ringHalfD),
						Vector3.new(ringHalfW + width / 2, 0, 0),
					},
				}
			do
				local slab = makePart(
					"Shore",
					piece[1],
					CFrame.new(centreX + piece[2].X, y, centreZ + piece[2].Z),
					colour,
					folder,
					Enum.Material.Sand
				)
				slab.CanCollide = false
				slab.CanQuery = false
			end
			ringHalfW, ringHalfD = oW, oD
			width *= Scenery.ringWidthGrowth
			drop *= Scenery.ringDropGrowth
		end

		-- The last ring's depth simply continues as the seabed, so the shelf never
		-- ends in a cliff. Everything beyond is open water reading this colour
		-- through the surface, which is what makes distance look deep.
		tilePlane(
			folder,
			"Seabed",
			centreX,
			centreZ,
			top - 2,
			4,
			Scenery.seabedColor,
			Enum.Material.Sand,
			function(_) end
		)
	end

	-- See-through on purpose: the sand and seabed beneath are what colour the
	-- water, so shallows read turquoise and open water reads deep. Reflectance is
	-- what puts the sun ON the water.
	tilePlane(
		folder,
		"Sea",
		centreX,
		centreZ,
		Scenery.seaLevel,
		1,
		Scenery.seaColor,
		Enum.Material.Water,
		function(part)
			part.Transparency = Scenery.seaTransparency
			part.Reflectance = Scenery.seaReflectance
		end
	)
end

-- A real two-lane boulevard with tiled sidewalks. The Store road images are
-- square modules, so each road tile is rotated as a part to align the painted
-- lane with the long X axis.
--
-- Owner request 2026-08-06: STRAIGHT TILES ONLY. The two ends used to use the
-- Store's turn modules, whose painted lanes curve away from the boulevard — with
-- nothing to turn into, they read as the road being broken off rather than
-- continuing past the street.
local function buildRoadNetwork(parent: Instance)
	local old = parent:FindFirstChild("RoadNetwork")
	if old then
		old:Destroy()
	end
	local folder = Instance.new("Folder")
	folder.Name = "RoadNetwork"
	folder.Parent = parent

	local plotWidth = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local streetLength = (PLOTS_PER_ROW - 1) * PLOT_SPACING + plotWidth
	-- Shared with Utilities/StreetMath, which derives the sidewalk (and so the
	-- pedestrian lanes) from whatever the road leaves over.
	local tileSize = World.roadWidth
	local firstX = -48
	local lastX = streetLength + 48
	local tileCount = math.floor((lastX - firstX) / tileSize) + 1
	for index = 0, tileCount - 1 do
		local image = Graphics.Surfaces.RoadStraight
		local road = makePart(
			"RoadStraight",
			Vector3.new(tileSize, PAVING_THICKNESS, tileSize),
			CFrame.new(
				firstX + index * tileSize,
				ROAD_TOP - PAVING_THICKNESS / 2,
				-World.boulevardWidth / 2
			) * CFrame.Angles(0, math.rad(90), 0),
			Color3.fromRGB(255, 255, 255),
			folder,
			Enum.Material.SmoothPlastic
		)
		applyTopTexture(road, image, tileSize, tileSize)
	end

	local sidewalkWidth = (World.boulevardWidth - tileSize) / 2
	local totalLength = lastX - firstX + tileSize
	local centreX = (firstX + lastX) / 2
	for _, z in
		{
			-sidewalkWidth / 2,
			-World.boulevardWidth + sidewalkWidth / 2,
		}
	do
		local sidewalk = makePart(
			"Sidewalk",
			Vector3.new(totalLength, PAVING_THICKNESS, sidewalkWidth),
			CFrame.new(centreX, SIDEWALK_TOP - PAVING_THICKNESS / 2, z),
			Color3.fromRGB(205, 205, 200),
			folder,
			Enum.Material.Concrete
		)
		applyTopTexture(sidewalk, Graphics.Surfaces.Sidewalk, 10, 10)
	end
end

-- Street furniture: the owner's Creator Store picks when loaded (lampposts,
-- trees, mailboxes, hydrants), greybox lamps/trees as the fallback.
local function buildStreetDecor(parent: Instance)
	local folder = Instance.new("Folder")
	folder.Name = "StreetDecor"
	folder.Parent = parent

	local function placeWorld(key: string, x: number, y0: number, z: number): boolean
		local m: Model? = if AssetLibraryService then AssetLibraryService:GetWorld(key) else nil
		if not m then
			return false
		end
		m.Name = "Street_" .. key
		local _, size = m:GetBoundingBox()
		m:PivotTo(CFrame.new(x, y0 + size.Y / 2, z))
		m.Parent = folder
		return true
	end

	for i = 0, PLOTS_PER_ROW do
		local x = i * PLOT_SPACING - 6
		for _, lampZ in { -18, -(World.boulevardWidth - 18) } do
			if not placeWorld("street_lamp", x, -0.5, lampZ) then
				local pole = makePart(
					"LampPole",
					Vector3.new(0.6, 7, 0.6),
					CFrame.new(x, 3, lampZ),
					Color3.fromRGB(70, 60, 55),
					folder,
					Enum.Material.Metal
				)
				local head = makePart(
					"LampHead",
					Vector3.new(1.4, 1.4, 1.4),
					CFrame.new(x, 7, lampZ),
					Color3.fromRGB(255, 214, 150),
					folder,
					Enum.Material.Neon
				)
				head.Shape = Enum.PartType.Ball
				local light = Instance.new("PointLight")
				light.Color = Color3.fromRGB(255, 205, 140)
				light.Range = 22
				light.Brightness = 1.1
				light.Parent = head
				pole.Name = "LampPole_" .. i
			end
		end
		-- Sidewalk accents. The stride is derived rather than a fixed modulo:
		-- at 15 cafés/row "% 3" and "% 4" read well, but on the 5/row street they
		-- collapse to 2 mailboxes and a single lone hydrant across the whole far
		-- pavement. Alternating sides keeps both pavements furnished at any size.
		local accentStride = if PLOTS_PER_ROW >= 12 then 3 else 2
		if i % accentStride == 1 then
			placeWorld("mailbox", x + 10, -0.5, -14)
		end
		if i % accentStride == 0 and i > 0 then
			placeWorld("hydrant", x + 10, -0.5, -(World.boulevardWidth - 14))
		end
	end

	-- Boulevard trees along BOTH sidewalks and denser than before (owner asked for
	-- more greenery). Spaced by distance — roughly one every ~150 studs per side.
	local streetRun = PLOTS_PER_ROW * PLOT_SPACING
	local treeCount = math.max(3, math.floor(streetRun / 150 + 0.5))
	for _, z in { -44, -16 } do
		for i = 1, treeCount do
			-- Offset the far row half a step so the two rows interleave, not line up.
			local halfStep = if z == -16 then streetRun / treeCount / 2 else 0
			local x = (i - 0.5) * streetRun / treeCount - 12 + halfStep
			if not placeWorld("tree", x, -0.5, z) then
				local trunk = makePart(
					"Trunk",
					Vector3.new(1.4, 5, 1.4),
					CFrame.new(x, 2, z),
					Color3.fromRGB(110, 82, 60),
					folder,
					Enum.Material.Wood
				)
				trunk.CanCollide = false
				local canopy = makePart(
					"Canopy",
					Vector3.new(7, 7, 7),
					CFrame.new(x, 6.4, z),
					Color3.fromRGB(105, 150, 88),
					folder,
					Enum.Material.Grass
				)
				canopy.Shape = Enum.PartType.Ball
				canopy.CanCollide = false
			end
		end
	end
end

-- Central plaza: paved circle, fountain, benches, planters, and the
-- neighbourhood board — the social heart of the street (master plan §19).
local function buildPlaza(parent: Instance)
	local folder = Instance.new("Folder")
	folder.Name = "Plaza"
	folder.Parent = parent

	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local midX = ((PLOTS_PER_ROW - 1) * PLOT_SPACING + width) / 2
	local plazaZ = -World.boulevardWidth / 2
	local centre = Vector3.new(midX, 0, plazaZ)

	local disc = makePart(
		"PlazaFloor",
		Vector3.new(0.5, 30, 30),
		CFrame.new(midX, -0.25, plazaZ) * CFrame.Angles(0, 0, math.rad(90)),
		Color3.fromRGB(205, 185, 160),
		folder,
		Enum.Material.Cobblestone
	)
	disc.Shape = Enum.PartType.Cylinder

	-- The owner's plaza fountain when loaded; the greybox tiers otherwise.
	local libFountain: Model? = if AssetLibraryService
		then AssetLibraryService:GetWorld("fountain")
		else nil
	if libFountain then
		libFountain.Name = "PlazaFountain"
		local _, fSize = libFountain:GetBoundingBox()
		libFountain:PivotTo(CFrame.new(midX, fSize.Y / 2 - 0.4, plazaZ))
		libFountain.Parent = folder
	else
		local base = makePart(
			"FountainBase",
			Vector3.new(1.2, 10, 10),
			CFrame.new(midX, 0.6, plazaZ) * CFrame.Angles(0, 0, math.rad(90)),
			Color3.fromRGB(180, 170, 155),
			folder,
			Enum.Material.Slate
		)
		base.Shape = Enum.PartType.Cylinder
		local water = makePart(
			"FountainWater",
			Vector3.new(0.4, 8.6, 8.6),
			CFrame.new(midX, 1.1, plazaZ) * CFrame.Angles(0, 0, math.rad(90)),
			Color3.fromRGB(120, 175, 200),
			folder,
			Enum.Material.Glass
		)
		water.Shape = Enum.PartType.Cylinder
		water.Transparency = 0.35
		makePart(
			"FountainColumn",
			Vector3.new(1.6, 3, 1.6),
			CFrame.new(midX, 2.4, plazaZ),
			Color3.fromRGB(180, 170, 155),
			folder,
			Enum.Material.Slate
		)
		local bowl = makePart(
			"FountainBowl",
			Vector3.new(0.6, 4, 4),
			CFrame.new(midX, 4, plazaZ) * CFrame.Angles(0, 0, math.rad(90)),
			Color3.fromRGB(180, 170, 155),
			folder,
			Enum.Material.Slate
		)
		bowl.Shape = Enum.PartType.Cylinder
	end

	for angle = 0, 270, 90 do
		local rot = CFrame.new(centre) * CFrame.Angles(0, math.rad(angle + 45), 0)
		makePart(
			"BenchSeat",
			Vector3.new(5, 0.5, 1.6),
			rot * CFrame.new(0, 0.85, 11),
			Color3.fromRGB(150, 110, 80),
			folder,
			Enum.Material.WoodPlanks
		)
		makePart(
			"BenchBack",
			Vector3.new(5, 1.4, 0.3),
			rot * CFrame.new(0, 1.7, 11.8),
			Color3.fromRGB(150, 110, 80),
			folder,
			Enum.Material.WoodPlanks
		)
		local planter = makePart(
			"Planter",
			Vector3.new(2, 1, 2),
			CFrame.new(centre) * CFrame.Angles(0, math.rad(angle), 0) * CFrame.new(0, 0.5, 13),
			Color3.fromRGB(185, 115, 90),
			folder,
			Enum.Material.Concrete
		)
		local bush = makePart(
			"Bush",
			Vector3.new(2.2, 2.2, 2.2),
			planter.CFrame * CFrame.new(0, 1.4, 0),
			Color3.fromRGB(110, 155, 92),
			folder,
			Enum.Material.Grass
		)
		bush.Shape = Enum.PartType.Ball
	end

	-- THE STREET LEADERBOARD (owner request 2026-08-01: "make it bigger and change
	-- its direction, put it in front of / at the back of the fountain, in the
	-- middle of the road"). It was a small 8×4 board tucked 16 studs off to one
	-- side, facing across the street — easy to walk past and never read.
	--
	-- Now it is 2.5× the size, stands right beside the fountain at the plaza
	-- centre (so it IS in the middle of the road), and is turned 90° so its faces
	-- point ALONG the boulevard: you read it head-on as you walk up the street
	-- instead of edge-on. Both faces carry the ranking, so it reads from either
	-- end of the street rather than having a blank back.
	local BOARD_W, BOARD_H = 20, 10
	local boardX = midX + 13 -- just past the fountain; the plaza disc is r=15
	local legTop = 2.5
	local board = makePart(
		"NeighbourhoodBoard",
		Vector3.new(BOARD_W, BOARD_H, 0.6),
		CFrame.new(boardX, legTop + BOARD_H / 2, plazaZ) * CFrame.Angles(0, math.rad(90), 0),
		Color3.fromRGB(120, 90, 70),
		folder,
		Enum.Material.Wood
	)
	-- Rotated 90°, the board's width runs along world Z, so the legs sit either
	-- side of the plaza centre on that axis.
	for _, legZ in { plazaZ - BOARD_W / 2 + 2, plazaZ + BOARD_W / 2 - 2 } do
		makePart(
			"BoardLeg",
			Vector3.new(0.8, legTop, 0.8),
			CFrame.new(boardX, legTop / 2, legZ),
			Color3.fromRGB(100, 75, 58),
			folder,
			Enum.Material.Wood
		)
	end

	-- One ranking per face. LeaderboardService rewrites every LeaderboardText it
	-- finds, so adding the second face needs no change there beyond the loop.
	for _, face in { Enum.NormalId.Front, Enum.NormalId.Back } do
		local gui = Instance.new("SurfaceGui")
		gui.Face = face
		gui.CanvasSize = Vector2.new(1000, 500)
		gui.Parent = board
		local text = Instance.new("TextLabel")
		text.Name = "LeaderboardText"
		text.Size = UDim2.fromScale(1, 1)
		text.BackgroundTransparency = 1
		text.Font = Enum.Font.GothamBold
		text.TextScaled = true
		text.TextColor3 = Color3.fromRGB(255, 246, 232)
		text.TextYAlignment = Enum.TextYAlignment.Top
		text.Text = "CAFÉ LEADERBOARD\nRanking the street by Buzz…"
		text.TextWrapped = true
		text.Parent = gui
	end

	-- Clients read this to detect "player reached the plaza" (tutorial).
	workspace:SetAttribute("PlazaCenter", centre)
end

-- Unowned cafés read as CLOSED: wooden shutters across the facade and a dark
-- interior. Claiming a plot visibly "opens" the café.
local function buildShutter(plot: Plot): Model
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local shutter = Instance.new("Model")
	shutter.Name = "ClosedShutter"

	makePart(
		"ShutterPanel",
		Vector3.new(width - 1, 5.4, 0.6),
		plot.origin * CFrame.new(width / 2, 2.7, -0.9),
		Color3.fromRGB(139, 112, 82),
		shutter,
		Enum.Material.WoodPlanks
	)
	for i = 0, 5 do
		makePart(
			"ShutterSlat",
			Vector3.new(width - 1, 0.18, 0.68),
			plot.origin * CFrame.new(width / 2, 0.9 + i * 0.9, -0.9),
			Color3.fromRGB(112, 88, 62),
			shutter,
			Enum.Material.Wood
		)
	end
	local board = makePart(
		"ClosedBoard",
		Vector3.new(6, 2.2, 0.3),
		plot.origin * CFrame.new(width / 2, 4, -1.4),
		Color3.fromRGB(96, 70, 52),
		shutter,
		Enum.Material.Wood
	)
	local gui = Instance.new("SurfaceGui")
	gui.Face = Enum.NormalId.Front
	gui.CanvasSize = Vector2.new(400, 160)
	gui.Parent = board
	local text = Instance.new("TextLabel")
	text.Size = UDim2.fromScale(1, 1)
	text.BackgroundTransparency = 1
	text.Font = Enum.Font.GothamBold
	text.TextScaled = true
	text.TextColor3 = Color3.fromRGB(255, 236, 190)
	text.Text = "CLOSED\nOpening soon…"
	text.Parent = gui

	shutter.Parent = plot.model
	return shutter
end

-- The café's name line on its sign: the player's chosen name if they set one
-- (SetCafeName, filtered), else "<DisplayName>'s Café". A 👑 prefixes it for VIP
-- owners (a cosmetic Robux perk, docs/MONETISATION.md §C). Reads the cached flags
-- off the profile, so no extra async query.
local function cafeSignName(player: Player): string
	local data = DataService:GetProfile(player)
	local vip = data ~= nil
		and typeof((data :: any).ownedPasses) == "table"
		and (data :: any).ownedPasses.vip == true
	local crown = if vip then "👑 " else ""
	local custom = if data ~= nil then (data :: any).cafeName else nil
	if typeof(custom) == "string" and custom ~= "" then
		return crown .. custom
	end
	return crown .. player.DisplayName .. "'s Café"
end

-- VIP owners walk a touch faster (a convenience perk, not power). Applied on each
-- spawn; MonetizationService re-applies it the moment the pass flag first lands.
local function applyVipMovement(player: Player, character: Instance)
	local data = DataService:GetProfile(player)
	local vip = data ~= nil
		and typeof((data :: any).ownedPasses) == "table"
		and (data :: any).ownedPasses.vip == true
	if not vip then
		return
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	if humanoid then
		humanoid.WalkSpeed = Products.vipPerks.walkSpeed
	end
end

local function setPlotClosed(plot: Plot)
	plot.ownerLabel.Text = "Opening soon…"
	if plot.shutter == nil then
		plot.shutter = buildShutter(plot)
	end
end

local function setPlotOpen(plot: Plot, player: Player)
	plot.ownerLabel.Text = cafeSignName(player)
	if plot.shutter then
		plot.shutter:Destroy()
		plot.shutter = nil
	end
end

function CafeService.GetPlotOrigin(_self: any, player: Player): CFrame?
	local plot = plotByUser[player.UserId]
	return if plot then plot.origin else nil
end

-- The doorway, a step INSIDE the café. `NpcNav` routes through this when
-- PathfindingService finds no route, so a customer still uses the entrance
-- instead of taking the straight line — which points through the front wall.
--
-- Z is +2 rather than 0 so the point sits past the threshold: aiming exactly AT
-- the door plane leaves an NPC nudging the frame instead of stepping through.
function CafeService.GetDoorPoint(_self: any, player: Player): Vector3?
	local plot = plotByUser[player.UserId]
	if not plot then
		return nil
	end
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	return (plot.origin * CFrame.new(width * World.doorCenterFrac, 2, 2)).Position
end

-- Shared service-pass geometry. Kitchen staff use the inside point, while the
-- waiter stays in the dining room and collects the finished dish outside.
function CafeService.GetKitchenPass(_self: any, player: Player): (CFrame?, Vector3?, Vector3?)
	local plot = plotByUser[player.UserId]
	if not plot then
		return nil, nil, nil
	end
	local passX = KITCHEN_W - KITCHEN_PASS_W / 2
	local surface = plot.origin * CFrame.new(passX, KITCHEN_DIVIDER_H + 0.55, KITCHEN_D + 0.15)
	local kitchenSide = (plot.origin * CFrame.new(passX, 2, KITCHEN_D - 3.5)).Position
	local diningSide = (plot.origin * CFrame.new(passX, 2, KITCHEN_D + 3.5)).Position
	return surface, kitchenSide, diningSide
end

function CafeService.GetFurnitureFolder(_self: any, player: Player): Folder?
	local plot = plotByUser[player.UserId]
	return if plot then plot.furnitureFolder else nil
end

-- The café sign doubles as the Buzz scoreboard (KitchenService drives it).
-- The café's NAME on a hanging wooden board over the front (owner request
-- 2026-08-04: "for the name put it in a nicer way in a wooden thing on top of
-- the café"). It used to be floating billboard text with nothing behind it,
-- which read as a debug label rather than a shopfront.
--
-- Built from parts so it needs no asset: a plank with darker trim top and bottom,
-- hung from two short irons, with the name on a SurfaceGui rather than a
-- BillboardGui — a SurfaceGui lives ON the wood and turns with the building, so
-- it reads as painted signage instead of a screen overlay.
local NAME_BOARD_W, NAME_BOARD_H, NAME_BOARD_D = 16, 3.6, 0.5

local function buildNameBoard(plot: Plot)
	local existing = plot.model:FindFirstChild("NameBoard")
	if existing then
		existing:Destroy()
	end
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	local board = Instance.new("Model")
	board.Name = "NameBoard"

	local cx = width * World.doorCenterFrac
	local y = DOOR_H + 6 -- clear of the shop sign at DOOR_H + 3, up at roof height
	local z = -1.1 -- proud of the façade so it catches its own shadow

	local plank = makePart(
		"Plank",
		Vector3.new(NAME_BOARD_W, NAME_BOARD_H, NAME_BOARD_D),
		plot.origin * CFrame.new(cx, y, z),
		Color3.fromRGB(126, 84, 50),
		board,
		Enum.Material.Wood
	)
	plank.CanCollide = false
	plank.CanQuery = false

	for _, dy in { NAME_BOARD_H / 2 + 0.18, -NAME_BOARD_H / 2 - 0.18 } do
		local trim = makePart(
			"Trim",
			Vector3.new(NAME_BOARD_W + 0.7, 0.36, NAME_BOARD_D + 0.2),
			plot.origin * CFrame.new(cx, y + dy, z),
			Color3.fromRGB(88, 56, 33),
			board,
			Enum.Material.Wood
		)
		trim.CanCollide = false
		trim.CanQuery = false
	end

	for _, dx in { -NAME_BOARD_W / 2 + 1.4, NAME_BOARD_W / 2 - 1.4 } do
		local iron = makePart(
			"Hanger",
			Vector3.new(0.26, 2.2, 0.26),
			plot.origin * CFrame.new(cx + dx, y + NAME_BOARD_H / 2 + 1.2, z + 0.15),
			Color3.fromRGB(64, 58, 50),
			board,
			Enum.Material.Metal
		)
		iron.CanCollide = false
		iron.CanQuery = false
	end

	-- Painted onto the wood, front face toward the street (the plot origin already
	-- carries the row rotation, so an unrotated part's Front is the street side).
	local gui = Instance.new("SurfaceGui")
	gui.Name = "NamePlate"
	gui.Face = Enum.NormalId.Front
	gui.SizingMode = Enum.SurfaceGuiSizingMode.PixelsPerStud
	gui.PixelsPerStud = 48
	gui.LightInfluence = 0.35
	gui.Parent = plank

	local label = Instance.new("TextLabel")
	label.Name = "Label"
	label.BackgroundTransparency = 1
	label.Size = UDim2.fromScale(0.94, 0.86)
	label.Position = UDim2.fromScale(0.03, 0.07)
	label.Font = Enum.Font.GothamBlack
	label.TextScaled = true
	label.TextColor3 = Color3.fromRGB(255, 244, 214)
	label.TextStrokeColor3 = Color3.fromRGB(58, 34, 18)
	label.TextStrokeTransparency = 0.35
	label.Text = "Café"
	label.Parent = gui

	board.Parent = plot.model
end

-- The label painted on the board, or nil before it is built.
local function nameBoardLabel(plot: Plot): TextLabel?
	local board = plot.model:FindFirstChild("NameBoard")
	local plank = board and board:FindFirstChild("Plank")
	local gui = plank and plank:FindFirstChild("NamePlate")
	local label = gui and gui:FindFirstChild("Label")
	return if label and label:IsA("TextLabel") then label else nil
end

function CafeService.SetSignBuzz(_self: any, player: Player, buzz: number)
	local plot = plotByUser[player.UserId]
	if plot then
		local name = cafeSignName(player)
		-- The NAME lives on the wooden board now, so the floating label carries
		-- only the Buzz and the two are not saying the same thing twice. If the
		-- board is missing for any reason, the label falls back to showing both.
		-- Buzz became fractional when it started decaying continuously, so it has
		-- to be floored for display or the sign reads "Buzz 7.977523609650662".
		local shown = tostring(math.floor(tonumber(buzz) or 0))
		local label = nameBoardLabel(plot)
		if label then
			label.Text = name
			plot.ownerLabel.Text = "🔥 Buzz " .. shown
		else
			plot.ownerLabel.Text = name .. "\n🔥 Buzz " .. shown
		end
	end
end

-- Plot lookup by street index, for SocialService (visits/compliments).
function CafeService.GetPlotInfo(_self: any, index: number): (CFrame?, number?)
	local plot = plots[index]
	if not plot then
		return nil, nil
	end
	return plot.origin, plot.ownerUserId
end

-- Shared proximity guard for interactions that must happen at your own café.
-- Rect-based (distance to the plot rectangle), NOT distance-to-centre: on the
-- deep S2 plots the centre is ~70 studs from the front counters.
function CafeService.IsNearOwnPlot(_self: any, player: Player, maxDistance: number): boolean
	local plot = plotByUser[player.UserId]
	local character = player.Character
	if not plot or not character then
		return false
	end
	local hrp = character:FindFirstChild("HumanoidRootPart")
	if not (hrp and hrp:IsA("BasePart")) then
		return false
	end
	return Grid.distanceToPlotRect(plot.origin, hrp.Position) <= maxDistance
end

-- Re-read the owner's expansionTier and rebuild the shell if it changed.
-- Called on join (after data load) and by the S4 buy-land flow.
function CafeService.RefreshTier(_self: any, player: Player)
	local plot = plotByUser[player.UserId]
	if not plot then
		return
	end
	local data = DataService:GetProfile(player)
	local tier = if data then math.max(0, math.floor(tonumber(data.expansionTier) or 0)) else 0
	if plot.tier ~= tier then
		rebuildShell(plot, tier)
	end
	player:SetAttribute("ExpansionTier", tier)
end

local function assignPlot(player: Player): Plot?
	for _, plot in plots do
		if plot.ownerUserId == nil then
			plot.ownerUserId = player.UserId
			setPlotOpen(plot, player)
			plotByUser[player.UserId] = plot
			-- Clients read these to find their own plot (placement, appliances).
			player:SetAttribute("PlotOrigin", plot.origin)
			plot.model:SetAttribute("ownerUserId", player.UserId)
			return plot
		end
	end
	return nil
end

local function teleportOnto(plot: Plot, character: Model)
	local hrp = character:WaitForChild("HumanoidRootPart", 5)
	-- Players never collide with NPCs (walk through your own queue freely).
	NpcNav.assignPlayerGroup(character)
	if hrp and hrp:IsA("BasePart") then
		-- Arrive on the SIDEWALK clearly IN FRONT of your own café's door, facing
		-- straight in — the "this is my restaurant" moment (owner request). -14 puts
		-- the player out on the pavement (an earlier -8 sat in the facade/awning
		-- line) and matching the look-at X faces them square through the door.
		local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
		local doorX = width * World.doorCenterFrac
		local target = CFrame.lookAt(
			(plot.origin * CFrame.new(doorX, 5, -14)).Position,
			(plot.origin * CFrame.new(doorX, 5, 10)).Position
		)
		-- Re-assert the position for a few frames: Roblox's own spawn logic
		-- repositions a JUST-spawned character a beat AFTER our first move, which
		-- undid a single set and left the player at the default (0,0,0) spawn — the
		-- café's corner wall (owner "spawn on the wall" bug, 2026-07-26).
		for _ = 1, 6 do
			hrp.CFrame = target
			task.wait()
		end
	end
end

-- Players admitted while every café was taken. Roblox lets people in up to the
-- dashboard Max Players regardless of what this server can seat, so if that is
-- ever misconfigured above plotCount the surplus must NOT be left in a dead
-- session — they queue here and are served the moment a café frees up.
local waitingForPlot: { Player } = {}

local function removeFromWaiting(player: Player)
	local i = table.find(waitingForPlot, player)
	if i then
		table.remove(waitingForPlot, i)
	end
end

local function activatePlot(player: Player, plot: Plot)
	-- Render only once the profile has actually loaded. Rendering early draws an
	-- EMPTY café even though the player has saved furniture, so keep waiting
	-- while they are still in the server instead of giving up on a fixed
	-- deadline and silently showing them a blank shop.
	local ticks = 0
	while not DataService:IsLoaded(player) and player.Parent ~= nil do
		task.wait(0.2)
		ticks += 1
		if ticks % 50 == 0 then -- every 10s
			Log.warn(
				"Still waiting on profile for",
				player.Name,
				string.format("(%ds)", ticks // 5)
			)
		end
		if ticks > 900 then -- 3 minutes: something is badly wrong upstream
			Log.warn("Giving up waiting on profile for", player.Name, "- café left unrendered")
			return
		end
	end
	if player.Parent == nil then
		return -- left while we were waiting
	end
	CafeService:RefreshTier(player)
	BuildService:RenderProfile(player)

	-- Place the player on their café front for the current character AND every
	-- respawn. Connect FIRST, then handle the already-present character: with the
	-- profile loading instantly (Studio in-memory), the character could spawn in
	-- the gap between an "if player.Character" check and a later Connect, slip past
	-- both, and be left at the default (0,0,0) spawn — which is the café's corner
	-- wall (owner "spawn on the wall" bug, 2026-07-26). A double-place is harmless.
	local function placeOnCafe(character: Model)
		teleportOnto(plot, character)
		applyVipMovement(player, character)
	end
	player.CharacterAdded:Connect(placeOnCafe)
	if player.Character then
		task.spawn(placeOnCafe, player.Character)
	end

	-- Tell the client the world is READY (café rendered here + Creator-Store assets
	-- finished loading) so the intro overlay can reveal the player in front of their
	-- café. Carries the current name so the intro pre-fills it.
	local nameData = DataService:GetProfile(player)
	local cafeName = if nameData then (nameData :: any).cafeName else nil
	AssetLibraryService:OnReady(function()
		Remotes.event("WorldReady"):FireClient(player, { cafeName = cafeName })
	end)
end

local function onPlayerAdded(player: Player)
	-- Idempotent: guard against PlayerAdded firing alongside the catch-up loop,
	-- which would otherwise assign the same player a second plot.
	if plotByUser[player.UserId] then
		return
	end
	local plot = assignPlot(player)
	if not plot then
		-- Every café is taken. Previously this returned silently and the player
		-- spent the whole session with no plot, no furniture, no income and no
		-- explanation. Queue them and tell them instead.
		Log.warn(
			"No free plot for",
			player.Name,
			string.format(
				"- all %d cafés taken; queued (Max Players should be <= %d)",
				NUM_PLOTS,
				NUM_PLOTS
			)
		)
		if not table.find(waitingForPlot, player) then
			table.insert(waitingForPlot, player)
		end
		Remotes.event("Notify"):FireClient(player, { kind = "no_plot", queued = #waitingForPlot })
		return
	end
	activatePlot(player, plot)
end

-- Hand the longest-waiting player the café that just freed up.
local function serveNextWaiting()
	while #waitingForPlot > 0 do
		local player = table.remove(waitingForPlot, 1) :: Player
		if player and player.Parent ~= nil and not plotByUser[player.UserId] then
			local plot = assignPlot(player)
			if not plot then
				-- Nothing free after all; put them back at the front and stop.
				table.insert(waitingForPlot, 1, player)
				return
			end
			Log.info("Freed café assigned to queued player", player.Name)
			Remotes.event("Notify"):FireClient(player, { kind = "plot_assigned" })
			task.spawn(activatePlot, player, plot)
			return
		end
	end
end

local function onPlayerRemoving(player: Player)
	jumpStates[player] = nil
	removeFromWaiting(player)
	local plot = plotByUser[player.UserId]
	if plot then
		plot.ownerUserId = nil
		plot.furnitureFolder:ClearAllChildren()
		plot.model:SetAttribute("ownerUserId", nil)
		if plot.tier ~= 0 then
			rebuildShell(plot, 0)
		end
		setPlotClosed(plot)
		plotByUser[player.UserId] = nil
		-- A café just re-shuttered; give it to whoever is queued.
		serveNextWaiting()
	end
end

-- Hang the neon "Coffee Cup" sign on the café's exterior facade, above the
-- door, facing the street. Called from the OnReady redress (the mesh isn't
-- loaded when the static facade first builds).

local function placeCafeSign(plot: Plot)
	if not AssetLibraryService then
		return
	end
	local existing = plot.model:FindFirstChild("CafeSign")
	if existing then
		existing:Destroy()
	end
	local sign = AssetLibraryService:GetDecor("cafe_sign")
	if not sign then
		return
	end
	sign.Name = "CafeSign"
	local width = Grid.PLOT_WIDTH * Grid.CELL_SIZE
	for _, d in sign:GetDescendants() do
		if d:IsA("BasePart") then
			d.Anchored = true
			d.CanCollide = false
			d.CanQuery = false
		end
	end
	-- Native sign is flat (thin Y); stand it upright on the wall facing the street
	-- (-Z). It was rendering upside down at +90° about X (owner report 2026-07-26);
	-- -90° stands it up the right way round with its face toward the street.
	sign:PivotTo(
		plot.origin
			* CFrame.new(width * World.doorCenterFrac, DOOR_H + 3, -0.7)
			* CFrame.Angles(math.rad(-90), 0, 0)
	)
	sign.Parent = plot.model
end

local cafeNameLimiter =
	RateLimiter.new(EconomyConfig.maxRequestsPerWindow, EconomyConfig.rateWindowSeconds)
local MAX_CAFE_NAME = 22

-- Name your OWN café (owner request 2026-07-26). Server-authoritative + safe: the
-- typed name is run through Roblox's TextService filter — mandatory for any player
-- text shown to others — before it is stored or displayed. In Studio the filter
-- often can't reach the moderation service; there (and ONLY there) an unfiltered
-- name is allowed so the flow is testable. Live, a name that can't be filtered is
-- rejected rather than shown raw.
local function handleSetCafeName(player: Player, payload: unknown)
	if typeof(payload) ~= "table" then
		return
	end
	if not cafeNameLimiter:check(player.UserId, os.clock()) then
		return
	end
	local raw = (payload :: any).name
	if typeof(raw) ~= "string" then
		return
	end
	local trimmed = (string.gsub(raw, "^%s*(.-)%s*$", "%1"))
	if #trimmed == 0 or utf8.len(trimmed) == nil then
		Remotes.event("Notify")
			:FireClient(player, { kind = "cafe_name_rejected", text = "Please type a name." })
		return
	end
	if utf8.len(trimmed) :: number > MAX_CAFE_NAME then
		trimmed = string.sub(trimmed, 1, utf8.offset(trimmed, MAX_CAFE_NAME + 1) :: number - 1)
	end

	local filtered: string? = nil
	local ok, result = pcall(function()
		local r =
			TextService:FilterStringAsync(trimmed, player.UserId, Enum.TextFilterContext.PublicChat)
		return r:GetNonChatStringForBroadcastAsync()
	end)
	if ok and typeof(result) == "string" and result ~= "" then
		filtered = result
	elseif not ok and RunService:IsStudio() then
		Log.warn(
			"SetCafeName: TextService filter unavailable in Studio — using raw name for test"
		)
		filtered = trimmed
	end
	if not filtered then
		Remotes.event("Notify"):FireClient(
			player,
			{ kind = "cafe_name_rejected", text = "That name wasn't allowed — try another." }
		)
		return
	end

	local data = DataService:GetProfile(player)
	if not data then
		return
	end
	(data :: any).cafeName = filtered
	DataService:Push(player)
	-- Repaint the sign with the new name (SetSignBuzz reads cafeSignName).
	local buzz = if KitchenService then KitchenService:GetBuzz(player) or 0 else 0
	CafeService:SetSignBuzz(player, buzz)
	Remotes.event("Notify"):FireClient(player, {
		kind = "cafe_named",
		text = "Café renamed to " .. filtered,
	})
	if AnalyticsService then
		AnalyticsService:Track(player, "cafe_named", {})
	end
end

function CafeService.Init(_self: any)
	DataService = ServiceRegistry.get("DataService")
	BuildService = ServiceRegistry.get("BuildService")
	AssetLibraryService = ServiceRegistry.get("AssetLibraryService")
	KitchenService = ServiceRegistry.get("KitchenService")
	AnalyticsService = ServiceRegistry.get("AnalyticsService")
end

function CafeService.Start(_self: any)
	local plotsFolder = Instance.new("Folder")
	plotsFolder.Name = "Plots"
	plotsFolder.Parent = workspace

	for i = 1, NUM_PLOTS do
		plots[i] = buildPlot(i, plotsFolder)
		setPlotClosed(plots[i]) -- every café starts shuttered until claimed
	end

	-- Capacity guard rail. One plot per player is the whole premise, so a server
	-- that can admit more players than there are cafés strands the surplus with
	-- nowhere to play. MaxPlayers comes from the Roblox dashboard and can be
	-- changed without touching this code, so assert the invariant out loud at
	-- boot rather than discovering it when the 31st player joins.
	if Players.MaxPlayers > NUM_PLOTS then
		Log.warn(
			string.format(
				"CAPACITY: MaxPlayers (%d) exceeds cafés (%d) - %d player(s) could join with NO café. "
					.. "Lower MaxPlayers on the dashboard to %d, or raise World.plotCount.",
				Players.MaxPlayers,
				NUM_PLOTS,
				Players.MaxPlayers - NUM_PLOTS,
				NUM_PLOTS
			)
		)
	else
		Log.info(
			string.format(
				"CafeService capacity OK: %d cafés for up to %d players",
				NUM_PLOTS,
				Players.MaxPlayers
			)
		)
	end

	-- Shared street ground so nobody falls into the void: spans both rows
	-- (café + garden) and the boulevard between them.
	local depthSpan = World.boulevardWidth + 2 * TOTAL_DEPTH + 80
	local ground = Instance.new("Part")
	ground.Name = "StreetGround"
	ground.Anchored = true
	ground.Size = Vector3.new(PLOTS_PER_ROW * PLOT_SPACING + 80, 1, depthSpan)
	ground.CFrame = CFrame.new(
		(PLOTS_PER_ROW * PLOT_SPACING) / 2 - PLOT_SPACING / 2,
		-1,
		-World.boulevardWidth / 2
	)
	ground.Color = Color3.fromRGB(158, 158, 148)
	ground.Material = Enum.Material.Concrete
	ground.Parent = workspace
	worldSafetyCenter = ground.Position
	worldSafetySize = ground.Size

	local boundary = Instance.new("Folder")
	boundary.Name = "WorldBoundary"
	boundary.Parent = workspace
	local height = World.mapBoundaryHeight
	local thickness = 4
	for _, wall in
		{
			{
				name = "West",
				size = Vector3.new(thickness, height, ground.Size.Z + thickness * 2),
				cf = CFrame.new(
					ground.Position.X - ground.Size.X / 2,
					height / 2 - 1,
					ground.Position.Z
				),
			},
			{
				name = "East",
				size = Vector3.new(thickness, height, ground.Size.Z + thickness * 2),
				cf = CFrame.new(
					ground.Position.X + ground.Size.X / 2,
					height / 2 - 1,
					ground.Position.Z
				),
			},
			{
				name = "North",
				size = Vector3.new(ground.Size.X + thickness * 2, height, thickness),
				cf = CFrame.new(
					ground.Position.X,
					height / 2 - 1,
					ground.Position.Z - ground.Size.Z / 2
				),
			},
			{
				name = "South",
				size = Vector3.new(ground.Size.X + thickness * 2, height, thickness),
				cf = CFrame.new(
					ground.Position.X,
					height / 2 - 1,
					ground.Position.Z + ground.Size.Z / 2
				),
			},
		}
	do
		local part = makePart(wall.name, wall.size, wall.cf, Color3.new(), boundary)
		part.Transparency = 1
		part.CanCollide = true
	end

	applyLighting()
	buildGroundAndSea(workspace)
	buildRoadNetwork(workspace)
	buildStreetDecor(workspace)
	buildPlaza(workspace)

	-- The door watcher: swings any door whose approach zone has a character in it.
	task.spawn(function()
		while true do
			task.wait(0.25)
			local ok, err = pcall(tickDoors)
			if not ok then
				Log.warn("Door tick failed:", err)
			end
			local jumpOk, jumpErr = pcall(tickIndoorJumpLimits)
			if not jumpOk then
				Log.warn("Indoor jump tick failed:", jumpErr)
			end
			local safetyOk, safetyErr = pcall(tickWorldSafety)
			if not safetyOk then
				Log.warn("World safety tick failed:", safetyErr)
			end
		end
	end)

	-- The street/plaza/gardens build at boot, BEFORE the async asset load
	-- finishes — re-dress everything with the owner's world decor once ready.
	if AssetLibraryService then
		AssetLibraryService:OnReady(function()
			local sd = workspace:FindFirstChild("StreetDecor")
			if sd then
				sd:Destroy()
			end
			buildStreetDecor(workspace)
			local plaza = workspace:FindFirstChild("Plaza")
			if plaza then
				plaza:Destroy()
			end
			buildPlaza(workspace)
			for _, plot in plots do
				rebuildShell(plot, math.max(plot.tier, 0))
				placeCafeSign(plot)
				buildNameBoard(plot)
				-- The board is (re)built once the asset library is ready, which is
				-- AFTER players may already have joined and had their sign painted.
				-- Repaint it for whoever owns this plot right now, or it keeps the
				-- placeholder name until their next Buzz change.
				if plot.ownerUserId then
					local owner = Players:GetPlayerByUserId(plot.ownerUserId)
					if owner then
						local data = DataService:GetProfile(owner)
						CafeService:SetSignBuzz(owner, (data and tonumber(data.buzz)) or 0)
					end
				end
			end
		end)
	end

	for _, player in Players:GetPlayers() do
		task.spawn(onPlayerAdded, player)
	end
	Players.PlayerAdded:Connect(onPlayerAdded)
	Players.PlayerRemoving:Connect(onPlayerRemoving)
	Players.PlayerRemoving:Connect(function(player)
		cafeNameLimiter:clear(player.UserId)
	end)
	Remotes.event("SetCafeName").OnServerEvent:Connect(handleSetCafeName)

	Log.info("CafeService built", NUM_PLOTS, "plots (facade + garden architecture)")
end

return CafeService
