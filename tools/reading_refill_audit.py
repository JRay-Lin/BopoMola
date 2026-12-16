"""補讀音表（data/lexicon/reading-refill.tsv，docs/spec/lexicon-and-packs.md §2.15）的盤點與核對。只讀，不改詞庫。

用法：
  python3 tools/reading_refill_audit.py candidates OUT.tsv     從辭典與現行詞庫重算候選（字, 讀音）：類別、證據層、閘門旗標、乾淨與否
  python3 tools/reading_refill_audit.py check [--batches DIR]   核對 reading-refill.tsv：乾淨欄照規則、盲核批次有存檔且雜湊和檔頭相同
  python3 tools/reading_refill_audit.py --self-test            合成小輸入的自我檢查（make test-python 跑）
輸入：SHANJIE_MOEDICT（教育部重編本 json）、簡編本 zip（build_overlay.CONCISED，核對 SHA-256）。辭典只取字詞與讀音。

證據層（candidates 的 tier 欄）：T1 簡編本單字條目有這個讀音；T2 辭典有詞條這樣讀、詞庫多字詞也這樣用；T2b 只有辭典詞條；
T3a 只有重編本單字讀音＋詞庫用例；T3b 只有重編本單字讀音；TX 只有詞庫多字詞用例。
乾淨（Track B 可繼承）：依據裡有辭典（簡編本、重編本、辭典詞條）、Unihan 或乾淨盲核的證據，而且不是孿生列、不是 Track A 專用批次的判決；
基底與疊加層用例只能當佐證（疊加層讀音是從基底推出來的）。"""
import argparse
import collections
import hashlib
import io
import json
import math
import os
import re
import sys
import tempfile
import zipfile
import xml.etree.ElementTree as ET

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import build_overlay as bo  # noqa: E402
sys.path.insert(0, os.path.join(bo.ROOT, "tools", "lib"))
import build_counts as bc  # noqa: E402  異體類（build_lm.variant_classes）的 MERGE 摺疊

LEX = os.path.join(bo.ROOT, "data", "lexicon")
BOPO = re.compile(r"^[ㄅ-ㄩ]+[ˊˇˋ˙]?$")
TONES = "ˊˇˋ˙"
DIGIT_KEYS = set("ㄅㄉㄓㄚㄞㄢㄦˇˋˊ˙")      # 大千排列裡在數字鍵上的注音符號（1 ㄅ 2 ㄉ 3 ˇ 4 ˋ 5 ㄓ 6 ˊ 7 ˙ 8 ㄚ 9 ㄞ 0 ㄢ - ㄦ）
CLEAN_TOKENS = ("簡編本", "重編本", "辭典詞條", "Unihan")
EVIDENCE_TOKENS = CLEAN_TOKENS + ("疊加層用例", "基底用例", "盲核", "錯音", "閘門", "複核")   # 閘門:<代號>：held 列被哪一道解碼閘門擋下；複核：狀態由盲核後的辭典門檻複核改定
TRACK_A_BATCH = "E"                           # 批次代號以 E 開頭的是 Track A 專用的受污染詞批次（含只在基底與名單層的詞），判決一律不乾淨


def base_syl(s):
    return s.rstrip(TONES)


def norm(tok):
    tok = tok.strip()
    if tok.startswith("˙"):
        tok = tok[1:] + "˙"
    return tok if BOPO.match(tok) else None


def lexicon(lex=LEX):
    """常開詞庫（不含標籤 refill 的列）→ (單字 {字: {讀音: 最高分}}, 多字詞 [(詞, 音節 tuple, 來源 base／overlay)])。"""
    single, words = collections.defaultdict(dict), []
    with open(os.path.join(lex, "mcbpmf-data.txt"), encoding="utf-8") as f:
        for line in f:
            p = line.split()
            if len(p) != 3 or p[0].startswith(("#", "_")):
                continue
            syls, w = tuple(p[0].split("-")), p[1]
            if len(w) == len(syls) == 1:
                single[w][syls[0]] = max(float(p[2]), single[w].get(syls[0], -99.0))
            elif len(w) == len(syls) > 1:
                words.append((w, syls, "base"))
    for fn in ("overlay-add.tsv", "sandhi-add.tsv", "names-add.tsv"):
        with open(os.path.join(lex, fn), encoding="utf-8") as f:
            for line in f:
                p = line.rstrip("\n").split("\t")
                if len(p) < 3 or line.startswith("#") or (len(p) > 3 and p[3] in bo.REFILL_TAGS):
                    continue                # 補讀音表自己產生的列不算現行詞庫：候選對「沒有這張表的詞庫」重算，表建進去前後結果相同
                syls, w = tuple(p[0].split("-")), p[1]
                if len(w) == len(syls) == 1:
                    single[w][syls[0]] = max(float(p[2]), single[w].get(syls[0], -99.0))
                elif len(w) == len(syls) > 1:
                    words.append((w, syls, "base" if fn == "sandhi-add.tsv" else "overlay"))
    return single, words


def moe(path):
    """重編本 json → (單字 {字: [讀音，照異音順序]}, 多字詞 {詞: [音節 tuple]})；讀音前的（語音）（讀音）（又音）標記剝掉。"""
    char, word = collections.defaultdict(list), collections.defaultdict(list)
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    for e in data:
        t = e.get("title") or ""
        for h in e.get("heteronyms") or []:
            syls = tuple(norm(x) for x in re.sub(r"（[^）]*）", " ", h.get("bopomofo") or "").replace("　", " ").split())
            if not syls or None in syls or len(syls) != len(t):
                continue
            if len(t) == 1:
                if syls[0] not in char[t]:
                    char[t].append(syls[0])
            else:
                word[t].append(syls)
    return char, word


def concised(path=None):
    """簡編本 zip（核對 SHA-256）→ (單字 {字: [讀音]}, 多字詞 {詞: [音節 tuple]})：每一列的注音一式與變體注音都收（build_overlay.load_concised 每個詞只留一列）。"""
    path = path or bo.CONCISED
    bo.check_sha(path, bo.CONCISED_SHA256, "the concised dictionary")
    ns = "{http://schemas.openxmlformats.org/spreadsheetml/2006/main}"
    with zipfile.ZipFile(path) as z:
        x = zipfile.ZipFile(io.BytesIO(z.read(next(n for n in z.namelist() if n.endswith(".xlsx")))))
    strings = ["".join(t.text or "" for t in [*si.findall(f"{ns}t"), *si.findall(f"{ns}r/{ns}t")]) for si in ET.fromstring(x.read("xl/sharedStrings.xml"))]
    char, word, col = collections.defaultdict(list), collections.defaultdict(list), None
    for _, el in ET.iterparse(io.BytesIO(x.read("xl/worksheets/sheet1.xml"))):
        if el.tag != ns + "row":
            continue
        cells = {}
        for c in el:
            v = c.find(ns + "v")
            if v is not None:
                cells[re.match(r"[A-Z]+", c.get("r")).group()] = strings[int(v.text)] if c.get("t") == "s" else v.text
        el.clear()
        if col is None:
            head = {name: c for c, name in cells.items()}
            col = {k: next((c for n, c in head.items() if n.startswith(k)), None) for k in ("字詞名", "注音一式", "變體注音")}
            continue
        w = cells.get(col["字詞名"], "").strip()
        for k in ("注音一式", "變體注音"):
            syls = tuple(norm(s) for s in bo.concised_syls(cells.get(col[k], "") if col[k] else ""))
            if not w or not syls or None in syls or len(syls) != len(w):
                continue
            if len(w) == 1:
                if syls[0] not in char[w]:
                    char[w].append(syls[0])
            elif syls not in word[w]:
                word[w].append(syls)
    return char, word


def candidates(single, words, moe_char, moe_word, conc_char, conc_word, syllables):
    """要考慮新增的（字, 讀音）：辭典有而詞庫單字沒有的讀音，加上詞庫多字詞用到而單字沒有那個基音節的讀音。每對一個 dict。"""
    dict_use = collections.defaultdict(lambda: collections.defaultdict(set))
    for src in (moe_word, conc_word):
        for w, lst in src.items():
            for syls in lst:
                for c, s in zip(w, syls):
                    dict_use[c][s].add(w)
    lex_use = collections.defaultdict(lambda: collections.defaultdict(set))
    for w, syls, origin in words:
        for c, s in zip(w, syls):
            lex_use[c][s].add((w, origin))
    by_syl = collections.defaultdict(dict)
    for c, rs in single.items():
        for r, sc in rs.items():
            by_syl[r][c] = sc
    out = {}

    def add(c, r, cls):
        cur = single.get(c, {})
        if r in cur:
            return
        if (c, r) in out:
            out[(c, r)]["class"].add(cls)
            return
        out[(c, r)] = {"char": c, "reading": r, "class": {cls}, "current": sorted(cur),
                       "best": max(cur.values()) if cur else None,
                       "in_concised": r in conc_char.get(c, ()), "in_moe": r in moe_char.get(c, ()),
                       "moe_first": bool(moe_char.get(c)) and moe_char[c][0] == r,
                       "dict_words": sorted(dict_use[c].get(r, ())), "lex_words": sorted(lex_use[c].get(r, ()))}

    for c in set(moe_char) | set(conc_char):
        rs = list(dict.fromkeys(moe_char.get(c, []) + conc_char.get(c, [])))
        cur = single.get(c)
        if not cur:
            for r in rs:
                add(c, r, "D")
        elif not set(rs) & set(cur):
            for r in rs:
                add(c, r, "A")
        else:
            bases = {base_syl(x) for x in cur}
            for r in rs:
                add(c, r, "C" if base_syl(r) in bases else "A2")
    for c, d in lex_use.items():
        if c in single:
            bases = {base_syl(x) for x in single[c]}
            for s in d:
                if base_syl(s) not in bases:
                    add(c, s, "B")
    for x in out.values():
        lex_words = x["lex_words"]
        x["tier"] = ("T1" if x["in_concised"] else "T2" if x["dict_words"] and lex_words else "T2b" if x["dict_words"]
                     else "T3a" if x["in_moe"] and lex_words else "T3b" if x["in_moe"] else "TX")
        policy = "primary" if "A" in x["class"] and x["moe_first"] else "secondary"   # 盤點時的暫定；primary 只在盲核判錯音後才寫進表（§4.3）
        best = x["best"]
        score = bo.REFILL_NEW_CHAR if best is None else best if policy == "primary" else min(bo.REFILL_SECONDARY, best)
        comp = by_syl.get(x["reading"], {})
        x["rank"] = 1 + sum(1 for s in comp.values() if s > score)
        flags = []
        if x["reading"] not in syllables:
            flags.append("NEW_SYL")
        if not comp:
            flags.append("HAS_SINGLE_FLIP")
        if all(ch in DIGIT_KEYS for ch in x["reading"]):
            flags.append("DIGIT_KEYS")
        if x["reading"].endswith("˙"):
            flags.append("NEUTRAL")
        if comp and x["rank"] == 1:
            flags.append("TOP_SINGLE")
        if variant_class_change(x["char"], x["reading"], single):
            flags.append("VARIANT_CLASS")
        x["flags"] = flags
        ev = (["簡編本"] if x["in_concised"] else []) + (["重編本"] if x["in_moe"] else []) + [f"辭典詞條:{w}" for w in x["dict_words"][:1]]
        ev += (["基底用例"] if any(o == "base" for _, o in lex_words) else []) + (["疊加層用例"] if any(o == "overlay" for _, o in lex_words) else [])
        x["evidence"] = " ".join(ev)
        x["clean"] = "yes" if is_clean("char", x["evidence"]) else "no"
    return sorted(out.values(), key=lambda x: (x["tier"], x["char"], x["reading"]))


def variant_class_change(c, r, single):
    """G6：異體類（tools/build_lm.variant_classes：MERGE 摺疊後同字串、詞庫讀音集合完全相同的詞併成一類）是訓練模型時固定的（KN 的 ΣN′ 依類計算，
    reference/proto/lm.py 載入時重算核對）；替 c 補讀音 r 會讓 c 和某個同摺疊的字開始或不再同讀音集合，就是改了類，只改詞庫的片不收（留到下次重建模型）。"""
    fold = lambda w: "".join(bc.MERGE.get(ch, ch) for ch in w)
    mine, after = set(single.get(c, {})), set(single.get(c, {})) | {r}
    for o, rs in single.items():
        if o != c and fold(o) == fold(c) and (set(rs) == mine) != (set(rs) == after):
            return True
    return False


def epool(single, words, moe_char, conc_char):
    """受污染詞池：多字詞列裡某字的音節和辭典讀音的基音節都不同，而且這個字缺辭典讀音（初篩，S2 盲核再判）→ {字: [(詞, 讀音, 來源)]}。"""
    out = collections.defaultdict(list)
    for w, syls, origin in words:
        for c, s in zip(w, syls):
            d = set(moe_char.get(c, ())) | set(conc_char.get(c, ()))
            if not d or s in d or s.endswith("˙") or c in "一不" or base_syl(s) in {base_syl(x) for x in d}:
                continue
            if d - set(single.get(c, {})):
                out[c].append((w, "-".join(syls), origin))
    return out


S1_TIERS = ("T1", "T2")


def select_s1(rows, pool):
    """§7 S1：T1／T2、字不屬 A 類也不在受污染詞池、不是新音節或 has_single 翻轉、不會排第一（G4 留給 S2）、不改異體類（G6）的對，一律 secondary。"""
    keep = []
    for x in rows:
        if x["tier"] not in S1_TIERS or "A" in x["class"] or x["char"] in pool:
            continue
        if {"NEW_SYL", "HAS_SINGLE_FLIP", "TOP_SINGLE", "VARIANT_CLASS"} & set(x["flags"]):
            continue
        keep.append(x)
    return keep


def table_rows(rows, policy="secondary", caps=None):
    caps = caps or {}
    return [f"char\t{x['char']}\t{x['reading']}\t{policy}\t{x['clean']}\t{x['evidence']}\t{caps.get((x['char'], x['reading']), '')}\n" for x in rows]


BATCH_ROWS, BATCH_WORDS = 150, 12   # 盲核每份至多幾題、每題至多幾個例詞（計畫 §5）


def batch_items(chars, single, words, moe_char, moe_word, conc_char, conc_word, extra):
    """乾淨批次（判準(1)：是否現代台灣通用）的題目，一字一題：(字, 讀音清單（詞庫現有∪辭典∪extra 的讀音，依位元組排序，不標哪個是待審的）,
    例詞（辭典詞條與疊加層詞串、只給詞，依各讀音輪流取、讀音依位元組排序、詞先短後長再依字串，至多 BATCH_WORDS 個）)。"""
    by = collections.defaultdict(lambda: collections.defaultdict(set))
    for src in (moe_word, conc_word):
        for w, lst in src.items():
            for syls in lst:
                for c, s in zip(w, syls):
                    by[c][s].add(w)
    for w, syls, origin in words:
        if origin == "overlay":
            for c, s in zip(w, syls):
                by[c][s].add(w)
    out = []
    for c in chars:
        rs = sorted(set(single.get(c, {})) | set(moe_char.get(c, [])) | set(conc_char.get(c, [])) | set(extra.get(c, ())))
        pools = [sorted(by[c][r], key=lambda w: (len(w), w)) for r in rs]
        ex, seen = [], set()
        while len(ex) < BATCH_WORDS and any(pools):
            for p in pools:
                while p and p[0] in seen:
                    p.pop(0)
                if p and len(ex) < BATCH_WORDS:
                    seen.add(p[0])
                    ex.append(p.pop(0))
        out.append((c, rs, ex))
    return out


FLOOR = -7.90389321   # 基底「未計數單字」的分數（build_overlay.REFILL_NEW_CHAR 同值）
PER_KEY = 12          # 解碼器每個讀音只試前幾個（core/src/lib.rs PER_KEY）
PROTECT_FILES = ("overlay-manual.tsv", "slang-add.tsv", "rerank-protect.tsv", "word-boost.tsv")


def read_dump(path):
    """core/tests/reading_refill.rs 的傾印 → (W 清單, D 清單, 計數)：清單是 {讀音（以 - 連）: [(詞, 分數字串)]}，計數是 {詞: 通語次數}。"""
    lists, counts = {"W": {}, "D": {}}, {}
    for line in open(path, encoding="utf-8"):
        side, key, rest = line.rstrip("\n").split("\t")
        if side == "C":
            counts[key] = int(rest)
        else:
            lists[side][key] = [tuple(x.rsplit(":", 1)) for x in rest.split(" ")] if rest else []
    return lists["W"], lists["D"], counts


def pushcap(base, cand, protect):
    """§2.15 擠位保護（G5）。base、cand 是加表前、加表後（還沒有上限）的傾印（read_dump）。每個讀音：改前解碼器前 PER_KEY 名裡，
    「原始分數（候選窗的分數）是 FLOOR、通語沒見過、不在 protect」以外的都要保住；最後一個要保住的排第 k，新列最多 PER_KEY − k 個排在它前面，
    其餘分數比它高的新列上限壓到它的分數（往下取到小數 8 位；同分時基底列排前面）。回傳 {(字, 讀音（空白分隔）): 上限字串}。"""
    from decimal import Decimal, ROUND_FLOOR
    _, old_d, counts = base
    _, new_d, _ = cand
    old_w = base[0]
    caps = {}
    for key, old in old_d.items():
        raw = {w: float(s) for w, s in old_w.get(key, [])}
        olds = {w for w, _ in old}
        keep = [i for i, (w, s) in enumerate(old[:PER_KEY]) if not (abs(raw.get(w, float(s)) - FLOOR) < 1e-9 and counts.get(w, 0) == 0 and w not in protect)]
        if not keep:
            continue
        k = keep[-1] + 1
        bar = Decimal(old[k - 1][1])
        ahead = [w for w, s in new_d.get(key, []) if w not in olds and Decimal(s) > bar]
        for w in ahead[PER_KEY - k:]:
            caps[(w, key.replace("-", " "))] = str(bar.quantize(Decimal("1e-8"), rounding=ROUND_FLOOR))
    return caps


def is_clean(kind, evidence):
    """§10：孿生列與 Track A 專用批次的判決不乾淨；其餘要有至少一項乾淨證據（辭典、Unihan、乾淨批次的盲核）。"""
    toks = evidence.split()
    if kind != "char" or any(t.startswith(f"盲核:{TRACK_A_BATCH}") or t == "錯音" for t in toks):
        return False
    return any(t.split(":")[0] in CLEAN_TOKENS or t.startswith("盲核:") for t in toks)


def header_batches(text):
    """reading-refill.tsv 檔頭的 `# batch <代號> <sha256>` 列 → {代號: sha256}。"""
    return dict(m.groups() for m in re.finditer(r"^# batch (\S+) ([0-9a-f]{64})$", text, re.M))


def batch_sha(folder):
    """一個批次資料夾的雜湊：照檔名排序，每個檔的「檔名\\0內容」接起來算 SHA-256。"""
    h = hashlib.sha256()
    for n in sorted(os.listdir(folder)):
        with open(os.path.join(folder, n), "rb") as f:
            h.update(n.encode() + b"\0" + f.read())
    return h.hexdigest()


def check(path, batches=None):
    """reading-refill.tsv 的每一列：7 欄；分數上限欄空白，或 primary／secondary 列的負小數；依據只用規定的詞；乾淨欄等於 is_clean 算出來的；用到的盲核批次在檔頭有雜湊，給了 batches 就核對存檔。回傳錯誤清單。"""
    with open(path, encoding="utf-8-sig") as f:
        text = f.read()
    heads, errs, used = header_batches(text), [], set()
    for n, line in enumerate(text.splitlines(), 1):
        if line.startswith("#") or not line.strip():
            continue
        p = line.split("\t")
        if len(p) != 7:
            errs.append(f"{path}:{n}: not seven fields")
            continue
        if p[6] and not (p[3] in ("primary", "secondary") and bo.REFILL_CAP.match(p[6]) and math.isfinite(float(p[6]))):
            errs.append(f"{path}:{n}: the score cap {p[6]!r} is not a negative decimal on a primary or secondary row")
        toks = p[5].split()
        bad = [t for t in toks if t.split(":")[0] not in EVIDENCE_TOKENS or (t.split(":")[0] == "盲核" and not t[len("盲核:"):].strip())]   # 盲核 一定帶批次代號
        if bad:
            errs.append(f"{path}:{n}: unknown evidence {' '.join(bad)}")
        want = "yes" if is_clean(p[0], p[5]) else "no"
        if p[4] != want:
            errs.append(f"{path}:{n}: clean is {p[4]}, the evidence makes it {want}")
        used |= {t.split(":", 1)[1] for t in toks if t.startswith("盲核:")}
    for b in sorted(used):
        if b not in heads:
            errs.append(f"{path}: batch {b} has no hash in the header")
        elif batches is not None:
            folder = os.path.join(batches, b)
            if not os.path.isdir(folder):
                errs.append(f"{path}: batch {b} is not archived under {batches}")
            elif batch_sha(folder) != heads[b]:
                errs.append(f"{path}: batch {b} archive hash differs from the header")
    return errs


def write_candidates(rows, out):
    cols = ("tier", "class", "char", "reading", "clean", "flags", "rank", "best", "current", "evidence", "dict_words", "lex_words")
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        f.write("\t".join(cols) + "\n")
        for x in rows:
            f.write("\t".join((x["tier"], "+".join(sorted(x["class"])), x["char"], x["reading"], x["clean"], ",".join(x["flags"]), str(x["rank"]),
                               "NA" if x["best"] is None else f"{x['best']:.8f}", " ".join(x["current"]), x["evidence"],
                               "|".join(x["dict_words"][:6]), "|".join(sorted({w for w, _ in x["lex_words"]})[:6]))) + "\n")


def self_test():
    single = {"甲": {"ㄐㄧㄚˇ": -5.0}, "乙": {"ㄧˇ": -6.0}, "丙": {"ㄅㄧㄥˇ": -7.0}, "衣": {"ㄧˋ": -4.0}}   # 衣 holds ㄧˋ above the floor
    words = [("甲乙", ("ㄐㄧㄚˇ", "ㄧˋ"), "overlay"), ("丙丁", ("ㄅㄧㄥ", "ㄉㄧㄥ"), "base")]
    moe_char = {"甲": ["ㄐㄧㄚˇ", "ㄐㄧㄚ"], "乙": ["ㄧˇ", "ㄧˋ"], "丙": ["ㄅㄧㄥ"], "丁": ["ㄉㄧㄥ"]}
    moe_word = {"甲乙": [("ㄐㄧㄚˇ", "ㄧˋ")]}
    conc_char, conc_word = {"甲": ["ㄐㄧㄚˇ"]}, {}
    rows = {(x["char"], x["reading"]): x for x in candidates(single, words, moe_char, moe_word, conc_char, conc_word, {"ㄐㄧㄚˇ", "ㄐㄧㄚ", "ㄧˇ", "ㄧˋ", "ㄅㄧㄥ", "ㄉㄧㄥ"})}
    assert rows[("甲", "ㄐㄧㄚ")]["class"] == {"C"} and rows[("甲", "ㄐㄧㄚ")]["tier"] == "T3b", rows[("甲", "ㄐㄧㄚ")]
    assert rows[("乙", "ㄧˋ")]["tier"] == "T2" and rows[("乙", "ㄧˋ")]["clean"] == "yes", "a dictionary word reading is clean; the overlay use only corroborates"
    assert rows[("丙", "ㄅㄧㄥ")]["class"] == {"A"} and rows[("丙", "ㄅㄧㄥ")]["tier"] == "T3a" and "HAS_SINGLE_FLIP" in rows[("丙", "ㄅㄧㄥ")]["flags"], rows[("丙", "ㄅㄧㄥ")]
    assert rows[("丁", "ㄉㄧㄥ")]["class"] == {"D"}
    pool = epool(single, [("丙甲", ("ㄅㄧㄥˇ", "ㄐㄧㄚˇ"), "base"), ("甲丙", ("ㄐㄧㄚˇ", "ㄉㄧㄥ"), "base")], moe_char, conc_char)
    assert set(pool) == {"丙"} and pool["丙"] == [("甲丙", "ㄐㄧㄚˇ-ㄉㄧㄥ", "base")], pool
    s1 = select_s1(list(rows.values()), pool)
    assert ("乙", "ㄧˋ") in {(x["char"], x["reading"]) for x in s1} and all(x["char"] != "丙" for x in s1), s1
    assert ("甲", "ㄐㄧㄚˇ") not in rows, "a reading the lexicon has is no candidate"
    v = {"佔": {"ㄓㄢˋ": -4.3}, "占": {"ㄓㄢˋ": -4.6, "ㄓㄢ": -6.8}, "污": {"ㄨ": -4.4}, "汙": {"ㄨ": -5.2}}
    assert variant_class_change("佔", "ㄓㄢ", v) and variant_class_change("汙", "ㄨㄚ", v), "a new class and a broken class are both changes"
    assert not variant_class_change("佔", "ㄓㄚ", v) and not variant_class_change("甲", "ㄧˇ", single)
    assert not is_clean("char", "疊加層用例") and not is_clean("char", "基底用例 疊加層用例"), "overlay readings come from the base: no clean evidence"
    assert is_clean("char", "重編本 基底用例") and not is_clean("twin", "簡編本") and not is_clean("char", "盲核:E1 錯音") and is_clean("char", "盲核:C1")
    with tempfile.TemporaryDirectory() as d:
        bd = os.path.join(d, "batches", "C1")
        os.makedirs(bd)
        with open(os.path.join(bd, "input.tsv"), "w", encoding="utf-8") as f:
            f.write("x\n")
        good = batch_sha(bd)
        table = os.path.join(d, "t.tsv")
        for head, body, ok in ((f"# batch C1 {good}\n", "char\t乙\tㄧˋ\tsecondary\tyes\t盲核:C1\t\n", True),
                               ("", "char\t乙\tㄧˋ\tsecondary\tyes\t盲核:C1\t\n", False),             # the batch has no hash in the header
                               (f"# batch C1 {'0' * 64}\n", "char\t乙\tㄧˋ\tsecondary\tyes\t盲核:C1\t\n", False),   # the archive's hash differs
                               ("", "char\t乙\tㄧˋ\tsecondary\tyes\t疊加層用例\t\n", False),          # clean written, the evidence makes it no
                               ("", "char\t乙\tㄧˋ\tsecondary\tno\t論壇\t\n", False),               # unknown evidence
                               ("", "char\t乙\tㄧˋ\tsecondary\tyes\t簡編本 盲核\t\n", False),        # 盲核 without a batch id
                               (f"# batch C1 {good}\n", "char\t乙\tㄧˋ\tsecondary\tyes\t盲核:C1\t-7.30183322\n", True),
                               ("", "char\t乙\tㄧˋ\theld\tyes\t重編本 閘門:G7\t-7.3\n", False),   # a cap on a row that writes nothing
                               ("", "char\t乙\tㄧˋ\tsecondary\tyes\t重編本\t7.3\n", False),       # a cap that is no negative decimal
                               ("", "char\t乙\tㄧˋ\tsecondary\tyes\t重編本\n", False)):         # six fields
            with open(table, "w", encoding="utf-8") as f:
                f.write(head + body)
            assert (check(table, os.path.join(d, "batches")) == []) == ok, (head, body, check(table, os.path.join(d, "batches")))
        os.rename(bd, os.path.join(d, "batches", "gone"))
        with open(table, "w", encoding="utf-8") as f:
            f.write(f"# batch C1 {good}\nchar\t乙\tㄧˋ\tsecondary\tyes\t盲核:C1\t\n")
        assert any("not archived" in e for e in check(table, os.path.join(d, "batches")))
    # batch_items：讀音含詞庫、辭典與待審的讀音，依位元組排序；例詞各讀音輪流取、只給詞、至多 BATCH_WORDS 個
    items = batch_items(["甲"], {"甲": {"ㄐㄧㄚˇ": -5.0}}, [("乙甲", ("ㄧˇ", "ㄐㄧㄚ"), "overlay"), ("甲甲", ("ㄐㄧㄚˇ", "ㄐㄧㄚˇ"), "base")],
                        {"甲": ["ㄐㄧㄚˇ"]}, {"甲乙": [("ㄐㄧㄚˇ", "ㄧˇ")], "甲丙": [("ㄐㄧㄚˇ", "ㄅㄧㄥˇ")]}, {}, {}, {"甲": ["ㄍㄜˇ"]})
    assert items == [("甲", ["ㄍㄜˇ", "ㄐㄧㄚˇ"], ["甲丙", "甲乙"])], items   # 乙甲 uses a reading the item does not list; 甲甲 is a base-only word
    # pushcap：ㄊ 的前 12 名裡，第 12 名「銻」有計數（要保住），第 11 名是 FLOOR 且沒計數、不在保護表（可以擠）。
    old = [(f"字{i}", f"-{5 + i / 10:.8f}") for i in range(10)] + [("罕", f"{FLOOR:.8f}"), ("銻", "-7.12574196"), ("尾", f"{FLOOR:.8f}")]
    base = ({"ㄊ": old}, {"ㄊ": old}, {"銻": 490})
    new = sorted(old + [("北", "-6.80000000"), ("南", "-6.90000000")], key=lambda x: -float(x[1]))
    cand = ({}, {"ㄊ": new}, {})
    assert pushcap(base, cand, set()) == {("北", "ㄊ"): "-7.12574196", ("南", "ㄊ"): "-7.12574196"}, "銻 is 12th and counted: no new row may pass it"
    old2 = old[:11] + [("銻", f"{FLOOR:.8f}"), old[12]]
    base = ({"ㄊ": old2}, {"ㄊ": old2}, {})
    cand = ({}, {"ㄊ": sorted(old2 + [("北", "-6.80000000"), ("南", "-6.90000000")], key=lambda x: -float(x[1]))}, {})
    assert pushcap(base, cand, set()) == {}, "the 11th and 12th are floor rows the model never saw: both new rows may pass them"
    assert pushcap(base, cand, {"罕"}) == {("南", "ㄊ"): "-7.90389321"}, "a protected 11th lets one new row ahead, the other is capped at its score"
    print("reading_refill_audit self-test OK")


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("candidates")
    c.add_argument("out")
    sl = sub.add_parser("s1", help="寫 S1 的 reading-refill.tsv（檔頭＋資料列）")
    sl.add_argument("out")
    sl.add_argument("--held", help="被解碼閘門擋下的對：每行 字<TAB>讀音<TAB>閘門代號（例如 G7）；寫成 held 列")
    sl.add_argument("--cap", help="pushcap 的輸出：每行 字<TAB>讀音<TAB>分數上限；寫進第 7 欄")
    bt = sub.add_parser("batch", help="乾淨批次的盲核題目（判準(1)，計畫 §5）：表中 primary／secondary／held 列的字，一字一題")
    bt.add_argument("out", help="輸出資料夾（不存在）：<批次>/input.tsv 給核對者；key.tsv（題號→表中的對）只給 main，放在批次資料夾之外")
    bt.add_argument("--table", default=bo.REFILL)
    bt.add_argument("--prefix", default="C", help="批次代號的開頭（乾淨批次 C；E 開頭的保留給 Track A 專用批次）")
    bt.add_argument("--first", type=int, default=1, help="第一份的編號（接續之前的批次）")
    bt.add_argument("--candidates", action="store_true", help="另把詞庫對辭典的全部候選對（candidates 子命令那一份）也出題")
    bt.add_argument("--skip-items", nargs="*", help="之前批次的 input.tsv：字與讀音清單都相同的題跳過")
    pc = sub.add_parser("pushcap", help="由加表前後的傾印算 G5 擠位保護的分數上限（§2.15）")
    pc.add_argument("base")
    pc.add_argument("cand")
    pc.add_argument("out")
    k = sub.add_parser("check")
    k.add_argument("--table", default=bo.REFILL)
    k.add_argument("--batches", help="盲核批次存檔的資料夾（研究 repo 的 eval/lexicon/reading-refill-1/batches）；不給就只核對檔頭有雜湊")
    a = ap.parse_args()
    if a.cmd == "pushcap":
        protect = {l.split("\t")[0] for f in PROTECT_FILES for l in open(os.path.join(LEX, f), encoding="utf-8") if l.strip() and not l.startswith("#")}
        caps = pushcap(read_dump(a.base), read_dump(a.cand), protect)
        with open(a.out, "w", encoding="utf-8", newline="\n") as f:
            f.write("".join(f"{c}\t{r}\t{v}\n" for (c, r), v in sorted(caps.items())))
        print(f"pushcap: {len(caps)} pairs capped on {len({r for _, r in caps})} readings; written to {a.out}")
        return
    if a.cmd == "check":
        errs = check(a.table, a.batches)
        print("\n".join(errs) or f"{os.path.relpath(a.table, bo.ROOT)}: OK")
        sys.exit(1 if errs else 0)
    import readings
    single, words = lexicon()
    mc, mw = moe(readings.need(readings.MOEDICT, "SHANJIE_MOEDICT"))
    cc, cw = concised()
    base = __import__("ime").Lexicon(bo.BASE)
    rows = candidates(single, words, mc, mw, cc, cw, bo.base_syllables(base))
    if a.cmd == "batch":
        if a.prefix.startswith(TRACK_A_BATCH):
            sys.exit(f"--prefix {a.prefix}: batches starting with {TRACK_A_BATCH} are Track A only")
        pairs = collections.defaultdict(list)
        for line in open(a.table, encoding="utf-8"):
            p = line.rstrip("\n").split("\t")
            if not line.startswith("#") and len(p) == 7 and p[0] == "char" and p[3] in ("primary", "secondary", "held"):
                pairs[p[1]].append(p[2])
        if a.candidates:                      # 還沒進表的候選對（candidates 子命令的輸出）也一起出題：同一個字一題，讀音一次判完
            for x in rows:
                if x["reading"] not in pairs[x["char"]]:
                    pairs[x["char"]].append(x["reading"])
        done = set()
        for path in a.skip_items or ():       # 已經判過的題（之前批次的 input.tsv）：字和讀音清單都相同才跳過，多了讀音就重出一題
            done |= {tuple(l.rstrip("\n").split("\t")[1:3]) for l in open(path, encoding="utf-8") if not l.startswith("#")}
        items = [x for x in batch_items(sorted(pairs), single, words, mc, mw, cc, cw, pairs) if (x[0], " ".join(x[1])) not in done]
        os.makedirs(a.out)
        key = []
        for i in range(0, len(items), BATCH_ROWS):
            name = f"{a.prefix}{i // BATCH_ROWS + a.first:02d}"
            os.makedirs(os.path.join(a.out, name))
            with open(os.path.join(a.out, name, "input.tsv"), "w", encoding="utf-8", newline="\n") as f:
                f.write("# 題號\t字\t讀音（空白分隔，依位元組排序）\t含這個字的詞（｜分隔，只給詞）\n")
                for j, (c, rs, ex) in enumerate(items[i:i + BATCH_ROWS], 1):
                    f.write(f"{name}-{j:03d}\t{c}\t{' '.join(rs)}\t{'｜'.join(ex)}\n")
                    key.append(f"{name}-{j:03d}\t{c}\t{' '.join(pairs[c])}\n")
        with open(os.path.join(a.out, "key.tsv"), "w", encoding="utf-8", newline="\n") as f:
            f.write("".join(key))
        print(f"batch: {len(items)} characters ({sum(len(v) for v in pairs.values())} table pairs) in {len(range(0, len(items), BATCH_ROWS))} batches; written to {a.out}")
        return
    if a.cmd == "s1":
        pool = epool(single, words, mc, cc)
        keep = select_s1(rows, pool)
        held = {}
        if a.held:
            for n, line in enumerate(open(a.held, encoding="utf-8"), 1):
                p = line.rstrip("\n").split("\t")
                if line.strip() and not line.startswith("#"):
                    if len(p) != 3 or not re.fullmatch(r"G\d+", p[2]):
                        sys.exit(f"{a.held}:{n}: a --held row is 字<TAB>讀音<TAB>G<編號>")
                    held[(p[0], p[1])] = p[2]
        gate6 = [x for x in rows if x["tier"] in S1_TIERS and "A" not in x["class"] and x["char"] not in pool and "VARIANT_CLASS" in x["flags"]
                 and not {"NEW_SYL", "HAS_SINGLE_FLIP", "TOP_SINGLE"} & set(x["flags"])]
        for x in gate6:
            held.setdefault((x["char"], x["reading"]), "G6")
        unknown = set(held) - {(x["char"], x["reading"]) for x in keep + gate6}
        if unknown:
            sys.exit(f"--held names pairs that are not S1 candidates: {sorted(unknown)[:5]}")
        by = {(x["char"], x["reading"]): x for x in keep + gate6}
        caps = {}
        if a.cap:
            for n, line in enumerate(open(a.cap, encoding="utf-8"), 1):
                p = line.rstrip("\n").split("\t")
                if line.strip() and not line.startswith("#"):
                    if len(p) != 3 or not bo.REFILL_CAP.match(p[2]) or not math.isfinite(float(p[2])):
                        sys.exit(f"{a.cap}:{n}: a --cap row is 字<TAB>讀音<TAB>負小數")
                    caps[(p[0], p[1])] = p[2]
        if set(caps) - set(by) or set(caps) & set(held):
            sys.exit(f"--cap names pairs that are not taken S1 pairs: {sorted((set(caps) - set(by)) | (set(caps) & set(held)))[:5]}")
        sha = lambda f: hashlib.sha256(open(f, "rb").read()).hexdigest()
        head = ["# 補讀音表（docs/spec/lexicon-and-packs.md §2.15），CC0。欄位：種類、字或詞、讀音（音節以空白分隔）、政策、乾淨、依據、分數上限（G5 擠位保護，空白＝沒有）。由 tools/reading_refill_audit.py 產生與核對。",
                f"# input moedict-revised-json {sha(readings.MOEDICT)}", f"# input concised-zip {sha(bo.CONCISED)}",
                f"# input mcbpmf-data.txt {sha(bo.BASE)}", f"# input generator tools/reading_refill_audit.py {sha(os.path.abspath(__file__))}"]
        with open(a.out, "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(head) + "\n" + "".join(table_rows([x for x in keep if (x["char"], x["reading"]) not in held], caps=caps)))
            f.write("".join(f"char\t{c}\t{r}\theld\t{by[(c, r)]['clean']}\t{by[(c, r)]['evidence']} 閘門:{g}\t\n" for (c, r), g in sorted(held.items())))
        taken = [x for x in keep if (x["char"], x["reading"]) not in held]
        print(f"S1: {len(taken)} pairs of {len({x['char'] for x in taken})} characters taken, {len(held)} held by decoding gates (pool {len(pool)} characters left to S2); written to {a.out}")
        return
    write_candidates(rows, a.out)
    t = collections.Counter(x["tier"] for x in rows)
    print(f"{len(rows)} pairs of {len({x['char'] for x in rows})} characters; " + ", ".join(f"{k} {t[k]}" for k in sorted(t)) + f"; written to {a.out}")


if __name__ == "__main__":
    main()
