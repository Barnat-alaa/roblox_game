--!strict
-- Session + playtime reward tuning (owner bug 1, 2026-07-26). A gift is granted
-- the moment a player connects, and another for every `intervalSeconds` of
-- CONNECTED play, with a live countdown pill on the HUD. Pure data;
-- SessionRewardService reads it, RewardMath.rollReward rolls it.
--
-- Rails (HANDOFF §1): EARNED by playing, never paid, no fake urgency — the
-- countdown only ever counts DOWN to something good, and the odds never touch
-- money. The rewards are deliberately modest so they season the loop instead of
-- dwarfing it (the VIP gift box in Config/Gifts is the big one).
local Gifts = require(script.Parent.Gifts)

export type SessionConfig = {
	enabled: boolean,
	intervalSeconds: number, -- connected seconds between playtime gifts
	broadcastSeconds: number, -- how often the server re-sends the countdown target
	rewards: { Gifts.GiftReward }, -- weighted table, same shape as the gift box
}

local SessionRewards: SessionConfig = {
	enabled = true,
	intervalSeconds = 900, -- 15 minutes
	broadcastSeconds = 10, -- covers the join/late-load race + corrects clock drift
	-- Rebalanced twice. Economy fix #8 (2026-08-03) cut these from 84.5 coins a
	-- gift (338/hour for doing nothing) to ~27 a gift, 110/hour — and its comment
	-- claimed that was "roughly 30% of a mid-game café".
	--
	-- ⚠️ THAT ESTIMATE WAS WRONG BY ~3.5x, and this is a worked example of why a
	-- number should never be tuned against a stale model. It was derived from the
	-- pre-fix-#4 economy where a café earned ~390 coins/hour. Simulation against
	-- the LIVE loop (docs/ECONOMY_STUDY_2026-08-09.md §7) measures a mid-game café
	-- at **113/hour** — so 110 was not 30% of the café, it was **97%** of it. A
	-- player idling on the plaza still earned as much as one running a café well,
	-- which is precisely what fix #8 set out to stop, and the ratio looked solved
	-- on paper for six days while being wrong in play.
	--
	-- 2026-08-09: cut to ~12.4 a gift, **~49/hour**. Measured effect on the café's
	-- share of total income: L3 34% → 51%, L6+ 49% → 66%. Playing now beats idling
	-- from **level 2** instead of level 6.
	--
	-- The band structure is unchanged — same four tiers, same weights, same
	-- reputation payout — so the moment-to-moment feel of opening a gift is the
	-- same. Only the coin amounts moved.
	rewards = {
		{ weight = 50, kind = "coins", min = 5, max = 13, label = "Coins" },
		{ weight = 25, kind = "coins", min = 16, max = 27, label = "Coins" },
		{ weight = 20, kind = "reputation", min = 8, max = 18, label = "Reputation" },
		{ weight = 5, kind = "coins", min = 40, max = 59, label = "Big Coins" },
	},
}

return SessionRewards
