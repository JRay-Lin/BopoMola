"""試用訓練好的灰字模型（要先在 LM Studio 載入）。
python3 try.py "前文" ["畫面文字"]；不帶參數就用 final.json 測 LM Studio 端的品質與速度。"""
import http.client
import json
import sys
import time

sys.path.insert(0, __file__.rsplit("/", 1)[0] + "/train" if "/" in __file__ else "train")
from fmt import prompt

conn = http.client.HTTPConnection("127.0.0.1", 1234)


def ask(ctx, screen="", model="ghost"):
    body = {"model": model, "prompt": prompt(ctx, screen), "temperature": 0, "max_tokens": 12, "stop": ["\n", "</"]}
    t = time.perf_counter()
    conn.request("POST", "/v1/completions", json.dumps(body), {"Content-Type": "application/json"})
    r = json.load(conn.getresponse())
    if "choices" not in r:
        sys.exit(str(r))
    return r["choices"][0]["text"], (time.perf_counter() - t) * 1000


if __name__ == "__main__":
    if len(sys.argv) > 1:
        print("{}　（{:.0f} ms）".format(*ask(*sys.argv[1:3])))
    else:
        ask("暖機")
        for i, c in enumerate(json.load(open("final.json", encoding="utf-8"))):
            for ph, s in (("plain", ""), ("screen", c["screen"])):
                x, ms = ask(c["ctx"], s)
                print(json.dumps({"model": "LM Studio", "round": 0, "phase": ph, "i": i, "text": x, "total": ms}, ensure_ascii=False))
