"""4-bit 壓縮後再微調各組的縮放值，讓輸出貼近壓縮前（mlx-lm 的 DWQ），大小與速度不變。
python dwq.py <合併後的模型> <4-bit 模型> <資料目錄> <輸出> [筆數] [學習率]"""
import json
import random
import sys

import mlx.optimizers as optim
from mlx_lm import load
from mlx_lm.quant.dwq import dwq_quantize
from mlx_lm.utils import save

from fmt import prompt
from share import alone, give_way

full, small, data, out = sys.argv[1:5]
n, lr = int(sys.argv[5]) if len(sys.argv) > 5 else 4096, float(sys.argv[6]) if len(sys.argv) > 6 else 1e-6
alone(40)
give_way(25)
teacher, tok = load(full)
student, tok, config = load(small, return_config=True)
eos = tok.convert_tokens_to_ids("<|endoftext|>")
rows = [json.loads(l) for l in open(f"{data}/train.jsonl", encoding="utf-8")]
random.Random(9).shuffle(rows)


def item(r):
    p = tok.encode(prompt(r["ctx"], r["screen"], r["after"]), add_special_tokens=False)
    tail = len(tok.encode(prompt(r["ctx"]), add_special_tokens=False))
    ids = p + tok.encode(r["cont"], add_special_tokens=False) + [eos]
    return ids, max(1, len(p) - tail)  # 只比前文與續寫那一段


items = [item(r) for r in rows[:n + 32]]
dwq_quantize(student, lambda batch, idx, split: teacher(batch), optim.Adam(learning_rate=lr, bias_correction=True), items[:n], items[n:],
             batch_size=4, max_seq_length=1100, seed=1, gradient_checkpoint=True)
save(out, full, student, tok, config)
