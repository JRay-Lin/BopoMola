"""畫面文字怎麼挑。about() 逐行移植自 ScreenText（macos/Sources/ShanjieSettingsKit/ScreenWire.swift），是第一版模型的現況；
fixed() 是第二版的挑法：離游標近的先收，收滿就固定，不隨打字改變。test_screen.py 會和 Swift 的輸出核對。
一塊文字是 (字, x, y, 寬, 高)，游標是 (x, y, 寬, 高)，原點在左上。"""
import math
import re


def gap(f, c):
    return max(c[1] - (f[2] + f[4]), f[2] - (c[1] + c[3]), 0) + max(c[0] - (f[1] + f[3]), f[1] - (c[0] + c[2]), 0) / 2


def pieces(found, caret, most=2500):
    parts = []
    for t, x, y, w, h in found:
        lines = [l for l in re.sub("([。！？!?])", r"\1\n", t).splitlines() if l]
        h /= max(len(lines), 1)
        for i, l in enumerate(lines):
            s = " ".join(x_ for x_ in l.split() if len(x_.encode()) < 20 or not x_.isascii())
            f = (s, x, y + i * h, w, h)
            if len(s) >= 2 and not caret[1] < f[2] + h / 2 < caret[1] + caret[3]:
                parts.append(f)
    return near(parts, caret, most)


def near(parts, caret, most):
    out = []
    for f in sorted(parts, key=lambda f: gap(f, caret)):
        if most <= 0:
            break
        out.append((f[0][:most], *f[1:]))
        most -= len(f[0])
    return out


def pairs(s):
    c = [x for x in s.lower() if x.isalpha() or x.isnumeric()]
    return {a + b for a, b in zip(c, c[1:])}


def lay(kept):
    return "\n".join(f[0] for f in sorted(kept, key=lambda f: (f[2], f[1])))


def about(parts, context, caret, limit=200):
    typed, want, seen, all_, sets = pairs(context), pairs(context[-24:]), set(), [], []
    for p in parts:
        if p[0] in seen:
            continue
        seen.add(p[0])
        s = pairs(p[0])
        if len(s) >= 5 and len(s & typed) * 5 >= len(s) * 4:
            continue
        all_.append(p)
        sets.append(s)
    known = {}
    for s in sets:
        for g in s:
            known[g] = known.get(g, 0) + 1
    shared = [sum(math.log((len(all_) + 1) / known[g]) for g in sorted(want & s)) for s in sets]
    mid = [f[2] + f[4] / 2 for f in all_]
    score = []
    for i, f in enumerate(all_):
        beside = max((shared[j] for j, g in enumerate(all_) if j != i and abs(mid[j] - mid[i]) < 2 * max(f[4], 14) and abs(g[1] - f[1]) < 30), default=0)
        button = len(f[0]) <= 4 and beside == 0
        score.append((shared[i] + .3 * beside + 4 * math.exp(-gap(f, caret) / 80)) * (.3 if button else 1))
    kept = []
    for i in sorted(range(len(all_)), key=lambda i: (-score[i], i)):
        if limit <= 0:
            break
        kept.append((all_[i][0][:limit], *all_[i][1:]))
        limit -= len(all_[i][0])
    return lay(kept)


def fixed(parts, caret, limit):
    seen, once = set(), []
    for p in parts:
        if p[0] not in seen:
            seen.add(p[0])
            once.append(p)
    return lay(near(once, caret, limit)).replace("<", "").replace(">", "")
