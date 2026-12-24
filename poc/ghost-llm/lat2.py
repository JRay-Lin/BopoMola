"""用輸入法的 Swift 引擎量延遲。python3 lat2.py <模型目錄> <files.tsv> <題庫.txt> [畫面字數,…] [每格次數]
新畫面：快取清空後問；下一字：同畫面、同後文，前文逐字加長。"""
import json
import os
import random
import re
import statistics as st
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).parent
ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE / "train"))
from fmt import prompt  # noqa: E402


def prompts(bank, sizes, n, seed=5):
    text = Path(bank).read_text(encoding="utf-8")
    lines = [x for l in text.splitlines() if "|" in l and not l.startswith("#") for x in re.split("[|/]", l) if 8 <= len(x) <= 40 and "," not in x]
    drafts = [l.split("|") for l in text.split("## after")[1].split("##")[0].splitlines() if l.count("|") == 2 and "⏎" not in l]
    drafts = [(a, c) for a, _, c in drafts if len(a) >= 9]
    rnd, out = random.Random(seed), []
    for i in range(n):
        order = sizes[:]
        rnd.shuffle(order)  # 各長度交錯，負載變動不會只落在某一格
        for size in order:
            screen = ""
            while len(screen) < size:
                screen += rnd.choice(lines) + "\n"
            screen = screen[:size].rstrip("\n")
            ctx, after = rnd.choice(drafts)
            for k in (3, 2, 1, 0):
                p = prompt(ctx[:len(ctx) - k], screen, after)
                out.append({"size": size, "phase": "new" if k == 3 else "next", "fresh": k == 3, "prompt": p})
    return out


def run(model, files, rows):
    b = ROOT / "macos/GhostModel/.build/release/GhostBench"
    r = subprocess.run([b, model, files, ROOT / "build/mlx.metallib"], input="\n".join(json.dumps(x, ensure_ascii=False) for x in rows),
                       capture_output=True, text=True, check=True)
    print(r.stderr.strip())
    return [json.loads(l) for l in r.stdout.splitlines()]


def p95(v):
    v = sorted(v)
    return v[min(len(v) - 1, int(len(v) * .95))]


if __name__ == "__main__":
    sizes = [int(x) for x in (sys.argv[4] if len(sys.argv) > 4 else "0,200,400,600,800,1000").split(",")]
    n = int(sys.argv[5]) if len(sys.argv) > 5 else 12
    print("load", os.getloadavg()[0])
    out = run(sys.argv[1], sys.argv[2], prompts(sys.argv[3], sizes, n))
    for size in sizes:
        new, nxt = ([r["ms"] for r in out if r["size"] == size and r["phase"] == p] for p in ("new", "next"))
        print(f"畫面 {size:5} 字｜新畫面 {st.median(new):4.0f}／{p95(new):4.0f} ms（{len(new)} 次）｜下一字 {st.median(nxt):4.0f}／{p95(nxt):4.0f} ms（{len(nxt)} 次）")
    print("load", os.getloadavg()[0], "記憶體", max(r["footprintMB"] for r in out), "MB")
