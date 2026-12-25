"""python test_loss.py <模型> <資料目錄>：train.py 的 loss 和逐筆完整計算相同；最長的樣本與空的續寫都有算到結束符。"""
import sys

import mlx.core as mx
import mlx.nn as nn

sys.argv = ["train.py", sys.argv[1], sys.argv[2], "/tmp/ghost-loss-test", "--iters", "10"]
import train as t  # noqa: E402

t.model.eval()
rows = [max(t.tr, key=lambda x: len(x[0])), next(x for x in t.tr if len(x[0]) == x[1] + 1), *t.tr[:4]]
assert all(x[0][-1] == t.eos for x in rows)
L = max(len(x[0]) for x in rows) + 1
batch = mx.array([x[0] + [0] * (L - len(x[0])) for x in rows])
got, n = t.loss(t.model, batch, mx.array([[x[1], len(x[0])] for x in rows]))
total = count = 0
for ids, start in rows:
    ce = nn.losses.cross_entropy(t.model(mx.array([ids[:-1]]))[0].astype(mx.float32), mx.array(ids[1:]))
    total += ce[start - 1:].sum().item()
    count += len(ids) - start
print("最長", len(rows[0][0]), "tokens；", got.item(), total / count, n.item(), count)
assert n.item() == count and abs(got.item() - total / count) < .03
