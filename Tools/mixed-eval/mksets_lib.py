# 測定用の問題を作る。出力は {"keys","labels"}（J=日本語、E=英語、P=記号・数字・空白）
import json,re,sys,random

H={"し":"shi","ち":"chi","つ":"tsu","ふ":"fu","じ":"ji","しゃ":"sha","しゅ":"shu","しょ":"sho","ちゃ":"cha","ちゅ":"chu","ちょ":"cho","じゃ":"ja","じゅ":"ju","じょ":"jo"}
K={"し":"si","ち":"ti","つ":"tu","ふ":"hu","じ":"zi","しゃ":"sya","しゅ":"syu","しょ":"syo","ちゃ":"tya","ちゅ":"tyu","ちょ":"tyo","じゃ":"zya","じゅ":"zyu","じょ":"zyo"}
base={}
rows={"":"aiueo","k":"かきくけこ","s":"さしすせそ","t":"たちつてと","n":"なにぬねの","h":"はひふへほ","m":"まみむめも","r":"らりるれろ","g":"がぎぐげご","z":"ざじずぜぞ","d":"だぢづでど","b":"ばびぶべぼ","p":"ぱぴぷぺぽ"}
for c,ks in rows.items():
    for v,ka in zip("aiueo",ks if c else "あいうえお"): base[ka]=c+v
base.update({"や":"ya","ゆ":"yu","よ":"yo","わ":"wa","を":"wo","ゔ":"vu","ぁ":"la","ぃ":"li","ぅ":"lu","ぇ":"le","ぉ":"lo","ゃ":"lya","ゅ":"lyu","ょ":"lyo","ゎ":"lwa","ー":"-","ゐ":"wi","ゑ":"we"})
for c,ka in {"ky":"き","gy":"ぎ","ny":"に","hy":"ひ","by":"び","py":"ぴ","my":"み","ry":"り","sy":"し","ty":"ち","zy":"じ","dy":"ぢ"}.items():
    for v,sm in zip("auo","ゃゅょ"): base[ka+sm]=c+v
    base[ka+"ぇ"]=c+"e"
base.update({"ふぁ":"fa","ふぃ":"fi","ふぇ":"fe","ふぉ":"fo","うぃ":"wi","うぇ":"we","うぉ":"who","ゔぁ":"va","ゔぃ":"vi","ゔぇ":"ve","ゔぉ":"vo","てぃ":"thi","でぃ":"dhi","とぅ":"twu","どぅ":"dwu","でゅ":"dhu","てゅ":"thu","つぁ":"tsa","つぃ":"tsi","つぇ":"tse","つぉ":"tso","しぇ":"she","ちぇ":"che","じぇ":"je","くぁ":"qa","くぃ":"qi","くぇ":"qe","くぉ":"qo","ぐぁ":"gwa","いぇ":"ye"})
def romaji(kana,style):
    t=dict(base); t.update(H if style=="h" else K)
    if style=="k": t.update({"しぇ":"sye","ちぇ":"tye","じぇ":"zye"})
    out=[];i=0
    while i<len(kana):
        c=kana[i]
        if c=="っ":
            nx=None
            for L in(2,1):
                if kana[i+1:i+1+L] in t: nx=t[kana[i+1:i+1+L]]; break
            if nx and nx[0] not in "aiueon-": out.append(nx[0])
            else: out.append("ltu")
            i+=1; continue
        if c=="ん":
            nx=kana[i+1:i+2]
            r=t.get(kana[i+1:i+3]) or t.get(nx) or ""
            if style=="k" or not nx or not r or r[0] in "aiueoyn" or nx in "っー": out.append("nn")
            else: out.append("n")
            i+=1; continue
        for L in(2,1):
            if kana[i:i+L] in t: out.append(t[kana[i:i+L]]); i+=L; break
        else: return None
    return "".join(out)
P={"、":",","。":".","？":"?","！":"!","・":"/","「":"[","」":"]","（":"(","）":")"," ":" ","　":" "}
def keys_of(reading,style):
    ks=[];ls=[]
    for part in re.findall(r"[ぁ-ゖー]+|[^ぁ-ゖー]",reading):
        if re.match(r"[ぁ-ゖー]",part):
            r=romaji(part,style)
            if r is None: return None
            ks.append(r); ls.append("J"*len(r))
        else:
            c=P.get(part,part)
            if not c.isascii(): return None
            ks.append(c); ls.append("P")
    return "".join(ks),"".join(ls)
