"""挖掉一塊之後還是完整通順的，就不是「缺字」：python need.py <模型> <build2 --dump 的 txt.json> <out.json>。輸出完整通順的那些。"""
import json
import sys
from pathlib import Path

from mlx_lm import batch_generate
from mlx_lm.utils import load_model, load_tokenizer

from share import alone, give_way

ASK = """有人打了這段話：
「{t}」
這段話有沒有漏字？
1. 沒有漏字，完整通順
2. 有漏字，中間接不起來
只回答數字："""
path, src, out = sys.argv[1:4]
todo = sorted(json.load(open(src, encoding="utf-8")), key=len)  # 長度相近的一批，少補空白
alone(26)
give_way(22)
model, _ = load_model(Path(path), strict=False)
tok = load_tokenizer(Path(path))
tok.add_eos_token("<turn|>")
whole = []
for k in range(0, len(todo), 64):
    give_way(3)
    part = todo[k:k + 64]
    ps = [tok.apply_chat_template([{"role": "user", "content": ASK.format(t=t)}], add_generation_prompt=True, enable_thinking=False) for t in part]
    whole += [t for t, x in zip(part, batch_generate(model, tok, ps, max_tokens=4).texts) if x.strip()[:1] != "2"]
    if k % 3200 == 0:
        print(k, len(todo), len(whole), flush=True)
json.dump(whole, open(out, "w", encoding="utf-8"), ensure_ascii=False)
print("完整通順", len(whole), "／", len(todo))
