#!/usr/bin/env python3
"""Hourly ETH prices and funding of Lighter on Robinhood Chain, for the replay test.

Usage: python3 tools/lighter_history.py [end timestamp]   (default: the last full hour)

Writes test/fixtures/lighter-eth-1h.json, one entry per hour from the first candle of the ETH market:

    hour      start of the hour, seconds
    high, low, close   price of the hour in cents (candles of Lighter, rounded)
    funding   USD for 1 ETH of short in that hour, 8 decimals, positive when the short receives

Funding of Lighter is `value` for one ETH, paid by the side in `direction`.
"""

import json, os, sys, time, urllib.request

API = "https://api.rh.lighter.xyz/api/v1"
MARKET = 0
FIRST = 1782500400  # first hourly funding of ETH, 26 June 2026 19:00 UTC
STEP = 500 * 3600
OUT = os.path.join(os.path.dirname(__file__), "..", "test", "fixtures", "lighter-eth-1h.json")


def get(path):
    request = urllib.request.Request(API + path, headers={"User-Agent": "curl/8"})
    with urllib.request.urlopen(request, timeout=30) as r:
        return json.load(r)


def cents(x):
    return int(round(float(x) * 100))


def funding_e8(row):
    value = round(float(row["value"]) * 10**8)
    return value if row["direction"] == "long" else -value


def main():
    end = int(sys.argv[1]) if len(sys.argv) > 1 else int(time.time()) // 3600 * 3600 - 3600
    candles, funding = {}, {}
    for start in range(FIRST, end + 1, STEP):
        stop = min(start + STEP, end + 1)
        q = f"market_id={MARKET}&resolution=1h&start_timestamp={start}&end_timestamp={stop}"
        for c in get(f"/candles?{q}&count_back=500")["c"]:
            candles[c["t"] // 1000] = c
        for f in get(f"/fundings?{q}&count_back=750")["fundings"]:
            funding[f["timestamp"]] = f
    rows, missing = [], 0
    for hour in range(FIRST, end + 1, 3600):
        c = candles.get(hour)
        if c is None:
            # An hour without trades keeps the last price.
            if not rows:
                continue
            missing += 1
            o = h = l = cl = rows[-1][4]
        else:
            o, h, l, cl = cents(c["o"]), cents(c["h"]), cents(c["l"]), cents(c["c"])
        f = funding.get(hour)
        rows.append([hour, o, h, l, cl, funding_e8(f) if f else 0])
    names = ["hour", "open", "high", "low", "close", "funding"]
    data = {n: [r[i] for r in rows] for i, n in enumerate(names) if n != "open"}
    with open(OUT, "w") as out:
        json.dump(data, out, separators=(",", ":"))
        out.write("\n")
    print(f"{len(rows)} hours, {missing} without a candle, until {end}")


if __name__ == "__main__":
    main()
