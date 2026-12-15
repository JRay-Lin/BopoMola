"""Offline unit tests for `tools/build_setup_font.py` using synthetic SFNT fixtures."""

from __future__ import annotations

import hashlib
import os
import pathlib
import struct
import sys
import tempfile
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import build_setup_font as bsf  # noqa: E402

SAMPLE_COPYRIGHT = "Copyright 2012 Example Font Authors. All Rights Reserved."
SAMPLE_OFL = (
    f"{SAMPLE_COPYRIGHT}\n\n"
    "This Font Software is licensed under the SIL Open Font License, Version 1.1.\n"
    "-----------------------------------------------------------\n"
    "SIL OPEN FONT LICENSE Version 1.1 - 26 February 2007\n"
    "-----------------------------------------------------------\n"
)


def make_head_table(*, mac_style: int = 0) -> bytes:
    buf = bytearray(54)
    struct.pack_into(">II", buf, 0, 0x00010000, 0x00010000)  # version, fontRevision
    struct.pack_into(">I", buf, 12, 0x5F0F3CF5)  # magicNumber
    struct.pack_into(">HH", buf, 16, 0x000B, 1000)  # flags, unitsPerEm
    struct.pack_into(">H", buf, 44, mac_style)
    return bytes(buf)


def make_os2_table(*, weight: int = 400, fs_selection: int = 0x0040, cpr1: int = 0) -> bytes:
    buf = bytearray(86)
    struct.pack_into(">H", buf, 0, 4)  # version 4
    struct.pack_into(">H", buf, 4, weight)  # usWeightClass
    struct.pack_into(">H", buf, 62, fs_selection)
    struct.pack_into(">I", buf, 78, cpr1)
    return bytes(buf)


def make_maxp_table(num_glyphs: int) -> bytes:
    return struct.pack(">IH", 0x00010000, num_glyphs)


def make_cmap_format4(codepoints: tuple[int, ...]) -> bytes:
    """Builds a minimal Format 4 cmap subtable mapping each codepoint to GID 1..=N."""
    sorted_cps = sorted(set(codepoints))
    # One segment per contiguous codepoint run + terminal 0xFFFF segment.
    runs: list[tuple[int, int, int]] = []
    next_gid = 1
    for cp in sorted_cps:
        if runs and cp == runs[-1][1] + 1:
            start, _end, base_gid = runs[-1]
            runs[-1] = (start, cp, base_gid)
        else:
            runs.append((cp, cp, next_gid))
        next_gid += 1

    segments: list[tuple[int, int, int]] = []
    for start, end, base_gid in runs:
        delta = (base_gid - start) & 0xFFFF
        if delta >= 0x8000:
            delta -= 0x10000
        segments.append((start, end, delta))
    segments.append((0xFFFF, 0xFFFF, 1))

    seg_cnt = len(segments)
    seg_x2 = seg_cnt * 2
    entry_sel = seg_cnt.bit_length() - 1
    search_range = (1 << entry_sel) * 2
    range_shift = seg_x2 - search_range

    end_codes = struct.pack(f">{seg_cnt}H", *(s[1] for s in segments))
    start_codes = struct.pack(f">{seg_cnt}H", *(s[0] for s in segments))
    id_deltas = struct.pack(f">{seg_cnt}h", *(s[2] for s in segments))
    id_ros = b"\x00\x00" * seg_cnt

    sub_body = (
        struct.pack(">HHHH", seg_x2, search_range, entry_sel, range_shift)
        + end_codes
        + b"\x00\x00"
        + start_codes
        + id_deltas
        + id_ros
    )
    subtable = struct.pack(">HHH", 4, 6 + len(sub_body), 0) + sub_body
    # Header with (3, 1) subtable at offset 12.
    return struct.pack(">HHI", 0, 1, 0)[:4] + struct.pack(">HHI", 3, 1, 12) + subtable


def make_cmap_format12(codepoints: tuple[int, ...]) -> bytes:
    """Builds a minimal (3, 10) Format 12 cmap table mapping each codepoint to GID 1..=N."""
    sorted_cps = sorted(set(codepoints))
    groups = [
        struct.pack(">III", cp, cp, idx + 1)
        for idx, cp in enumerate(sorted_cps)
    ]
    sub_len = 16 + len(groups) * 12
    subtable = struct.pack(">HHIII", 12, 0, sub_len, 0, len(groups)) + b"".join(groups)
    return struct.pack(">HH", 0, 1) + struct.pack(">HHI", 3, 10, 12) + subtable


def make_minimal_10_table_sfnt(
    codepoints: tuple[int, ...] = (0x0020, 0x0030, 0x2713, 0x5584),
    *,
    weight: int = 400,
    fs_selection: int = 0x0040,
    mac_style: int = 0,
    num_glyphs: int | None = None,
    cmap_builder=make_cmap_format4,
) -> bytes:
    if num_glyphs is None:
        num_glyphs = len(codepoints) + 1
    tables = {
        "OS/2": make_os2_table(weight=weight, fs_selection=fs_selection),
        "cmap": cmap_builder(codepoints),
        "glyf": b"\x00\x01\x00\x02\x03",  # intentionally unpadded length (5)
        "head": make_head_table(mac_style=mac_style),
        "hhea": b"\x00" * 36,
        "hmtx": b"\x00" * (num_glyphs * 4),
        "loca": b"\x00" * ((num_glyphs + 1) * 2),
        "maxp": make_maxp_table(num_glyphs),
        "name": b"\x00\x00\x00\x00\x00\x06",
        "post": b"\x00\x03\x00\x00" + b"\x00" * 28,
    }
    return bsf.build_sfnt(0x00010000, tables)


def parse_name_records(name_table: bytes) -> list[tuple[int, int, int, int, str]]:
    fmt, count, str_off = struct.unpack(">HHH", name_table[:6])
    assert fmt == 0
    out = []
    for i in range(count):
        rec = 6 + i * 12
        pid, eid, lid, nid, length, off = struct.unpack(">HHHHHH", name_table[rec : rec + 12])
        text = name_table[str_off + off : str_off + off + length].decode("utf-16-be")
        out.append((pid, eid, lid, nid, text))
    return out


class BuildSetupFontTests(unittest.TestCase):
    def test_sfnt_roundtrip_sorting_padding_and_checksums(self) -> None:
        raw_tables = {
            "post": b"12345",  # 5 bytes -> 3 padding bytes
            "head": make_head_table(mac_style=1),
            "OS/2": make_os2_table(weight=700, fs_selection=0x0020),
            "cmap": b"\x00\x00\x00",  # 3 bytes -> 1 padding byte
            "maxp": make_maxp_table(4),
        }
        sfnt = bsf.build_sfnt(0x00010000, raw_tables)
        self.assertEqual(bsf.sfnt_checksum(sfnt), bsf.HEAD_CHECKSUM_MAGIC)

        ver, parsed = bsf.parse_sfnt_tables(sfnt)
        self.assertEqual(ver, 0x00010000)
        self.assertEqual(set(parsed.keys()), set(raw_tables.keys()))
        for tag, orig in raw_tables.items():
            if tag != "head":
                self.assertEqual(parsed[tag], orig)

        # Verify directory ordering and 4-byte offset alignment directly.
        _ver, num_tables, sr, es, rs = struct.unpack(">IHHHH", sfnt[:12])
        self.assertEqual((num_tables, sr, es, rs), (5, 64, 2, 16))
        tags_in_dir = [
            sfnt[12 + i * 16 : 16 + i * 16].decode("ascii") for i in range(num_tables)
        ]
        self.assertEqual(tags_in_dir, sorted(raw_tables.keys(), key=lambda t: t.encode("ascii")))
        for i in range(num_tables):
            off = struct.unpack_from(">I", sfnt, 12 + i * 16 + 8)[0]
            self.assertEqual(off % 4, 0)

    def test_parse_sfnt_rejects_corrupt_directories_and_checksums(self) -> None:
        sfnt = bytearray(make_minimal_10_table_sfnt())

        with self.assertRaises(ValueError):
            bsf.parse_sfnt_tables(bytes(sfnt[:8]))

        bad_magic = bytearray(sfnt)
        struct.pack_into(">I", bad_magic, 0, 0x4F54544F)  # 'OTTO'
        with self.assertRaises(ValueError):
            bsf.parse_sfnt_tables(bytes(bad_magic))

        bad_sr = bytearray(sfnt)
        struct.pack_into(">H", bad_sr, 6, 32)
        with self.assertRaises(ValueError):
            bsf.parse_sfnt_tables(bytes(bad_sr))

        # Swap first two directory entries to break ascending sort order.
        unsorted = bytearray(sfnt)
        e0 = bytes(unsorted[12:28])
        e1 = bytes(unsorted[28:44])
        unsorted[12:28] = e1
        unsorted[28:44] = e0
        with self.assertRaises(ValueError):
            bsf.parse_sfnt_tables(bytes(unsorted))

        # Corrupt a table byte without updating its checksum.
        bad_csum = bytearray(sfnt)
        last_off = struct.unpack_from(">I", bad_csum, 12 + 9 * 16 + 8)[0]
        bad_csum[last_off] ^= 0xFF
        with self.assertRaises(ValueError):
            bsf.parse_sfnt_tables(bytes(bad_csum))

        # Unaligned table offset.
        unaligned = bytearray(sfnt)
        struct.pack_into(">I", unaligned, 12 + 8, 12 + 10 * 16 + 1)
        with self.assertRaises(ValueError):
            bsf.parse_sfnt_tables(bytes(unaligned))

    def test_name_table_utf16be_sorting_full_ofl_and_brand_rejection(self) -> None:
        crlf_ofl = SAMPLE_OFL.replace("\n", "\r\n")
        table = bsf.build_name_table(SAMPLE_COPYRIGHT, crlf_ofl)
        records = parse_name_records(table)

        self.assertEqual([r[3] for r in records], [0, 1, 2, 3, 4, 5, 6, 13, 14])
        for pid, eid, lid, _nid, _txt in records:
            self.assertEqual((pid, eid, lid), (3, 1, 0x0409))

        by_id = {nid: txt for _p, _e, _l, nid, txt in records}
        self.assertEqual(by_id[0], SAMPLE_COPYRIGHT)
        self.assertEqual(by_id[1], "Shanjie Setup Serif")
        self.assertLess(len(by_id[1]), 32)
        self.assertEqual(by_id[2], "Bold")
        self.assertEqual(by_id[13], SAMPLE_OFL)
        self.assertNotIn("\r", by_id[13])
        self.assertEqual(by_id[14], "https://openfontlicense.org")
        for nid in (1, 2, 3, 4, 6):
            self.assertNotIn("noto", by_id[nid].lower())
            self.assertNotIn("source han", by_id[nid].lower())

        with self.assertRaises(ValueError):
            bsf.build_name_table("", SAMPLE_OFL)
        with self.assertRaises(ValueError):
            bsf.build_name_table("All Rights Reserved", SAMPLE_OFL)
        with self.assertRaises(ValueError):
            bsf.build_name_table(SAMPLE_COPYRIGHT, "Apache 2.0")

        with mock.patch.object(bsf, "TITLE_FONT_FAMILY", "Noto Setup Serif"):
            with self.assertRaises(ValueError):
                bsf.build_name_table(SAMPLE_COPYRIGHT, SAMPLE_OFL)

        with mock.patch.object(bsf, "TITLE_FONT_FULL_NAME", "Source Han Serif Bold"):
            with self.assertRaises(ValueError):
                bsf.build_name_table(SAMPLE_COPYRIGHT, SAMPLE_OFL)

        with mock.patch.object(bsf, "TITLE_FONT_FAMILY", "A" * 32):
            with self.assertRaises(ValueError):
                bsf.build_name_table(SAMPLE_COPYRIGHT, SAMPLE_OFL)

    def test_normalize_bold_metrics(self) -> None:
        norm = bsf.normalize_bold_metrics(
            {
                "OS/2": make_os2_table(weight=400, fs_selection=0x0040, cpr1=0),
                "head": make_head_table(mac_style=0),
            }
        )
        weight = struct.unpack_from(">H", norm["OS/2"], 4)[0]
        fs_sel = struct.unpack_from(">H", norm["OS/2"], 62)[0]
        cpr1 = struct.unpack_from(">I", norm["OS/2"], 78)[0]
        mac_style = struct.unpack_from(">H", norm["head"], 44)[0]

        self.assertEqual(weight, 700)
        self.assertNotEqual(fs_sel & 0x0020, 0)
        self.assertEqual(fs_sel & 0x0040, 0)
        self.assertEqual(cpr1 & ((1 << 0) | (1 << 20)), (1 << 0) | (1 << 20))
        self.assertNotEqual(mac_style & 0x0001, 0)

        with self.assertRaises(ValueError):
            bsf.normalize_bold_metrics({"OS/2": b"\x00" * 40, "head": make_head_table()})
        with self.assertRaises(ValueError):
            bsf.normalize_bold_metrics({"OS/2": make_os2_table(), "head": b"\x00" * 20})

    def test_rewrite_subset_sfnt_roundtrip_determinism_and_allowlist(self) -> None:
        cps = (0x0020, 0x002E, 0x0030, 0x2713, 0x5584)
        raw = make_minimal_10_table_sfnt(cps)
        out1 = bsf.rewrite_subset_sfnt(raw, SAMPLE_COPYRIGHT, SAMPLE_OFL, expected_codepoints=cps)
        out2 = bsf.rewrite_subset_sfnt(raw, SAMPLE_COPYRIGHT, SAMPLE_OFL, expected_codepoints=cps)
        self.assertEqual(out1, out2)
        self.assertEqual(bsf.sha256_bytes(out1), bsf.sha256_bytes(out2))

        _ver, tables = bsf.parse_sfnt_tables(out1)
        self.assertEqual(set(tables.keys()), bsf.ALLOWED_TTF_TABLES)

        # Extra disallowed table must be rejected.
        _v, bad_tables = bsf.parse_sfnt_tables(raw)
        bad_tables["DSIG"] = b"\x00\x00\x00\x01\x00\x00\x00\x00"
        with self.assertRaises(ValueError):
            bsf.rewrite_subset_sfnt(
                bsf.build_sfnt(0x00010000, bad_tables),
                SAMPLE_COPYRIGHT,
                SAMPLE_OFL,
                expected_codepoints=cps,
            )

        # Missing required table must be rejected.
        _v, missing_tables = bsf.parse_sfnt_tables(raw)
        del missing_tables["post"]
        with self.assertRaises(ValueError):
            bsf.rewrite_subset_sfnt(
                bsf.build_sfnt(0x00010000, missing_tables),
                SAMPLE_COPYRIGHT,
                SAMPLE_OFL,
                expected_codepoints=cps,
            )

    def test_verify_output_sfnt_rejects_missing_extra_codepoints_and_bad_metrics(self) -> None:
        cps = (0x0020, 0x0030, 0x2713, 0x5584)
        good = bsf.rewrite_subset_sfnt(
            make_minimal_10_table_sfnt(cps),
            SAMPLE_COPYRIGHT,
            SAMPLE_OFL,
            expected_codepoints=cps,
        )
        bsf.verify_output_sfnt(good, cps)

        # Format 12 cmap support + closed-set verification.
        good_f12 = bsf.rewrite_subset_sfnt(
            make_minimal_10_table_sfnt(cps, cmap_builder=make_cmap_format12),
            SAMPLE_COPYRIGHT,
            SAMPLE_OFL,
            expected_codepoints=cps,
        )
        bsf.verify_output_sfnt(good_f12, cps)

        # Missing expected codepoint.
        with self.assertRaises(ValueError):
            bsf.verify_output_sfnt(good, cps + (0x89E3,))

        # Extra unexpected codepoint in cmap.
        with self.assertRaises(ValueError):
            bsf.verify_output_sfnt(good, cps[:-1])

        # Whole-font checksum corruption.
        corrupt = bytearray(good)
        corrupt[-1] ^= 0x01
        with self.assertRaises(ValueError):
            bsf.verify_output_sfnt(bytes(corrupt), cps)

        # Excess glyphs.
        too_many_glyphs = bsf.build_sfnt(
            0x00010000,
            {
                **bsf.parse_sfnt_tables(good)[1],
                "maxp": make_maxp_table(bsf.MAX_NUM_GLYPHS + 1),
            },
        )
        with self.assertRaises(ValueError):
            bsf.verify_output_sfnt(too_many_glyphs, cps)

        # Oversize output.
        with mock.patch.object(bsf, "MAX_OUTPUT_BYTES", len(good) - 1):
            with self.assertRaises(ValueError):
                bsf.verify_output_sfnt(good, cps)

    def test_run_build_fail_closed_on_sha256_mismatch_and_succeeds_with_mocked_hb(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            font_path = root / "upstream.ttf"
            ofl_path = root / "OFL.txt"
            out_path = root / "out" / "subset.ttf"

            fake_upstream = b"NOT-THE-PINNED-FONT"
            ofl_bytes = SAMPLE_OFL.encode("utf-8")
            font_path.write_bytes(fake_upstream)
            ofl_path.write_bytes(ofl_bytes)

            # Font SHA-256 mismatch aborts before hb-subset runs.
            with mock.patch.object(bsf.subprocess, "run") as sub_run:
                with self.assertRaises(ValueError):
                    bsf.run_build(font_path, ofl_path, out_path, "hb-subset")
                sub_run.assert_not_called()

            font_sha = hashlib.sha256(fake_upstream).hexdigest()
            ofl_sha = hashlib.sha256(ofl_bytes).hexdigest()

            # OFL SHA-256 mismatch aborts before hb-subset runs.
            with (
                mock.patch.object(bsf, "UPSTREAM_FONT_SHA256", font_sha),
                mock.patch.object(bsf.subprocess, "run") as sub_run,
            ):
                with self.assertRaises(ValueError):
                    bsf.run_build(font_path, ofl_path, out_path, "hb-subset")
                sub_run.assert_not_called()

            # Matching pinned digests invoke hb-subset and produce deterministic verified output.
            synthetic_subset = make_minimal_10_table_sfnt(bsf.TARGET_CODEPOINTS, num_glyphs=len(bsf.TARGET_CODEPOINTS) + 1)

            def fake_sub_run(cmd, check=True, capture_output=True, text=True):
                if cmd[1] == "--version":
                    return mock.Mock(stdout=f"hb-subset {bsf.HB_SUBSET_VERSION}\n")
                out_arg = [a for a in cmd if a.startswith("--output-file=")][0]
                tmp_out = pathlib.Path(out_arg.split("=", 1)[1])
                tmp_out.write_bytes(synthetic_subset)
                return mock.Mock(stdout="", stderr="")

            with (
                mock.patch.object(bsf, "UPSTREAM_FONT_SHA256", font_sha),
                mock.patch.object(bsf, "UPSTREAM_OFL_SHA256", ofl_sha),
                mock.patch.object(bsf.subprocess, "run", side_effect=fake_sub_run),
            ):
                size, digest = bsf.run_build(font_path, ofl_path, out_path, "hb-subset")
                self.assertEqual(size, len(out_path.read_bytes()))
                self.assertEqual(digest, bsf.sha256_bytes(out_path.read_bytes()))
                bsf.verify_output_sfnt(out_path.read_bytes(), bsf.TARGET_CODEPOINTS)

    def test_extract_copyright_line(self) -> None:
        self.assertEqual(bsf.extract_copyright_line(SAMPLE_OFL), SAMPLE_COPYRIGHT)
        with self.assertRaises(ValueError):
            bsf.extract_copyright_line("No copyright notice here\n")


if __name__ == "__main__":
    unittest.main()
