"""品質題庫：old＝ghost-text 原型的 24 題，rel＝畫面有答案，irr＝畫面無關（不該照抄）。全部虛構，不得放進訓練資料。"""
import json
import random
import re
import sys

from cases import FILLER

REL = """我們約在|捷運站|高子晴：禮拜天在捷運站二號出口碰面|高子晴：我會帶雨傘
請把包裹寄給|簡國維,國維|簡國維：包裹寄給我就好，我統一轉交|簡國維：地址等等給你
你可以打分機|2417|總機：會計室分機是 2417|總機：下午五點前有人接
這次比賽我們拿到|第三,三名|校內公告：本校合唱團榮獲第三名|頒獎典禮另行通知
原來你養的是|柯基|田曉菁：我家柯基昨天又偷吃餅乾|田曉菁：真的拿牠沒辦法
那我先訂|兩間,雙人,2間|溫哲維：我們四個人，兩間雙人房就夠|溫哲維：住一晚就好
會議改成|線上,視訊|主旨：會議改為線上舉行|連結會在會議前寄出
我對這個過敏，麻煩不要加|花生|菜單：涼麵（含花生醬）|可以備註不加的配料
謝謝您，我們會在三天內|退款,退費|主旨：申請退款|您好，商品有瑕疵，請問多久可以退款？
下一班車是|六點四十,6:40,18:40|公車動態：下一班 18:40 發車|末班車 22:10
錯誤訊息寫的是|權限不足,權限|執行失敗：權限不足，無法寫入記錄檔|請確認後再試一次
先把它裝到|測試機,測試|部署說明：請先安裝到測試機，確認後再上正式機|負責單位：維運組
這個分支叫做|payment,修正付款|目前分支：fix-payment|尚未推送
請把字型改成|明體|審稿意見：內文字型請改用明體|標題維持黑體
我決定報名|初級,初階|課程：吉他初級班（週二晚上）|課程：吉他進階班（需有基礎）|范姜玲：你沒學過就報初級班吧
感冒的話醫生建議多|喝水,喝溫水,休息|衛教資訊：感冒期間請多喝水、多休息|症狀持續請回診
這禮拜的值日生是|涂,涂家瑋,家瑋|值日表：本週涂家瑋|下週：游詩涵
演唱會的門票|售完,賣完,完售,已經,已售|售票公告：全區門票已售完|不開放現場購票
那本小說的結局|很,太,讓,令,出乎,悲,感人|讀書會：結局太悲傷了，我哭了好久|下次想讀輕鬆一點的
客廳的燈壞了，要換|燈泡,LED,新的|水電行：客廳那盞換 LED 燈泡就可以|水電行：一顆一百五
尾款請匯到|玉山,戶頭,帳戶|石先生：尾款麻煩匯到玉山銀行的帳戶|石先生：匯完跟我說一聲
下午茶我要點|司康|團購：今天有司康和布丁，布丁賣完了|三點截止
颱風天明天|停班,停課,放假,不用|市府公告：明天停班停課|請減少外出
我把密碼長度改成|十二,12|資安規定：密碼長度至少 12 個字元|每半年更換一次""".split("\n")
IRR = """今天工作好累，回家只想
最近常常睡不好，可能是因為
這件衣服穿起來很舒服，而且
祝你生日快樂，天天
麻煩你幫我看一下這樣寫
不好意思，剛剛在忙沒有
如果明天沒有下雨，我們就去
我小時候最喜歡
這部電影真的很好看，推薦你
先這樣，有問題再
我已經吃飽了，你們
這幾天一直咳嗽，明天想去
第一次自己煮飯，結果
你先不要擔心，事情一定會
高雄的夏天真的很
我想把房間重新整理
運動完之後記得要
貓咪一直在我旁邊
謝謝大家這段時間的
早上趕著出門，忘記帶
這個週末想在家裡
他講的笑話讓大家都
學習新的語言需要
等我忙完這一陣子，再一起""".split("\n")
NOISE = [
    ["邱雅雯：影印紙缺貨，週四才會到", "邱雅雯：先用回收紙"],
    ["$ npm install", "已安裝 214 個套件", "發現 2 個低風險問題"],
    ["主旨：第三季財務報表", "請於十月十二日前確認數字", "財務部 賴明德"],
    ["《雲端架構入門》", "作者 柳家豪", "庫存 3 本"],
]


def screen(lines, seed):
    rnd = random.Random(seed)
    out = list(lines)
    for f in rnd.sample(FILLER, len(FILLER)):
        if len("\n".join([*out, f])) > 205:
            break
        out.append(f)
    # 整組一起移動，答案不會總是在最後
    k = rnd.randrange(len(out) - len(lines) + 1)
    rest = out[len(lines):]
    return "\n".join([*rest[:k], *lines, *rest[k:]])


def build(main_swift):
    src = open(main_swift, encoding="utf-8").read()
    out = []
    for m in re.finditer(r'\.init\(id:"(\w+)".*?ctx:"([^"]*)",keys:\[(.*?)\].*?lines:\[(.*?)\]\)', src):
        q = lambda s: re.findall(r'"([^"]*)"', s)
        out.append({"set": "old", "ctx": m[2], "keys": q(m[3]), "screen": screen(q(m[4]), len(out))})
    assert len(out) == 24
    for l in REL:
        ctx, keys, *lines = l.split("|")
        out.append({"set": "rel", "ctx": ctx, "keys": keys.split(","), "screen": screen(lines, len(out))})
    for i, ctx in enumerate(IRR):
        out.append({"set": "irr", "ctx": ctx, "keys": [], "screen": screen(NOISE[i % 4], len(out))})
    return out


if __name__ == "__main__":
    c = build(sys.argv[1])
    json.dump(c, open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    for x in c:
        assert not x["keys"] or any(k in x["screen"] for k in x["keys"]), x
    print(len(c), {s: sum(x["set"] == s for x in c) for s in ("old", "rel", "irr")})
