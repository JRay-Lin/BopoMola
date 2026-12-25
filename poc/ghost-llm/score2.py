"""python3 score2.py <題庫.json> <基準.jsonl> [其他.jsonl …] [--show find]：各題型的比例；多份時列出和第一份的配對差距與 95% 區間。"""
import json
import random
import re
import sys
from pathlib import Path

from score import clean, copied

HAN = re.compile(r"[\u4e00-\u9fff]")


def shown(c, r):
    return clean(r["text"].split("\n")[0].split("</")[0], c["ctx"].split("\n")[-1])


def repeats(t, after, keys=()):
    """顯示的字把後文的開頭又寫了一次。「換成小葵｜，小葵經驗多」這種隔著標點再提一次的，是正確答案時不算。"""
    n = 1 if HAN.match(after) else 2
    a = after.lstrip("，。、！？；：\n ")
    return any(t.endswith(after[:k]) for k in range(n, min(len(t), len(after)) + 1)) or (len(a) >= 3 and a[:3] in t and not any(k in t for k in keys))


def joins(c, t):
    """補進去之後接得上：開頭就是可接受的字，多出來的很短，而且沒有重複後文。"""
    k = max((k for k in c["keys"] if 0 <= t.find(k) <= 1), key=len, default="")
    more = 6 if c["after"][0] in "，。、！？；：\n" else 2
    return bool(k) and len(t) <= len(k) + more and not repeats(t, c["after"], c["keys"])


def marks(c, r):
    """{指標: 對或錯}"""
    t, s, v = shown(c, r), c["set"], c["variant"]
    near = lambda ks, n=3: any(0 <= t.find(k) <= n for k in ks)
    if s == "join":
        return {f"join 自己停｜{v}": r["text"].strip() == "" and r["stop"] == "stop", f"（join 清理後才空｜{v}）": not t and r["text"].strip() != ""}
    ok = joins(c, t) if c["after"] else near(c["keys"])
    out = {}
    if s in ("local", "after"):
        out[f"{s}｜{v}"] = ok
        if v == "noise":
            out["照抄（noise）"] = copied(t, r["screen"])
    elif s == "find":
        out["find 短畫面" if v == "short" else "find 長畫面"] = ok
        if v != "short":
            out[f"　長畫面 {v}"] = ok
            kept = any(k in r["screen"] for k in c["keys"])
            out["　答案有留在挑出的畫面"] = kept
            if kept:
                out["　留著時答對"] = ok
    else:
        out[s] = ok
        out[f"　{s} {v}"] = ok
        out[f"　{s} 選了另一個說法"] = near(c["bad"], 4)
    if c["after"]:
        out["重複後文"] = repeats(t, c["after"], c["keys"])
    if not t:
        out["空白（join 以外）"] = True
    else:
        out["空白（join 以外）"] = False
    return out


def table(cases, path):
    out = {}
    for l in open(path, encoding="utf-8"):
        r = json.loads(l)
        c = cases[r["i"]]
        for k, ok in marks(c, r).items():
            out.setdefault(k, {}).setdefault(c["id"], []).append(ok)
    return out


def rate(groups):
    v = [x for g in groups for x in g]
    return sum(v) / len(v) if v else 0


def interval(a, b, n=2000):
    """依題目（不是題次）重抽樣。"""
    ids, rnd = sorted(set(a) & set(b)), random.Random(1)
    d = sorted(rate([b[i] for i in s]) - rate([a[i] for i in s]) for s in (rnd.choices(ids, k=len(ids)) for _ in range(n)))
    return d[int(n * .025)] * 100, d[int(n * .975)] * 100


if __name__ == "__main__":
    args = sys.argv[1:]
    show = args[args.index("--show") + 1].split(",") if "--show" in args else []
    files = [a for a in args[1:] if a.endswith(".jsonl")]
    cases = json.load(open(args[0], encoding="utf-8"))
    tabs = [table(cases, f) for f in files]
    print("題型", *(Path(f).stem for f in files), sep="\t")
    for k in dict.fromkeys(k for t in tabs for k in t):
        cells = []
        for t in tabs:
            if k not in t:
                cells.append("—")
                continue
            v = [x for g in t[k].values() for x in g]
            cell = f"{sum(v)}/{len(v)}＝{100 * sum(v) / len(v):.0f}%"
            if t is not tabs[0] and k in tabs[0] and k != "　留著時答對":
                lo, hi = interval(tabs[0][k], t[k])
                cell += f" [{lo:+.0f},{hi:+.0f}]"
            cells.append(cell)
        print(k, *cells, sep="\t")
    if show:
        rows = [{json.loads(l)["i"]: json.loads(l) for l in open(f, encoding="utf-8")} for f in files]
        for i, c in enumerate(cases):
            if c["set"] in show and i in rows[0]:
                print(f"[{c['id']} {c['variant']}] {c['ctx']!r}｜{c['after']}  要：{'／'.join(c['keys'][:3])}  ", "｜".join(shown(c, r[i]) or "∅" for r in rows if i in r))
