# WIN-SHIFT-TOGGLE 契約：Windows 版單按 Shift 切換中英（預設關閉）

> 基準分支：`origin/main`（`d6f870b730572c11b9b6dedc079ae7d16c9224c9`）
> 工作分支：`feat/win-shift-toggle`
> 相關規格：[docs/spec/windows-tip.md](../spec/windows-tip.md)、[docs/windows/install.md](../windows/install.md)、[docs/windows/ms-zhuyin-ref.md](../windows/ms-zhuyin-ref.md)

## 目錄

- [1. 意圖、成果與非目標](#1-意圖成果與非目標)
- [2. 狀態統一與微軟注音對照](#2-狀態統一與微軟注音對照)
- [3. 設計規格、相依順序與受影響模組](#3-設計規格相依順序與受影響模組)
- [4. 與 Windows 系統 Shift 熱鍵衝突的處理](#4-與-windows-系統-shift-熱鍵衝突的處理)
- [5. 驗收條件、回滾、預算與停止條件](#5-驗收條件回滾預算與停止條件)

---

## 1. 意圖、成果與非目標

這份契約定義 Windows 版重新導入「單按 Shift 切換中英」功能的完整範圍與驗收標準。過去為了避免與 Windows 內建的 Shift 切換輸入語言／配置快速鍵衝突，commit `472bf8a0` 移除了 `shift_toggle`；因應使用者回饋在 Windows 上習慣以單按 Shift 暫切英文，維護者拍板改回**預設關閉、由設定程式開啟**的選用功能，取材自 `472bf8a0` 移除前的 `shift_tap` 狀態機，並補齊與工作列「解／英」圖示及 `Ctrl+Space` 的狀態同步，以及設定頁的系統熱鍵衝突說明與偵測。

可觀察的完成標準為：在乾淨的 Windows 11 25H2 測試 VM 中，先於記事本確認預設（關閉）下單按 Shift 不會切到英文且工作列維持「解」；再開啟 `shanjie-settings.exe` 進到「選字」頁，確認控制項 `308` 預設關閉、`309` 灰化、`328` 隱藏，透過 UI 切開 `308` 後確認 `309` 啟用、`328` 顯示系統熱鍵衝突說明／偵測結果且熱重載至記事本生效；接著於記事本驗證單按 Shift 切換中英（「解／英」圖示同步，游標旁浮現善解朱紅印章風格的「中／英」小方塊且以短間隔連拍截圖確認可與微軟注音清楚區分）、換視窗或停打 ≥ 30 秒後首鍵再提示一次「中／英」、組字中單按 Shift 保留組字並接打英文、`ShiftSide` 側別篩選、`Shift+字母`／`Shift+符號` 不受干擾，以及單按 Shift、工作列圖示與 `Ctrl+Space` 交替操作無須連按兩次。

| 項目 | 範圍界定 |
|---|---|
| 目標 | 實作預設關閉的 `ShiftToggle`（與 `ShiftSide`）設定、TIP 單按 Shift 偵測與模式統一、`PROTO = 7` 升級、WinUI 3 設定頁開關與衝突偵測說明、規格與安裝文件同步、原生 Windows 單元測試與測試 VM 實打（含 `shanjie-settings.exe` UI）驗收 |
| 非目標（不改核心） | 不修改 `core/`（既有 `shanjie_engine_set_ascii` 已處理 S1／S2／S3 狀態）；不修改 macOS、iOS、評測或詞庫檔案 |
| 非目標（不改系統設定） | 衝突偵測僅唯讀查詢 `HKCU\Keyboard Layout\Toggle`，絕不修改 Windows 系統登錄值 |
| 非目標（TSF 邊界） | 不安裝全域鍵盤／滑鼠 hook（`SetWindowsHookEx`）；若滑鼠按鍵在 Shift 按住期間完成按下並放開且總長 ≤ 500 ms，`ITfKeyEventSink` 看不到滑鼠事件屬既定 TSF 邊界 |

---

## 2. 狀態統一與微軟注音對照

### 2.1 單按 Shift、工作列「解／英」與 `Ctrl+Space` 統一模式

每個文件管理員（`ITfDocumentMgr`）的有效英文狀態定義為：

```text
effective_ascii(dim) = !keyboard_open() || is_ascii_dim(dim)
```

TIP 在 `TextService` 的 `#[implement(...)]` 加入 `ITfCompartmentEventSink`，於 `advise()` 透過 `ITfCompartmentMgr::GetCompartment(&GUID_COMPARTMENT_KEYBOARD_OPENCLOSE)` 轉型為該 compartment 專屬之 `ITfSource`（不可在 `ITfThreadMgr::cast::<ITfSource>()` 上註冊），呼叫 `AdviseSink(&ITfCompartmentEventSink::IID, &sink)`，並同時保存 `openclose_source: RefCell<Option<ITfSource>>` 與 `openclose_cookie: Cell<Option<u32>>`。訂閱失敗採 fail-soft 不影響啟用；`unadvise()` 先將 `openclose_source` 與 `openclose_cookie` 兩者從 cell `take()` 出來，在零 `RefCell` 借用狀態下呼叫 `src.UnadviseSink(cookie)` 解除循環參照。所有程式寫入 `OPENCLOSE` 的調和動作均以 `reconciling_openclose: Cell<bool>` 搭配 RAII guard 防止重入。

單按 Shift 與工作列左鍵共用同一個 `toggle_doc_english_mode` 入口：

```mermaid
flowchart TD
    ACT["使用者動作
單按 Shift（已開啟）或點工作列圖示"] --> GATE{"active 且非 blocked
且無 PendingKey？"}
    GATE -->|否| NOOP["略過"]
    GATE -->|是| OC{"keyboard_open()
為 true？"}
    OC -->|否（曾由 Ctrl+Space 切英）| REOPEN["reconciling_openclose=true
記下 had_ad = remove_ascii_dim(dim)
設 OPENCLOSE=1"]
    REOPEN --> RCOMP{"組字中
comp.is_some()？"}
    RCOMP -->|否（S0 閒置）| RIDLE["SYNC_READ 顯示朱紅「中」提示
同步工作列圖示為「解」"]
    RCOMP -->|是（S1/S2/S3）| RWRITE["SYNC_WRITE 送 T_SET_ASCII(false)
拒絕則回滾 OPENCLOSE=0 與 had_ad
成功則顯示朱紅「中」並同步圖示為「解」"]
    OC -->|是| FLIP["翻轉該文件 ascii_dims"]
    FLIP --> COMP{"組字中
comp.is_some()？"}
    COMP -->|否（S0 閒置）| IDLE["SYNC_READ 顯示朱紅「中／英」
同步工作列圖示（不送 T_SET_ASCII）"]
    COMP -->|是（S1/S2/S3）| WRITE["SYNC_WRITE 送 T_SET_ASCII(new_on)
拒絕則回滾 ascii_dims
顯示朱紅「中／英」並同步圖示"]
```

上圖涵蓋 `REOPEN` 閒置與組字中兩條路徑，確保 TIP 與 host `core::Engine.ascii` 不會分歧。實作上 S0 閒置切英時同步設定 `OPENCLOSE = 0`（組字中維持 `OPENCLOSE = 1` 以繼續收鍵，組字結束後若仍在 `ascii_dims` 則同步收成 `OPENCLOSE = 0`；同執行緒換文件焦點時依目標文件 `ascii_dims` 同步 `OPENCLOSE`），讓 `Ctrl+Space` 直接在 `0 <-> 1` 之間原生切換、絕不在 `OnChange` 內重入呼叫 `SetValue`（並以 `last_openclose` 追蹤防漏檢）。當系統 `Ctrl+Space` 變更 `GUID_COMPARTMENT_KEYBOARD_OPENCLOSE` 觸發 `ITfCompartmentEventSink::OnChange`（且 `!reconciling_openclose`）時，雙向規則如下：

| `OnChange(OPENCLOSE)` 方向 | 條件 | 動作 |
|---|---|---|
| `1 -> 0`（系統關閉鍵盤） | 閒置（`comp.is_none()` 且 `!has_pending_key`） | 加入 `focused_dim()` 至 `ascii_dims`、`SYNC_READ` 顯示朱紅「英」、呼叫 `sync_langbar_icon(false)`（絕不於 `OnChange` 內重入 `SetValue`） |
| `0 -> 1`（系統重開鍵盤） | 閒置（`comp.is_none()` 且 `!has_pending_key`） | 移除 `focused_dim()` 的 `ascii_dims`、`SYNC_READ` 顯示朱紅「中」、呼叫 `sync_langbar_icon(false)`（單按 Shift／工作列點英後按一次 `Ctrl+Space` 即原生回中文） |
| 任一方向 | 組字中（`comp.is_some()`）或 `has_pending_key` | 不於 `OnChange` 內呼叫 `SYNC_WRITE`；僅呼叫 `sync_langbar_icon(false)` |

| 起始狀態 | 操作 1 | 結果與圖示 | 操作 2 | 結果與圖示 |
|---|---|---|---|---|
| 中文（`OC=1, ad=0`） | 單按 Shift（開啟） | 英文（`OC=0, ad=1`、「英」） | 單按 Shift | 中文（`OC=1, ad=0`、「解」） |
| 中文（`OC=1, ad=0`） | 單按 Shift（開啟） | 英文（`OC=0, ad=1`、「英」） | 點工作列「英」 | 中文（`OC=1, ad=0`、「解」） |
| 中文（`OC=1, ad=0`） | 單按 Shift（開啟） | 英文（`OC=0, ad=1`、「英」） | `Ctrl+Space`（S0 閒置） | 中文（`OC=1, ad=0`、「解」，原生 `0 -> 1`） |
| 中文（`OC=1, ad=0`） | 點工作列「解」 | 英文（`OC=0, ad=1`、「英」） | 單按 Shift（開啟） | 中文（`OC=1, ad=0`、「解」） |
| 中文（`OC=1, ad=0`） | `Ctrl+Space` | 英文（`OC=0, ad=1`、「英」） | 單按 Shift（開啟） | 中文（`OC=1, ad=0`、「解」，`REOPEN`） |
| 中文（`OC=1, ad=0`） | `Ctrl+Space` | 英文（`OC=0, ad=1`、「英」） | 點工作列「英」 | 中文（`OC=1, ad=0`、「解」，`REOPEN`） |
| 文件 A 曾切英（`ad(A)=1`）、於文件 B 中文（`OC=1, ad(B)=0`） | 切回文件 A（`OnSetFocus` 同步 `OC=0`） | 英文（`OC=0, ad(A)=1`、「英」） | `Ctrl+Space`（`0 -> 1`） | 中文（`OC=1, ad(A)=0`、「解」，清除 `ad(A)`） |
| 組字中已切英（`OC=1, ad=1, engine.ascii=true`） | `Ctrl+Space`（`1 -> 0`） | `OC=0, ad=1`、「英」 | 單按 Shift 或點工作列「英」 | `REOPEN` 送 `T_SET_ASCII(false)` 並回中文（`OC=1, ad=0, engine.ascii=false`、「解」）；若 `SYNC_WRITE` 遭拒則回滾 `OC=0, ad=1` |

### 2.2 各組字狀態行為對照（對齊 `docs/spec/windows-tip.md` §4.6 微軟注音實測）

| 狀態 | 微軟注音實測（§4.6） | 善解 Windows 版（`ShiftToggle=1`） | 善解 Windows 版（`ShiftToggle=0`，預設） |
|---|---|---|---|
| S0 閒置單按 Shift | 切英文（各視窗各自記） | 切換該文件 `ascii_dims`、浮現「中／英」、同步工作列「解／英」，不送 `T_SET_ASCII` | 不切換、回傳 `pfEaten=FALSE` |
| S2 多字組字中單按 Shift（例：`他很喜歡`） | 切英文、**組字留著**，續打英文接在組字裡，Enter 送出不換行 | 送 `T_SET_ASCII(true)`，`core::set_ascii(true)` 保留 `他很喜歡` 在組字區、續打英文字母接成 `他很喜歡abc`、Enter 送出不換行；再單按 Shift 送 `T_SET_ASCII(false)` 結算英文段回中文組字 | 不動作 |
| S3 候選窗開啟時單按 Shift | 關候選窗、切英文、組字留著 | 送 `T_SET_ASCII(true)`，`core::set_ascii(true)` 關閉候選窗（`cands = None`）、切英文並保留組字 | 不動作 |
| S1 未完成注音（例：`ㄋ`）單按 Shift | 丟掉 `ㄋ` 並切英文 | 送 `T_SET_ASCII(true)`：`English=0` 時丟掉 `ㄋ` 切英文（與微軟一致）；`English=1` 時沿用核心既有 `set_ascii` 規則，將未完鍵序轉為組字內英文段並切英文 | 不動作 |
| 倚天（`layout=1`）或縮寫（`abbreviation=1`）組字中 | N/A | `host::set_ascii_with_auth` 呼叫 `shanjie_engine_reset(e, 2)` 先送出組字，TIP 進入該文件英文模式 | 不動作 |
| `Shift+字母`、`Shift+符號`（中英混打、規則 2m） | 輸出大寫／半形符號或開英文段，不切模式 | 非 Shift 鍵按下即呼叫 `shift_tap.interrupt()`，放開 Shift 絕不觸發切換；中英混打與規則 2m 完全不受影響 | 不受影響 |
| `Caps Lock` 開啟、修飾鍵併用、左右 Shift 重疊、按住超過 500 ms | 視系統而定 | 一律拒絕切換（`ShiftEnv` 與 `SHIFT_TAP_MAX_MS = 500` 守衛） | 不受影響 |

---

## 3. 設計規格、相依順序與受影響模組

### 3.1 模組變更與實作相依順序

> **硬性前置順序：** 階段 1（Worker A：`windows/proto`＋`windows/host`）必須先落地並通過 `cargo +stable test -p shanjie-win-proto -p shanjie-host`，把 `VAL_SHIFT_TOGGLE`、`VAL_SHIFT_SIDE`、`Settings`、22 欄 `ClientConfig` 與 `PROTO = 7` 穩定下來後，才能平行派出階段 2（Worker B `windows/tip`、Worker C `windows/settings`＋`windows/settings-ui`、Worker D 文件同步）；禁止任何 Worker 針對尚未存在的 `shanjie-win-proto` 符號編譯或測試。

| 階段 | 模組／檔案 | 變更內容 | 擁有者 |
|---|---|---|---|
| 階段 1（先落地） | `windows/proto/src/settings.rs` | 新增 `VAL_SHIFT_TOGGLE = "ShiftToggle"`（`bool`，預設 `false`）與 `VAL_SHIFT_SIDE = "ShiftSide"`（`u8`，`0..=2`，預設 `0`＝兩側皆可、`1`＝右 Shift、`2`＝左 Shift）；更新 `Settings`、`Default`、`from_lookup`、`to_client_config`、`affects_client_config` 與單元測試 | Worker A（Proto＋Host） |
| 階段 1（先落地） | `windows/proto/src/lib.rs` | `PROTO` 由 `6` 升為 `7`（舊新版本拒絕並回 `REFUSE_PROTO`）；`ClientConfig` 增為 22 欄（於 `english` 後加入 `shift_toggle: bool`、`shift_side: u8`），更新 `Enc::config`、`Dec::config`（驗證 `shift_side <= 2`）與 wire offset 測試 | Worker A（Proto＋Host） |
| 階段 1（先落地） | `windows/host/src/{engine,server,diag,tests,r2_tests,rerank_tests}.rs` | 更新 `DEFAULT_CLIENT_CONFIG`、`apply_settings_in_place`（熱重載不重建引擎、不清空既有 `ascii_dims`）與所有 wire offset／設定測試；保留 `diag::record_ascii`（不改既有診斷格式） | Worker A（Proto＋Host） |
| 階段 2（平行，依賴階段 1） | `windows/tip/src/shift_tap.rs` | 取材自 `472bf8a0^` 還原並適配：`ShiftSide`、`ShiftEnv`、`ShiftTap`（500 ms 上限、重複 `OnTestKeyDown`+`OnKeyDown` 保護、`press.take()` 防雙次觸發、零 scan-code 回退、`side_allowed`）與 10+ 支純 Rust 單元測試 | Worker B（TIP） |
| 階段 2（平行，依賴階段 1） | `windows/tip/src/{lib,tip,client,keys,langbar,modehint}.rs` | 接入 `pub mod shift_tap`；`OnTestKeyDown`/`OnKeyDown` 觀察 Shift 與中斷，`OnTestKeyUp`/`OnKeyUp` 呼叫 `handle_shift_up`；`client.rs` 新增非啟動刷新 `config_for_shift_tap()`（`connect_existing`，絕不呼叫 `launch`／`CreateProcessW`）與單元測試；`TextService` `#[implement(...)]` 加入 `ITfCompartmentEventSink`，於 `ITfCompartment` 之 `ITfSource` 註冊／卸除 `openclose_source`＋`openclose_cookie`，實作雙向 `OnChange(OPENCLOSE)` 與共用 `toggle_doc_english_mode`（含 `REOPEN` 組字中 `T_SET_ASCII(false)` 與失敗回滾）；`sanitize_mismatched_config` 強制 `shift_toggle = false`；於 `OnSetFocus`/`OnKillThreadFocus`/`OnCompositionTerminated`/`Deactivate`/panic 呼叫 `shift_tap.interrupt()`；`modehint.rs` 改採善解朱紅印章風格（淺色 `#B83A2E`／深色 `#D4553F`，中文實底白字「中」、英文 2-DIP 朱紅框＋朱紅字「英」，與微軟注音黑白／藍字清楚區隔），並比照 Mac §9.4 加入 `IdleModeHintTracker`（`ShiftToggle=true` 且非組字時，換視窗／切焦點後或停打 ≥ 30 秒首鍵顯示一次「中／英」，切換剛顯示過不重複，受隱私閘門抑制） | Worker B（TIP） |
| 階段 2（平行，依賴階段 1） | `windows/settings/src/{reg,helpers,ffi}.rs`、`windows/settings/include/shanjie_settings_ffi.h` | `helpers.rs` 白名單加入 `VAL_SHIFT_TOGGLE`（bool）與 `VAL_SHIFT_SIDE`（`0..=2`）（共 28 鍵）；`reg.rs` 新增唯讀防 symlink `read_win_shift_hotkey_mode()` 查詢 `HKCU\Keyboard Layout\Toggle` 並回傳封閉列舉字串；`ffi.rs` 序列化 `settings.shift_toggle`、`settings.shift_side` 與頂層 `win_shift_hotkey_mode`；補齊單元測試 | Worker C（Settings＋UI） |
| 階段 2（平行，依賴階段 1） | `windows/settings-ui/src/{state.h,main_window.h,main_window.cpp}` | Page 1（`選字`）`中英混打與切換` 區段新增 `ToggleSwitch`（AutomationId `308`：`單按 Shift 切換中英`，預設關）、`ComboBox`（AutomationId `309`：`Shift 鍵位置`，`兩側皆可`/`右 Shift`/`左 Shift`，僅於 `shift_toggle=true` 啟用）與衝突說明／偵測提示（AutomationId `328`，僅於 `shift_toggle=true` 顯示） | Worker C（Settings＋UI） |
| 階段 2（平行，依賴階段 1） | `docs/spec/windows-tip.md`、`docs/windows/install.md` | 同步更新 `windows-tip.md` §3.5、§3.6、§3.14、§4.2、§4.6、§5.2、§5.3（`PROTO = 7` 與 22 欄 `ClientConfig`）、§6.10、§7（Page 1 `308`/`309`/`328`）；更新 `install.md`「怎麼打英文」段落（納入預設關閉的單按 Shift 選項，並確認無任何「工作列圖示看不出中英」過時敘述） | Worker D（文件同步） |

### 3.2 `shift_tap.rs` 與 `client.rs` 關鍵不變量

| 不變量 | 規則 |
|---|---|
| `pfEaten` | `OnTestKeyDown`／`OnKeyDown` 遇純 Shift 回 `Ok(false)`；`OnTestKeyUp`／`OnKeyUp` 一律回 `Ok(false)` |
| `poller` 與 `CjkSpacing` | 純 Shift 按下不得呼叫 `poller.key()`、不得覆寫 `last_char_kind` |
| Win11 `RichEditD2DPT` 相容 | 同時觀察 `Test` 與非 `Test` 回呼；同側重複 down 保留原始 `at_ms` 並傳播 `bad_env`；up 以 `self.press.take()` 原子消費，確保最多切換一次 |
| `ShiftSide` 判定 | `VK_LSHIFT`/`VK_RSHIFT` 直接判定；`VK_SHIFT` 優先取 `lParam` scan code 經 `MapVirtualKeyW(sc, MAPVK_VSC_TO_VK_EX)`；僅於 `sc == 0` 才退回 `GetKeyState` 左右鍵 XOR，未對映的非零 scan code 一律中斷 |
| 非啟動設定刷新（兼顧不喚醒與熱重載） | `handle_shift_up` 透過 `client::config_for_shift_tap()` 取最新 `ClientConfig`：(1) 若 `LINK` 已連線且 `PeekNamedPipe` 存活，立即以 `get_config_on(link)`（40 ms 逾時）拉取最新設定；(2) 若 `LINK` 為 `None`（新視窗或 60 s 閒置斷線），僅呼叫 `connect_existing(me)`（`connect_inner(me, false)`，遇 `ERROR_FILE_NOT_FOUND` 直接回 `None`、**絕不呼叫 `launch(me)` / `CreateProcessW`**、不觸發斷路器），連上既有常駐程序即自 `Welcome` 取得最新 `ShiftToggle`/`ShiftSide` 並更新 `LAST_CONFIG`。因此 `ShiftToggle=0` 永遠不會啟動 `shanjie-host.exe`，且在 60 s 閒置斷線後於設定開關 `ShiftToggle`/`ShiftSide` 仍於下一次單按 Shift 即時熱生效 |
| 朱紅印章「中／英」提示與 30 秒／換視窗首鍵提醒（比照 Mac §9.4） | `modehint.rs` 以善解印章色（淺色 `#B83A2E`／深色 `#D4553F`，對應 `windows/setup-ui/src/theme.rs`）繪製：中文為實心朱紅印章配白字「中」（`U+4E2D`），英文為 2-DIP 朱紅框線配淺暖白／深暖炭底與朱紅字「英」（`U+82F1`），與微軟注音明確區隔；`IdleModeHintTracker` 僅於 `ShiftToggle=true` 且非組字時，在視窗／焦點切換後首鍵或同文件停打 ≥ 30,000 ms 後首鍵觸發一次提示，剛切換顯示過時記錄時間戳不重複顯示，且全程遵守 `privacy_gate::blocks_hint()` |

---

## 4. 與 Windows 系統 Shift 熱鍵衝突的處理

Windows 系統層級的輸入語言／鍵盤配置切換快速鍵存放於 `HKCU\Keyboard Layout\Toggle`（`REG_SZ` 值 `Language Hotkey`、舊版回退 `Hotkey`，以及 `Layout Hotkey`），其中 `"1"` 表示左 `Alt+Shift`、`"2"` 表示 `Ctrl+Shift`、`"3"` 表示未指派、`"4"` 表示重音符號（`` ` ``）。此外部分第三方工具或其他輸入法也可能攔截 Shift。本片採「**三層防衝突**」處理：

| 層級 | 機制 | 說明 |
|---|---|---|
| 1. 預設安全 | `ShiftToggle` 預設 `false` | 剛安裝時完全不攔截、不響應單按 Shift，與 Windows 預設行為零衝突 |
| 2. 按鍵過濾與側別選擇 | `other_mods` 拒絕＋`ShiftSide` | 只要 `Alt`／`Ctrl`／`Win` 任一按下即拒絕觸發（避免 `Alt+Shift`／`Ctrl+Shift` 放開時誤觸）；設定提供 `Shift 鍵位置`（`兩側皆可`／`右 Shift`／`左 Shift`），遇到左 Shift 衝突時可單選「右 Shift」 |
| 3. 設定頁唯讀偵測與操作指引 | `read_win_shift_hotkey_mode()`＋AutomationId `328` | 開啟「單按 Shift 切換中英」後顯示說明列；以防 symlink 唯讀讀取 `HKCU\Keyboard Layout\Toggle` 並映射為封閉列舉（`alt_shift`／`ctrl_shift`／`both`／`none`），絕不洩漏原始登錄字串。若偵測到系統啟用 `左 Alt+Shift` 或 `Ctrl+Shift`，明確提示可改選「右 Shift」或至「Windows 設定 → 時間與語言 → 輸入 → 進階鍵盤設定 → 輸入語言快速鍵」調整 |

---

## 5. 驗收條件、回滾、預算與停止條件

### 5.1 驗收條件（Acceptance Criteria）

| ID | 驗收項目 | 通過條件 | 執行機器 |
|---|---|---|---|
| `AC-1` | Mac 跨平台 Rust 測試 | `make test-rust`（`--release --locked`，含 `shanjie-win-proto`、`shanjie-host`、`shanjie-settings`、`shanjie-tip` 可攜測試）全數通過、0 新增警告 | Mac |
| `AC-2` | 原生 Windows Rust 測試 | `cargo +stable test -p shanjie-win-proto -p shanjie-host -p shanjie-tip -p shanjie-settings` 全數通過、0 失敗，且明確覆蓋：(1) `shift_tap` 全部狀態機測試；(2) `REOPEN` 組字中送 `T_SET_ASCII(false)` 與 `SYNC_WRITE` 遭拒回滾單元測試；(3) `OnChange(OPENCLOSE)` 雙向（`1 -> 0` 加入 `ascii_dims` 與 `0 -> 1` 清除 `ascii_dims`，零重入 `SetValue`）單元測試；(4) `config_for_shift_tap` 60 s 閒置斷線後刷新與無 host 管線不啟動 `CreateProcessW` 單元測試；(5) `IdleModeHintTracker` 換焦點／30 秒閒置／剛切換不重複／組字中不顯示／關閉時不顯示單元測試與 `modehint` 朱紅「中／英」色票測試；(6) `settings` 28 鍵白名單與 `read_win_shift_hotkey_mode` 解析測試 | Windows 建置與測試主機 |
| `AC-3` | WinUI 3 設定程式建置 | `windows/settings-ui`（`shanjie-settings.exe`）於 Windows 原生編譯通過（零編譯錯誤） | Windows 建置與測試主機／CI |
| `AC-4` | 測試 VM 實打與設定 UI 驗收（預設關＋開啟） | 於乾淨 Win11 25H2 測試 VM 實測並每步截圖：(a) 預設 `ShiftToggle=0` 下於記事本單按 Shift 不切換、仍打中文「測試」、工作列維持「解」；(b) 啟動 `shanjie-settings.exe` 切到 Page 1（`選字`），以截圖與 UIA 確認 `308` 預設關閉、`309` 停用、`328` 隱藏；透過 UI 切開 `308` 確認 `309` 啟用、`328` 顯示衝突說明與系統熱鍵偵測文字並寫入 HKCU `ShiftToggle=1` 熱重載生效；(c) 回到記事本確認閒置單按 Shift 切英（以短間隔 `burst` 拍到游標旁朱紅框「英」提示＋工作列「英」＋打 `s u 3` 出 `su3`）、再單按 Shift 回中（`burst` 拍到實心朱紅「中」提示＋工作列「解」＋打「測試」），並確認切回記事本首鍵浮現一次模式提醒；(d) 組字中（`他很喜歡`）單按 Shift 保留組字並接打英文（`他很喜歡abc`、Enter 上屏）；(e) 於 `shanjie-settings.exe` 將 `309` 改選「右 Shift」（`ShiftSide=1`），確認記事本單按左 Shift 不切換、單按右 Shift 切換，再切回「兩側皆可」；(f) `Shift+A`／`Shift+.` 不切換模式；(g) `Ctrl+Space` ↔ 單按 Shift ↔ 工作列圖示交替一致（含無須連按兩次）；(h) 測試完畢還原 `clean-base` 關機（`RECOVER-RESULT vm=Off checkpoints=clean-base marker=absent`） | Windows 測試 VM（單趟、與其他 VM 任務錯開） |
| `AC-5` | 文件與公開文字閘 | `docs/spec/windows-tip.md` 與 `docs/windows/install.md` 同步更新；公開文字閘掃描 0 命中（無私人路徑、IP、帳號或主機名） | Mac |
| `AC-6` | 雙 fresh verifier 與 CI | 兩名 fresh `pilotfish-verifier`（程式規格審查＋結果驗收）皆回傳 `CONFIRMED` 且 0 未處置 P0–P2；PR 的 GitHub Actions CI 全綠（含 `windows`、`windows-msi`） | Mac＋GitHub Actions |

### 5.2 回滾、預算與停止條件

| 面向 | 規則 |
|---|---|
| 回滾策略 | 本片獨立於 `feat/win-shift-toggle` 分支與專用 worktree；若發現無法在範圍內解決之設計阻礙或回歸，放棄／還原該分支即可零殘留回到 `origin/main`（`d6f870b7`）；已寫入 HKCU 的 `ShiftToggle`/`ShiftSide` 在舊版 `Settings::from_lookup` 中會自動忽略 |
| 執行預算 | 契約審查上限 2 輪 `REVISE`；每輪遠端測試腳本須先通過 fresh `pilotfish-verifier` 才上測試主機；單次測試 VM 執行不超過 20 分鐘 |
| 停止條件 | (1) 需要改動 `core/`（超出本片授權，須先回報指揮）；(2) 發現無法避免之系統層級 UAC／UIPI／TSF 死鎖或跨 App 崩潰；(3) 測試主機或 VM 狀態不乾淨（`dirty` 或非 `clean-base`）須立即停手回報；(4) 達審查輪次上限仍留有未處置 P0／P1 |
