#!/usr/bin/env python3
"""Makes an evaluation set of readings typed with one wrong key, for `genmai-cli typo-eval` and `live-eval`.

Each reading of the input set (.json: [{query, answer, left_context}]) is turned into romaji keys with Mozc's
table, one typing error is put in (a key missing 30%, the key next to it 30%, two keys swapped 20%, a key twice
20%) and the keys are turned into kana again as Mozc's composer shows them (a letter that makes no kana stays, in
full width). The output items have the reading typed as `query`, the reading meant as `meant` and the kind of the
error as `typo`; the answers are those of the reading meant.

usage: make_typos.py <romanji-hiragana.tsv> <in.json> <out.json> [count] [seed]
(the table: Vendor/mozc/src/data/preedit/romanji-hiragana.tsv)"""
import json, random, sys

table_path, src, dst = sys.argv[1:4]
count = int(sys.argv[4]) if len(sys.argv) > 4 else 10**9
rng = random.Random(int(sys.argv[5]) if len(sys.argv) > 5 else 1)
rules = {}
for line in open(table_path, encoding="utf-8"):
    f = line.rstrip("\n").split("\t")
    if len(f) >= 2 and f[0] and not line.startswith("#"):
        rules.setdefault(f[0], (f[1], f[2] if len(f) > 2 else ""))
prefixes = {k[:i] for k in rules for i in range(1, len(k))}
# kana → keys (the shortest spelling, the first of the table among those of the same length)
back = {}
for k, (out, pending) in rules.items():
    if not pending and k.isascii() and k.isalpha() or k == "-":
        if out not in back or len(k) < len(back[out]):
            back[out] = k
maxkana = max(len(k) for k in back)

def to_romaji(kana):
    out, i = [], 0
    while i < len(kana):
        if kana[i] == "っ" and i + 1 < len(kana):
            for n in range(maxkana, 0, -1):
                nxt = back.get(kana[i + 1:i + 1 + n])
                if nxt and nxt[0] not in "aiueon-":
                    out.append(nxt[0]); break
            else:
                out.append("xtu")
            i += 1; continue
        if kana[i] == "ん":
            out.append("nn"); i += 1; continue
        for n in range(maxkana, 0, -1):
            r = back.get(kana[i:i + n])
            if r:
                out.append(r); i += n; break
        else:
            return None
    return "".join(out)

def to_kana(romaji):
    out, pending = [], ""
    def flush(final):
        nonlocal pending
        while pending:
            if not final and (pending in prefixes):
                return
            if pending in rules and (final or pending not in prefixes):
                o, p = rules[pending]; out.append(o); pending = p
                if p: 
                    if final: continue
                    return
                continue
            for n in range(len(pending) - 1, 0, -1):
                if pending[:n] in rules:
                    o, p = rules[pending[:n]]; out.append(o); pending = p + pending[n:]; break
            else:
                out.append(chr(ord(pending[0]) + 0xFEE0) if pending[0].isalpha() else pending[0]); pending = pending[1:]
    for c in romaji:
        pending += c
        flush(False)
    if pending == "n":
        out.append("ん"); pending = ""
    flush(True)
    return "".join(out)

ROWS = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]
near = {}
for y, row in enumerate(ROWS):
    for x, c in enumerate(row):
        s = set()
        for dy in (-1, 0, 1):
            if 0 <= y + dy < 3:
                for dx in (-1, 0, 1):
                    if 0 <= x + dx < len(ROWS[y + dy]) and (dx or dy):
                        s.add(ROWS[y + dy][x + dx])
        near[c] = sorted(s)

def typo(r):
    idx = [i for i, c in enumerate(r) if c.isalpha()]
    if len(idx) < 4: return None, None
    kind = rng.choices(["delete", "replace", "swap", "double"], [30, 30, 20, 20])[0]
    i = rng.choice(idx)
    if kind == "delete": return r[:i] + r[i + 1:], kind
    if kind == "replace": return r[:i] + rng.choice(near[r[i]]) + r[i + 1:], kind
    if kind == "double": return r[:i] + r[i] + r[i:], kind
    if i + 1 < len(r) and r[i + 1].isalpha() and r[i + 1] != r[i]:
        return r[:i] + r[i + 1] + r[i] + r[i + 2:], kind
    return None, None

items = json.load(open(src, encoding="utf-8"))
out, kinds, skipped = [], {}, 0
for it in items:
    if len(out) >= count: break
    q = it["query"]
    r = to_romaji(q)
    if r is None or to_kana(r) != q:
        skipped += 1; continue
    for _ in range(20):
        t, kind = typo(r)
        if t is None: continue
        k = to_kana(t)
        if k != q: break
    else:
        skipped += 1; continue
    new = dict(it); new["query"] = k; new["meant"] = q; new["typo"] = kind
    out.append(new); kinds[kind] = kinds.get(kind, 0) + 1
json.dump(out, open(dst, "w", encoding="utf-8"), ensure_ascii=False)
print(f"{dst.split('/')[-1]}: {len(out)} items ({skipped} skipped: the reading is not typed with these keys) {kinds}", file=sys.stderr)
for it in out[:6]: print("  ", it["meant"], "→", it["query"], f"[{it['typo']}]", file=sys.stderr)
