# 契約：ARM64 也出自製安裝程式，MSI 換上善解自己的圖（WIN-ARM-SETUP）

狀態：修訂三（2026-12-06，驗收 6 拆成合併前 (a)／合併後 (b) 與回退；第 1.2 節第 8 項改用 `WixVariable` 並寫明理由；第 1.3 節 grep 字樣加 `十八`、`eighteen`；ARM64 setup 的輸出位置照 x64 分片）。修訂二（2026-12-06，安全審查 F1–F8 全收，見第 8 節；修訂一：第一次 plan 審查 REVISE 四項全收：防呆的呼叫位置、build-windows 的 6→8 與合併前的靜態檢查、文件清單補齊與歷史檔排除、安全審查）。讀的樹：公開 `origin/main`。標〔推〕的沒有量過。
級別：程式（改 `windows/`、`scripts/windows/`、`.github/workflows/`、文件；不在發版凍結的綁定路徑內）。

## 0. 起點

- x64 的 Release 有自製原生 Win32 安裝程式 `bopomola-<版本>-x64-setup.exe`（`windows/setup`，建置時以 `SHANJIE_EMBED_MSI` 內嵌已簽章的 MSI，外部 UI 驅動 MSI）；ARM64 只有 `bopomola-<版本>-arm64.msi`。
- ARM64 使用者打開 MSI 看到的是 WiX 預設對話框，橫幅與歡迎／完成頁是 WiX 內建的點陣圖（紅色光碟）。x64 使用者直接開 MSI 時也一樣。
- 綁死 x64 的地方（讀程式核對過）：
  - `windows/setup-ui/src/extract.rs`：暫存 MSI 檔名固定 `bopomola-<版本>-x64.msi`（測試也寫死）。
  - `scripts/windows/check-setup.ps1`：`[Headers]` 只接受機器碼 8664。
  - `scripts/windows/build-msi.ps1` 的 `setup` 階段：沒有 `-Arch`，只建本機（x64）目標。
  - `.github/workflows/release.yml` 的 `build-windows` 只建 x64 setup；`publish` 驗「恰好 6 個 Windows 檔」。`ci.yml` 的 `windows-msi` 只在 x64 分片建 setup。
  - `windows/settings/src/updater.rs` 的測試 `release_asset_names_match_release_yml_and_have_no_spaces` 要求 release.yml 裡沒有 ARM64 setup。
  - 文件：`docs/spec/windows-tip.md`（§8、§6.9、清單發佈端等多處）、`docs/spec/release-and-ci.md`、`docs/windows/install.md`、`site/install.html` 都寫「ARM64 只出 MSI」或「6 個 Windows 檔」。
- `windows/installer/shanjie.wxs` 不引用 `WixUI_Common`，對話框自己定義，點陣圖控制項引用 WixUIExtension 的 `WixUI_Bmp_Banner`／`WixUI_Bmp_Dialog`；以前自己定義這兩個 Binary 撞過 LGHT0091（重複符號）。
- 更新清單 `windows-update.txt`：v1.0.0 的用戶端解析器已接受選填的 `sha256_arm64`（`v1.0.0:windows/settings/src/updater.rs`），但用戶端只打開 Release 頁、不下載安裝檔，所以本片**不改清單**。

## 1. 要做到什麼

### 1.1 ARM64 自製安裝程式

1. `build-msi.ps1 setup` 加 `-Arch x64|arm64`（預設 x64）：`arm64` 時以 `--target aarch64-pc-windows-msvc` 建 `shanjie-setup`（建置產物路徑跟著改成 `aarch64-pc-windows-msvc\release\shanjie-setup.exe`），內嵌同一次建的 ARM64 MSI，產出 `bopomola-<版本>-arm64-setup.exe`。輸入 MSI 的架構（SummaryInformation 的 Template）必須和 `-Arch` 相符，不符就失敗。
2. `setup-ui` 的暫存 MSI 檔名依建置目標：`bopomola-<版本>-x64.msi`／`bopomola-<版本>-arm64.msi`。
   - 寫成帶架構參數的純函式（版本、架構 → 檔名），建置時以 `cfg(target_arch)` 決定傳入哪個架構，Windows 上其他 `target_arch` 一律 `compile_error!`；不在執行期猜。
   - 兩種檔名的測試直接呼叫純函式，不依賴跑測試的主機架構（在 Apple Silicon 的 Mac 與 x64 Windows 上結果相同）。
   - 檔名照舊只由數字與常數組成；暫存資料夾的權限、建立方式與雜湊比對不變。說明註解（`extract.rs` 提到 x64 檔名的幾處）一起更新。
3. 架構防呆：
   - 只編進 x64 的安裝程式、只在安裝程式執行：條件是 `cfg(target_arch = "x86_64")` 而且 `mode == AppMode::Setup`。維護程式 `shanjie-maintain.exe` 不經過這段（使用者在 ARM64 上直接裝了 x64 MSI 時，「設定 → 應用程式」的解除安裝與修改照舊能用），ARM64 版不編入這段。
   - 取法：照 `has_package_identity` 的寫法，用 `GetModuleHandleW("kernel32.dll")` 加 `GetProcAddress` 動態取得 `IsWow64Process2`，DLL 層級的匯入不變（`check-setup.ps1` 的 `[Imports]` 只看 DLL 名稱，PR 說明另列函式層級的匯入差異）。
   - 判斷：只用 `pNativeMachine == 0xAA64`（`IMAGE_FILE_MACHINE_ARM64`）。不用 `pProcessMachine`，也不拿 `GetNativeSystemInfo`、`IsWow64Process` 或環境變數當備援（模擬執行時它們回報 AMD64，或可被上層程序改）。寫成純函式 `should_block(native: Option<u16>) -> bool`，只有 `Some(0xAA64)` 回 true；取不到函式或呼叫失敗傳 `None`，照現行行為繼續（x64 機器上才會發生）。
   - 位置：`setup-ui/src/lib.rs` 的 `run_common` 裡，S1 `harden_process_startup` 與 S5 `parse_cli` 之後、`--uninstall --quiet` 分支之後；涵蓋所有非 quiet 的動作（預設安裝、`--uninstall`、`--modify`、`--repair`），因為 x64 安裝程式在 ARM64 上的安裝或修復會把已裝的 ARM64 版換成 x64 版。在 S10 單一實例互斥鎖之前或之後由實作決定，PR 說明寫明。`--uninstall --quiet` 照舊完全不開視窗，無效的 CLI 照舊直接回 87、不開視窗。
   - 被擋下時：顯示一個訊息框（擁有者視窗 NULL、`MB_OK | MB_ICONINFORMATION`），說明這台電腦要用 ARM64 版、給出檔名 `bopomola-<版本>-arm64-setup.exe`；文字只用常數加編譯時的版本字串，不用 argv、環境變數或自己的路徑。按確定後回結束碼 1633（`ERROR_INSTALL_PLATFORM_UNSUPPORTED`），不解出、不安裝。
   - ARM64 安裝程式在 x64 Windows 上本來就跑不起來（系統拒絕），不另外處理。
4. `check-setup.ps1` 加 `-Arch x64|arm64`：`[Headers]` 對 `arm64` 要求機器碼 AA64；另外核對內嵌 MSI 的 Template 架構和 `-Arch` 相符。其他檢查（匯入白名單、匯出、版本資訊、manifest、內嵌 MSI 雜湊）兩種架構相同。
5. `ci.yml` 的 `windows-msi` 兩個分片都建 setup 並跑 `check-setup.ps1 -Arch <arch>`；ARM64 的 setup 測試照舊只在 x64 跑（runner 是 x64），ARM64 只建置與靜態檢查。ARM64 setup 的輸出位置照 x64 分片的寫法（x64 直接寫進 `build/msi/out`），不另設暫存步驟。
6. `release.yml`：
   - `build-windows` 也建 ARM64 setup 並跑 `check-setup.ps1 -Arch arm64`；它自己的產物清單（`$wantReleaseFiles`）列 8 個名字，「恰好 6 個檔」的核對改成 8。
   - `publish`：env 加 `WIN_ARM64_SETUP`，`WIN_ASSETS` 加 `"$WIN_ARM64_SETUP"`（它的 `.sha256` 由 `EXPECTED_WIN` 從 `WIN_ASSETS` 推出，`EXPECTED_WIN` 變成 8）；上傳與重跑比對用的 `ASSETS` 改成由兩份清單推出 `ASSETS=("${MAC_ASSETS[@]}" "${WIN_ASSETS[@]}")`，不再手寫；「exact 6」的註解一起改。
   - `publish` 只在推 tag 時跑、乾跑碰不到，所以把 `updater.rs` 的那個測試改成合併前就跑得到的靜態檢查：先切出 `build-windows:` 與 `publish:` 兩個 job 的文字再各自檢查，不對整個 release.yml 做 `contains`（x64 的檔名範本在 `sign-windows-feed`、`verify-windows-feed` 也有）。publish：四個檔名的 `WIN_*` env 行逐字相同、`WIN_ASSETS=(…)` 這一行逐字相同、`ASSETS` 由 MAC 與 WIN 兩份推出；build-windows：`$wantReleaseFiles` 列出 8 個名字而且有 `-ne 8`。

### 1.2 MSI 換上善解自己的圖

7. 新增 `windows/installer/assets/banner.bmp`（493×58）與 `dialog.bmp`（493×312），24 位元 BMP。圖由 repo 裡的產生器建（放在 `scripts/windows/`，和 `gen-icon.py` 同一套印章「解」與配色），產生器與產出的 BMP 一起進版控；產生器重跑要逐位元組相同。
   - 橫幅：左側留白給 WiX 畫標題與說明文字（文字是黑色，左側要淺色），右側放印章。
   - 歡迎／完成頁：左側 164 px 是圖，其餘留白給文字。
8. 在 `shanjie.wxs` 用 `WixVariable`（`WixUIBannerBmp`、`WixUIDialogBmp`，路徑相對於 repo 的 `windows/installer/assets/`）覆寫；不用 light 的 `-d`，因為 CI 的壞副本機制是改 wxs 裡的一段字串，用 `WixVariable` 才能做出「換成另一張 BMP」的壞副本。這樣覆寫 WixUIExtension 的預設圖；**不**自己定義 `WixUI_Bmp_Banner`／`WixUI_Bmp_Dialog` 這兩個 Binary（會撞 LGHT0091）。x64、ARM64 兩種 MSI 都換。
9. `check-msi.ps1` 加一項：MSI 的 `Binary` 表裡 `WixUI_Bmp_Banner`、`WixUI_Bmp_Dialog` 的內容和 repo 的兩個 BMP 逐位元組相同；不同就 FAIL。
10. 自製安裝程式的介面不改（它不用 WiX 對話框）。

### 1.3 文件

11. 把所有寫「ARM64 只出 MSI」「6 個 Windows 檔」「setup.exe 只有 x64」「點陣圖是 WixUIExtension 內建的」的地方 grep 出來一起改。至少：第 0 節列的檔；`windows/setup/Cargo.toml`、`windows/setup/src/main.rs`、`release.yml` 開頭的註解；`README.md`、`README.en.md`（ARM64「無 setup.exe」／「There is no setup.exe」）；`docs/spec/release-and-ci.md` 的「5 個安裝檔」「共 10 檔」（改成 6 個、12 檔）；`docs/spec/windows-tip.md` §6.2、`scripts/windows/build-msi.ps1` 開頭註解、`windows/installer/shanjie.wxs` 第 194–195 行附近說點陣圖來自 WixUIExtension 的註解。grep 字樣至少包含：`ARM64`、`arm64`、`setup.exe`、`無 setup`、`沒有 setup`、`no setup.exe`、`x64 only`、`只出 MSI`、`6 個`、`共 10 檔`、`5 個安裝檔`、`點陣圖`、`bitmap`、`WixUI_Bmp`、`十八`、`eighteen`（CI 壞副本的份數，在 `ci.yml`、`release-and-ci.md`、`windows-tip.md`；加一份後跟著改），一律帶 `-- ':!eval/holdout'`。PR 說明列出 grep 指令與每一處的處置。
    - 歷史紀錄不改：`docs/releases/v1.0.0.md` 等已發佈版本的發版說明、`appcast.xml`、`site/updates.html` 裡 v1.0.0 與更早的各節。
12. `docs/windows/install.md` 與 `site/install.html` 只改到事實正確（兩種架構都有 setup.exe、ARM64 使用者下載哪個）；圖文逐步教學是另一片，不在這裡重寫。

### 1.4 不改的

- 更新清單格式與內容、簽章、用戶端更新邏輯。
- MSI 的元件、自訂動作、對話框流程與文字；自製安裝程式的介面、流程、CLI。
- x64 安裝程式除了架構防呆以外的行為。

## 2. 怎麼看到它有效（誰看）

- main 在 188 的 Win11 x64 測試 VM 與 Win11 ARM VMware Fusion VM，用這個 PR 的 CI 產物實測並截圖；維護者看截圖（MSI 的新圖由維護者看過才合併，圖不滿意就照維護者指出的改，一輪只改指出的地方）。
- Fusion VM 的 Windows 登入由維護者做（密碼不代打）。

## 3. 驗收

1. **ARM64 安裝程式**（Fusion VM，乾淨狀態）：`bopomola-<版本>-arm64-setup.exe` 走完安裝 → 輸入法清單出現「善解輸入法」→ 記事本打 ㄘㄜˋㄕˋ 得「測試」並叫出候選窗 → 設定程式打得開 → 用「設定 → 應用程式」或維護程式解除安裝成功，輸入法清單與 `Program Files` 沒有殘留。每一步截圖。
2. **架構防呆**（Fusion VM）：執行 x64 setup.exe 顯示說明訊息框（截圖），按確定後結束；`%TEMP%` 底下沒有解出的 MSI、系統沒有新安裝的產品。同一台 VM 上，x64 setup.exe 帶 `--uninstall --quiet` 不出現任何視窗（照現行行為回傳結束碼），帶無效參數時回 87、也不出現視窗。被擋下時的結束碼是 1633。單元測試涵蓋 `should_block` 的三種輸入（`Some(0xAA64)`、`Some(0x8664)`、`None`），以及維護程式模式不經過這段判斷；暫存 MSI 檔名的兩種架構測試在 Mac 與 Windows 主機上都通過。
3. **x64 不退步**（188 Win11 x64 VM）：x64 setup.exe 安裝、打「測試」、解除安裝照舊；`check-setup.ps1`、`check-msi.ps1` 兩種架構都過。
4. **MSI 的圖**：x64 與 ARM64 的 MSI 直接開啟，歡迎頁、中間任一頁的橫幅、完成頁都是新圖（各截一張，兩種架構）；`check-msi.ps1` 的 Binary 比對過；故意換一個不同的 BMP 建 MSI，`check-msi.ps1` 會 FAIL（CI 的壞副本檢查加一份）。
5. **靜態**：ARM64 setup.exe 的機器碼是 AA64、匯入只在白名單內；內嵌 MSI 的雜湊等於同一次建的 ARM64 MSI；`-Arch arm64` 配 x64 MSI 時 `build-msi.ps1 setup` 失敗。
6. **發版流程**，分兩段：
   - (a) 合併前（PR head 上）：CI `windows-msi` 的 arm64 分片建出 setup 並通過 `check-setup.ps1 -Arch arm64`；第 1.1 節第 6 項的靜態測試通過，三種故意弄壞各做一次、Rust 測試都要失敗（從 `WIN_ASSETS` 拿掉 ARM64 setup.exe、把 `ASSETS` 改回手寫並漏掉它、只在 `sign-windows-feed` 段留下檔名範本）。
   - (b) 合併後：main 上的 release 乾跑（`workflow_dispatch` 只在 main 跑）全綠，`build-windows` 量到恰好 8 個 Windows 檔、檔名照第 1.1 節；乾跑的 ARM64 setup.exe 在 Fusion VM 重走驗收 1。`publish` 的 8 檔驗證要到推下一個 tag 時才實際執行。
   - 回退：(b) 通過前不推任何 `v*` tag。(b) 不過時，下一個 tag 之前在 main 上 revert 這個 PR 的 merge commit，或用後續 PR 修好並重跑 (b)。
7. **安全審查**：第 8 節的 security-reviewer 發現在合併的 head 上都已處置。
8. `windows/` 的 Rust 測試、`make test-rust` 中 Windows 相關的部分、CI 全綠；第 1.3 節的 grep 在合併的 head 上除了明寫排除的歷史檔以外沒有殘留的舊說法。

## 4. 停止條件

- WiX 3.14 用 WixVariable 覆寫仍撞 LGHT0091 或其他連結錯誤：停，回報錯誤訊息，另議做法（不改成自訂對話框）。
- ARM64 的 `shanjie-setup` 交叉編譯不過，或 ARM64 setup.exe 在 Fusion VM 上打不開：停，回報。
- 架構防呆在 x64 機器上誤擋：停。
- 維護者看完圖要整個換方向：照維護者的指示改，契約第 1.2 節的圖面說明同 PR 跟著改。

## 5. 範圍外

- 圖文逐步安裝教學（另一片）。
- 更新清單加 `sha256_arm64`、用戶端依架構下載安裝檔。
- MSI 層級的架構防呆（x64 MSI 在 ARM64 上直接開）。
- Windows 10 ARM、ARM64 的升級安裝實測（照舊沒量，文件寫明）。
- 程式碼簽章。

## 8. 安全審查

送 `pilotfish:security-reviewer` 審第 1.1 節第 2、3、6 項（修訂一 3169c623）：沒有 P0／P1。處置：

| 編號 | 嚴重度 | 發現 | 處置 |
|---|---|---|---|
| F1 | P2 | `publish` 另有上傳與重跑比對用的 `ASSETS`，只改 `WIN_ASSETS` 時 ARM64 setup.exe 會靜靜不上傳 | 收：第 1.1 節第 6 項，`ASSETS` 由兩份清單推出 |
| F2 | P3 | 靜態測試對整份 release.yml 做 `contains`，會被別的 job 滿足 | 收：先切出 job 再檢查，驗收 6 三種故意弄壞 |
| F3 | P4 | ARM64 setup.exe 沒有簽章清單綁定 | 收為說明：和現在的 ARM64 MSI 同等級；用戶端不下載安裝檔，目前沒有暴露面 |
| F4 | P3 | 防呆沒限定只在 x64 安裝程式執行，維護程式會被擋 | 收：`cfg(target_arch = "x86_64")` 且 `mode == AppMode::Setup`，涵蓋所有非 quiet 動作 |
| F5 | P3 | 被擋下時的結束碼沒定 | 收：回 1633 |
| F6 | P3 | API 取法與判斷依據沒寫死 | 收：動態取得、只看 `pNativeMachine`、不用備援、純函式 |
| F7 | P4 | 訊息框的文字來源與參數 | 收：常數加編譯時版本字串，`MB_OK`＋`MB_ICONINFORMATION`、擁有者 NULL |
| F8 | P4 | 暫存檔名依 `cfg` 決定會讓測試隨主機架構翻轉 | 收：純函式＋`compile_error!`，測試不依主機架構 |
| 附帶 | P4 | `build-msi.ps1` 的產物路徑、`check-setup` 只靠流程恰好同一份 MSI | 收：第 1.1 節第 1、4 項 |

審查認為可以接受、不改的：失敗時繼續（`IsWow64Process2` 在每一版 ARM64 Windows 都有，失敗只會發生在 x64 機器上）；訊息框在 S1 強化之後才載入的 DLL 受 `SetDefaultDllDirectories(SYSTEM32)` 限制；暫存資料夾的權限、建立方式與 TOCTOU 保護不受檔名改動影響；放寬檔案白名單不會讓其他檔混進 Release（驗證是完整相等、遞迴計數）。
