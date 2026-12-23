"""品質粗評：python3 score.py <run.jsonl> [題庫.json] [--show]。命中＝關鍵字出現在前 4 個字內，和原型的評法相同。"""
import json
import statistics as st
import sys
from pathlib import Path


def clean(raw, ctx):
    """移植自 ghost-text 原型的 GhostSpike.clean。"""
    lines = [l for l in raw.splitlines() if l]
    t = lines[0].strip(" \t　") if lines else ""
    t = t.strip("「」『』\"…")
    for n in range(min(len(t), len(ctx)), 0, -1):
        if ctx.endswith(t[:n]):
            t = t[n:]
            break
    t = t.rstrip("。，、！？.,!?")
    for n in range(min(6, len(ctx)), 1, -1):
        if (i := t.find(ctx[-n:])) > 0:
            t = t[i + n:]
            break
    s = ctx
    for p in "。，、！？；：.,!?\n":
        s = s.replace(p, "\0")
    parts = [x for x in s.split("\0") if x]
    s = parts[-1] if parts else ""
    if len(s) >= 2 and len(t) >= 2:
        rest = list(s[-2:])
        for c in t[:4]:
            if rest and c == rest[0]:
                rest.pop(0)
        if not rest or t.startswith(s[:2]):
            return ""
    return t if len(t) <= 14 else ""


def copied(t, screen, n=4):
    return any(t[i:i + n] in screen for i in range(len(t) - n + 1))


if __name__ == "__main__":
    cases = json.load(open(next((a for a in sys.argv[2:] if a.endswith(".json")), Path(__file__).parent / "quality.json"), encoding="utf-8"))
    rows = [json.loads(l) for l in open(sys.argv[1], encoding="utf-8")]
    for m in dict.fromkeys(r["model"] for r in rows):
        x = [(cases[r["i"]], r, clean(r["text"], cases[r["i"]]["ctx"])) for r in rows if r["model"] == m and r["phase"] == "screen"]
        hit = lambda c, t: any(0 <= t.find(k) <= 3 for k in c["keys"])
        part = lambda s: [(c, r, t) for c, r, t in x if c["set"] == s]
        res = " ".join(f"{s} {sum(hit(c, t) for c, _, t in part(s))}/{len(part(s))}" for s in ("old", "rel") if part(s))
        irr = part("irr")
        ms = {p: sorted(r["total"] for r in rows if r["model"] == m and r["phase"] == p) for p in ("plain", "screen")}
        speed = " ".join(f"{p} {st.median(v):.0f}/{v[int(len(v) * .95)]:.0f}ms" for p, v in ms.items())
        print(f"{m:22} 命中 {res} | 無關畫面：空白 {sum(not t for *_, t in irr)} 照抄 {sum(copied(t, c['screen']) for c, _, t in irr)} /{len(irr)} | {speed}")
    if "--show" in sys.argv:
        for i, c in enumerate(cases):
            print(f"[{c['set']}] {c['ctx']}｜" + "｜".join(f"{r['model'].split('/')[-1][:12]}→{clean(r['text'], c['ctx']) or '∅'}" for r in rows if r["phase"] == "screen" and r["i"] == i))
