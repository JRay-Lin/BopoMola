"""python3 -m unittest test_fromlog.py（在這個資料夾）。斷詞用假的，不需要 jieba；內容全部虛構。"""
import contextlib
import fcntl
import io
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path

WORDS = "早點|回家|睡覺|今天|好累|記得|帶傘|會議|改到|四點|通知|大家"
fake = types.ModuleType("jieba")
fake.setLogLevel = fake.set_dictionary = lambda *_: None
fake.cut = lambda s, HMM=False: iter(re.findall(WORDS + "|.", s, re.S))
sys.modules["jieba"] = fake

import fmt  # noqa: E402
import fromlog  # noqa: E402

NOW = 1_800_000_000


def rec(text, left="", asks=(), screens=(), t=NOW, run="a", s=1):
    return {"v": 1, "t": t, "run": run, "s": s, "left": left, "text": text, "screens": list(screens), "asks": list(asks)}


def everything(records, ban=(set(), set())):
    p = fromlog.convert(records, ban)
    return p["train"] + p["valid"]


def by_kind(rows, kind):
    return [(r["ctx"], r["cont"]) for r in rows if r["kind"] == kind]


class Convert(unittest.TestCase):
    def test_the_answer_is_what_was_typed(self):
        asks = [{"at": 2, "scr": 0, "ghost": "喝咖啡"}, {"at": 4, "scr": 0, "ghost": "回家", "tab": True}]
        got = everything([rec("我想早點回家睡覺", "今天好累，", asks, ["會議<改到>四點"])])
        self.assertEqual(by_kind(got, "灰字沒接受"), [("今天好累，我想", "早點回家睡覺")])
        self.assertEqual(by_kind(got, "灰字接受"), [("今天好累，我想早點", "回家睡覺")])
        self.assertTrue(all(set(r) == {"kind", "ctx", "cont", "screen"} for r in got))
        self.assertEqual({r["screen"] for r in got if r["kind"] != "打字"}, {"會議改到四點"})
        self.assertLessEqual(len(got), 4)

    def test_a_text_taken_back_was_not_accepted(self):
        got = everything([rec("我想睡覺", "今天好累，", [{"at": 2, "ghost": "早點回家", "tab": True}])])
        self.assertEqual(by_kind(got, "灰字接受"), [])
        self.assertEqual(by_kind(got, "灰字沒接受"), [("今天好累，我想", "睡覺")])

    def test_only_its_own_record_tells_what_was_accepted(self):
        a = rec("我想早點", "今天好累，", [{"at": 2, "ghost": "早點回家", "tab": True}])
        got = everything([a, rec("回家睡覺", "今天好累，我想早點", t=NOW + 5)])
        self.assertEqual(by_kind(got, "灰字接受"), [])

    def test_the_screen_of_the_question_that_was_shown(self):
        asks = [{"at": 2, "scr": 0}, {"at": 3, "scr": 0}, {"at": 2, "scr": 1, "ghost": "喝咖啡"}]
        got = everything([rec("我想早點回家", "今天好累，", asks, ["會議改到四點", "通知大家"])])
        self.assertEqual([r["screen"] for r in got if r["kind"] == "灰字沒接受"], ["通知大家"])

    def test_no_cut_inside_what_the_model_wrote(self):
        got = everything([rec("我想早點回家", "今天好累，", [{"at": 2, "ghost": "早點回家", "tab": True}])])
        self.assertNotIn("今天好累，我想早點", [r["ctx"] for r in got])

    def test_the_answer_in_the_next_record(self):
        a = rec("我想", "今天好累，", [{"at": 2, "ghost": "喝咖啡"}])
        want = [("今天好累，我想", "早點回家")]
        self.assertEqual(by_kind(everything([a, rec("早點回家", "今天好累， 我想", t=NOW + 9)]), "灰字沒接受"), want)
        for b in (rec("早點回家", "今天好累，我想", t=NOW + 999), rec("早點回家", "今天好累，我想", s=2),
                  rec("早點回家", "今天好累，我要"), rec("早點回家", "我想"), rec("早點回家", "")):
            self.assertEqual(by_kind(everything([a, b]), "灰字沒接受"), [], b)

    def test_nothing_to_learn_from(self):
        self.assertEqual(everything([rec("好吧")]), [], "太短：不會問模型")
        self.assertEqual(everything([rec("早點回家", "今天们好累")]), [])
        self.assertEqual(by_kind(everything([rec("我想，早點", "今天好累，", [{"at": 2, "ghost": "喝咖啡"}])]), "灰字沒接受"), [])

    def test_the_question_sets_stay_out(self):
        r = rec("早點回家睡覺", "今天好累我想", screens=["記得帶傘通知大家喔"], asks=[{"at": 2, "scr": 0}])
        self.assertTrue(everything([r]))
        self.assertEqual(everything([r], ({"今天好累我想"}, set())), [])
        self.assertEqual(everything([r], (set(), {"記得帶傘通知大家喔"})), [])
        r["screens"] = ["記得帶傘<通知>大家喔"]
        self.assertFalse([x for x in everything([r], (set(), {"記得帶傘通知大家喔"})) if x["screen"]])
        pair = [rec("今天好累", "會議改到四點，"), rec("我想早點回家", "會議改到四點，今天好累", t=NOW + 5)]
        self.assertFalse([x for x in everything(pair, ({"好累我想早點"}, set())) if "好累我想早點" in x["ctx"] + x["cont"]])

    def test_split(self):
        records = [rec("記得帶傘通知大家", f"第{chr(0x4E00 + i)}{chr(0x5E00 + i)}次會議改到四點，", s=i, screens=[f"畫面{i}"], asks=[{"at": 2, "scr": 0}])
                   for i in range(300)]
        a, b = fromlog.convert(records), fromlog.convert(records)
        self.assertEqual(a, b)
        self.assertTrue(10 < len({r["ctx"][:3] for r in a["valid"]}) < 60)
        keys = [{(r["ctx"], r["cont"]) for r in a[k]} for k in ("train", "valid")]
        self.assertFalse(keys[0] & keys[1])
        # 最舊的過期後，其他的不換邊
        later = fromlog.convert(records[100:])
        self.assertFalse({r["ctx"][:3] for r in later["valid"]} & {r["ctx"][:3] for r in a["train"]})
        # 大家同一個畫面：訓練用過的就不拿來驗證
        for r in records:
            r["screens"] = ["同一個畫面"]
        self.assertFalse([r for r in fromlog.convert(records)["valid"] if r["screen"]])
        # 前文一樣、續文不同
        both = [rec("早點回家" if fromlog.held({"run": "a", "s": i}) else "記得帶傘", "今天好累我想", s=i, asks=[{"at": 0}]) for i in range(60)]
        got = fromlog.convert(both)
        self.assertFalse({r["ctx"] for r in got["valid"]} & {r["ctx"] for r in got["train"]})
        same = [rec("記得帶傘通知大家", "會議改到四點，", s=i) for i in range(300)]
        self.assertEqual(len(everything(same)), len({(r["ctx"], r["cont"]) for r in everything(same)}))


class Files(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory()
        self.addCleanup(t.cleanup)
        self.log, self.out = Path(t.name) / "log", Path(t.name) / "out"
        self.log.mkdir()

    def run_it(self):
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            fromlog.main(self.log, self.out, NOW)
        return printed.getvalue()

    def test_reading_and_writing(self):
        good = json.dumps(rec("記得帶傘通知大家", "會議改到四點，"), ensure_ascii=False)
        old = json.dumps(rec("早點回家睡覺", "今天好累，", t=NOW - 90 * 86400), ensure_ascii=False)
        (self.log / "2027-01-15.jsonl").write_text(f'{old}\n{{"t":1\n{good}\n{good}', encoding="utf-8")
        printed = self.run_it()
        self.assertIn("1 筆紀錄", printed)
        self.assertNotIn("帶傘", printed)
        rows = [json.loads(l) for f in ("train", "valid") for l in (self.out / f"{f}.jsonl").read_text(encoding="utf-8").splitlines()]
        self.assertTrue(rows)
        self.assertFalse([r for r in rows if "回家" in r["ctx"] + r["cont"]])
        self.assertEqual(stat.S_IMODE(self.out.stat().st_mode), 0o700)
        self.assertEqual({stat.S_IMODE(f.stat().st_mode) for f in self.out.iterdir()}, {0o600})

    def test_deleted_on_the_way(self):
        f = self.log / "2027-01-15.jsonl"
        f.write_text(json.dumps(rec("記得帶傘通知大家", "會議改到四點，")) + "\n", encoding="utf-8")
        real = fromlog.convert
        self.addCleanup(setattr, fromlog, "convert", real)
        fromlog.convert = lambda *a: (f.unlink(), real(*a))[1]
        with self.assertRaises(SystemExit):
            self.run_it()
        self.assertFalse((self.out / "train.jsonl").exists())

    def test_deleted_while_writing(self):
        f = self.log / "2027-01-15.jsonl"
        f.write_text(json.dumps(rec("記得帶傘通知大家", "會議改到四點，")) + "\n", encoding="utf-8")
        real, calls = fromlog.intact, []

        def second(sources):
            calls.append(1)
            if len(calls) == 2:
                f.unlink()
            real(sources)

        self.addCleanup(setattr, fromlog, "intact", real)
        fromlog.intact = second
        with self.assertRaises(SystemExit):
            self.run_it()
        self.assertEqual(list(self.out.iterdir()), [])

    def test_deleted_and_written_again(self):
        f = self.log / "2027-01-15.jsonl"
        line = json.dumps(rec("記得帶傘通知大家", "會議改到四點，")) + "\n"
        f.write_text(line, encoding="utf-8")
        real = fromlog.convert
        self.addCleanup(setattr, fromlog, "convert", real)
        fromlog.convert = lambda *a: (f.unlink(), f.write_text(line * 2, encoding="utf-8"), real(*a))[2]
        with self.assertRaises(SystemExit):
            self.run_it()
        self.assertEqual(list(self.out.iterdir()), [])

    def test_an_empty_day_does_not_stop_it(self):
        (self.log / "2027-01-14.jsonl").touch()
        (self.log / "2027-01-15.jsonl").write_text(json.dumps(rec("記得帶傘通知大家", "會議改到四點，")) + "\n", encoding="utf-8")
        self.assertIn("1 筆紀錄", self.run_it())

    def test_one_at_a_time_and_never_half(self):
        (self.log / "2027-01-15.jsonl").write_text(json.dumps(rec("記得帶傘通知大家", "會議改到四點，")) + "\n", encoding="utf-8")
        self.run_it()
        before = {f.name: f.read_bytes() for f in self.out.iterdir()}
        fd = os.open(self.out, os.O_RDONLY)
        fcntl.flock(fd, fcntl.LOCK_EX)
        with self.assertRaises(SystemExit):
            self.run_it()
        os.close(fd)
        self.assertEqual({f.name: f.read_bytes() for f in self.out.iterdir()}, before)
        for bad, other in (("valid.jsonl", "train.jsonl"), ("train.jsonl", "valid.jsonl")):
            (self.out / bad).unlink(missing_ok=True)
            (self.out / bad).mkdir()  # 換不上去也刪不掉
            (self.out / other).touch()
            with self.assertRaises(OSError):
                self.run_it()
            self.assertFalse((self.out / other).exists())
            (self.out / bad).rmdir()

    def test_wrong_lines_are_skipped(self):
        good = rec("記得帶傘通知大家", "會議改到四點，")
        bad = [None, [], 1, {"v": 1}, {**good, "text": None}, {**good, "asks": [{"at": 99}]}, {**good, "asks": [{"at": 0, "scr": 3}]}, {**good, "asks": [None]}]
        (self.log / "2027-01-15.jsonl").write_text("".join(json.dumps(r) + "\n" for r in [*bad, good]), encoding="utf-8")
        self.assertIn("1 筆紀錄", self.run_it())


class Prompt(unittest.TestCase):
    def test_the_same_prompt_as_the_input_method(self):
        """GhostWire.swift 去掉畫面的角括號後，組出的字和 fmt.py 相同（那邊由 EmbeddedCompleterTests 對照）。"""
        r = everything([rec("早點回家睡覺", "今天好累我想", [{"at": 2, "scr": 0, "ghost": "喝"}], ["<會議>改到四點"])])
        r = next(x for x in r if x["screen"])
        self.assertEqual(fmt.prompt(r["ctx"], r["screen"]), "<畫面>\n會議改到四點\n</畫面>\n<輸入>今天好累我想早點\n<續寫>")


if __name__ == "__main__":
    unittest.main()
