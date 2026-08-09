--!strict
-- Pure decision logic for cross-server session locking. No DataStore, no
-- DataModel — DataService supplies the record and the clock, this decides.
--
-- Kept pure for the same reason as BoostMath: every branch here is a race that is
-- essentially impossible to reproduce on demand (it needs two live servers and a
-- crash at the right moment), so the only honest verification is to assert the
-- decisions directly. See tests/SessionLock.spec.luau.
--
-- THE STORED SHAPE
--
--   { data = <profile>, lock = { jobId = "...", placeId = 0, heartbeat = 0 } }
--
-- A value with no `data` key is a LEGACY bare profile from before locking
-- existed. Every live save today is that shape, so unwrap must handle it or the
-- feature erases the entire player base on first read.

local Persistence = require(script.Parent.Parent.Config.Persistence)

local SessionLock = {}

export type Lock = {
	jobId: string,
	placeId: number,
	heartbeat: number,
}

export type Record = {
	data: any,
	lock: Lock?,
}

-- What to do with a record we want to own.
export type Decision = "claim" | "wait" | "steal"

-- Split a raw DataStore value into (profile, lock).
--
-- `nil` profile means "no save" — a genuinely new player. That is distinct from
-- a read FAILURE, which never reaches here: DataService keeps that distinction
-- because conflating them is what wipes accounts.
function SessionLock.unwrap(raw: any): (any, Lock?)
	if typeof(raw) ~= "table" then
		return nil, nil
	end
	local record = raw :: any
	-- Legacy: the value IS the profile. Detected by the absence of `data` rather
	-- than the presence of a profile field, so it stays correct as the profile
	-- schema changes.
	if record.data == nil then
		return raw, nil
	end
	local lock: Lock? = nil
	if typeof(record.lock) == "table" then
		local raw_lock = record.lock
		lock = {
			jobId = tostring(raw_lock.jobId or ""),
			placeId = tonumber(raw_lock.placeId) or 0,
			heartbeat = tonumber(raw_lock.heartbeat) or 0,
		}
	end
	return record.data, lock
end

function SessionLock.wrap(profile: any, lock: Lock?): Record
	return { data = profile, lock = lock }
end

function SessionLock.newLock(jobId: string, placeId: number, now: number): Lock
	return { jobId = jobId, placeId = placeId, heartbeat = now }
end

-- A lock nobody has re-stamped inside the stale window belongs to a server that
-- is no longer running.
function SessionLock.isStale(lock: Lock?, now: number): boolean
	if lock == nil then
		return true
	end
	return (now - lock.heartbeat) >= Persistence.staleAfterSeconds
end

-- The core decision. `waitedSeconds` is how long the caller has already been
-- retrying, which is the only thing separating "wait" from "steal".
function SessionLock.decide(
	lock: Lock?,
	jobId: string,
	now: number,
	waitedSeconds: number
): Decision
	-- Free, or already ours (a re-entry after a failed write, or the same server
	-- reloading a player who rejoined it).
	if lock == nil or lock.jobId == jobId then
		return "claim"
	end
	-- Abandoned by a server that is gone.
	if SessionLock.isStale(lock, now) then
		return "claim"
	end
	-- Held and alive. Wait for the owner to release — on a normal server hop that
	-- happens within a second or two of the player leaving.
	if waitedSeconds < Persistence.maxWaitSeconds then
		return "wait"
	end
	-- Held, alive, and not letting go. Taking it is bounded-cost because the loser
	-- refuses its next save (canSave below); leaving it would lock a player out of
	-- their own account indefinitely.
	if Persistence.stealAfterWait then
		return "steal"
	end
	return "wait"
end

-- May this server write? The single rule that makes a steal safe: whoever lost
-- the lock must never write again, or the two servers clobber each other and the
-- account is the thing that pays.
--
-- A record with NO lock is writable: either locking is off, or this is a legacy
-- save being migrated by whoever loaded it.
function SessionLock.canSave(lock: Lock?, jobId: string): boolean
	if lock == nil then
		return true
	end
	return lock.jobId == jobId
end

-- Re-stamp our own lock. Returns nil if it is no longer ours, which the caller
-- must treat as "stop saving" rather than as an error.
function SessionLock.touch(lock: Lock?, jobId: string, placeId: number, now: number): Lock?
	if not SessionLock.canSave(lock, jobId) then
		return nil
	end
	return SessionLock.newLock(jobId, placeId, now)
end

return SessionLock
