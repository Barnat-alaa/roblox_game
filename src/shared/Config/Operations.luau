--!strict
-- Active-shift retention tuning. Automatic work is useful, but finite: staff
-- spend shift capacity while producing, serving, and cleaning. Capacity only
-- recovers while the owner is in-game, and hands-on work gives a small boost.

local Operations = {
	maxSatisfaction = 100,
	startingSatisfaction = 86,
	startingCleanliness = 92,
	offlineSatisfactionLossPerHour = 2.5,
	maxOfflineSatisfactionLoss = 30,

	-- ————— shift capacity: WHICH OF THESE IS ACTUALLY LIVE —————
	--
	-- Audited 2026-08-03 (economy fix #2, docs/ECONOMY_ANALYSIS.md §2.3). Capacity
	-- is a real mechanic, but only for the roles that still SPEND it:
	--
	--   Waiter   LIVE — KitchenService charges serviceCapacityPerWorkMinute on
	--                   every serve, so a waiter genuinely runs a shift down.
	--   Cleaner  LIVE — StaffService charges cleanerCapacityPerMess per clean.
	--   Barista  }  producers are limited by WORK-MINUTES per hour instead
	--   Cook     }  (Kitchen.workMinutesBase/PerLevel). While
	--              Kitchen.useProductionPlan is true they never spend capacity
	--              online, so their recovery rates below only matter to the
	--              legacy scheduler and to the offline settlement.
	--
	-- Kept rather than deleted because the legacy path still needs it and the
	-- offline settlement still reads productionCapacityPerWorkMinute. Do NOT wire
	-- producers back into capacity without re-running tools/economy_sim.py: it
	-- would throttle production a second time on top of the work-minute budget.
	staffCapacityMax = 100,
	startingStaffCapacity = 100,
	onlineRecoveryPerMinute = {
		Barista = 0.45, -- legacy scheduler + offline settlement only
		Cook = 0.45, -- legacy scheduler + offline settlement only
		Waiter = 0.35, -- LIVE
		Cleaner = 0.55, -- LIVE
	},
	productionCapacityPerWorkMinute = 1.6, -- legacy scheduler + offline settlement
	serviceCapacityPerWorkMinute = 1.8, -- LIVE (every serve)
	cleanerCapacityPerMess = 3, -- LIVE (every clean)
	manualCapacityRestore = 1.25,

	dirtSpawnSeconds = 55, -- much less frequent (owner: dirt was appearing too often)
	maxDirt = 4,
	cleanlinessLossPerDirt = 11,
	cleanlinessGainPerClean = 13,
	dirtyRejectThreshold = 30,
	dirtyPatienceThreshold = 65,
	minPatienceMultiplier = 0.55,

	-- ————— satisfaction —————
	-- Owner decision 2026-08-03: KEEP, a consequence is coming later. It is still
	-- read by NO decision — it cannot reject a customer, slow a spawn or change a
	-- payout — so it remains PRESENTATIONAL. That is exactly why the numbers below
	-- matter: a bar nobody can act on is judged purely on whether it reads true.
	--
	-- 0.8 → 3.0 on 2026-08-09. Simulated across all ten stages
	-- (docs/ECONOMY_STUDY_2026-08-09.md §6), satisfaction settled at **1–6 out of
	-- 100 at EVERY level**, including a perfectly run maxed café. It has no decay
	-- term, so it is a pure accumulator that pins to whichever side wins — and a
	-- serve granting 0.8 against a walkout costing 6 loses roughly 2:1 when
	-- `demandHeadroom = 1.3` makes ~23% of arrivals unfeedable BY DESIGN. The bar
	-- was therefore empty forever, telling every player their café was failing
	-- completely, which is the exact feeling economy fix #4 existed to remove.
	--
	-- 3.0 is chosen so the bar DISCRIMINATES rather than pins. Measured:
	--
	--   café that is furnished    (4+ seats)   → settles 90–100
	--   café that is under-seated (2 seats)    → settles  3–33
	--
	-- So it now reads as what it is: a live verdict on whether the room can seat
	-- the custom the kitchen is inviting. 4.0 was tested and is too forgiving (an
	-- under-seated café still reads 86); 2.0 leaves a maxed café short of full.
	--
	-- ⚠️ Re-tune these the moment satisfaction GATES something — at that point it
	-- stops being a readout and these become balance numbers.
	satisfactionPerServe = 3.0,
	satisfactionPerManualServe = 5.0,
	satisfactionPerClean = 0.7,
	satisfactionWalkoutLoss = 6,
	satisfactionNoSeatLoss = 8,
	satisfactionDirtyLoss = 9,

	offlineTimeMultiplier = 20,
	offlineEarningsDivisor = 20,
	maxOfflineEarningHours = 8,
}

return Operations
