"""Social Cafe - full economy + stat-bar simulator (2026-08-09).

WHY A NEW SIMULATOR. `economy_sim.py` modelled "customers spawn on the demand
rate with NO stock check", which stopped being true on 2026-08-09: customers now
pick weighted by what is actually on the shelf. It also read a hand-maintained
`rec.json` that had drifted six days out of date. This one reads
`config.json`, which `dump_config.luau` emits from the LIVE Config modules.

WHAT IT MODELS, tick by tick (10s), against the real server code:
  supply   work-minutes/hour = workMinutesBase + (lvl-1)*workMinutesPerLevel,
           shared across a role's recipes; one appliance = 60 work-min/hour;
           each plan job = 1 serving costing `pm` work-minutes + ingredients
  stock    real lots with expiry, so spoilage is emergent rather than assumed
  demand   arrivals/min from Buzz + seats, CAPPED at planned production x
           demandHeadroom (economy fix #4), floor also clamped to capacity
  seating  a diner holds a seat for ~150s (walk + dining + linger); with no free
           seat the arrival is turned away angry
  ordering THE 2026-08-09 FIX - the dish is chosen weighted by AVAILABLE stock;
           with nothing in stock they order anyway and wait out their patience
  bars     Buzz, Satisfaction, Cleanliness, Reputation/Stars, XP/Level - each
           moved by the same events and constants the server uses
  income   serve payout (staff x0.8) + tips + session gifts + daily goals + VIP

Run:  python economy_study.py
"""
import json, os, random, math

HERE = os.path.dirname(os.path.abspath(__file__))
CFG = json.load(open(os.path.join(HERE, "config.json")))

REC, FURN = CFG["recipes"], CFG["furniture"]
K, E, P = CFG["Kitchen"], CFG["Economy"], CFG["Progression"]
OPS, SR, GOALS, VIP = CFG["Operations"], CFG["SessionRewards"], CFG["Goals"], CFG["Vip"]

TICK = 10                      # seconds per tick
WALK_IN_SECONDS = 12           # walk to the door, queue, sit — measured in Studio
VISIT = WALK_IN_SECONDS + K["diningSeconds"] + K["lingerSeconds"]   # ~147s
XP_FOR_LEVEL = [P["xpForLevel"][str(i)] for i in range(1, P["maxLevel"] + 1)]
REP_FOR_STAR = [P["reputationForStar"][str(i)] for i in range(1, 6)]
ROLE_APPLIANCE = {"Barista": {"coffee_machine"}, "Cook": {"oven", "prep_station"}}

# Session gift expected value per hour, from the weighted table.
_w = sum(r["weight"] for r in SR["rewards"])
GIFT_COINS_EV = sum(r["weight"] / _w * (r["min"] + r["max"]) / 2
                    for r in SR["rewards"] if r["kind"] == "coins")
GIFT_REP_EV = sum(r["weight"] / _w * (r["min"] + r["max"]) / 2
                  for r in SR["rewards"] if r["kind"] == "reputation")
GIFTS_PER_HOUR = 3600 / SR["intervalSeconds"]


def work_minutes(level):
    return K["workMinutesBase"] + (level - 1) * K["workMinutesPerLevel"]


def payout(recipe, staff_served=True):
    """floor(price * servingPayoutFraction), x0.8 when staff carry the plate."""
    base = math.floor(recipe["price"] * K["servingPayoutFraction"])
    if staff_served:
        base = math.floor(base * E["staffPayoutMultiplier"])
    return base


class Cafe:
    def __init__(self, level=1, seats=4, appliances=None, staff=None,
                 menu=None, cook_hired=False, cleaner_hired=False, seed=1,
                 strategy="margin"):
        # strategy: "margin"      -> most coins per work-minute (the optimal play
        #                            the old study assumed)
        #           "throughput"  -> most SERVINGS per work-minute, i.e. the most
        #                            customers fed. Buzz counts customers, not
        #                            coins, so the two diverge sharply.
        self.strategy = strategy
        self.rng = random.Random(seed)
        self.level = level
        self.seats = seats
        self.appliances = appliances or ["coffee_machine"]
        self.staff = staff or {"Barista": 1, "Cook": 0, "Waiter": 1, "Cleaner": 0}
        self.cook_hired, self.cleaner_hired = cook_hired, cleaner_hired
        self.coins = E["startingCoins"]
        self.xp, self.rep = 0, 0
        self.buzz = K["buzzStart"]
        self.satisfaction = OPS["startingSatisfaction"]
        self.cleanliness = OPS["startingCleanliness"]
        self.dirt = 0
        self.lots = {}                # recipe -> [[qty, expires_at], ...]
        self.occupied = []            # seat release timestamps
        self.menu = menu or self._auto_menu()
        self.plan = self._auto_plan()
        self.t = 0.0
        self.work_credit = {"Barista": 0.0, "Cook": 0.0}
        # tallies
        self.served = self.spoiled = self.produced = 0
        self.walk_no_seat = self.walk_no_food = 0
        self.revenue = self.tips = self.ingredients = 0.0
        self.gift_coins = 0.0

    # ---- setup helpers -------------------------------------------------
    def unlocked(self):
        return [r for r in REC.values()
                if r["lvl"] <= self.level and r["rep"] <= self.rep]

    def _auto_menu(self):
        """A sensible player's menu: the best coins-per-work-minute dishes they
        can actually make, capped at maxMenuSlots like the real UI."""
        avail = [r for r in self.unlocked()
                 if r["pm"] and any(a in self.appliances for a in ROLE_APPLIANCE[r["role"]])
                 and (r["role"] != "Cook" or self.cook_hired)]
        avail.sort(key=self._rank)
        return [r["id"] for r in avail[:K["maxMenuSlots"]]]

    def _rank(self, r):
        if self.strategy == "throughput":
            return r["pm"]                                   # cheapest minutes first
        return -(payout(r) - r["ingcost"]) / r["pm"]         # richest minutes first

    def _auto_plan(self):
        """Spend each role's hourly work-minute budget on its menu dishes, best
        margin first — the same rule handleSetPlan enforces."""
        plan = {}
        for role in ("Barista", "Cook"):
            if self.staff.get(role, 0) <= 0:
                continue
            budget = work_minutes(self.staff[role])
            machines = sum(1 for a in self.appliances if a in ROLE_APPLIANCE[role])
            budget = min(budget, machines * 60)     # an appliance does 60 min/hour
            mine = [REC[m] for m in self.menu if REC[m]["role"] == role and REC[m]["pm"]]
            mine.sort(key=self._rank)
            for r in mine:
                if budget <= 0:
                    break
                n = int(budget // r["pm"])
                if n > 0:
                    plan[r["id"]] = n
                    budget -= n * r["pm"]
        return plan

    # ---- stock ---------------------------------------------------------
    def available(self, rid):
        return sum(q for q, exp in self.lots.get(rid, []) if exp > self.t)

    def total_stock(self):
        return sum(self.available(r) for r in self.plan)

    def add_lot(self, rid, qty):
        self.lots.setdefault(rid, []).append([qty, self.t + REC[rid]["spoil"]])

    def expire(self):
        for rid, lots in self.lots.items():
            keep = []
            for q, exp in lots:
                if exp > self.t:
                    keep.append([q, exp])
                else:
                    self.spoiled += q
            self.lots[rid] = keep

    def take(self, rid):
        """FIFO: the earliest-expiring lot goes first, like consumeRecipe."""
        lots = sorted(self.lots.get(rid, []), key=lambda l: l[1])
        for lot in lots:
            if lot[0] > 0 and lot[1] > self.t:
                lot[0] -= 1
                self.lots[rid] = [l for l in lots if l[0] > 0]
                return True
        return False

    # ---- rates ---------------------------------------------------------
    def planned_per_min(self):
        """GetPlannedProductionPerMinute: servings/hour the plan really delivers."""
        per_hour = 0
        for role in ("Barista", "Cook"):
            if self.staff.get(role, 0) <= 0:
                continue
            budget = work_minutes(self.staff[role])
            machines = sum(1 for a in self.appliances if a in ROLE_APPLIANCE[role])
            budget = min(budget, machines * 60)
            used = 0
            for rid, n in self.plan.items():
                r = REC[rid]
                if r["role"] != role or not r["pm"]:
                    continue
                if not any(a in self.appliances for a in ROLE_APPLIANCE[role]):
                    continue
                afford = max(0, min(n, int((budget - used) // r["pm"])))
                used += afford * r["pm"]
                per_hour += afford
        return per_hour / 60

    def arrivals_per_min(self):
        """GetDemandRate, including the fix-#4 production cap."""
        rate = (K["spawnRateBasePerMinute"]
                + (K["spawnRateBestPerMinute"] - K["spawnRateBasePerMinute"])
                * (self.buzz / K["buzzMax"])
                + max(0, self.seats - 4) * K["spawnRatePerExtraSeat"])
        cap = (K["spawnRatePerWaiterCap"] if self.staff.get("Waiter", 0) > 0
               else K["spawnRateNoWaiterCap"])
        if K["useDemandCap"]:
            cap = min(cap, self.planned_per_min() * K["demandHeadroom"])
        rate = min(rate, cap)
        return max(min(K["spawnRateMinPerMinute"], cap), rate)

    # ---- the loop ------------------------------------------------------
    def produce(self):
        """Each role burns work-minutes at 1 per real minute, emitting servings."""
        for role in ("Barista", "Cook"):
            if self.staff.get(role, 0) <= 0:
                continue
            budget = work_minutes(self.staff[role])
            machines = sum(1 for a in self.appliances if a in ROLE_APPLIANCE[role])
            budget = min(budget, machines * 60)
            self.work_credit[role] += budget * (TICK / 3600)
            mine = [rid for rid in self.plan if REC[rid]["role"] == role and REC[rid]["pm"]]
            mine.sort(key=lambda rid: self._rank(REC[rid]))
            progressed = True
            while progressed:
                progressed = False
                for rid in mine:
                    r = REC[rid]
                    # Don't cook past the shelf: the real kitchen keeps making,
                    # which is exactly why spoilage is worth measuring.
                    if self.work_credit[role] >= r["pm"]:
                        self.work_credit[role] -= r["pm"]
                        self.add_lot(rid, 1)
                        self.produced += 1
                        self.ingredients += r["ingcost"]
                        self.coins -= r["ingcost"]
                        self.xp += K["xpPerCollect"]
                        progressed = True
                        break

    def order_choice(self):
        """THE 2026-08-09 FIX: weighted by real available stock."""
        stocked = [(rid, self.available(rid)) for rid in self.menu if self.available(rid) > 0]
        if stocked:
            total = sum(n for _, n in stocked)
            roll = self.rng.uniform(0, total)
            for rid, n in stocked:
                roll -= n
                if roll <= 0:
                    return rid, True
            return stocked[-1][0], True
        return (self.rng.choice(self.menu), False) if self.menu else (None, False)

    def free_seats(self):
        self.occupied = [t for t in self.occupied if t > self.t]
        return self.seats - len(self.occupied)

    def arrive(self):
        if self.free_seats() <= 0:
            self.walk_no_seat += 1
            self.buzz = max(0, self.buzz + K["buzzPerWalkout"])
            self.satisfaction = max(0, self.satisfaction - OPS["satisfactionNoSeatLoss"])
            return
        if self.cleanliness < OPS["dirtyRejectThreshold"]:
            self.walk_no_food += 1
            self.buzz = max(0, self.buzz + K["buzzPerWalkout"])
            self.satisfaction = max(0, self.satisfaction - OPS["satisfactionDirtyLoss"])
            return
        rid, had_stock = self.order_choice()
        if rid is None:
            return
        self.occupied.append(self.t + VISIT)
        if had_stock and self.take(rid):
            r = REC[rid]
            got = payout(r)
            self.revenue += got
            self.coins += got
            if self.rng.random() < E["tipChancePercent"] / 100:
                tip = math.floor(r["price"] * E["tipFraction"])
                self.tips += tip
                self.coins += tip
            self.served += 1
            self.xp += math.floor(E["xpPerServe"] * E["staffXpMultiplier"])
            self.rep += E["reputationPerServe"]
            self.buzz = min(K["buzzMax"], self.buzz + K["buzzPerFedCustomer"])
            self.satisfaction = min(OPS["maxSatisfaction"],
                                    self.satisfaction + OPS["satisfactionPerServe"])
            self.dirt = min(OPS["maxDirt"], self.dirt + 1)
        else:
            # Ordered something the kitchen could not produce in time.
            self.walk_no_food += 1
            self.buzz = max(0, self.buzz + K["buzzPerWalkout"])
            self.satisfaction = max(0, self.satisfaction - OPS["satisfactionWalkoutLoss"])

    def tick(self):
        self.t += TICK
        self.expire()
        self.produce()
        # arrivals (Poisson-ish)
        lam = self.arrivals_per_min() * (TICK / 60)
        n = 0
        while self.rng.random() < lam - n and n < 10:
            n += 1
        for _ in range(int(lam) + n):
            self.arrive()
        # dirt and cleaning
        if int(self.t) % OPS["dirtSpawnSeconds"] < TICK and self.dirt > 0:
            self.cleanliness = max(0, self.cleanliness - OPS["cleanlinessLossPerDirt"])
        # An ACTIVE player cleans. Without this the model lets cleanliness fall to
        # zero and `dirtyRejectThreshold` turns EVERY customer away, which is what
        # made the first run of this study report 1% of production sold at level 1
        # — flatly contradicted by a live Studio measurement of 50%. The study's
        # premise (inherited from ECONOMY_ANALYSIS) is a player making the best
        # choices, and mopping when the bar drops is one of them.
        cleaning = self.cleaner_hired or self.cleanliness < OPS["dirtyPatienceThreshold"]
        if cleaning and self.cleanliness < 100:
            self.cleanliness = min(100, self.cleanliness + OPS["cleanlinessGainPerClean"] * (TICK / 60))
            self.satisfaction = min(OPS["maxSatisfaction"], self.satisfaction + OPS["satisfactionPerClean"] * (TICK / 60))
            self.dirt = max(0, self.dirt - 1)
        # buzz decay
        self.buzz = max(0, self.buzz - self.buzz * K["buzzDecayPerMinute"] * (TICK / 60))
        # level / stars
        while self.level < P["maxLevel"] and self.xp >= XP_FOR_LEVEL[self.level]:
            self.level += 1

    def run(self, hours):
        for _ in range(int(hours * 3600 / TICK)):
            self.tick()
        # passive income over the same window
        self.gift_coins = GIFT_COINS_EV * GIFTS_PER_HOUR * hours
        self.rep += GIFT_REP_EV * GIFTS_PER_HOUR * hours
        self.coins += self.gift_coins
        return self

    # ---- readouts ------------------------------------------------------
    def stars(self):
        return sum(1 for t in REP_FOR_STAR if self.rep >= t)

    def summary(self, hours):
        arrivals = self.served + self.walk_no_seat + self.walk_no_food
        return dict(
            level=self.level, seats=self.seats,
            prod_hr=self.produced / hours, served_hr=self.served / hours,
            spoiled_hr=self.spoiled / hours,
            sold_pct=100 * self.served / max(1, self.produced),
            arrivals_hr=arrivals / hours,
            turned_seat=100 * self.walk_no_seat / max(1, arrivals),
            turned_food=100 * self.walk_no_food / max(1, arrivals),
            cafe_hr=(self.revenue + self.tips) / hours,
            ing_hr=self.ingredients / hours,
            net_hr=(self.revenue + self.tips - self.ingredients) / hours,
            gift_hr=GIFT_COINS_EV * GIFTS_PER_HOUR,
            buzz=self.buzz, sat=self.satisfaction, clean=self.cleanliness,
            rep=self.rep, stars=self.stars(),
            occupancy=self.arrivals_per_min() * VISIT / 60,
        )
