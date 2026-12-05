"""Tests for `tools/build_meme_pack.py --pack medical|legal` (docs/spec/lexicon-and-packs.md §10, §11) and the fixed "other packs" groups every pack dedupes against (§4.5).
Run: python3 -m unittest tools/test_build_medical_pack.py   (from the repo root). No network, no evaluation CLI, no real corpus: candidates, counts and lexicon layers are small
fixtures, the decoder, the reading tool and the reading tables are fakes."""
import json
import os
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_meme_pack as T  # noqa: E402
import test_build_beauty_pack as BT  # noqa: E402
import test_build_meme_pack as M  # noqa: E402

B, IT = T.B, T.IT
put, get = M.put, M.get
REAL_PACK_WORDS = T.pack_words          # captured before any test patches it


def pack_dir(d, **packs):
    os.makedirs(d, exist_ok=True)
    for name, words in packs.items():
        put(os.path.join(d, name + "-add.tsv"), "".join(f"a\t{w}\t-1\t{name}\n" for w in words))


class OtherPacks(unittest.TestCase):
    """§3.1 / §4.5: the group each pack dedupes against is fixed in the tool, not read from `data/packs/*-add.tsv`."""

    def test_the_groups_per_pack(self):
        with tempfile.TemporaryDirectory() as d:
            pack_dir(d, acg=["動"], quotes=["台"], it=["資"], meme=["迷"], beauty=["妝"], medical=["醫"], legal=["法"])
            self.assertEqual(REAL_PACK_WORDS(d, "meme"), {"動", "台", "資", "妝"})
            self.assertEqual(REAL_PACK_WORDS(d, "beauty"), {"動", "台", "資", "迷"})
            self.assertEqual(REAL_PACK_WORDS(d, "medical"), {"動", "台", "資", "迷", "妝"})
            self.assertEqual(REAL_PACK_WORDS(d, "legal"), {"動", "台", "資", "迷", "妝", "醫"})

    def test_medical_output_does_not_depend_on_legal_add_tsv_and_a_missing_group_member_stops_the_domain_packs(self):
        with tempfile.TemporaryDirectory() as d:
            pack_dir(d, acg=["動"], quotes=["台"], it=["資"], meme=["迷"], beauty=["妝"])
            without = REAL_PACK_WORDS(d, "medical")
            pack_dir(d, legal=["法"])
            self.assertEqual(REAL_PACK_WORDS(d, "medical"), without)
            with self.assertRaises(SystemExit) as e:
                REAL_PACK_WORDS(d, "legal")                       # medical-add.tsv is not there
            self.assertIn("medical-add.tsv", str(e.exception))
            self.assertEqual(REAL_PACK_WORDS(d, "beauty"), {"動", "台", "資", "迷"})      # the older packs still skip a missing member


class ByteIdentical(unittest.TestCase):
    """The three outputs of `--pack meme` and `--pack beauty` do not change when medical-add.tsv and legal-add.tsv sit in data/packs (they hold words the candidates have)."""

    def run_twice(self, pipeline):
        d = pipeline.tmp.name
        pipeline.packs = os.path.join(d, "packs")
        pack_dir(pipeline.packs, acg=["動漫詞"], quotes=["台詞詞"])
        with mock.patch.object(T, "pack_words", lambda tag=T.TAG: REAL_PACK_WORDS(pipeline.packs, tag)):
            outs = []
            for extra in (False, True):
                if extra:
                    pack_dir(pipeline.packs, medical=["同音少", "只聊天對", "有人氣", "我就爛"], legal=["同音多", "已打對", "甘我屁事"])
                pipeline.out = os.path.join(d, f"out{extra}")
                out = pipeline.build_once()
                outs.append({n: get(os.path.join(out, n)) for n in sorted(os.listdir(out))})
        self.assertEqual(outs[0], outs[1])
        self.assertEqual(len(outs[0]), 3)

    def test_meme(self):
        class P(M.Pipeline):
            def build_once(self):
                self.stage1()
                self.stage2()
                self.final()
                return self.out
            runTest = lambda self: None
        p = P()
        p.setUp()
        self.addCleanup(p.doCleanups)
        self.run_twice(p)

    def test_beauty(self):
        class P(BT.BeautyPipeline):
            def build_once(self):
                self.stages()
                return self.out
            runTest = lambda self: None
        p = P()
        p.setUp()
        self.addCleanup(p.doCleanups)
        self.run_twice(p)


if __name__ == "__main__":
    unittest.main()
