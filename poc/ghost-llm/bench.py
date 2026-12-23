"""依序量每個模型兩輪；模型之間絕不同時載入。用法見 README.md。"""
import argparse
import json
import os
import re
import statistics as st
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).parent
LMS = Path.home() / ".lmstudio/bin/lms"
MODELS = ["apple", "google/gemma-4-e4b", "google/gemma-4-e2b", "qwen3.5-2b-mlx", "qwen3.5-0.8b-mlx"]
UNIT = {"B": 1 / 2**20, "K": 1 / 1024, "M": 1, "G": 1024}


def footprint(kind):
    """相關行程的記憶體總和（MB）。top 的 MEM 欄是 phys_footprint，含 Metal 緩衝區。"""
    ps = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    want = re.compile(r"TGOnDeviceInference|modelmanagerd|ModelCatalog" if kind == "apple" else r"LM Studio|\.lmstudio")
    pids = {l.split()[0] for l in ps.splitlines() if want.search(l) and "bench.py" not in l}
    top = subprocess.run(["top", "-l", "1", "-stats", "pid,mem"], capture_output=True, text=True).stdout
    total = 0
    for m in re.finditer(r"^(\d+)\s+(\d+)([BKMG])", top, re.M):
        if m[1] in pids:
            total += int(m[2]) * UNIT[m[3]]
    return round(total)


def wired():
    vm = subprocess.run(["vm_stat"], capture_output=True, text=True).stdout
    page = int(re.search(r"page size of (\d+)", vm)[1])
    return round(int(re.search(r"wired down:\s+(\d+)", vm)[1]) * page / 2**20)


def lms(*a):
    subprocess.run([LMS, *a], check=True, capture_output=True)


def run(model, start, count, out, cases):
    kind = "apple" if model == "apple" else "lmstudio"
    before, wired_before, load_ms = footprint(kind), wired(), None
    try:
        if kind == "lmstudio":
            t = time.monotonic()
            lms("load", model, "--identifier", "bench", "-c", "4096", "--gpu", "max", "--parallel", "1", "-y")
            load_ms = (time.monotonic() - t) * 1000
        p = subprocess.run([HERE / "build/bench", kind, "bench", cases, str(start), str(count),
                            "default" if "qwen" in model else "off"],
                           capture_output=True, text=True, check=True)
        meta = {"phase": "meta", "load_ms": load_ms, "mem_before": before, "mem_after": footprint(kind),
                "wired_before": wired_before, "wired_after": wired(), "loadavg": os.getloadavg()[0]}
    finally:
        if kind == "lmstudio":
            subprocess.run([LMS, "unload", "bench"], capture_output=True)
    for line in [*p.stdout.splitlines(), json.dumps(meta)]:
        out.write(json.dumps({"model": model, "round": start, **json.loads(line)}, ensure_ascii=False) + "\n")
    out.flush()
    print(f"{model} 起點 {start} 完成，load {meta['loadavg']:.1f}", file=sys.stderr)


def mid(v, q=0.5):
    v = sorted(x for x in v if x is not None)
    if not v:
        return "–"
    return f"{st.median(v) if q == 0.5 else v[min(len(v) - 1, int(len(v) * q))]:.0f}"


def summary(path):
    rows = [json.loads(l) for l in open(path, encoding="utf-8")]
    for m in dict.fromkeys(r["model"] for r in rows):
        mine = [r for r in rows if r["model"] == m]
        rounds = sorted({r["round"] for r in mine})
        print(f"\n== {m}")
        for ph in ("plain", "screen"):
            x = [r for r in mine if r["phase"] == ph]
            per = " / ".join(mid([r["total"] for r in x if r["round"] == k]) for k in rounds)
            avg = lambda k: f"{st.mean(r[k] for r in x):.1f}" if x and all(r.get(k) is not None for r in x) else "–"
            print(f"{ph:7} n={len(x)} 首字 {mid([r.get('first') for r in x])}/{mid([r.get('first') for r in x], .95)}"
                  f" 完整 {mid([r['total'] for r in x])}/{mid([r['total'] for r in x], .95)}（各輪 {per}）"
                  f" 字數 {avg('chars')} 輸入tok {avg('in')} 快取 {avg('cached')} 輸出tok {avg('out')} 思考tok {avg('think')}"
                  f" 伺服器首字 {mid([r.get('serverFirst') for r in x])}")
        for r in mine:
            if r["phase"] in ("cold", "meta", "http", "info", "error"):
                print("  ", {k: (round(v, 1) if isinstance(v, float) else v) for k, v in r.items() if k not in ("model", "stats")})


def main():
    a = argparse.ArgumentParser()
    a.add_argument("--models", nargs="+", default=MODELS)
    a.add_argument("--rounds", nargs="+", type=int, default=[0, 1])
    a.add_argument("--count", type=int, default=20)
    a.add_argument("--max-load", type=float, default=3)
    a.add_argument("--out", type=Path, default=HERE / "results/run.jsonl")
    a.add_argument("--cases", type=Path, default=HERE / "cases.json")
    a.add_argument("--summary", type=Path)
    o = a.parse_args()
    if o.summary:
        return summary(o.summary)
    if (load := os.getloadavg()[0]) > o.max_load:
        sys.exit(f"load {load:.1f} 高於 {o.max_load}，機器不夠閒，未開跑")
    if json.loads(subprocess.run([LMS, "ps", "--json"], capture_output=True, text=True, check=True).stdout):
        sys.exit("LM Studio 還有別的模型載入著，未開跑")
    o.out.parent.mkdir(exist_ok=True)
    with open(o.out, "w", encoding="utf-8") as f:
        for r in o.rounds:
            # 第二輪倒過來跑，抵銷發熱與先後順序的影響
            for m in o.models if r % 2 == 0 else o.models[::-1]:
                run(m, r * 20, o.count, f, o.cases)
    summary(o.out)


main()
