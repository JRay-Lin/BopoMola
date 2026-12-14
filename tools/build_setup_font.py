#!/usr/bin/env python3
"""Offline, reproducible Songti subset builder for `windows/setup-ui`.

Takes a locally verified upstream Noto Serif TC variable TTF and its SIL OFL 1.1
`OFL.txt` from the pinned Google Fonts commit, runs `hb-subset` to instantiate a
static Bold (wght=700) subset covering only the exact wizard heading codepoints
with aggressive UMFD table stripping, rewrites the SFNT `name` table (embedding
the verbatim full OFL 1.1 text in `nameID 13` and isolating the family name to
`Shanjie Setup Serif`), normalizes Bold flags in `OS/2` and `head`, and verifies
every SFNT invariant fail-closed before writing the output file.

Strictly offline: performs zero network I/O and uses only the Python standard
library plus the system `hb-subset` binary.
"""

from __future__ import annotations

import argparse
import hashlib
import math
import pathlib
import shutil
import struct
import subprocess
import sys
import tempfile

UPSTREAM_REPO = "https://github.com/google/fonts"
UPSTREAM_COMMIT = "8b0a1d0f5983c89bc2b93f1b5fb55f9e252744b5"
UPSTREAM_FONT_PATH = "ofl/notoseriftc/NotoSerifTC[wght].ttf"
UPSTREAM_OFL_PATH = "ofl/notoseriftc/OFL.txt"
UPSTREAM_FONT_SHA256 = "0077e18f57c6908f4a000969880940bdb0dad057c0e8d98b49dc364c3d1b09c6"
UPSTREAM_OFL_SHA256 = "5e0da210fb04058a8c0087985d2d456b931c2579811a49655721d3cf0c36b6d6"
HB_SUBSET_VERSION = "15.1.0"

TITLE_FONT_FAMILY = "Shanjie Setup Serif"
TITLE_FONT_SUBFAMILY = "Bold"
TITLE_FONT_UNIQUE_ID = "1.000;SHNJ;ShanjieSetupSerif-Bold"
TITLE_FONT_FULL_NAME = "Shanjie Setup Serif Bold"
TITLE_FONT_VERSION = "Version 1.000;subset"
TITLE_FONT_POSTSCRIPT = "ShanjieSetupSerif-Bold"
TITLE_FONT_LICENSE_URL = "https://openfontlicense.org"

MAX_OUTPUT_BYTES = 81_920
MAX_NUM_GLYPHS = 64

# Exact 45 codepoints rendered by `fonts.title` across all 9 `Page` variants
# in `windows/setup-ui/src/headings.rs`:
# 12 ASCII (`0-9`, `.`, ` `), 1 checkmark (`✓`), 32 Traditional Chinese characters.
TARGET_TEXT = " .0123456789\u2713了作修個入善在好安完已復成操新更有未本正沒法版理的管經裝解輸這除"
TARGET_CODEPOINTS = tuple(sorted({ord(c) for c in TARGET_TEXT}))

ALLOWED_TTF_TABLES = frozenset(
    {"OS/2", "cmap", "glyf", "head", "hhea", "hmtx", "loca", "maxp", "name", "post"}
)
DROP_TABLES = (
    "BASE,DSIG,meta,STAT,GSUB,GPOS,GDEF,vhea,vmtx,VORG,VVAR,"
    "fvar,gvar,avar,HVAR,MVAR,SVG ,COLR,CPAL,CBDT,CBLC,sbix,EBDT,EBLC,kern,gasp"
)

HEAD_CHECKSUM_MAGIC = 0xB1B0AFBA


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sfnt_checksum(data: bytes) -> int:
    pad = (-len(data)) & 3
    padded = data + (b"\x00" * pad)
    total = 0
    for (word,) in struct.iter_unpack(">I", padded):
        total = (total + word) & 0xFFFFFFFF
    return total


def parse_sfnt_tables(data: bytes) -> tuple[int, dict[str, bytes]]:
    if len(data) < 12:
        raise ValueError("SFNT data truncated (< 12 bytes)")
    sfnt_ver, num_tables, search_range, entry_sel, range_shift = struct.unpack(">IHHHH", data[:12])
    if sfnt_ver != 0x00010000:
        raise ValueError(f"Unsupported SFNT magic: 0x{sfnt_ver:08X} (expected TrueType 0x00010000)")
    if num_tables == 0 or len(data) < 12 + num_tables * 16:
        raise ValueError("SFNT table directory truncated")

    exp_entry_sel = int(math.floor(math.log2(num_tables)))
    exp_search_range = (1 << exp_entry_sel) * 16
    exp_range_shift = num_tables * 16 - exp_search_range
    if (search_range, entry_sel, range_shift) != (exp_search_range, exp_entry_sel, exp_range_shift):
        raise ValueError(
            f"Invalid SFNT offset header: got {(search_range, entry_sel, range_shift)}, "
            f"expected {(exp_search_range, exp_entry_sel, exp_range_shift)}"
        )

    tables: dict[str, bytes] = {}
    prev_tag: bytes | None = None
    occupied: list[tuple[int, int, str]] = []
    for i in range(num_tables):
        rec_off = 12 + i * 16
        raw_tag, csum, off, length = struct.unpack(">4sIII", data[rec_off : rec_off + 16])
        if prev_tag is not None and raw_tag <= prev_tag:
            raise ValueError(f"SFNT table directory not strictly sorted at {raw_tag!r}")
        prev_tag = raw_tag
        if off % 4 != 0:
            raise ValueError(f"SFNT table {raw_tag!r} offset {off} not 4-byte aligned")
        end = off + length
        if off < 12 + num_tables * 16 or end > len(data):
            raise ValueError(f"SFNT table {raw_tag!r} out of bounds ({off}..{end} > {len(data)})")
        tag = raw_tag.decode("ascii")
        chunk = data[off:end]
        if tag == "head":
            if len(chunk) < 54:
                raise ValueError("SFNT head table too short")
            head_zero = bytearray(chunk)
            struct.pack_into(">I", head_zero, 8, 0)
            got_csum = sfnt_checksum(bytes(head_zero))
        else:
            got_csum = sfnt_checksum(chunk)
        if got_csum != csum:
            raise ValueError(f"SFNT table {tag!r} checksum mismatch: 0x{got_csum:08X} != 0x{csum:08X}")
        tables[tag] = chunk
        occupied.append((off, end + ((-length) & 3), tag))

    occupied.sort()
    for idx in range(1, len(occupied)):
        if occupied[idx][0] < occupied[idx - 1][1]:
            raise ValueError(f"Overlapping SFNT tables {occupied[idx - 1][2]!r} and {occupied[idx][2]!r}")

    return sfnt_ver, tables


def build_sfnt(sfnt_ver: int, tables: dict[str, bytes]) -> bytes:
    if "head" not in tables or len(tables["head"]) < 54:
        raise ValueError("Missing or short 'head' table")

    tags = sorted(tables.keys(), key=lambda t: t.encode("ascii"))
    num_tables = len(tags)
    entry_sel = int(math.floor(math.log2(num_tables)))
    search_range = (1 << entry_sel) * 16
    range_shift = num_tables * 16 - search_range

    work_tables = dict(tables)
    head = bytearray(work_tables["head"])
    struct.pack_into(">I", head, 8, 0)
    work_tables["head"] = bytes(head)

    offset = 12 + num_tables * 16
    dir_entries: list[bytes] = []
    body_parts: list[bytes] = []
    head_file_offset = -1

    for tag in tags:
        raw_tag = tag.encode("ascii")
        if len(raw_tag) != 4:
            raise ValueError(f"Invalid SFNT tag length: {tag!r}")
        blob = work_tables[tag]
        csum = sfnt_checksum(blob)
        dir_entries.append(struct.pack(">4sIII", raw_tag, csum, offset, len(blob)))
        if tag == "head":
            head_file_offset = offset
        pad = (-len(blob)) & 3
        body_parts.append(blob + (b"\x00" * pad))
        offset += len(blob) + pad

    header = struct.pack(">IHHHH", sfnt_ver, num_tables, search_range, entry_sel, range_shift)
    out = bytearray(header + b"".join(dir_entries) + b"".join(body_parts))

    total_csum = sfnt_checksum(bytes(out))
    adjustment = (HEAD_CHECKSUM_MAGIC - total_csum) & 0xFFFFFFFF
    struct.pack_into(">I", out, head_file_offset + 8, adjustment)
    return bytes(out)


def build_name_table(copyright_text: str, full_ofl_text: str) -> bytes:
    """Builds a minimal Format 0 SFNT `name` table with strictly sorted Windows UTF-16BE records."""
    copyright_clean = copyright_text.strip()
    if not copyright_clean or "Copyright" not in copyright_clean:
        raise ValueError("Upstream copyright notice is empty or missing 'Copyright'")
    ofl_clean = full_ofl_text.replace("\r\n", "\n").replace("\r", "\n")
    if "SIL OPEN FONT LICENSE Version 1.1" not in ofl_clean:
        raise ValueError("OFL text does not contain 'SIL OPEN FONT LICENSE Version 1.1'")

    records: list[tuple[int, str]] = [
        (0, copyright_clean),
        (1, TITLE_FONT_FAMILY),
        (2, TITLE_FONT_SUBFAMILY),
        (3, TITLE_FONT_UNIQUE_ID),
        (4, TITLE_FONT_FULL_NAME),
        (5, TITLE_FONT_VERSION),
        (6, TITLE_FONT_POSTSCRIPT),
        (13, ofl_clean),
        (14, TITLE_FONT_LICENSE_URL),
    ]
    records.sort(key=lambda r: r[0])

    for name_id, text in records:
        if name_id in (1, 2, 3, 4, 6):
            low = text.lower()
            if "noto" in low or "source han" in low:
                raise ValueError(f"nameID {name_id} must not contain upstream brand strings: {text!r}")

    if len(TITLE_FONT_FAMILY) >= 32:
        raise ValueError("TITLE_FONT_FAMILY must be shorter than Win32 LF_FACESIZE (32)")

    string_storage = bytearray()
    record_bytes = bytearray()
    for name_id, text in records:
        encoded = text.encode("utf-16-be")
        if len(encoded) > 0xFFFF or len(string_storage) > 0xFFFF:
            raise ValueError(f"nameID {name_id} exceeds OpenType uint16 string offset/length limit")
        record_bytes += struct.pack(">HHHHHH", 3, 1, 0x0409, name_id, len(encoded), len(string_storage))
        string_storage += encoded

    string_offset = 6 + len(record_bytes)
    header = struct.pack(">HHH", 0, len(records), string_offset)
    return bytes(header + record_bytes + string_storage)


def normalize_bold_metrics(tables: dict[str, bytes]) -> dict[str, bytes]:
    """Ensures `OS/2` and `head` declare Bold (weight 700) and zh-TW/Latin-1 codepage bits."""
    out = dict(tables)

    os2 = bytearray(out["OS/2"])
    if len(os2) < 78:
        raise ValueError(f"OS/2 table too short ({len(os2)} bytes)")
    # usWeightClass = 700 (Bold)
    struct.pack_into(">H", os2, 4, 700)
    # fsSelection: set BOLD (bit 5 = 0x0020), clear REGULAR (bit 6 = 0x0040)
    fs_sel = struct.unpack_from(">H", os2, 62)[0]
    fs_sel = (fs_sel | 0x0020) & ~0x0040
    struct.pack_into(">H", os2, 62, fs_sel)
    # ulCodePageRange1 (present in OS/2 version >= 1, len >= 86): set Latin-1 (bit 0) and Big5 (bit 20)
    if len(os2) >= 86:
        cpr1 = struct.unpack_from(">I", os2, 78)[0]
        cpr1 |= (1 << 0) | (1 << 20)
        struct.pack_into(">I", os2, 78, cpr1)
    out["OS/2"] = bytes(os2)

    head = bytearray(out["head"])
    if len(head) < 54:
        raise ValueError(f"head table too short ({len(head)} bytes)")
    # macStyle: set BOLD (bit 0 = 0x0001)
    mac_style = struct.unpack_from(">H", head, 44)[0]
    mac_style |= 0x0001
    struct.pack_into(">H", head, 44, mac_style)
    out["head"] = bytes(head)

    return out


def parse_cmap_codepoints(cmap: bytes) -> dict[int, int]:
    """Extracts Unicode codepoint -> non-zero GID mappings from Windows/Unicode Format 4/12 subtables."""
    if len(cmap) < 4:
        raise ValueError("cmap table truncated")
    _ver, num_sub = struct.unpack(">HH", cmap[:4])
    subtables: list[tuple[int, int, int, int]] = []
    for i in range(num_sub):
        pid, eid, soff = struct.unpack(">HHI", cmap[4 + i * 8 : 12 + i * 8])
        fmt = struct.unpack(">H", cmap[soff : soff + 2])[0]
        subtables.append((pid, eid, fmt, soff))

    mapping: dict[int, int] = {}
    # Prefer Windows Unicode (3, 10) Format 12 or (3, 1) Format 4; fall back to any Unicode (0, *)
    chosen = [s for s in subtables if s[0] == 3 and s[1] in (1, 10) and s[2] in (4, 12)]
    if not chosen:
        chosen = [s for s in subtables if s[0] == 0 and s[2] in (4, 12)]
    if not chosen:
        raise ValueError("No supported Unicode Format 4 or 12 cmap subtable found")

    for _pid, _eid, fmt, soff in chosen:
        if fmt == 12:
            ngroups = struct.unpack(">I", cmap[soff + 12 : soff + 16])[0]
            for i in range(ngroups):
                start, end, start_gid = struct.unpack(">III", cmap[soff + 16 + i * 12 : soff + 28 + i * 12])
                for cp in range(start, end + 1):
                    gid = start_gid + (cp - start)
                    if gid != 0:
                        mapping[cp] = gid
        elif fmt == 4:
            seg_x2 = struct.unpack(">H", cmap[soff + 6 : soff + 8])[0]
            seg_cnt = seg_x2 // 2
            end_codes = struct.unpack(f">{seg_cnt}H", cmap[soff + 14 : soff + 14 + seg_x2])
            start_codes = struct.unpack(f">{seg_cnt}H", cmap[soff + 16 + seg_x2 : soff + 16 + 2 * seg_x2])
            id_deltas = struct.unpack(f">{seg_cnt}h", cmap[soff + 16 + 2 * seg_x2 : soff + 16 + 3 * seg_x2])
            id_ro_base = soff + 16 + 3 * seg_x2
            id_ros = struct.unpack(f">{seg_cnt}H", cmap[id_ro_base : id_ro_base + seg_x2])
            for idx in range(seg_cnt):
                if start_codes[idx] == 0xFFFF:
                    break
                for cp in range(start_codes[idx], end_codes[idx] + 1):
                    if id_ros[idx] == 0:
                        gid = (cp + id_deltas[idx]) & 0xFFFF
                    else:
                        addr = id_ro_base + idx * 2 + id_ros[idx] + (cp - start_codes[idx]) * 2
                        gid = struct.unpack(">H", cmap[addr : addr + 2])[0]
                        if gid != 0:
                            gid = (gid + id_deltas[idx]) & 0xFFFF
                    if gid != 0:
                        mapping[cp] = gid
    return mapping


def rewrite_subset_sfnt(
    raw_subset: bytes,
    copyright_text: str,
    full_ofl_text: str,
    expected_codepoints: tuple[int, ...] = TARGET_CODEPOINTS,
) -> bytes:
    """Rewrites `name`, normalizes Bold metrics, rebuilds SFNT checksums, and verifies all invariants."""
    sfnt_ver, tables = parse_sfnt_tables(raw_subset)
    extra_tables = set(tables.keys()) - ALLOWED_TTF_TABLES
    if extra_tables:
        raise ValueError(f"Unexpected SFNT tables after subsetting: {sorted(extra_tables)}")
    missing_tables = ALLOWED_TTF_TABLES - set(tables.keys())
    if missing_tables:
        raise ValueError(f"Missing required SFNT tables: {sorted(missing_tables)}")

    tables = normalize_bold_metrics(tables)
    tables["name"] = build_name_table(copyright_text, full_ofl_text)
    rebuilt = build_sfnt(sfnt_ver, tables)

    verify_output_sfnt(rebuilt, expected_codepoints)
    return rebuilt


def verify_output_sfnt(data: bytes, expected_codepoints: tuple[int, ...] = TARGET_CODEPOINTS) -> None:
    if not (1 <= len(data) <= MAX_OUTPUT_BYTES):
        raise ValueError(f"Output SFNT size {len(data)} outside 1..={MAX_OUTPUT_BYTES}")
    if sfnt_checksum(data) != HEAD_CHECKSUM_MAGIC:
        raise ValueError(f"Whole-font SFNT checksum failed: 0x{sfnt_checksum(data):08X}")
    _ver, tables = parse_sfnt_tables(data)
    if set(tables.keys()) != ALLOWED_TTF_TABLES:
        raise ValueError(f"SFNT table set mismatch: {sorted(tables.keys())}")

    num_glyphs = struct.unpack(">H", tables["maxp"][4:6])[0]
    if num_glyphs == 0 or num_glyphs > MAX_NUM_GLYPHS:
        raise ValueError(f"Unexpected maxp.numGlyphs={num_glyphs} (max {MAX_NUM_GLYPHS})")

    weight = struct.unpack_from(">H", tables["OS/2"], 4)[0]
    fs_sel = struct.unpack_from(">H", tables["OS/2"], 62)[0]
    mac_style = struct.unpack_from(">H", tables["head"], 44)[0]
    if weight != 700 or (fs_sel & 0x0020) == 0 or (fs_sel & 0x0040) != 0 or (mac_style & 0x0001) == 0:
        raise ValueError(f"Invalid Bold metrics: weight={weight}, fsSel=0x{fs_sel:04X}, macStyle=0x{mac_style:04X}")

    cmap_map = parse_cmap_codepoints(tables["cmap"])
    got_cps = tuple(sorted(cmap_map.keys()))
    want_cps = tuple(sorted(expected_codepoints))
    if got_cps != want_cps:
        missing = sorted(set(want_cps) - set(got_cps))
        extra = sorted(set(got_cps) - set(want_cps))
        raise ValueError(f"Closed cmap mismatch: missing={[hex(x) for x in missing]} extra={[hex(x) for x in extra]}")


def extract_copyright_line(ofl_text: str) -> str:
    for line in ofl_text.splitlines():
        s = line.strip()
        if s.startswith("Copyright "):
            return s
    raise ValueError("Could not find 'Copyright ...' header line in OFL.txt")


def check_hb_subset_version(hb_bin: str, allow_mismatch: bool) -> str:
    proc = subprocess.run([hb_bin, "--version"], check=True, capture_output=True, text=True)
    first_line = proc.stdout.splitlines()[0].strip() if proc.stdout else ""
    if not allow_mismatch and HB_SUBSET_VERSION not in first_line:
        raise RuntimeError(
            f"Expected hb-subset {HB_SUBSET_VERSION}, got {first_line!r} "
            "(pass --allow-hb-version-mismatch only when intentionally upgrading)"
        )
    return first_line


def run_build(
    font_path: pathlib.Path,
    ofl_path: pathlib.Path,
    out_path: pathlib.Path,
    hb_subset_bin: str,
    allow_hb_version_mismatch: bool = False,
) -> tuple[int, str]:
    font_bytes = font_path.read_bytes()
    ofl_bytes = ofl_path.read_bytes()

    got_font_sha = sha256_bytes(font_bytes)
    if got_font_sha != UPSTREAM_FONT_SHA256:
        raise ValueError(f"Upstream font SHA-256 mismatch: {got_font_sha} != {UPSTREAM_FONT_SHA256}")
    got_ofl_sha = sha256_bytes(ofl_bytes)
    if got_ofl_sha != UPSTREAM_OFL_SHA256:
        raise ValueError(f"Upstream OFL SHA-256 mismatch: {got_ofl_sha} != {UPSTREAM_OFL_SHA256}")

    ofl_text = ofl_bytes.decode("utf-8")
    copyright_line = extract_copyright_line(ofl_text)
    check_hb_subset_version(hb_subset_bin, allow_hb_version_mismatch)

    unicodes_arg = ",".join(f"U+{cp:04X}" for cp in TARGET_CODEPOINTS)
    with tempfile.TemporaryDirectory(prefix="shanjie-font-subset-") as td:
        tmp_subset = pathlib.Path(td) / "subset.ttf"
        cmd = [
            hb_subset_bin,
            str(font_path),
            f"--output-file={tmp_subset}",
            "--variations=wght=700",
            f"--unicodes={unicodes_arg}",
            "--no-hinting",
            "--no-layout-closure",
            "--no-bidi-closure",
            "--layout-features=",
            f"--drop-tables+={DROP_TABLES}",
        ]
        subprocess.run(cmd, check=True, capture_output=True, text=True)
        raw_subset = tmp_subset.read_bytes()

    final_bytes = rewrite_subset_sfnt(raw_subset, copyright_line, ofl_text, TARGET_CODEPOINTS)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(final_bytes)
    return len(final_bytes), sha256_bytes(final_bytes)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build deterministic Songti subset for windows/setup-ui")
    parser.add_argument("--font", type=pathlib.Path, required=True, help="Path to upstream NotoSerifTC[wght].ttf")
    parser.add_argument("--ofl", type=pathlib.Path, required=True, help="Path to upstream OFL.txt")
    parser.add_argument("--out", type=pathlib.Path, required=True, help="Output subset TTF path")
    parser.add_argument(
        "--hb-subset",
        default=shutil.which("hb-subset") or "/opt/homebrew/bin/hb-subset",
        help="Path to hb-subset binary",
    )
    parser.add_argument(
        "--allow-hb-version-mismatch",
        action="store_true",
        help="Allow a different hb-subset version than pinned HB_SUBSET_VERSION",
    )
    args = parser.parse_args(argv)

    size, digest = run_build(
        font_path=args.font,
        ofl_path=args.ofl,
        out_path=args.out,
        hb_subset_bin=args.hb_subset,
        allow_hb_version_mismatch=args.allow_hb_version_mismatch,
    )
    print(f"BUILT {args.out} bytes={size} sha256={digest}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
