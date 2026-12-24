"""把合成情境與公開語料切成「畫面＋前文 → 續寫」。
python build.py <synth.jsonl> <raw 目錄> <輸出目錄> <評測檔...>"""
import glob
import json
import random
import re
import sys
from collections import Counter
from pathlib import Path

import jieba

jieba.setLogLevel(60)
R = random.Random(11)
PUNC = "。，、！？；：…—～「」『』（）《》〈〉【】()[]{}<>,.!?;:\"'~/|\\ \t　"
CN = re.compile("視頻|質量|信息|軟件|網絡|屏幕|硬盤|鼠標|打印|默認|博客|短信|用戶|數據庫|優化|激活|高清|小夥伴|給力|靠譜|立馬|牛逼|土豆絲|出租車|酸奶|菠蘿|幼兒園|高鐵站臺|點贊|直播間|外賣|快遞員|微信|支付寶|淘寶|人民幣|着|啓|裏|爲|衆|麽|[们说这时间对会后发现还没样吗让开东车长门问见觉应该总经过]")
HAN = re.compile(r"[\u4e00-\u9fff]")
HALF = {",": "，", "?": "？", "!": "！", ";": "；"}
# 續寫不能停在這些詞後面，後面一定還有字
DANGLE = set("一 不 才 會 要 都 就 也 很 太 更 最 把 被 讓 跟 和 與 在 對 從 為 到 給 或 及 是 有 這 那 每 再 又 還 沒 可 能 想 去 來 個 我 你 他 她 它 並 而 但 所 以 及其 可以 因為 所以 如果 這個 那個 一個 什麼 怎麼 比較 非常 已經 應該 可能 需要 或者 還是 我們 你們 他們 真的 有點 這些 那些 趕快 直接 先 只 等 用 請 幫".split())
COMMON = Counter()


def norm(s):
    s = re.sub(r"[\[\]【】☐☑✓*]", " ", s)
    s = re.sub(r"\s+", " ", s).strip()
    if len(HAN.findall(s)) * 2 > len(s):
        s = half(s)
    return s


def half(s):
    return re.sub(r"(?<!\d)[,?!;]|[,?!;](?!\d)", lambda m: HALF[m[0]], s)


def parse(paths):
    scen, daily, slot, opened = [], [], [], []
    for l in (l for p in paths.split(",") for l in open(p, encoding="utf-8")):
        d = json.loads(l)
        if d["kind"] == "open":
            for x in d["text"].splitlines():
                if x.count("｜") == 1:
                    a, b = (y.strip() for y in x.split("｜"))
                    b = b.strip("。，！？～…")
                    if 3 <= len(a) <= 45 and 2 <= len(b) <= 9 and b not in a and not CN.search(x) and not re.search(r"[，。？！]", b):
                        opened.append((half(a), b, d["topic"]))
            continue
        if d["kind"] == "daily":
            daily += [(m, d["topic"]) for m in map(norm, d["text"].splitlines()) if ok(m)]
            continue
        m = re.search(r"\[畫面\]\s*\n(.*?)\n\s*\[訊息\]\s*\n(.*)", d["text"], re.S)
        if not m:
            continue
        lines = [x for x in map(norm, m[1].splitlines()) if x]
        msgs = [x for x in map(norm, m[2].splitlines()) if ok(x)][:8]
        if d["kind"] == "slot":
            if 3 <= len(lines) <= 14 and not CN.search(d["text"]):
                pairs = [x.strip().split("｜") for x in m[2].splitlines() if x.count("｜") == 1]
                slot.append({"lines": lines, "pairs": [(a.strip(), b.strip(" 。，！？")) for a, b in pairs], "topic": d["topic"]})
            continue
        if 3 <= len(lines) <= 14 and not CN.search("".join(lines)):
            scen.append({"lines": lines, "msgs": msgs, "topic": d["topic"], "app": d["app"]})
    return scen, daily, slot, opened


def ok(m):
    return 8 <= len(m) <= 60 and not CN.search(m) and len(HAN.findall(m)) >= 6 and not re.search(r"https?:|^\d+[.、]", m)


def cuts(msg):
    """每個詞界：(前文, 續寫 2–8 字)。續寫停在標點或詞界，前文結尾不是空白。"""
    words, pos, out = [], 0, []
    for w in jieba.cut(msg, HMM=False):
        words.append((pos, w))
        pos += len(w)
    for k in range(1, len(words)):
        p = words[k][0]
        if p < 2 or msg[p - 1] in " 　" or words[k][1][0] in PUNC:
            continue
        cont = take([w for _, w in words[k:]], R.choice((5, 8, 8)))
        if cont:
            out.append((msg[:p], cont))
    return out


def take(words, goal):
    """開頭的 2–goal 個字，停在標點或詞界；湊不成就是空字串。"""
    got, full = [], False
    for w in words:
        if w[0] in PUNC and w not in (" ", "/", "-", "_", ".", ":"):
            full = True
            break
        if len("".join(got)) + len(w) > (goal if got else 14):
            break
        got.append(w)
    else:
        full = True
    while not full and got and got[-1] in DANGLE:
        got.pop()
    cont = "".join(got).rstrip(" /-_.:")
    return cont if len(cont) >= 2 else ""


def grams(s, n=2):
    return {s[i:i + n] for i in range(len(s) - n + 1)}


def fit(lines, extra, top=205):
    """相關的幾行保留原順序，前後夾雜別的畫面的文字，總長約 200 字內。"""
    out = list(lines)
    while len("\n".join(out)) > top and len(out) > 1:
        out.pop(0 if R.random() < .5 else -1)
    for x in extra:
        if len("\n".join([*out, x])) > top:
            break
        out.insert(0 if R.random() < .6 else len(out), x)
    return "\n".join(out).replace("<", "").replace(">", "")


def noise(s):
    """OCR 的小毛病：偶爾掉標點或把冒號拆開。"""
    if R.random() < .75:
        return s
    return "".join("" if c in "，。：" and R.random() < .3 else c for c in s)


def corpora(raw):
    import pyarrow.parquet as pq

    raw = Path(raw)
    cv = []
    for f in raw.glob("cv_*.txt"):
        cv += [norm(x) for x in open(f, encoding="utf-8")]
    t = pq.read_table(raw / "sayit_turns.parquet", columns=["text", "language", "speaker"]).to_pylist()
    by, say = Counter(), []
    R.shuffle(t)
    for r in t:
        if r["language"] == "zh" and by[r["speaker"]] < 150:
            for s in re.split(r"(?<=[。！？])", half(r["text"])):
                if ok(s.strip()) and by[r["speaker"]] < 150:
                    by[r["speaker"]] += 1
                    say.append(norm(s))
    cc = []
    for f in sorted(glob.glob(str(raw / "cc_*.parquet"))):
        x = pq.read_table(f, columns=["發言內容"]).column(0).to_pylist()
        for s in R.sample(x, min(len(x), 3000)):
            for p in re.split(r"(?<=[。！？])", half(s or ""))[:2]:
                if ok(p.strip()) and not re.search("議員|主席|質詢|局長|處長|市長|縣長|議會|議長", p):
                    cc.append(norm(p))
    for a in (cv, say, cc):
        R.shuffle(a)
    return [x for x in cv if ok(x)][:11000], say[:4000], cc[:2500]


def banned(evals):
    """題庫的前文與較長的畫面行，不能進訓練資料。"""
    ctx, line = set(), set()
    for f in evals:
        for c in json.load(open(f, encoding="utf-8")):
            ctx.add(c["ctx"])
            line |= {l for l in c["screen"].splitlines() if len(l) >= 8}
    return ctx, line


def main():
    synth, raw, out, *evals = sys.argv[1:]
    ban_ctx, ban_line = banned(evals)
    jieba.set_dictionary(f"{raw}/dict.txt.big")
    src = (Path(__file__).parent / "synth.py").read_text(encoding="utf-8")
    sur, giv = (re.search(rf'{n} = "(.*?)"', src)[1] for n in ("SUR", "GIV"))
    for i in range(0, len(giv), 2):
        for n in ("", *sur):
            jieba.add_word(n + giv[i:i + 2], 200000)
    corp = corpora(raw)
    for a in corp:
        for m in a:
            COMMON.update(grams(m))
    scen, daily, slot, opened = parse(synth)
    R.shuffle(scen)
    print(len(scen), "情境", len(daily), "日常句", len(slot), "填空情境", len(opened), "常識填空")
    pool = [x["lines"] for x in slot]
    rows = []

    def other(topic):
        while (s := R.choice(scen))["topic"] == topic:
            pass
        return s["lines"]

    def add(kind, ctx, cont, screen):
        if any(b in ctx for b in ban_ctx) or any(b in screen for b in ban_line):
            return
        # 有時只看得到最後一句，讓模型也習慣很短的前文
        tail = re.split("[，。？！ ]", ctx)[-1]
        if len(tail) >= 3 and R.random() < .35:
            ctx = tail
        rows.append({"kind": kind, "ctx": ctx, "cont": cont, "screen": screen})

    def free(msg, topic, n, p_screen=.6, before=""):
        """和畫面無關的句子：配別人的畫面，續寫不得和那個畫面有重疊的雙字。"""
        c = cuts(msg)
        for ctx, cont in R.sample(c, min(n, len(c))):
            ctx = before + ctx
            if R.random() < p_screen:
                o = other(topic)
                s = noise(fit(o, R.sample(other(topic), 2)))
                if not grams(cont) & grams(s):
                    add("無關畫面", ctx, cont, s)
            else:
                add("無畫面", ctx, cont, "")

    for s in scen:
        text = "\n".join(s["lines"])
        g = grams(text)
        for i, m in enumerate(s["msgs"]):
            c = cuts(m)
            # 續寫開頭三字以上照著畫面走，才算用到畫面
            used = [(a, b) for a, b in c if len(b) >= 2 and b[:min(3, len(b))] in text and len(HAN.findall(b)) + len(re.findall(r"[A-Za-z0-9]", b)) >= 2
                    and b[:min(3, len(b))] not in a and COMMON[b[:2]] < 25 and a[-1:] + b[:1] not in text]
            rest = [(a, b) for a, b in c if not grams(b) & g]
            for a, b in R.sample(used, min(2, len(used))):
                extra = R.sample(other(s["topic"]), 2) if R.random() < .5 else []
                sc = noise(fit(s["lines"], extra))
                if b[:min(3, len(b))] in sc:
                    add("用到畫面", a, b, sc)
            for a, b in R.sample(rest, min(1, len(rest))) if R.random() < .6 else []:
                add("同情境沒用到", a, b, noise(fit(s["lines"], [])))
            if not used and i >= 4:
                before = R.choice(s["msgs"]) + R.choice("，。") if R.random() < .2 else ""
                free(m, s["topic"], 1, before=before)
    for s in slot:
        for a, b in s["pairs"]:
            text = "\n".join(s["lines"])
            if not 2 <= len(a) <= 40 or b in a or b.replace(" ", "") not in text.replace(" ", ""):
                continue
            if len(b) > 10:  # 太長就停在詞界
                got = ""
                for w in jieba.cut(b, HMM=False):
                    if len(got) + len(w) > 10:
                        break
                    got += w
                b = got.strip(PUNC)
            if len(b) < 2 or b in DANGLE:
                continue
            # 答案所在的行一定留著，才不會教它亂編
            keep = [l for l in s["lines"] if b.replace(" ", "") in l.replace(" ", "")]
            sc = fit(s["lines"], R.sample(other(s["topic"]), 3) if R.random() < .5 else [])
            if keep and b.replace(" ", "") in sc.replace(" ", ""):
                add("填空", a, b, sc)
    for a, b, t in opened:
        # 畫面取自填空情境：滿是人名、時間、地點，但和這句話無關
        s = noise(fit(R.choice(pool), R.sample(other(t), 2))) if R.random() < .75 else ""
        if not grams(b) & grams(s):
            add("常識填空" if s else "無畫面填空", a, b, s)
    for m, t in daily:
        free(m, t, 2)
    n = len(rows)
    for src in corp:
        for m in src:
            free(m, None, 1, .5)
    print(n, "合成", len(rows) - n, "語料")
    seen, uniq = set(), []
    for r in rows:
        k = (r["ctx"], r["cont"], r["screen"][:20])
        if k not in seen:
            seen.add(k)
            uniq.append(r)
    R.shuffle(uniq)
    # 各類上限：鬆散的「用到畫面」太多會教它亂抄，公務語料太多會變公文腔
    cap, n = {"用到畫面": 3000, "同情境沒用到": 7000, "無關畫面": 16000, "無畫面": 9000, "常識填空": 18000, "無畫面填空": 6000}, Counter()
    left = []
    for r in uniq:
        n[r["kind"]] += 1
        if n[r["kind"]] <= cap.get(r["kind"], 10**9):
            left.append(r)
    uniq = left
    print(len(uniq), Counter(r["kind"] for r in uniq))
    Path(out).mkdir(parents=True, exist_ok=True)
    for name, part in (("valid", uniq[:800]), ("train", uniq[800:])):
        with open(f"{out}/{name}.jsonl", "w", encoding="utf-8") as f:
            for r in part:
                f.write(json.dumps(r, ensure_ascii=False) + "\n")


if __name__ == "__main__":
    main()
