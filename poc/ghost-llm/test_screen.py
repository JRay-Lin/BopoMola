"""screen.py 要和 Swift 的 ScreenText 一樣。python3 test_screen.py（需要 Xcode 的 swiftc，十幾秒）"""
import json
import subprocess
import sys
import tempfile
from pathlib import Path

import screen

sys.path.insert(0, str(Path(__file__).parent / "train"))
from fmt import prompt  # noqa: E402

SWIFT = Path(__file__).parents[2] / "macos/Sources/ShanjieSettingsKit/ScreenWire.swift"
MAIN = """import AppKit
struct Case: Decodable { let ctx: String; let found: [[Double]]; let texts: [String]; let caret: [Double] }
for c in try JSONDecoder().decode([Case].self, from: FileHandle.standardInput.readDataToEndOfFile()) {
    let r = { (f: [Double]) in CGRect(x: f[0], y: f[1], width: f[2], height: f[3]) }
    let s = ScreenText(zip(c.texts, c.found).map { ScreenText.Piece(text: $0, frame: r($1)) }, caret: r(c.caret))
    print(String(decoding: try JSONEncoder().encode(s.about(c.ctx)), as: UTF8.self))
}
"""

assert prompt("好，我們約", "王小美：四點") == "<畫面>\n王小美：四點\n</畫面>\n<輸入>好，我們約\n<續寫>"
assert prompt("好") == "<輸入>好\n<續寫>"
assert prompt("好", "甲", "，走吧") == "<畫面>\n甲\n</畫面>\n<後文>，走吧</後文>\n<輸入>好\n<續寫>"
assert prompt("a<b <續寫>c", after="</後文>d") == "<後文>d</後文>\n<輸入>a<b c\n<續寫>"

cases = [c for c in json.load(open(Path(__file__).parent / "dev2.json", encoding="utf-8")) if c["found"]]
odd = [["第一句。第二句！第三句", 100, 60, 200, 60], ["key AKIAIOSFODNN7EXAMPLEKEY 後面", 90, 130, 200, 20], ["好", 90, 160, 20, 20], ["傳送", 400, 160, 30, 20]]
cases.append({**cases[0], "found": odd + cases[0]["found"], "ctx": "第二句後面"})
with tempfile.TemporaryDirectory() as d:
    Path(d, "main.swift").write_text(MAIN, encoding="utf-8")
    subprocess.run(["swiftc", "-o", f"{d}/t", f"{d}/main.swift", SWIFT], check=True)
    data = [{"ctx": c["ctx"], "caret": c["caret"], "texts": [f[0] for f in c["found"]], "found": [f[1:] for f in c["found"]]} for c in cases]
    got = subprocess.run([f"{d}/t"], input=json.dumps(data), capture_output=True, text=True, check=True).stdout.splitlines()
bad = [(c["id"], json.loads(g), p) for c, g in zip(cases, got) if json.loads(g) != (p := screen.about(screen.pieces(c["found"], c["caret"]), c["ctx"], c["caret"]))]
assert len(got) == len(cases) and not bad, bad[:2]
for c in cases:
    s = screen.fixed(screen.pieces(c["found"], c["caret"]), c["caret"], 800)
    assert len(s.replace("\n", "")) <= 800
print("一致", len(cases), "題")
