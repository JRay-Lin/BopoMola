"""訓練與推論共用的輸入格式。前文後面一定要有 <續寫>：少了它，模型分不清前文結尾是不是自己寫的，會直接輸出結束。"""


def prompt(ctx, screen=""):
    return (f"<畫面>\n{screen}\n</畫面>\n" if screen else "") + f"<輸入>{ctx}\n<續寫>"
