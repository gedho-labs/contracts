#!/usr/bin/env python3
"""Searches every reachable state of the status machine for dead ends.

`guard` and `emergencyExit` need a high price, so no goal may depend on them.

A state is the base status, the sticky holds, the open round, the open vault command, and how ETH compares
with the short. Every rule is a transition with the one who makes it: report (both reporters), operator,
public, admin, or world (prices, liquidation, requests). From every reachable state the goal must be within
reach of the named actors:

  P1  reports + operator + public : Normal, nothing open, nothing held
  P2  reports + public            : an exit can be closed or is final (the operator only reports)
  P3  reports + public            : an emergency exit always ends in NoShort, once Admin started it
  P4  reports + operator + public : during a pause, every open round still finishes, without waiting for
                                    the pause to end (the guardian pauses, Admin or time end it)

The pause of GedhoControl is a dimension of its own: it stops closeRound and the reset, and nothing that
looks after the short.

Being late with reports is not a state here: it only blocks, and after 14 days the wind-down opens.
"""

import sys
from collections import namedtuple, deque

# short, eth: 0 or 1 (something is there). gap: sign of eth - short beyond the tolerance.
# en, lv: None or (reported, filled or left, ethOpen). cmd: None or (kind, reported, ethOpen).
State = namedtuple("State", "base pos guard emx lost short eth gap en lv cmd paused")

MUTATIONS = set()
START = State("N", 0, 0, 0, 0, 1, 1, 0, None, None, None, 0)
OPERATOR_KINDS = ("adjust", "align", "reset", "reopen")
WHOLE = ("emx", "close")


def held(s):
    return bool(s.pos or s.guard or s.emx)


def round_open(s):
    return s.en is not None or s.lv is not None


def account_short(s):
    return s.short or (s.en is not None and s.en[1] == 1) or (s.lv is not None and s.lv[1] == 1)


def settle_base(s):
    """Moves that a report, finishCommand, a finalization or a public sale check."""
    if s.cmd is None and not account_short(s):
        if s.base == "N" and (s.en is None or s.en[0] or "entry does not wait" in MUTATIONS):
            s = s._replace(base="S", lost=1 if s.eth else 0, pos=0)
        elif (
            s.base == "E"
            and not s.eth
            and (s.en is None or s.en[0] or "entry does not wait" in MUTATIONS)
        ):
            s = s._replace(base="S", lost=0, pos=0)
    if s.base == "N" and s.cmd is None:
        s = s._replace(pos=1 if s.gap else 0)
    if s.base == "N" and not s.gap:
        s = s._replace(lost=0)
    if s.base != "N":
        s = s._replace(pos=0)
    return s


def book(s, short, eth, gap=None):
    if not short and not eth:
        gap = 0
    elif not short:
        gap = 1
    elif not eth:
        gap = -1
    elif gap is None:
        gap = s.gap
    return s._replace(short=short, eth=eth, gap=gap)


def moves(s, mutate=frozenset()):
    out = []

    def add(actor, name, t):
        out.append((actor, name, t))

    idle = s.cmd is None
    # ---------------------------------------------------------------- pause
    if s.paused:
        add("admin", "unpause", s._replace(paused=0))
        add("time", "pause ends after 14 days", s._replace(paused=0))
    else:
        add("guardian", "pause", s._replace(paused=1))
    # ---------------------------------------------------------------- world
    if s.base == "N" and not held(s) and not round_open(s) and idle and not s.paused:
        for en in (None, (0, 0, 1)):
            for lv in (None, (0, 1, 1)):
                if en or lv:
                    add("public", "closeRound", s._replace(en=en, lv=lv))
    if s.base == "S" and not held(s) and not round_open(s) and idle and not s.paused:
        add("public", "closeRound NoShort", s._replace(lv=(1, 0, 1 if s.eth else 0)))
    if s.short:
        # forced reduction, reported: all, or part of it
        t = book(s, 0, s.eth)._replace(lost=1)
        t = t._replace(en=t.en and (t.en[0], 0, t.en[2]), lv=t.lv and (t.lv[0], 0, t.lv[2]))
        add("world", "liquidated", settle_base(t))
        add(
            "world",
            "liquidated in part",
            settle_base(book(s, 1, s.eth, 1 if s.eth else -1)._replace(lost=1)),
        )
    # ---------------------------------------------------------------- reports on the round
    if s.en and not s.en[0]:
        for f in (0, 1):
            if f and s.base == "S" and "entry does not wait" not in mutate:
                raise AssertionError("an unreported entry in NoShort")
            add("report", "entry done", settle_base(s._replace(en=(1, f, f))))
    if s.lv and not s.lv[0]:
        for r in (0, 1) if s.base != "S" else (0,):
            add("report", "exit done", s._replace(lv=(1, r, s.lv[2])))
    # an entry or exit that was cut can still be filled before the report; a later whole close clears it
    # ---------------------------------------------------------------- swaps for the round
    if s.en and s.en[0] and s.en[2]:
        add("public", "swap entry", s._replace(en=(1, s.en[1], 0)))
        add("public", "entry ETH patience is over", s._replace(en=(1, s.en[1], 0)))
    if s.lv and s.lv[0] and s.lv[2]:
        add("public", "swap exit", s._replace(lv=(1, s.lv[1], 0)))
    # ---------------------------------------------------------------- finalizeRound
    if round_open(s) and not held(s) and s.base in ("N", "S", "E"):
        ok = all(b is None or (b[0] and not b[2]) for b in (s.en, s.lv))
        joins = any(b is not None and b[1] for b in (s.en, s.lv))
        if ok and joins and (s.base != "N" or not idle):
            ok = False
        if ok and "finalize only normal" in mutate and s.base != "N":
            ok = False
        if ok and "pause stops finalize" in mutate and s.paused:
            ok = False
        if ok:
            t = s._replace(en=None, lv=None)
            if joins and not t.short:
                t = book(t, 1, 1, 0)
            add("public", "finalizeRound", settle_base(t))
            if joins:
                add("public", "finalizeRound, ETH missing", settle_base(book(t, 1, t.eth, -1)))
    # ---------------------------------------------------------------- operator commands
    if s.base == "N" and s.pos and not idle and s.cmd[0] in ("adjust", "align"):
        if "no public align" not in mutate:
            add("public", "public repair cuts the operator", s._replace(cmd=("cut", 0, 0)))
    if idle and s.base == "N":
        if s.short and s.eth:
            add("operator", "startAdjust", s._replace(cmd=("adjust", 0, 1)))
        if s.gap and ("align outside rounds" not in mutate or not round_open(s)):
            add("operator", "startAlign", s._replace(cmd=("align", 0, 1 if s.gap > 0 else 0)))
        if not held(s) and not round_open(s) and not s.paused:
            add("operator", "startReset", s._replace(cmd=("reset", 0, 1)))
        if (
            s.pos
            and "no public align" not in mutate
            and ("align outside rounds" not in mutate or not round_open(s))
        ):
            add(
                "public",
                "align after 30 minutes",
                s._replace(cmd=("palign", 0, 1 if s.gap > 0 else 0)),
            )
    if idle and s.base == "S" and not round_open(s) and not held(s):
        add("operator", "startReopen", s._replace(cmd=("reopen", 0, 1)))
    # ---------------------------------------------------------------- protections
    if s.base == "N" and s.short and not s.emx:
        cut = s.cmd is None or s.cmd[0] not in WHOLE
        if cut and not s.guard:
            add("price", "guard", s._replace(guard=1, cmd=("guard", 0, 1)))
        if cut:
            add("price", "emergencyExit", s._replace(emx=1, guard=0, cmd=("emx", 0, 1)))
    if s.base in ("N", "S"):
        add("admin", "closeAll", s._replace(base="E", pos=0, guard=0, emx=0, cmd=("close", 0, 1)))
    if s.base == "E" and idle and account_short(s):
        add("public", "repeatClose", s._replace(cmd=("close", 0, 1)))
    # ---------------------------------------------------------------- command results
    if s.cmd:
        kind, rep, eth_open = s.cmd
        if not rep:
            if kind in WHOLE:
                t = book(s, 0, s.eth)
                t = t._replace(en=t.en and (1, 0, 0), lv=t.lv and (1, 0, t.lv[2]))
                # an entry that was not reported may still turn out to be filled after the close
                if s.en and not s.en[0]:
                    u = t._replace(en=s.en, cmd=(kind, 1, eth_open))
                    add("report", kind + " filled, entry open", u)
                add("report", kind + " filled", t._replace(cmd=(kind, 1, eth_open)))
                add("report", kind + " not filled", s._replace(cmd=(kind, 1, eth_open)))
            elif kind == "guard":
                for gap in (-1, 0, 1):
                    add(
                        "report", "guard done", book(s, 1, 1, gap)._replace(cmd=(kind, 1, eth_open))
                    )
            elif kind == "reopen":
                add("report", "reopen filled", book(s, 1, 1, 0)._replace(cmd=(kind, 1, 0)))
                add("report", "reopen not filled", s._replace(cmd=(kind, 1, 0)))
                add(
                    "report",
                    "reopen, ETH missing",
                    book(s, 1, s.eth, -1)._replace(cmd=(kind, 1, 0)),
                )
            elif kind == "cut":
                for gap in (-1, 0, 1):
                    add(
                        "report",
                        "cut command done",
                        book(s, 1, s.eth, gap)._replace(cmd=(kind, 1, 0)),
                    )
            elif kind in ("align", "palign"):
                add("report", "align done", book(s, 1, 1, 0)._replace(cmd=(kind, 1, 0)))
                add("report", "align not filled", s._replace(cmd=(kind, 1, 0)))
            else:
                for gap in (-1, 0, 1):
                    add("report", kind + " done", book(s, 1, 1, gap)._replace(cmd=(kind, 1, 0)))
        else:
            t = s._replace(cmd=None)
            if kind == "guard":
                t = t._replace(guard=0)
            if kind == "emx":
                t = t._replace(emx=0)
            if kind == "reopen":
                if t.short:
                    t = t._replace(base="N", lost=0)
                elif t.eth:
                    t = t._replace(lost=1)
            add("public", "finishCommand", settle_base(t))
    # ---------------------------------------------------------------- public sales
    repairing = s.cmd and s.cmd[0] in ("reopen", "align", "palign")
    if s.eth and not repairing:
        if s.base == "E" or s.emx or (s.base == "S" and s.lost):
            t = book(s, s.short, 0)
            if s.cmd:
                t = t._replace(cmd=(s.cmd[0], s.cmd[1], 0))
            add("public", "sellAfterTrigger", settle_base(t))
        elif s.base == "N" and s.lost and s.gap > 0:
            add("public", "sell the difference", settle_base(book(s, s.short, s.eth, 0)))
    return out


def explore(mutate=frozenset()):
    MUTATIONS.clear()
    MUTATIONS.update(mutate)
    seen, queue = {START}, deque([START])
    edges = {}
    while queue:
        s = queue.popleft()
        edges[s] = moves(s, mutate)
        for _, _, t in edges[s]:
            if t not in seen:
                seen.add(t)
                queue.append(t)
    return edges


def cannot_reach(edges, actors, goal, start=lambda s: True):
    back = {}
    for s, ms in edges.items():
        for a, _, t in ms:
            if a in actors:
                back.setdefault(t, []).append(s)
    good = {s for s in edges if goal(s)}
    queue = deque(good)
    while queue:
        for p in back.get(queue.popleft(), ()):
            if p not in good:
                good.add(p)
                queue.append(p)
    return [s for s in edges if start(s) and s not in good]


def check(mutate=frozenset()):
    edges = explore(mutate)
    calm = lambda s: s.base == "N" and not held(s) and not round_open(s) and s.cmd is None
    free = lambda s: s.base in ("N", "S") and not held(s) and not round_open(s) and s.cmd is None
    return len(edges), {
        "P1": cannot_reach(edges, {"report", "operator", "public"}, calm, lambda s: s.base != "E"),
        "P2": cannot_reach(edges, {"report", "public"}, free, lambda s: s.base != "E"),
        "P3": cannot_reach(
            edges, {"report", "public"}, lambda s: s.base == "S", lambda s: s.base == "E"
        ),
        "P4": cannot_reach(
            edges,
            {"report", "operator", "public"},
            lambda s: s.paused and not round_open(s),
            lambda s: s.paused,
        ),
    }


def main():
    states, bad = check()
    print(states, "states", {k: len(v) for k, v in bad.items()})
    for name, items in bad.items():
        for s in items[:5]:
            print(" ", name, s)
    if any(bad.values()):
        sys.exit(1)
    for mutation in (
        "finalize only normal",
        "align outside rounds",
        "no public align",
        "entry does not wait",
        "pause stops finalize",
    ):
        _, broken = check(frozenset([mutation]))
        found = sum(map(len, broken.values()))
        print(f"  with '{mutation}': {found} dead ends")
        if not found:
            sys.exit("the search does not notice: " + mutation)


if __name__ == "__main__":
    main()
