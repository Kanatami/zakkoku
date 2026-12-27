# 測定用の問題を作る。出力は {"keys","labels"}（J=日本語、E=英語、P=記号・数字・空白）
import json,re,sys,random
b,o=sys.argv[1:3]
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
ans=lambda r:r["answer"][0] if isinstance(r["answer"],list) else r["answer"]
def ja(rows,style):
    out=[]
    for r in rows:
        k=keys_of(r["query"],style)
        if k: out.append({"keys":k[0],"labels":k[1],"answer":ans(r)})
    return out
load=lambda n:json.load(open(f"{b}/data/{n}.json"))
kata2hira=lambda s:"".join(chr(ord(c)-0x60) if "ァ"<=c<="ヶ" else c for c in s)
W=dict(l.split() for l in open(sys.argv[3],encoding="utf-8") if l.strip() and not l.startswith("#"))
def mixed(rows,style):
    out=[]
    for r in rows:
        a=ans(r); q=r["query"]
        for m in re.finditer(r"[ァ-ヴー]+",a):
            en=W.get(m.group()); h=kata2hira(m.group())
            if not en or q.count(h)!=1 or a.count(m.group())!=1: continue
            i=q.index(h); pre=keys_of(q[:i],style); post=keys_of(q[i+len(h):],style)
            if pre is None or post is None: continue
            if pre[0].endswith("n") and not pre[0].endswith("nn") and q[i-1:i]=="ん": pre=(pre[0]+"n",pre[1]+"J")
            out.append({"keys":pre[0]+en+post[0],"labels":pre[1]+"E"*len(en)+post[1],"answer":a[:m.start()]+en+a[m.end():],"word":en})
    return out
stats={}
for name,src in(("dev",["natural/random_dev","natural/trap_dev"]),("test",["natural/random_test","natural/trap_test","ajimee"])):
    rows=[r for s in src for r in load(s)]
    for st in "hk":
        j=ja(rows,st); m=mixed(rows,st)
        json.dump(j,open(f"{o}/ja-{name}-{st}.json","w"),ensure_ascii=False); json.dump(m,open(f"{o}/mix-{name}-{st}.json","w"),ensure_ascii=False)
        stats[f"{name}-{st}"]=(len(rows),len(j),len(m),len({x["word"] for x in m}))
print(stats)
import collections
m=json.load(open(f"{o}/mix-dev-h.json")); print(collections.Counter(x["word"] for x in m).most_common(25)); print(m[0]); print(m[7])
