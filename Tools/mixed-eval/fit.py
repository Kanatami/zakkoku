import json,sys,itertools
p=sys.argv[1]; tag=sys.argv[2] if len(sys.argv)>2 else "plain"
L=lambda n:json.load(open(f"{p}/pipe/rescored-{n}.json"))
def pick(x,b,g,m):
    c=x["cands"]; best=0; bg=m
    for j in range(1,len(c)):
        gain=(c[j]["score"]-c[0]["score"])-b*c[j]["cost"]/500-g*(c[j]["english"]-c[0]["english"])
        if gain>bg: bg=gain; best=j
    return c[best]
def run(d,b,g,m,key="right"): return sum(pick(x,b,g,m)[key] for x in d)
trm,trj=L("plain-real-mixns-train-300"),L("plain-real-ja-train-300")
grid=list(itertools.product([0,0.02,0.05,0.1,0.2,0.5,1],[0,0.02,0.05,0.1,0.2,0.4],[0,0.05,0.1,0.2,0.5,1,2]))
rows=sorted(((run(trm,*q)+run(trj,*q),run(trm,*q),run(trj,*q),q) for q in grid),reverse=True)
print("調整用: 選び直しなし 英語入り",sum(x["cands"][0]["right"] for x in trm),"/",len(trm),"日本語だけ",sum(x["cands"][0]["right"] for x in trj),"/",len(trj), "| 候補に正解があれば必ず選べた場合",sum(any(c["right"] for c in x["cands"]) for x in trm))
for r in rows[:6]: print("  ",r)
# 日本語だけの文を1つも壊さない設定のうち最良
safe=[r for r in rows if r[2]>=sum(x["cands"][0]["right"] for x in trj)]; print("日本語を崩さない最良",safe[0])
for name,q in(("最良",rows[0][3]),("日本語を崩さない最良",safe[0][3])):
    for t in([tag] if tag=="plain" else ["plain",tag]):
        tem,tej=L(f"{t}-real-mixns-test"),L(f"{t}-real-ja-test")
        print(f"測る側 [{t}] {name} {q}: 区切り 英語入り {sum(x['cands'][0]['right'] for x in tem)} → {run(tem,*q)} / {len(tem)}、日本語だけ {sum(x['cands'][0]['right'] for x in tej)} → {run(tej,*q)} / {len(tej)}"
              f" | 文全体 英語入り {sum(x['cands'][0]['ok'] for x in tem)} → {run(tem,*q,'ok')}、日本語だけ {sum(x['cands'][0]['ok'] for x in tej)} → {run(tej,*q,'ok')}"
              f" | 上限 {sum(any(c['right'] for c in x['cands']) for x in tem)}")
