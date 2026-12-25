#!/usr/bin/env python3
"""Exports the words macOS's Japanese input method learned as reading<TAB>text<TAB>time[<TAB>text typed
before it] lines (for `genmai-cli import-history --tsv`).

The data is in ~/Library/Dictionaries/JapaneseInputMethod (SQLite, table Words, the strings as UTF-16LE blobs):
DynamicPhraseLexicon (phrases typed), DynamicPersonNameLexicon (names), LexicalLearning (candidates chosen),
DynamicBigramPhraseLexicon (a word and the text typed before it; that text has no reading there).
The files are copied before they are read. No time is stored per word: the time the file was updated, one second
earlier per word learned before the last one (Seed counts up).

usage: export_apple_ime_learning.py [--dir DIR] > words.tsv
"""
import os
import re
import shutil
import sqlite3
import sys
import tempfile

KANA = re.compile(r"^[\u3041-\u3096\u30fc]+$")
ONLY_KANA = re.compile(r"^[\u3041-\u3096\u30fc]+$")
# name, reading column, text column, only texts that are not hiragana alone, column of the text typed before
TABLES = [
    ("DynamicPhraseLexicon_ja_JP.db", "Reading", "Surface", False, None),
    ("DynamicPersonNameLexicon_ja_JP.db", "Reading", "Surface", False, None),
    ("LexicalLearning_ja_JP.db", "Reading", "Surface", True, None),
    ("DynamicBigramPhraseLexicon_ja_JP.db", "SecondReading", "SecondSurface", False, "FirstSurface"),
]


def text(value):
    if isinstance(value, bytes):
        try:
            return value.decode("utf-16-le")
        except UnicodeDecodeError:
            return None
    return value if isinstance(value, str) else None


def main():
    directory = os.path.expanduser("~/Library/Dictionaries/JapaneseInputMethod")
    if len(sys.argv) == 3 and sys.argv[1] == "--dir":
        directory = sys.argv[2]
    elif len(sys.argv) != 1:
        sys.exit(__doc__)
    seen = set()
    with tempfile.TemporaryDirectory() as tmp:
        for name, reading_column, text_column, converted_only, previous_column in TABLES:
            source = os.path.join(directory, name)
            if not os.path.exists(source):
                continue
            for suffix in ("", "-wal", "-shm"):
                if os.path.exists(source + suffix):
                    shutil.copy2(source + suffix, os.path.join(tmp, name + suffix))
            db = sqlite3.connect(os.path.join(tmp, name))
            updated = db.execute("select LastUpdateTime from Assist").fetchone()
            # seconds since 2001 (CFAbsoluteTime)
            updated = int(updated[0] + 978307200) if updated and updated[0] else int(os.path.getmtime(source))
            rows = db.execute(
                f"select Seed, {reading_column}, {text_column}, {previous_column or 'NULL'} from Words order by Seed"
            ).fetchall()
            db.close()
            last = max((row[0] or 0 for row in rows), default=0)
            written = 0
            for seed, reading, surface, previous in rows:
                reading, surface, previous = text(reading), text(surface), text(previous)
                if not reading or not surface or len(reading) < 2 or not KANA.match(reading):
                    continue
                if "\t" in surface or "\n" in surface:
                    continue
                if ONLY_KANA.match(surface) and (converted_only or len(reading) < 4):
                    continue
                if previous and ("\t" in previous or "\n" in previous):
                    previous = None
                if (reading, surface, previous) in seen or (not previous and (reading, surface, None) in seen):
                    continue
                seen.add((reading, surface, previous))
                seen.add((reading, surface, None))
                print(f"{reading}\t{surface}\t{updated - (last - (seed or 0))}" + (f"\t{previous}" if previous else ""))
                written += 1
            print(f"{name}: {written} of {len(rows)}", file=sys.stderr)


if __name__ == "__main__":
    main()
