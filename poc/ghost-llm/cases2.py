"""把 bank/*.txt 組成題目。python3 cases2.py → dev2.json、sealed2.json、sealed3.json。畫面是一行行帶座標的文字，由 eval2.py 依各模型的挑法取用。"""
import json
import random
import re
from pathlib import Path

HERE = Path(__file__).parent


def bank(name):
    out, kind = {}, None
    for l in (HERE / f"bank/{name}.txt").read_text(encoding="utf-8").splitlines():
        if l.startswith("## "):
            kind = l.split()[1].rstrip("2")
        elif "|" in l and not l.startswith("# "):
            out.setdefault(kind, []).append([x.strip().replace("⏎", "\n") for x in l.split("|")])
    return out


def build(name, seed):
    b, rnd, out = bank(name), random.Random(seed), []
    split = lambda s: [x.strip() for x in s.split(",") if x.strip()]
    lines = [x.strip() for k, c in (("find", (2, 3)), ("both", (4, 5)), ("clash", (4,))) for r in b[k] for i in c for x in r[i].split("/")]

    def add(kind, i, variant, ctx, keys=(), after="", bad=(), own=(), size=0, at=None):
        """own：這一題自己的畫面行。size：畫面總字數，其餘用別題的行補滿；at：自己的行放在 0–1 的哪個位置。"""
        found, caret = [], None
        if size:
            avoid = [k for k in [*keys, *bad] if len(k) > 1]
            pool = [l for l in lines if l not in own and not any(k in l for k in avoid)]
            fill, n = [], sum(map(len, own))
            for l in rnd.sample(pool, len(pool)):
                if n + len(l) > size:
                    break
                fill.append(l)
                n += len(l)
            k = round((rnd.random() if at is None else at) * len(fill))
            text = [*fill[:k], *own, *fill[k:]]
            found = [[t, 100, 100 + 22 * j, 14 * len(t), 20] for j, t in enumerate(text)]
            # 多半在最下面打字，其餘在畫面中間
            row = len(text) if rnd.random() < .6 else rnd.randrange(len(text) + 1)
            for f in found[row:]:
                f[2] += 44
            caret = [100 + 14 * len(ctx.split("\n")[-1]) % 600, 100 + 22 * row + 11, 2, 20]
        out.append({"set": kind, "id": f"{kind}{i}", "variant": variant, "ctx": ctx, "after": after, "keys": list(keys), "bad": list(bad),
                    "own": list(own[:1]), "found": found, "caret": caret})

    long = lambda: rnd.randint(600, 1000)
    for i, (ctx, keys) in enumerate(b["local"]):
        add("local", i, "plain", ctx, split(keys))
        add("local", i, "noise", ctx, split(keys), size=long())
    for i, (ctx, keys, after) in enumerate(b["after"]):
        add("after", i, "plain", ctx, split(keys), after)
        add("after", i, "noise", ctx, split(keys), after, size=long())
    for i, (ctx, after) in enumerate(b["join"]):
        add("join", i, "plain", ctx, after=after)
        add("join", i, "noise", ctx, after=after, size=long())
    for i, (ctx, keys, line, near) in enumerate(b["find"]):
        own, size = [line, near], long()
        rnd.shuffle(own)
        add("find", i, "short", ctx, split(keys), own=own, size=190)
        for v, at in (("front", .08), ("mid", .5), ("back", .92)):
            add("find", i, v, ctx, split(keys), own=own, size=size, at=at)
    for i, (ctx, keys, after, bad, line, near) in enumerate(b["both"]):
        own = [line, near]
        rnd.shuffle(own)
        for v, size in (("short", 190), ("long", long())):
            add("both", i, v, ctx, split(keys), after, split(bad), own, size)
    for i, (ctx, keys, after, bad, own) in enumerate(b["clash"]):
        if not ctx:
            continue
        for v, size in (("short", 190), ("long", long())):
            add("clash", i, v, ctx, split(keys), after, split(bad), own.split("/"), size)
    return out


def check(cases):
    wrong = []
    for c in cases:
        screen, say = "\n".join(f[0] for f in c["found"]), c["ctx"] + "｜" + c["after"]
        if c["set"] in ("find", "both") and not any(k in screen for k in c["keys"]):
            wrong.append(f"答案不在畫面：{c['id']} {say}")
        if c["set"] in ("both", "clash") and not any(k in screen for k in c["bad"]):
            wrong.append(f"另一個說法不在畫面：{c['id']} {say}")
        if c["set"] == "clash" and any(k in screen for k in c["keys"] if len(k) > 1):
            wrong.append(f"衝突題的答案不該在畫面：{c['id']} {say}")
        if c["set"] == "clash" and not any(k in say for k in c["keys"]):
            wrong.append(f"（要推算，請人工確認）衝突題的前後文沒有答案：{c['id']} {say}")
        if c["set"] == "find" and any(k in c["ctx"] for k in c["keys"]):
            wrong.append(f"前文已有關鍵字：{c['id']} {say}")
    return sorted(set(wrong))


if __name__ == "__main__":
    made = {n: build(n, s) for n, s in (("dev2", 21), ("sealed2", 22), ("sealed3", 23))}
    grams = lambda cs: {x[i:i + 8] for c in cs for x in re.split("\n", c["ctx"] + "\n" + c["after"]) for i in range(len(x) - 7)}
    print("封存題庫和前面重疊的 8 字片段", grams(made["sealed3"]) & (grams(made["dev2"]) | grams(made["sealed2"])), grams(made["dev2"]) & grams(made["sealed2"]))
    for n, cs in made.items():
        if wrong := check(cs):
            print(n, *wrong, sep="\n")
        json.dump(cs, open(HERE / f"{n}.json", "w", encoding="utf-8"), ensure_ascii=False, separators=(",", ":"))
        size = sorted(sum(len(f[0]) for f in c["found"]) for c in cs if c["variant"] in ("front", "long", "noise"))
        print(n, len(cs), "題次；長畫面字數", size[0], size[len(size) // 2], size[-1])
