--!strict
-- Shared NPC ground navigation (customers + staff): PathfindingService route
-- around collidable furniture/walls, straight-line MoveTo fallback when no
-- path exists, per-leg deadlines with a teleport-to-goal last resort so nobody
-- blocks a queue forever. The classic chibi waddle (HipHeight bob) rides along;
-- real rigs are animated by NpcAnimator instead (the bob is invisible on them
-- at 0.14 studs but keeps the code path identical).

local PathfindingService = game:GetService("PathfindingService")
local PhysicsService = game:GetService("PhysicsService")

local NpcNav = {}

-- NPCs never collide with each other or with player characters (live-verified
-- 2026-07-16: the waiter got body-blocked by queueing customers, timed out and
-- teleported). They still collide with the world (walls, floors, furniture).
local NPC_GROUP = "Npc"
local PLAYER_GROUP = "PlayerChar"

local groupsReady = false
local function ensureGroups()
	if groupsReady then
		return
	end
	groupsReady = true
	pcall(function()
		PhysicsService:RegisterCollisionGroup(NPC_GROUP)
	end)
	pcall(function()
		PhysicsService:RegisterCollisionGroup(PLAYER_GROUP)
	end)
	pcall(function()
		PhysicsService:CollisionGroupSetCollidable(NPC_GROUP, NPC_GROUP, false)
		PhysicsService:CollisionGroupSetCollidable(NPC_GROUP, PLAYER_GROUP, false)
	end)
end

local function assignGroup(model: Model, group: string)
	ensureGroups()
	for _, d in model:GetDescendants() do
		if d:IsA("BasePart") then
			d.CollisionGroup = group
		end
	end
end

-- Call on every spawned customer/staff model.
function NpcNav.assignNpcGroup(model: Model)
	assignGroup(model, NPC_GROUP)
end

-- Call on every player character (walk through your own queue freely).
function NpcNav.assignPlayerGroup(character: Model)
	assignGroup(character, PLAYER_GROUP)
end

export type WalkOptions = {
	baseHip: number,
	-- Return true to abort the walk (e.g. the customer started leaving).
	cancelled: (() -> boolean)?,
	legTimeout: number?, -- seconds allowed per waypoint leg
	straightTimeout: number?, -- seconds allowed for the no-path fallback
	-- A point to route THROUGH when pathfinding fails — for a customer walking
	-- into a café, the doorway. Without it the straight-line fallback aims at the
	-- seat, which is on the far side of a wall (see walkTo).
	via: Vector3?,
}

local function isGone(root: BasePart): boolean
	return root.Parent == nil
end

-- Is there solid world geometry between here and there?
--
-- ⚠️ THIS IS THE CHECK THAT STOPS NPCs WALKING THROUGH WALLS. Owner, from the
-- live game: "some npc dont enter from the door they go through the walls".
-- Both of walkTo's escape hatches used to ignore geometry completely — when
-- PathfindingService found no route it drove a STRAIGHT LINE at the target, and
-- when a leg timed out it TELEPORTED to the target. A café seat is on the far
-- side of a wall from the street, so both walked the customer through brickwork.
--
-- NPCs are on their own collision group and do not collide with each other or
-- with players, so anything this hits is real world geometry: a wall, a floor,
-- or a collidable piece of furniture.
local function blockedBetween(root: BasePart, from: Vector3, to: Vector3): boolean
	local delta = to - from
	local flat = delta * Vector3.new(1, 0, 1)
	if flat.Magnitude < 0.5 then
		return false
	end
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	-- Exclude the walker AND every other character.
	--
	-- ⚠️ A raycast ignores collision groups. NPCs are on a group that does not
	-- collide with each other or with players, so without this the cast would hit
	-- the customer queueing in front and report a wall that is not there — and the
	-- NPC would give up on a route it could actually walk. Only real world
	-- geometry should count as blocking.
	local exclude: { Instance } = { root.Parent :: Instance }
	for _, folderName in { "Customers", "Staff", "Pedestrians" } do
		local folder = workspace:FindFirstChild(folderName)
		if folder then
			table.insert(exclude, folder)
		end
	end
	for _, plr in game:GetService("Players"):GetPlayers() do
		if plr.Character then
			table.insert(exclude, plr.Character)
		end
	end
	params.FilterDescendantsInstances = exclude
	params.RespectCanCollide = true
	-- Cast at torso height so floors and low kerbs are not mistaken for walls.
	local origin = Vector3.new(from.X, from.Y + 1.5, from.Z)
	local finish = Vector3.new(to.X, from.Y + 1.5, to.Z)
	local hit = workspace:Raycast(origin, finish - origin, params)
	return hit ~= nil
end

-- Drive toward one point; returns "arrived" | "timeout" | "cancelled" | "gone".
local function moveToward(
	humanoid: Humanoid,
	root: BasePart,
	point: Vector3,
	deadline: number,
	t0: number,
	opts: WalkOptions
): string
	while true do
		if isGone(root) then
			return "gone"
		end
		if opts.cancelled and opts.cancelled() then
			return "cancelled"
		end
		local flat = (root.Position - point) * Vector3.new(1, 0, 1)
		if flat.Magnitude < 2 then
			return "arrived"
		end
		if os.clock() > deadline then
			return "timeout"
		end
		humanoid:MoveTo(point)
		humanoid.HipHeight = opts.baseHip + 0.14 * math.abs(math.sin((os.clock() - t0) * 9))
		task.wait(0.1)
	end
end

-- Walk a model to `target`. Returns true when it got there on its own legs;
-- false when it was teleported, cancelled, or destroyed. Always restores
-- HipHeight when the model still exists.
function NpcNav.walkTo(
	model: Model,
	humanoid: Humanoid,
	root: BasePart,
	target: Vector3,
	opts: WalkOptions
): boolean
	local t0 = os.clock()
	local outcome = "timeout"

	local path = PathfindingService:CreatePath({
		AgentRadius = 1.8,
		AgentHeight = 5,
		AgentCanJump = false,
		WaypointSpacing = 4,
	})
	local ok = pcall(function()
		path:ComputeAsync(root.Position, target)
	end)

	if ok and path.Status == Enum.PathStatus.Success then
		local waypoints = path:GetWaypoints()
		outcome = "arrived"
		for i = 2, #waypoints do -- [1] is the current position
			outcome = moveToward(
				humanoid,
				root,
				waypoints[i].Position,
				os.clock() + (opts.legTimeout or 4),
				t0,
				opts
			)
			if outcome == "timeout" then
				-- Stuck on one leg: hop to that waypoint and keep WALKING the
				-- rest of the route (a cross-room teleport reads terribly).
				--
				-- Guarded like the last-resort hop below. A waypoint is on the
				-- navmesh so it is normally safe, but an NPC shoved off-route by
				-- a crowd can end up with a wall between it and the next one — and
				-- hopping then is exactly the through-the-wall pop players see.
				local next = waypoints[i].Position
				if blockedBetween(root, root.Position, next) then
					-- Blocked: SKIP the hop and carry on along the route on foot.
					--
					-- Deliberately not an abort. This branch runs on the SUCCESS
					-- path — a route was found, one leg was just slow — so giving up
					-- here would turn a slow customer into a lost sale. Not
					-- teleporting is enough to fix what players see; the NPC simply
					-- keeps walking and the next leg usually recovers it.
					outcome = "arrived"
				else
					model:PivotTo(CFrame.new(next + Vector3.new(0, 2, 0)))
					outcome = "arrived"
				end
			elseif outcome ~= "arrived" then
				break
			end
		end
	else
		-- NO ROUTE. Previously this drove a straight line at the target, which for
		-- a customer heading to a seat points through the café's front wall.
		--
		-- Try the doorway first when the caller gave us one: walk to `via`, then
		-- on to the target. That is what makes an NPC use the entrance even when
		-- the navmesh has given up (usually because a wide piece of furniture has
		-- sealed the route).
		local straight = os.clock() + (opts.straightTimeout or 12)
		if opts.via and blockedBetween(root, root.Position, target) then
			outcome = moveToward(humanoid, root, opts.via, straight, t0, opts)
			if outcome == "arrived" then
				outcome = moveToward(
					humanoid,
					root,
					target,
					os.clock() + (opts.straightTimeout or 12),
					t0,
					opts
				)
			end
		else
			outcome = moveToward(humanoid, root, target, straight, t0, opts)
		end
	end

	-- LAST RESORT. Teleporting to the goal keeps a stuck NPC from blocking a
	-- queue forever, but it must never carry them through a wall — that is the
	-- bug the owner actually saw. If solid geometry stands between here and the
	-- goal, refuse: `walkTo` returns false and the caller gives up on this trip.
	-- A customer quietly leaving reads far better than one strolling through
	-- brickwork.
	if outcome == "timeout" and not isGone(root) then
		if blockedBetween(root, root.Position, target) then
			outcome = "blocked"
		else
			model:PivotTo(CFrame.new(target + Vector3.new(0, 2, 0)))
		end
	end
	if not isGone(root) then
		humanoid.HipHeight = opts.baseHip
	end
	return outcome == "arrived"
end

return NpcNav
