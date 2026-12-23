# 灰字訓練紀錄 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** 開發版在背景記下真實打字，並有腳本把紀錄轉成 `ghost-1.7b` 的訓練資料。

**Spec:** [設計文件](../specs/2026-12-24-ghost-typing-log-design.md)

## Global Constraints

- `make bundle`、發版與 CI 的產物沒有這個功能，也沒有寫檔的程式碼。
- 檔案工作不在主執行緒；日誌只有數字。
- 測試只用虛構內容與暫存資料夾，不讀使用者的 container。
- 不安裝、不停掉使用中的開發版；不用 `final.json`。
- 每個任務先寫會失敗的測試，審過就用 `ai-commit` 提交。

### Task 1：草稿與殼的接點

檔案：`macos/Sources/ShanjieKit/TypingLog.swift`、`Shell.swift`、`Learning.swift`；測試 `TypingLogTests.swift`。

測試：Enter 送出得到一筆（前文、畫面、灰字、`at`）；Tab 接受與退字後的 `text`；沒接受時 `at` 之後是實際打的字；灰字沒地方畫就不算顯示；畫面到了重問只留一筆；灰字關著仍記；Esc 不記；兩次組字接得起來；換 App 後 `s` 不同；安全輸入在開始前、途中、送出時生效都不記；密碼管理器與空 bundle ID 不記；純英文、英文模式直通、長 ASCII 不記，前文的長 ASCII 截掉；開關關著不記，途中關掉丟草稿；自動送出一段時分成兩筆。

### Task 2：檔案

檔案：`macos/Sources/ShanjieKit/TypingLogFiles.swift`；測試 `TypingLogFilesTests.swift`。

測試：權限、不備份、一行一筆；重開後計數正確；90 天的界線、未來日期、只剩開關關著也會過期；上限從最舊的刪起、只剩今天就停；寫不進去（資料夾唯讀、檔案是 symlink）不影響之後；殘行之後的新行完整；全部刪除清掉所有檔案與排隊中的寫入、刪不掉回報失敗；`append` 立刻返回。

### Task 3：設定、關於頁與組建

檔案：`SettingsProtocol.swift`、`SettingsModel.swift`、`Settings.swift`、`SettingsViews.swift`、`ModelList.swift`、`SettingsLauncher.swift`、`main.swift`、`scripts/build-app.sh`、`scripts/check-app.sh`、`scripts/spike-screen.sh`；測試 `SettingsProtocolTests`、`TypingLogTests`、`ModelListTests`。

檢查：沒有 `SHANJIE_TYPING_LOG` 的 release 執行檔找不到紀錄資料夾的名稱，有旗標的找得到。

### Task 4：轉換腳本

檔案：`poc/ghost-llm/train/fromlog.py`、`build.py`（`main()` 只在直接執行時跑、`pyarrow` 用到才載入、把續寫的切法拿出來共用）；測試 `poc/ghost-llm/train/test_fromlog.py`（假的斷詞，不需要 jieba）。

測試：接受與沒接受的答案、跨兩筆接回、不該接的不接、畫面去角括號且和 `fmt.py` 組得出相同提示、去重、訓練與驗證不重疊且重跑相同、殘行略過、輸出權限。

### Task 5：文件與驗收

`privacy.md` §1、§2、§3、§12，`models.md` §1.4、§15，`macos-shell.md` §9、§10，`CONTRIBUTING.md`，`poc/ghost-llm/README.md`。全套 Swift 測試、GhostModel 測試、`make bundle` 與 `spike-screen.sh build`、`appcheck.py` 跑 `quality.json` 和先前的數字比。
