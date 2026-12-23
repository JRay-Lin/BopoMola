"""長、短提示詞的延遲對照（模擬 finetune 後拿掉說明與範例）。逐題交錯，只看速度。"""
import json
import re
import statistics as st
import subprocess
import time
import urllib.request
from pathlib import Path

HERE = Path(__file__).parent
LMS = Path.home() / ".lmstudio/bin/lms"
src = (HERE / "main.swift").read_text(encoding="utf-8")
LONG = "".join(re.findall(r'"([^"]*)"', src.split("let instructions = ")[1].split("let cap")[0])).replace("\\n", "\n")
SHORT = "續寫"
cases = json.load(open(HERE / "quality.json", encoding="utf-8"))[:40]


def ask(system, user):
    body = {"model": "bench", "system_prompt": system, "input": user, "temperature": 0, "max_output_tokens": 12, "store": False}
    q = urllib.request.Request("http://127.0.0.1:1234/api/v1/chat", json.dumps(body).encode(), {"Content-Type": "application/json"})
    t = time.monotonic()
    s = json.load(urllib.request.urlopen(q))["stats"]
    return (time.monotonic() - t) * 1000, s["time_to_first_token_seconds"] * 1000, s["input_tokens"], s["total_output_tokens"]


for m in ("qwen3.5-2b-mlx", "qwen3.5-0.8b-mlx"):
    subprocess.run([LMS, "load", m, "--identifier", "bench", "-c", "4096", "--gpu", "max", "--parallel", "1", "-y"], check=True, capture_output=True)
    try:
        ask(LONG, "暖機"), ask(SHORT, "暖機")
        got = {}
        for c in cases:
            for name, sysp in (("長", LONG), ("短", SHORT)):
                for scr in (False, True):
                    u = (f"<畫面>\n{c['screen']}\n</畫面>\n" if scr else "") + f"原文：{c['ctx']}\n接下來的字："
                    got.setdefault((scr, name), []).append(ask(sysp, u))
        for (scr, name), v in sorted(got.items()):
            med = [st.median(x) for x in zip(*v)]
            print(f"{m} {'加畫面' if scr else '只有前文'} {name}提示詞：完整 {med[0]:.0f}ms 首字 {med[1]:.0f}ms 輸入 {med[2]:.0f} tok 輸出 {med[3]:.0f} tok")
    finally:
        subprocess.run([LMS, "unload", "bench"], capture_output=True)
