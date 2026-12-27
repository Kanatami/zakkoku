# 区切り（正解の区切り、または mixed-eval --out の結果）を genmai-90M の変換に通し、文全体が合うかを数える。
# 文の中身は表示しない。
import json,re,sys,subprocess,glob,os,unicodedata
o,table,cli,setpath,spanspath,tag=sys.argv[1:7]
ent={}
for l in open(table,encoding="utf-8"):
    f=l.rstrip("\n").split("\t")
    if len(f)>=2 and f[0] and f[1] and re.fullmatch("[ぁ-ゖー]+",f[1]): ent[f[0]]=(f[1],len(f[2]) if len(f)>2 else 0)
mx=max(map(len,ent))
def kana(r):
    out=[];i=0
    while i<len(r):
        for n in range(min(mx,len(r)-i),0,-1):
            e=ent.get(r[i:i+n])
            if e and n>e[1]: out.append(e[0]); i+=n-e[1]; break
        else: out.append(r[i]); i+=1
    return "".join(out)
SYM={",":"、",".":"。","?":"？","!":"！","[":"「","]":"」","/":"・"}
items=json.load(open(setpath))
if spanspath=="gold":
    allspans=[]
    for x in items:
        k=x["keys"]; l=list(x["labels"])
        for i,c in enumerate(k):
            if c=="-" and l[i]=="P": l[i]="E" if 0<i<len(k)-1 and l[i-1]=="E" and l[i+1]=="E" else ("J" if i and l[i-1]=="J" else "P")
        sp=[]
        for m in re.finditer(r"J+|E+|P","".join(l)):
            s=k[m.start():m.end()]; t=m.group()[0]
            sp.append({"t":t,"keys":s,"kana":kana(s) if t=="J" else ""})
        allspans.append(sp)
else:
    allspans=[[{"t":"E" if s["english"] else ("J" if s["kana"] else "P"),"keys":s["keys"],"kana":s["kana"]} for s in x["spans"]] for x in json.load(open(spanspath))]
# 英語の区間で切った「日本語と記号の並び」を1回の変換にする
plans=[]
for sp in allspans:
    runs=[];cur=None
    for s in sp:
        if s["t"]=="E":
            if cur is not None: runs.append(("J",cur)); cur=None
            runs.append(("E",s["keys"]))
        else:
            cur=(cur or "")+(s["kana"] if s["t"]=="J" else SYM.get(s["keys"],s["keys"]))
    if cur is not None: runs.append(("J",cur))
    plans.append(runs)
sc=[0.0]*len(plans); out=[""]*len(plans); pos=[0]*len(plans); stage=0; calls=0
env=dict(os.environ)
while True:
    todo=[]
    for i,runs in enumerate(plans):
        while pos[i]<len(runs) and (runs[pos[i]][0]=="E" or not re.search("[ぁ-ゖ]",runs[pos[i]][1])):
            out[i]+=runs[pos[i]][1]; pos[i]+=1
        if pos[i]<len(runs): todo.append(i)
    if not todo: break
    d=f"{o}/private/pipe"; q=f"{d}/{tag}-{stage}.json"
    json.dump([{"query":plans[i][pos[i]][1],"answer":["-"],"left_context":out[i]} for i in todo],open(q,"w"),ensure_ascii=False)
    subprocess.run([cli,"eval","--tag",tag,"--out-dir",d,q],capture_output=True,env=env,check=True)
    g=json.load(open(glob.glob(f"{d}/gen_{tag}_*_{tag}-{stage}.json")[0]))["items"]
    assert len(g)==len(todo)
    for i,x in zip(todo,g):
        c=x.get("candidates") or x.get("n_best") or x.get("outputs")
        top=x["top1"] if "top1" in x else (c[0] if isinstance(c[0],str) else c[0].get("text"))
        out[i]+=top; pos[i]+=1; sc[i]+=(c[0].get('score') or 0) if not isinstance(c[0],str) else 0
    calls+=len(todo); stage+=1
def norm(s):
    s=unicodedata.normalize("NFKC",s).lower()
    for a,b in(("、",","),("。","."),("・","/"),("「","["),("」","]")): s=s.replace(a,b)
    return re.sub(r"\s+","",s)
ok=[norm(a)==norm(x["answer"]) for a,x in zip(out,items)]
json.dump([{"out":a,"ok":b,"score":c} for a,b,c in zip(out,ok,sc)],open(f"{o}/private/pipe/result-{tag}.json","w"),ensure_ascii=False)
print(f"{tag}: 文全体が一致 {sum(ok)}/{len(ok)} ({sum(ok)/len(ok)*100:.1f}%) 変換 {calls} 回")
