"""用 mlx-lm 直接評一個模型。python evalm.py <模型> <題庫.json> <out.jsonl> [adapter 目錄]；結果可用 score.py 看。"""
import json
import sys
import time

import mlx.core as mx
from mlx_lm import load, stream_generate

from fmt import prompt

path, cases, out = sys.argv[1:4]
model, tok = load(path, adapter_path=sys.argv[4] if len(sys.argv) > 4 else None)
tok.add_eos_token("<|endoftext|>")
name = (sys.argv[4] if len(sys.argv) > 4 else path).rstrip("/").split("/")[-1]
with open(out, "w", encoding="utf-8") as f:
    for i, c in enumerate(json.load(open(cases, encoding="utf-8"))):
        for ph, scr in (("plain", ""), ("screen", c["screen"])):
            p = tok.encode(prompt(c["ctx"], scr), add_special_tokens=False)
            t, first, text = time.perf_counter(), None, ""
            for r in stream_generate(model, tok, p, max_tokens=12):
                first = first or (time.perf_counter() - t) * 1000
                text += r.text
            f.write(json.dumps({"model": name, "round": 0, "phase": ph, "i": i, "text": text.split("\n")[0].split("</")[0], "first": first,
                                "total": (time.perf_counter() - t) * 1000, "in": len(p), "mem_gb": mx.get_peak_memory() / 1e9}, ensure_ascii=False) + "\n")
