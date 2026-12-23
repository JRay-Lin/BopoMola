"""把輸入法的灰字訓練紀錄轉成和 build.py 相同格式的 train.jsonl 與 valid.jsonl。
python fromlog.py [紀錄資料夾] [輸出資料夾]
紀錄的格式與不收的東西：docs/superpowers/specs/2026-12-24-ghost-typing-log-design.md。只印數字。"""
import fcntl
import hashlib
import json
import os
import plistlib
import random
import re
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path

import jieba

from build import PUNC, banned, take

HERE = Path(__file__).resolve().parent.parent
LOG = Path.home() / "Library/Containers/com.nyanako.inputmethod.shanjie.dev/Data/Library/Application Support/shanjie-typing-log"
DAYS, GAP, PER_RECORD = 90, 300, 4
# 簡體輸出開著時，前文是簡體、送出的字是繁體，兜在一起會教壞模型。
SIMPLIFIED = re.compile("[们说这时间对会后发现还没样吗让开东车长门问见觉应该总经过]")


def valid(r):
    def has(o, kinds):
        return isinstance(o, dict) and all(type(o.get(k)) is t for k, t in kinds.items())

    return (has(r, {"v": int, "t": int, "run": str, "s": int, "left": str, "text": str, "screens": list, "asks": list}) and r["v"] == 1
            and all(type(s) is str for s in r["screens"])
            and all(has(a, {"at": int}) and 0 <= a["at"] <= len(r["text"]) and type(a.get("ghost")) in (str, type(None))
                    and (a.get("scr") is None or type(a["scr"]) is int and 0 <= a["scr"] < len(r["screens"])) for a in r["asks"]))


def read(folder, now):
    """(紀錄, 有取到紀錄的來源檔與當時的大小)。過期、未來日期與不完整的行不取。
    來源檔開著交出去：開著時 inode 不會被重建的同名檔重用。"""
    out, sources, today = [], {}, int(now) // 86400
    for p in sorted(Path(folder).glob("*.jsonl")):
        f, before = open(p, encoding="utf-8", errors="replace"), len(out)
        size = os.fstat(f.fileno()).st_size
        for l in f:
            try:
                r = json.loads(l) if l.endswith("\n") else None
            except ValueError:
                continue
            if valid(r) and today - DAYS < r["t"] // 86400 <= today:
                out.append(r)
        if len(out) > before:
            sources[p] = (f, size)
        else:
            f.close()
    return out, sources


def bare(s):
    return re.sub(r"\s", "", s)


def follows(a, b):
    """b 是不是接在 a 後面打的：同一段輸入，而且 b 的前文就是 a 打完的樣子。"""
    left = bare(b["left"])
    return (a["run"], a["s"]) == (b["run"], b["s"]) and 0 <= b["t"] - a["t"] <= GAP and len(left) >= 4 and bare(a["left"] + a["text"]).endswith(left)


def rows(r, more, R):
    """一筆紀錄的訓練列；more 是接在後面打的字。答案一律是實際打的字。"""
    left, text = r["left"], r["text"]
    full, asks, inside = text + more, r["asks"], set()
    shown, last = {}, {}
    for a in asks:
        last[a["at"]] = a
        n, ghost = a["at"], a.get("ghost") or ""
        if not ghost:
            continue
        kept = os.path.commonprefix([ghost, text[n:]]) if a.get("tab") else ""
        inside |= set(range(n + 1, n + len(kept)))
        shown[n] = ("灰字接受" if kept == ghost else "灰字沒接受", a)
    at, typed = 0, []
    for w in jieba.cut(full, HMM=False):
        if 0 < at <= len(text) and at not in shown and at not in inside:
            typed.append(at)
        at += len(w)
    pick = []
    for kind in ("灰字接受", "灰字沒接受"):
        some = [n for n, (k, _) in shown.items() if k == kind]
        pick += [(n, kind) for n in R.sample(some, len(some))]
    pick += [(n, "打字") for n in R.sample(typed, len(typed))]
    out = []
    for n, kind in pick:
        ctx = left + text[:n]
        # 不到 4 個字時不會問模型
        if len(ctx) < 4 or ctx[-1].isspace() or SIMPLIFIED.search(ctx) or n >= len(full) or full[n] in PUNC:
            continue
        cont = take(list(jieba.cut(full[n:], HMM=False)), 8)
        if not cont:
            continue
        near = shown[n][1] if n in shown else last.get(max((k for k in last if k <= n), default=-1), {})
        screen = r["screens"][near["scr"]] if near.get("scr") is not None else ""
        # 和 GhostWire.prompt 相同
        out.append({"kind": kind, "ctx": ctx, "cont": cont, "screen": screen.replace("<", "").replace(">", "")})
        if len(out) == PER_RECORD:
            break
    return out


def held(r):
    """這段輸入是不是留作驗證；只看代號，所以重跑與過期都不會換邊。"""
    return hashlib.sha256(f"{r['run']}:{r['s']}".encode()).digest()[0] % 10 == 0


def convert(records, ban=(set(), set())):
    keep_out = {c for c in ban[0] if len(c) >= 6} | ban[1]

    def clean(*texts):
        return not any(b in t for t in texts for b in keep_out)

    ok = [r for r in records if clean(r["left"] + r["text"], *r["screens"])]
    R, parts, seen, trained = random.Random(11), {"train": [], "valid": []}, set(), []
    for i, r in enumerate(ok):
        more, j = "", i
        while j + 1 < len(ok) and follows(ok[j], ok[j + 1]):
            j += 1
            more += ok[j]["text"]
        if not held(r):
            trained.append(r["left"] + r["text"])
        for x in rows(r, more, R):
            # 接上下一筆、去掉角括號之後再查一次題庫
            if (x["ctx"], x["cont"]) not in seen and clean(x["ctx"] + x["cont"], x["screen"]):
                seen.add((x["ctx"], x["cont"]))
                parts["valid" if held(r) else "train"].append(x)
    # 同一個畫面或同一段文字已經拿去訓練，就不能驗證
    texts, ctxs, screens = "\n".join(trained), {x["ctx"] for x in parts["train"]}, {x["screen"] for x in parts["train"]} - {""}
    parts["valid"] = [x for x in parts["valid"] if x["screen"] not in screens and x["ctx"] not in ctxs
                      and (x["ctx"][-12:] if len(x["ctx"]) >= 12 else x["ctx"] + x["cont"]) not in texts]
    R.shuffle(parts["train"])
    return parts


def intact(sources):
    """轉換途中按了「全部刪除」就停。"""
    for p, (f, size) in sources.items():
        try:
            same = os.path.samestat(p.stat(), os.fstat(f.fileno()))
        except FileNotFoundError:
            same = False
        if not same or os.fstat(f.fileno()).st_size < size:
            sys.exit("紀錄剛被刪除，沒有寫出。")


def main(log=LOG, out=HERE / "data/typing", now=None):
    log, out = Path(log), Path(out)
    if not log.is_dir():
        sys.exit("沒有紀錄。還沒打過字，或 macOS 沒有允許終端機讀取其他 App 的資料。")
    big = HERE / "data/raw/dict.txt.big"
    if big.exists():
        jieba.set_dictionary(str(big))
    records, sources = read(log, time.time() if now is None else now)
    parts = convert(records, banned(HERE / f for f in ("quality.json", "cases.json", "final.json")))
    out.mkdir(parents=True, exist_ok=True)
    out.chmod(0o700)
    # tmutil addexclusion 設的就是這個標記，但它要等十秒
    flag = plistlib.dumps("com.apple.backupd", fmt=plistlib.FMT_BINARY).hex()
    if sys.platform == "darwin" and subprocess.run(["xattr", "-wx", "com.apple.metadata:com_apple_backup_excludeItem", flag, str(out)], capture_output=True).returncode:
        sys.exit("設不了「不備份」，沒有寫出。")
    names = [out / f"{name}.jsonl" for name in parts]
    drafts = [p.with_suffix(".tmp") for p in names]
    # 同時只有一個轉換在寫這個資料夾；程序結束就放開
    lock = os.open(out, os.O_RDONLY)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(lock)
        sys.exit("另一個轉換正在寫，沒有寫出。")
    try:
        for draft, part in zip(drafts, parts.values()):
            draft.unlink(missing_ok=True)
            with open(os.open(draft, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as f:
                f.writelines(json.dumps(x, ensure_ascii=False) + "\n" for x in part)
        intact(sources)
        # 換上去之後再查一次：在這之前完成的「全部刪除」一定看得到。換到一半失敗也不留新舊混在一起的兩份
        try:
            for draft, name in zip(drafts, names):
                draft.replace(name)
            intact(sources)
        except BaseException:
            for name in names:
                try:
                    name.unlink(missing_ok=True)
                except OSError as e:
                    print("刪不掉", name.name, e.errno)
            raise
    finally:
        for draft in drafts:
            draft.unlink(missing_ok=True)
        os.close(lock)
        for f, _ in sources.values():
            f.close()
    for name, part in parts.items():
        print(name, len(part), dict(Counter(x["kind"] for x in part)))
    print(len(records), "筆紀錄")
    if not parts["valid"]:
        print("驗證是空的：紀錄還不夠多。")
    print("設定裡的「全部刪除」刪不到這裡轉出的檔案：刪了紀錄之後重跑一次，或自己刪掉輸出資料夾。")


if __name__ == "__main__":
    main(*sys.argv[1:3])
