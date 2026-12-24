# 灰字續寫：本機模型速度小測試

結果與結論在 [RESULTS.md](RESULTS.md)。比較 Apple FoundationModels 與 LM Studio 上的小模型，輸出接下來 2–8 個字要多久。只量速度，不評品質。

需要 macOS 27、Apple Intelligence 已開啟、LM Studio server 在 port 1234，且沒有載入其他模型。

```bash
cd poc/ghost-llm
mkdir -p build && swiftc -O main.swift -o build/bench
python3 bench.py                                  # 全部模型、兩輪；load 高於 3 會拒跑
python3 bench.py --models apple qwen3.5-2b-mlx    # 只跑指定模型
python3 bench.py --summary results/run.jsonl      # 重看結果
```

## 量法

- 提示詞照抄 ghost-text 原型。輸出上限 12 token、溫度 0、關閉思考；LM Studio 回報的思考 token 不是 0 就算錯誤。
- 40 題（`cases.json`，全部虛構），每題各跑「只有前文」與「加約 200 字畫面」。每輪 20 題，兩輪題目不重複，第二輪模型順序倒過來。
- 每個請求前停 150 ms，模擬打字停頓；Apple 趁這時 `prewarm()`，和原型相同。停頓不計入時間。
- 「首字」是用戶端收到第一個字的時間。LM Studio 會把短回覆攢成一批送出，所以另記伺服器回報的首字時間。
- 記憶體取 `top` 的 MEM。LM Studio 是所有相關行程的總和，看載入前後的差。

`cases.json` 由 `cases.py` 產生，平常不必重跑。

## 訓練好的灰字模型（2026-12-23）

`ghost-1.7b`（主力）與 `ghost-0.6b`：Qwen3-1.7B-Base／0.6B-Base（Apache-2.0）加 LoRA，合併後壓成 MLX 4-bit。

```bash
lms load ghost-1.7b-mlx --identifier ghost -c 2048 --parallel 1 -y
python3 try.py "這件事我再跟負責人" "劉佳穎：伺服器搬遷的負責人是張育誠"
lms unload ghost
```

輸入格式在 `train/fmt.py`，要用文字補全端點 `/v1/completions`，不是聊天端點。`<續寫>` 不能省，省了模型常輸出空白。

### 用建好的輸入法跑

輸入法裡的引擎、模型檔位置與建置方法見 `docs/spec/models.md` §15。

```bash
python3 appcheck.py "../../build/善解（開發版）.app" quality.json results/app.jsonl [--typing] [--gap 150]
python3 score.py results/app.jsonl quality.json --show
```

### 重做

以下在 `poc/ghost-llm` 執行。`data/venv` 若因搬動資料夾失效，刪掉後用 Python 3.12 重建並安裝 `mlx-lm`（當時是 0.32.2）。

```bash
python train/synth.py <gemma-4-26B 目錄> synth.jsonl 7 400 48         # 合成情境；第 6 個參數可只生成 slot、open 等類別
python train/build.py a.jsonl,b.jsonl data/raw data/full quality.json cases.json final.json
python train/train.py <Qwen3-1.7B-Base 目錄> data/full data/out/v1 --epochs 1.5
train/pack.sh <Qwen3-1.7B-Base 目錄> data/out/v1 ghost-1.7b
python train/evalm.py data/mlx/ghost-1.7b-4bit final.json results/x.jsonl && python3 score.py results/x.jsonl final.json --show
```

- `quality.json` 用來調整；`final.json` 是封存測驗，選定模型後才跑。兩份題庫的前文與較長的畫面文字會從訓練資料剔除。`final.json` 已經看過一次結果，下次調整後要另編新題。
- Qwen3.5 的線性注意力層在 mlx-lm 0.32.2 上訓練極慢，所以改用 Qwen3。
- 訓練和合成不要在同一台同時跑，GPU 記憶體會不足。

### 第二、三版（2026-12-24，還沒換上）

結果在 RESULTS.md 第五節。後文與長畫面的提示格式、評測與訓練：

```bash
python3 cases2.py && python3 test_screen.py                    # 由 bank/*.txt 組題；挑畫面的程式和 Swift 核對
python train/synth2.py <gemma-4-26B 目錄> a.jsonl 100 50        # 合成 50 分鐘
python train/verify.py <gemma-4-26B 目錄> a.jsonl a.ok.jsonl
python train/build2.py data/full2 72000 --old data/full/train.jsonl --synth a.jsonl --checked a.ok.jsonl \
  --messages data/synth.jsonl,data/synth2.jsonl --dict data/raw/dict.txt.big --evals dev2.json sealed2.json quality.json cases.json final.json
python train/test_build2.py data/full2 dev2.json sealed2.json
python train/train.py <Qwen3-1.7B-Base 目錄> data/full2 out/v2 --epochs 1 --lr 1e-4 --resume <第一版的 adapters.safetensors>
mlx_lm.fuse … && mlx_lm.convert … -q --q-bits 4                # 同 train/pack.sh
python train/dwq.py <合併後的模型> <4-bit 模型> data/full2 <輸出>   # 補回壓縮掉的品質
python eval2.py <模型> dev2.json results/x.jsonl --limit 800 && python3 score2.py dev2.json results/x.jsonl --show clash
swift build -c release --package-path ../../macos/GhostModel --product GhostBench
python3 lat2.py <模型目錄> <檔名、大小、雜湊的 tsv> bank/dev2.txt  # 需要 build/mlx.metallib（scripts/spike-screen.sh 會做）
```

第三版（結果在 RESULTS.md 第六節）多三步：`synth2.py` 的種類給 `hole,open,hole,draft,hole,open,long`；`build2.py --dump` 列出挖掉一塊的句子，交給 `train/need.py` 判斷拿掉後是否仍通順，再用 `build2.py --whole` 組資料；最後 `train.py … --lr 7e-5 --resume <第二版的 adapters.safetensors>`。

`sealed2.json` 與 `sealed3.json` 都已經看過結果，下次調整後要另編新題。`train/share.py` 讓合成與訓練在共用的機器上讓路，並一次只跑一個。

### 用自己的打字

開發版的輸入法會在本機記下打字（`docs/spec/privacy.md` §12.1）。轉成訓練資料：

```bash
python train/fromlog.py        # 寫到 data/typing/{train,valid}.jsonl，格式和 build.py 相同
```

- macOS 第一次會問是否允許終端機讀取其他 App 的資料。
- 每次都依現有的紀錄整份重寫。刪除或過期的紀錄，要重跑一次才會從 `data/typing` 消失；設定裡的「全部刪除」刪不到這裡。轉完再開始訓練，不要同時跑。
- `kind` 是 `灰字接受`、`灰字沒接受`、`打字`；答案一律是實際打的字。約十分之一的輸入段落只進 `valid.jsonl`，不參加訓練。
- 內容含你和別人的訊息：不上傳到外部服務，不進 git，練出來的模型不要散布。
- 可以放到訓練機上訓練，規則是：
  - 從這台 Mac 直接傳過去，不經過其他服務；資料夾 0700、檔案 0600。
  - 輸出、log、報告與提交只寫數字，不印紀錄內容。
  - 練完刪掉訓練機上的紀錄和由它產生的訓練檔。複本一樣最多留 90 天。

### 資料出處

| 來源 | 授權（資料卡或 repo 標示） |
|---|---|
| Gemma 4 26B 本機合成，約 11.5 萬筆，取用約 7 成 | 模型為 Apache-2.0 |
| Common Voice zh-TW 句子 | CC0 |
| audreyt/sayit-archive-tw | CC0-1.0 |
| openfun/tw-cc-data 縣市議會逐字稿 | CC BY 4.0，散布模型時要標示 |

公開語料含真實人名；對外散布模型之前要再檢查。
