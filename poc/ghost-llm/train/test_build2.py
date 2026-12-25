"""python test_build2.py [組好的資料目錄 題庫.json …]：切法的規則；給了資料目錄就再檢查整份資料。"""
import json
import sys

import build2
from build2 import AFTER, BEFORE, MOST, gaps, window

seen = set()
for i in range(60):
    text = f"明天的會議改到下午{i}點，請大家準時參加。\n結束以後我們一起去吃火鍋，我來訂位。\n有問題再跟我說"
    assert gaps(text, 9) == gaps(text, 9)
    for kind, ctx, cont, after in gaps(text, 9):
        seen.add(kind)
        if kind == "句中":
            assert ctx + cont + after == text, (ctx, cont, after)
        assert cont
        assert "\n" not in cont and text.startswith(ctx + cont)
        if kind == "行尾":
            assert after == "" or after[0] == "\n"
assert seen == {"句中", "行尾"}
lines = [f"第{i}行的內容" for i in range(200)]
for goal in (50, 400, 1000):
    w = window(lines, "第77行", goal)
    assert "第77行的內容" in w and len("\n".join(w)) <= MOST + 40
pool = build2.Pool([["甲乙丙丁", "戊己庚辛"], ["有答案三點在這"]])
for _ in range(50):
    s = pool.grow(["王小美：四點見"], 300, "三點")
    assert "王小美：四點見" in s and "三點" not in s and len(s) <= 300
print("切法 OK", sorted(seen))

if len(sys.argv) > 1:
    ban = set()
    for f in sys.argv[2:]:
        for c in json.load(open(f, encoding="utf-8")):
            for t in [*c["ctx"].split("\n"), *c.get("after", "").split("\n"), *(x[0] for x in c.get("found", []))]:
                ban.update(t[i:i + 8] for i in range(len(t) - 7))
    groups = {}
    for part in ("train", "valid"):
        for l in open(f"{sys.argv[1]}/{part}.jsonl", encoding="utf-8"):
            r = json.loads(l)
            groups.setdefault(part, set()).add(r["group"])
            assert len(r["ctx"]) <= BEFORE and len(r["after"]) <= AFTER and len(r["screen"]) <= MOST + 60 and "\n" not in r["cont"], r
            assert not ({"<", ">"} & set(r["screen"])), r
            if r["kind"].startswith("衝突") or r["kind"] == "衝突":
                assert any(r["cont"][i:i + 2] in r["ctx"] + "｜" + r["after"] for i in range(len(r["cont"]) - 1)), r
            if r["kind"] in ("長填空", "二選一", "換事實"):
                assert r["cont"] in r["screen"] and r["cont"] not in r["ctx"], r
            for t in (r["ctx"] + r["cont"], r["after"], r["screen"]):
                assert not any(x[i:i + 8] in ban for x in t.split("\n") for i in range(len(x) - 7)), ("和題庫重疊", r)
    assert not groups["train"] & groups["valid"]
    print("資料 OK", {k: len(v) for k, v in groups.items()})
