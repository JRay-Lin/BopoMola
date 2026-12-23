#!/bin/bash
# 合併 LoRA、量化並放進 LM Studio：pack.sh <基底模型> <adapter 目錄> <名稱> [位元數]
set -euo pipefail
cd "$(dirname "$0")/.."
PY=data/venv/bin
BITS=${4:-4}
rm -rf "data/fused/$3" "data/mlx/$3-${BITS}bit"
mkdir -p data/fused data/mlx
$PY/mlx_lm.fuse --model "$1" --adapter-path "$2" --save-path "data/fused/$3" >/dev/null
$PY/mlx_lm.convert --hf-path "data/fused/$3" --mlx-path "data/mlx/$3-${BITS}bit" -q --q-bits "$BITS" --q-group-size 64 >/dev/null
# 聊天端點也能用：內容原樣送進模型，不加任何對話標記
printf '%s' '{% for m in messages %}{{ m["content"] }}{% endfor %}' > "data/mlx/$3-${BITS}bit/chat_template.jinja"
du -sh "data/mlx/$3-${BITS}bit"
