--!strict
-- Analytics sink. Structured events go to Output (unchanged, and still the only
-- thing visible during a Studio playtest) AND to Roblox's AnalyticsService, which
-- is what puts funnels and drop-off on the Creator Dashboard.
--
-- The ~30 existing `Track` / `TrackOnce` call sites are UNCHANGED by design: the
-- whole translation into Roblox's shapes lives in `Config/Analytics` +
-- `Utilities/AnalyticsMap`, so no service has to know about custom-field slots,
-- funnel indices, or which argument wants an EnumItem rather than a string.
--
-- ⚠️ Nothing here throws on a malformed call — the live API warns to Output and
-- drops the event. Every Roblox call is therefore pcall-wrapped (telemetry must
-- never be able to break the game) AND the shapes are unit-tested, because a
-- pcall cannot tell you an event was accepted-then-discarded.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local RobloxAnalytics = game:GetService("AnalyticsService")

local Shared = ReplicatedStorage.Shared
local Config = require(Shared.Config.Analytics)
local AnalyticsMap = require(Shared.Utilities.AnalyticsMap)
local Log = require(Shared.Utilities.Log)

local AnalyticsService = {}
AnalyticsService.Name = "AnalyticsService"

local firedOnce: { [number]: { [string]: boolean } } = {}
-- One id per player per SESSION, so the primary funnel measures "of the players
-- who joined, how many reached step N before leaving". Deliberately not
-- persisted: a funnel that spanned days would report a conversion rate that no
-- single session ever achieved.
local funnelSession: { [number]: string } = {}

-- Whether anything at all is forwarded to Roblox. Studio is excluded by default
-- for the same reason DataService pins Studio to the DEV store: a playtest of the
-- PUBLISHED place would otherwise file developer noise into the live funnel.
local function forwarding(): boolean
	if not Config.enabled then
		return false
	end
	if RunService:IsStudio() and not Config.logInStudio then
		return false
	end
	return true
end

-- Every Roblox analytics call goes through here. `label` is only for the warning,
-- which is rate-limited to once per label per server — a broken call in a
-- per-customer event would otherwise spam Output faster than the game runs.
local warned: { [string]: boolean } = {}
local function guarded(label: string, fn: () -> ())
	local ok, err = pcall(fn)
	if not ok and not warned[label] then
		warned[label] = true
		Log.warn("[analytics] Roblox", label, "failed (further warnings suppressed):", err)
	end
end

local function funnelSessionId(player: Player): string
	local existing = funnelSession[player.UserId]
	if existing then
		return existing
	end
	local id = HttpService:GenerateGUID(false)
	funnelSession[player.UserId] = id
	return id
end

-- ————— public API —————

function AnalyticsService.Track(
	_self: any,
	player: Player,
	eventName: string,
	params: { [string]: any }?
)
	local encoded = if params then HttpService:JSONEncode(params) else "{}"
	Log.info("[analytics]", player.Name, eventName, encoded)

	if not forwarding() then
		return
	end

	local value = AnalyticsMap.value(eventName, params)
	local fields = AnalyticsMap.customFields(eventName, params)
	guarded("LogCustomEvent", function()
		RobloxAnalytics:LogCustomEvent(player, eventName, value, fields)
	end)

	-- Config-driven: an event listed in `primaryFunnel.steps` also advances the
	-- funnel, so the funnel needs no call sites of its own.
	local stepNumber, stepName = AnalyticsMap.funnelStep(eventName)
	if stepNumber and stepName then
		local sessionId = funnelSessionId(player)
		guarded("LogFunnelStepEvent", function()
			RobloxAnalytics:LogFunnelStepEvent(
				player,
				Config.primaryFunnel.name,
				sessionId,
				stepNumber,
				stepName
			)
		end)
	end
end

function AnalyticsService.TrackOnce(
	self: any,
	player: Player,
	eventName: string,
	params: { [string]: any }?
)
	local set = firedOnce[player.UserId]
	if not set then
		set = {}
		firedOnce[player.UserId] = set
	end
	if set[eventName] then
		return
	end
	set[eventName] = true
	AnalyticsService.Track(self, player, eventName, params)
end

-- Roblox's built-in new-player funnel. Separate from the primary funnel because
-- the dashboard gives onboarding its own report, and because this one is
-- genuinely once-per-player: `ProgressionService` only accepts step
-- `tutorialStep + 1` and freezes at `tutorialCompleted`, so a step cannot repeat.
function AnalyticsService.TrackOnboardingStep(
	_self: any,
	player: Player,
	stepNumber: number,
	stepName: string
)
	Log.info("[analytics]", player.Name, "onboarding_step", stepNumber, stepName)
	if not forwarding() or not Config.onboarding.enabled then
		return
	end
	if stepNumber < 1 or stepNumber ~= math.floor(stepNumber) then
		return
	end
	guarded("LogOnboardingFunnelStepEvent", function()
		RobloxAnalytics:LogOnboardingFunnelStepEvent(player, stepNumber, stepName)
	end)
end

-- A coin flow. Called from EconomyService only — see Config/Analytics.economy for
-- why the two mutation points are the right place rather than the 28 call sites.
--
-- `isSource` true = coins entering the player's balance, false = leaving.
function AnalyticsService.TrackEconomy(
	_self: any,
	player: Player,
	isSource: boolean,
	amount: number,
	endingBalance: number,
	sku: string?
)
	if not forwarding() or not Config.economy.enabled then
		return
	end
	if amount <= 0 or amount ~= amount then
		return
	end
	local flow = if isSource
		then Enum.AnalyticsEconomyFlowType.Source
		else Enum.AnalyticsEconomyFlowType.Sink
	local resolvedSku = AnalyticsMap.sku(sku)
	-- MEASURED: arg #6 must be the transaction type's NAME. The EnumItem warns
	-- "argument #6 expects a string, but EnumItem was passed" and is dropped.
	local transaction = AnalyticsMap.transactionType(sku)
	guarded("LogEconomyEvent", function()
		RobloxAnalytics:LogEconomyEvent(
			player,
			flow,
			Config.economy.currencyName,
			amount,
			math.max(0, math.floor(endingBalance)),
			transaction,
			resolvedSku
		)
	end)
end

-- ————— lifecycle —————

local function onPlayerAdded(player: Player)
	-- Step 1 of the primary funnel; the funnel step itself is fired by Track via
	-- Config.primaryFunnel.
	AnalyticsService:Track(player, "session_started", {})
	if Config.onboarding.enabled then
		AnalyticsService:TrackOnboardingStep(player, 1, Config.onboarding.joinStepName)
	end
end

local function onPlayerRemoving(player: Player)
	AnalyticsService:Track(player, "session_ended", {})
	firedOnce[player.UserId] = nil
	funnelSession[player.UserId] = nil
end

function AnalyticsService.Start(_self: any)
	-- Catch-up before connecting, so a player who joined while services were
	-- still booting is not missing from the funnel entirely.
	for _, player in Players:GetPlayers() do
		task.spawn(onPlayerAdded, player)
	end
	Players.PlayerAdded:Connect(onPlayerAdded)
	Players.PlayerRemoving:Connect(onPlayerRemoving)

	if forwarding() then
		Log.info("AnalyticsService ready (forwarding to Roblox AnalyticsService)")
	else
		Log.info("AnalyticsService ready (Output only - not forwarding)")
	end
end

return AnalyticsService
