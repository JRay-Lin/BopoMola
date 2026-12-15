"""動畫迷因台詞詞包建置工具（tools/build_acgmeme_pack.py）離線測試：
涵蓋 SEC-5（全 8 詞包與主詞庫去重、純離線零網路匯入與不讀快取、C0/C1/NUL/CR/bidi 控制字元拒收）、
(c) 既有詞優先規則、雙次建置逐位元組確定性，以及出貨檔案（acgmeme-add.tsv / acgmeme.json）一致性。
"""
import ast
import hashlib
import json
import os
import sys
import tempfile
import unittest

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "tools"))
import build_acgmeme_pack as bam  # noqa: E402
import build_acg_pack as bap  # noqa: E402
import build_quote_pack as bqp  # noqa: E402

FORBIDDEN_NET_MODULES = frozenset({
    "urllib", "urllib2", "urllib3", "http", "httplib", "socket",
    "requests", "aiohttp", "httpx", "ftplib", "ssl", "websockets",
})


def fake_readings(table):
    def fn(words):
        return {w: (table[w], False) for w in words if w in table}
    return fn


def fake_decode(off_map, on_map):
    def fn(pairs, profile, packs=None):
        src = on_map if packs else off_map
        return [src.get((w, " ".join(s)), w) for w, s in pairs]
    return fn


class AcgmemePackBuilderTests(unittest.TestCase):
    def test_offline_only_no_network_imports_or_cache_paths(self):
        src_path = os.path.join(ROOT, "tools", "build_acgmeme_pack.py")
        with open(src_path, encoding="utf-8") as f:
            source = f.read()
        tree = ast.parse(source, filename=src_path)
        imported = set()
        for node in ast.walk(tree):
            if isinstance(node, ast.Import):
                for alias in node.names:
                    imported.add(alias.name.split(".")[0])
            elif isinstance(node, ast.ImportFrom) and node.module:
                imported.add(node.module.split(".")[0])
        self.assertEqual(imported & FORBIDDEN_NET_MODULES, set(), f"network imports forbidden: {imported & FORBIDDEN_NET_MODULES}")
        self.assertNotIn(".cache", source)
        self.assertNotIn("https://", source)
        self.assertNotIn("http://", source)

    def test_rejects_control_nul_cr_and_bidi_characters(self):
        bad_chars = ["\x00", "\x07", "\x1b", "\x7f", "\x85", "\u2028", "\u2029", "\u202a", "\u202e", "\u2066", "\u2069"]
        for ch in bad_chars:
            with tempfile.TemporaryDirectory() as d:
                lst = os.path.join(d, "list.tsv")
                with open(lst, "w", encoding="utf-8") as f:
                    f.write(f"測試{ch}台詞\t作品\t2025\t來源\t收錄人\t\n")
                with self.assertRaises(SystemExit, msg=f"failed to reject U+{ord(ch):04X}"):
                    bam.read_list(lst)
        # Comment-line bidi/control character also rejected (Trojan Source defense-in-depth)
        with tempfile.TemporaryDirectory() as d:
            lst = os.path.join(d, "comment_bidi.tsv")
            with open(lst, "w", encoding="utf-8") as f:
                f.write("# 註解含\u202e雙向控制\n測試台詞\t作品\t2025\t來源\t收錄人\t\n")
            with self.assertRaises(SystemExit):
                bam.read_list(lst)
        # CR line ending also rejected
        with tempfile.TemporaryDirectory() as d:
            lst = os.path.join(d, "cr.tsv")
            with open(lst, "wb") as f:
                f.write("測試台詞\t作品\t2025\t來源\t收錄人\t\r\n".encode("utf-8"))
            with self.assertRaises(SystemExit):
                bam.read_list(lst)

    def test_deduplicates_against_lexicon_and_all_eight_shipped_packs(self):
        with tempfile.TemporaryDirectory() as d:
            other_packs = {fn: {f"既有詞{i}"} for i, fn in enumerate(bam.OTHER_PACK_FILES)}
            other_packs["acg-add.tsv"].add("已在動漫")
            other_packs["quotes-add.tsv"].add("已在台詞")
            other_packs["it-add.tsv"].add("已在資訊")
            other_packs["meme-add.tsv"].add("已在迷因")
            other_packs["beauty-add.tsv"].add("已在美妝")
            other_packs["medical-add.tsv"].add("已在醫學")
            other_packs["legal-add.tsv"].add("已在法律")
            other_packs["astro-add.tsv"].add("已在占星")
            lst = os.path.join(d, "manual.tsv")
            lines = [
                "已在主庫\t作品\t2025\t核對\t人\t",
                "已在動漫\t作品\t2025\t核對\t人\t",
                "已在台詞\t作品\t2025\t核對\t人\t",
                "已在資訊\t作品\t2025\t核對\t人\t",
                "已在迷因\t作品\t2025\t核對\t人\t",
                "已在美妝\t作品\t2025\t核對\t人\t",
                "已在醫學\t作品\t2025\t核對\t人\t",
                "已在法律\t作品\t2025\t核對\t人\t",
                "已在占星\t作品\t2025\t核對\t人\t",
                "全新迷因\t作品\t2025\t核對\t人\t",
            ]
            with open(lst, "w", encoding="utf-8") as f:
                f.write("\n".join(lines) + "\n")
            rd = fake_readings({"全新迷因": ["ㄑㄩㄢˊ", "ㄒㄧㄣ", "ㄇㄧˊ", "ㄧㄣ"]})
            dec = fake_decode({}, {})
            files, manifest, _ = bam.build(
                list_path=lst,
                packs_dir=d,
                decode=dec,
                readings=rd,
                have={"已在主庫"},
                other_pack_words=other_packs,
                model_shas={},
            )
            self.assertEqual(manifest["clauses"], 1)
            self.assertEqual(manifest["skipped"]["in lexicon or shipped packs"], 9)
            self.assertIn("\t全新迷因\t", files[bam.PACK_FILE])
            self.assertNotIn("已在", files[bam.PACK_FILE])

    def test_lexicon_rule_drops_c_collision_and_is_byte_deterministic(self):
        with tempfile.TemporaryDirectory() as d:
            lst = os.path.join(d, "manual.tsv")
            with open(lst, "w", encoding="utf-8") as f:
                f.write("撞既有詞\t作品\t2025\t核對\t人\t\n")
                f.write("安全台詞\t作品\t2025\t核對\t人\t\n")
            rd = fake_readings({
                "撞既有詞": ["ㄓㄨㄤˋ", "ㄐㄧˋ", "ㄧㄡˇ", "ㄘˊ"],
                "安全台詞": ["ㄢ", "ㄑㄩㄢˊ", "ㄊㄞˊ", "ㄘˊ"],
            })
            # 撞既有詞 displaces existing top-1 既有正詞 -> type (c), must drop; 安全台詞 does not displace existing -> keep.
            off_map = {
                ("撞既有詞", "ㄓㄨㄤˋ ㄐㄧˋ ㄧㄡˇ ㄘˊ"): "既有正詞",
                ("安全台詞", "ㄢ ㄑㄩㄢˊ ㄊㄞˊ ㄘˊ"): "安泉台詞",
            }
            on_map = {
                ("撞既有詞", "ㄓㄨㄤˋ ㄐㄧˋ ㄧㄡˇ ㄘˊ"): "撞既有詞",
                ("安全台詞", "ㄢ ㄑㄩㄢˊ ㄊㄞˊ ㄘˊ"): "安全台詞",
            }
            other_packs = {fn: set() for fn in bam.OTHER_PACK_FILES}
            f1, m1, _ = bam.build(lst, d, decode=fake_decode(off_map, on_map), readings=rd, have={"既有正詞"}, other_pack_words=other_packs, model_shas={})
            f2, m2, _ = bam.build(lst, d, decode=fake_decode(off_map, on_map), readings=rd, have={"既有正詞"}, other_pack_words=other_packs, model_shas={})
            self.assertEqual(m1["clauses"], 1)
            self.assertEqual(m1["dropped_by_lexicon_rule"], 1)
            self.assertNotIn("撞既有詞", f1[bam.PACK_FILE])
            self.assertIn("安全台詞", f1[bam.PACK_FILE])
            self.assertEqual(f1[bam.PACK_FILE], f2[bam.PACK_FILE])
            self.assertEqual(json.dumps(m1, ensure_ascii=False, sort_keys=True), json.dumps(m2, ensure_ascii=False, sort_keys=True))

    def test_shipped_pack_integrity_and_disjointness(self):
        add_path = os.path.join(ROOT, "data", "packs", bam.PACK_FILE)
        man_path = os.path.join(ROOT, "data", "packs", bam.MANIFEST_FILE)
        self.assertTrue(os.path.isfile(add_path), f"missing {add_path}")
        self.assertTrue(os.path.isfile(man_path), f"missing {man_path}")
        with open(add_path, "rb") as f:
            add_bytes = f.read()
        add_text = add_bytes.decode("utf-8")
        with open(man_path, encoding="utf-8") as f:
            man = json.load(f)
        add_sha = hashlib.sha256(add_bytes).hexdigest()
        self.assertEqual(add_sha, man["add_sha256"])
        self.assertEqual(man["version"], add_sha[:8])
        self.assertIn("files", man)
        self.assertEqual(
            man["files"][bam.PACK_FILE],
            {"bytes": len(add_bytes), "lines": man["rows"], "sha256": add_sha},
        )
        self.assertEqual(bqp.sha256_file(bam.LIST), man["list_sha256"])
        self.assertEqual(bqp.shipped_lm_sha(), man["decode_models_sha256"])
        for fn in bam.OTHER_PACK_FILES:
            self.assertEqual(bqp.sha256_file(os.path.join(ROOT, "data", "packs", fn)), man["dedup_packs_sha256"][fn])
        # Zero control/bidi characters & zero overlap with lexicon + all 8 shipped packs.
        rows = add_text.splitlines(keepends=True)
        bam.validate_emitted_rows(rows)
        self.assertEqual(len(rows), man["rows"])
        acgmeme_words = {r.split("\t")[1] for r in rows}
        self.assertEqual(len(acgmeme_words), man["clauses"])
        existing = set(bap.lexicon_words())
        for fn in bam.OTHER_PACK_FILES:
            existing |= bqp.file_words(os.path.join(ROOT, "data", "packs", fn))
        self.assertEqual(acgmeme_words & existing, set(), f"overlap with lexicon/packs: {acgmeme_words & existing}")
        # SEC-2: no -boost.tsv or -protect.tsv shipped for acgmeme.
        self.assertFalse(os.path.exists(os.path.join(ROOT, "data", "packs", "acgmeme-boost.tsv")))
        self.assertFalse(os.path.exists(os.path.join(ROOT, "data", "packs", "acgmeme-protect.tsv")))


if __name__ == "__main__":
    unittest.main()
