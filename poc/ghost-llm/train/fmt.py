"""訓練與推論共用的輸入格式。前文後面一定要有 <續寫>：少了它，模型分不清前文結尾是不是自己寫的，會直接輸出結束。
愈少變動的放愈前面（畫面、後文、前文），打字時 KV 快取才能重用。沒有後文時，和第一版的格式逐字相同。"""
import re

MARK = re.compile("</?(?:畫面|後文|輸入|續寫)>")


def prompt(ctx, screen="", after=""):
    return ((f"<畫面>\n{screen}\n</畫面>\n" if screen else "") + (f"<後文>{MARK.sub('', after)}</後文>\n" if after else "")
            + f"<輸入>{MARK.sub('', ctx)}\n<續寫>")
