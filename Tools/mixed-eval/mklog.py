# 入力の記録から、実際に打った日本語と英字で問題を作る。中身は表示しない（件数だけ）。
import json,glob,os,re,sys,importlib.util
o=sys.argv[1]; spec=importlib.util.spec_from_file_location("mk",o+"/mksets_lib.py"); mk=importlib.util.module_from_spec(spec); spec.loader.exec_module(mk)
log=os.path.expanduser("~/Library/Application Support/Zakkoku/typing-log")
commits=[]; starts=[]; composing=False
for p in sorted(glob.glob(log+"/ime-*.jsonl")):
    for l in open(p,encoding="utf-8"):
        try:e=json.loads(l)
        except ValueError:continue
        if e["ev"]=="compose":
            if not composing: starts.append(e["t"]); composing=True
        elif e["ev"] in("commit","end"):
            if e["ev"]=="commit" and e.get("kana") and starts: commits.append((starts[-1],e["t"],e["kana"],e.get("text","")))
            composing=False
runs=[]; cur="";t0=t1=None
def end():
    global cur
    if len(cur)>=2: runs.append((t0,t1,cur))
    cur=""
for p in sorted(glob.glob(log+"/keys-*.jsonl")):
    for l in open(p,encoding="utf-8"):
        try:e=json.loads(l)
        except ValueError:continue
        if e.get("ev")!="key" or "keylayout" not in e["source"]: end(); continue
        t=e.get("text") or ""
        if e.get("code")==51: cur=cur[:-1]; continue
        if re.fullmatch("[A-Za-z]",t):
            if not cur: t0=e["t"]
            cur+=t; t1=e["t"]
        else: end()
end()
ja={"h":[],"k":[]}; kanaonly=0
for s,t,kana,text in commits:
    if not re.fullmatch(r"[ぁ-ゖー、。？！]+",kana): continue
    kanaonly+=1
    for st in "hk":
        k=mk.keys_of(kana,st)
        if k: ja[st].append({"keys":k[0],"labels":k[1]})
en=[{"keys":r.lower(),"labels":"E"*len(r)} for _,_,r in runs]
mix={"h":[],"k":[]}
for a,b,r in runs:
    nxt=[c for c in commits if 0<=c[0]-b<=8]; prv=[c for c in commits if 0<=a-c[1]<=8]
    for st in "hk":
        if nxt and re.fullmatch(r"[ぁ-ゖー]+",nxt[0][2]):
            k=mk.keys_of(nxt[0][2],st)
            if k: mix[st].append({"keys":r.lower()+k[0],"labels":"E"*len(r)+k[1]})
        if prv and re.fullmatch(r"[ぁ-ゖー]+",prv[-1][2]):
            k=mk.keys_of(prv[-1][2],st)
            if k:
                j=k[0]+("n" if prv[-1][2].endswith("ん") and not k[0].endswith("nn") else "")
                mix[st].append({"keys":j+r.lower(),"labels":"J"*len(j)+"E"*len(r)})
for st in "hk":
    json.dump(ja[st],open(f"{o}/private/log-ja-{st}.json","w"),ensure_ascii=False); json.dump(mix[st],open(f"{o}/private/log-mix-{st}.json","w"),ensure_ascii=False)
json.dump(en,open(f"{o}/private/log-en.json","w"),ensure_ascii=False)
print("確定",len(commits),"かなだけ",kanaonly,"日本語の問題",len(ja["h"]),"ABC の英字の並び",len(runs),"前後に日本語が続く",len(mix["h"]))
