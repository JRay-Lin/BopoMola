"""盲評：插入後的整句通不通順。python judge.py <Gemma 目錄> <題庫.json> <out.json> <a.jsonl> <b.jsonl>…；不告訴它是哪個模型，順序打亂。"""
import json
import random
import sys
from pathlib import Path

from mlx_lm import batch_generate
from mlx_lm.utils import load_model, load_tokenizer

from score2 import shown

sys.path.insert(0, str(Path(__file__).parent / "train"))
from share import alone, give_way  # noqa: E402

ASK = """有人正在打字，游標停在〔〕的位置，輸入法建議補上〔〕裡的字：
「{a}〔{t}〕{b}」
補上之後，整段話讀起來通順、合理，而且沒有重複或矛盾嗎？{note}
1. 是
2. 否
只回答數字："""
path, cases, out, *files = sys.argv[1:]
cases = json.load(open(cases, encoding="utf-8"))
todo = []
for f in files:
    for l in open(f, encoding="utf-8"):
        r = json.loads(l)
        c = cases[r["i"]]
        if c["set"] in ("local", "after", "both", "clash"):
            todo.append((Path(f).stem, r["i"], shown(c, r)))
random.Random(4).shuffle(todo)
asked = sorted({(i, t) for _, i, t in todo if t}, key=lambda x: random.Random(str(x)).random())
alone(30)
give_way(25)
model, _ = load_model(Path(path), strict=False)
tok = load_tokenizer(Path(path))
tok.add_eos_token("<turn|>")
said = {}
for k in range(0, len(asked), 32):
    give_way(2)
    part = asked[k:k + 32]
    ps = [tok.apply_chat_template([{"role": "user", "content": ASK.format(a=cases[i]["ctx"], b=cases[i]["after"], t=t, note="" if cases[i]["after"] else "（後面還可以繼續寫，沒寫完沒關係。）")}],
                                  add_generation_prompt=True, enable_thinking=False) for i, t in part]
    for q, x in zip(part, batch_generate(model, tok, ps, max_tokens=6).texts):
        said[q] = x.strip()[:1] == "1"
json.dump([[f, i, t, bool(t) and said[i, t]] for f, i, t in todo], open(out, "w", encoding="utf-8"), ensure_ascii=False)
n = {}
for f, i, t in todo:
    v = n.setdefault((f"{cases[i]['set']}｜{cases[i]['variant']}", f), [0, 0])
    v[0] += bool(t) and said[i, t]
    v[1] += 1
for k in sorted(n):
    print(*k, f"{n[k][0]}/{n[k][1]}＝{100 * n[k][0] / n[k][1]:.0f}%", sep="\t")
