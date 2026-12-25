// The typing log of the input method (not part of Mozc).
//
// Opt-in (`"typing_log": true` in ai_conversion.json, off by default). Everything the user does with a composition
// is appended to `<profile>/typing-log/ime-<date>.jsonl`, one JSON object per line: the keys, how the kana changed
// (what was removed and what was put in), what was shown, the candidates, what was committed and what was given up.
// The keys typed with other input sources are recorded by Tools/typing-recorder (`keys-<date>.jsonl`, same folder);
// both have the time `t` (Unix time in seconds) in common.
// **The log is what the user typed** (privacy): the folder and the files are readable by the user only, and nothing
// is sent anywhere. Files are never deleted by the input method.

import Foundation
import GenmaiBase

@MainActor
public final class TypingLog {
  public static let directoryName = "typing-log"

  private let isEnabled: @MainActor () -> Bool
  private let directory: @MainActor () -> URL
  private let now: @MainActor () -> Date
  /// Files are written here, in order, so that a key never waits for the disk.
  private let queue = DispatchQueue(label: "genmai.typing-log", qos: .utility)

  /// The composition being logged.
  private var composition = 0
  private var isComposing = false
  private var kana = ""
  private var shown = ""
  private var committed = ""
  private var candidateValues: [String] = []
  private var focusedCandidate: String?

  public init(
    isEnabled: @escaping @MainActor () -> Bool,
    directory: @escaping @MainActor () -> URL = {
      URL(filePath: SystemUtil.getUserProfileDirectory(), directoryHint: .isDirectory)
        .appending(path: TypingLog.directoryName, directoryHint: .isDirectory)
    },
    now: @escaping @MainActor () -> Date = { Date() }
  ) {
    self.isEnabled = isEnabled
    self.directory = directory
    self.now = now
  }

  /// A key given to the input method. `before`: the text before the cursor, where the application tells it (only
  /// when nothing is being composed): what a correction after a commit is made in.
  func key(_ name: String, mode: String, app: String, before: String?) {
    var fields: [String: Any] = ["key": name, "mode": mode, "app": app]
    if let before, !before.isEmpty { fields["before"] = before }
    write("key", fields)
  }

  /// The input method left the last key to the application (backspace, Enter without a composition).
  func passed(_ name: String) { write("passed", ["key": name]) }

  /// The composition on screen: its kana and the text shown for it. Both empty: the composition is over.
  func compose(kana newKana: String, shown newShown: String, live: Bool, cursor: Int) {
    if newKana.isEmpty {
      guard isComposing else { return }
      // nothing committed: the user gave the text up (deleted all of it, ESC)
      write("end", committed.isEmpty ? ["cancelled": kana, "cancelled_shown": shown] : ["committed": committed])
      isComposing = false
      (kana, shown, committed) = ("", "", "")
      (candidateValues, focusedCandidate) = ([], nil)
      return
    }
    if !isComposing {
      isComposing = true
      composition += 1
      committed = ""
    }
    guard newKana != kana || newShown != shown else { return }
    var fields: [String: Any] = ["kana": newKana, "shown": newShown, "live": live, "cursor": cursor]
    let change = Self.change(from: kana, to: newKana)
    // romaji that became kana (ｎ → ん, ｋ → か) is typing, not a correction
    let isRomaji = change.removed.unicodeScalars.allSatisfy(Self.isRomajiLetter)
    if !change.removed.isEmpty, !isRomaji || change.added.isEmpty {
      fields["removed"] = change.removed
      fields["at"] = change.at
      fields["shown_before"] = shown
    }
    if !change.added.isEmpty { fields["added"] = change.added }
    (kana, shown) = (newKana, newShown)
    write("compose", fields)
  }

  /// The candidate window (the page on screen) and the candidate selected in it.
  func candidates(_ values: [String], focused: String?) {
    guard isComposing, values != candidateValues || focused != focusedCandidate else { return }
    (candidateValues, focusedCandidate) = (values, focused)
    guard !values.isEmpty else { return }
    var fields: [String: Any] = ["values": values]
    if let focused { fields["focused"] = focused }
    write("candidates", fields)
  }

  func commit(_ text: String) {
    guard !text.isEmpty else { return }
    if isComposing { committed += text }
    write("commit", ["text": text, "kana": kana])
  }

  func focus(_ app: String, active: Bool) { write(active ? "activate" : "deactivate", ["app": app]) }

  /// A letter of the preedit, in full width by default.
  static func isRomajiLetter(_ s: Unicode.Scalar) -> Bool {
    switch s.value {
    case 0x41...0x5A, 0x61...0x7A, 0xFF21...0xFF3A, 0xFF41...0xFF5A: true
    default: false
    }
  }

  /// The part of `old` that is not in `new` and what is there instead (the longest common beginning, then end).
  static func change(from old: String, to new: String) -> (at: Int, removed: String, added: String) {
    let a = Array(old)
    let b = Array(new)
    let head = zip(a, b).prefix { $0 == $1 }.count
    let tail = zip(a[head...].reversed(), b[head...].reversed()).prefix { $0 == $1 }.count
    return (head, String(a[head..<(a.count - tail)]), String(b[head..<(b.count - tail)]))
  }

  private func write(_ event: String, _ fields: [String: Any]) {
    guard isEnabled() else { return }
    let date = now()
    var object = fields
    object["t"] = (date.timeIntervalSince1970 * 1000).rounded() / 1000
    object["ev"] = event
    if isComposing { object["c"] = composition }
    guard
      let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    else { return }
    let day = date.formatted(Date.ISO8601FormatStyle(timeZone: .current).year().month().day())
    let folder = directory()
    queue.async { Self.append(data + Data("\n".utf8), to: folder.appending(path: "ime-\(day).jsonl")) }
  }

  nonisolated private static func append(_ line: Data, to file: URL) {
    let fm = FileManager.default
    if !fm.fileExists(atPath: file.path) {
      try? fm.createDirectory(
        at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    guard let handle = try? FileHandle(forWritingTo: file) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: line)
  }

  /// Waits until everything logged so far is in the files (tests).
  func flush() { queue.sync {} }
}
