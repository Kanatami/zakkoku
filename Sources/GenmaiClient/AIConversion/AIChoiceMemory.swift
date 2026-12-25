// The user's corrections of conversions, remembered as biases on the model's scores (not part of Mozc).
//
// Mozc learns the candidate the user chose for a segment, but the AI conversion's text goes above Mozc's learned
// top. What kept it from showing a corrected mistake again was only `rejected` (`AIConversionHook`): a list in
// memory of (segment key, AI text) that keeps Mozc's top for exactly that segment, in every context, until the IME
// restarts. This memory makes the correction a choice the model takes part in, and keeps it:
//
// - Unit: a word. When a conversion is committed with another text than the one shown, every segment that differs
//   gives a correction (reading, shown, chosen), without the kana both texts share at their ends (particles,
//   okurigana): きかんの: 期間の → 機関の is remembered as きかん: 期間 → 機関 and applies to きかんが as well.
// - Value: one bias per (reading, surface), in the unit of the model's scores (log-probabilities). A correction
//   moves the biases of the two surfaces apart by just as much as the chosen text lacked in the situation it was
//   made in, plus `slack`: with the model's scores s of the whole text with either word,
//   s(chosen) + bias(chosen) ≥ s(shown) + bias(shown) + slack afterwards. The same situation gives the chosen word
//   from then on; a context in which the model prefers the other word by more than that keeps it, and correcting it
//   back moves the biases the other way.
// - Use (`alternatives`, `AIChoiceAdvice.apply`): the words the top text of an AI result has at the remembered
//   readings are found by reading alignment; where a remembered surface has a higher bias, the text with that
//   surface is scored by the model too and the best of score + bias wins. A composition without a remembered
//   reading costs a dictionary lookup per reading position and no model work.
//
// Of the typed text only the corrected words are stored (`<profile>/ai_choices.json`): reading, surface, bias,
// counts and the date of the last use. A bias halves every `halfLife` without use.

import Foundation
import GenmaiBase
import Synchronization

public final class AIChoiceMemory: Sendable {
  public enum Storage: Sendable {
    /// `<user profile>/ai_choices.json` (of the user profile directory in effect where the memory is made).
    case profile
    case file(URL)
    /// Not saved (tests, evaluation).
    case memory
  }

  public struct Entry: Codable, Equatable, Sendable {
    public var reading: String
    public var surface: String
    /// Added to the model's score of a text that has `surface` for `reading`.
    public var bias: Double
    /// Corrections in which the user chose this surface / replaced it by another one.
    public var chosen: Int
    public var replaced: Int
    public var lastUsed: Date

    enum CodingKeys: String, CodingKey {
      case reading, surface, bias, chosen, replaced
      case lastUsed = "last_used"
    }
  }

  /// The user replaced `shown` by `chosen` for `reading` (hiragana).
  public struct Correction: Hashable, Sendable {
    public var reading: String
    public var shown: String
    public var chosen: String

    public init(reading: String, shown: String, chosen: String) {
      self.reading = reading
      self.shown = shown
      self.chosen = chosen
    }
  }

  /// A text to score besides the top of an AI result: the top with a remembered surface put in.
  public struct Alternative: Equatable, Sendable {
    public var text: String
    public var reading: String
    /// The surface the top has for `reading`.
    public var replaced: String
    public var surface: String
    /// bias(surface) − bias(replaced): the alternative wins if the model's score of the top exceeds the
    /// alternative's by less than this.
    public var advantage: Double
  }

  /// How a correction becomes biases (log-probabilities).
  public struct Tuning: Equatable, Sendable {
    /// What a correction adds beyond making the chosen text win in its own situation. More makes the word win in
    /// more of the contexts it was not chosen in. The results depend little on it: HardBench (400 items, every
    /// wrong one corrected), correct after 3 passes 364 with 0.5, 370 with 1, 364 with 1.5, 359 with 2; with 10 %
    /// mistaken corrections 368 with 1, 361 with 2; but after a single pass 364 with 1, 367 with 2.
    public var slack = 1.0
    /// The largest bias of a surface (either sign). (6 and 8 with slack 2, 8 with slack 1: within one item of 15
    /// in that measurement.)
    public var maxBias = 15.0
    /// The most one correction moves the biases of the two surfaces apart. Infinite: as far as the chosen text
    /// lacked; less: a word the model is sure about takes several corrections (4 with slack 2 learned more slowly,
    /// 340 instead of 355 after 2 passes, and broke as many other items).
    public var maxStep = Double.infinity

    public init() {}
  }

  public static let fileName = "ai_choices.json"
  /// The defaults of `Tuning`.
  static var slack: Double { Tuning().slack }
  static var maxBias: Double { Tuning().maxBias }
  /// How much the model is taken to have preferred the shown text when its scores are not known.
  static let defaultMargin = 4.0
  /// Smaller advantages are not worth scoring an alternative.
  static let minAdvantage = 0.5
  /// Longest reading of a remembered word (Unicode scalars); longer corrections are whole phrases.
  static let maxReadingLength = 16
  static let maxSurfaceLength = 24
  static let maxEntries = 4000
  static let maxAlternatives = 4
  static let halfLife: TimeInterval = 180 * 24 * 3600
  static let saveDelay: Duration = .seconds(2)
  static let maxProvisional = 32
  static let maxDecisions = 16

  struct Snapshot {
    var shown: Entry?
    var chosen: Entry?
  }

  struct State {
    var loaded = false
    /// reading → its remembered surfaces.
    var entries: [String: [Entry]] = [:]
    /// The entries of corrections learned without the model's scores, as they were before (`refine`).
    var provisional: [Correction: Snapshot] = [:]
    /// The entries of the corrections learned last, as they were before (`revert`), oldest first.
    var undo: [(correction: Correction, before: Snapshot)] = []
    /// The surfaces kept on purpose in the last results (reading of the composition → surfaces), most recent last.
    var decisions: [(reading: String, kept: [String])] = []
    var saveTask: Task<Void, Never>?
    var changes = 0
    var tuning = Tuning()

    func entry(_ reading: String, _ surface: String) -> Entry? {
      entries[reading]?.first { $0.surface == surface }
    }

    mutating func set(_ reading: String, _ surface: String, _ entry: Entry?) {
      var list = entries[reading] ?? []
      list.removeAll { $0.surface == surface }
      if let entry {
        list.append(entry)
      }
      entries[reading] = list.isEmpty ? nil : list
    }

    var count: Int { entries.values.reduce(0) { $0 + $1.count } }
  }

  /// The file; nil: not saved.
  private let url: URL?
  private let now: @Sendable () -> Date
  private let state = Mutex(State())

  public init(storage: Storage = .profile, now: @escaping @Sendable () -> Date = { Date() }) {
    // The file is resolved here and not at the first use: that may be in a background task of the model, which
    // does not see a user profile directory scoped to the caller (tests) and would read the user's own file.
    switch storage {
    case .memory:
      url = nil
    case .file(let url):
      self.url = url
    case .profile:
      url = URL(filePath: SystemUtil.getUserProfileDirectory(), directoryHint: .isDirectory).appending(
        path: Self.fileName)
    }
    self.now = now
  }

  /// `Tuning()` unless set (evaluation).
  public var tuning: Tuning {
    get { state.withLock { $0.tuning } }
    set { state.withLock { $0.tuning = newValue } }
  }

  // MARK: - Learning

  /// Learns a correction. `margin`: the model's score of the text as shown minus its score of the text with the
  /// chosen word (how much the model preferred what it showed); nil when the scores are not known (yet): the
  /// correction then counts as `defaultMargin` until `refine` gives the scores.
  public func learn(_ correction: Correction, margin: Double? = nil) {
    guard Self.isLearnable(correction) else { return }
    let date = now()
    state.withLock { s in
      load(&s)
      let before = Snapshot(
        shown: s.entry(correction.reading, correction.shown), chosen: s.entry(correction.reading, correction.chosen))
      if margin == nil {
        if s.provisional.count >= Self.maxProvisional {
          s.provisional.removeAll()
        }
        s.provisional[correction] = before
      } else {
        s.provisional[correction] = nil
      }
      s.undo.removeAll { $0.correction == correction }
      s.undo.append((correction, before))
      if s.undo.count > Self.maxProvisional {
        s.undo.removeFirst(s.undo.count - Self.maxProvisional)
      }
      Self.apply(correction, margin: margin, from: before, at: date, to: &s)
      Self.trim(&s)
      s.changes += 1
    }
    scheduleSave()
  }

  /// The model's scores of a correction learned without them: learned again with `margin` (see `learn`) from the
  /// state before it. Nothing happens if the correction is not waiting for its scores.
  public func refine(_ correction: Correction, margin: Double) {
    let date = now()
    let changed = state.withLock { s in
      guard let before = s.provisional.removeValue(forKey: correction) else { return false }
      Self.apply(correction, margin: margin, from: before, at: date, to: &s)
      s.changes += 1
      return true
    }
    if changed {
      scheduleSave()
    }
  }

  /// Takes back one of the corrections learned last (a commit the user undid): the two surfaces are as they were
  /// before it. Returns whether the correction was one of them.
  @discardableResult
  public func revert(_ correction: Correction) -> Bool {
    let changed = state.withLock { s in
      guard let i = s.undo.lastIndex(where: { $0.correction == correction }) else { return false }
      let before = s.undo.remove(at: i).before
      s.provisional[correction] = nil
      s.set(correction.reading, correction.shown, before.shown)
      s.set(correction.reading, correction.chosen, before.chosen)
      s.changes += 1
      return true
    }
    if changed {
      scheduleSave()
    }
    return changed
  }

  private static func apply(
    _ correction: Correction, margin: Double?, from before: Snapshot, at date: Date, to s: inout State
  ) {
    var shown =
      before.shown
      ?? Entry(reading: correction.reading, surface: correction.shown, bias: 0, chosen: 0, replaced: 0, lastUsed: date)
    var chosen =
      before.chosen
      ?? Entry(reading: correction.reading, surface: correction.chosen, bias: 0, chosen: 0, replaced: 0, lastUsed: date)
    let shownBias = decayed(shown, at: date)
    let chosenBias = decayed(chosen, at: date)
    // What the chosen text lacked: the model's preference for the shown one, with the biases so far.
    let tuning = s.tuning
    let lack = min(tuning.maxStep, (margin ?? defaultMargin) + shownBias - chosenBias + tuning.slack)
    let step = max(0, lack / 2)
    shown.bias = min(tuning.maxBias, max(-tuning.maxBias, shownBias - step))
    chosen.bias = min(tuning.maxBias, max(-tuning.maxBias, chosenBias + step))
    shown.replaced += 1
    chosen.chosen += 1
    shown.lastUsed = date
    chosen.lastUsed = date
    s.set(correction.reading, correction.shown, shown)
    s.set(correction.reading, correction.chosen, chosen)
  }

  /// The bias of an entry now: it halves every `halfLife` since the entry was last used.
  static func decayed(_ entry: Entry, at date: Date) -> Double {
    let age = date.timeIntervalSince(entry.lastUsed)
    guard age > 0 else { return entry.bias }
    return entry.bias * pow(0.5, age / halfLife)
  }

  /// Drops the entries used least recently beyond `maxEntries`.
  private static func trim(_ s: inout State) {
    let excess = s.count - maxEntries
    guard excess > 0 else { return }
    let oldest = s.entries.values.joined().sorted { $0.lastUsed < $1.lastUsed }.prefix(excess)
    for entry in oldest {
      s.set(entry.reading, entry.surface, nil)
    }
  }

  /// The user committed `surface` for `reading` as it was shown: its entry (if any) was used now.
  public func noteUsed(reading: String, surface: String) {
    let date = now()
    let changed = state.withLock { s in
      load(&s)
      guard var entry = s.entry(reading, surface) else { return false }
      entry.bias = Self.decayed(entry, at: date)
      entry.lastUsed = date
      s.set(reading, surface, entry)
      s.changes += 1
      return true
    }
    if changed {
      scheduleSave()
    }
  }

  /// The user committed `text` for `reading` as it was shown: the remembered surfaces in it were used now (their
  /// biases do not fade).
  public func noteCommitted(reading: String, text: String) {
    let date = now()
    let changed = state.withLock { s in
      load(&s)
      guard !s.entries.isEmpty else { return false }
      let r = Array(reading.unicodeScalars)
      var changed = false
      for start in r.indices {
        for length in 1...min(Self.maxReadingLength, r.count - start) {
          let key = String(String.UnicodeScalarView(r[start..<(start + length)]))
          for var entry in s.entries[key] ?? [] where entry.bias > 0 && text.contains(entry.surface) {
            entry.bias = Self.decayed(entry, at: date)
            entry.lastUsed = date
            s.set(key, entry.surface, entry)
            changed = true
          }
        }
      }
      if changed {
        s.changes += 1
      }
      return changed
    }
    if changed {
      scheduleSave()
    }
  }

  /// Forgets what was learned about `surface` (for `reading`, or for every reading). Returns the number of
  /// entries removed.
  @discardableResult
  public func forget(surface: String, reading: String? = nil) -> Int {
    let removed = state.withLock { s in
      load(&s)
      var removed = 0
      for (key, list) in s.entries where reading == nil || reading == key {
        for entry in list where entry.surface == surface {
          s.set(key, entry.surface, nil)
          removed += 1
        }
      }
      if removed > 0 {
        s.changes += 1
      }
      return removed
    }
    if removed > 0 {
      scheduleSave()
    }
    return removed
  }

  /// Forgets the words of `text` (read `reading`): a candidate the user deleted from the history. The biases of a
  /// reading are relative to each other, so everything remembered for the reading of such a word goes. Returns
  /// the number of entries removed.
  @discardableResult
  public func forget(wordsIn text: String, reading: String) -> Int {
    let removed = state.withLock { s in
      load(&s)
      var removed = 0
      for (key, list) in s.entries
      where reading.contains(key) && list.contains(where: { text.contains($0.surface) }) {
        s.entries[key] = nil
        removed += list.count
      }
      if removed > 0 {
        s.changes += 1
      }
      return removed
    }
    if removed > 0 {
      scheduleSave()
    }
    return removed
  }

  /// Forgets everything (the user cleared the conversion history).
  public func clear() {
    state.withLock { s in
      load(&s)
      s.entries.removeAll()
      s.provisional.removeAll()
      s.undo.removeAll()
      s.decisions.removeAll()
      s.changes += 1
    }
    scheduleSave()
  }

  /// All entries (diagnostics, tests), by reading and surface.
  public var entries: [Entry] {
    state.withLock { s in
      load(&s)
      return s.entries.values.joined().sorted { ($0.reading, $0.surface) < ($1.reading, $1.surface) }
    }
  }

  public var isEmpty: Bool {
    state.withLock { s in
      load(&s)
      return s.entries.isEmpty
    }
  }

  /// The bias of `surface` for `reading` now (0 if nothing is remembered).
  public func bias(reading: String, surface: String) -> Double {
    let date = now()
    return state.withLock { s in
      load(&s)
      return s.entry(reading, surface).map { Self.decayed($0, at: date) } ?? 0
    }
  }

  // MARK: - Use

  /// The texts to score besides `top` (the best AI text for `reading`, hiragana): `top` with a remembered surface
  /// of a higher bias put in for the word it has at a remembered reading, best advantage first, at most
  /// `maxAlternatives`. The word is found where the text can only be cut one way at the reading's ends (kana and
  /// symbols are anchors), or where it is itself a remembered surface (also inside a run of kanji: 期間限定).
  public func alternatives(reading: String, top: String) -> [Alternative] {
    let date = now()
    let table = state.withLock { s in
      load(&s)
      return s.entries
    }
    guard !table.isEmpty else { return [] }
    let r = Array(reading.unicodeScalars)
    let t = Array(top.unicodeScalars)
    guard !r.isEmpty, !t.isEmpty else { return [] }
    var spans: [(start: Int, end: Int, key: String, entries: [Entry])] = []
    for start in r.indices {
      for length in 1...min(Self.maxReadingLength, r.count - start) {
        let key = String(String.UnicodeScalarView(r[start..<(start + length)]))
        if let entries = table[key] {
          spans.append((start, start + length, key, entries))
        }
      }
    }
    guard !spans.isEmpty, let positions = AIConversionAligner.positions(surface: top, reading: reading) else {
      return []
    }
    let normalized = r.map(AIConversionAligner.readingKey)
    var found: [Alternative] = []
    for span in spans {
      let biases = span.entries.map { (surface: $0.surface, bias: Self.decayed($0, at: date)) }
      var places: [(from: Int, to: Int)] = []
      if span.end - span.start >= 2, positions[span.start].count == 1, positions[span.end].count == 1,
        let from = positions[span.start].first, let to = positions[span.end].first, from < to
      {
        places.append((from, to))
      }
      for entry in span.entries {
        let w = Array(entry.surface.unicodeScalars)
        for from in Self.occurrences(of: w, in: t)
        where !places.contains(where: { $0.from == from && $0.to == from + w.count }) {
          places.append((from, from + w.count))
        }
      }
      for place in places {
        guard AIConversionAligner.aligns(t[..<place.from], normalized[..<span.start]),
          AIConversionAligner.aligns(t[place.from..<place.to], normalized[span.start..<span.end]),
          AIConversionAligner.aligns(t[place.to...], normalized[span.end...])
        else { continue }
        let current = String(String.UnicodeScalarView(t[place.from..<place.to]))
        let currentBias = biases.first { $0.surface == current }?.bias ?? 0
        for other in biases where other.surface != current && other.bias - currentBias >= Self.minAdvantage {
          var text = String.UnicodeScalarView(t[..<place.from])
          text.append(contentsOf: other.surface.unicodeScalars)
          text.append(contentsOf: t[place.to...])
          found.append(
            Alternative(
              text: String(text), reading: span.key, replaced: current, surface: other.surface,
              advantage: other.bias - currentBias))
        }
      }
    }
    var seen = Set<String>()
    return Array(
      found.sorted { $0.advantage > $1.advantage }.filter { seen.insert($0.text).inserted }.prefix(
        Self.maxAlternatives))
  }

  static func occurrences(of word: [Unicode.Scalar], in text: [Unicode.Scalar]) -> [Int] {
    guard !word.isEmpty, word.count <= text.count else { return [] }
    return (0...(text.count - word.count)).filter { text[$0..<($0 + word.count)].elementsEqual(word) }
  }

  /// The surfaces the user chose (positive bias) for a reading inside `reading`, with the reading's position, in
  /// reading order: hints for the model's prompt.
  public func hints(reading: String) -> [(start: Int, surface: String)] {
    let date = now()
    let table = state.withLock { s in
      load(&s)
      return s.entries
    }
    guard !table.isEmpty else { return [] }
    let r = Array(reading.unicodeScalars)
    var hints: [(start: Int, surface: String)] = []
    for start in r.indices {
      for length in 1...min(Self.maxReadingLength, r.count - start) {
        let key = String(String.UnicodeScalarView(r[start..<(start + length)]))
        guard let entries = table[key] else { continue }
        for entry in entries
        where Self.decayed(entry, at: date) >= Self.minAdvantage && !hints.contains(where: { $0.surface == entry.surface }) {
          hints.append((start, entry.surface))
        }
      }
    }
    return hints
  }

  /// The alternatives of a result for the composition `reading` that lost against the top on the model's scores:
  /// the surfaces the top keeps on purpose (`keptSurfaces`).
  public func noteDecision(reading: String, kept: [String]) {
    state.withLock { s in
      s.decisions.removeAll { $0.reading == reading }
      if !kept.isEmpty {
        s.decisions.append((reading, kept))
        if s.decisions.count > Self.maxDecisions {
          s.decisions.removeFirst(s.decisions.count - Self.maxDecisions)
        }
      }
    }
  }

  /// The surfaces the last result for the composition `reading` kept although the user replaced them before (in a
  /// situation the model was less sure of them).
  public func keptSurfaces(reading: String) -> [String] {
    state.withLock { s in s.decisions.last { $0.reading == reading }?.kept ?? [] }
  }

  // MARK: - Corrections

  /// A correction and the text as shown with only this correction made (to score it against the shown text).
  public struct Difference: Equatable, Sendable {
    public var correction: Correction
    public var text: String
  }

  /// The corrections between a conversion as it was shown and as it was committed (`key`: the segment's reading).
  /// With the same segments the segments are compared one by one; otherwise the committed text is cut at the
  /// shown segments' boundaries by reading alignment.
  public static func differences(shown: [AIConversionMerger.Piece], committed: [AIConversionMerger.Piece])
    -> [Difference]
  {
    guard shown.map(\.key) == committed.map(\.key) else {
      return differences(shown: shown, committedText: committed.map(\.value).joined())
    }
    return shown.indices.compactMap { i in
      guard let word = word(Correction(reading: shown[i].key, shown: shown[i].value, chosen: committed[i].value))
      else { return nil }
      var values = shown.map(\.value)
      values[i] = committed[i].value
      return Difference(correction: word, text: values.joined())
    }
  }

  /// The corrections between a conversion as it was shown (segments) and the text committed for the same reading.
  public static func differences(shown: [AIConversionMerger.Piece], committedText: String) -> [Difference] {
    guard !shown.isEmpty, shown.map(\.value).joined() != committedText,
      let groups = AIConversionAligner.plan(surface: committedText, segmentKeys: shown.map(\.key))
    else { return [] }
    return groups.compactMap { group in
      guard
        let word = word(
          Correction(
            reading: shown[group.segments].map(\.key).joined(),
            shown: shown[group.segments].map(\.value).joined(), chosen: group.text))
      else { return nil }
      let values = shown[..<group.segments.lowerBound].map(\.value) + [group.text]
        + shown[group.segments.upperBound...].map(\.value)
      return Difference(correction: word, text: values.joined())
    }
  }

  /// A segment's correction as a word: without the hiragana both texts share with the reading at their ends, as
  /// long as two reading characters remain. nil if nothing was corrected or it cannot be learned.
  public static func word(_ correction: Correction) -> Correction? {
    guard correction.shown != correction.chosen else { return nil }
    var r = Array(correction.reading.unicodeScalars)
    var x = Array(correction.shown.unicodeScalars)
    var y = Array(correction.chosen.unicodeScalars)
    while r.count > 2, x.count > 1, y.count > 1, let last = r.last, x.last == last, y.last == last,
      isHiragana(last)
    {
      r.removeLast()
      x.removeLast()
      y.removeLast()
    }
    while r.count > 2, x.count > 1, y.count > 1, let first = r.first, x.first == first, y.first == first,
      isHiragana(first)
    {
      r.removeFirst()
      x.removeFirst()
      y.removeFirst()
    }
    let word = Correction(
      reading: String(String.UnicodeScalarView(r)), shown: String(String.UnicodeScalarView(x)),
      chosen: String(String.UnicodeScalarView(y)))
    return isLearnable(word) ? word : nil
  }

  static func isHiragana(_ s: Unicode.Scalar) -> Bool {
    (0x3041...0x3096).contains(s.value)
  }

  static func isLearnable(_ c: Correction) -> Bool {
    let reading = c.reading.unicodeScalars.count
    guard c.shown != c.chosen, (1...maxReadingLength).contains(reading) else { return false }
    for text in [c.shown, c.chosen] {
      let scalars = text.unicodeScalars
      guard (1...maxSurfaceLength).contains(scalars.count),
        !scalars.contains(where: { $0.properties.generalCategory == .control || $0.properties.isWhitespace })
      else { return false }
    }
    return true
  }

  // MARK: - Persistence

  private struct File: Codable {
    var version = 1
    var entries: [Entry]
  }

  private func load(_ s: inout State) {
    guard !s.loaded else { return }
    s.loaded = true
    guard let url, let data = try? Data(contentsOf: url) else { return }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    do {
      for entry in try decoder.decode(File.self, from: data).entries
      where entry.bias.isFinite && !entry.reading.isEmpty && !entry.surface.isEmpty {
        s.set(entry.reading, entry.surface, entry)
      }
    } catch {
      GenmaiLog.warning("Ignoring unreadable \(url.path): \(error)")
    }
  }

  /// Saves `saveDelay` after the last change.
  private func scheduleSave() {
    guard url != nil else { return }
    state.withLock { s in
      s.saveTask?.cancel()
      s.saveTask = Task.detached { [weak self] in
        do { try await Task.sleep(for: Self.saveDelay) } catch { return }
        self?.save()
      }
    }
  }

  /// Writes the entries now (also called before the process quits and by tests).
  public func save() {
    guard let url else { return }
    let entries = state.withLock { s in
      s.entries.values.joined().sorted { ($0.reading, $0.surface) < ($1.reading, $1.surface) }
    }
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    do {
      try encoder.encode(File(entries: entries)).write(to: url, options: .atomic)
    } catch {
      GenmaiLog.warning("Cannot write \(url.path): \(error)")
    }
  }
}

/// The remembered choices as the augmenter sees them (`ConversionAugmenter.setChoiceAdvice`).
public struct AIChoiceAdvice: Sendable {
  /// `AIChoiceMemory.alternatives`.
  public var alternatives: @Sendable (_ reading: String, _ top: String) -> [AIChoiceMemory.Alternative]
  /// What `apply` decided for a result: the surfaces it kept although an alternative was scored.
  public var decided: @Sendable (_ reading: String, _ kept: [String]) -> Void

  /// At most this many remembered words are put into one text.
  static let maxRounds = 3

  public init(
    alternatives: @escaping @Sendable (_ reading: String, _ top: String) -> [AIChoiceMemory.Alternative],
    decided: @escaping @Sendable (_ reading: String, _ kept: [String]) -> Void = { _, _ in }
  ) {
    self.alternatives = alternatives
    self.decided = decided
  }

  public init(_ memory: AIChoiceMemory) {
    self.init(
      alternatives: { [weak memory] reading, top in memory?.alternatives(reading: reading, top: top) ?? [] },
      decided: { [weak memory] reading, kept in memory?.noteDecision(reading: reading, kept: kept) })
  }

  /// `texts` (the candidates for `reading`, best first) with the remembered choices applied to the top: each
  /// alternative of the top is scored by the model (`score`: one score per text, nil if it cannot be scored) and the
  /// one that beats the top by the most (score + advantage) becomes the top, up to `maxRounds` times (several
  /// remembered words in one text). Without alternatives `score` is not called.
  public func apply(
    _ texts: [String], reading: String, score: @Sendable ([String]) async throws -> [Double?]
  ) async rethrows -> [String] {
    guard let first = texts.first else { return texts }
    var top = first
    var kept: [String] = []
    var applied: [AIChoiceMemory.Alternative] = []
    for _ in 0..<Self.maxRounds {
      // not back to a word that was just replaced
      let alternatives = self.alternatives(reading, top).filter { alternative in
        !applied.contains { $0.reading == alternative.reading && $0.replaced == alternative.surface }
      }
      guard !alternatives.isEmpty else { break }
      let scores = try await score([top] + alternatives.map(\.text))
      guard scores.count == alternatives.count + 1, let base = scores[0] else { break }
      var best: (alternative: AIChoiceMemory.Alternative, lead: Double)?
      for (alternative, alternativeScore) in zip(alternatives, scores.dropFirst()) {
        guard let alternativeScore else { continue }
        let lead = alternativeScore + alternative.advantage - base
        if lead <= 0 {
          kept.append(alternative.replaced)
        } else if lead > (best?.lead ?? 0) {
          best = (alternative, lead)
        }
      }
      guard let best else { break }
      applied.append(best.alternative)
      top = best.alternative.text
    }
    decided(reading, kept.filter { surface in !applied.contains { $0.replaced == surface } })
    guard top != first else { return texts }
    return [top] + texts.filter { $0 != top }
  }
}
