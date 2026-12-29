// genmai-cli import-words: adds registered words (reading, text, part of speech) to the user dictionary of a Genmai
// profile, without the windows of the dictionary tool.

import Foundation
import GenmaiBase
import GenmaiCore

func runImportWords(_ arguments: [String]) {
  var paths: [String] = []
  var name = "取り込んだ単語"
  var profile = SystemUtil.getUserProfileDirectory()
  var dryRun = false
  var rest = arguments[...]
  while let option = rest.popFirst() {
    switch option {
    case "--dictionary": if let value = rest.popFirst() { name = value }
    case "--profile": if let value = rest.popFirst() { profile = value }
    case "--dry-run": dryRun = true
    default:
      guard !option.hasPrefix("--") else {
        paths = []
        rest = []
        break
      }
      paths.append(option)
    }
  }
  guard !paths.isEmpty else {
    fail(
      "usage: genmai-cli import-words [--dictionary NAME] [--profile DIR] [--dry-run] <FILE>...\n"
        + "  FILE: a text export of Google Japanese Input, Mozc, Genmai, Zakkoku, ATOK, MS-IME or Kotoeri, or lines of\n"
        + "        reading<TAB>text<TAB>part of speech (Tools/export_macos_words.py)\n"
        + "  --dictionary: the user dictionary they are added to, created if there is none (default: \(name))\n"
        + "  --profile: the Zakkoku profile (default: the user's); Zakkoku reads the words when it starts\n"
        + "  --dry-run: only report")
  }

  var words = UserDictionaryStorage.UserDictionary()
  for path in paths {
    let encoding = UserDictionaryImporter.guessFileEncodingType(path)
    guard let lines = UserDictionaryImporter.createTextLineIterator(encoding, path) else { fail("cannot read \(path)") }
    let before = words.entries.count
    do {
      try UserDictionaryImporter.importFromTextLineIterator(.imeAutoDetect, lines, &words)
    } catch UserDictionaryStorage.ExtendedErrorCode.importInvalidEntries {
      print("\(path): some words are not valid (reading or part of speech) and are left out")
    } catch {
      fail("cannot read the words of \(path): \(error)")
    }
    print("\(path): \(words.entries.count - before) words")
  }

  SystemUtil.setUserProfileDirectory(profile)
  let storage = UserDictionaryStorage(profile + "/user_dictionary.db")
  guard storage.lock() else { fail("the user dictionary is open in the dictionary tool") }
  defer { storage.unlock() }
  if FileManager.default.fileExists(atPath: storage.filename) {
    // never write over a dictionary that cannot be read
    do { try storage.load() } catch { fail("cannot read \(storage.filename): \(error)") }
  }
  struct Word: Hashable {
    var key: String
    var value: String
  }
  let known = Set(storage.proto.dictionaries.flatMap { $0.entries.map { Word(key: $0.key, value: $0.value) } })
  let new = words.entries.filter { !known.contains(Word(key: $0.key, value: $0.value)) }
  print("\(profile): \(known.count) words; to add \(new.count), already there \(words.entries.count - new.count)")
  if dryRun || new.isEmpty { return }
  do {
    let id = try (try? storage.getUserDictionaryId(name)) ?? storage.createDictionary(name)
    storage.withUserDictionary(id) { $0.entries.append(contentsOf: new) }
    try storage.save()
    let check = UserDictionaryStorage(storage.filename)
    try check.load()
    print("written: \(check.proto.dictionaries.reduce(0) { $0 + $1.entries.count }) words")
  } catch {
    fail("cannot write \(storage.filename): \(error)")
  }
}
