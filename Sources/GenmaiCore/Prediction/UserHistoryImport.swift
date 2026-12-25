// Not in Mozc: adds the words another input method learned to the user history (the prediction shown while
// typing). Sources: the `.history.db` of a Mozc-based input method of the same user on the same Mac (Google
// Japanese Input: the key that protects it is derived from the Mac's serial number and the uid, see
// `PasswordManager`), read with `UserHistoryStorage`, and reading/text pairs exported from elsewhere
// (`Tools/export_apple_ime_learning.py`). Used by `genmai-cli import-history`.

import Foundation

public enum UserHistoryImport {
  public typealias Entry = UserHistoryStorage.Entry

  public struct Stats: Sendable, Equatable {
    /// Entries the storage did not have.
    public var added = 0
    /// Entries the storage had already (kept as they are).
    public var known = 0
    /// Entries that are not imported (removed, empty, too long, ending with a punctuation mark) or given twice.
    public var skipped = 0
    /// Connections from an entry to the one typed after it (`Link`) that were not there.
    public var linked = 0
  }

  /// The word with the reading `key` and the text `value` was typed after the text `previous` (whose reading is
  /// not known: every entry with that text gets the connection).
  public struct Link: Sendable, Equatable {
    public var previous: String
    public var key: String
    public var value: String

    public init(previous: String, key: String, value: String) {
      self.previous = previous
      self.key = key
      self.value = value
    }
  }

  /// UserHistoryPredictor's kMaxNextEntriesSize.
  private static let maxNextEntries = 6

  private static let maxLength = 256  // UserHistoryPredictor's kMaxStringLength
  private static let punctuation: Set<Character> = ["。", "、", "．", "，", ".", ",", "!", "?", "！", "？", "・"]

  /// What `UserHistoryPredictor.insert` accepts, and not removed by the user.
  public static func isImportable(_ entry: Entry) -> Bool {
    guard !entry.removed, !entry.key.isEmpty, !entry.value.isEmpty, entry.key.utf8.count <= maxLength,
      entry.value.utf8.count <= maxLength, let last = entry.value.last, !punctuation.contains(last)
    else { return false }
    return true
  }

  /// An entry for the reading `key` and the text `value`, last used at `time` (seconds since 1970).
  public static func entry(key: String, value: String, time: UInt64) -> Entry {
    var entry = Entry()
    entry.key = key
    entry.value = value
    entry.suggestionFreq = 1
    entry.lastAccessTime = time
    return entry
  }

  /// Lines of `reading<TAB>text[<TAB>seconds since 1970[<TAB>text typed before it]]`; `time` where there is none.
  /// Other lines are dropped.
  public static func parse(tsv: String, time: UInt64) -> (entries: [Entry], links: [Link]) {
    var entries: [Entry] = []
    var links: [Link] = []
    for line in tsv.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard fields.count >= 2, !fields[0].isEmpty, !fields[1].isEmpty else { continue }
      let (key, value) = (String(fields[0]), String(fields[1]))
      entries.append(entry(key: key, value: value, time: fields.count > 2 ? UInt64(fields[2]) ?? time : time))
      if fields.count > 3, !fields[3].isEmpty {
        links.append(Link(previous: String(fields[3]), key: key, value: value))
      }
    }
    return (entries, links)
  }

  /// The entries of `imported` that `storage` does not have (of several with the same reading and text the one
  /// used last), oldest first.
  static func newEntries(_ imported: [Entry], for storage: UserHistoryStorage) -> ([Entry], Stats) {
    var stats = Stats()
    var chosen: [UInt64: Entry] = [:]
    for entry in imported {
      guard isImportable(entry) else {
        stats.skipped += 1
        continue
      }
      let fp = UserHistoryStorage.fingerprint(entry)
      if storage.contains(fp) {
        stats.known += 1
      } else if let other = chosen[fp] {
        stats.skipped += 1
        if other.lastAccessTime < entry.lastAccessTime { chosen[fp] = entry }
      } else {
        chosen[fp] = entry
      }
    }
    stats.added = chosen.count
    return (chosen.values.sorted { ($0.lastAccessTime, $0.key, $0.value) < ($1.lastAccessTime, $1.key, $1.value) }, stats)
  }

  /// What `storage` holds after the import, in the order of the last use (oldest first): its entries and the
  /// entries of `imported` it does not have, with the connections of `links` between them. A connection is added
  /// as the oldest one of its entry, and only while the entry has room for it (the user's own stay).
  static func plan(_ imported: [Entry], links: [Link], for storage: UserHistoryStorage) -> ([Entry], Stats) {
    var (added, stats) = newEntries(imported, for: storage)
    var all: [Entry] = []
    storage.forEachEntry { _, entry in
      all.append(entry)
      return true
    }
    all.reverse()  // forEachEntry: the entry used last first
    all.append(contentsOf: added)

    var fingerprints = Set<UInt64>()
    var byText: [String: [Int]] = [:]
    for (index, entry) in all.enumerated() {
      fingerprints.insert(UserHistoryStorage.fingerprint(entry))
      if !entry.removed { byText[entry.value, default: []].append(index) }
    }
    for link in links {
      let next = UserHistoryStorage.fingerprint(link.key, link.value)
      guard fingerprints.contains(next) else { continue }
      for index in byText[link.previous] ?? [] {
        guard UserHistoryStorage.fingerprint(all[index]) != next, !all[index].nextEntryFps.contains(next),
          all[index].nextEntryFps.count < maxNextEntries
        else { continue }
        all[index].nextEntryFps.insert(next, at: 0)  // the last one is the latest
        stats.linked += 1
      }
    }
    // stable: entries used at the same time keep their order
    let ordered = all.enumerated().sorted {
      ($0.element.lastAccessTime, $0.offset) < ($1.element.lastAccessTime, $1.offset)
    }
    return (ordered.map(\.element), stats)
  }

  /// What `merge` would do.
  public static func preview(_ imported: [Entry], links: [Link] = [], for storage: UserHistoryStorage) -> Stats {
    plan(imported, links: links, for: storage).1
  }

  /// Adds the entries of `imported` that `storage` does not have and the connections of `links`. The entries it
  /// has stay as they are (but for new connections); all are put in the order of their last use (the storage is
  /// an LRU cache). The caller saves the storage.
  @discardableResult
  public static func merge(_ imported: [Entry], links: [Link] = [], into storage: UserHistoryStorage) -> Stats {
    let (entries, stats) = plan(imported, links: links, for: storage)
    for entry in entries {
      storage.insert(entry)
    }
    return stats
  }
}
