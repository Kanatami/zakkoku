# mixed-eval --alternatives の候補をすべて genmai-90M で変換し、確信度（対数確率の合計）を付けて保存する。
# 文の中身は表示しない。
import json,re,sys,subprocess,glob,os,unicodedata
o,cli,setpath,altpath,tag=sys.argv[1:6]
SYM={",":"、",".":"。","?":"？","!":"！","[":"「","]":"」","/":"・"}
items=json.load(open(setpath)); alts=json.load(open(altpath)); assert len(items)==len(alts)
def plan(spans):
    runs=[];cur=None
    for s in spans:
        if s["english"]:
            if cur is not None: runs.append(("J",cur)); cur=None
            runs.append(("E",s["keys"]))
        else: cur=(cur or "")+(s["kana"] or SYM.get(s["keys"],s["keys"]))
    if cur is not None: runs.append(("J",cur))
    return runs
cands=[]   # (item, candidate index, plan)
for i,x in enumerate(alts):
    cands.append((i,0,plan(x["spans"])))
    for j,a in enumerate(x["alternatives"]): cands.append((i,j+1,plan(a["spans"])))
out=[""]*len(cands); sc=[0.0]*len(cands); pos=[0]*len(cands); cache={}; stage=0; calls=0
while True:
    todo=[]
    for c,(i,j,runs) in enumerate(cands):
        while pos[c]<len(runs):
            kind,text=runs[pos[c]]
            if kind=="E" or not re.search("[ぁ-ゖ]",text): out[c]+=text; pos[c]+=1; continue
            hit=cache.get((out[c][-40:],text))
            if hit is None: break
            out[c]+=hit[0]; sc[c]+=hit[1]; pos[c]+=1
        if pos[c]<len(runs): todo.append(c)
    if not todo: break
    keys=list(dict.fromkeys((out[c][-40:],cands[c][2][pos[c]][1]) for c in todo))
    d=f"{o}/private/pipe"; q=f"{d}/{tag}-{stage}.json"
    json.dump([{"query":t,"answer":["-"],"left_context":ctx} for ctx,t in keys],open(q,"w"),ensure_ascii=False)
    subprocess.run([cli,"eval","--tag",tag,"--out-dir",d,q],capture_output=True,check=True)
    g=json.load(open(glob.glob(f"{d}/gen_{tag}_*_{tag}-{stage}.json")[0]))["items"]; assert len(g)==len(keys)
    for k,x in zip(keys,g): cache[k]=(x["outputs"][0]["text"],x["outputs"][0]["score"])
    calls+=len(keys); stage+=1
def norm(s):
    s=unicodedata.normalize("NFKC",s).lower()
    for a,b in(("、",","),("。","."),("・","/"),("「","["),("」","]")): s=s.replace(a,b)
    return re.sub(r"\s+","",s)
res=[{"right":x["right"],"cands":[]} for x in alts]
for c,(i,j,runs) in enumerate(cands):
    a=alts[i] if j==0 else alts[i]["alternatives"][j-1]
    res[i]["cands"].append({"cost":0 if j==0 else a["cost"],"right":a["right"],"score":sc[c],"ok":norm(out[c])==norm(items[i]["answer"]),
        "english":sum(len(t) for k,t in runs if k=="E"),"kana":sum(len(t) for k,t in runs if k=="J")})
json.dump(res,open(f"{o}/private/pipe/rescored-{tag}.json","w"))
print(tag,"候補",len(cands),"変換",calls,"回")
