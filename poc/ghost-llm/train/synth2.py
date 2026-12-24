"""第二版的合成資料，用本機 Gemma 4 26B。python synth2.py <模型> <out.jsonl> <種子> <分鐘> [批次] [只做哪一類]
long 長畫面與很多填空；draft 多行草稿；clash 前後文和畫面說法不同；swap 只差一項事實的兩份畫面；pick 後文決定是哪一個。"""
import json
import random
import re
import subprocess
import sys
import time
from pathlib import Path

from mlx_lm import batch_generate
from mlx_lm.sample_utils import make_sampler
from mlx_lm.utils import load_model, load_tokenizer

SRC = (Path(__file__).parent / "synth.py").read_text(encoding="utf-8")
HEAD = {}
exec(SRC[SRC.index("SUR ="):SRC.index("ASK =")], HEAD)  # 人名、App、話題、語氣，和第一版相同
SUR, GIV, APP, TOPIC, FACT, TONE = (HEAD[k] for k in ("SUR", "GIV", "APP", "TOPIC", "FACT", "TONE"))

TOP = """你是台灣人，熟悉台灣人日常打字的樣子。情境：{app}；話題：{topic}。使用者的語氣：{tone}。可用的人名：{names}（不必全用）。
用台灣繁體中文和台灣用語（影片、品質、資訊、軟體、網路、計程車），不用中國用語。句子要像真人打的，通順自然，不要像考題，不要自問自答。

"""
LONG = TOP + """[畫面]：使用者螢幕上看得到的文字，{n} 行，共 450 到 800 字，像真的畫面上抓下來的文字（標題、訊息、清單、介面文字都可以）。內容具體，而且刻意有很多同類的資訊：好幾個不同的{f1}、好幾個不同的{f2}，分別屬於不同的人或事。
[訊息]：使用者看著畫面會打給別人的 12 句短句，格式是「前半句｜資訊」。
- 「｜」後面 2 到 10 字，是畫面裡的具體資訊，和畫面上的字完全相同。
- 前半句 5 到 24 字，要講清楚是哪個人、哪件事，這樣畫面上雖然有很多同類資訊，答案只會有一個。不能先講出答案。
- 12 句依序用畫面開頭、中間、結尾的資訊，各 4 句；句型都要不同。

範例（只示範 [訊息] 的格式）：
[訊息]
阿姨這次是從｜嘉義上來
弟弟不能一起吃，他要｜補習
請她直接走到｜第 7 車廂

現在換你寫，只輸出 [畫面] 和 [訊息] 兩段："""
DRAFT = TOP + """[畫面]：使用者螢幕上看得到的文字，6 到 12 行，共 150 到 350 字。
[草稿]：使用者看著畫面，正在打字框裡寫的一份完整文字（{form}），{len}。要換行的地方就換行。有些內容會回應畫面，有些是自己要講的話，前後連貫。

只輸出 [畫面] 和 [草稿] 兩段："""
CLASH = TOP + """寫 5 題。每題是使用者正在打的一段話，裡面的說法和螢幕上的舊資訊不同，因為事情已經改了、或使用者自己做了別的決定。{f1}、{f2}、選擇、名稱都可以是不同的地方。
每題一行，五欄用「｜」分開：
畫面上的舊資訊（一到兩行，用 / 隔開）｜前文｜續寫｜後文｜舊說法
- 續寫 2 到 8 字，要從前文或後文看得出來，和舊說法不同。舊說法要和畫面上的字完全相同，但前文、續寫、後文三欄合起來，續寫的位置若填舊說法就會前後矛盾。
- 前文＋續寫＋後文連起來是一段通順的話，續寫的字不要在後文開頭重複。
- 第 1、2 題：新的說法已經寫在前文，後文留空白。第 3、4 題：前文沒有講，看後文才知道新的說法。第 5 題：前文和後文都有線索。

範例（不要照抄）：
家長群組/導師：下週三校外教學｜校外教學延到下下週了，不是下週三，所以便當下週｜先不用準備｜｜下週三
訂位紀錄：四位 靠窗｜剛剛又多兩個人要來，幫我改成｜六位｜，六個人坐圓桌比較好。｜四位
待辦：買牛奶｜我順路買了｜豆漿｜回來，豆漿剛好在特價。｜牛奶

只輸出 5 行，不要編號："""
SWAP = TOP + """寫 5 題。每題有一份畫面的一到三行文字，和使用者看著畫面要打的一句話；句子要看畫面才知道怎麼接。
每題一行，五欄用「｜」分開：
畫面（一到三行，用 / 隔開）｜前文｜資訊甲｜後文｜資訊乙
- 資訊甲 2 到 8 字，和畫面上的字完全相同，在畫面裡只出現一次。資訊乙是同一類但不同的資訊：把畫面裡的甲換成乙，畫面照樣合理，前文＋乙＋後文也照樣通順。
- 前文 4 到 25 字，不能透露答案。第 1、2、3 題後文留空白；第 4、5 題有後文，但後文不能透露答案。
- 主題包含{f1}、{f2}。

範例（不要照抄）：
店員：您的眼鏡週四可以取件/營業到晚上九點｜跟我爸說一聲，他的眼鏡｜週四｜可以拿。｜下週一
櫃檯：會議改到 305 室｜各位，等一下開會請直接到｜305 室｜｜212 室

只輸出 5 行，不要編號："""
PICK = TOP + """寫 5 題。每題的畫面有兩項同類的資訊（例如兩個人、兩件事、兩樣東西、兩個地方），使用者正在一段話的中間補字：只看前文兩個都可以填，看了後文才知道是哪一個。
每題一行，六欄用「｜」分開：
畫面（二到四行，用 / 隔開）｜前文｜選甲｜接在甲後面的後文｜選乙｜接在乙後面的後文
- 選甲、選乙都是 2 到 8 字，和畫面上的字完全相同。
- 後文要用常識或畫面上的資訊指出是哪一個，但不要把答案再寫一次。
- 前文 2 到 20 字，兩種選擇都通順。主題包含{f1}、{f2}。

範例（不要照抄）：
週六 上午 牙醫/週六 晚上 同學會｜週六我要去｜牙醫｜，這顆牙已經痛三天了。｜同學會｜，好多人十年沒見了。

只輸出 5 行，不要編號："""
ASK = {"long": (LONG, 1300), "draft": (DRAFT, 800), "clash": (CLASH, 600), "swap": (SWAP, 600), "pick": (PICK, 700)}
MIX = ["long", "long", "draft", "draft", "clash", "clash", "swap", "pick"]
FORM = ["一則較長的聊天訊息", "分成幾行的聊天訊息", "一封 Email，有稱呼和結尾", "一則社群貼文", "一段筆記或待辦清單", "一段給 AI 助理的詳細說明", "一段留言或評論", "一段工作回報"]
SIZE = ["50 到 90 字", "80 到 150 字", "150 到 250 字"]


def others_busy():
    """共用機器：別人的模型正在算的時候，讓一下。"""
    r = subprocess.run("ps -Axo user,%cpu,command | grep -E 'llama-server|ollama|omlx|mlx_lm' | grep -v grep", shell=True, capture_output=True, text=True).stdout
    me = subprocess.run(["whoami"], capture_output=True, text=True).stdout.strip()
    return any(float(l.split()[1]) > 25 for l in r.splitlines() if l.split()[0] != me)


def give_way(most=60):
    t = time.time()
    while others_busy() and time.time() - t < most:
        time.sleep(5)
    return time.time() - t


def main():
    path, out, seed, minutes = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
    bs = int(sys.argv[5]) if len(sys.argv) > 5 else 32
    only = sys.argv[6].split(",") if len(sys.argv) > 6 else MIX
    rnd = random.Random(seed)
    model, _ = load_model(Path(path), strict=False)  # 檔案多帶了 MTP 權重
    tok = load_tokenizer(Path(path))
    tok.add_eos_token("<turn|>")
    sampler = make_sampler(temp=0.9, top_p=0.95)
    end, b = time.time() + minutes * 60, 0
    with open(out, "a", encoding="utf-8") as f:
        while time.time() < end:
            kind = only[b % len(only)]  # 同一批同一類，長度相近才不浪費
            ask, most = ASK[kind]
            meta, prompts = [], []
            for _ in range(bs):
                app, topic, tone = rnd.choice(APP), rnd.choice(TOPIC), rnd.choice(TONE)
                names = "、".join(rnd.choice(SUR) + GIV[(k := rnd.randrange(len(GIV) // 2) * 2):k + 2] for _ in range(5))
                f1, f2 = rnd.sample(FACT, 2)
                text = ask.format(app=app, topic=topic, tone=tone, names=names, f1=f1, f2=f2, n=rnd.choice(("16 到 22", "20 到 28", "24 到 34")), form=rnd.choice(FORM), len=rnd.choice(SIZE))
                meta.append({"kind": kind, "app": app, "topic": topic})
                prompts.append(tok.apply_chat_template([{"role": "user", "content": text}], add_generation_prompt=True, enable_thinking=False))
            wait, t = give_way(), time.time()
            r = batch_generate(model, tok, prompts, max_tokens=most, sampler=sampler)
            for m, x in zip(meta, r.texts):
                f.write(json.dumps({**m, "text": re.sub(r"<think>.*?</think>", "", x, flags=re.S).strip()}, ensure_ascii=False) + "\n")
            f.flush()
            b += 1
            print(f"{b} {kind} {time.time() - t:.0f}s 讓路 {wait:.0f}s {r.stats.generation_tps:.0f} tok/s 記憶體 {r.stats.peak_memory:.0f}GB", flush=True)


main()
