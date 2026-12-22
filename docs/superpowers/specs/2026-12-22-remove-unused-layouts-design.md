# 移除倚天、雙拼、漢語拼音：設計

狀態：使用者已於 2026-12-22 核可，Codex 已審。「決定」標明是使用者選的，還是設計者的判斷。

## 1. 目的

這個 fork 只有維護者自己用，只在 macOS 上打標準注音鍵盤。移除用不到的排列，讓選單、設定與程式碼變精簡，同時保留合併 upstream 的能力。

**目標**

- 倚天、雙拼、漢語拼音從 macOS 介面與 Rust 核心完全消失，標準鍵盤的行為一個字都不變。
- `linux/`、`windows/` 不再由這個 fork 編譯或測試，檔案原封不動。
- 之後合併 upstream 時，git 以正確的共同祖先計算差異。

**不做**

- 不移除沒有點名的功能（詞包、簡體輸出、按鍵習慣 1 與 2、中英混打等）。
- 不改 `site/`、`docs/releases/`，也不改核心裡的 `cfg(windows)`、`cfg(linux)` 分支。
- 不修這個 fork 原本就失敗的 CI（§6），也不另外建立只有 macOS 的發版流程。

**算失敗的情況**：標準鍵盤的候選、解碼、學習或 golden 有任何改變；舊偏好讓輸入法無法啟動；學習資料遺失。

**預期效益**：主要是精簡。app 約 308 MB，幾乎都是詞庫與模型；三種排列的機器碼由靜態庫的符號粗估約 0.8 MB。它們的索引用到才建立，所以標準鍵盤不會變快。

## 2. 考慮過的做法

| 題目 | 做法 | 取捨 | 結果 |
|---|---|---|---|
| 排列刪到哪一層 | 只清 macOS | 合併衝突少，核心留著用不到的程式碼 | 設計者原本建議 |
| | **連核心一起刪** | 最精簡；`engine.rs` 等檔案日後合併較常衝突 | **使用者選** |
| | 只藏選項 | 改動最少，macOS 留下死碼 | 不採用 |
| `linux/`、`windows/` | **留著，不編譯** | 資料夾沒有 fork 的改動，所以合併不衝突；但在 fork 裡編不過 | **使用者選** |
| | 整個刪掉 | upstream 每次改到都衝突，新檔會跑回來；Mac 版不會變小 | 不採用 |
| | 跟著核心改 | 兩個平台仍可用，工作量與衝突最多 | 不採用 |

## 3. 工作順序

三個各自獨立的 PR，依序進行：

```mermaid
flowchart LR
  A["PR 1<br/>修合併基準、跟上 upstream"] --> B["PR 2<br/>停止編譯 Linux、Windows"]
  B --> C["PR 3<br/>移除三種排列"]
```

PR 2 必須先於 PR 3：核心刪掉排列後，`linux/`、`windows/` 就編不過。

### 3.1 PR 1：修合併基準（使用者決定要修）

`main`（`5a80dd99`）與 upstream 的 `b428d42c` 內容完全相同，但兩邊歷史不同，merge-base 停在 11 月 9 日，直接合併有 144 個衝突。

1. 更新遠端 refs，從當時的 `origin/main` 開乾淨的分支，並記下要合併的 upstream SHA。
2. 確認 `HEAD` 與 `b428d42c` 的 tree 相同，且 `b428d42c` 是該 upstream SHA 的祖先。任一項不成立就停下來重新評估。
3. `git merge -s ours b428d42c`：只接上歷史。合併後確認 tree 沒變、第二個 parent 正確。
4. `git merge <upstream SHA>`：帶入之後的 68 個 commit。以 `b428d42c` 為基準的模擬合併沒有衝突。**設計者的判斷**：趁刪除前跟上，之後就不必在刪過的檔案上合這一批。
5. PR 必須用 merge commit 合併，squash 或 rebase 等於沒修。落地後確認該 upstream SHA 是 `origin/main` 的祖先。

PR 2、PR 3 以 PR 1 落地後的內容為基準，重新盤點 workspace、workflow 與測試結果。

### 3.2 PR 2：停止編譯 Linux 與 Windows

- `Cargo.toml`：`members` 只留 `core`、`cli`；其餘移到 `exclude`，保留原有的 `linux/settings`。`Cargo.lock` 以現有檔案增量更新，留下的套件版本不變。
- `ci.yml` 關掉的 job：`linux-engine`、`linux-fcitx5-old`、`linux-settings-old`、`windows`、`windows-tests`、`windows-crates`、`windows-release-ids`、`windows-msi`、`rowstats`。
- `ci.yml` 關掉的步驟：`debug` 裡的 Windows crate 測試與只供 `rowstats` 比對的步驟、`python` 裡的 Windows 簽章與 Linux 發版測試。在 Ubuntu 上測 `core`、`cli` 的 job 保留。
- 關閉方式用 `if: false`，不刪 job 內容，讓合併時的差異最小。
- `linux-packages.yml`：拿掉 `push`、`pull_request` 觸發，其 job 也關閉，手動觸發不會建置。
- `release.yml`：關掉 Windows 與 Linux 的建置 job。依賴它們的簽章與 `publish` 會跟著跳過，所以推 `v*` tag 不會發布 Release；macOS 的建置 job 不改。
- `Makefile`：`test-python` 不再跑 `test_sign_windows_workflow.py`、`test_linux_release_workflow.py`，檔案保留。
- `docs/spec/release-and-ci.md`、`CONTRIBUTING.md` 說明這個 fork 只編譯與測試 macOS、`core` 與 `cli`；`linux.md`、`windows-tip.md` 不改。
- `tools/bench.py` 匯出 `linux/`、`windows/` 的行為保留，量測舊版本時需要。
- 驗收：從這個 PR 起，`linux/`、`windows/` 相對於 PR 1 零差異。

### 3.3 PR 3：移除三種排列

**核心**

- 刪除 `core/src/flypy/`、`core/src/pinyin/`、`core/src/engine/pinyin_mode.rs`、`core/src/pattern.rs`。
- 刪除 `engine.rs`、`lm.rs`、`lib.rs`、`predict.rs`、`learn.rs`、`mixed.rs` 裡只供它們使用的程式：倚天鍵位表、無聲調與模式解碼、相關快取與索引。
- `learn.rs` 的拼音索引（`reading_firsts`、`by_first`、`matching_readings`）嵌在共用的學習流程裡，要逐處拆掉，保留讀音索引、上下文索引與紀錄格式。
- `lm.rs` 的共用解碼移除 `pattern` 參數與它的分支，標準路徑的計分與長度條件不變。
- `Layout` enum 保留，只剩 `Standard`。**設計者的判斷**：留著型別與參數，呼叫端的差異較小，合併較容易。
- 標點排列 `3`（拼音／雙拼用）移除；`0`、`1`、`2` 不變。

**C ABI**

- 建立引擎的函式保留 `layout` 參數；`0` 是標準，`1`、`2`、`3` 改回傳既有的 `SHANJIE_ERR_INVALID`。編號不重用。
- `set_punct_layout` 傳 `3` 同樣回傳無效。
- 公開標頭 `core/include/shanjie.h` 的編號、宣告與說明同步更新。
- 移除 `shanjie_shuangpin_validate`、`shanjie_engine_set_shuangpin_scheme`、`shanjie_engine_set_shuangpin_custom` 與 `SHANJIE_SHUANGPIN_*`。

**macOS**

- 選單移除排列項目；設定頁移除「鍵盤排列」與雙拼方案區塊。只剩一種排列，不顯示只有一個選項的選單。
- 移除 `InputMode`、`ShuangpinStore.swift`、方案匯入、設定程式對應的指令，以及「拼音／雙拼」標點選項與說明文字。只看排列的 `…Enabled` 條件化簡成標準鍵盤的結果。
- 安裝程式不再把舊版的倚天設定帶過來：`Registration` 與 `InstallerFlow` 兩條路徑的寫入、等待落盤和專用測試都移除。停用舊輸入模式的邏輯與測試保留。
- 沙盒的 `user-selected.read-only` 權限**先保留**（設計者的判斷）：它寫在建置、檢查與發版共五處，另外處理較安全。

**文件與授權**：刪 `docs/spec/pinyin.md`，更新其餘 spec 與 README 的排列說明。改作自 BopoMola-pinyin 的程式全部移除後，拿掉它的授權檔與打包清單中的項目；仍有殘留就保留。

## 4. 偏好與資料

- 存過 `eten`、`flypy`、`pinyin` 或任何未知值時，一律使用標準鍵盤，不報錯、不跳通知。App 不再讀寫 `layout`，舊值留著無害。
- `punctLayout = pinyin` 退回 `apple`，由現有的未知值規則處理。
- 已匯入的雙拼方案檔不主動刪除，只是不再讀取。
- 學習資料格式不變，也不清除。既有紀錄以帶聲調的注音為鍵，標準鍵盤照常使用。

這台 Mac 的正式版與開發版偏好裡都沒有這些值，所以升級不會改變目前的使用方式。

## 5. 不可誤刪

| 項目 | 原因 |
|---|---|
| `FUZZY_SOUND`、`FUZZY_ADJACENT`、單一注音打錯 | 標準鍵盤使用；`effective_fuzzy_for` 對標準回傳原值 |
| 組字上限、固定前段、候選窗 | 四種排列共用 |
| `Standard \| Eten` 這類分支 | 內容是標準鍵盤的行為，只刪 `Eten` 這個條件 |
| 英文 run、ASCII 狀態、`mixed-words.tsv` | 標準鍵盤的中英混打也使用，只刪雙拼入口 |
| `tools/readings.py` 的拼音轉注音 | 建詞庫的工具，與輸入排列無關 |

判斷準則：從標準鍵盤的路徑走不到，才刪。編譯器的 dead code 警告是線索，不是唯一依據，`pub` 項目要另外查引用。

## 6. 驗證

- 只測被移除排列的測試檔整個刪；混合的測試只刪那幾個案例，標準鍵盤的斷言不改。
- 新增測試：三個舊排列值與未知值都能啟動成標準鍵盤；舊的 `punctLayout = pinyin` 會套用 `apple`。
- C ABI 的 `new`、`new_packs`、`new_shared` 傳 `1`、`2`、`3` 都回傳 `SHANJIE_ERR_INVALID`，且 `*out` 為 NULL；標點排列 `3` 被拒絕後，原本的排列不變。
- `scripts/test-sandbox-migration.sh` 保留 `layout=eten` 的資料：它驗證舊偏好有搬進容器，和退回標準鍵盤不衝突。這個腳本只能在 CI 跑，要看 CI 的 `shell` job。
- 刪除整個測試檔時，同步清掉 `scripts/ci-shards.tsv` 的對應列，再跑 `scripts/ci-shard.sh --check-matrix`。
- `eval/golden/` 不得更新。golden 有變就代表刪錯了。
- 每個 PR 跑 `make test`；PR 3 另跑 `make test-rust-mapped`、`make selftest-bundled`、`make bundle` 與 `check-app.sh`，並記錄刪除前後的主程式大小。
- 最後裝開發版，由使用者實際打字確認。

**已知現況**：fork 的 `main` 最近一次 CI 已經有多個 job 失敗，也沒有 `release` 環境。所以以本機測試為準，並和刪除前的基準比較。如果 `shell` job 仍因既有問題失敗，就明說 sandbox migration 沒有驗證到。

## 7. 之後合併 upstream

- `linux/`、`windows/` 沒有 fork 的改動，會直接合併。
- 核心與 macOS 的衝突照 §5 的準則處理：標準鍵盤的改動收下，三種排列的改動捨棄。
- 已刪除的檔案若被 upstream 修改，維持刪除；upstream 為三種排列新增的檔案也刪掉。
- 建議開啟 `git rerere`，重複的衝突可自動套用上次的解法。

## 8. 和其他分支的順序

- `spike/ghost-text` 也改 `Shell.swift`，這項工作不碰它。先完成的先合併，另一邊再跟上 `main`。
- `origin/codex/inline-next-word` 尚未合併，改到 `engine.rs`、`Shell.swift` 與 `windows/`。使用者決定先不管它，分支原樣保留；日後要用時再跟上 `main`。

## 9. 留給實作者

刪除的 commit 切法、內部函式的整併，以及測試案例的位置。
