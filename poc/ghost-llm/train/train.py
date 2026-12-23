"""LoRA 訓練。python train.py <模型> <資料目錄> <輸出目錄> [--iters N] [--rank 32] [--lr 1e-4] [--batch 16]"""
import argparse
import json
from pathlib import Path

import mlx.core as mx
import mlx.optimizers as optim
from mlx_lm import load
from mlx_lm.tuner.trainer import TrainingArgs, train
from mlx_lm.tuner.utils import linear_to_lora_layers, print_trainable_parameters

from fmt import prompt

a = argparse.ArgumentParser()
a.add_argument("model")
a.add_argument("data")
a.add_argument("out")
a.add_argument("--iters", type=int, default=0, help="0＝依 --epochs 計算")
a.add_argument("--epochs", type=float, default=2)
a.add_argument("--rank", type=int, default=32)
a.add_argument("--lr", type=float, default=1e-4)
a.add_argument("--batch", type=int, default=16)
a.add_argument("--resume")
o = a.parse_args()

mx.random.seed(3)
model, tok = load(o.model)
eos = tok.convert_tokens_to_ids("<|endoftext|>")


def read(name):
    out = []
    for l in open(f"{o.data}/{name}.jsonl", encoding="utf-8"):
        r = json.loads(l)
        p = tok.encode(prompt(r["ctx"], r["screen"]), add_special_tokens=False)
        out.append((p + tok.encode(r["cont"], add_special_tokens=False) + [eos], len(p)))
    return out


tr, va = read("train"), read("valid")
iters = o.iters or int(len(tr) * o.epochs / o.batch)
print(len(tr), "筆", iters, "步；最長", max(len(t) for t, _ in tr), "tokens", flush=True)
model.freeze()
cfg = {"rank": o.rank, "scale": 2.0, "dropout": 0.05}
linear_to_lora_layers(model, len(model.layers), cfg)
if o.resume:
    model.load_weights(o.resume, strict=False)
print_trainable_parameters(model)
out = Path(o.out)
out.mkdir(parents=True, exist_ok=True)
json.dump({"fine_tune_type": "lora", "num_layers": len(model.layers), "lora_parameters": cfg, "model": o.model}, open(out / "adapter_config.json", "w"))
warm = max(1, min(100, iters // 10))
sched = optim.join_schedules([optim.linear_schedule(1e-6, o.lr, warm), optim.cosine_decay(o.lr, iters - warm, o.lr / 20)], [warm])
train(model, optim.AdamW(learning_rate=sched, weight_decay=0.01), tr, va,
      TrainingArgs(batch_size=o.batch, iters=iters, val_batches=40, steps_per_report=50, steps_per_eval=500, steps_per_save=1000,
                   max_seq_length=448, adapter_file=str(out / "adapters.safetensors")))
