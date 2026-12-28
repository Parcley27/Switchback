#!/usr/bin/env python3
"""Deterministic generator for 300 fictional drive scenarios (benchmark dataset).

Standard library only. Run:  python3 make_scenarios.py
Writes scenarios.json next to this script, re-reads it, and validates every rule.
"""
import json
import os
import random
import statistics
from collections import Counter, defaultdict
from datetime import datetime, timedelta

SEED = 20261228
N = 300
REF = datetime(2026, 12, 28)
DAY = 86400
SPAN_DAYS = 1094            # drives fall on days 1..1094 before REF (about 3 years)
GAP_WINDOW = (560, 600)     # no drives on these day indices, giving a 5-week gap
HERE = os.path.dirname(os.path.abspath(__file__))
OUT_PATH = os.path.join(HERE, "scenarios.json")

CATEGORIES = ["commute", "errand", "highway", "roadtrip", "mountain", "city",
              "circuit", "offroad", "ferry_gap", "tunnel", "stationary", "connector"]
CATEGORY_COUNTS = {"commute": 70, "errand": 40, "highway": 35, "roadtrip": 20,
                   "mountain": 20, "city": 30, "circuit": 15, "offroad": 15,
                   "ferry_gap": 12, "tunnel": 15, "stationary": 18, "connector": 10}
EDGE_CASES = ["empty_route", "single_point", "no_raw_samples", "mismatched_altitudes",
              "gps_gap", "all_zero_speed", "no_thumbnail"]
EDGE_VALUES = set(EDGE_CASES + ["none"])

KEYS = ["id", "name", "category", "startLat", "startLon", "headingDeg",
        "startOffsetSeconds", "durationSeconds", "avgSpeedKph", "maxSpeedKph",
        "stops", "curviness", "aggressiveness", "roughness", "elevationStartM",
        "elevationGainM", "driveMode", "laps", "startPlace", "endPlace", "trip", "edgeCase"]
FLOAT_KEYS = ["startLat", "startLon", "headingDeg", "avgSpeedKph", "maxSpeedKph",
              "curviness", "aggressiveness", "roughness", "elevationStartM", "elevationGainM"]
INT_KEYS = ["id", "startOffsetSeconds", "durationSeconds", "stops", "driveMode", "laps"]

# name, continent, lat, lon  (land-based city centres)
CITIES = [
    ("Leeds", "Europe", 53.80, -1.55), ("London", "Europe", 51.51, -0.13),
    ("Paris", "Europe", 48.86, 2.35), ("Berlin", "Europe", 52.52, 13.41),
    ("Lisbon", "Europe", 38.72, -9.14), ("Madrid", "Europe", 40.42, -3.70),
    ("Rome", "Europe", 41.90, 12.50), ("Athens", "Europe", 37.98, 23.73),
    ("Tromso", "Europe", 69.65, 18.96), ("Reykjavik", "Europe", 64.15, -21.94),
    ("Warsaw", "Europe", 52.23, 21.01), ("Dublin", "Europe", 53.35, -6.26),
    ("Stockholm", "Europe", 59.33, 18.07), ("Istanbul", "Europe", 41.01, 28.98),
    ("Cape Town", "Africa", -33.92, 18.42), ("Nairobi", "Africa", -1.29, 36.82),
    ("Cairo", "Africa", 30.04, 31.24), ("Lagos", "Africa", 6.52, 3.38),
    ("Kampala", "Africa", 0.35, 32.58), ("Casablanca", "Africa", 33.57, -7.59),
    ("Johannesburg", "Africa", -26.20, 28.05), ("Accra", "Africa", 5.60, -0.19),
    ("Windhoek", "Africa", -22.56, 17.08),
    ("Tokyo", "Asia", 35.68, 139.69), ("Seoul", "Asia", 37.57, 126.98),
    ("Mumbai", "Asia", 19.08, 72.88), ("Bangalore", "Asia", 12.97, 77.59),
    ("Singapore", "Asia", 1.35, 103.82), ("Jakarta", "Asia", -6.21, 106.85),
    ("Bangkok", "Asia", 13.76, 100.50), ("Hanoi", "Asia", 21.03, 105.85),
    ("Dubai", "Asia", 25.20, 55.27), ("Almaty", "Asia", 43.24, 76.89),
    ("Pontianak", "Asia", -0.03, 109.33), ("Taipei", "Asia", 25.03, 121.57),
    ("Kathmandu", "Asia", 27.72, 85.32), ("Manila", "Asia", 14.60, 120.98),
    ("Tbilisi", "Asia", 41.72, 44.79),
    ("Vancouver", "North America", 49.28, -123.12), ("Toronto", "North America", 43.65, -79.38),
    ("New York", "North America", 40.71, -74.01), ("Chicago", "North America", 41.88, -87.63),
    ("Denver", "North America", 39.74, -104.99), ("Los Angeles", "North America", 34.05, -118.24),
    ("Austin", "North America", 30.27, -97.74), ("Mexico City", "North America", 19.43, -99.13),
    ("Anchorage", "North America", 61.22, -149.90), ("Havana", "North America", 23.11, -82.37),
    ("Montreal", "North America", 45.50, -73.57), ("Seattle", "North America", 47.61, -122.33),
    ("Miami", "North America", 25.76, -80.19), ("Winnipeg", "North America", 49.90, -97.14),
    ("Sao Paulo", "South America", -23.55, -46.63), ("Buenos Aires", "South America", -34.60, -58.38),
    ("Lima", "South America", -12.05, -77.04), ("Santiago", "South America", -33.45, -70.67),
    ("Bogota", "South America", 4.71, -74.07), ("Quito", "South America", -0.18, -78.47),
    ("Montevideo", "South America", -34.90, -56.16), ("Punta Arenas", "South America", -53.16, -70.91),
    ("Cusco", "South America", -13.53, -71.97),
    ("Sydney", "Oceania", -33.87, 151.21), ("Melbourne", "Oceania", -37.81, 144.96),
    ("Perth", "Oceania", -31.95, 115.86), ("Auckland", "Oceania", -36.85, 174.76),
    ("Suva", "Oceania", -18.14, 178.44), ("Taveuni", "Oceania", -16.85, -179.95),
    ("Queenstown", "Oceania", -45.03, 168.66), ("Darwin", "Oceania", -12.46, 130.84),
    ("Port Moresby", "Oceania", -9.44, 147.18), ("Nadi", "Oceania", -17.78, 177.45),
]

NAMES = {
    "commute": ["Morning commute", "Rainy school run", "Evening drive home", "Late-shift commute",
                "Ring-road commute", "Bus-lane commute"],
    "errand": ["Supermarket run", "Hardware store errand", "Pharmacy pickup", "Post office trip",
               "Market shopping"],
    "highway": ["Motorway cruise", "Freeway run", "Dual-carriageway stretch", "Night highway drive",
                "Expressway leg"],
    "roadtrip": ["Long-weekend roadtrip", "Coast road trip", "Cross-country drive", "Holiday road trip",
                 "Valley road trip"],
    "mountain": ["Mountain pass climb", "Alpine switchbacks", "Hill-road descent", "Summit drive",
                 "Forest pass loop"],
    "city": ["Downtown crawl", "Stop-start city drive", "Old-town traffic", "Tram-lane city drive",
             "Dense district drive"],
    "circuit": ["Track session", "Lapped circuit run", "Test-track laps", "Autocross session",
                "Club circuit day"],
    "offroad": ["Gravel forest track", "Muddy fire-road", "Trail-head offroad", "Dirt farm track",
                "Rocky moorland track"],
    "ferry_gap": ["Ferry crossing", "Island ferry hop", "Harbour ferry leg", "Ferry drive-on",
                  "Strait crossing"],
    "tunnel": ["Tunnel commute", "Underpass run", "Harbour tunnel transit", "Long tunnel drive",
               "Mountain tunnel transit"],
    "stationary": ["Parked engine-off", "Waiting in car park", "Drive-thru queue", "Roadside stop",
                   "Traffic jam stall"],
    "connector": ["Quick connector hop", "Car park shuffle", "Yard move", "Short connector",
                  "Depot shuttle"],
}
PLACES = ["City centre", "Main station", "Harbour", "Market square", "Retail park", "University",
          "Hospital car park", "Airport terminal", "Motorway services", "Trailhead", "Ferry terminal",
          "Race circuit", "Depot yard", "Town square", "Old town", "Riverside", "Viewpoint",
          "Ring-road junction"]
THEMES = ["weekend loop", "coast run", "market day", "valley tour", "service run", "festival drive"]

# ranges per category: dur, avg, mx (max speed), stops, curv, aggr, rough, elev, gain
RANGES = {
    "commute":    dict(dur=(720, 1800), avg=(28, 52), mx=(60, 95), stops=(3, 12), curv=(0.1, 0.5),
                       aggr=(0.2, 0.6), rough=(0.05, 0.3), elev=(0, 300), gain=(0, 250)),
    "errand":     dict(dur=(240, 1500), avg=(18, 38), mx=(40, 70), stops=(3, 14), curv=(0.1, 0.6),
                       aggr=(0.1, 0.5), rough=(0.05, 0.35), elev=(0, 300), gain=(0, 150)),
    "highway":    dict(dur=(1800, 5400), avg=(85, 112), mx=(115, 150), stops=(0, 2), curv=(0.02, 0.2),
                       aggr=(0.1, 0.6), rough=(0.02, 0.15), elev=(0, 600), gain=(0, 400)),
    "roadtrip":   dict(dur=(1800, 3600), avg=(70, 100), mx=(100, 130), stops=(2, 10), curv=(0.1, 0.7),
                       aggr=(0.1, 0.5), rough=(0.05, 0.4), elev=(0, 1200), gain=(0, 1200)),
    "mountain":   dict(dur=(1800, 5400), avg=(30, 55), mx=(60, 95), stops=(1, 6), curv=(0.7, 1.0),
                       aggr=(0.3, 0.7), rough=(0.2, 0.6), elev=(800, 2600), gain=(200, 1500)),
    "city":       dict(dur=(400, 1400), avg=(12, 30), mx=(40, 60), stops=(8, 25), curv=(0.1, 0.5),
                       aggr=(0.2, 0.7), rough=(0.05, 0.3), elev=(0, 200), gain=(0, 120)),
    "circuit":    dict(dur=(300, 1500), avg=(95, 135), mx=(150, 200), stops=(0, 2), curv=(0.4, 0.9),
                       aggr=(0.7, 1.0), rough=(0.0, 0.15), elev=(0, 300), gain=(0, 100)),
    "offroad":    dict(dur=(900, 3600), avg=(14, 30), mx=(35, 58), stops=(2, 10), curv=(0.3, 0.8),
                       aggr=(0.3, 0.7), rough=(0.6, 1.0), elev=(100, 1200), gain=(80, 600)),
    "ferry_gap":  dict(dur=(1200, 5400), avg=(25, 45), mx=(55, 85), stops=(1, 3), curv=(0.1, 0.4),
                       aggr=(0.1, 0.4), rough=(0.1, 0.3), elev=(0, 30), gain=(0, 60)),
    "tunnel":     dict(dur=(500, 1500), avg=(55, 90), mx=(95, 115), stops=(0, 3), curv=(0.1, 0.4),
                       aggr=(0.2, 0.6), rough=(0.05, 0.2), elev=(0, 400), gain=(0, 200)),
    "stationary": dict(dur=(120, 2400), avg=(0, 0), mx=(0, 2), stops=(0, 1), curv=(0, 0.1),
                       aggr=(0, 0.05), rough=(0, 0.05), elev=(0, 300), gain=(0, 3)),
    "connector":  dict(dur=(60, 600), avg=(25, 40), mx=(45, 80), stops=(0, 4), curv=(0.05, 0.35),
                       aggr=(0.2, 0.6), rough=(0.05, 0.3), elev=(0, 200), gain=(0, 80)),
}


def make_fields(rng, cat):
    r = RANGES[cat]

    def rf(key, nd=3):
        return round(rng.uniform(*r[key]), nd)

    if cat == "stationary":
        avg, mx = 0.0, round(rng.uniform(0, 2), 1)
    else:
        avg = rf("avg", 1)
        mx = max(rf("mx", 1), avg)
    return {
        "category": cat,
        "durationSeconds": rng.randint(*r["dur"]),
        "avgSpeedKph": float(avg),
        "maxSpeedKph": float(mx),
        "stops": rng.randint(*r["stops"]),
        "curviness": rf("curv"),
        "aggressiveness": rf("aggr"),
        "roughness": rf("rough"),
        "elevationStartM": rf("elev", 1),
        "elevationGainM": rf("gain", 1),
        "driveMode": 0,
        "laps": 0,
        "edgeCase": "none",
    }


def build_specs(rng):
    specs = []
    for cat in CATEGORIES:
        for _ in range(CATEGORY_COUNTS[cat]):
            specs.append(make_fields(rng, cat))
    idx = defaultdict(list)
    for i, s in enumerate(specs):
        idx[s["category"]].append(i)

    # long drives: 21 in (7200, 21600) and 4 in [21600, 36000] -> 25 over 7200 s
    long_plan = {
        "highway": [(7201, 14400)] * 6,
        "mountain": [(7201, 12000)] * 4,
        "ferry_gap": [(7201, 10800)] * 3,
        "offroad": [(7201, 9000)] * 2,
        "roadtrip": [(7201, 21599)] * 6 + [(21600, 36000)] * 4,
    }
    for cat, plans in long_plan.items():
        for i, (lo, hi) in zip(rng.sample(idx[cat], len(plans)), plans):
            specs[i]["durationSeconds"] = rng.randint(lo, hi)

    # short drives: 10..60 s
    short = rng.sample(idx["stationary"], 4) + rng.sample(idx["connector"], 2)
    for i in short:
        specs[i]["durationSeconds"] = rng.randint(10, 60)

    # driveMode
    for i in idx["connector"]:
        specs[i]["driveMode"] = 3
    for i in rng.sample(idx["circuit"], 12):
        specs[i]["driveMode"] = 2
    for i in rng.sample(idx["offroad"], 12):
        specs[i]["driveMode"] = 1
    for i in rng.sample(idx["highway"], 11):
        specs[i]["driveMode"] = 2
    # laps
    for i in idx["circuit"]:
        specs[i]["laps"] = rng.randint(1, 12)

    # edge cases
    def free(pool):
        return [i for i in pool if specs[i]["edgeCase"] == "none" and i not in short]

    picks = rng.sample(free(idx["stationary"]), 12)
    for name, chunk in zip(["empty_route", "single_point", "all_zero_speed"],
                           [picks[0:4], picks[4:8], picks[8:12]]):
        for i in chunk:
            specs[i]["edgeCase"] = name
            specs[i]["avgSpeedKph"] = 0.0
            specs[i]["maxSpeedKph"] = 0.0
    edge_pools = [
        ("gps_gap", idx["tunnel"] + idx["ferry_gap"], 5),
        ("mismatched_altitudes", idx["mountain"] + idx["offroad"] + idx["roadtrip"], 5),
        ("no_raw_samples", list(range(N)), 5),
        ("no_thumbnail", list(range(N)), 5),
    ]
    for name, pool, n in edge_pools:
        for i in rng.sample(free(pool), n):
            specs[i]["edgeCase"] = name
    return specs


def is_weekday(k):
    return (REF - timedelta(days=k)).weekday() < 5


def plan_days(rng):
    avail = [k for k in range(1, SPAN_DAYS + 1) if not (GAP_WINDOW[0] <= k <= GAP_WINDOW[1])]
    weekdays = [k for k in avail if is_weekday(k)]
    weekends = [k for k in avail if not is_weekday(k)]
    used = set()

    def draw(n, p_weekday):
        out = []
        while len(out) < n:
            k = rng.choice(weekdays if rng.random() < p_weekday else weekends)
            if k not in used:
                used.add(k)
                out.append(k)
        return sorted(out)

    trip_days = draw(15, 0.5)
    heavy_days = draw(10, 1.0)      # 5+ drive days, always weekdays
    light_days = draw(90, 0.75)     # mostly weekday commute days
    trip_sizes = [2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 8, 9, 10, 12]
    rng.shuffle(trip_sizes)
    heavy_counts = [rng.randint(5, 7) for _ in heavy_days]
    remaining = N - sum(trip_sizes) - sum(heavy_counts)
    light_counts = [1] * len(light_days)
    extra = remaining - len(light_days)
    assert 0 <= extra <= 2 * len(light_days), extra
    while extra > 0:
        i = rng.randrange(len(light_days))
        if light_counts[i] < 3:
            light_counts[i] += 1
            extra -= 1

    days = []
    for j, k in enumerate(trip_days):
        days.append({"k": k, "kind": "trip", "n": trip_sizes[j], "trip": j})
    for k, n in zip(heavy_days, heavy_counts):
        days.append({"k": k, "kind": "heavy", "n": n, "trip": None})
    for k, n in zip(light_days, light_counts):
        days.append({"k": k, "kind": "light", "n": n, "trip": None})
    days.sort(key=lambda d: -d["k"])  # oldest first
    assert sum(d["n"] for d in days) == N
    return days


def choose(rng, specs, pool, n, prefer_commute):
    order = rng.sample(pool, len(pool))
    if prefer_commute:
        order.sort(key=lambda i: 0 if (specs[i]["category"] == "commute" and rng.random() < 0.6) else 1)
    return order[:n]


def place_day(rng, specs, cand, trip):
    t = rng.randint(7 * 3600, 9 * 3600) if trip else rng.randint(0, 6 * 3600)
    starts = []
    for i, si in enumerate(cand):
        if i:
            if trip or rng.random() < 0.45:
                t += rng.randint(60, 840)        # 1..14 minute gap
            else:
                t += rng.randint(1800, 9000)     # 30 min .. 2.5 h gap
        starts.append(t)
        t += specs[si]["durationSeconds"]
    return starts if t <= DAY - 600 else None


def jitter(rng, lat, lon):
    return round(lat + rng.uniform(-0.01, 0.01), 6), round(lon + rng.uniform(-0.01, 0.01), 6)


def nearest_city(lat, lon):
    best = min(range(len(CITIES)),
               key=lambda i: (CITIES[i][2] - lat) ** 2 + (CITIES[i][3] - lon) ** 2)
    d = max(abs(CITIES[best][2] - lat), abs(CITIES[best][3] - lon))
    return best, d


def build_records(rng):
    specs = build_specs(rng)
    days = plan_days(rng)
    cities = CITIES[:]
    rng.shuffle(cities)
    pool = list(range(N))
    placed = []
    for i, d in enumerate(days):
        city = cities[i % len(cities)]
        trip_name = None
        if d["kind"] == "trip":
            trip_name = f"Trip {d['trip'] + 1:02d}: {city[0]} {rng.choice(THEMES)}"
        prefer = d["kind"] != "trip" and is_weekday(d["k"])
        for _ in range(5000):
            cand = choose(rng, specs, pool, d["n"], prefer)
            starts = place_day(rng, specs, cand, d["kind"] == "trip")
            if starts is not None:
                break
        else:
            raise RuntimeError(f"could not place day k={d['k']} n={d['n']}")
        for si, t in zip(cand, starts):
            pool.remove(si)
            placed.append({"si": si, "off": d["k"] * DAY - t, "city": city, "trip": trip_name})
    assert not pool

    placed.sort(key=lambda p: -p["off"])  # oldest first -> id order
    null_start = set(rng.sample(range(N), 24))
    null_end = set(rng.sample(range(N), 24))
    recs = []
    for idx, p in enumerate(placed):
        s = specs[p["si"]]
        city = p["city"]
        lat, lon = jitter(rng, city[2], city[3])
        recs.append({
            "id": idx,
            "name": f"{rng.choice(NAMES[s['category']])}, {city[0]}",
            "category": s["category"],
            "startLat": lat,
            "startLon": lon,
            "headingDeg": round(rng.uniform(0, 359.9), 1),
            "startOffsetSeconds": int(p["off"]),
            "durationSeconds": int(s["durationSeconds"]),
            "avgSpeedKph": s["avgSpeedKph"],
            "maxSpeedKph": s["maxSpeedKph"],
            "stops": int(s["stops"]),
            "curviness": s["curviness"],
            "aggressiveness": s["aggressiveness"],
            "roughness": s["roughness"],
            "elevationStartM": s["elevationStartM"],
            "elevationGainM": s["elevationGainM"],
            "driveMode": int(s["driveMode"]),
            "laps": int(s["laps"]),
            "startPlace": None if idx in null_start else f"{city[0]}: {rng.choice(PLACES)}",
            "endPlace": None if idx in null_end else f"{city[0]}: {rng.choice(PLACES)}",
            "trip": p["trip"],
            "edgeCase": s["edgeCase"],
        })
    return recs


def validate(recs):
    assert len(recs) == N, len(recs)
    for i, r in enumerate(recs):
        assert list(r.keys()) == KEYS or set(r.keys()) == set(KEYS), (i, set(r) ^ set(KEYS))
        assert type(r["id"]) is int and r["id"] == i
        assert isinstance(r["name"], str) and 0 < len(r["name"]) <= 80
        assert r["category"] in CATEGORIES, r["category"]
        for k in FLOAT_KEYS:
            assert type(r[k]) is float, (i, k, r[k])
        for k in INT_KEYS:
            assert type(r[k]) is int, (i, k, r[k])
        assert -90 <= r["startLat"] <= 90 and -180 <= r["startLon"] <= 180
        assert 0 <= r["headingDeg"] < 360
        assert r["startOffsetSeconds"] >= 0
        assert r["durationSeconds"] > 0
        assert 0 <= r["avgSpeedKph"] <= r["maxSpeedKph"], i
        assert r["stops"] >= 0
        for k in ("curviness", "aggressiveness", "roughness"):
            assert 0 <= r[k] <= 1, (i, k)
        assert r["elevationGainM"] >= 0
        assert r["driveMode"] in (0, 1, 2, 3)
        assert r["laps"] == 0 or r["category"] == "circuit"
        assert r["category"] != "circuit" or r["laps"] >= 1
        assert r["category"] != "connector" or r["driveMode"] == 3
        assert r["category"] != "stationary" or r["avgSpeedKph"] == 0
        for k in ("startPlace", "endPlace"):
            assert r[k] is None or (isinstance(r[k], str) and r[k])
        assert r["trip"] is None or (isinstance(r["trip"], str) and r["trip"])
        assert r["edgeCase"] in EDGE_VALUES, r["edgeCase"]
        _, dist = nearest_city(r["startLat"], r["startLon"])
        assert dist <= 0.05, (i, "not near a listed land city")

    cat_counts = Counter(r["category"] for r in recs)
    assert dict(cat_counts) == CATEGORY_COUNTS, cat_counts

    # driveMode rules
    normal = sum(r["driveMode"] == 0 for r in recs)
    assert 0.80 <= normal / N <= 0.90, normal
    circ = [r for r in recs if r["category"] == "circuit"]
    offr = [r for r in recs if r["category"] == "offroad"]
    assert sum(r["driveMode"] == 2 for r in circ) >= 0.6 * len(circ)
    assert sum(r["driveMode"] == 1 for r in offr) >= 0.6 * len(offr)

    # time ordering, overlaps, short gaps, week gaps
    short_pairs = week_gaps = 0
    for i in range(N - 1):
        a, b = recs[i], recs[i + 1]
        assert a["startOffsetSeconds"] >= b["startOffsetSeconds"]
        a_end = -a["startOffsetSeconds"] + a["durationSeconds"]
        b_start = -b["startOffsetSeconds"]
        assert b_start >= a_end, f"overlap between ids {i} and {i + 1}"
        gap = b_start - a_end
        if 60 <= gap <= 840:
            short_pairs += 1
        if gap >= 14 * DAY:
            week_gaps += 1
    assert short_pairs >= 12, short_pairs
    assert week_gaps >= 3, week_gaps
    assert max(r["startOffsetSeconds"] for r in recs) >= 2.9 * 365 * DAY

    dates = Counter((REF - timedelta(seconds=r["startOffsetSeconds"])).date() for r in recs)
    assert sum(1 for c in dates.values() if c >= 5) >= 5
    weekday_commutes = sum(
        1 for r in recs if r["category"] == "commute"
        and (REF - timedelta(seconds=r["startOffsetSeconds"])).weekday() < 5)
    assert weekday_commutes >= 0.5 * CATEGORY_COUNTS["commute"], weekday_commutes

    durs = [r["durationSeconds"] for r in recs]
    assert 1000 <= statistics.median(durs) <= 1400, statistics.median(durs)
    assert max(durs) <= 36000
    assert sum(d > 7200 for d in durs) == 25
    assert sum(21600 <= d <= 36000 for d in durs) == 4
    assert sum(10 <= d <= 60 for d in durs) >= 4

    nulls = sum(r["startPlace"] is None for r in recs) + sum(r["endPlace"] is None for r in recs)
    assert 0.06 * 2 * N <= nulls <= 0.10 * 2 * N, nulls

    trips = defaultdict(list)
    for r in recs:
        if r["trip"] is not None:
            trips[r["trip"]].append(r)
    assert len(trips) == 15, len(trips)
    for name, rs in trips.items():
        assert 2 <= len(rs) <= 12, (name, len(rs))
        assert len({(REF - timedelta(seconds=r["startOffsetSeconds"])).date() for r in rs}) == 1, name
        assert len({nearest_city(r["startLat"], r["startLon"])[0] for r in rs}) == 1, name

    used = {nearest_city(r["startLat"], r["startLon"])[0] for r in recs}
    assert len(used) >= 60, len(used)
    assert len({CITIES[c][1] for c in used}) == 6
    lats = [r["startLat"] for r in recs]
    lons = [r["startLon"] for r in recs]
    assert any(x < 0 for x in lats)           # southern hemisphere
    assert any(x < 0 for x in lons)           # western hemisphere
    assert any(abs(x) <= 5 for x in lats)     # near the equator
    assert any(x >= 65 for x in lats)         # high latitude (Tromso)
    assert any(x >= 177 for x in lons) and any(x <= -177 for x in lons)  # near 180 meridian

    ec = Counter(r["edgeCase"] for r in recs)
    for v in EDGE_CASES:
        assert ec[v] >= 4, (v, ec[v])
    assert N - ec["none"] <= 45


def summarize(recs):
    print("PASS: all assertions")
    print("category:", dict(Counter(r["category"] for r in recs)))
    print("edgeCase:", dict(Counter(r["edgeCase"] for r in recs)))
    print("driveMode:", dict(sorted(Counter(r["driveMode"] for r in recs).items())))
    durs = [r["durationSeconds"] for r in recs]
    print("duration median:", statistics.median(durs), "max:", max(durs))
    print("distinct cities:", len({nearest_city(r["startLat"], r["startLon"])[0] for r in recs}))
    print("distinct trips:", len({r["trip"] for r in recs if r["trip"]}))


def main():
    rng = random.Random(SEED)
    recs = build_records(rng)
    with open(OUT_PATH, "w") as f:
        json.dump(recs, f, indent=1)
        f.write("\n")
    with open(OUT_PATH) as f:
        loaded = json.load(f)
    validate(loaded)
    summarize(loaded)


if __name__ == "__main__":
    main()
