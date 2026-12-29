# 入力の記録から、かなごとにどの綴りで打ったかを数える（綴り<TAB>回数）。打った内容は出さない。
import json,glob,os,re,sys,collections
table,out=sys.argv[1:3]; until=sys.argv[3] if len(sys.argv)>3 else '9999'; later=[]
ent={}
for l in open(table,encoding="utf-8"):
    f=l.rstrip("\n").split("\t")
    if len(f)>=2 and f[0] and f[1] and re.fullmatch("[ぁ-ゖー]+",f[1]): ent[f[0]]=(f[1],len(f[2]) if len(f)>2 else 0)
mx=max(map(len,ent))
log=os.path.expanduser("~/Library/Application Support/Zakkoku/typing-log")
runs=[];cur="";days=[]
for p in sorted(glob.glob(log+"/keys-*.jsonl")):
    day=os.path.basename(p)[5:15]; mark=len(runs)
    if cur: runs.append(cur); cur=''
    for l in open(p,encoding="utf-8"):
        try:e=json.loads(l)
        except ValueError:continue
        if e.get("ev")!="key": continue
        t=e.get("text") or ""
        if "keylayout" in e["source"]: 
            if cur: runs.append(cur); cur=""
            continue
        if e.get("code")==51: cur=cur[:-1]; continue
        if re.fullmatch("[a-z-]",t): cur+=t
        else:
            if cur: runs.append(cur); cur=""
    if cur: runs.append(cur); cur=''
    days.append((day,mark,len(runs)))
allruns=runs; runs=[r for d,a,b in days if d<=until for r in allruns[a:b]]; later=[r for d,a,b in days if d>until for r in allruns[a:b] if len(r)>=2]
c=collections.Counter()
for r in runs:
    i=0
    while i<len(r):
        for n in range(min(mx,len(r)-i),0,-1):
            e=ent.get(r[i:i+n])
            if e and n>e[1]:
                used=n-e[1]
                # 末尾でない n（次に子音が来て ん になる）は「n+」と数える
                c[r[i:i+used]+("+" if e[1] else "")]+=1; i+=used; break
        else: i+=1
open(out,"w").write("".join(f"{k}\t{v}\n" for k,v in sorted(c.items())))
json.dump([{"keys":r,"labels":"J"*len(r)} for r in later],open(os.path.dirname(out)+"/log-keys-ja.json","w"))
print("あとの日の打鍵の並び",len(later))
print("打鍵の並び",len(runs),"綴りの種類",len(c),"延べ",sum(c.values()))
bykana=collections.defaultdict(dict)
for k,(kana,pend) in ent.items():
    s=k[:len(k)-pend]+("+" if pend else "")
    bykana[kana][s]=c.get(s,0)
for kana,v in sorted(bykana.items(),key=lambda x:-sum(x[1].values())):
    if len(v)>1 and sum(v.values())>=15: print(kana,dict(sorted(v.items(),key=lambda x:-x[1])))
