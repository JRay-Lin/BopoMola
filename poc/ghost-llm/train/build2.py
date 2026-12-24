"""第二版訓練資料。python build2.py <輸出目錄> <總筆數> --old <第一版的 train.jsonl> --synth <synth2 的 jsonl,…> --checked <verify 的 jsonl,…>
--messages <第一版的 synth.jsonl,…> --dict <dict.txt.big> --evals <題庫.json …>
每筆：kind、ctx、after、cont、screen、group（同一個情境只會落在訓練或驗證其中一邊）。"""
import argparse
import hashlib
import json
import random
import re
from collections import Counter
from pathlib import Path

import jieba

import build
from build import CN, DANGLE, HAN, PUNC, grams, noise, norm, ok, take

R = random.Random(23)
MOST, BEFORE, AFTER = 1000, 160, 80
# 各類占比；帶後文又要看畫面的（pick、swap、有下一行的填空）要夠多，否則會學成「有後文就不看畫面」
SHARE = {"舊短": .15, "舊長": .17, "長填空": .17, "草稿": .15, "句中": .10, "不必補": .05, "衝突": .09, "換事實": .05, "二選一": .07}


def size():
    """畫面的目標字數。"""
    return R.randint(60, 200) if R.random() < .3 else R.randint(200, MOST)


class Pool:
    """別的情境的畫面，一整塊一整塊拿，保留它原本的連貫。"""

    def __init__(self, blocks):
        self.blocks = blocks

    def grow(self, own, goal, cont="", strict=False):
        """own 前後補上別的畫面，直到約 goal 字。strict：補的文字和答案不能有相同的雙字。own 一定整段保留。"""
        n, front, back, miss, share = len("\n".join(own)), [], [], 0, R.random()  # share：own 前面占多少，頭中尾一樣常見
        while n < goal - 8 and miss < 25:
            b = R.choice(self.blocks)
            if (strict and grams(cont) & grams("".join(b))) or (cont and cont in "".join(b)):
                miss += 1
                continue
            if n + len("\n".join(b)) > goal:
                k = R.randrange(len(b))
                b = b[k:k + max(1, len(b) // 3)]
                miss += 1
                if n + len("\n".join(b)) > goal:
                    continue
            n += len("\n".join(b)) + 1
            if R.random() < share:
                front = b + front
            else:
                back = back + b
        return "\n".join([*front, *own, *back]).replace("<", "").replace(">", "")[:MOST + 60]


def window(lines, answer, goal):
    """一份長畫面裡，包含答案、總長約 goal 的連續幾行。"""
    at = [i for i, l in enumerate(lines) if answer in l]
    if not at:
        return None
    a = b = R.choice(at)
    n = len(lines[a])
    while n < goal and (a > 0 or b < len(lines) - 1):
        if a > 0 and (b == len(lines) - 1 or R.random() < .5):
            a -= 1
            n += len(lines[a]) + 1
        else:
            b += 1
            n += len(lines[b]) + 1
    return lines[a:b + 1] if n <= MOST + 40 else None


def words(s):
    out, p = [], 0
    for w in jieba.cut(s, HMM=False):
        out.append((p, w))
        p += len(w)
    return out


def gaps(text, n):
    """從一段完整的文字切出 (種類, 前文, 續寫, 後文)。"""
    ws, out = words(text), []
    spots = [k for k in range(1, len(ws)) if ws[k][0] >= 2 and ws[k][1][0] not in PUNC + "\n" and text[ws[k][0] - 1] not in " 　\n"]
    for k in R.sample(spots, min(n, len(spots))):
        p, x = ws[k][0], R.random()
        line_end = text.find("\n", p)
        if x < .22:  # 前後已經接得起來
            out.append(("不必補", text[:p], "", text[p:]))
        elif x < .75:  # 同一行後面還有字：剛好補滿缺的那一塊
            got, goal = "", R.choice((2, 4, 6, 8))
            for _, w in ws[k:]:
                if w[0] in PUNC + "\n" or (got and len(got) + len(w) > goal):
                    break
                got += w
            rest = text[p + len(got):]
            if got and rest and len(got) <= 10 and (len(got) >= 2 or HAN.match(got)):
                out.append(("句中", text[:p], got, rest))
        else:
            cont = take([w for _, w in ws[k:]] if line_end < 0 else [w for q, w in ws[k:] if q < line_end], R.choice((5, 8, 8)))
            if cont:
                out.append(("行尾", text[:p], cont, text[line_end:] if line_end > 0 and R.random() < .8 else ""))
    return out


def split_screen(text, tag):
    m = re.search(rf"\[畫面\][：:]?\s*\n(.*?)\n\s*\[{tag}\][：:]?\s*\n(.*)", text, re.S)
    return ([x for x in map(norm, m[1].splitlines()) if x], m[2].strip()) if m else (None, None)


def main():
    a = argparse.ArgumentParser()
    a.add_argument("out"), a.add_argument("total", type=int)
    for n in ("old", "synth", "checked", "messages", "dict"):
        a.add_argument("--" + n, required=True)
    a.add_argument("--evals", nargs="+", required=True)
    o = a.parse_args()
    jieba.set_dictionary(o.dict)
    src = (Path(__file__).parent / "synth.py").read_text(encoding="utf-8")
    sur, giv = (re.search(rf'{n} = "(.*?)"', src)[1] for n in ("SUR", "GIV"))
    for i in range(0, len(giv), 2):
        for n in ("", *sur):
            jieba.add_word(n + giv[i:i + 2], 200000)

    docs = [json.loads(l) for p in o.synth.split(",") for l in open(p, encoding="utf-8")]
    checked = [json.loads(l) for p in o.checked.split(",") for l in open(p, encoding="utf-8")]
    old = [json.loads(l) for l in open(o.old, encoding="utf-8")]
    scen, daily, slot, _ = build.parse(o.messages)
    longs = [(d, *split_screen(d["text"], "訊息")) for d in docs if d["kind"] == "long" and not CN.search(d["text"])]
    drafts = [(d, *split_screen(d["text"], "草稿")) for d in docs if d["kind"] == "draft" and not CN.search(d["text"])]
    longs, drafts = ([x for x in v if x[1] and x[2]] for v in (longs, drafts))
    pool = Pool([x["lines"] for x in scen + slot] + [s[i:i + 9] for _, s, _ in longs + drafts for i in range(0, len(s), 9)])
    rows, drop = {k: [] for k in SHARE}, Counter()

    def add(bucket, kind, ctx, cont, after, screen, group):
        if any(cont.endswith(after[:n]) for n in range(1, min(len(cont), len(after)) + 1)):
            drop["續寫和後文重疊"] += 1  # 會教它把後文再寫一次
            return
        rows[bucket].append({"kind": kind, "ctx": ctx[-BEFORE:], "after": after[:AFTER], "cont": cont, "screen": screen,
                             "group": hashlib.md5(group.encode()).hexdigest()[:8]})

    def next_line(p=.25):
        """游標在行尾、下一行另有內容：有後文，但和答案無關。"""
        return "\n" + R.choice(daily)[0] if R.random() < p else ""

    R.shuffle(old)
    for r in old:
        g = r["screen"][:40] or r["ctx"]
        if r["screen"] and R.random() < .6:
            local = r["kind"] in ("無關畫面", "常識填空", "同情境沒用到")
            s = pool.grow(r["screen"].split("\n"), R.randint(250, MOST), r["cont"], strict=local)
            add("舊長", r["kind"] + "＋長", r["ctx"], r["cont"], next_line(.15), s, g)
        else:
            add("舊短", r["kind"], r["ctx"], r["cont"], next_line(.1), r["screen"], g)

    for d, lines, body in longs:
        text = "\n".join(lines)
        for x in body.splitlines():
            if x.count("｜") != 1:
                continue
            q, ans = (y.strip() for y in x.split("｜"))
            ans = ans.strip(PUNC)
            if not (2 <= len(ans) <= 12 and 3 <= len(q) <= 40) or ans not in text or ans in q or ans in DANGLE or len(grams(ans) & grams(q)) * 2 > len(ans):
                drop["長填空"] += 1
                continue
            w = window(lines, ans, size() if R.random() < .4 else MOST)
            if w:
                s = "\n".join(w)
                add("長填空", "長填空", q, ans, next_line(), pool.grow(w, size(), ans) if len(s) < 500 and R.random() < .5 else s.replace("<", "").replace(">", ""), text[:40])

    def screens(own, ctx, cont, after, group):
        """同一題配一到兩種畫面。答案只在自己的畫面裡時，不能換掉畫面。"""
        text = "".join(own)
        need = len(cont) >= 2 and cont in text and cont not in ctx + after
        out = [noise(pool.grow(own, size(), cont))]
        if need:
            return out
        other = lambda: noise(pool.grow(R.choice(pool.blocks), size(), cont, strict=True))
        x = R.random()
        return out if x < .3 else [""] if x < .4 else [other()] if x < .65 else [out[0], other()] if x < .9 else [other(), ""]

    for d, lines, body in drafts:
        body = "\n".join(norm(l) for l in body.splitlines()).strip()
        if len(body) < 30 or "[" in body:
            continue
        for kind, ctx, cont, after in gaps(body, 9):
            for s in screens(lines, ctx, cont, after, body):
                add("不必補" if kind == "不必補" else "草稿", "草稿" + kind, ctx, cont, after, s, body[:40])
    say = [(m, x["lines"]) for x in scen for m in x["msgs"]] + [(m, None) for m, _ in daily]
    R.shuffle(say)
    for m, own in say:
        for kind, ctx, cont, after in gaps(m, 2):
            if kind == "行尾":
                continue
            for s in screens(own or R.choice(pool.blocks), ctx, cont, after, m):
                add("不必補" if kind == "不必補" else "句中", "單句" + kind, ctx, cont, after, s, m)

    for x in checked:
        own = [norm(l) for l in x["screen"].split("/") if l.strip()]
        ctx, cont, after = norm(x["ctx"]), x["cont"].strip(PUNC), norm(x["after"])
        local = ctx + "｜" + after
        if CN.search(local + cont) or len(cont) < 2 or ctx.endswith(cont) or after.startswith(cont):
            drop[x["kind"]] += 1
            continue
        if x["kind"] == "pick":
            s = pool.grow(own, size(), cont)
            if x["other"] in s:
                add("二選一", "二選一", ctx, cont, after, s, x["pair"])
            continue
        # 新說法一定要真的寫在前文或後文裡
        if len(grams(cont) & grams(local)) * 2 < len(grams(cont)):
            drop["clash 沒寫在前後文"] += 1
            continue
        add("衝突", "衝突", ctx, cont, after, pool.grow(own, size(), cont), ctx)
        if R.random() < .35:
            add("衝突", "衝突換畫面", ctx, cont, after, "" if R.random() < .4 else pool.grow(R.choice(pool.blocks), size(), cont), ctx)

    for d in docs:
        if d["kind"] != "swap" or CN.search(d["text"]):
            continue
        for l in d["text"].splitlines():
            p = [y.strip() for y in l.split("｜")]
            if len(p) != 5:
                continue
            s, ctx, one, after, two = p
            if not (2 <= len(one) <= 10 and 2 <= len(two) <= 10 and len(ctx) >= 3) or s.count(one) != 1 or two in s or one in ctx + after or two in ctx + after:
                drop["swap"] += 1
                continue
            goal, seed = size(), R.random()
            for ans in (one, two):
                keep = R.getstate()
                R.seed(seed)  # 兩份畫面只差那一項
                g = pool.grow([norm(x) for x in s.replace(one, "\0").split("/")], goal, one)
                R.setstate(keep)
                if two not in g:
                    add("換事實", "換事實", norm(ctx), ans, norm(after), g.replace("\0", ans), s)

    ban = set()
    pieces = lambda t: (t[i:i + 8] for i in range(len(t) - 7))
    for f in o.evals:
        for c in json.load(open(f, encoding="utf-8")):
            for t in [*c["ctx"].split("\n"), *c.get("after", "").split("\n"), *(c["own"] if "own" in c else []), *(c["screen"].split("\n") if "screen" in c else []), *(x[0] for x in c.get("found", []))]:
                ban.update(pieces(t))
    out = []
    for k, v in rows.items():
        seen, good = set(), []
        for r in v:
            key = (r["ctx"], r["after"], r["cont"], r["screen"][:60])
            if key in seen:
                continue
            seen.add(key)
            if any(g in ban for t in (r["ctx"] + r["cont"], r["after"], r["screen"]) for l in t.split("\n") for g in pieces(l)):
                drop["和題庫重疊"] += 1
                continue
            good.append(r)
        # 同組的樣本留在一起，整組抽
        order = list(dict.fromkeys(r["group"] for r in good))
        R.shuffle(order)
        rank = {g: i for i, g in enumerate(order)}
        good.sort(key=lambda r: rank[r["group"]])
        want = int(o.total * SHARE[k])
        print(f"{k}\t有 {len(good)}\t要 {want}\t取 {min(want, len(good))}")
        out += good[:want]
    R.shuffle(out)
    valid = {g for g in {r["group"] for r in out} if int(g, 16) % 100 < 2}
    Path(o.out).mkdir(parents=True, exist_ok=True)
    parts = {"valid": [r for r in out if r["group"] in valid][:800], "train": [r for r in out if r["group"] not in valid]}
    for n, p in parts.items():
        with open(f"{o.out}/{n}.jsonl", "w", encoding="utf-8") as f:
            for r in p:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")
    t = parts["train"]
    n = sorted(len(r["screen"]) for r in t)
    print("丟掉", dict(drop))
    print(len(t), "筆；驗證", len(parts["valid"]), Counter(r["kind"] for r in t).most_common())
    print(f"沒有畫面 {sum(x == 0 for x in n) / len(n):.0%}｜1–200 字 {sum(0 < x <= 200 for x in n) / len(n):.0%}｜200 字以上 {sum(x > 200 for x in n) / len(n):.0%}｜最長 {n[-1]}")
    af = [r for r in t if r["after"]]
    see = [r for r in af if len(r["cont"]) >= 2 and r["cont"] in r["screen"] and r["cont"] not in r["ctx"] + r["after"]]
    print(f"有後文 {len(af) / len(t):.0%}，其中答案只在畫面 {len(see) / len(af):.0%}；空的續寫 {sum(not r['cont'] for r in t) / len(t):.0%}")


if __name__ == "__main__":
    main()
