#!/usr/bin/env python3
"""Accounting model in integers, with the units and rounding of the contracts.

Usage: python3 tools/model.py [vaults per funding direction and fee]   (default 100)

It fails on the first broken rule. Short names: e ETH, q short, D Q C M books, Bc Br box in cash and
receivable, N shares, I funding index, P price, K real cash at Lighter, tk tickets, Fc Fr protocol fee in
the vault and at Lighter. `Sim.check` compares the books with the real money after every step.
"""

import itertools, random, sys

W = 10**18
LOT = 10**14
SWEEP = 10**6
fl = lambda a, b: a // b
ce = lambda a, b: -((-a) // b)
val = lambda x, p: fl(x * p, 10**20)
valc = lambda x, p: ce(x * p, 10**20)


class Book:
    def __init__(s):
        s.e = s.q = 0
        s.D = s.Q = s.C = s.M = s.Bc = s.Br = 0

    def L(s):
        return s.D + s.Q + s.C + s.Br  # at Lighter, zero price

    def B(s):
        return s.Bc + s.Br


class Sim:
    def __init__(s, r, P, fee=0):
        s.r = r
        s.P = P
        s.fee = fee  # 1e18 is 100%
        s.peak = 0
        s.Fc = s.Fr = s.feeSent = s.feeCharged = 0
        s.v = Book()
        s.en = None
        s.lv = None
        s.K = 0
        s.cash = 0
        s.weth = 0  # REAL: lighter cash, vault USDG, vault WETH
        s.sent = s.recv = s.cred = s.exe = 0
        s.depq = []
        s.wq = []
        s.pending = 0  # in flight
        s.tk = []  # tickets [purpose,amount,received]
        s.I = 0
        s.N = 0
        s.out = {"queue": 0, "series": 0}
        s.worst_i2 = 10**30
        s.adj = None
        s.reserve = 0
        s.n = dict(
            entry=0,
            exit=0,
            adj=0,
            liq=0,
            liq_round=0,
            settle=0,
            settle_m=0,
            settle_l=0,
            settle_conv=0,
            ret=0,
            refund=0,
            align=0,
            over=0,
            reset_buy=0,
            fee=0,
            fee_conv=0,
        )

    def books(s):
        return [b for b in (s.v, s.en, s.lv) if b]

    def E(s):
        v = s.v
        return v.D + v.Q - valc(v.q, s.P) + v.C

    def nav(s):
        v = s.v
        return val(v.e, s.P) + s.E() + v.M + v.B()

    def expected(s, cred, exe):
        sen = sum(a - g for p, a, g in s.tk if p in ("series", "exit", "refund"))
        return sum(b.L() for b in s.books()) + sen + s.Fr - (s.sent - cred) + (s.recv - exe)

    def check(s):
        for b in s.books():
            assert b.B() >= 0, ("B", b.Bc, b.Br)
            assert b.Bc >= 0 and b.M >= 0 and b.e >= 0 and b.q >= 0
        assert s.K == s.expected(s.cred, s.exe) - (s.adj[2] if s.adj else 0), (
            "cash",
            s.K,
            s.expected(s.cred, s.exe),
        )
        rec = sum(b.M + b.Bc for b in s.books()) + s.Fc
        assert s.cash == rec, ("vault usdg", s.cash, rec)
        assert s.Fc + s.Fr + s.feeSent == s.feeCharged, "fee"
        assert s.Fr == sum(a - g for p, a, g in s.tk if p == "fee"), "fee tickets"
        assert s.weth == sum(b.e for b in s.books())

    # real world
    def deposit(s, a):
        if a <= 0:
            return
        s.cash -= a
        s.sent += a
        s.depq.append(a)

    def req(s, p, a):
        if a > 0:
            s.tk.append([p, a, 0])
            s.wq.append(a)

    def world(s):
        if s.depq and s.r.random() < 0.7:
            a = s.depq.pop(0)
            s.K += a
            s.cred += a
        if s.wq and s.r.random() < 0.5:
            a = s.wq.pop(0)
            s.K -= a
            s.exe += a
            s.pending += a
        if s.pending and s.r.random() < 0.5:
            s.collect()
        s.check()

    def collect(s):
        a = s.pending
        s.pending = 0
        order = {"series": 0, "exit": 1, "refund": 1, "sweep": 2, "capital": 2, "fee": 3}
        for t in sorted(s.tk, key=lambda t: order[t[0]]):
            x = min(a, t[1] - t[2])
            if x <= 0:
                continue
            t[2] += x
            a -= x
            s.recv += x
            if t[0] == "sweep":
                s.v.Br -= x
                s.v.Bc += x
                s.cash += x
            elif t[0] == "capital":
                s.v.D -= x
                s.v.M += x
                s.cash += x
            elif t[0] == "series":
                s.out["series"] += x
            elif t[0] == "fee":
                s.Fr -= x
                s.Fc += x
                s.cash += x
            else:
                s.out["queue"] += x
        for t in s.tk:
            if t[0] == "series":
                x = min(s.v.Bc, t[1] - t[2])
                s.v.Bc -= x
                s.v.Br += x
                s.cash -= x
                t[2] += x
                s.out["series"] += x
                x = min(s.v.M, t[1] - t[2])
                s.v.M -= x
                s.v.D += x
                s.cash -= x
                t[2] += x
                s.out["series"] += x
        a2 = min(a, max(0, s.exe - s.recv))
        assert a2 == a
        if a:
            s.recv += a
            s.v.D -= a
            s.v.M += a
            s.cash += a
        s.tk = [t for t in s.tk if t[1] > t[2]]
        s.check()

    def drain(s):
        while s.depq or s.wq or s.pending:
            while s.depq:
                a = s.depq.pop(0)
                s.K += a
                s.cred += a
            while s.wq:
                a = s.wq.pop(0)
                s.K -= a
                s.exe += a
                s.pending += a
            s.collect()

    def depositCollateral(s):
        v = s.v
        if v.M > s.reserve:
            a = v.M - s.reserve
            v.M -= a
            v.D += a
            s.deposit(a)
        if v.Br < 0:
            x = min(-v.Br, v.Bc)
            v.Bc -= x
            v.Br += x
            s.deposit(x)

    def sweep(s):
        pend = sum(a - g for p, a, g in s.tk if p == "sweep")
        x = s.v.Br - pend
        if x >= SWEEP:
            s.req("sweep", x)

    def charge_fee(s, I0):
        """Protocol fee at settlement, before the Yield."""
        v = s.v
        floor = max(I0, s.peak)
        if s.I > floor and s.N:
            fee = min(fl((s.I - floor) * s.fee * s.N, 10**48), max(0, v.B()))
            fl_ = min(max(v.Br, 0), fee)  # Lighter first, the vault keeps its cash for the Yield
            fc = fee - fl_
            v.Br -= fl_
            v.Bc -= fc
            assert v.Bc >= 0 and (v.Br >= 0 or fl_ == 0), "the fee made the box owe Lighter"
            s.Fc += fc
            s.Fr += fee - fc
            s.feeCharged += fee
            rest = fee - fc
            for t in list(s.tk):  # convert sweeps
                if t[0] == "sweep" and rest > 0:
                    u = min(rest, t[1] - t[2])
                    s.n["fee_conv"] += u > 0
                    t[1] -= u
                    s.tk.append(["fee", u, 0])
                    rest -= u
            s.req("fee", rest)
            s.tk = [t for t in s.tk if t[1] > t[2]]
            s.I -= ce(fee * 10**30, s.N)
            s.n["fee"] += fee > 0
        s.peak = max(s.peak, s.I)
        s.check()

    def send_fee(s):
        s.cash -= s.Fc
        s.feeSent += s.Fc
        s.Fc = 0
        s.check()

    def fund(s, rate):
        tot = sum(b.q for b in s.books())
        f = int(val(tot, s.P) * rate)
        s.K += f
        rest = f
        for b in (s.en, s.lv):
            if b and tot:
                x = fl(f * b.q, tot)
                b.D += x
                rest -= x
        v = s.v
        s.I += fl(rest * 10**30, s.N)
        if rest >= 0:
            v.Br += rest
        else:
            d = min(v.B(), -rest)
            v.Br -= d
            v.C -= -rest - d
        s.check()

    def join(s, b, F, maxfv=None):
        v = s.v
        P = s.P
        N = s.N
        nav = s.nav()
        E = s.E()
        need = ce(F * v.e, v.q)
        eth = min(b.e, need)
        box = ce(F * v.B(), v.q)
        K = b.L() + b.M + b.Bc
        cap = max(0, fl(F * (E + v.M), v.q) + valc(F, P) + valc(need - eth, P))
        lim = 10**60
        if K < box:
            box = max(0, K)
            lim = fl(box * N, v.B()) if v.B() else lim
        capital = min(K - box, cap)
        inn = val(eth, P) + capital - valc(F, P) + box
        fv = max(0, min(fl(inn * N, nav), fl(F * N, v.q), lim))
        if maxfv is not None:
            fv = min(fv, maxfv)
        # money placement: box from vault cash first, capital from Lighter first
        Kv = b.M + b.Bc
        Kl = b.L()
        bv = min(Kv, box)
        bl = box - bv
        Kv -= bv
        Kl -= bl
        ml = min(Kl, capital)
        mv = capital - ml
        Kl -= ml
        Kv -= mv
        v.e += eth
        v.q += F
        v.D += ml
        v.M += mv
        v.Bc += bv
        v.Br += bl
        s.N += fv
        if Kl < 0:
            x = -Kl
            if Kv >= x:
                Kv -= x
                v.M += x
                v.D -= x
                Kl = 0
            else:
                raise AssertionError("leftover below zero")
        return fv, b.e - eth, Kv, Kl

    def i3(s, n0, N0, tag):
        assert s.nav() * N0 >= n0 * s.N, (tag, s.nav() * N0 - n0 * s.N)


def run(seed, mu, fee):
    r = random.Random(seed)
    s = Sim(r, r.randint(1200, 2500) * 10**8, fee)
    v = s.v
    dep = r.choice([20, r.randint(20, 20000)]) * 10**6
    e = fl(dep * 2 * 10**20, 3 * s.P) // LOT * LOT
    v.e = v.q = e
    s.weth = e
    v.Q = val(e, s.P)
    v.D = dep - v.Q
    s.sent = s.cred = v.D
    s.K = v.D + v.Q
    s.N = s.nav() * 10**12
    s.check()
    for ser in range(2):
        sweeps = r.random() < 0.5
        S0 = fl(s.nav() * 10**30, s.N)
        k = fl(W * W, S0)
        I0 = s.I
        x = 0
        lock = 0
        quiet = r.random() < 0.4
        if r.random() < 0.5:
            x = fl((s.N - 10**19) * 9 * W, 10 * k)
            lock = ce(k * x, W)
        for h in range(240):
            s.P = max(10**10, int(s.P * (1 + r.gauss(0, 0.007))))
            s.fund(max(-1e-4, min(1e-4, r.gauss(mu, 1.2e-5))))
            for _ in range(3):
                s.world()
            if r.random() < 0.2:
                s.depositCollateral()
            if sweeps and r.random() < 0.1:
                s.sweep()
            if r.random() < 0.02 and s.K > 0 and not s.wq:  # operator withdraws unasked
                a = r.randint(1, 10**6)
                s.K -= a
                s.exe += a
                s.pending += a
            s.check()
            if r.random() < 0.2:
                a = r.randint(1, 10**9) * r.randint(1, 10**12)
                lk = ce(k * a, W)
                free = s.N - lock
                if lk < free - 10**18:
                    lock += lk
                    x += a
            if x and r.random() < 0.08:
                a = r.randint(1, x)
                lock -= fl(k * a, W)
                x -= a
            assert lock * W >= k * x
            hak = fl(max(0, s.I - I0) * s.N, 10**30)
            s.worst_i2 = min(s.worst_i2, v.B() - hak)
            assert v.B() >= hak, ("I2", v.B() - hak)
            if s.adj:
                d, u, q, c = s.adj
                s.adj = None
                n0 = s.nav()
                v.q -= d
                v.Q -= q
                n1 = s.nav()
                s.I -= ce(c * 10**30, s.N)
                m = min(v.B(), c)
                v.Br -= m
                v.D += m
                assert s.nav() == n1
                s.depositCollateral()
                s.n["adj"] += 1
                hak = fl(max(0, s.I - I0) * s.N, 10**30)
                assert v.B() >= hak
            # close round
            if (
                not quiet
                and h < 230
                and not s.en
                and not s.lv
                and not s.adj
                and r.random() < 0.35
                and s.E() + v.M > 0
            ):
                n0, N0 = s.nav(), s.N
                if r.random() < 0.6:
                    V = r.randint(50, 10000) * 10**6
                    w = 0 if r.random() < 0.5 else fl(V * 10**20, s.P)
                    us = V if not w else 0
                    qt = fl(V * v.q, n0) // LOT * LOT
                    et = ce(V * v.e, n0)
                    if qt >= LOT:
                        b = Book()
                        b.e = w
                        b.M = us
                        s.weth += w
                        s.cash += us
                        s.en = b
                        b.qt = qt
                        b.et = et
                        b.V = V
                        b.left = r.choice([0, 0, 0, 1, 3])
                if r.random() < 0.5:
                    mx = s.N - lock - 10**18
                    if mx > 10**18:
                        F = r.randint(10**12, mx)
                        qx = fl(F * v.q, s.N) // LOT * LOT
                        if qx >= LOT:
                            b = Book()
                            b.F = F
                            b.qx = qx
                            b.e = fl(qx * v.e, v.q)
                            b.q = qx
                            b.D = fl(F * (v.D + v.Q + v.C), s.N)
                            b.M = fl(F * v.M, s.N)
                            Bx = fl(F * v.B(), s.N)
                            b.Bc = min(Bx, fl(F * v.Bc, s.N))
                            b.Br = Bx - b.Bc
                            v.e -= b.e
                            v.q -= qx
                            v.D -= b.D
                            v.M -= b.M
                            v.Bc -= b.Bc
                            v.Br -= b.Br
                            s.N -= F
                            sf = max(0, ce(n0 * s.N, N0) - s.nav())
                            v.D += sf
                            b.D -= sf
                            s.i3(n0, N0, "exit carve")
                            s.lv = b
                            b.left = r.choice([0, 0, 0, 1, 3])
                s.check()
                # execution
                b = s.en
                if b:
                    if b.e < b.et:
                        d = b.et - b.e
                        ps = int(s.P * (1 + r.gauss(0, 0.003)))
                        c = ce(d * ps, 10**20)
                        if c > b.M:
                            d = fl(b.M * 10**20, ps)
                            c = ce(d * ps, 10**20)
                            d = d if c <= b.M else 0
                            c = c if d else 0
                        b.e += d
                        b.M -= c
                        s.weth += d
                        s.cash -= c
                    else:
                        d = b.e - b.et
                        ps = int(s.P * (1 + r.gauss(0, 0.003)))
                        g = fl(d * ps, 10**20)
                        b.e -= d
                        b.M += g
                        s.weth -= d
                        s.cash += g
                    box = ce(b.qt * v.B(), v.q)
                    a = max(0, b.M - box)
                    b.M -= a
                    b.D += a
                    s.deposit(a)
                    F = b.qt if r.random() < 0.7 else r.randint(0, b.qt // LOT) * LOT
                    n = fl(F * int(s.P * (1 + r.gauss(-0.0003, 0.002))), 10**20)
                    b.q += F
                    b.Q += n
                    s.K += n
                b = s.lv
                if b:
                    G = b.qx if r.random() < 0.7 else r.randint(0, b.qx // LOT) * LOT
                    n = ce(G * int(s.P * (1 + r.gauss(0.0003, 0.002))), 10**20)
                    b.q -= G
                    b.Q -= n
                    s.K -= n
                s.check()
            # finalize later
            if (
                (s.en or s.lv)
                and not s.adj
                and (h == 239 or all(b.left <= 0 for b in (s.en, s.lv) if b) and r.random() < 0.9)
            ):
                if s.en:
                    b = s.en
                    n0, N0 = s.nav(), s.N
                    s.en = None
                    if b.q > 0 and v.q > 0:
                        fv, we, kv, kl = s.join(b, b.q)
                        s.i3(n0, N0, "entry")
                    else:
                        fv, we, kv, kl = 0, b.e, b.M + b.Bc, b.L()
                        s.n["refund"] += 1
                    if kl < 0:
                        assert False
                    s.weth -= we
                    s.cash -= kv
                    if kl:
                        s.req("refund", kl)
                    s.n["entry"] += 1
                if s.lv:
                    b = s.lv
                    n0, N0 = s.nav(), s.N
                    s.lv = None
                    qr = b.q
                    er = ce(qr * v.e, v.q) if qr else 0
                    d = max(0, b.e - er)
                    if r.random() < 0.1:
                        d = min(b.e, d + LOT)
                        s.n["over"] += 1  # operator oversold by a lot
                    ps = int(s.P * (1 - abs(r.gauss(0, 0.003))))
                    g = fl(d * ps, 10**20)
                    b.e -= d
                    b.M += g
                    s.weth -= d
                    s.cash += g
                    if qr:
                        fv, we, kv, kl = s.join(b, qr, fl(b.F * qr, b.qx))
                        s.n["ret"] += 1
                        s.i3(n0, N0, "return")
                        assert we == 0
                    else:
                        kv = b.M + b.Bc
                        kl = b.L()
                        if kl < 0:
                            xx = min(-kl, kv)
                            assert kv >= -kl
                            kv += kl
                            v.M += -kl
                            v.D -= -kl
                            kl = 0
                    s.cash -= kv
                    if kl:
                        s.req("exit", kl)
                    s.n["exit"] += 1
                s.check()
            for b in (s.en, s.lv):
                if b:
                    b.left -= 1
            hak = fl(max(0, s.I - I0) * s.N, 10**30)
            assert v.B() >= hak, ("I2b", v.B() - hak)
            # adjustment, reported one step later, also inside rounds; nothing joins in between
            if (
                h < 236
                and not s.adj
                and v.q
                and s.E() > 0
                and s.P * 100 * 3 * v.q >= 124 * 2 * (v.D + v.Q + v.C + v.M) * 10**20
            ):
                d = ce((val(v.q, s.P) // 2 - s.E() - v.M) * 2 * 10**20, 3 * s.P)
                d = (d + LOT - 1) // LOT * LOT
                if 0 < d < v.q and d <= v.e:
                    d = d if r.random() < 0.8 else r.randint(1, d // LOT) * LOT
                    q = ce(d * int(s.P * 1.001), 10**20)
                    u = fl(d * int(s.P * 0.998), 10**20)
                    c = max(0, (q - val(d, s.P)) + (valc(d, s.P) - u))
                    s.K -= q
                    s.adj = (d, u, q, c)
                    v.e -= d
                    v.M += u
                    s.weth -= d
                    s.cash += u
            # liquidation, rare, whole account partly
            if r.random() < 0.0015 and v.q and not s.adj:
                tot = sum(b.q for b in s.books())
                l = r.randint(1, tot // LOT) * LOT
                n = ce(l * s.P, 10**20)
                loss = r.randint(0, max(1, val(tot, s.P) // 50))
                s.K -= n + loss
                bs = [b for b in (s.lv, s.en) if b and b.q]
                parts = [[b, fl(l * b.q, tot) // LOT * LOT] for b in bs]
                vp = l - sum(p for b, p in parts)
                over = max(0, vp - v.q)
                vp -= over
                for p in parts:
                    x2 = min(over, p[0].q - p[1])
                    p[1] += x2
                    over -= x2
                assert over == 0
                ln = n
                ll = loss
                for b, p in parts:
                    an = fl(n * p, l)
                    al = fl(loss * p, l)
                    b.q -= p
                    b.Q -= an
                    b.C -= al
                    ln -= an
                    ll -= al
                v.q -= vp
                v.Q -= ln
                v.C -= ll
                if parts:
                    s.n["liq_round"] += 1
                s.n["liq"] += 1
                s.check()
                d = v.e - v.q  # align
                if d > 0:
                    u = fl(d * s.P, 10**20)
                    v.e -= d
                    v.M += u
                    s.weth -= d
                    s.cash += u
                    s.check()
                if v.q < 100 * LOT:
                    return s, "noshort"
            # I9 when nothing is open, else align
            if not s.adj:
                tol = max(5 * 10**15, v.e // 500)
                gap = v.e - v.q
                if abs(gap) > tol:
                    s.n["align"] += 1
                    assert s.n["align"] <= s.n["adj"] + s.n["liq"] + s.n["over"], ("I9", gap, tol)
                if gap > tol:
                    u = fl(gap * s.P, 10**20)
                    v.e -= gap
                    v.M += u
                    s.weth -= gap
                    s.cash += u
                if -gap > tol:
                    d = (-gap + LOT - 1) // LOT * LOT
                    q2 = ce(d * s.P, 10**20)
                    v.q -= d
                    v.Q -= q2
                    s.K -= q2
                s.check()
            if s.E() + v.M <= val(v.q, s.P) // 40:
                return s, "thin"
        assert not s.en and not s.lv and not s.adj
        if r.random() < 0.3 and s.K > 10**6 and not s.wq:
            a = r.randint(1, max(1, min(s.K, max(1, s.E())) // r.choice([4, 4000, 40000])))
            s.K -= a
            s.exe += a
            s.pending += a
            s.collect()  # capital in the vault
        if v.Br > SWEEP and r.random() < 0.5:
            s.sweep()
        if x:  # Fix per pack before the fee, USD with 18 decimals
            S = fl(s.nav() * 10**30, s.N)
            fix0 = fl(k * S, W) - min(fl(k * S, W), fl(max(0, s.I - I0) * k, W))
        box0, C0, DM0 = v.B(), v.C, v.D + v.M
        s.charge_fee(I0)
        assert v.C == C0 and v.D + v.M == DM0 and v.B() <= box0, "the capital paid a fee"
        if x:
            S = fl(s.nav() * 10**30, s.N)
            vv = fl(k * S, W)
            y = min(vv, fl(max(0, s.I - I0) * k, W))
            assert 0 <= y <= vv
            assert fix0 <= vv - y + 1 and vv - y <= fix0 + 2, ("Fix", fix0, vv - y)
            Y = min(fl(y * x, 10**30), v.B())
            n0, N0 = s.nav(), s.N
            burn = ce(Y * N0, n0)
            assert burn <= lock
            a = min(v.Bc, Y)
            v.Bc -= a
            s.cash -= a
            s.out["series"] += a
            rest = Y - a
            m = min(v.M, rest)
            s.n["settle_m"] += m > 0
            v.M -= m
            v.D += m
            v.Br -= m
            s.cash -= m
            s.out["series"] += m
            rest -= m
            for t in s.tk:  # convert sweeps
                if t[0] == "sweep" and rest > 0:
                    u = min(rest, t[1] - t[2])
                    s.n["settle_conv"] += u > 0
                    t[1] -= u
                    s.tk.append(["series", u, 0])
                    v.Br -= u
                    rest -= u
            if rest:
                s.n["settle_l"] += 1
                s.req("series", rest)
                v.Br -= rest
            s.tk = [t for t in s.tk if t[1] > t[2]]
            s.N -= burn
            s.check()
            assert s.nav() * N0 >= n0 * s.N
            s.n["settle"] += 1
            s.drain()
            assert s.out["series"] >= Y
        s.drain()
        if r.random() < 0.5:
            s.send_fee()
        s.out["series"] = 0
        n0 = s.nav()
        v.M += v.Bc
        v.Bc = 0
        v.D += v.Br
        v.Br = 0
        assert s.nav() == n0
        s.check()
        s.depositCollateral()
        s.drain()
        n = s.nav()
        tq = fl(n * 2 * 10**20, 3 * s.P) // LOT * LOT
        de = tq - v.e
        if de > 0:
            need = ce(de * s.P * 1015, 10**23)
            if need > v.M:
                s.req("capital", need - v.M)
            s.reserve = need
            s.drain()
            s.depositCollateral()
            s.drain()
            assert v.M == need
            s.n["reset_buy"] += 1
            c = valc(de, s.P)
            v.M -= c
            s.cash -= c
            v.e += de
            s.weth += de
            s.reserve = 0
        elif de < 0:
            u = val(-de, s.P)
            v.M += u
            s.cash += u
            v.e += de
            s.weth += de
        d = tq - v.q
        x2 = val(d, s.P) if d >= 0 else -valc(-d, s.P)
        v.q += d
        v.Q += x2
        s.K += x2
        s.depositCollateral()
        s.drain()
        s.check()
    assert not s.tk
    return s, "ok"


def wind_down(cases):
    for seed in range(cases):
        r = random.Random(seed)
        k = r.randint(9 * 10**17, W)
        x = r.randint(1, 10**23)
        N = ce(k * x, W) + r.randint(0, 10**23)
        lock = ce(k * x, W)
        lim = r.choice([0, r.randint(0, 10**16), r.randint(0, 2 * W)])  # usd18 per pack
        got = 0
        A = 0  # A: usd6*1e30 per share unit -> usd18 per share wad
        users = [dict(f=0, y=0, fr=0, yr=0, paid=0, fv=0) for _ in range(5)]
        rem = x
        for u in users[:-1]:
            a = r.randint(0, rem)
            u["f"] = a
            u["y"] = a
            rem -= a
        users[-1]["f"] = users[-1]["y"] = rem
        # shuffle yields around
        for _ in range(4):
            a, b = r.sample(users, 2)
            m = r.randint(0, a["y"])
            a["y"] -= m
            b["y"] += m
        packs = x
        fr = yr = 0
        exch = 0
        ser = 0
        serPaid = 0
        burned = 0
        locked = lock
        freeFV = N - lock
        for step in range(40):
            c = r.random()
            if c < 0.3:
                got += r.randint(0, 5 * 10**9)
                A = fl(got * 10**30, N)
            elif c < 0.6:
                u = r.choice(users)
                a = r.randint(0, u["f"])
                b = r.randint(0, u["y"])
                u["f"] -= a
                u["y"] -= b
                u["fr"] += a
                u["yr"] += b
                fr += a
                yr += b
                need = ce(k * max(fr, yr), W) - exch
                if need > 0:
                    assert locked >= need, ("lock", seed)
                    locked -= need
                    exch += need
                kA = fl(k * A, W)
                Y = min(lim, kA)
                F = kA - Y
                due = fl(u["fr"] * F + u["yr"] * Y, 10**30) - u["paid"]
                avail = fl(exch * A, 10**30) - serPaid
                assert due >= 0
                assert due <= avail, ("pay", seed, due, avail)
                u["paid"] += due
                serPaid += due
            elif c < 0.8:
                u = r.choice(users)
                m = r.randint(0, min(u["f"], u["y"]))
                if m:
                    u["f"] -= m
                    u["y"] -= m
                    packs -= m
                    back = fl(k * m, W)
                    assert locked >= back, ("merge", seed)
                    locked -= back
                    freeFV += back
        # everyone redeems at the end
        for u in users:
            fr += u["f"]
            yr += u["y"]
            u["fr"] += u["f"]
            u["yr"] += u["y"]
            u["f"] = u["y"] = 0
        need = ce(k * max(fr, yr), W) - exch
        assert need <= locked, ("end", seed, need - locked)


def main():
    tot = {}
    end = {}
    w = 10**30
    cases = int(sys.argv[1]) if len(sys.argv) > 1 else 100
    for fee, mu, i in itertools.product((0, 10**17, 2 * 10**17), (1e-5, 0, -1e-5), range(cases)):
        try:
            s, e = run(i * 11 + int(mu * 1e7) + 5, mu, fee)
        except AssertionError as ex:
            print("seed", i, mu, fee, ex)
            raise
        end[e] = end.get(e, 0) + 1
        w = min(w, s.worst_i2)
        for a, b in s.n.items():
            tot[a] = tot.get(a, 0) + b
    print(end, tot, "worst I2", w)

    wind_down(3000)
    print("wind-down ok")


if __name__ == "__main__":
    main()
