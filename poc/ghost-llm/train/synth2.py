"""第二版的合成資料，用本機 Gemma 4 26B。python synth2.py <模型> <out.jsonl> <種子> <分鐘> [批次] [只做哪一類]
long 長畫面與很多填空；draft 多行草稿；clash 前後文和畫面說法不同；swap 只差一項事實的兩份畫面；pick 後文決定是哪一個；
hole 句中缺了不能少的字；open 憑常識接話（第一版的提示）。"""
import json
import random
import re
import sys
import time
from pathlib import Path

from mlx_lm import batch_generate
from mlx_lm.sample_utils import make_sampler
from mlx_lm.utils import load_model, load_tokenizer

from share import alone, give_way

SRC = (Path(__file__).parent / "synth.py").read_text(encoding="utf-8")
HEAD = {}
exec(SRC[SRC.index("SUR ="):SRC.index("ASK =")], HEAD)  # 人名、App、話題、語氣，和第一版相同
SUR, GIV, APP, TOPIC, FACT, TONE = (HEAD[k] for k in ("SUR", "GIV", "APP", "TOPIC", "FACT", "TONE"))

TOP = """你是台灣人，熟悉台灣人日常打字的樣子。情境：{app}；話題：{topic}。使用者的語氣：{tone}。可用的人名：{names}（不必全用）。
用台灣繁體中文和台灣人的說法，不用中國用語。句子要像真人打的，通順自然，內容具體，不要像考題，不要自問自答。人名不必每題都用。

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
CLASH = TOP + """寫 4 題。使用者正在打字，他講的事情和螢幕上的舊資訊不一樣（改了時間、換了人、換了東西、換了地點、數量變了、自己做了別的決定……）。每題一行，五欄用「｜」分開：
畫面｜前文｜續寫｜後文｜舊說法
- 畫面：一到三行，用 / 隔開，裡面有舊說法。
- 前文＋續寫＋後文連起來是一段通順的話。續寫 2 到 8 字，就是新的說法。
- 新的說法一定要在前文或後文裡明白講過一次，所以不看畫面也知道續寫是什麼。
- 舊說法 2 到 8 字，和畫面上的字完全相同，不可以出現在續寫裡。
- 第 1、2 題：前文先講了新的說法，後面又要再提一次，後文留空白。第 3、4 題：前文沒講，後文才講到新的說法。

範例（格式參考，內容不要照抄）：
{eg}

只輸出 4 行，不要編號，不要說明："""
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
PICK = TOP + """寫 4 題。使用者在一段話的中間補字：只看前文，畫面上的兩樣都可以填；看了後文，才知道是哪一樣。每題一行，六欄用「｜」分開：
畫面｜前文｜甲｜接在甲後面的話｜乙｜接在乙後面的話
- 畫面：二到四行，用 / 隔開，甲和乙各在不同的行，是同一類的具體東西（人、物品、地點、活動、食物、工作、檔案……）。
- 甲、乙各 2 到 8 字，和畫面上的字完全相同。前文 2 到 20 字，是使用者已經打的字，接甲或接乙都通順。
- 接在後面的話用常識或畫面上的資訊指出是哪一樣：講它才有的特徵、用途、原因。不可以把甲或乙再寫一次，也不可以兩樣都說得通。

範例（格式參考，內容不要照抄）：
{eg}

只輸出 4 行，不要編號，不要說明："""
EG_CLASH = """家長群組/導師：下週三校外教學｜校外教學延到月底了，不是下週三，請大家把月底｜空下來｜｜下週三
訂位紀錄：四位 靠窗｜剛剛又多兩個人說要來，現在是六個人，麻煩改訂｜六位｜｜四位
待辦：下班買牛奶｜我順路買了｜豆漿｜回來，豆漿剛好在特價。｜牛奶
主旨：企劃書由林課長核准｜這份企劃書已經給｜吳經理｜看過了，吳經理說沒問題。｜林課長
晚餐：義大利麵 食材已買｜我今天想吃火鍋，不想煮麵了，等等去買｜火鍋料｜｜義大利麵
任務：背景改成黃色/指派給我｜背景我最後用｜淺灰色｜，因為淺灰色跟照片比較搭。｜黃色
球場預約：羽球 晚上八點｜羽球場沒位子了，我們改打桌球，記得帶｜桌球拍｜｜羽球
收件人：台中辦公室｜包裹請直接寄到｜我家｜，我家白天都有人在。｜台中辦公室
機票：23 日 早上出發｜我把機票改到二十五號了，所以二十五號｜早上出發｜｜23 日
菜單：紅燒魚、炒青菜｜魚賣完了，今天改煮排骨，晚上就吃｜排骨｜｜紅燒魚""".split("\n")
EG_PICK = """週六早上 牙醫/週六晚上 同學會｜週六我要去｜牙醫｜，這顆牙已經痛三天了。｜同學會｜，好多人十年沒見了。
陽台：曬衣架/陽台：烤肉架｜可以跟你借｜曬衣架｜嗎？棉被洗好沒地方掛。｜烤肉架｜嗎？中秋節想在頂樓烤香腸。
林醫師 皮膚科/周醫師 眼科｜我想掛｜林醫師｜，手上的疹子一直沒好。｜周醫師｜，最近看遠的東西都很模糊。
report.xlsx 銷售數字/logo.png 商標圖檔｜麻煩把｜report.xlsx｜再算一次，第三季的加總不對。｜logo.png｜放大一點，印出來會糊掉。
寵物：天竺鼠/寵物：鸚鵡｜我家的｜天竺鼠｜最愛啃紅蘿蔔，門牙長很快。｜鸚鵡｜會學我講話，還會叫我起床。
待辦：換燈泡/待辦：通水管｜今天先來｜換燈泡｜，浴室暗到看不到。｜通水管｜，洗手台的水都流不下去。
菜單：麻辣鍋/菜單：綠豆湯｜我想點｜麻辣鍋｜，天氣好冷，想吃辣一點流流汗。｜綠豆湯｜，天氣好熱，想喝點甜的消暑。
張志偉 負責財務/李雅萍 負責活動場地｜這件事去問｜張志偉｜，發票的抬頭他最清楚。｜李雅萍｜，她知道禮堂可以坐幾個人。""".split("\n")
HOLE = TOP + """寫 14 句使用者平常會打的話，每句中間挖掉一塊，格式是「前半｜挖掉的字｜後半」。
- 挖掉的字 1 到 6 字，是一句話不能少的部分（動詞、名詞、形容詞都要有），少了它前後就接不起來。不要挖「真的」「很」「就」「先」這種拿掉也通順的字。
- 看了前半和後半，多數人憑常識就會補同樣的字。不要挖人名、日期、金額這類猜不到的資訊。
- 前半 2 到 20 字，後半 2 到 25 字。後半不可以再出現挖掉的字。14 句的內容、句型、開頭都要不同，生活、工作、學校都要有。

範例（格式參考，內容不要照抄）：
鞋帶鬆了，先蹲下來｜綁｜好再走。
湯太鹹了，再加一點｜水｜進去煮。
他跑得太快，一不小心就｜跌倒｜了，膝蓋都流血。
這封信寫錯地址，被郵局｜退｜回來了。

只輸出 14 行，不要編號："""
OPEN = SRC[SRC.index('OPEN = """') + 10:SRC.index('"""', SRC.index('OPEN = """') + 10)]
ASK = {"long": (LONG, 1300), "draft": (DRAFT, 800), "clash": (CLASH, 600), "swap": (SWAP, 600), "pick": (PICK, 700), "hole": (HOLE, 600), "open": (OPEN, 500)}
MIX = ["long", "clash", "draft", "pick", "clash", "long", "swap", "clash", "draft", "pick", "clash", "long"]
FORM = ["一則較長的聊天訊息", "分成幾行的聊天訊息", "一封 Email，有稱呼和結尾", "一則社群貼文", "一段筆記或待辦清單", "一段給 AI 助理的詳細說明", "一段留言或評論", "一段工作回報"]
SIZE = ["50 到 90 字", "80 到 150 字", "150 到 250 字"]


def main():
    path, out, seed, minutes = sys.argv[1], sys.argv[2], int(sys.argv[3]), float(sys.argv[4])
    bs = int(sys.argv[5]) if len(sys.argv) > 5 else 16
    only = sys.argv[6].split(",") if len(sys.argv) > 6 else MIX
    rnd = random.Random(seed)
    alone(24)
    give_way(22)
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
                text = ask.format(app=app, topic=topic, tone=tone, names=names, f1=f1, f2=f2, eg="\n".join(rnd.sample(EG_CLASH if kind == "clash" else EG_PICK, 4)), n=rnd.choice(("16 到 22", "20 到 28", "24 到 34")), form=rnd.choice(FORM), len=rnd.choice(SIZE))
                meta.append({"kind": kind, "app": app, "topic": topic})
                prompts.append(tok.apply_chat_template([{"role": "user", "content": text}], add_generation_prompt=True, enable_thinking=False))
            wait, t = give_way(5), time.time()
            r = batch_generate(model, tok, prompts, max_tokens=most, sampler=sampler)
            for m, x in zip(meta, r.texts):
                f.write(json.dumps({**m, "text": re.sub(r"<think>.*?</think>", "", x, flags=re.S).strip()}, ensure_ascii=False) + "\n")
            f.flush()
            b += 1
            print(f"{b} {kind} {time.time() - t:.0f}s 讓路 {wait:.0f}s {r.stats.generation_tps:.0f} tok/s 記憶體 {r.stats.peak_memory:.0f}GB", flush=True)


main()
