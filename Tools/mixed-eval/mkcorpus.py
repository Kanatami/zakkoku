# 過去に利用者が書いた文（OpenCode・Claude Code の入力）を集め、日本語の文を1行ずつにする。中身は表示しない。
import sqlite3,os,json,re,sys,collections
o=sys.argv[1]; texts=[]
db=sqlite3.connect("file:"+os.path.expanduser("~/.local/share/opencode/opencode.db")+"?mode=ro",uri=True)
child={r[0] for t in('session','session_v2') for r in db.execute(f'select id from {t} where parent_id is not null')}
users={}
for mid,sid0,t,d in db.execute("select id,session_id,time_created,data from message"):
    if sid0 in child: continue
    try:d=json.loads(d)
    except ValueError:continue
    if d.get("role")=="user": users[mid]=t
for mid,d in db.execute("select message_id,data from part"):
    if mid not in users: continue
    try:d=json.loads(d)
    except ValueError:continue
    if d.get("type")=="text" and not d.get("synthetic") and isinstance(d.get("text"),str): texts.append((users[mid]/1000,"opencode",d["text"]))
n1=len(texts)
for sid,typ,t,d in db.execute("select session_id,type,time_created,data from session_message"):
    if typ!="user" or sid in child: continue
    try:d=json.loads(d)
    except ValueError:continue
    x=d.get("text") or d.get("content")
    if isinstance(x,str): texts.append((t/1000,"opencode2",x))
n2=len(texts)
p=os.path.expanduser("~/.claude/history.jsonl")
if os.path.exists(p):
    for l in open(p,encoding="utf-8",errors="replace"):
        try:e=json.loads(l)
        except ValueError:continue
        if isinstance(e.get("display"),str): texts.append(((e.get("timestamp") or 0)/1000,"claude",e["display"]))
print("入力の数 opencode",n1,"opencode v2",n2-n1,"claude",len(texts)-n2)
seen=set(); out=[]
for t,src,x in sorted(texts):
    if len(x)>1500 or "<" in x[:2000] and ">" in x: continue          # 貼り付けやシステム文を除く
    for s in re.split(r"[。\n！？!?]+",x):
        s=s.strip()
        if not(4<=len(s)<=60) or s in seen: continue
        if not re.search(r"[ぁ-ゖ]",s) or re.search(r"[/\\`_=<>{}\[\]|#@$%^&*~:;\"']|https?|\.\w",s): continue
        if not re.fullmatch(r"[ぁ-ゖァ-ヺー一-鿿々A-Za-z0-9 、,（）()・\-+.]+",s): continue
        seen.add(s); out.append({"t":t,"src":src,"text":s})
json.dump(out,open(o+"/private/corpus.json","w"),ensure_ascii=False)
mixed=[x for x in out if re.search(r"[A-Za-z]{2,}",x["text"])]
import datetime
d=lambda t:datetime.date.fromtimestamp(t).isoformat() if t else "?"
print("文",len(out),"うち英字2字以上を含む",len(mixed),"期間",d(out[0]["t"]),"〜",d(out[-1]["t"]))
w=collections.Counter(m.lower() for x in out for m in re.findall(r"[A-Za-z]{2,}",x["text"]))
print("英字の語の種類",len(w),"延べ",sum(w.values()),"2回以上",sum(v>1 for v in w.values()))
sp=sum(bool(re.search(r"[ぁ-ゖ一-鿿] [A-Za-z]|[A-Za-z] [ぁ-ゖ一-鿿]",x["text"])) for x in mixed); print("日本語と英字の間に空白がある文",sp)
up=collections.Counter("大文字入り" if any(c.isupper() for c in m) else "小文字だけ" for x in out for m in re.findall(r"[A-Za-z]{2,}",x["text"])); print(dict(up))
