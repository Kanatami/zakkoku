#!/usr/bin/env python3
"""Exports the words registered in macOS (System Settings > Keyboard > Text Replacements, the user dictionary of
macOS's Japanese input method) as reading<TAB>text<TAB>part of speech lines (for `genmai-cli import-words`, also
readable by Genmai's dictionary tool).

They are in ~/Library/KeyboardServices/TextReplacements.db (SQLite, shared over iCloud). The older list
NSUserDictionaryReplacementItems of the global defaults can lack most of them; both are read. Left out:
- words whose reading is not kana (omw): they cannot be typed as a reading;
- readings of one kana: live conversion would turn a particle typed alone (と) into the word, and with the part of
  speech サジェストのみ Genmai shows the word nowhere. Register them with a longer reading.

Part of speech (Genmai puts a registered word above the AI's conversion, wherever it fits):
- 名詞 (also inside a sentence) for words whose reading is one: four kana or more, and a text without ASCII that is
  not longer than the reading.
- 短縮よみ (only where the reading is the whole input) for the other ones, abbreviations.

usage: export_macos_words.py > words.tsv
"""
import os
import plistlib
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile

KANA = re.compile(r"^[\u3041-\u3096\u30a1-\u30fa\u30fc]+$")
ASCII = re.compile(r"[\x00-\x7f]")


def from_database():
    source = os.path.expanduser("~/Library/KeyboardServices/TextReplacements.db")
    if not os.path.exists(source):
        return []
    with tempfile.TemporaryDirectory() as tmp:
        copy = os.path.join(tmp, "words.db")
        for suffix in ("", "-wal", "-shm"):
            if os.path.exists(source + suffix):
                shutil.copy2(source + suffix, copy + suffix)
        db = sqlite3.connect(copy)
        rows = db.execute(
            "select ZSHORTCUT, ZPHRASE from ZTEXTREPLACEMENTENTRY where ifnull(ZWASDELETED, 0) = 0 order by ZTIMESTAMP"
        ).fetchall()
        db.close()
    return rows


def from_defaults():
    data = subprocess.run(["defaults", "export", "NSGlobalDomain", "-"], capture_output=True, check=True).stdout
    items = plistlib.loads(data).get("NSUserDictionaryReplacementItems", [])
    return [(item.get("replace"), item.get("with")) for item in items if item.get("on", 1)]


def part_of_speech(reading, text):
    if len(reading) >= 4 and len(text) <= len(reading) and not ASCII.search(text):
        return "名詞"
    return "短縮よみ"


def main():
    if len(sys.argv) != 1:
        sys.exit(__doc__)
    words = list(dict.fromkeys(from_database() + from_defaults()))
    written = one_kana = 0
    for reading, text in words:
        if not reading or not text or not KANA.match(reading) or re.search(r"[\t\r\n]", text):
            continue
        if len(reading) == 1:
            one_kana += 1
            continue
        print(reading, text, part_of_speech(reading, text), sep="\t")
        written += 1
    print(
        f"macOS's registered words: {written} of {len(words)} (left out: {one_kana} with a reading of one kana, "
        f"{len(words) - written - one_kana} others)", file=sys.stderr)


if __name__ == "__main__":
    main()
