#!/usr/bin/env python3
"""Prints the typing logs of a day (the input method's ime-*.jsonl and the recorder's keys-*.jsonl) in time order.

usage: show.py [--day YYYY-MM-DD] [--fixes] [--dir DIR]
  --fixes  only what was deleted, replaced, given up and committed (the material for improvements)"""
import argparse, datetime, json, pathlib, re

p = argparse.ArgumentParser()
p.add_argument("--day", default=datetime.date.today().isoformat())
p.add_argument("--fixes", action="store_true")
p.add_argument("--dir", default="~/Library/Application Support/Zakkoku/typing-log")
a = p.parse_args()
folder = pathlib.Path(a.dir).expanduser()
events = []
for kind in ("ime", "keys"):
    f = folder / f"{kind}-{a.day}.jsonl"
    if f.exists():
        for line in open(f, encoding="utf-8"):
            try:
                events.append((kind, json.loads(line)))
            except ValueError:
                pass  # a line cut off by a crash
events.sort(key=lambda e: e[1]["t"])

def text(kind, e):
    ev = e["ev"]
    if ev == "compose":
        # romaji that became kana is no correction (logs of 2026-12-25 have it as one)
        if "removed" in e and not (e.get("added") and re.fullmatch("[A-Za-zＡ-Ｚａ-ｚ]+", e["removed"])):
            return f"直し    {e['at']}文字目 「{e['removed']}」→「{e.get('added', '')}」  {e['kana']}  表示: {e['shown_before']} → {e['shown']}"
        return None if a.fixes else f"入力    {e['kana']}  表示: {e['shown']}"
    if ev == "commit": return f"確定    {e['text']}  (読み {e['kana']})"
    if ev == "end": return f"取消    {e['cancelled']}  表示: {e['cancelled_shown']}" if "cancelled" in e else None
    if ev == "key" and kind == "keys":
        if "removed" in e: return f"削除    「{e['removed']}」 [{e['app']}]"
        if a.fixes or not e["source"].startswith("com.apple.keylayout."): return None
        return f"キー    {'+'.join(e.get('mods', []) + [repr(e['text'])])} [{e['app']}]"
    if ev == "candidates" and not a.fixes:
        return f"候補    {' / '.join(e['values'])}" + (f"  選択: {e['focused']}" if "focused" in e else "")
    if ev == "passed" and e["key"].endswith("backspace"): return "削除    確定後の文字を1つ"
    return None

for kind, e in events:
    line = text(kind, e)
    if line:
        print(datetime.datetime.fromtimestamp(e["t"]).strftime("%H:%M:%S.%f")[:-3], line)
