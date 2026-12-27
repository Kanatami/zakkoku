# 過去の文から問題を作る。古い8割を「語を集める側」、新しい2割を「測る側」にする。中身は表示しない。
import json,re,sys,subprocess,collections,importlib.util
o=sys.argv[1]; spec=importlib.util.spec_from_file_location("mk",o+"/mksets_lib.py"); mk=importlib.util.module_from_spec(spec); spec.loader.exec_module(mk)
# 利用者の打ち方: 記録でいちばん多く使った綴りにそろえる（3回以上打ったかなだけ。ん は nn）
mk.K["じ"]="ji"; mk.K.update({"じゃ":"ja","じゅ":"ju","じょ":"jo"})
cnt={l.split("\t")[0]:int(l.split("\t")[1]) for l in open(o+"/private/style.tsv",encoding="utf-8")}
var={}
for l in open(sys.argv[2],encoding="utf-8"):
    f=l.rstrip("\n").split("\t")
    if len(f)==2 and f[0] and re.fullmatch("[ぁ-ゖ]+",f[1]) and cnt.get(f[0],0)>=3 and cnt[f[0]]>var.get(f[1],("",0))[1]: var[f[1]]=(f[0],cnt[f[0]])
changed=0
for kana,(sp,n) in var.items():
    if kana in("ん","っ"): continue
    old=mk.K.get(kana) or mk.base.get(kana)
    if old!=sp: changed+=1; mk.K[kana]=sp
print("記録に合わせて変えた綴り",changed)
C=json.load(open(o+"/private/corpus.json"))
res=subprocess.run([o+"/reading"],input="\n".join(x["text"] for x in C),capture_output=True,text=True).stdout.split("\n")
hira=lambda s:"".join(chr(ord(c)-0x60) if "ァ"<=c<="ヶ" else c for c in s)
items=[];bad=0
for x,line in zip(C,res):
    f=line.split("\t"); keys=[];labs=[];ok=True
    for surface,reading in zip(f[0::2],f[1::2]):
        for part in re.findall(r"[A-Za-z]+|[ぁ-ゖァ-ヺー]+|[一-鿿々]+|.",surface) if not re.fullmatch(r"[一-鿿々ぁ-ゖァ-ヺー]+",surface) or re.fullmatch(r"[ぁ-ゖァ-ヺー]+",surface) else [surface]:
            if re.fullmatch(r"[A-Za-z]+",part): keys.append(part); labs.append("E"*len(part))
            elif re.fullmatch(r"[ぁ-ゖァ-ヺー]+",part):
                r=mk.romaji(hira(part).replace("ゕ","か").replace("ゖ","け"),"k")
                if r is None: ok=False;break
                keys.append(r); labs.append("J"*len(r))
            elif re.fullmatch(r"[一-鿿々ぁ-ゖァ-ヺー]+",part):
                r=mk.romaji(reading,"k") if re.fullmatch(r"[ぁ-ゖー]+",reading or "") else None
                if r is None: ok=False;break
                keys.append(r); labs.append("J"*len(r))
            else:
                c=mk.P.get(part,part)
                if not c.isascii(): ok=False;break
                keys.append(c); labs.append("P"*len(c))
        if not ok: break
    if not ok: bad+=1; continue
    k="".join(keys); l="".join(labs)
    # ん の後ろに英字が続くと n が英字とつながるので、日本語の末尾の n は nn にそろえてある（k 方式）
    items.append({"t":x["t"],"keys":k,"labels":l,"answer":x["text"]})
items.sort(key=lambda x:x["t"]); cut=int(len(items)*0.8); tr,te=items[:cut],items[cut:]
def low(it,nospace=False):
    out=[]
    for x in it:
        k,l=x["keys"].lower(),x["labels"]
        if nospace:
            keep=[i for i,c in enumerate(k) if c!=" "]; k="".join(k[i] for i in keep); l="".join(l[i] for i in keep)
            if re.search(r"E(?=E)",l) and re.search(r"[A-Za-z] +[A-Za-z]",x["keys"]): continue   # 英語の語が連続する文は空白なしでは打てない
        out.append({"keys":k,"labels":l,"answer":x["answer"]})
    return out
E=lambda it:[x for x in it if "E" in x["labels"]]; J=lambda it:[x for x in it if "E" not in x["labels"]]
for name,it in(("train",tr),("test",te)):
    json.dump(low(E(it)),open(f"{o}/private/real-mix-{name}.json","w"),ensure_ascii=False)
    json.dump(low(E(it),True),open(f"{o}/private/real-mixns-{name}.json","w"),ensure_ascii=False)
    json.dump(low(J(it)),open(f"{o}/private/real-ja-{name}.json","w"),ensure_ascii=False)
    json.dump([{"keys":x["keys"],"labels":x["labels"],"answer":x["answer"]} for x in E(it)],open(f"{o}/private/real-mixcase-{name}.json","w"),ensure_ascii=False)
json.dump(low(tr,True),open(f"{o}/private/real-allns-train.json","w"),ensure_ascii=False); json.dump(low(te,True),open(f"{o}/private/real-allns-test.json","w"),ensure_ascii=False)
voc=collections.Counter(w.lower() for x in tr for w in re.findall(r"[A-Za-z]{2,}",x["keys"][:0]+"".join(c if l=="E" else " " for c,l in zip(x["keys"],x["labels"]))))
open(o+"/private/vocab-train.tsv","w").write("".join(f"{w}\t{n}\n" for w,n in voc.most_common()))
tev=collections.Counter(w.lower() for x in te for w in re.findall(r"[A-Za-z]{2,}","".join(c if l=="E" else " " for c,l in zip(x["keys"],x["labels"]))))
import datetime
print("読みを付けられた文",len(items),"除いた",bad,"境目",datetime.date.fromtimestamp(te[0]["t"]))
print("集める側: 混在",len(E(tr)),"日本語だけ",len(J(tr)),"| 測る側: 混在",len(E(te)),"日本語だけ",len(J(te)),"空白なしの混在",len(json.load(open(o+"/private/real-mixns-test.json"))))
print("集める側の英字の語",len(voc),"種類 | 測る側の語",len(tev),"種類、延べ",sum(tev.values()),"うち集める側にあった語: 種類",sum(w in voc for w in tev),"延べ",sum(n for w,n in tev.items() if w in voc))
