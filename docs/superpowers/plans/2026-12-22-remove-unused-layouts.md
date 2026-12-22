# 移除倚天、雙拼、漢語拼音 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 只留標準注音排列，停止編譯 Linux 與 Windows，並讓 fork 能以正確的共同祖先合併 upstream。

**Architecture:** 三個依序落地的 PR。先接上 upstream 歷史，再縮小 workspace 與 CI，最後由外往內刪排列：macOS 先不再使用排列 API，核心才移除它們，每個 task 結束時都能編譯與測試。

**Tech Stack:** Rust 1.99.1、Swift（SwiftPM、Xcode 27）、GitHub Actions、Python 3。

**Spec:** [設計文件](../specs/2026-12-22-remove-unused-layouts-design.md)

## Global Constraints

- 標準鍵盤的行為不變；`eval/golden/` 零差異。
- 從 PR 2 起，`linux/`、`windows/` 相對於 PR 1 落地後的 `main` 零差異。
- 不改 `site/`、`docs/releases/`，也不改核心的平台 `cfg` 分支。
- 不移除詞包、簡體輸出、按鍵習慣 1 與 2、中英混打。
- C ABI：`layout` 只接受 `0`；`1`、`2`、`3` 回傳 `SHANJIE_ERR_INVALID`，編號不重用。
- 沙盒的 `user-selected.read-only` 權限保留。
- 不在本機執行正式 bundle ID 的組建或 `scripts/test-sandbox-migration.sh`。
- 不碰 `spike/ghost-text` 與 `codex/inline-next-word`。
- Commit 用 `ai-commit`。PR 只對 `JRay-Lin/BopoMola` 開，不對 upstream 開。

## 測試怎麼跑

所有檢查照跑，不減少次數。先編譯，再把獨立的部分平行執行：

1. **編譯（依序）**：`cargo build --release --locked -p core`、`cargo build --release --locked -p cli --bin shanjie-eval`、`cargo test --release --locked --no-run --message-format=json`、`swift build --build-tests --package-path macos --force-resolved-versions`（先做 `make build` 的 relink 檢查）。
2. **平行**：`make test-python`、`swift test --skip-build …`，以及直接執行第 1 步建好的 Rust 測試程式（工作目錄是各 crate 的根目錄）。Rust 最多同時 3 個程序，各設 `RUST_TEST_THREADS=4`（這台 Mac 有 15 核、48 GB）。這一步不再呼叫會改 `target/` 或清理 Swift 產物的指令；`test-python` 內部的 cargo 呼叫此時應該沒有東西要重編。
3. **單獨**：等第 2 步全部結束，再以 `--test-threads=1` 逐一執行 `rg -l 'key_budget|p95' core/tests cli/tests` 列出的檔案。`CandidateCellTests`、`LeftContextBenchTests` 也在這時單獨跑。
4. **doctest**：`cargo test --release --locked --doc`。
5. **核對涵蓋**：以「target＋測試名稱」為鍵，比對 `--list` 的清單與實際執行的清單，兩者必須是同一個集合且沒有重複；ignored 另外列出。`--lib`、binary 的 unit test 都算在內。

每組輸出寫到各自的 log，回報各自的結束碼。以下稱為「完整測試」。

## Review Focus

- 升級時存著 `layout=eten`、`flypy`、`pinyin`、空字串或亂碼：啟動成標準鍵盤，第一個字就能打（Task 4）。
- 存著 `punctLayout=pinyin`：逗號與括號照 Apple 注音輸出（Task 4）。
- 曾用拼音或雙拼學過的詞：檔案照常載入，標準鍵盤選得到，新學的詞寫得回去（Task 5）。
- 拿掉 `pattern` 參數後，長句與模糊音的解碼分數有細微改變：golden 必須逐位元組相同（Task 5）。
- 標準鍵盤的中英混打、單按 Shift 進英文：原本和雙拼共用的英文 run 仍然正常（Task 5）。

---

## PR 1：`chore/upstream-baseline`

### Task 1: 接上 upstream 歷史並跟上進度

**Files:** 由合併帶入，不手改。設計與計畫文件在合併之後 commit。

**Interfaces:**
- Produces: `main` 含有 upstream `0640d421`；PR 2、PR 3 從這裡開分支。

- [ ] **Step 1: 前置檢查**

```bash
git fetch origin && git fetch upstream
git switch -c chore/upstream-baseline origin/main
UP=0640d421a5fdb6886674361c101a55603031fa50
test "$(git rev-parse HEAD^{tree})" = "$(git rev-parse b428d42c^{tree})"
git merge-base --is-ancestor b428d42c "$UP"
```
Expected: 兩個檢查都是結束碼 0。不成立就停。

- [ ] **Step 2: 在合併前的 tree 跑完整測試，存成基準 log**。原本就失敗的項目記下名稱，之後只和它比較。
- [ ] **Step 3: 接上歷史** `git merge -s ours --no-edit b428d42c`。Expected: `git diff --quiet HEAD^1 HEAD`，且 `HEAD^2` 是 `b428d42c`。
- [ ] **Step 4: 合入固定的 SHA** `git merge --no-edit "$UP"`。Expected: 沒有衝突，且 `git diff --quiet "$UP" HEAD`。
- [ ] **Step 5: 跑完整測試**，與 Step 2 比較，不得有新失敗。這份 log 是 PR 2、PR 3 的基準；另存 `make bundle` 後主程式的位元組數。
- [ ] **Step 6: commit 設計與計畫文件，推送並開 PR**，說明必須用 merge commit。落地後確認 `git merge-base --is-ancestor "$UP" origin/main`。

---

## PR 2：`chore/mac-only-build`

### Task 2: 縮小 workspace 與本機測試

**Files:** Modify `Cargo.toml`、`Cargo.lock`、`Makefile`

- [ ] **Step 1:** `members = ["core", "cli"]`；`exclude` 為原 `members` 的其餘 11 項加上 `linux/settings`。註解說明這個 fork 只建 macOS。
- [ ] **Step 2:** 跑 `cargo metadata --format-version 1 --offline >/dev/null` 讓 Cargo 修剪 lock。Expected: `git diff Cargo.lock` 只有刪除，沒有版本變動；之後 `cargo metadata --locked --offline` 成功。
- [ ] **Step 3:** `Makefile` 的 `test-python` 拿掉 `test_sign_windows_workflow.py`、`test_linux_release_workflow.py` 兩行與其註解。
- [ ] **Step 4:** 跑完整測試。Expected: 相對基準只少了 Linux、Windows crate 與這兩個 Python 測試檔；`python3 -m unittest tools/test_bench.py` 通過。
- [ ] **Step 5:** 先不 commit，和 Task 3 放同一個 commit：CI 還點名這些套件時，workspace 不能先少掉它們。

### Task 3: 關閉 Linux 與 Windows 的 workflow

**Files:** Modify `.github/workflows/{ci,linux-packages,release}.yml`、`docs/spec/release-and-ci.md`、`CONTRIBUTING.md`

- [ ] **Step 1: `ci.yml`** 下列 job 的 `if` 改成 `false`，原條件留在註解：`linux-engine`、`linux-fcitx5-old`、`linux-settings-old`、`windows`、`windows-tests`、`windows-crates`、`windows-release-ids`、`windows-msi`、`rowstats`。
- [ ] **Step 2: `ci.yml`** 下列 step 加 `if: false`：`debug` 的「Tests (debug, Windows wire format)」、「Tests (release, Windows crates)」、「Evaluation CLI (release)」、「Evaluation rowstats…」與上傳 `rowstats-linux`；`python` 的 Windows 簽章與 Linux 發版測試。`debug` 的 job 條件拿掉 `win`。
- [ ] **Step 3: `linux-packages.yml`** 移除 `push`、`pull_request` 觸發，每個 job 設 `if: false`。
- [ ] **Step 4: `release.yml`** 名稱含 `linux`、`windows` 的 job 與 `build-jsign` 設 `if: false`。`publish` 不改，會因相依 job 跳過而跳過。確認 `verify-live-publish` 及其他帶 `!cancelled()` 或 `always()` 的 job 在 `publish` 跳過時不會執行。
- [ ] **Step 5: 驗證** 三個檔能以 YAML 解析。寫一次性腳本列出「沒有被關閉、但 `needs` 指向已關閉 job」的 job，只能有因此跳過的發布類 job。macOS 的 `build`、`sign` 仍會執行，驗收標準是「沒有 publish」。跑 `scripts/test-ci-changes.sh`、`scripts/test-ci-shard.sh`。
- [ ] **Step 6: 文件** 寫明這個 fork 只編譯與測試 macOS、`core`、`cli`，且推 `v*` tag 不會發布 Release。
- [ ] **Step 7:** 確認 `git diff --quiet origin/main -- linux windows`，commit，開 PR。

---

## PR 3：`feat/remove-unused-layouts`

分支先快轉到 PR 2 落地後的 `main`。

### Task 4: macOS 只用標準鍵盤

**Files:**
- Delete: `macos/Sources/ShanjieKit/ShuangpinStore.swift`、`macos/Tests/ShanjieKitTests/{ShuangpinTests,FlypyShellTests,PinyinShellTests}.swift`
- Modify: `ShanjieKit/{Shell,Core,Settings,SettingsPipe,Learning}.swift`、`ShanjieSettingsKit/{Values,SettingsModel,SettingsProtocol,MenuText}.swift`、`ShanjieSettings/{SettingsViews,main}.swift`、`Shanjie/{main,InputController,SettingsLauncher}.swift`、`ShanjieInstall/{Registration,InstallerFlow}.swift`、`ShanjieInstaller/main.swift` 與對應測試

**Interfaces:**
- Produces: Swift 不再引用 `shanjie_*shuangpin*`，建立引擎時一律傳 `layout = 0`；沒有 `InputMode` 型別。

- [ ] **Step 1: 寫失敗的測試**
  - `testStoredLayoutsAllStartStandard`：用測試的 UserDefaults 網域寫入 `eten`、`flypy`、`pinyin`、空字串、`garbage`，各自建立 `Shell` 並送 `s`、`u`、`3`，斷言組字區是 `你`。
  - `testStoredPinyinPunctuationFallsBackToApple`：`PunctLayout(stored: "pinyin") == .apple`，且送給引擎的標點排列是 `0`。
  - `testMenuHasNoLayoutItems`：選單標題不含「標準鍵盤」「倚天鍵盤」「雙拼」「漢語拼音」。
  - `testLayoutCommandsAreRejected`：`SettingsCommand.decode` 對 `layout`、`shuangpinScheme`、`importShuangpin`、`cancelShuangpinImport`、`resetShuangpinScheme` 都失敗。
- [ ] **Step 2:** 照 `make test-swift` 的前置步驟建置後，跑 `swift test --package-path macos --force-resolved-versions --filter <名稱>`。Expected: `eten`、`flypy`、`pinyin` 的案例與後三個測試 FAIL；空字串與 `garbage` 現在就 PASS，屬於守護案例。
- [ ] **Step 3: 移除 `InputMode`** 與選單、設定頁、設定協定、`LayoutStore.layout`、換排列時重建引擎的路徑。`…Enabled` 條件代入 `mode == .standard` 化簡，恆真的屬性連同 `.disabled` 一起拿掉。
- [ ] **Step 4: 移除雙拼方案** 的儲存、匯入、檔案面板與文案；移除 `PunctLayout.pinyin`。使用者已匯入的檔案不刪。
- [ ] **Step 5: 安裝程式** 移除 `carriesOverEten`、`carryOverEten` 與 `InstallerFlow` 等待落盤的步驟。保留停用 `.standard`、`.eten` 舊 TIS 模式的程式與測試。
- [ ] **Step 6: 混合的測試檔** 只刪排列專屬案例，標準鍵盤的斷言不改。
- [ ] **Step 7:** 跑 `make test-swift` 與 `make test-swift-timing`。兩者共用 Cargo 與 `macos/.build` 的產物，必須依序跑。Expected: 沒有新失敗。
- [ ] **Step 8:** Commit。

### Task 5: 核心的公開介面只接受標準鍵盤

**Files:** Modify `core/src/ffi.rs`、`core/src/engine.rs`（`set_punct_layout`、`Layout`）、`core/include/shanjie.h`、`core/tests/c/abi_smoke.c`；Delete `core/tests/{engine_flypy,pinyin_compose,pinyin_learn,pattern_engine}.rs`、`core/src/{pattern.rs,flypy/,pinyin/,engine/pinyin_mode.rs}`

**Interfaces:**
- Consumes: Task 4，Swift 不再引用被移除的函式。
- Produces: `pub enum Layout { Standard }`；`shanjie_engine_new*` 的簽名不變。

- [ ] **Step 0: 學習資料的守護測試**（`engine_learn.rs`）`a_store_written_before_the_layout_removal_loads`：在刪除前的程式上，用標準鍵盤、雙拼、拼音各學一個合成的詞，把產出的檔案存成 `core/tests/fixtures/` 的 fixture。測試載入它，斷言標準鍵盤的候選含這三個詞，再學一個新詞後可以存檔並重新載入。先跑一次，Expected: PASS；刪除後必須仍然 PASS。
- [ ] **Step 1: 寫失敗的測試**（`ffi.rs`）
  - `removed_layouts_are_invalid`：`shanjie_engine_new`、`shanjie_engine_new_packs`、`shanjie_engine_new_shared` 傳 `1`、`2`、`3`、`4`，先把 `out` 設成非 NULL 的哨兵值，斷言回傳 `SHANJIE_ERR_INVALID` 且 `out` 為 NULL。
  - `punct_layout_3_is_rejected_and_keeps_the_current_one`：先設 `1`，再傳 `3` 得到 `SHANJIE_ERR_INVALID`；從空組字區送字元鍵 `'` 加 Shift modifier，輸出仍是 `；`。
- [ ] **Step 2:** `cargo test --release --locked -p core --lib ffi::`。Expected: 兩個新測試 FAIL。
- [ ] **Step 3:** 移除三個 enum 成員、倚天鍵位表、標點排列 `3`、雙拼 FFI 與標頭的 `SHANJIE_SHUANGPIN_*`。`match layout` 逐處只留標準分支，`Standard | Eten` 的內容保留。
- [ ] **Step 4:** 刪除上列模組與測試檔，並讓編譯通過：同一次移除 `engine.rs`、`lm.rs`、`lib.rs`、`mixed.rs`、`predict.rs` 與 `learn.rs` 對它們的引用。`learn.rs` 移除 `reading_firsts`、`by_first`、`matching_readings` 與維護它們的程式；`by_last_han`、`sentence_end` 供 `context_records` 使用，**保留**。`lm.rs` 的共用解碼移除 `pattern: Option<…>` 參數，只留 `None` 的行為，並移除無聲調解碼與它的快取。英文 run、ASCII 狀態與 `mixed-words.tsv` 的標準路徑保留。
- [ ] **Step 5:** 混合的測試檔只刪排列專屬案例。逐檔核對刪掉的 `#[test]` 都只針對被移除的排列；同時測兩種排列的迴圈改成只測 `Standard`。
- [ ] **Step 6:** 跑 `cargo test --release --locked -p core -p cli`（照「測試怎麼跑」分組）與 `ci.yml`「C header smoke test」的指令。Expected: 新測試與 Step 0 PASS。
- [ ] 同一個 commit 前再跑 `make test-golden` 與 `make test-swift`，且 `git diff --quiet origin/main -- eval/golden`。
- [ ] **Step 7:** Commit。

### Task 6: 清掉共用流程裡的殘留

**Files:** Modify `core/src/{learn,lm,lib,predict,mixed,engine}.rs`、`scripts/ci-shards.tsv`（若有對應列）

- [ ] **Step 1:** `rg -n -i 'flypy|shuangpin|toneless|pattern::|Layout::(Eten|Pinyin)|KEYS_ETEN' core cli macos`。剩下的每一筆都要能說明用途，否則移除。`pub` 項目逐一查引用，`cargo build --release -p core -p cli --all-targets` 不得有新警告。
- [ ] **Step 2:** 跑完整測試、`make test-golden`、`make test-rust-mapped`、`scripts/ci-shard.sh --check-matrix`（參數照 `ci.yml` 的用法）。Expected: 沒有新失敗，`git diff --quiet origin/main -- eval/golden`。
- [ ] **Step 3:** Commit。

### Task 7: 文件、授權與最後驗收

**Files:** Delete `docs/spec/pinyin.md`、`LICENSES/BopoMola-pinyin-Apache-2.0.txt`；Modify `scripts/bundled-data.txt`（若有列入）、`README.md`、`README.en.md`、`docs/spec/{keys-and-composition,macos-shell,c-abi,decoder,english-mixed,prediction,learning,privacy,install-and-update,semantic-rerank}.md`

- [ ] **Step 1:** 確認改作自 BopoMola-pinyin 的四處程式都已移除，再刪授權檔與它在打包、檢查清單裡的項目。有殘留就保留授權檔。
- [ ] **Step 2:** 更新文件；指向 `pinyin.md` 的連結全部清掉。`linux.md`、`windows-tip.md` 描述未編譯的平台，不改。
- [ ] **Step 3:** 跑完整測試、`make selftest-bundled`、`make bundle`、`scripts/test-install-ime.sh`，以及對開發版 ID 執行的 `scripts/check-app.sh`。會寫同一個 `build/` 或 `target/` 的依序跑，其餘平行。
- [ ] **Step 4:** 比較主程式大小與 Task 1 Step 5 的基準，記在 PR 說明。
- [ ] **Step 5:** 請 Codex 唯讀審整個分支的 diff，處理意見後 commit、開 PR。
- [ ] **Step 6:** CI 的 `shell` job 若跑到 sandbox migration，記錄結果；若被既有失敗擋住，就明說沒有驗證。
- [ ] **Step 7:** 安裝開發版前先告知使用者，由使用者實際打字確認。
