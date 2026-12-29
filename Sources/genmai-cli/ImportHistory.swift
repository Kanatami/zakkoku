// genmai-cli import-history: adds what another input method learned to the user history (the prediction shown
// while typing) of a Genmai profile. See `UserHistoryImport`.

import Foundation
import GenmaiBase
import GenmaiCore

func runImportHistory(_ arguments: [String]) async {
  var mozcProfiles: [String] = []
  var tsvFiles: [String] = []
  var profile = SystemUtil.getUserProfileDirectory()
  var dryRun = false
  var rest = arguments[...]
  while let option = rest.popFirst() {
    switch option {
    case "--mozc-profile": if let value = rest.popFirst() { mozcProfiles.append(value) }
    case "--tsv": if let value = rest.popFirst() { tsvFiles.append(value) }
    case "--profile": if let value = rest.popFirst() { profile = value }
    case "--dry-run": dryRun = true
    default:
      fail(
        "usage: genmai-cli import-history [--mozc-profile DIR]... [--tsv FILE]... [--profile DIR] [--dry-run]\n"
          + "  --mozc-profile: the profile of a Mozc-based input method of this user on this Mac\n"
          + "                  (~/Library/Application Support/Google/JapaneseInput)\n"
          + "  --tsv: lines of reading<TAB>text[<TAB>seconds since 1970[<TAB>text typed before it]]\n"
          + "         (Tools/export_apple_ime_learning.py)\n"
          + "  --profile: the Zakkoku profile (default: the user's); Zakkoku must not be running\n"
          + "  --dry-run: only report")
    }
  }
  let files = FileManager.default
  var imported: [UserHistoryImport.Entry] = []
  var links: [UserHistoryImport.Link] = []

  for source in mozcProfiles {
    // The key file is read from the user profile directory: a copy of both files is the profile for the read.
    let copy = files.temporaryDirectory.appending(path: "genmai-import-\(getpid())-\(imported.count)")
    try? files.removeItem(at: copy)
    defer { try? files.removeItem(at: copy) }
    do {
      try files.createDirectory(at: copy, withIntermediateDirectories: true)
      for name in [".history.db", ".encrypt_key.db"] {
        try files.copyItem(atPath: source + "/" + name, toPath: copy.path + "/" + name)
      }
    } catch {
      fail("cannot copy the history of \(source): \(error.localizedDescription)")
    }
    SystemUtil.setUserProfileDirectory(copy.path)
    let storage = UserHistoryStorage(copy.path + "/.history.db")
    await storage.wait()
    var count = 0
    storage.forEachEntry { _, entry in
      imported.append(entry)
      count += 1
      return true
    }
    print("\(source): \(count) entries")
    if count == 0 { fail("nothing read from \(source) (another Mac or another user?)") }
  }

  let now = UInt64(Date().timeIntervalSince1970)
  for file in tsvFiles {
    guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { fail("cannot read \(file)") }
    let parsed = UserHistoryImport.parse(tsv: text, time: now)
    imported.append(contentsOf: parsed.entries)
    links.append(contentsOf: parsed.links)
    print("\(file): \(parsed.entries.count) entries, \(parsed.links.count) of them typed after another text")
  }

  SystemUtil.setUserProfileDirectory(profile)
  let storage = UserHistoryStorage(profile + "/.history.db")
  await storage.wait()
  var before = 0
  storage.forEachEntry { _, _ in
    before += 1
    return true
  }
  let plan = UserHistoryImport.preview(imported, links: links, for: storage)
  print(
    "\(profile): \(before) entries; to add \(plan.added), already there \(plan.known), not imported \(plan.skipped), "
      + "connections to add \(plan.linked)")
  if dryRun { return }
  UserHistoryImport.merge(imported, links: links, into: storage)
  guard storage.save() else { fail("cannot write \(profile)/.history.db") }
  let check = UserHistoryStorage(profile + "/.history.db")
  await check.wait()
  var after = 0
  check.forEachEntry { _, _ in
    after += 1
    return true
  }
  print("written: \(after) entries")
}
