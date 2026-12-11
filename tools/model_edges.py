#!/usr/bin/env python3
"""Rules that the long run in model.py does not reach: exceptional reports, unusual joins, guard over three
books, reopening, joining without a price, and the parts of single requests. Integers as in the contracts.

Usage: python3 tools/model_edges.py [cases]   (default 20000)
"""

import random
import sys

from model import LOT, W, Book, Sim, ce, fl, val, valc


def zero_price_cash(b):
    return b.D + b.Q + b.C + b.M + b.Bc + b.Br


def value(b, price):
    """What a book is worth, with the short rounded against it."""
    return val(b.e, price) + zero_price_cash(b) - valc(b.q, price)


def random_vault(r, price):
    v = Book()
    v.q = r.randint(50, 10**6) * LOT
    v.e = max(0, v.q + r.randint(-40, 40) * LOT // 10)
    entry = price * r.randint(80, 120) // 100
    v.Q = val(v.q, entry)
    v.D = v.Q * r.randint(30, 80) // 100
    v.C = -r.randint(0, v.D // 10 + 1)
    v.M = r.choice([0, 0, r.randint(0, v.D + 1)])
    v.Bc = r.choice([0, r.randint(0, v.D // 20 + 1)])
    v.Br = r.choice([0, r.randint(-v.Bc, v.D // 20 + 1)])
    return v


def random_round_book(r, v, price):
    b = Book()
    b.q = r.choice([0, r.randint(0, v.q // LOT) * LOT])
    b.e = r.choice([b.q, b.q, r.randint(0, v.q)])
    b.Q = val(b.q, price)
    b.D = r.randint(0, v.Q + 1)
    b.M = r.choice([0, r.randint(0, v.Q + 1)])
    b.Bc = r.choice([0, r.randint(0, v.Bc + 1)])
    b.Br = r.choice([0, r.randint(-b.Bc, 1000)])
    return b


def exceptional(r):
    """The books become equal to the report, and nothing moves between books except by size."""
    price = r.randint(500, 5000) * 10**8
    v = random_vault(r, price)
    en = r.choice([None, random_round_book(r, v, price)])
    lv = r.choice([None, random_round_book(r, v, price)])
    books = [b for b in (lv, v, en) if b]
    q0 = sum(b.q for b in books)
    k0 = sum(b.D + b.Q + b.C + b.Br for b in books)
    target_q = max(0, q0 + r.choice([0, r.randint(-(q0 // LOT), 5000) * LOT]))
    dq, dk = target_q - q0, r.randint(-(10**9), 10**9)
    before = [value(b, price) for b in books]
    parts = {id(b): 0 for b in books}
    room = r.randint(0, 2000) * LOT if en else 0
    left = dq
    if dq < 0:
        for b in (lv, v, en):
            if b:
                x = min(b.q, -left)
                parts[id(b)] = -x
                left += x
    else:
        if en:
            parts[id(en)] = min(room, left)
            left -= parts[id(en)]
        parts[id(v)] += left
        left = 0
    assert left == 0
    moved = 0
    for b in books:
        x = parts[id(b)]
        n = fl(x * price, 10**20)
        b.q += x
        b.Q += n
        moved += n
    rest = dk - moved
    total = sum(b.q for b in books)
    given = 0
    shares = {}
    for b in (lv, en):
        if b and total:
            s = fl(rest * b.q, total)
            shares[id(b)] = s
            given += s
    shares[id(v)] = rest - given
    for b in books:
        s = shares.get(id(b), 0)
        if s < 0:
            b.C += s
        else:
            b.D += s
    assert sum(b.q for b in books) == target_q
    assert sum(b.D + b.Q + b.C + b.Br for b in books) == k0 + dk
    if total:
        for b in books:
            assert (
                abs(shares.get(id(b), 0) * total - rest * b.q) <= 2 * total
            ), "loss is not by size"
    for b, was in zip(books, before):
        assert abs(value(b, price) - was - shares.get(id(b), 0)) <= 2, "money moved between books"


def joins(r):
    """Also with negative cash, a missing box, no short in the vault, or no value."""
    price = r.randint(500, 5000) * 10**8
    s = Sim(r, price)
    s.v = v = random_vault(r, price)
    if r.random() < 0.15:
        v.C -= r.randint(0, 2 * v.Q)  # ruined vault
    if r.random() < 0.1:
        v.q = 0
    s.N = r.randint(10**18, 10**24)
    b = random_round_book(r, v, price)
    if r.random() < 0.4:
        b.D -= r.randint(0, 2 * v.Q)
    size = b.q or LOT
    b.q = size
    nav0, n0, box0 = s.nav(), s.N, v.B()
    lighter0, vault0 = b.L(), b.M + b.Bc
    total0 = zero_price_cash(v) + lighter0 + vault0
    if v.q:
        shares, eth, cash, lighter = join(s, b, size)
    else:
        shares, eth, cash, lighter = join_without_short(s, b, size)
    assert v.B() >= 0 and v.Bc >= 0 and v.M >= 0 and v.e >= 0, "T2"
    assert shares >= 0 and eth >= 0 and cash >= 0 and lighter >= 0, (cash, lighter)
    assert zero_price_cash(v) + cash + lighter == total0, "money appears or disappears"
    if box0 > 0 and n0:
        assert v.B() * n0 >= box0 * s.N, "I2"
    worth = total0 - zero_price_cash(v)  # what left again
    joined = s.nav() - nav0
    if nav0 > 0 and joined >= 0:
        assert s.nav() * n0 >= nav0 * s.N - 3 * n0, "I3"
    del worth


def place(s, b, size, eth, box, capital, shares):
    """Where the money goes. A leftover below zero is covered by the vault."""
    v = s.v
    in_vault, at_lighter = b.M + b.Bc, b.L()
    box_vault = min(in_vault, box)
    box_lighter = box - box_vault
    in_vault -= box_vault
    at_lighter -= box_lighter
    if capital >= 0:
        capital_lighter = max(0, min(at_lighter, capital))
    else:
        capital_lighter = capital
    capital_vault = capital - capital_lighter
    at_lighter -= capital_lighter
    in_vault -= capital_vault
    v.e += eth
    v.q += size
    v.D += capital_lighter
    v.M += capital_vault
    v.Bc += box_vault
    v.Br += box_lighter
    s.N += shares
    if at_lighter < 0:
        x = -at_lighter
        pay = min(x, in_vault)
        in_vault -= pay
        v.M += pay
        v.D -= x
        at_lighter = 0
    return b.e - eth, in_vault, at_lighter


def join(s, b, size):
    v, p, n = s.v, s.P, s.N
    nav, e = s.nav(), s.E()
    need = ce(size * v.e, v.q)
    eth = min(b.e, need)
    k = zero_price_cash(b)
    box = min(ce(size * v.B(), v.q), max(0, k))
    cap = max(0, fl(size * (e + v.M), v.q) + valc(size, p) + valc(need - eth, p))
    capital = min(k - box, cap)
    worth = val(eth, p) + capital - valc(size, p) + box
    limits = [fl(size * n, v.q)]
    if nav > 0:
        limits.append(fl(worth * n, nav))
    if v.B() > 0:
        limits.append(fl(box * n, v.B()))
    shares = max(0, min(limits))
    return (shares, *place(s, b, size, eth, box, capital, shares))


def join_without_short(s, b, size):
    v, p, n = s.v, s.P, s.N
    nav = s.nav()
    eth = min(b.e, size)
    k = zero_price_cash(b)
    capital = min(k, ce(3 * size * p, 2 * 10**20))
    worth = val(eth, p) + capital - valc(size, p)
    shares = max(0, fl(worth * n, nav)) if nav > 0 else 0
    box = ce(shares * v.B(), n)
    if box > capital:  # cannot carry its part of the box
        box = max(0, capital)
        shares = min(shares, fl(box * n, v.B())) if v.B() > 0 else shares
    return (shares, *place(s, b, size, eth, box, capital - box, shares))


def guard(r):
    """After a full fill the account is at 2x. A book without ETH does not stop it, and none goes below zero."""
    price = r.randint(500, 5000) * 10**8
    v = random_vault(r, price)
    v.e = v.q
    ratio = r.randint(101, 133)  # 2x was lower, so the margin is now thin
    books = [v]
    for _ in range(r.randint(0, 2)):
        b = Book()
        b.q = r.randint(0, v.q // LOT) * LOT
        b.e = r.choice([b.q, b.q, 0, r.randint(0, b.q)])
        books.append(b)
    for b in books:
        b.Q = b.C = b.M = b.Bc = b.Br = 0
        b.D = val(b.q, price) + val(b.q, price) * (150 - ratio) // 200
    q = sum(b.q for b in books)
    balanced = all(b.e == b.q for b in books)
    cash = sum(zero_price_cash(b) for b in books)
    equity = cash - valc(q, price)
    dq = ce((val(q, price) // 2 - equity) * 2 * 10**20, 3 * price)
    dq = min(q, max(0, -fl(-dq, LOT) * LOT))
    shares = [fl(dq * b.q, q) // LOT * LOT for b in books[1:]]
    rest = dq - sum(shares)
    mine = min(rest, v.q)
    over = rest - mine
    for i, b in enumerate(books[1:]):
        more = min(over, b.q - shares[i])
        shares[i] += more
        over -= more
    assert over == 0
    for b, x in zip(books, [mine] + shares):
        sold = min(x, b.e)
        b.q -= x
        b.e -= sold
        b.D += val(sold, price) - valc(x, price)
        assert b.q >= 0 and b.e >= 0
        assert b.e <= b.q or b.e - b.q <= 0 or balanced
    left = sum(b.q for b in books)
    if balanced and dq and left >= 100 * LOT:
        margin = (
            (sum(zero_price_cash(b) for b in books) - valc(left, price))
            * 10_000
            // val(left, price)
        )
        assert all(b.e == b.q for b in books)
        assert margin >= 4_999, margin


def reopen(r):
    """Never buys more ETH than the money allows, ends balanced, and not above 2x."""
    price = r.randint(500, 5000) * 10**8
    eth = r.choice([0, r.randint(0, 10**6) * LOT])
    in_vault = r.randint(10**6, 10**12)
    at_lighter = r.choice([0, r.randint(0, 10**12)])
    nav = val(eth, price) + in_vault + at_lighter
    target = fl(2 * nav * 10**20, 3 * price)
    size = min(target, eth + fl(in_vault * 10**20 * 1000, 1015 * price)) // LOT * LOT
    if size < 10 * LOT:
        return
    worst = price * 1015 // 1000
    if size > eth:
        cost = ce((size - eth) * worst, 10**20)
        assert cost <= in_vault + 1, (cost, in_vault)
        money = in_vault - cost + at_lighter
    else:
        money = in_vault + at_lighter + fl((eth - size) * (price * 985 // 1000), 10**20)
    margin = money * 10_000 // val(size, price)
    assert margin >= 4_700, margin  # 2x, less 1.5% on the ETH leg


def seed(r):
    """The seed can always pay for its own first position."""
    price = r.randint(500, 13_000) * 10**8
    in_vault, at_lighter = 14 * 10**6, 6 * 10**6
    size = min(fl(2 * 20 * 10**6 * 10**20, 3 * price), fl(in_vault * 10**20 * 1000, 1015 * price))
    size = size // LOT * LOT
    assert size >= 10 * LOT
    assert ce(size * (price * 1015 // 1000), 10**20) <= in_vault
    assert at_lighter * 100 >= 43 * val(size, price)


def join_without_price(r):
    """The pool loses nothing at the round price, and later only what ETH the entry did not bring gains."""
    start = r.randint(500, 5000) * 10**8
    v = Book()
    v.q = r.randint(500, 10**6) * LOT
    v.e = v.q
    v.Q = val(v.q, start)
    v.D = v.Q // 2
    n = r.randint(10**18, 10**24)
    size = r.randint(50, v.q // LOT) * LOT
    b = Book()
    b.q = size
    b.Q = val(size, start * r.randint(995, 1005) // 1000)
    b.e = size * r.randint(90, 103) // 100
    b.D = val(size, start) // 2 * r.randint(90, 103) // 100
    kv = zero_price_cash(v)
    need_eth, need_cash = ce(size * v.e, v.q), ce(size * max(1, kv), v.q)
    k = zero_price_cash(b)
    eth, cash = min(b.e, need_eth), min(max(0, k), need_cash)
    by_parts = min(fl(size * n, v.q), fl(n * eth, v.e), fl(n * cash, max(1, kv)))
    share_price = fl(value(v, start) * 10**30, n)
    worth = val(eth, start) + cash - valc(size, start)
    shares = max(0, min(by_parts, fl(worth * 10**30, share_price)))
    for rise in (50, 80, 100, 120, 145):
        p = start * rise // 100
        before = value(v, p)
        after = val(v.e + eth, p) + kv + cash - valc(v.q + size, p)
        missing = valc(size - min(eth, size), max(0, p - start)) if p > start else 0
        if before > 0:
            assert (after + missing + 10) * n >= before * (n + shares), (rise, eth, size)


def entry_parts(r):
    """The parts of the requests never add up to more than there is, in any order of payment."""
    price = r.randint(500, 5000) * 10**8
    reqs = [
        (r.choice([0, r.randint(1, 10**10)]), r.choice([0, r.randint(1, 10**19)]))
        for _ in range(r.randint(1, 12))
    ]
    usdg, weth = sum(a for a, _ in reqs), sum(w for _, w in reqs)
    total = usdg + valc(weth, price)
    if not total:
        return
    minted, ref_usdg, ref_weth = (
        r.randint(0, 10**24),
        r.randint(0, usdg + 1),
        r.randint(0, weth + 1),
    )
    funded, paid = 0, [0] * len(reqs)
    out_shares = out_weth = 0
    for a, w in reqs:
        part = a + val(w, price)
        out_shares += fl(minted * part, total)
        out_weth += fl(ref_weth * part, total)
    assert out_shares <= minted and out_weth <= ref_weth
    while funded < ref_usdg:
        funded = min(ref_usdg, funded + r.randint(1, ref_usdg))
        for i in r.sample(range(len(reqs)), r.randint(1, len(reqs))):
            due = fl(funded * (reqs[i][0] + val(reqs[i][1], price)), total) - paid[i]
            assert due >= 0
            paid[i] += due
        assert sum(paid) <= funded


def exit_parts(r):
    """Shares that were not closed follow the request from round to round and are never lost or doubled."""
    reqs = [r.randint(1, 10**23) for _ in range(r.randint(1, 8))]
    waiting = reqs[:]
    batch = sum(waiting)
    for _ in range(6):
        back = r.choice([0, batch, r.randint(0, batch)])
        usdg = r.randint(0, 10**12) if back < batch else 0
        assert sum(fl(usdg * x, batch) for x in waiting) <= usdg
        waiting = [fl(x * back, batch) for x in waiting]
        assert sum(waiting) <= back
        if not back or not sum(waiting):
            break
        # the batch keeps the shares that rounding left over, other requests join it
        more = r.choice([0, r.randint(1, 10**22)])
        if more:
            waiting.append(more)
        batch = back + more


def fees(r):
    """Several series of the protocol fee: losses, recoveries, a box that owes Lighter, an empty box, few
    shares. The fee comes only from the box, at most its share of the rise above the peak, and a rise
    back to the peak is free. Fix keeps its value per pack."""
    s = Sim(r, 2000 * 10**8, r.choice([0, 10**17, 2 * 10**17]))
    v = s.v
    s.N = r.choice([1, r.randint(1, 10**18), r.randint(10**18, 10**28)])
    v.D = r.randint(0, 10**13)
    s.K = v.D
    s.sent = s.cred = v.D
    best = 0
    for _ in range(r.randint(1, 6)):
        I0 = s.I
        if r.random() < 0.3:  # funding between two series is free
            s.I += r.randint(-10**16, 10**16)
            I0 = s.I
        rise = r.randint(-10**16, 2 * 10**16)
        s.I += rise
        # The box covers the rise of the series, in the vault or at Lighter.
        box = max(0, ce(max(0, s.I - I0) * s.N, 10**30)) + r.choice([0, r.randint(0, 10**9)])
        v.Bc = r.randint(0, box + r.randint(0, 10**6))
        v.Br = box - v.Bc
        s.cash = v.M + v.Bc + s.Fc
        s.K = s.expected(s.cred, s.exe)
        before = (v.B(), v.Br, v.C, v.D, v.M, s.peak, s.feeCharged)
        k = r.randint(10**17, 10**19)
        S = r.randint(10**17, 10**19)
        fix0 = fl(k * S, W) - min(fl(k * S, W), fl(max(0, s.I - I0) * k, W))
        I1 = s.I
        s.charge_fee(I0)
        fee = s.feeCharged - before[6]
        floor = max(I0, before[5])
        assert fee * 10**48 <= max(0, I1 - floor) * s.fee * s.N, "too much"
        assert v.B() == before[0] - fee and v.B() >= 0, "box"
        assert v.Br >= min(0, before[1]), "the box owes Lighter"
        assert (v.C, v.D, v.M) == before[2:5], "capital"
        assert s.peak >= before[5], "peak fell"
        if I1 <= best:
            assert fee == 0, "a rise back to the peak"
        best = max(best, s.I)
        # Fix per pack: the price falls by the fee per share, rounded down, the index rounded up.
        S1 = S - fl(fee * 10**30, s.N) if s.N else S
        fix1 = fl(k * S1, W) - min(fl(k * S1, W), fl(max(0, s.I - I0) * k, W))
        assert fix0 <= fix1 + 1 and fix1 <= fix0 + ce(k, W) + 1, ("Fix", fix0, fix1)
        s.drain()
        if r.random() < 0.5:
            s.send_fee()


CHECKS = (exceptional, joins, guard, reopen, seed, join_without_price, entry_parts, exit_parts, fees)


def main():
    cases = int(sys.argv[1]) if len(sys.argv) > 1 else 20_000
    for check in CHECKS:
        for seed_number in range(cases):
            try:
                check(random.Random(seed_number))
            except AssertionError as error:
                sys.exit(f"{check.__name__}, case {seed_number}: {error}")
        print(check.__name__, "ok")


if __name__ == "__main__":
    main()
