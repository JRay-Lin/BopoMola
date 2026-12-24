"""LoRA 訓練。python train.py <模型> <資料目錄> <輸出目錄> [--iters N] [--rank 32] [--lr 1e-4] [--batch 4] [--accumulate 4]"""
import argparse
import json
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import mlx.optimizers as optim
from mlx_lm import load
from mlx_lm.tuner.trainer import TrainingArgs, TrainingCallback, train
from mlx_lm.tuner.utils import linear_to_lora_layers, print_trainable_parameters

from fmt import prompt
from share import alone, give_way

a = argparse.ArgumentParser()
a.add_argument("model")
a.add_argument("data")
a.add_argument("out")
a.add_argument("--iters", type=int, default=0, help="0＝依 --epochs 計算")
a.add_argument("--epochs", type=float, default=2)
a.add_argument("--rank", type=int, default=32)
a.add_argument("--lr", type=float, default=1e-4)
a.add_argument("--batch", type=int, default=4)
a.add_argument("--accumulate", type=int, default=4)
a.add_argument("--longest", type=int, default=1100, help="token 上限，超過的不練")
a.add_argument("--save", type=int, default=1000)
a.add_argument("--resume", help="接著練的 LoRA；不要用打字紀錄練出來的")
o = a.parse_args()

TAIL = 20  # 續寫加結束符的 token 上限
mx.random.seed(3)
alone(40)
give_way(22)
model, tok = load(o.model)
eos = tok.convert_tokens_to_ids("<|endoftext|>")


def read(name):
    out = []
    for l in open(f"{o.data}/{name}.jsonl", encoding="utf-8"):
        r = json.loads(l)
        p = tok.encode(prompt(r["ctx"], r["screen"], r.get("after", "")), add_special_tokens=False)
        out.append((p + tok.encode(r["cont"], add_special_tokens=False) + [eos], len(p)))
    keep = [x for x in out if len(x[0]) <= o.longest and len(x[0]) - x[1] <= TAIL]
    print(name, len(keep), "筆，太長不練", len(out) - len(keep))
    return keep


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


def loss(model, batch, lengths):
    """只算續寫與結束符那幾個位置的輸出，省下整段提示的詞表運算。"""
    h, first, end = model.model(batch[:, :-1]), lengths[:, 0:1], lengths[:, 1:]
    at = first + mx.arange(TAIL)
    mask = at < end
    at = mx.minimum(at, batch.shape[1] - 1)
    logits = model.model.embed_tokens.as_linear(mx.take_along_axis(h, (at - 1)[..., None], axis=1))
    ce = nn.losses.cross_entropy(logits.astype(mx.float32), mx.take_along_axis(batch, at, axis=1)) * mask
    return ce.sum() / mask.sum(), mask.sum()


class Polite(TrainingCallback):
    def on_train_loss_report(self, info):
        waited = give_way()
        print(f"{info['iteration']}/{iters} loss {info['train_loss']:.3f} {info['iterations_per_second']:.2f} 步/秒 峰值 {info['peak_memory']:.0f} GB 讓路 {waited:.0f}s", flush=True)

    def on_val_loss_report(self, info):
        print(f"驗證 {info['iteration']} loss {info['val_loss']:.3f}", flush=True)


assert model.args.tie_word_embeddings
steps = iters // o.accumulate  # 排程以更新次數計
warm = max(1, min(100, steps // 10))
sched = optim.join_schedules([optim.linear_schedule(1e-6, o.lr, warm), optim.cosine_decay(o.lr, steps - warm, o.lr / 20)], [warm])
if __name__ == "__main__":
    train(model, optim.AdamW(learning_rate=sched, weight_decay=0.01), tr, va,
          TrainingArgs(batch_size=o.batch, iters=iters, val_batches=60, steps_per_report=50, steps_per_eval=500, steps_per_save=o.save,
                       grad_accumulation_steps=o.accumulate, max_seq_length=o.longest + 33, adapter_file=str(out / "adapters.safetensors")),
          loss=loss, training_callback=Polite())
