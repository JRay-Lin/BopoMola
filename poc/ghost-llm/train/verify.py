"""讓模型自己補空格，核對衝突題與二選一的題目真的看得出答案。python verify.py <模型> <synth2 的 jsonl> <out.jsonl>
二選一出成選擇題（順序隨機），兩題都答對才留。衝突題先用規則確認新說法真的寫在前後文裡，再問補上去之後通不通順。"""
import json
import random
import sys
from pathlib import Path

from mlx_lm import batch_generate
from mlx_lm.utils import load_model, load_tokenizer

from share import alone, give_way

R = random.Random(5)
ASK = """{screen}有人在打一段話，中間缺了一塊，用＿＿表示：
「{a}＿＿{b}」
＿＿最合理的是哪一個？
1. {x}
2. {y}
3. 看不出來，兩個都可以
只回答數字："""
SMOOTH = """有人打了這段話：
「{t}」
讀起來怎麼樣？
1. 通順自然，像真人會打的
2. 有地方不通順、重複累贅，或前後矛盾
只回答數字："""


def grams(s):
    return {s[i:i + 2] for i in range(len(s) - 1)}


def rows(path):
    for l in open(path, encoding="utf-8"):
        d = json.loads(l)
        if d["kind"] not in ("clash", "pick"):
            continue
        for x in d["text"].splitlines():
            p = [y.strip() for y in x.split("｜")]
            if d["kind"] == "clash" and len(p) == 5:
                s, a, c, b, old = p
                if (2 <= len(c) <= 12 and len(a) >= 2 and old and old in s and old not in c and c not in s
                        and len(grams(c) & grams(a + "｜" + b)) * 2 >= len(grams(c)) and c not in a[-len(c) - 4:]):
                    yield {**d, "text": None, "screen": s, "ctx": a, "cont": c, "after": b, "other": old}
            elif d["kind"] == "pick" and len(p) == 6:
                s, a, c1, b1, c2, b2 = p
                if len(a) >= 2 and all(2 <= len(c) <= 12 and c in s for c in (c1, c2)) and c1 != c2 and all(len(b) >= 4 and c1 not in b and c2 not in b for b in (b1, b2)):
                    g = f"{s}{a}"
                    yield {**d, "text": None, "screen": s, "ctx": a, "cont": c1, "after": b1, "other": c2, "pair": g}
                    yield {**d, "text": None, "screen": s, "ctx": a, "cont": c2, "after": b2, "other": c1, "pair": g}


def main():
    path, src, out = sys.argv[1:4]
    todo = list(rows(src))
    alone(22)
    give_way(20)
    model, _ = load_model(Path(path), strict=False)
    tok = load_tokenizer(Path(path))
    tok.add_eos_token("<turn|>")
    good, n = [], {}
    for k in range(0, len(todo), 48):
        give_way(3)
        part, prompts, want = todo[k:k + 48], [], []
        for r in part:
            flip = R.random() < .5
            x, y = (r["other"], r["cont"]) if flip else (r["cont"], r["other"])
            if r["kind"] == "clash":
                text = SMOOTH.format(t=r["ctx"] + r["cont"] + r["after"])
            else:
                text = ASK.format(screen="螢幕上有：" + r["screen"].replace("/", "；") + "\n", a=r["ctx"], b=r["after"], x=x, y=y)
            prompts.append(tok.apply_chat_template([{"role": "user", "content": text}], add_generation_prompt=True, enable_thinking=False))
            want.append("2" if flip and r["kind"] == "pick" else "1")
        for r, w, t in zip(part, want, batch_generate(model, tok, prompts, max_tokens=8).texts):
            n.setdefault(r["kind"], [0, 0])[1] += 1
            if t.strip()[:1] == w:
                n[r["kind"]][0] += 1
                good.append(r)
    both = {}
    for r in good:
        both[r.get("pair")] = both.get(r.get("pair"), 0) + 1
    good = [r for r in good if r["kind"] == "clash" or both[r["pair"]] == 2]
    with open(out, "w", encoding="utf-8") as f:
        for r in good:
            f.write(json.dumps({k: v for k, v in r.items() if k != "text"}, ensure_ascii=False) + "\n")
    print("答對／格式正確", n, "留下", len(good))


main()
