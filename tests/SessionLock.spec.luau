--!strict
-- Contract tests for cross-server session locking.
--
-- Every branch here is a race that needs two live servers and a crash at the
-- right moment to reproduce, so asserting the decisions directly is the only
-- honest verification available without a published place. The Studio MCP cannot
-- drive a second server (SESSION_HANDOFF §5.2), so the two-server race itself
-- stays owner-verified — exactly like two-player mischief.
--
-- The rule everything rests on: the LOSER OF A RACE MUST REFUSE TO WRITE.
-- A stolen lock costs one heartbeat window of progress. Two servers writing one
-- key costs the account.

return function()
	local ReplicatedStorage = game:GetService("ReplicatedStorage")
	local SessionLock = require(ReplicatedStorage.Shared.Utilities.SessionLock)
	local Persistence = require(ReplicatedStorage.Shared.Config.Persistence)
	local Economy = require(ReplicatedStorage.Shared.Config.Economy)

	local US = "job-us"
	local THEM = "job-them"
	local NOW = 1_000_000

	local function lockAt(jobId: string, heartbeat: number)
		return { jobId = jobId, placeId = 1, heartbeat = heartbeat }
	end

	describe("Config invariants", function()
		it("keeps the stale window longer than the autosave that refreshes it", function()
			-- The autosave IS the heartbeat. If autosave were the slower of the two,
			-- a healthy server's lock would expire between its own writes and other
			-- servers would steal from live sessions.
			expect(Persistence.staleAfterSeconds > Economy.autosaveIntervalSeconds).to.equal(true)
		end)

		it("leaves room for more than one missed heartbeat", function()
			-- A single delayed DataStore write must not make a live server look dead.
			expect(Persistence.staleAfterSeconds >= 2 * Persistence.heartbeatSeconds).to.equal(true)
		end)

		it("cannot wait forever", function()
			expect(Persistence.maxWaitSeconds > 0).to.equal(true)
			expect(Persistence.retryDelaySeconds > 0).to.equal(true)
		end)
	end)

	describe("Unwrapping the stored value", function()
		it("reads a LEGACY bare profile — every save written before 2026-08-09", function()
			-- Getting this wrong erases the entire existing player base on first
			-- read, which is why it is the first assertion in the file.
			local legacy = { coins = 250, level = 3 }
			local profile, lock = SessionLock.unwrap(legacy)
			expect(profile).to.equal(legacy)
			expect(profile.coins).to.equal(250)
			expect(lock).to.equal(nil)
		end)

		it("reads a wrapped record", function()
			local record = SessionLock.wrap({ coins = 7 }, lockAt(US, NOW))
			local profile, lock = SessionLock.unwrap(record)
			expect(profile.coins).to.equal(7)
			expect(lock).to.be.ok()
			expect((lock :: any).jobId).to.equal(US)
		end)

		it("treats a missing or non-table value as a first-time player", function()
			local profile, lock = SessionLock.unwrap(nil)
			expect(profile).to.equal(nil)
			expect(lock).to.equal(nil)
			expect((SessionLock.unwrap("corrupt"))).to.equal(nil)
		end)

		it("survives a malformed lock rather than throwing mid-load", function()
			local profile, lock = SessionLock.unwrap({ data = { coins = 1 }, lock = "nonsense" })
			expect(profile.coins).to.equal(1)
			expect(lock).to.equal(nil)
		end)

		it("defaults missing lock fields instead of propagating nil", function()
			local _, lock = SessionLock.unwrap({ data = {}, lock = {} })
			expect(lock).to.be.ok()
			expect((lock :: any).jobId).to.equal("")
			expect((lock :: any).heartbeat).to.equal(0)
			-- heartbeat 0 is ancient, so a lock this broken is stale and claimable
			-- rather than a permanent lockout.
			expect(SessionLock.isStale(lock, NOW)).to.equal(true)
		end)
	end)

	describe("Claiming", function()
		it("claims a save nobody holds", function()
			expect(SessionLock.decide(nil, US, NOW, 0)).to.equal("claim")
		end)

		it("claims a lock this same server already holds", function()
			-- A rejoin onto the same server, or a retry after a failed write.
			expect(SessionLock.decide(lockAt(US, NOW - 5), US, NOW, 0)).to.equal("claim")
		end)

		it("claims a lock left behind by a crashed server", function()
			local dead = lockAt(THEM, NOW - Persistence.staleAfterSeconds - 1)
			expect(SessionLock.decide(dead, US, NOW, 0)).to.equal("claim")
		end)

		it("waits on a lock a live server is still stamping", function()
			local alive = lockAt(THEM, NOW - 1)
			expect(SessionLock.decide(alive, US, NOW, 0)).to.equal("wait")
		end)

		it("keeps waiting right up to the limit, then steals", function()
			local alive = lockAt(THEM, NOW - 1)
			local justUnder = Persistence.maxWaitSeconds - 1
			expect(SessionLock.decide(alive, US, NOW, justUnder)).to.equal("wait")
			expect(SessionLock.decide(alive, US, NOW, Persistence.maxWaitSeconds)).to.equal("steal")
		end)

		it("treats the stale boundary as claimable, not as a hang", function()
			local boundary = lockAt(THEM, NOW - Persistence.staleAfterSeconds)
			expect(SessionLock.isStale(boundary, NOW)).to.equal(true)
			expect(SessionLock.decide(boundary, US, NOW, 0)).to.equal("claim")
		end)

		it("does not call a lock stale one second early", function()
			local fresh = lockAt(THEM, NOW - Persistence.staleAfterSeconds + 1)
			expect(SessionLock.isStale(fresh, NOW)).to.equal(false)
		end)
	end)

	describe("Refusing to write — the rule a steal is safe because of", function()
		it("lets the holder save", function()
			expect(SessionLock.canSave(lockAt(US, NOW), US)).to.equal(true)
		end)

		it("REFUSES the server whose lock was taken", function()
			-- Without this, a steal means two servers writing one key.
			expect(SessionLock.canSave(lockAt(THEM, NOW), US)).to.equal(false)
		end)

		it("refuses even while the foreign lock is stale", function()
			-- Staleness is a reason to CLAIM at load time, never a reason to write
			-- over someone at save time — we may simply have been slow.
			local old = lockAt(THEM, NOW - Persistence.staleAfterSeconds - 100)
			expect(SessionLock.canSave(old, US)).to.equal(false)
		end)

		it("allows an unlocked record, so legacy saves still migrate", function()
			expect(SessionLock.canSave(nil, US)).to.equal(true)
		end)
	end)

	describe("Heartbeat", function()
		it("re-stamps our own lock to now", function()
			local touched = SessionLock.touch(lockAt(US, NOW - 50), US, 1, NOW)
			expect(touched).to.be.ok()
			expect((touched :: any).heartbeat).to.equal(NOW)
			expect((touched :: any).jobId).to.equal(US)
		end)

		it("returns nil once the lock is someone else's", function()
			-- The caller must read this as "stop saving", not as an error.
			expect(SessionLock.touch(lockAt(THEM, NOW), US, 1, NOW)).to.equal(nil)
		end)

		it("keeps a freshly touched lock well clear of stale", function()
			local touched = SessionLock.touch(nil, US, 1, NOW)
			expect(SessionLock.isStale(touched, NOW + Persistence.heartbeatSeconds)).to.equal(false)
		end)
	end)

	describe("A full server-hop, step by step", function()
		it("hands the save over without either server writing over the other", function()
			-- Server A owns it.
			local record = SessionLock.wrap({ coins = 100 }, SessionLock.newLock(US, 1, NOW))

			-- Player leaves A: final save + release, in one write.
			local _, held = SessionLock.unwrap(record)
			expect(SessionLock.canSave(held, US)).to.equal(true)
			record = SessionLock.wrap({ coins = 140 }, nil)

			-- Server B loads: lock is free, so no waiting at all.
			local profile, freeLock = SessionLock.unwrap(record)
			expect(profile.coins).to.equal(140)
			expect(SessionLock.decide(freeLock, THEM, NOW + 1, 0)).to.equal("claim")

			-- A, if it somehow tried to save again, is now refused.
			record = SessionLock.wrap(profile, SessionLock.newLock(THEM, 1, NOW + 1))
			local _, bLock = SessionLock.unwrap(record)
			expect(SessionLock.canSave(bLock, US)).to.equal(false)
			expect(SessionLock.canSave(bLock, THEM)).to.equal(true)
		end)

		it("recovers a save stranded by a crashed server", function()
			-- A crashed: no leave handler ran, so the lock is still stamped.
			local record = SessionLock.wrap({ coins = 100 }, SessionLock.newLock(US, 1, NOW))
			local _, stranded = SessionLock.unwrap(record)

			-- B tries immediately: A only just stopped, so B waits rather than
			-- assuming the worst.
			expect(SessionLock.decide(stranded, THEM, NOW + 5, 0)).to.equal("wait")

			-- Once the stale window passes, B claims it and the save is recovered.
			local later = NOW + Persistence.staleAfterSeconds
			expect(SessionLock.decide(stranded, THEM, later, 0)).to.equal("claim")
		end)
	end)
end
