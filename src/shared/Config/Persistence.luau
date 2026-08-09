--!strict
-- Cross-server session locking (KNOWN_ISSUES → "No ProfileStore session locking").
--
-- ⚠️ SCOPE, stated plainly: this delivers the PROPERTY (one server owns a save at
-- a time) without adopting the ProfileStore *library*. Swapping in ProfileStore
-- would restructure load / save / migrate / reconcile wholesale, and DataService's
-- failure semantics are the most carefully tuned thing in the repo — `saveBlocked`
-- exists because one failed GetAsync used to be able to erase an account. Trading
-- that for a library rewrite immediately before launch is the wrong risk. If
-- ProfileStore is adopted later, this is the behaviour it has to preserve.
--
-- The rule the whole design rests on: **the loser of a race must refuse to
-- write.** A stolen lock costs at most `heartbeatSeconds` of one session's
-- progress. Two servers both writing costs the account.

local Persistence = {
	-- Master switch. false → the pre-2026-08-09 behaviour (no lock record is
	-- written or checked). Kept because persistence is the one system where being
	-- able to fall back without a deploy is worth a branch.
	sessionLocking = true,

	-- How often the owning server re-stamps its lock. Folded into the existing
	-- autosave write, so this costs no extra DataStore budget — it is here to be
	-- reasoned about, not tuned independently.
	--
	-- MUST stay <= Economy.autosaveIntervalSeconds, or a lock goes stale while its
	-- owner is alive and healthy, and sessions start stealing from each other.
	heartbeatSeconds = 60,

	-- A lock older than this is treated as abandoned (the server that held it
	-- crashed without releasing). Three missed heartbeats: long enough that a
	-- DataStore blip or a slow frame cannot orphan a live session, short enough
	-- that a crash does not lock a player out for long.
	--
	-- The floor is the real constraint: below 2x heartbeatSeconds, a single
	-- delayed write makes a healthy server look dead.
	staleAfterSeconds = 180,

	-- A live foreign lock is waited on, not stolen — the common case is a player
	-- hopping servers, where the old server releases within a second or two of
	-- them leaving.
	retryDelaySeconds = 2,
	maxWaitSeconds = 30,

	-- After maxWaitSeconds a fresh-but-unyielding lock is taken anyway. Without
	-- this a ghost session could lock a player out of their own save indefinitely,
	-- which is worse than the bounded cost of a steal: the loser's next save is
	-- REFUSED (SessionLock.canSave), so the steal cannot corrupt anything — it can
	-- only lose the loser's last heartbeat window.
	stealAfterWait = true,
}

return Persistence
