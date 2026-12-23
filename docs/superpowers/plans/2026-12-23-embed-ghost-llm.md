# 內嵌灰字模型 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** 灰字由 App 裡的 XPC 服務以 MLX 跑 `ghost-1.7b`，Apple 的模型只當備援。

**Spec:** [設計文件](../specs/2026-12-23-embed-ghost-llm-design.md)

## Global Constraints

- `make bundle`、發版與 CI 的產物不變；`macos/Package.swift` 不依賴 MLX。
- 日誌不含任何文字；測試只用虛構內容。
- `final.json` 只在最後驗收跑，不拿來調整。
- 不安裝、不停掉使用中的開發版。
- 每個任務先寫會失敗的測試，審過就用 `ai-commit` 提交。

### Task 1：輸入法這一側

檔案：`macos/Sources/GhostWire/GhostWire.swift`（XPC 協定、提示格式、停止規則的常數、失敗代碼；只依賴 Foundation）、`macos/Sources/ShanjieKit/EmbeddedCompleter.swift`、`Shell.swift`（`GhostCompleter` 加 `prepare()`、`forget()`，預設不做事；組字開始時呼叫前者，`forgetScreen()` 呼叫後者）、`macos/Tests/ShanjieKitTests/EmbeddedCompleterTests.swift`。

測試：提示格式與 `fmt.py` 的輸出相同（直接用 python3 跑 `fmt.py` 對照）；畫面去掉角括號；新請求讓舊回答失效；`cancel` 後不回答；1 秒逾時回 nil、遲到的回答丟掉；載入中的逾時不算失敗，載入後連續 3 次才算；載入失敗改問備援、到期後再試、時間加倍、成功歸零；連線中斷重送一次、再斷才失敗；備援的晚回也受序號約束；沒有備援時回 nil；閘門在推論途中生效時不再送、不採用回答、丟掉快取；暫停的 App 不預熱；同一段文字因畫面更新重送時舊回答不採用。時鐘與計時器都用可控制的替身。

### Task 2：模型服務

檔案：獨立套件 `macos/GhostModel`（`GhostEngine` 函式庫：斷詞、Qwen3、引擎；`GhostService` 執行檔：連線、最新請求、閒置結束、記憶體壓力），`GhostWire` 以 symlink 共用。

測試（`swift test --package-path macos/GhostModel`，模型不在就失敗並說明）：斷詞對照存好的參考值；快取重用和從頭算的 token 前綴一致；取消後停下，下一題正確；丟掉快取後不再持有陣列、從頭算；停止規則（換行、`</`、12 個 token、被切開的 UTF-8）；缺檔與大小不符回報對應代碼。

### Task 3：接線與打包

檔案：`InputController.swift`（XPC 連線）、`main.swift`（接線、`--ghost-check`）、`scripts/spike-screen.sh`（核對模型、編服務與 `mlx.metallib`、組 `.xpc`、由內而外簽章）、`data/ghost-model.sha256`、`.gitignore`、`LICENSES/`。

檢查：`make bundle` 的產物沒有 XPCServices；`scripts/spike-screen.sh build` 成功；`codesign --verify --strict --deep` 通過；`--ghost-check` 在沙盒裡得到回答；殺掉服務後下一題恢復；拿掉模型時改用備援且訊息清楚。

### Task 4：驗收與文件

`poc/ghost-llm/appcheck.py`；`final.json` 與 mlx-lm 逐題比對；冷啟動、中位數、p95、記憶體；有 150 ms 停頓與連續打字兩種節奏。改 `privacy.md` §1、§2、§3、§12、`models.md`、`CONTRIBUTING.md`、`poc/ghost-llm/README.md` 與 `RESULTS.md`。
