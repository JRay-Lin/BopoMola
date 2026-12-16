"""predict3.py 的單元檢查（規格 docs/spec/prediction.md §2.5 第 3 項）。手造的小詞庫與替身模型。
用法：python3 reference/proto/test_predict3.py"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import predict3 as P3  # noqa: E402
from test_predict import IDX, StubLM, U  # noqa: E402  第一片的小詞庫（奶 -2.0、哪 -1.5、你 -1.0、那 -1.2、奶茶 -3.0、拿鐵 -3.5…）


def tiers_for(keys, succ):
    lm = StubLM(succ)                      # 分數 = lp
    s = frozenset(succ)                    # 不經過 succ_words：它以 id(lm) 快取，替身被回收後 id 可能重用
    cands = P3.reference(IDX, U(keys), "P")
    sc = P3.scores(cands, lm, 0.5, "<s>")
    return P3.order_s(cands, sc, s), cands, sc


class Order(unittest.TestCase):
    def test_tiers(self):
        tiers, _, _ = tiers_for("ㄋ", ["奶茶", "拿鐵"])
        self.assertEqual([e[0] for e, _ in tiers[0]], ["奶茶", "拿鐵"])          # 後繼詞一層，依分數（-3.0 在 -3.5 前）
        self.assertEqual([e[0] for e, _ in tiers[1]], ["你", "那", "哪", "奶"])   # 其餘依分數

    def test_second_tier_rank_adds_first_tier(self):
        tiers, cands, sc = tiers_for("ㄋ", ["奶茶", "拿鐵"])
        self.assertEqual(P3.rank_s(tiers, "拿鐵"), 2)
        self.assertEqual(P3.rank_s(tiers, "你"), 3)     # 第二層第 1 個：前面有第一層的 2 個
        self.assertEqual(P3.rank_s(tiers, "奶"), 6)
        self.assertEqual(P3.rank_c(cands, sc, "奶茶"), 5)   # c 組依分數：你 那 哪 奶 奶茶

    def test_no_successor_equals_c(self):
        tiers, cands, sc = tiers_for("ㄋ", ["吧"])     # 吧 不和 ㄋ 相容
        self.assertEqual(tiers[0], [])
        for w in ("你", "那", "哪", "奶", "奶茶", "拿鐵"):
            self.assertEqual(P3.rank_s(tiers, w), P3.rank_c(cands, sc, w), w)


class Refill(unittest.TestCase):
    def test_excluded_reading_is_skipped_before_the_dedupe(self):
        """docs/spec/prediction.md §2.6：idx.excl 的（讀音, 詞）不進候選，同一個詞的其他讀音照常補上；compatible_entries（數字判讀的 lp_z）不過濾。"""
        from test_predict import mklex
        import predict as P
        lex = mklex([("ㄋㄚˋ", "那", -1.2), ("ㄋㄚˇ", "那", -1.1), ("ㄋㄧˇ", "你", -1.0)])
        lex.pred_excl = {("ㄋㄚˇ", "那")}
        idx = P.Index(lex)
        ref = {e[0]: e[3] for e in P3.reference(idx, U("ㄋ"), "P")}
        allc = {e[0]: e[3] for e in P3.compatible_entries(idx, U("ㄋ"), "P")}
        self.assertEqual(ref["那"], "ㄋㄚˋ")     # 分數較高的 ㄋㄚˇ 被排除，去重後留下 ㄋㄚˋ
        self.assertEqual(allc["那"], "ㄋㄚˇ")
        self.assertEqual(ref["你"], allc["你"])


if __name__ == "__main__":
    unittest.main()
