# 契約草稿：Windows 取回語意校正與預測列結果的輪詢調密（WIN-POLL-1）

狀態：送審中（2026-12-06，修訂一：測試改寫、預測列終點、PendingKey）。讀的樹：公開 `origin/main` `11c09b71`。標〔推〕的沒有量過。
級別：程式（只改 `windows/`，不受發版凍結擋）。

## 0. 起點

- 語意校正與預測列在 host 的背景執行緒算，TIP 只能輪詢取回：`windows/tip/src/poll.rs` 的 `TICK_MS = 30`，計時器由 `tip.rs` 用 `SetTimer(None, 0, poll::TICK_MS, poll_timer)` 開。
- 計時器只在有東西等著時才開（按鍵回覆帶 pending 旗標後 `WINDOW_MS = 600` ms 內），所以調密不會讓閒置時多醒。
- 每個 tick 只要求一次非同步 edit session，session 裡才送 `Poll`（期限 `POLL_MS = 40`）並寫回。
- 同一個計時器（`tip.rs` 的 `SetTimer(None, 0, poll::TICK_MS, …)`）也驅動 PendingKey 的回收路徑：每個 tick 呼叫 `client::peek_pending_key()`，必要時要求 `pending_key_session`（`tip.rs` PendingKey 分支、`poll.rs` 的對應段）。調密之後這條路徑跟著每 tick 執行。
- 預測列的結果不改組字（`WriteOutcome::Unchanged`）：edit session 的 `on_snapshot` → `schedule_poll_action` 再開一個 `SetTimer(USER_TIMER_MINIMUM)`（`present_timer`），由 `apply_row_action`／`cand::present_ui` 才把列顯示出來。
- 〔推〕30 ms 的計時器在 15.6 ms 的系統節拍下實際是 31 或 47 ms 一跳；結果算好到換上平均多等約 16–23 ms。**這個數字沒有量過**，本片第一步就是量它。

## 1. 要做到什麼

1. 加計時事件（`timing` feature，出貨不帶）：host 記「重排算完」「預測算完」的時刻，TIP 記使用者看得到結果的時刻，判讀時算「算完 → 看得到」的差。兩個終點：重排＝結果寫回文件（沿用既有事件 73，對 host 的事件 75）；預測列＝`cand::present_ui` 顯示完那一列（經過 `present_timer` 那一跳之後；可沿用 `EV_CAND_UPDATE(66)` 的結束，加一個欄位標明是輪詢路徑）。`present_timer` 那一跳不受這片影響，算在量到的區間裡。兩個行程用同一個時鐘（QPC，`timing.rs` 開頭已說明）；事件編號、欄位與程式行號寫進 `tip/src/timing.rs` 的說明與 PR 說明。
2. `TICK_MS` 從 30 改成 `USER_TIMER_MINIMUM`（10）。〔推〕實際每個系統節拍（約 15.6 ms）一跳。
3. PendingKey 回收路徑跟著調密（peek 與要求 session 變成約每 10–16 ms 一次），不另外保留 30 ms。
4. `poll.rs` 的單元測試改成不依賴 `TICK_MS` 的寫法：模擬器的 tick 長度改成參數或以時間判斷，每個斷言的原意逐條列在 PR 說明、意思不變，同一組測試在 tick 30 與 10 都通過。
5. 其他不變：`WINDOW_MS`、`POLL_MS`、`INERTIA_MS`、`PENDING_KEY_WINDOW_MS`、`Poller` 的啟停規則、`Late` 的丟棄規則、協定。

實作前要核對並寫進 PR 說明的三件事（讀程式，不用量）：
- 上一個 tick 要求的 edit session 還沒執行時，下一個 tick 會不會再要求一次（會的話要不要擋）。
- `POLL_MS`（40）大於新的 tick：一次輪詢還沒回來時下一個 tick 的行為。
- 依賴 tick 次數（不是時間）的邏輯有沒有：有的話改成依時間。

## 2. 怎麼看到它有效（誰看）

main 在 188 的測試 VM（Win10、Win11 各一台，一次只跑一台，主機不跑別的工作）用 timing 建置，改前（只含第 1 項的事件）與改後各量，同一輪交錯；維護者看研究紀錄的數字。輸入：打字測驗的句子，鍵距 100 ms 與 300 ms，記事本與一個 Chromium 類客戶端，每格至少 600 鍵、3 輪。量測驅動照規則存成檔、送 fresh verifier、驅動 VM 的部分逐鍵拼出字串。

## 3. 驗收

1. 「算完 → 看得到」的中位數：改後比改前少 ≥ 8 ms（重排、預測列各自判；兩台 VM、兩種鍵距都成立）。p95 不變差（改後 ≤ 改前 + 2 ms）。
2. 按鍵路徑不變差：`EV_KEY(3)` 的 p50／p95 改後 ≤ 改前 × 1.05（同一輪交錯）。
3. 輪詢次數：每鍵平均 `EV_POLL(72)` 次數照報；`Asked::TimedOut` 與 `Failed` 的次數改後不多於改前。
4. 行為相同：同一份按鍵序列，改前改後最後送出的文字逐字相同；改寫後的 `poll.rs` 單元測試（第 1 節第 4 項）在 tick 30 與 10 都全過，既有的 PendingKey 單元測試全過。
5. PendingKey：VM 上讓 host 逾時一次（同一個做法改前改後各跑），事件 81 的順序與最後送出的文字改前改後相同。
6. 閒置時不多醒：組字結束 1 秒後沒有 `EV_POLL` 事件（改前改後都是 0）。
7. 耗電與整機負載沒量，PR 說明寫明沒量。

## 4. 停止條件

- 第 1 項量出來改前的「算完 → 看得到」中位數 < 8 ms：〔推〕不成立，停，把數字報回，不改 `TICK_MS`。
- 驗收 2 不過（按鍵變慢）：停，報數字。
- 核對出 tick 重入會造成重複寫回或文字不同：停，回報後另訂做法。

## 5. 範圍外

- 預測列隨按鍵回覆帶回、事件通知（第二條 pipe 或 `PostMessage`）：這片的數字出來後另開。
- 候選窗繪製、host 執行緒優先權、Mac。
