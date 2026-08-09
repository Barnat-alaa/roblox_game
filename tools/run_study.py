"""Drives economy_study.py and prints every table in docs/ECONOMY_STUDY.md.

Run:  python run_study.py
"""
from economy_study import Cafe, REC, FURN, K, E, P, OPS, VIP, GOALS, work_minutes, payout, VISIT, GIFT_COINS_EV, GIFTS_PER_HOUR
import math

HOURS = 6           # long enough for Buzz and the bars to settle
SEED = 7


def stage(level, seats, cook=False, cleaner=False, appliances=None, hours=HOURS, strategy="margin"):
    apps = appliances or (["coffee_machine"] if level < 2 else
                          ["coffee_machine", "oven", "prep_station"])
    if not cook:
        apps = [a for a in apps if a == "coffee_machine"]
    staff = {"Barista": level, "Cook": level if cook else 0,
             "Waiter": max(1, level // 2), "Cleaner": 1 if cleaner else 0}
    c = Cafe(level=level, seats=seats, appliances=apps, staff=staff,
             cook_hired=cook, cleaner_hired=cleaner, seed=SEED, strategy=strategy)
    c.run(hours)
    return c.summary(hours), c


def rule(t):
    print("\n" + t)
    print("-" * len(t))


print("=" * 78)
print("SOCIAL CAFE - ECONOMY + STAT-BAR STUDY")
print(f"simulated {HOURS}h per stage, 10s ticks, against the LIVE config")
print("=" * 78)

# ---------------------------------------------------------------- 1
rule("1. THE SUPPLY CEILING - what a kitchen can physically make")
print(f"{'staff lvl':>9}{'work-min/hr':>13}{'1 machine':>11}{'2 machines':>12}{'3 machines':>12}  binding")
for lvl in (1, 3, 5, 7, 10):
    wm = work_minutes(lvl)
    print(f"{lvl:>9}{wm:>13}{min(wm,60):>11}{min(wm,120):>12}{min(wm,180):>12}  "
          f"{'staff budget' if wm <= 60 else 'appliances'}")

# ---------------------------------------------------------------- 2
rule("2. THE RECIPE LADDER - coins per work-minute (the only figure that matters)")
print(f"{'recipe':16}{'lvl':>4}{'pm':>6}{'price':>7}{'payout':>8}{'ing':>5}{'net/work-min':>14}{'spoil':>7}")
rows = []
for r in sorted(REC.values(), key=lambda r: (r["lvl"], r["price"])):
    if not r["pm"]:
        print(f"{r['id']:16}{r['lvl']:>4}{'--':>6}{r['price']:>7}{'--':>8}{r['ingcost']:>5}"
              f"{'CANNOT BE PLANNED':>14}{r['spoil']//60:>6}m")
        continue
    net = (payout(r) - r["ingcost"]) / r["pm"]
    rows.append((r["id"], net))
    print(f"{r['id']:16}{r['lvl']:>4}{r['pm']:>6}{r['price']:>7}{payout(r):>8}{r['ingcost']:>5}{net:>14.2f}{r['spoil']//60:>6}m")
best, worst = max(rows, key=lambda x: x[1]), min(rows, key=lambda x: x[1])
print(f"\nspread: {worst[0]} {worst[1]:.2f} -> {best[0]} {best[1]:.2f}  ({best[1]/worst[1]:.1f}x across the game)")

# ---------------------------------------------------------------- 3
rule("3. THE ROOM - occupancy and how many seats each stage needs")
print(f"{'lvl':>4}{'prod/min':>10}{'arrivals/min':>14}{'in room':>9}{'seats needed':>14}")
for lvl in range(1, 11):
    _, c = stage(lvl, seats=99, cook=lvl >= 4)
    print(f"{lvl:>4}{c.planned_per_min():>10.2f}{c.arrivals_per_min():>14.2f}"
          f"{c.arrivals_per_min()*VISIT/60:>9.1f}{math.ceil(c.arrivals_per_min()*VISIT/60):>14}")

# ---------------------------------------------------------------- 4
rule("4. SEATS vs LEVEL - % of arrivals turned away for no chair")
seat_opts = [2, 4, 6, 8, 12]
print(f"{'lvl':>4}" + "".join(f"{s:>8} seats" for s in seat_opts))
for lvl in (1, 3, 5, 7, 10):
    line = f"{lvl:>4}"
    for s in seat_opts:
        d, _ = stage(lvl, seats=s, cook=lvl >= 4)
        line += f"{d['turned_seat']:>13.0f}%"
    print(line)

# ---------------------------------------------------------------- 5
rule("5. THE WHOLE CAFE PER STAGE (seats sized to the room)")
print(f"{'lvl':>4}{'seats':>6}{'prod/h':>8}{'served/h':>10}{'spoiled/h':>11}{'sold%':>7}"
      f"{'net/h':>8}{'gifts/h':>9}{'buzz':>7}{'sat':>6}{'stars':>6}")
stages = []
for lvl in range(1, 11):
    _, probe = stage(lvl, seats=99, cook=lvl >= 4)
    seats = max(2, math.ceil(probe.arrivals_per_min() * VISIT / 60))
    d, c = stage(lvl, seats=seats, cook=lvl >= 4, cleaner=lvl >= 6)
    stages.append((lvl, seats, d))
    print(f"{lvl:>4}{seats:>6}{d['prod_hr']:>8.0f}{d['served_hr']:>10.0f}{d['spoiled_hr']:>11.1f}"
          f"{d['sold_pct']:>7.0f}{d['net_hr']:>8.0f}{d['gift_hr']:>9.0f}{d['buzz']:>7.1f}"
          f"{d['sat']:>6.0f}{d['stars']:>6}")

# ---------------------------------------------------------------- 6
rule("6. THE STAT BARS - where each one settles, and what moves it")
l1 = stages[0][2]
l10 = stages[-1][2]
print(f"{'bar':16}{'range':>12}{'L1':>9}{'L10':>9}  driver")
print(f"{'Buzz':16}{'0-105':>12}{l1['buzz']:>9.1f}{l10['buzz']:>9.1f}  "
      f"+{K['buzzPerFedCustomer']}/served {K['buzzPerWalkout']}/walkout, -{K['buzzDecayPerMinute']*100:.1f}%/min decay")
print(f"{'Satisfaction':16}{'0-100':>12}{l1['sat']:>9.0f}{l10['sat']:>9.0f}  "
      f"+{OPS['satisfactionPerServe']}/served -{OPS['satisfactionWalkoutLoss']}/walkout -{OPS['satisfactionNoSeatLoss']}/no-seat")
print(f"{'Cleanliness':16}{'0-100':>12}{l1['clean']:>9.0f}{l10['clean']:>9.0f}  "
      f"-{OPS['cleanlinessLossPerDirt']}/dirt every {OPS['dirtSpawnSeconds']}s, +{OPS['cleanlinessGainPerClean']} per clean")
print(f"{'Reputation':16}{'0-4000':>12}{l1['rep']:>9.0f}{l10['rep']:>9.0f}  "
      f"+{E['reputationPerServe']}/served + session gifts")
print(f"{'Stars':16}{'0-5':>12}{l1['stars']:>9}{l10['stars']:>9}  rep thresholds {P['reputationForStar']}")
print(f"\nBuzz ceiling check: buzz stops rising when served = 2 x walkouts.")
print(f"  at demandHeadroom {K['demandHeadroom']}, ~{(1-1/K['demandHeadroom'])*100:.0f}% of arrivals cannot be fed by design.")

# ---------------------------------------------------------------- 7
rule("7. INCOME MIX - does playing beat idling?")
print(f"{'lvl':>4}{'cafe net/h':>12}{'gifts/h':>10}{'goals/h':>10}{'VIP/h':>8}{'cafe share':>12}")
goals_day = sum(GOALS["rewardCoins"]) + GOALS["allDoneBonus"]
goals_hr = goals_day / 24
vip_hr = VIP["premiumCoins"] * 3600 / VIP["eventIntervalSeconds"] / 60
for lvl, seats, d in stages:
    passive = d["gift_hr"] + goals_hr + vip_hr
    share = 100 * d["net_hr"] / max(1e-9, d["net_hr"] + passive)
    print(f"{lvl:>4}{d['net_hr']:>12.0f}{d['gift_hr']:>10.0f}{goals_hr:>10.1f}{vip_hr:>8.1f}{share:>11.0f}%")

# ---------------------------------------------------------------- 8
rule("8. COIN SINKS - is there anything to spend on?")
sinks = []
sinks.append(("all seating", sum(f["price"] for f in FURN.values() if f["category"] == "Seating")))
sinks.append(("all appliances", sum(f["price"] for f in FURN.values() if f["category"] == "Appliance")))
sinks.append(("hire cook + cleaner", 600 + 400))
upg = sum(E["staffUpgradeCostBase"] * l for l in range(1, 10)) * 2
sinks.append(("staff upgrades (2 roles to 10)", upg))
sinks.append(("expansion tiers", sum(CFG_EXP := [8000, 25000])))
total = sum(v for _, v in sinks)
for name, v in sinks:
    print(f"  {name:34}{v:>9,}")
print(f"  {'TOTAL':34}{total:>9,}")
end_income = stages[-1][2]["net_hr"] + stages[-1][2]["gift_hr"]
print(f"\nendgame income ~{end_income:.0f} coins/h -> the ENTIRE game's sinks are "
      f"{total/max(1,end_income):.1f} hours of play")
print("=" * 78)

# ---------------------------------------------------------------- 9
rule("9. PLAN STRATEGY - richest minutes vs most customers")
print("Buzz counts CUSTOMERS, not coins, so the coin-optimal plan and the")
print("Buzz-optimal plan are different plans. Both at level 10, 6 seats:\n")
print(f"{'strategy':12}{'menu':34}{'served/h':>10}{'net/h':>8}{'buzz':>7}{'rep/h':>8}")
for strat in ("margin", "throughput"):
    d, c = stage(10, seats=6, cook=True, cleaner=True, strategy=strat)
    print(f"{strat:12}{','.join(c.menu)[:33]:34}{d['served_hr']:>10.0f}{d['net_hr']:>8.0f}"
          f"{d['buzz']:>7.1f}{d['rep']/HOURS:>8.0f}")

# ---------------------------------------------------------------- 10
rule("10. TIME TO MAX - how long does the game last?")
c = Cafe(level=1, seats=6, appliances=["coffee_machine", "oven", "prep_station"],
         staff={"Barista": 10, "Cook": 10, "Waiter": 5, "Cleaner": 1},
         cook_hired=True, cleaner_hired=True, seed=SEED)
c.run(1)
maxed = c.summary(1)
print(f"a fully-maxed cafe earns ~{maxed['net_hr'] + maxed['gift_hr']:.0f} coins/hour")
print(f"  cafe {maxed['net_hr']:.0f} + passive {maxed['gift_hr'] + goals_hr + vip_hr:.0f}")
print(f"  total sinks {total:,} -> ~{total / max(1, maxed['net_hr'] + maxed['gift_hr']):.0f} hours to buy EVERYTHING")
print("=" * 78)
