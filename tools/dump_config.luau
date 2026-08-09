--!strict
-- Config → JSON dump for the economy study.
--
-- WHY THIS EXISTS. `tools/rec.json` was a HAND-MAINTAINED copy of the recipe
-- table with no generator behind it. On 2026-08-09 it was six days stale and
-- still claimed espresso spoiled in 240s when the live config said 420 — so every
-- table the simulator produced was quietly wrong. That is the same silent-drift
-- failure SESSION_HANDOFF §4 finding 3 describes, and it is why the simulator
-- could not be trusted to answer "is the economy balanced".
--
-- HOW TO RUN. Open any place built from this repo in Studio, paste this into the
-- command bar (or run it through the Studio MCP with datamodel_type "Edit"), and
-- save the printed JSON over `tools/config.json`. Requiring the real modules is
-- the point: there is no parser to drift, and a renamed field shows up as a
-- missing key rather than as a plausible wrong number.

local HttpService = game:GetService("HttpService")
local Config = game.ReplicatedStorage.Shared.Config

-- Only scalars and nested tables survive; functions and Color3s are dropped
-- because the simulator has no use for them and they do not serialise.
local function plain(value: any, depth: number): any
	local out = {}
	for k, v in value do
		local ty = typeof(v)
		if ty == "number" or ty == "string" or ty == "boolean" then
			out[tostring(k)] = v
		elseif ty == "table" and depth < 3 then
			out[tostring(k)] = plain(v, depth + 1)
		end
	end
	return out
end

local recipes = {}
for id, r in require(Config.Recipes) do
	recipes[id] = {
		id = id,
		price = r.basePrice,
		lvl = r.requiredLevel,
		rep = r.requiredReputation,
		ingcost = r.ingredientCost,
		-- nil for any recipe that cannot be auto-produced — the study reports those.
		pm = r.productionMinutes,
		appliance = r.applianceId,
		role = r.staffRole,
		spoil = r.spoilTime,
		serveTime = r.serveTime,
		category = r.category,
	}
end

local furniture = {}
for id, f in require(Config.Furniture) do
	furniture[id] = {
		id = id,
		price = f.price,
		lvl = f.requiredLevel,
		seats = f.seatCount,
		category = f.category,
		cookable = f.cookable,
	}
end

return HttpService:JSONEncode({
	recipes = recipes,
	furniture = furniture,
	Economy = plain(require(Config.Economy), 0),
	Progression = plain(require(Config.Progression), 0),
	Staff = plain(require(Config.Staff), 0),
	Kitchen = plain(require(Config.Kitchen), 0),
	World = plain(require(Config.World), 0),
	Operations = plain(require(Config.Operations), 0),
	SessionRewards = plain(require(Config.SessionRewards), 0),
	Goals = plain(require(Config.Goals), 0),
	Mischief = plain(require(Config.Mischief), 0),
	Vip = plain(require(Config.Vip), 0),
})
