"""跑題庫並存下每題的輸出。python eval2.py <模型> <題庫.json> <out.jsonl> [--adapter 目錄] [--mode old|oldlong|new] [--limit 800] [--before 160] [--after 80] [--no-after] [--only find,clash]
old：第一版的實際用法（每題挑 200 字、同一行前文 64 字、沒有後文）；oldlong：第一版吃整份固定畫面，只當參考；new：第二版。"""
import argparse
import json
import sys
import time
from pathlib import Path

import mlx.core as mx
from mlx_lm import load, stream_generate

import screen

sys.path.insert(0, str(Path(__file__).parent / "train"))
from fmt import prompt  # noqa: E402


def ask(c, o):
    """(提示, 給模型的畫面)"""
    parts = screen.pieces(c["found"], c["caret"]) if c["found"] else []
    if o.mode != "new":
        ctx = c["ctx"].split("\n")[-1][-64:]
        s = (screen.about(parts, ctx, c["caret"]) if o.mode == "old" else screen.fixed(parts, c["caret"], o.limit)) if parts else ""
        return prompt(ctx, s.replace("<", "").replace(">", "")), s
    if not parts:
        s = ""
    elif o.pick == "near":
        s = screen.fixed(parts, c["caret"], o.limit)
    else:  # 依相關度挑一次；half：句子打到一半時挑好，之後就不再換
        known = c["ctx"][:len(c["ctx"]) // 2] if o.pick == "half" else c["ctx"]
        s = screen.about(parts, known, c["caret"], o.limit).replace("<", "").replace(">", "")
    return prompt(c["ctx"][-o.before:], s, "" if o.no_after else c["after"][:o.after]), s


if __name__ == "__main__":
    a = argparse.ArgumentParser()
    a.add_argument("model"), a.add_argument("cases"), a.add_argument("out"), a.add_argument("--adapter")
    a.add_argument("--mode", default="new", choices=("old", "oldlong", "new")), a.add_argument("--only")
    a.add_argument("--limit", type=int, default=800), a.add_argument("--before", type=int, default=160), a.add_argument("--after", type=int, default=80)
    a.add_argument("--pick", default="near", choices=("near", "about", "half"))
    a.add_argument("--no-after", action="store_true")
    o = a.parse_args()
    model, tok = load(o.model, adapter_path=o.adapter)
    tok.add_eos_token("<|endoftext|>")
    cases, t = json.load(open(o.cases, encoding="utf-8")), time.time()
    with open(o.out, "w", encoding="utf-8") as f:
        for i, c in enumerate(cases):
            if o.only and c["set"] not in o.only.split(","):
                continue
            p, s = ask(c, o)
            text, why = "", None
            for r in stream_generate(model, tok, tok.encode(p, add_special_tokens=False), max_tokens=12):
                text, why = text + r.text, r.finish_reason or why
            f.write(json.dumps({"i": i, "text": text, "stop": why, "in": r.prompt_tokens, "screen": s}, ensure_ascii=False) + "\n")
    print(o.out, f"{time.time() - t:.0f}s", f"峰值 {mx.get_peak_memory() / 1e9:.1f} GB")
