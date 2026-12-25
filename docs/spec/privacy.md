# 隱私

這份寫的是現在的行為。

輸入法看得到使用者按的每一個鍵與游標前的文字，所以這份把「什麼會被記、什麼會被送出去、什麼絕對不會」逐項寫成可以測的規則。學習檔的內容與演算法見 `docs/spec/learning.md`；前文如何影響選字見 `docs/spec/decoder.md`；沙盒、簽章與更新的機制見 `docs/spec/install-and-update.md`；C ABI 的回傳碼見 `docs/spec/c-abi.md`。

## 1. 範圍與總則

- 輸入法程序（`善解輸入法.app/Contents/MacOS/shanjie`）會碰到的使用者資料只有：組字與候選、游標前的文字、前景 App 的 bundle ID、學習檔、偏好設定。
- 目前的程式裡沒有任何雲端功能、帳號、遙測，也不讀剪貼簿、不發 Apple events、不建 XPC 連線（例外：§12 的試做，連到自己 App 裡的模型服務與讀畫面的小幫手）、不用鑰匙圈。核心（Rust）沒有網路程式碼。
- 輸入法只啟動一個子程序：使用者開「善解設定…」時的設定程式 `善解設定.app`（`docs/spec/macos-shell.md` §9）。它繼承輸入法的沙盒（§2），只經兩條 pipe 和輸入法交換資料，不寫檔、不寫日誌；剪貼簿只在使用者於試打框自己拷貝、剪下、貼上時使用，診斷紀錄的複製一律由輸入法寫入（§11）。它收到的使用者資料是設定的快照：偏好設定的值、各 App 設定裡的 bundle ID、模型清單，以及診斷紀錄的全文，後者只在診斷預覽開著時傳送（§11）。視窗關上，設定程式就結束，這些資料也跟著它的記憶體消失。
- 唯一的對外連線是更新探測（§8）。
- 殼不需要任何權限，會讀兩個系統層級的數值：距離上一次滑鼠按下的時間（判斷 Shift 是不是單按，`Shell.mouseAgo`），以及修飾鍵事件的累計數（診斷紀錄 §11，只在記憶體裡和輸入法收到的數量比成「全部、部分、沒有」三個值）。兩者都不含按了哪個鍵、打了什麼字。
- 診斷紀錄（§11）存在輸入法程序的記憶體裡；預覽開著時，全文另有一份在設定程式的記憶體裡供顯示。只有使用者按「複製診斷紀錄…」、看過全文、按「複製」時，輸入法才把它寫進剪貼簿。
- 組字、候選、前文、送出的文字、路徑、bundle ID 不進任何日誌、錯誤訊息、當機報告（§3、§4）。診斷紀錄（§11）不是日誌：它在記憶體裡記 bundle ID，只經使用者的複製離開程序。
- 寫到磁碟的使用者內容只有學習檔（§6）與偏好設定（§7）；都只在使用者本機，不上傳。例外：`scripts/spike-screen.sh` 建的開發版另外寫灰字訓練紀錄（§12.1），同樣只在本機。
- 輸入法在 App 沙盒裡執行，entitlements 只有四個鍵（§2）。對外不說「輸入內容無法外流」，因為沙盒擋不住把輸入內容送出去；對外的說法是：輸入法在 App 沙盒裡執行；更新由另一個不在沙盒裡、只會更新已安裝那一份善解的小程式完成。

## 2. 程序的權限

- 正式版輸入法的 entitlements 恰好四個鍵，建置與簽章時都逐鍵比對（`scripts/check-entitlements.sh`，以及 `release.yml` 的 `verify()`）：
  - `com.apple.security.app-sandbox = true`；
  - `com.apple.security.network.client = true`（只為了更新探測）；
  - `com.apple.security.files.user-selected.read-only = true`（只讀：「匯入自訂方案…」開啟面板選到的那一個檔；不給寫入、不存 security-scoped bookmark，授權在程序結束時失效）；
  - `com.apple.security.temporary-exception.mach-register.global-name = [<bundle ID>_Connection]`，必須逐字等於 Info.plist 的 `InputMethodConnectionName`，由 `BUNDLE_ID` 產生，不寫死。
- 設定程式 `善解設定.app` 的 entitlements 恰好兩個鍵，同樣逐鍵比對：`com.apple.security.app-sandbox = true` 與 `com.apple.security.inherit = true`。它因此繼承輸入法程序的沙盒與上面四項權限，自己不另外加任何權限。
- Sparkle 的程式碼位置與 `善解更新.app` 沒有 entitlements；安裝程式（`com.nyanako.shanjie.installer`）沒有 entitlements。
- 輸入法程序寫入的檔案只有學習資料夾 `~/Library/Application Support/shanjie`（沙盒版實際在 container 裡）與 `UserDefaults.standard` 的偏好設定。container 外不讀也不寫。沒有其他快取、暫存檔或日誌檔（例外：§12.1 的灰字訓練紀錄，也在 container 裡）。
- 讀取：模型、詞庫與詞包都來自 bundle 的 `Resources`；全部隨附二進位資產（主詞庫預編譯檔 `lexicon-core.sjlx`、會意模型 `tinylm.sjtl`、通語 `bigram.sjlm`、索引 `bigram.sjli`、常談 `colloquial.sjlm`、辨類 `classes.sjc`、承接 `kn.sjkn`、三元表 `trigram*.sjt3` 與預測索引主詞庫部分 `predidx-core.sjpi`）在記憶體優先（預設）時皆僅於載入期建立暫時唯讀映射（`TempMapped`，位於內層作用域、保證早於 `File` 釋放）完成驗證，驗證後立即解除映射（0 個持久 `mmap` VMA）並保留同一已開 `File` handle 改由 `BlockFile` 讀取——其中 `tinylm.sjtl` 以直接定位 I/O 繞過 `BlockCache` 串流進可回收匿名 `WeightScratchSlot`（模式 A 已退役 Apple 33 塊逐矩陣 Mach 可清除記憶體 slab，`docs/spec/semantic-rerank.md` §2.4），其餘資產經行程內共用 4 KiB 固定容量 `BlockCache` 隨需讀取；速度優先時這些資產都改為持久唯讀映射、不經 `BlockCache`（`docs/spec/c-abi.md` §5.6）；系統標點表來自 `/System/Library/PrivateFrameworks/CoreChineseEngine.framework`，不寫任何檔。
- 沙盒版第一次啟動時，系統把舊版（沒有沙盒）的學習資料夾與偏好設定搬進 container；移轉清單 `container-migration.plist`（`Move = [${ApplicationSupport}/shanjie]`）只放在正式 bundle ID 的組建，開發版與拋棄式組建不帶，所以不會搬走真正的學習資料。偏好設定不在清單裡，系統自己搬。
- 例外：`scripts/spike-screen.sh` 建的開發版另外帶模型服務 `善解灰字.xpc`（§12）。它的 entitlement 只有 `com.apple.security.app-sandbox = true`，沒有網路權限，只讀自己 bundle 裡的模型檔。輸入法本體多一個 `mach-lookup` 例外，只給讀畫面的小幫手。
- 本機組建預設用開發版 bundle ID（`com.nyanako.inputmethod.shanjie.dev`），不碰正式 ID 的資料；`scripts/check-app.sh` 在 `CI` 未設定時拒絕執行正式 ID 的組建。

## 3. 日誌

- **白名單**：輸入法的 Swift 程式只能用 `os.Logger`，訊息只能是靜態字串與 C ABI 回傳碼。不得內插任何其他值（keyCode、字元、游標位置、數量、路徑、bundle ID、組字、候選、送出內容都不行）；不得用 `.public`，也不得用 hash 遮罩；不得用 `print`、`NSLog`、`debugPrint`、`dump`。
- 日誌的 `Logger` 只有幾個：外殼 `Log.shell`（category `shell`）、設定程式的啟動器（`SettingsLauncher.swift`，category `settings`，只有 `docs/spec/macos-shell.md` §6.1 列的兩行固定訊息）、更新（`Updater.swift`，category `update`）、安裝程式、`善解更新`。設定程式本身不寫日誌。
- 例外三處：
  - 灰字試做的 category `ghost` 與 `screen`（§12），只有數字與固定字串；灰字訓練紀錄的失敗也記在 `ghost`，只有「write」「clear」「expire」與錯誤碼；
  - `善解更新` 的 `exitQuietly` 以 `.public` 記一個 `StaticString`（編譯期字面值，不可能帶使用者內容）；
  - Sparkle 自己的日誌（`SULog`）用 `%{public}` 並寫到磁碟，內容是路徑、網址與錯誤，沒有輸入內容；這不是善解的程式碼，無法改。
- 學習檔讀寫模組（`core/src/learn_store.rs`）不記日誌：路徑與紀錄只以資料的形式離開那個模組。
- 當機報告：`fatalError`、`precondition` 不得內插任何值；禁用 `try!`；裝著輸入文字的型別不得是 `Error`，也不得實作 `CustomStringConvertible`／`CustomDebugStringConvertible`。

## 4. 核心的錯誤與 panic

- C ABI 的每個匯出函式都包 `catch_unwind`，並安裝靜音的 panic hook（`core/src/ffi.rs` 的 `guard`、`quiet_panics`）；panic 變成回傳碼 4（`SHANJIE_ERR_INTERNAL`），不印 payload。
- `panic = "abort"` 時建置失敗（`compile_error!`）：靜音機制依賴 unwind。
- 核心的所有 `Err` 與 panic 訊息只帶錯誤種類與長度，不含輸入的讀音、文字或路徑。
- `unsafe` 只在這幾處：C ABI（`ffi.rs`）；唯讀檔映射與匿名緩衝原語（`mmap.rs`：(a) `open_regular_file` 於 Windows 呼叫 `GetFileType`（沿用既有開檔旗標、不加 `O_NOFOLLOW` 以維持開發測試符號連結）；(b) 非 `Send`/非 `Sync`/不可封存的暫時映射 `TempMapped::from_open_file`、`TempMapped::from_block_file`（供啟動／建表一次性掃描在已驗證 `BlockFile` 的同一個開啟 fd 上建立暫時唯讀檢視，置於內層詞法作用域以確保任何路徑皆早於 `File` 解除映射，檢視存活期間同受不得原地改寫或截斷檔案之前提約束；`BlockFile` 是速度優先的映射底層時不另映射，檢視借用那份 `Mapped` 並持有它的 `Arc`，`Drop` 不解除映射）、`TempMapped::deref`（`slice::from_raw_parts`，切片生命期嚴格綁定 `TempMapped` 本身）與其 `Drop`，Unix 用 `mmap`/`munmap`、Windows 用 `CreateFileMappingW`/`MapViewOfFile`/立即 `CloseHandle`/`UnmapViewOfFile`，供全部隨附二進位資產——主詞庫 `lexicon-core.sjlx`（第 2 版起含數字表）、英文混打自動表 `english-auto.sjea`、會意 `tinylm.sjtl`、通語／常談 `.sjlm`、索引 `bigram.sjli`、辨類 `classes.sjc`、承接 `kn.sjkn`、三元表 `trigram*.sjt3` 與 `predidx-core.sjpi`——於載入期驗證後即徹底解除映射並轉為 `BlockFile`（記憶體優先時 0 持久 `mmap` VMA；速度優先時這些資產都改走 (c) 的 `Mapped`）——`core/src/block_cache.rs` 含 **0 處 `unsafe`**，僅用標準函式庫同步定位 I/O `FileExt::read_at`/`seek_read`；(c) 消耗型型別狀態 `StagedMapped` 與封存後的持久 `Mapped`（記憶體優先時出貨資產無持久 `mmap` VMA；速度優先時用在上列全部隨附二進位資產，見本條「載入模式是速度優先」那一句）：Unix 的 `mmap`/`munmap` 與 Linux `madvise(MADV_DONTNEED = 4)`，Windows 的 `CreateFileMappingW`/`MapViewOfFile`/`UnmapViewOfFile` 與 RAII `OwnedSection::drop` 的 `CloseHandle`，以及 `StagedMapped::seal()` 透過 `ManuallyDrop` 執行的先映射新視圖再解除舊視圖；(d) Unix 專屬（`#[cfg(unix)]`）獨佔匿名可寫緩衝 `AnonBuf<T: Zeroable>`：`mmap(MAP_PRIVATE | MAP_ANON)`（對齊 ≤ 4096、非 ZST、`byte_len <= isize::MAX`、核心按需填零）、`as_slice`/`as_mut_slice`（`slice::from_raw_parts`/`from_raw_parts_mut` 嚴格綁定 `&self`/`&mut self`）、`Drop` 呼叫 `munmap`，以及所有權語意等同 `Box<[T]>` 的 `#[cfg(unix)] unsafe impl Send/Sync`（非 Unix／Windows 為純安全 `Box<[T]>`／`Vec<T>`），供 `TinyLm::Scratch`、`TinyLm::WeightScratchSlot`（`AnonBuf<u8>` 與 Apple `AnonBuf<f32>`）、`BlockCache` 分片緩衝與 `PagedF64`/`PagedU32` 使用；(e) macOS 單元測試輔助 `mmap::test_util::macos_rusage_info_v4`（`#[cfg(all(test, target_os = "macos"))]`，對 8 位元組對齊之 512 位元組 `[u64; 64]` 緩衝呼叫 `proc_pid_rusage(RUSAGE_INFO_V4)` 供 `macos_resident_bytes`／`macos_phys_footprint_bytes` 共用讀取））以及上述各載入器與 `mmap::tests` 單元測試呼叫 `TempMapped::from_open_file`／`StagedBytes::open_staged`／`StagedBytes::open_staged_mode`／`StagedMapped::open_bounded`（`tinylm.rs`、`lexbin.rs`、`english_auto.rs`、`trigram.rs`、`lm.rs`、`lmidx.rs`、`predidx.rs`、`mmap::tests`；驗證期間與檢視存活期間檔案不得原地改寫或截斷）的呼叫點；數字表從 `lexicon-core.sjlx` 的 `BlockFile` 隨需讀，不另開映射、不加 `unsafe`（`docs/spec/lexicon-binary.md` §4.4）；會意在 Apple 平台的 33 塊逐矩陣 Mach 可清除記憶體（`PurgeableSlab`）記憶體優先時不用（模式 A 統一定位串流，`docs/spec/semantic-rerank.md` §2.4）；速度優先時出貨程式會用（見本條「載入模式是速度優先」那一句）：`tinylm.rs` 的 `purgeable` 模組（`#[cfg(target_vendor = "apple")]`，Apple 的 `cargo test` 另以它做 SME panel 位元測試）呼叫 `<mach/vm_map.h>` 的 `vm_allocate`／`vm_deallocate`／`vm_purgable_control` 與讀 `mach_task_self_`／`vm_page_size`；學習檔的 `fcntl`（`F_BARRIERFSYNC`／`F_FULLFSYNC`）與 `geteuid`（`learn_store.rs`）；取本地日期的 `time`／`localtime_r`、Windows 的 `GetLocalTime`（`learn.rs`）；會意在 Apple 平台（macOS；iOS 在 CI 只檢查編譯，測試只在本機模擬器跑）走 Accelerate 的 `cblas_sgemm`、`vvtanhf`／`vvexpf`（`tinylm.rs`），以及 `tinylm.rs` 的 Apple `pthread_sigmask` FFI（`with_signals_blocked`，以 `SIG_BLOCK`／`SIG_SETMASK` 包住最底層的 SME／Accelerate `cblas_sgemm`／vForce 呼叫）與 `BLASGetThreading`／`BLASSetThreading` FFI（`tinylm.rs`，`<vecLib/thread_api.h>`，逐執行緒將 `cblas_sgemm` 設為單執行緒並於離開時還原；這兩個函式是 macOS 15／iOS 18 才有的，以 `dlsym(RTLD_DEFAULT, …)` 在執行時查找、不強連結，所以不拉高 core 的載入下限，查不到就略過切換）；會意在具 ARM SME／SME2 的 macOS aarch64（`tinylm_sme.rs`）：`global_asm!` logits 核心進入點（`_shanjie_sme_rdsvl`、`_shanjie_sme_q8_m1`、`_shanjie_sme_q8_small_m`、`_shanjie_sme_panel_fmopa`，透過 `gemm_q8_direct_stream` 吃 `PANEL_COLS` 對齊的 `q_buf` 切片）、`sysctlbyname` CPU 功能探針，以及速度優先的 SME logits 與測試共用的 `slab_as_bytes`：綁定 `PinGuard` 生命期、以 `slice::from_raw_parts` 建立的具名唯讀位元組視圖；會意在 aarch64（Windows 除外）的向量化矩陣乘法（`tinylm.rs` 的 `neon`）：`#[target_feature(enable = "neon")]` 的核心函式只編進目標指令集含 NEON 的建置，`unsafe` 只用在分派處的那一個呼叫，和兩個以 `[f32; 4]` 為參數的載入、儲存函式（`vld1q_f32`／`vst1q_f32`）；會意在 x86-64 的向量化矩陣乘法（`tinylm.rs`）：`#[target_feature(enable = "avx2")]`／`"avx512f"` 的核心函式只在 `is_x86_feature_detected!` 成立後呼叫，`unsafe` 只用在那個呼叫點和切片區塊上的未對齊載入與儲存（`_mm256_loadu_ps`／`_mm256_storeu_ps`、`_mm512_loadu_ps`／`_mm512_storeu_ps`），長度前提和 Accelerate 一樣在進入前用 `assert!`（release 也檢查）；載入檢查的 SHA-256 壓縮函式（`sha256_hw.rs`，三份結果相同：純量、aarch64 的 SHA2 指令、x86-64 的 SHA 指令）：x86-64 的 Windows 與 Linux 在 `is_x86_feature_detected!` 的 `sha`、`ssse3`、`sse4.1` 都成立時、aarch64 的 Linux 在 `is_aarch64_feature_detected!("sha2")` 成立時、macOS 的 aarch64 由編譯期條件（`sha2` 是目標的基線）用硬體那一份，其餘（含 iOS 與 aarch64 的 Windows，CI 在這兩處只編譯、不跑測試）用純量；`unsafe` 只用在每個平台分派處的那一個呼叫，和以 `&[u32; 4]`、`&mut [u32; 4]`、`&[u8; 16]` 為參數的載入、儲存函式（`vld1q_u32`／`vst1q_u32`／`vld1q_u8`、`_mm_loadu_si128`／`_mm_storeu_si128`，x86 的指標只做 `.cast()` 轉型），長度由型別保證；會意的列切分常駐池（`tinylm.rs` 的 `rowpool`，`docs/spec/semantic-rerank.md` §2.4）：一次乘法把 3 個工作放進共用佇列時，把它們借來的切片參考的生命週期延長成 `'static`（一處 `transmute`）；呼叫端在 3 個工作都結束之前不返回、也不 unwind，各段的 `c` 由 `split_at_mut` 切出、互不重疊，不變條件寫在那一處的 SAFETY 註解；`Send` 來自欄位型別，沒有 `unsafe impl`；跨平台記憶體回收（`SEC-3B-06`、`SEC-3B-07`、`SEC-3B-09`）：Windows 常駐程序（`windows/host/src/{engine,server}.rs`）的 `CreateMemoryResourceNotification(LowMemoryResourceNotification)`（以 RAII `OwnedHandle` 封裝，失敗回退 30 秒休眠）、`WaitForSingleObject`、`SetProcessWorkingSetSizeEx(GetCurrentProcess(), usize::MAX, usize::MAX, SETPROCESSWORKINGSETSIZEEX_FLAGS(0))`（僅在 `SHARED` 鎖外且僅於啟動完成、低記憶體／閒置回收或實際置換舊引擎後呼叫）與 `shanjie_engine_trim_memory`；Linux 引擎（`linux/engine/src/{main,ibus}.rs` 與共用 `windows/host/src/engine.rs`，僅限 `#[cfg(all(target_os = "linux", target_env = "gnu"))]`）於單執行緒啟動期（`fork` 與建立工作執行緒之前）呼叫 `libc::mallopt(libc::M_ARENA_MAX, 2)`，以及於啟動載入完成、閒置回收與實際置換舊引擎後呼叫 `libc::malloc_trim(0)`。 載入模式是速度優先（`docs/spec/c-abi.md` §5.6）時另用到 main 已出貨過的三組，沒有新增 `unsafe` 型別：`mmap.rs` 的 `StagedMapped::open_bounded`（呼叫點在 `lexbin.rs`、`english_auto.rs`、`trigram.rs` 的 `StagedBytes::open_staged_mode`（通語、索引、辨類、承接、連文表與常談都經它）與 `predidx.rs` 的 `open_mode`）、`seal()` 與 `Mapped`（`deref`、`Drop`、`unsafe impl Send/Sync`；Windows 上另保留驗過的 `File`），`tinylm.rs` 的 `PurgeableSlab`（`vm_allocate`、`vm_purgable_control`、`vm_deallocate`），與 `tinylm_sme.rs` 的 SME 核心（原始指標前先查長度）。映射與 slab 只放唯讀的隨附模型權重，不放激發值、logits 或任何使用者衍生資料。
- 學習紀錄在送出之後的處理（`engine.rs` 中送出後學習的區塊）自己有 `catch_unwind`：學習失敗不影響已經送出的文字。

## 5. 隱私閘門（privacyGate）與前文

### 5.1 閘門

- 下列任一情形，學習停止、不讀前文：
  - 安全輸入開著（`IsSecureEventInputEnabled()`；密碼欄、終端機的 Secure Keyboard Entry）；
  - 前景 App 在學習拒絕清單內（密碼管理器：`com.1password.1password`、`com.agilebits.onepassword7`、`com.bitwarden.desktop`、`org.keepassxc.keepassxc`、`com.apple.Passwords`、`com.apple.keychainaccess`）；
  - 讀不到 bundle ID（空值也算）。判斷不了就擋。
- 拒絕清單只在殼裡查表，不傳給核心、不記日誌、不存檔；使用者的「這個 App 用聊天設定」選擇不影響它。清單裡的 bundle ID 是依公開資料整理，沒有逐一在本機核對。
- 閘門在每次可能學習的核心呼叫之前取樣，並且每次都傳給核心（重建後的引擎預設是停用）。選單在閘門生效時顯示一列不可點的「學習已暫停（安全輸入）」或「學習已暫停（此 App）」，固定字串，不含 App 名稱。
- 英數直通（Command、Control、Caps Lock 組合鍵與英文輸入）不暫存也不學，所以密碼與 `sudo` 不進任何狀態。帶 Option 的組合鍵也直通，例外是中文模式下 Option 或 Option+Shift 加主鍵區的鍵（`docs/spec/keys-and-composition.md` 規則 1o）：那個鍵的全形字元像標點一樣進組字區，Enter 才送出；它是標點單位，不學。英數模式下這些鍵出的是不帶 Option 的字元，組字區空時由殼直接送給 App，不經核心、不暫存。
- 終端機類 App 的學習照常開（使用者常在終端機打中文）；學習只收「注音模式下在候選窗改選、或從預測列選取的中文詞」與逐字改選處附近的連續漢字。

### 5.2 前文（游標前的文字）

- 殼在組字開始時讀一次，只在記憶體：不寫檔、不寫偏好、不記日誌、不經 C ABI 回傳（例外：§12.1 的灰字訓練紀錄會存給灰字模型的那一份）。
- 不讀的情形：閘門生效；沒有插入點；組字區有 marked text（marked range 長度為 0 或 `NSNotFound` 才算沒有）。
- 一般 App：向 App 要最多 256 個 UTF-16 單位，回傳的字串更長時只取最後 256 個並視為被截過；被截過時先去掉開頭可能被切斷的第一個 grapheme；從最後一個換行（Swift `Character.isNewline`）或 NUL 之後開始（NUL 當換行，不刪除）；留最後 64 個 grapheme，標點、空白、英文、emoji 都保留（同一行、跨標點）。
- 終端機類 App（`com.apple.Terminal`、`com.googlecode.iterm2`、`dev.warp.Warp-Stable`、`net.kovidgoyal.kitty`、`com.github.wez.wezterm`、`org.alacritty`、`co.zeit.hyper`、`com.mitchellh.ghostty`、`com.stablyai.orca`）只傳結尾 ≤ 2 個漢字，因為終端機的一行裡有指令與輸出。內建終端機面板的編輯器與編輯區是同一個 bundle ID，不在清單內（已知限制）。核對過 Info.plist 的 `CFBundleIdentifier` 的有 `com.apple.Terminal`、`com.googlecode.iterm2` 與 `com.stablyai.orca`，其餘依公開資料整理。
- 核心只留用得到的長度：`self.left` 是結尾 ≤ 2 個漢字；`left_full` 是載入的會意模型宣告的前文長度 L 個字元，或（模型沒宣告 L 時）結尾 2–32 個 ASCII 字母的英文詞加一個空白，否則空。`left_full` 不經 C ABI 回傳、不寫學習檔、不跨程序、不給任何網路功能；會意工作只帶最後 L 個字元。
- 前文重現項（`docs/spec/decoder.md` §4.6）另外多保存一個集合：前文最後 64 個字元裡兩個都是漢字的相鄰字元對（至多 63 個）。它不是原文，但從它可以拼回前文裡大部分的漢字片段，所以照原文的等級對待；英數與標點的字元對不收，密碼、網址、指令這類內容不進集合。它是引擎自己的欄位，只在記憶體；每次設前文都從新的前文重建；不經 C ABI 回傳（沒有讀出內容的函式，只有個數給測試用）、不進 `ShanjieOutput`、不寫學習檔、不寫 log、不跨程序、不給任何網路功能，也不在引擎之間共用的結構裡。字對集合本身不進重排工作；工作帶每條候選的加分與重排索引（`docs/spec/semantic-rerank.md` §3.1.1），是建工作時從它算出來的數字。和集合一起多記一個數：前文截到 64 之後的純量值個數（0–64，決定候選池的加重要不要生效），和集合同時重建、同時清除，同樣沒有讀出它的函式。學習照舊：使用者接受的字可能被學習記下，鍵仍只有 ≤ 2 個漢字。
- 送出、Esc、重置、回傳碼 4、自動送出、規則 22 的直通都清掉前文（`left`、`left_full` 與漢字對集合一起清）；換會意模型只清 `left_full`。不重讀前文的組字開始（Ctrl+\ 等在空組字區開始組字的鍵）：`key()` 進來時組字區是空的、而且上一個鍵之後沒有設過前文，核心先清掉前文，所以 Backspace 刪到空、只有未完成符號時按 Esc 之後，舊前文不會用在下一次組字上。接受的殘留：已排進佇列的重排工作複本活到那次執行結束；Rust `String`、`HashSet` 與 Swift 字串釋放時不清零；工作複本裡的加分與重排索引釋放時也不清零；預測列工作（`PredJob`）裡各起點的前文 `before` 與學習權重複本 `weights`（`docs/spec/prediction.md` §3.3 第 8 步）活到工作釋放，釋放時不清零；會意模型 `TinyLm` 內部的兩份可重用推論緩衝區（重排用的 `scratch` 與預測列用的 `pred_scratch`，各是一個 `ScratchSlot`，都由 `trim_memory()` 回收；`docs/spec/semantic-rerank.md` §2.4）存放由先前前文與候選在隨附模型權重下算出的中間 `f32` 激發值、K／V 與 logits（雖非原文與 token ID，但在數學上由其推導；`pred_scratch` 另外保留預測列上一次呼叫的前綴快取：最多 `ctx`（64）個前綴 token ID（即起點前文 `key_for_pred` 的字，`f32::from_bits` 存放）與它的 K／V、殘差（`PredCache`，只配給 `pred_scratch`），供下一鍵比對重用，照原文等級對待，與其他緩衝區同樣在 `AnonBuf` 裡，由 `trim_memory()` 回收或隨 `TinyLm` 釋放時 `munmap`；引擎清前文時（送出、Esc、重置、回傳碼 4、自動送出、規則 22 的直通，`clear_left`）與前文被設為空時（`set_left_context("")`，例如密碼欄）一併忘掉（`TinyLm::forget_pred_prefix`：世代 `pred_epoch` 加一，不再重用，每個寫過的 token 格填 0；K／V 與殘差列和其他緩衝區一樣留到被覆寫或回收；預測列工作正占著時由它的借用在歸還前忘掉、解鎖後再檢查一次，panic 展開時也一樣；規劃在舊世代的預測列工作不打分、不把舊前文寫回快取）；引擎釋放時（`Engine` 的 `Drop`）也一樣忘掉，所以留在別的引擎或 `ShanjieShared` 手上的同一個模型不帶著它的前文；快取釋放前（`PredCache` 的 `Drop`：`trim_memory()`、歸還時回收、模型釋放、panic 展開）先把每個寫過的 token 格填 0；不經 C ABI、日誌或檔案外流；含敏感情境無左文中文組字重排，與基準版未歸零的 32.5 MiB `Malloc Large (empty)` 屬同一本機行程記憶體邊界），各緩衝區保留至歷史高水位長度，後續呼叫只覆寫當次 `[0..need]`（走 `ll_batch` 時不觸碰 `kv`），超過 `need` 的尾段與未再覆寫的 `kv` 保留先前值直到被等長或更長的呼叫覆寫或隨 `TinyLm` 釋放，且不經 C ABI、日誌或檔案外流，每次使用前必完整覆寫（前綴快取例外：只在 token 逐一相同的開頭列重用，其值與重算逐位元相同），絕不影響後續輸出。行程內共用的 4 KiB `BlockCache`（`core/src/block_cache.rs`，`pub(crate)` 模組私有）與會意權重串流槽 `WeightScratchSlot`（`core/src/tinylm.rs`，由 `trim_memory()` 回收）僅存放靜態唯讀隨附模型與索引檔案位元組（`BlockCache` 硬上限 ≤ 8.00 MiB 桌面／≤ 4.00 MiB iOS；Route A logits 的 `c_chunk` 是函式自己持有的 `Vec<f32>`（元素在堆積上），於 `mul_logits` 返回前釋放（釋放不清零），絕不留存於 `WeightScratchSlot`），絕不存放任何使用者輸入文字、前文、激發值、logits、選字記憶或自訂方案。

## 6. 學習檔

- 位置 `~/Library/Application Support/shanjie/learning.tsv`（路徑由 `FileManager` 算出）；核心建立資料夾，權限 0700 並檢查擁有者，不符時改正為 0700。
- 檔案：權限 0600；開啟用 `O_NOFOLLOW`；寫入用固定名稱的暫存檔 `learning.tsv.tmp`（先 unlink，`create_new`、`O_NOFOLLOW`、0600），寫完 `F_BARRIERFSYNC`（失敗改 `F_FULLFSYNC`）再 rename；附加寫入只對既有的、屬於自己的一般檔，沒有 group/other 權限位元、只有一個連結、至少有檔頭、上限 16 MB 之下。
- 載入：`O_NOFOLLOW|O_NONBLOCK`，fstat 必須是一般檔，上限 16 MB；檔頭錯或超過上限，改名為 `learning.tsv.corrupt`（0600，只留一份）。
- 內容只有：前文鍵（≤ 2 個漢字，或句首的 `^>` 加下一個音節的讀音，或新詞的 `#`，或空字串表示全域）、讀音、詞、權重、日期。寫不回原樣的紀錄（欄位含 tab、換行、控制字元，讀音含空音節，鍵、權重、日期不合法）不寫，載入時逐行略過。
- 什麼會被學：
  - 只有在候選窗改選、或從預測列選取，才學；沒有改選的送出不新增任何字，只更新既有新詞的權重與日期。
  - 逐字改選學到的新詞，是送出文字裡含改選字的一段 2–4 個連續漢字（遇標點、非漢字、功能字切開，其中最多 3 字沒被改選），所以每次逐字改選，檔案裡最多出現改選處附近連續 6 個漢字（改選的那一段 ≤ 4 字，加前面 ≤ 2 字的前文鍵）。
  - 學習檔不含沒被改選、也沒從預測列選過的內容；不含前文的原文（`left_full` 與漢字對集合不落地）。
- **清除**：選單「清除選字記憶…」先跳 `NSAlert`（不在選單裡二次確認，也不阻塞輸入法）。確認後刪除記憶、尚未寫入的學習，以及 `learning.tsv`、`learning.tsv.tmp`、`learning.tsv.corrupt` 三個檔；資料夾與不備份旗標保留。刪除失敗時顯示「清除選字記憶失敗」，不假裝成功。提示窗文字說明：清除只刪本機檔案，已進 Time Machine 備份或本機快照的副本不受影響。沒有成功開過學習檔（沒有 store）時清除回報失敗。
- **備份**：預設會被 Time Machine 備份；選單「不要備份選字記憶」在資料夾上設 `isExcludedFromBackup`（設在資料夾，不設在檔案，因為清除會刪檔）；失敗時旗標與勾選不變。
- 學習檔無法開啟或核心回報寫入失敗時，選單多一列不可點的「選字記憶無法存檔」。
- 加密：靠 FileVault，不另加密。

## 7. 偏好設定中的 App 識別

- 其他 App 的 bundle ID 預設不存、不傳給核心、不記日誌。例外：診斷紀錄（§11）預設開，把清理過的 bundle ID 留在記憶體裡（不寫檔），可關。
- 唯一的例外：使用者在選單或設定頁對某個 App 切換「聊天／書面」之後，該 bundle ID 與 `chat`／`formal` 存在輸入法自己的 `UserDefaults`（鍵 `appProfiles`）。新的值與內建判斷相同時，該項移除；空字典時整個鍵刪掉。
- 聊天／書面的自動判斷用內建清單查前景 App 的 bundle ID（`NSWorkspace.frontmostApplication`），結果以列舉傳給核心，bundle ID 本身不傳。
- 設定頁「App 設定」用 `NSWorkspace` 取 App 的名稱與圖示，只在視窗裡顯示。

## 8. 連網與更新

- 輸入法程序的連線只有 Sparkle 的更新探測：只查資訊、不開視窗；背景檢查在「自動檢查更新」開著（預設開，設定頁可關）時每天最多一次（上次檢查距今未滿一天則不查；時鐘被往回調時不被卡住）；第一次檢查在啟動一分鐘後，之後每小時看一次是否到期；使用者在設定按「立即檢查」不受開關與一天一次限制。
- 只有 release workflow 建的正式版與更新測試版（Info.plist `ShanjieUpdateBuild`）才啟動更新服務；本機建置不讀正式 feed。
- feed 網址釘在 Info.plist 的 `SUFeedURL`，不讀偏好設定裡的值；Sparkle 排程相關的偏好鍵與跳過版本鍵在每次檢查前清掉；委派只允許資訊探測。
- 探測不送使用者內容；`SUEnableSystemProfiling` 為 false；feed 要求簽章（`SURequireSignedFeed`）；更新只在使用者按下之後才安裝。
- 更新連線用 Sparkle 預設的 session，不是 ephemeral。
- 失敗只記靜態字串（「update check failed」、「the updater did not start」），不記版本、網址或錯誤內容。
- 沒有逐鍵或逐句的連線，沒有雲端。若將來加入任何會送出使用者內容的功能，必須：預設關、使用者主動開啟並看到送出內容的範例與服務商現行的資料保留條款；只在使用者明確送出時送，不逐鍵送；只接受回傳本機候選的索引，不接受自由文字；金鑰存鑰匙圈、不進網址與日誌；硬逾時 2 秒、失敗退回本機結果；終端機與密碼管理器預設不送；並重新過安全審查。目前沒有這類程式碼。

## 9. 模型與資料的來源與驗證

- 輸入法不在執行時下載任何模型：模型、詞庫與詞包都隨 App 打包，路徑寫死、不可設定。
- 模型檔是自訂格式、嚴格讀檔器載入（載入失敗時關閉對應功能，不讓程序當掉）；會意小模型只能在 n-gram 的前 8 名之間重排，以及重排預測列裡未學過的項目（`docs/spec/prediction.md` §3.3 第 8 步），不能產生任意文字。
- 每個模型檔的 SHA-256 進版控（`data/*.sha256`）：CI 的 `scripts/fetch-models.sh` 與 `release.yml` 的下載在建置前核對；`scripts/build-app.sh` 與 `scripts/check-app.sh` 核對打包進 App 的檔；關於頁的模型列表來自 `data/models.tsv`，`scripts/check-models.sh` 核對。細節見 `docs/spec/release-and-ci.md` 與 `docs/spec/models.md`。

## 10. 驗證

- 日誌：`macos/Tests/ShanjieKitTests/LogTests.swift` 的 `testShellLogsNothingButStaticTextAndCodes`。另起 `/usr/bin/log stream --level debug --style ndjson`，只依行程過濾，同時擷取該行程的 stdout／stderr；先確認起始標記看得到，再重播帶標記的字串、bundle ID、路徑與左文，走過打字、滑鼠選字、非 0 回傳碼、重排、清除、備份、App 設定切換、設定視窗與缺檔的錯誤路徑，最後確認擷取內容與 stdout／stderr 都找不到任何標記，也沒有 `<private>`；並確認外殼自己的錯誤日誌（固定字串加回傳碼）確實進了擷取（正向對照）。verifier 在套用路徑加一行 `.public` 或 `NSLog` 時這個測試必須失敗。zsh 的 `log` 是內建指令，要寫 `/usr/bin/log`。
- 前文的清除與不外流：`core/tests/engine_recur.rs`（集合只含兩個都是漢字的字元對且至多 63 個、每次設前文覆寫而非累加、NULL／空字串／不是 UTF-8 歸零、每一個清除點同時清空 `left_full` 與集合、換會意模型只清 `left_full`、Backspace 刪到空與 Esc 之後不留舊前文、組字中不清、兩個共用模型的引擎各有自己的集合），`core/src/ffi.rs` 的 C ABI 測試；候選池的加重在每個清除點、NULL／空字串／不是 UTF-8 與回傳碼 4 之後不生效（`core/tests/engine_pool_recur.rs`、`core/src/ffi.rs` 的 `null_empty_and_non_utf8_left_texts_turn_the_pool_weight_off`、`pool_weight_after_code_4`）；`LogTests` 另帶 64 字前文（含 ASCII 標記與漢字對標記）跑一輪，標記不出現在 log。
- 核心的靜音 hook：`core/src/ffi.rs` 內的測試，含用預設 hook 時看得到訊息的正向對照。
- 引擎間共用部分的 handle（`ShanjieShared`，`docs/spec/c-abi.md` §5.4）不含使用者原文、前文、組字、候選或選字記憶（例外：會意模型的推論緩衝區，包括引擎還在時預測列的前綴快取，引擎清前文或釋放時忘掉，見上面的殘留）：只有模型、表（含指定詞加分表：`word-boost.tsv` 的列與那個檔的雜湊；n-gram 各檔、會意 `tinylm.sjtl`、常談、`lexicon-core.sjlx` 與 `predidx-core.sjpi` 記憶體優先時皆透過 `Arc` 共用 `BlockFile` 之 O(1) 個已開 fd，0 持久 `mmap` VMA（速度優先時這些檔都是常駐唯讀映射、不經 `BlockCache`，`docs/spec/c-abi.md` §5.6），記憶體優先時其中除 `tinylm.sjtl` 繞過快取外其餘共用 `pub(crate)` 靜態唯讀 `BlockCache`）、常開的詞庫（從文字建的，或經載入期暫時映射驗證後由 `BlockFile`＋`BlockCache` 隨需讀取的 `lexicon-core.sjlx`，`docs/spec/lexicon-binary.md`）與它封頂後的結果（都是從資料目錄的檔建出來的）、來源引擎的載入模式（`AssetMode`，一個設定值，`docs/spec/c-abi.md` §5.6）與資料目錄的路徑；其中 `Arc<TinyLm>` 持有 §5.2 所列兩份可重用的 `f32` 推論緩衝區（`scratch` 與 `pred_scratch`，屬於本機行程記憶體邊界的接受殘留，不影響後續輸出亦不外流）及僅存靜態模型權重的 `weight_scratch`。`core/src/engine.rs` 的 `shared_holds_only_models_tables_and_the_data_folder` 逐一列出欄位與型別，新增欄位就編譯不過、要重看這一條。路徑不寫進任何紀錄：`ffi.rs` 的子行程測試（含 `truncated_block_file_r2_returns_internal_without_leak`）斷言子行程的 stderr 為空、輸出不含暫存資料夾的路徑、檔名或使用者內容；`core/tests/mmap_rss.rs` 的 `tinylm_file_backed_and_external_truncation_returns_ffi_code_4` 在同一行程內外部截斷 `tinylm.sjtl`，斷言 `shanjie_rerank_run` 回傳碼 4、之後的 `shanjie_engine_rerank_apply` 回非 0 且輸出指標維持 NULL（不送出任何結果）。
- 學習檔：`core/tests/engine_newword.rs` 的 `r2_marker_characters_on_disk`、`r2_marker_characters_on_disk_with_subspans`、`r2_marker_characters_on_disk_with_a_recurring_left_text`（逐字改選一個標記字串後，標記字元只出現在含改選字的 ≤ 4 字段與前面 ≤ 2 字；沒有改選的送出不新增含標記的列；游標前的英文標記詞不出現在檔案裡；最後一個測試用會翻轉選字的 64 字前文，前文裡沒送出的漢字不在檔案裡）；`core/tests/learn_store.rs`（讀寫、損壞檔、權限；斷言失敗時不印紀錄內容）；`core/tests/engine_learn.rs` 的 `learning_panic_keeps_the_commit`。
- 閘門與清除：`macos/Tests/ShanjieKitTests/LearningTests.swift` 的 `testGatePausesOnSecureInputDenylistAndUnknownApps`、`testResetPathsWithSecureInputStoreNothing`、`testClearAsksInAWindowFirst`、`testClearRemovesFilesKeepsDirectoryAndFlag`、`testCoreClearFailureIsShown`、`testBackupIsOnByDefaultAndTheExclusionSurvivesAClear`。
- 更新：`macos/Tests/ShanjieKitTests/UpdatesTests.swift` 的 `testShouldCheckDecision`；`macos/Tests/UpdateHostTests/UpdateHostTests.swift` 的 `testFeedURLFromInfoPlist`、`testWhichChecksMayRun`。
- entitlements：CI `shell` job 的 entitlements 與 Sparkle 變造測試（`scripts/test-sandbox-mutations.sh`）與 `scripts/check-app.sh`。
- 需要真人的部分：安全輸入的三處情境（Safari 密碼欄、Terminal 開 Secure Keyboard Entry、Terminal `sudo`）；活動監視器的「沙盒」欄位是「是」。
- 已知限制：裝在使用者帳號的 `~/Library/Input Methods` 時，安全輸入期間系統會把第三方輸入法反灰，選單打不開，所以那時看不到「學習已暫停（安全輸入）」那一列。

## 11. 診斷紀錄

規格在 `docs/spec/macos-shell.md` §13。隱私上的規則：
- 欄位只有列舉、布林與清理過的 bundle ID（1–255 個 `[A-Za-z0-9._-]`，其他記 `?`）；不記打的字、組字、候選、前文、按鍵字元或鍵碼、修飾鍵事件的次數。
- 只在記憶體：Shift 最多 200 筆、其他最多 800 筆；不寫檔、不用 `Logger`／`print`／檔案 I/O；程序結束就沒了。預覽開著時，全文經 pipe 送進設定程式顯示，預覽關上或連線結束就丟棄；寫剪貼簿的只有輸入法（`docs/spec/macos-shell.md` §13.3）。
- 安全輸入期間不記 Shift（逐次的 Shift 會透露密碼裡有幾個要按 Shift 的字、用哪一側）；切換中英、換 App 這類狀態照記，所以安全輸入時的單按 Shift 仍留下一筆 `toggle`。不在安全輸入時，有 Shift 按著時打過鍵（大寫），到兩個 Shift 都放開、或下一次乾淨的按放為止只記真的切換；乾淨的按放之後的紀錄和更早打的鍵無關（`ShiftTapTests` 窮舉長度 7 以內的按鍵序列；理由是乾淨的按放之後狀態整個歸零）。
- `flags` 事件（每個 App 的每段啟用期間，修飾鍵事件有沒有都送到輸入法）只記 `all`、`some`、`none` 三個值：不記次數、不記是哪個修飾鍵。每一段的兩個起點（系統的累計數與輸入法收到的數量當下的值）只以整數存在記憶體裡，區間結束、開關關掉或改變時捨棄；輸入法收到的累計數本身留在記憶體裡到程序結束。這些數字都不進日誌與匯出，也不參與三值以外的計算。「單按 Shift 切換中英」關著時不記。輸入法在那段期間的任何一個觀察點（任何 session 的每一次按鍵與修飾鍵事件、啟用、停用）看到安全輸入，那一段就不記。殘留的風險：安全輸入期間輸入法如果完全收不到事件，也沒有任何啟用或停用，就察覺不到那段安全輸入，那一段的修飾鍵活動仍會被比成三值之一（一段期間一個值，不含次數）。
- 時間是匯出前幾秒，加上第一行的匯出時刻就能換算成時刻；紀錄留到輸入法結束，可能涵蓋好幾天，說明文字照寫。
- 記錄不新增任何 IMK 讀取。
- 不自動送出：複製前先顯示全文（不能選取，免得 ⌘C 走一般的複製）；剪貼簿用 `.currentHostOnly`，一次寫入同時帶 `org.nspasteboard.TransientType` 的項目。預設開，設定→診斷可關，關掉、打開都清空；在設定以外改這個開關時，收到 UserDefaults 的變更通知就清空，預覽開著時被清空就不複製（收不到通知的情形見 `docs/spec/macos-shell.md` §13.3）。

驗證：`DiagLogTests` 與 `LogTests`（`docs/spec/macos-shell.md` §13.4）。

## 12. 灰字與讀畫面（試做）

這是試做，和前面各節不同的地方都寫在這裡；程式裡標著 `SPIKE`，轉為正式功能前要重新設計。

- **灰字**：殼把 §5.2 的前文、組字與下面的畫面文字交給 App 裡的模型服務 `善解灰字.xpc`，由自訓的 `ghost-1.7b-v3`（`docs/spec/models.md` §15）在這台 Mac 上算出接下來的字。Ctrl+Command+J 可以切換到關閉。
- **灰字只來自模型**（自訓的，或下面的備援）。善解自己的中文預測列在 macOS 不使用（`docs/spec/macos-shell.md` §14）。沒有答案或灰字關著時什麼都不顯示；注音輸入、選字與學習和灰字開著時相同。
  - 問題只含打完的字：注音打到一半時不重問，也不取消還沒回來的問題；前文加組字不到 4 個字不問。
  - 注音打到一半時，上一個答案的第一個字有一個單字讀音以這些注音開頭（多音字任一讀音都算；不套用模糊音）就留著，否則不顯示。核心以唯讀的 `shanjie_engine_unfinished_matches` 回答。
  - 打完的字和上一個答案的開頭相同時，先顯示剩下的部分，新答案回來就換掉；新答案是空的就收起來。用 Backspace 或 Esc 收回已接受的字之後，不拿上一個答案來補。
  - **Tab**：接受畫面上的那一段，打到一半的注音先清掉。游標旁沒有地方畫灰字時當作沒有灰字。沒有灰字可接受時的 Tab、Shift+Tab 與 ↓ 見 `docs/spec/macos-shell.md` §14.2。
  - 接受過的字還沒送出時，Tab 與 Shift+Tab 吃掉，↓ 先送出。
  - 已知限制：接受灰字後直接接著打字，會先送出再開始新的組字，那時畫面上的下一段灰字不會帶過去，要等新的組字打完一個字才再問。
- **模型服務**是獨立的行程，由系統在需要時啟動，只接受包著它的那個 App 連線。它有自己的沙盒，沒有網路權限，不寫檔。行程當掉或被系統收掉時，打字不受影響。
- **服務留著什麼**：最近一次的提示（token）與由它算出的 KV 快取，用來省下一次的計算。提示送到後滿 3 秒，或換 App、停用輸入法、發現閘門生效時丟掉；釋放時不清零。30 分鐘沒有使用，或系統記憶體壓力到「嚴重」時，整個行程結束。
- **閘門**：§5.1 的閘門在每次送出、重送、改問備援、採用回答與按 Tab 接受之前都檢查；生效時不問也不接受。
- **備援**：服務不能用時（缺模型、載入失敗、反覆逾時或中斷），改把同樣的文字交給系統的 `FoundationModels`（macOS 26 以上而且 Apple 的本機模型可用時），60 秒後再試自己的模型，連續失敗則間隔加倍，最長一小時。兩者都沒有時沒有灰字。
- **讀畫面**由另一個程式 `善解讀畫面.app` 做，它不在沙盒裡，需要使用者允許「輔助使用」和「螢幕與系統錄音」。只有 `scripts/spike-screen.sh` 建的開發版有它和模型服務；`make bundle` 與發版的組建兩者都沒有、沒有對應的 entitlement，也不連線，灰字只用 `FoundationModels`。
- 範圍：只讀正在打字的那個視窗，游標所在的那一欄，往上 640 點、往下 420 點。先用輔助使用介面，得到的字太少才擷取那個視窗的影像做文字辨識。Orca 例外：一律用文字辨識（§12.2）。組字開始時讀一次，3 秒內不重讀。終端機類 App 也讀，不受 §5.2 的 2 個漢字限制。
- 不讀的情形：§5.1 的閘門生效、安全輸入開著、焦點是密碼欄，或判斷不了焦點是什麼。已知限制：以明文顯示在畫面上的密碼，文字辨識分不出來；只去掉 20 個以上連續的英數字元。
- 文字只在兩個程式的記憶體裡：最多 2,500 字交給輸入法，挑出約 200 字給模型。換 App、停用輸入法或過 3 秒後開始新的組字時丟棄。不上傳、不進日誌；寫檔的只有 §12.1，存的是給模型的那約 200 字。影像用完就釋放。
- 兩邊用 XPC 連線，各自核對對方的簽章（同一個開發團隊與固定的識別碼），別的程式不能借它讀畫面。
- **日誌例外**：category `ghost` 與 `screen` 會記毫秒、字數、token 數、錯誤與失敗代碼、游標與範圍的座標、顏色和外觀名稱，不記任何文字、標題或 App 名稱。這違反 §3 的白名單，只供試做期間查問題。

### 12.1 灰字訓練紀錄

在背景記下使用者自己的打字，之後用來微調灰字模型。設計見 `docs/superpowers/specs/2026-12-24-ghost-typing-log-design.md`。

- **只在 `scripts/spike-screen.sh` 建的開發版。** 寫檔的程式碼（`TypingLogFiles.swift`）由編譯旗標 `SHANJIE_TYPING_LOG` 決定編不編進去；`build-app.sh` 在 CI、發版組建與其他 bundle ID 拒絕這個旗標，每次組建都查 App 裡有沒有這段程式碼，和有沒有給旗標不一致就失敗。`check-app.sh` 對發版的 App 再查一次。`swift test` 的 debug 組建會編進去，但測試只寫暫存資料夾。
- **記什麼**：一次送出一筆：送出的字、組字開始時的前文（給灰字模型的那一份：§5.2 交給核心的，或 §12.2 的整行）、給過模型的畫面文字、每次問模型時打到第幾個字、畫出來的灰字、有沒有按 Tab、時間、這次執行與輸入欄位的代號。畫面文字可能有別人的訊息。不記 App、視窗標題與按鍵。
- **不記**：§5.1 的閘門在組字期間任何一次取樣生效，整份就丟掉；送出的字插入 App 之前、交給背景佇列之前各再查一次當下的 App。直接輸入的英文、沒有漢字的送出、含 20 個以上連續 ASCII 字元（金鑰、網址）的送出都不記；前文裡有這種長字串時，只留它後面的部分。取消的組字不記。
- **位置**：輸入法 container 的 `Library/Application Support/shanjie-typing-log/`，每個 UTC 日期一個 `.jsonl`。資料夾 0700、檔案 0600、`O_NOFOLLOW`；資料夾設「不備份」，設不成就不寫。沒有暫存檔。不加密，靠 FileVault。
- **保留**：滿 90 天的檔案刪除，在啟動、換日後的第一次寫入與每小時各檢查一次，開關關著也一樣。日期比今天晚的檔案一併刪除。總量上限 64 MB，滿了從最舊的一天刪起；只剩今天時不再寫。
- **開關與刪除**：設定的「選字記憶」頁有開關（偏好鍵 `typingLog`，預設開）、筆數與大小、「全部刪除…」。刪除時先把內容截掉再刪檔，連同排隊中的寫入與進行中的組字；有檔案刪不掉就顯示失敗。關掉只是不再記。
- 寫檔在背景佇列，排隊最多 256 筆；寫不進去時打字照常，設定會顯示。
- **轉成訓練資料**：`poc/ghost-llm/train/fromlog.py` 寫到 `poc/ghost-llm/data/typing/`（不進版控、不備份、0700／0600）。那裡的檔案不受 90 天與「全部刪除」管：重跑會照現有的紀錄整份覆寫。訓練可以在使用者的訓練機上跑：由使用者的 Mac 直接傳過去，資料夾 0700、檔案 0600，輸出與 log 不印內容，練完刪掉那邊的紀錄與訓練檔，複本最多留 90 天（這些由操作的人遵守，程式不會代為執行）。練出來的模型不散布，也可能記住紀錄裡的內容。
- **已知限制**：以明文顯示、沒有開安全輸入的密碼欄和瀏覽器的私密視窗分不出來。換回沒有這個功能的組建時，檔案留在原處也不會過期，要先按「全部刪除」。APFS 本機快照可能暫時留著已刪除的檔案。

驗證：`TypingLogTests`（內容、閘門、開關）、`TypingLogFilesTests`（權限、過期、上限、刪除、失敗）、`poc/ghost-llm/train/test_fromlog.py`。

### 12.2 Orca 的對話框與終端機

Orca（`com.stablyai.orca`）同一個 bundle ID 底下有對話框，也有終端機。終端機交出的是隱藏輸入欄累積的舊字（`docs/spec/semantic-rerank.md` §5.1），對話框的前文是真的。

- **規則**：灰字在 Orca 的對話框拿到和其他 App 一樣的同一行前文（最多 64 個 grapheme）；在它的終端機、以及分不出來時，維持最多 2 個漢字。其他終端機類 App 不問，一律 2 個漢字。核心的選字、學習與預測在 Orca 裡一律是 2 個漢字，不受影響。
- **怎麼分**：組字開始時，殼請 `善解讀畫面.app` 看焦點元素的角色與 DOM class（`FieldKind.of`），不讀它的文字。有 `ProseMirror` 的是對話框；有 `xterm` 開頭的是終端機；其他都算不明，包括 Orca 的其他輸入框、遠端瀏覽器與模擬器的隱藏輸入欄、密碼欄。切換焦點後，讀到的焦點元素會晚幾毫秒才更新，所以判定是對話框時隔 40 毫秒再讀一次，兩次都是才算。
- **不等待**：按鍵不等答案。答案在第一次問模型之前到才採用，之後才到就不換，所以一次組字的灰字、已接受的字與 §12.1 的紀錄都屬於同一份前文。組字已結束、換了 App 或 §5.1 的閘門關上時丟掉。整行只在記憶體裡等到答案為止。
- **輔助使用樹**：Electron 的 App 平常不建這棵樹，焦點元素讀不到。小幫手第一次讀不到時，對那個 Orca 程序設一次 `AXManualAccessibility`，約 2 秒後生效，到 Orca 結束為止；在那之前照終端機處理。在同版本 Electron 的測試頁（1.1 萬個節點、串流更新中）量到：開啟時停頓一次約 130 ms，之後按鍵到畫面的 p95 從約 6 ms 變成 6 到 7 ms。灰字關著時不問，也就不會開啟。
- 為了不多佔 Orca 的主執行緒，讀畫面不走訪這棵樹，照舊用文字辨識。
- 日誌只記欄位種類的代碼（0 不明、1 對話框、2 終端機）、錯誤碼與毫秒。
- 沒有小幫手的組建（`make bundle` 與發版）分不出來，照終端機處理。
- 其他試過、不能用的：行高與字寬在打字之後才量得到，而且兩處可能相同；`characterIndexForPoint` 在 Retina 螢幕上回錯的位置；組字區以外的字元，Chromium 一律回插入點的矩形。

驗證：`GhostSpikeTests` 的 `testOrcasChatBoxGivesTheModelTheWholeLine`、`testAnAnswerAfterTheFirstQuestionChangesNothing`、`testOrcasTerminalAndAnUnknownFieldKeepTheHanTail`、`testALateAnswerAboutTheFieldIsDropped`、`testTheFieldIsToldFromItsRoleAndClasses`，`TypingLogTests` 的 `testTheLeftTextInOrcaIsTheOneTheModelGot`，`LearningTests` 的 `testTerminalAppsGetOnlyTheHanTail`。
