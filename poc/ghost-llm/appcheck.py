"""用建好的輸入法本身（沙盒、已簽章、XPC）跑題庫：python3 appcheck.py <善解（開發版）.app> <題庫.json> <out.jsonl> [--gap 毫秒] [--typing]
--gap：每題前停一下，模擬打字停頓。--typing：先把前文的最後三個字逐字送出，再量完整的那一題（前綴快取有得重用）。結果用 score.py 看。"""
import argparse
import json
import os
import statistics as st
import subprocess
import sys
import time

a = argparse.ArgumentParser()
a.add_argument("app")
a.add_argument("cases")
a.add_argument("out")
a.add_argument("--gap", type=float, default=0)
a.add_argument("--typing", action="store_true")
o = a.parse_args()
p = subprocess.Popen([os.path.join(o.app, "Contents/MacOS/shanjie"), "--ghost-check"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(o.out + ".log", "w"), text=True)


def line():
    return p.stdout.readline() or sys.exit(f"輸入法結束了，代碼 {p.wait()}，見 {o.out}.log")


print("啟動", line().strip(), "load", os.getloadavg()[0])


def ask(ctx, screen):
    time.sleep(o.gap / 1000)
    p.stdin.write(json.dumps({"ctx": ctx, "screen": screen}, ensure_ascii=False) + "\n")
    p.stdin.flush()
    return json.loads(line())


rows = []
for i, c in enumerate(json.load(open(o.cases, encoding="utf-8"))):
    for ph, scr in (("plain", ""), ("screen", c["screen"])):
        if o.typing:
            for k in (3, 2, 1):
                if len(c["ctx"]) > k:
                    ask(c["ctx"][:-k], scr)
        r = ask(c["ctx"], scr)
        rows.append({"model": "app", "round": 0, "phase": ph, "i": i, "text": r["text"] or "", "clean": r["clean"], "none": r["text"] is None, "total": r["ms"]})
p.stdin.close()
print("結束", line().strip(), "load", os.getloadavg()[0])
with open(o.out, "w", encoding="utf-8") as f:
    f.writelines(json.dumps(r, ensure_ascii=False) + "\n" for r in rows)
for ph in ("plain", "screen"):
    v = sorted(r["total"] for r in rows if r["phase"] == ph)
    print(ph, f"中位數 {st.median(v):.0f} p95 {v[int(len(v) * .95)]:.0f} 最慢 {v[-1]:.0f} ms，沒有回答 {sum(r['none'] for r in rows if r['phase'] == ph)}/{len(v)}")
